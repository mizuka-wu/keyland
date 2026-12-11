import AppKit
import KeylandCore

/// 搜索框。放在菜单第一项的 view 里，是菜单栏工具惯用的那招；Esc 得先清关键字、再关菜单，
/// 不然手指停在搜索框上就只能点别处。
private final class MenuSearchField: NSSearchField {
    /// 清关键字之后要叫的人（controller）。不走 NotificationCenter：
    /// 自己 post 一条 textDidChange 未必能回到 delegate，太看运气。
    var onClear: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        if !stringValue.isEmpty {
            stringValue = ""
            onClear?()
            return
        }
        super.cancelOperation(sender)
    }
}

/// 菜单栏的渲染层。"显示什么"全在 `KeylandCore.MenuModel`（§6.2）——列表、搜索、到期的判定
/// 都在那儿，`keyland ui dump` 打的就是同一份数据；这个文件只干非 AppKit 不行的两件事：
/// 把结构摆成 `NSMenuItem`、写剪贴板。
final class MenuBarController: NSObject, NSMenuDelegate, NSSearchFieldDelegate, NSApplicationDelegate {
    private let vault: Vault
    private let keyring: VaultKeyring
    private let service: AgentService
    private let dataDir: URL
    /// 复制出去的东西多少秒后清掉；0 = 不清
    private let copyTTL: Int

    private var statusItem: NSStatusItem?
    private let search = MenuSearchField()
    private var query: String?
    private var lastPort: UInt16 = 0
    /// 环境性的提示（比如"这台跑不了通知"），摆在页脚下面、灰着不能点。
    /// 不是库里的数据，所以不进 `MenuModel`，由起菜单的人塞进来。
    var notices: [String] = []

    /// 社区约定：剪贴板管理器看到这一条就知道"这是密码，别归档、别同步"
    /// （unindented.org 2009 年那篇 pasteboard 文章起的惯例，KeePassXC/1Password 都写它）
    private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    /// 二进制值走 `public.data`（`NSPasteboard.PasteboardType` 上没有 `.data` 这个成员）
    private static let dataType = NSPasteboard.PasteboardType("public.data")

    init(vault: Vault, keyring: VaultKeyring, service: AgentService, dataDir: URL, copyTTL: Int) {
        self.vault = vault
        self.keyring = keyring
        self.service = service
        self.dataDir = dataDir
        self.copyTTL = copyTTL
        super.init()
    }

    // MARK: - 起

    /// 装菜单栏图标并接管主线程 runloop。agent 那三条 accept 线程已经在别的线程上跑了。
    /// `afterLaunch` 在 runloop 转起来之后跑一次 —— `ui smoke` 用它把菜单弹开、填搜索框、
    /// 点某一行，好让渲染层在没有屏幕录制权限时也能被验（不是隐藏开关，是 `--help` 里的命令）。
    func start(afterLaunch: @escaping () -> Void = {}) {
        let app = NSApplication.shared
        app.delegate = self
        // .accessory = 没有 Dock 图标、不在 ⌘Tab 里，只有菜单栏那一个位置。
        // 从 .app 起的话 Info.plist 里还有 LSUIElement，两道保险不冲突。
        app.setActivationPolicy(.accessory)

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let img = NSImage(systemSymbolName: "key.horizontal.fill", accessibilityDescription: "keyland") {
            item.button?.image = img
        } else {
            item.button?.title = "⚿"   // 老系统上没这个 symbol 时的兜底
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        statusItem = item

        search.frame = NSRect(x: 0, y: 0, width: 240, height: 22)
        search.placeholderString = "搜索条目"
        search.focusRingType = .none
        search.delegate = self
        search.onClear = { [weak self] in self?.query = nil }
        search.target = self
        search.action = #selector(noop(_:))   // 有 action 才会把回车交给我们，而不是关掉菜单

        populate(menu)
        DispatchQueue.main.async(execute: afterLaunch)
        app.run()
    }

    /// 把菜单弹开（等价于鼠标点图标）。
    func openMenu() {
        statusItem?.button?.performClick(nil)
    }

    /// 填搜索框并立刻重排 —— 走的就是打字时那条 `controlTextDidChange` 的路。
    func setQuery(_ text: String?) {
        search.stringValue = text ?? ""
        query = (text?.isEmpty ?? true) ? nil : text
        if let menu = statusItem?.menu { populate(menu) }
    }

    /// 按条目名点某一行（复制它的值）。返回 false = 菜单里没有这一行。
    @discardableResult
    func clickRow(named name: String) -> Bool {
        guard let menu = statusItem?.menu else { return false }
        for (i, it) in menu.items.enumerated() {
            if (it.representedObject as? RowTag)?.name == name {
                menu.performActionForItem(at: i)
                return true
            }
        }
        return false
    }

    /// 把当前 NSMenu 打成文本。没有屏幕录制权限时，这是唯一看得见渲染层产物的办法：
    /// 标题、禁不禁用、有没有图标、副标题什么颜色。`ui smoke --print-menu` 用它。
    func menuDump() -> String {
        guard let menu = statusItem?.menu else { return "(还没有菜单)" }
        var lines: [String] = []
        for it in menu.items {
            if it.isSeparatorItem { lines.append("  --"); continue }
            var marks: [String] = []
            if !it.isEnabled { marks.append("禁用") }
            if it.view != nil { marks.append("view:\(type(of: it.view!))") }
            if it.image != nil { marks.append("有图标") }
            let mark = marks.isEmpty ? "" : "  {" + marks.joined(separator: ",") + "}"
            lines.append("  \(it.title)\(mark)")
        }
        return lines.joined(separator: "\n")
    }

    /// 菜单弹开之后 AppKit 进的是模态事件跟踪，`DispatchQueue.main.asyncAfter` 那套不跑
    /// （主队列只在 default 模式上泵主队列）。菜单开着时还要做事，只能挂 RunLoop 的 common 模式。
    func delay(_ seconds: Double, _ body: @escaping () -> Void) {
        let timer = Timer(timeInterval: seconds, repeats: false) { _ in body() }
        RunLoop.main.add(timer, forMode: .common)
    }

    /// 搜索框有没有真的拿到键盘焦点。`menuWillOpen` 里那一下 async 是必须的，
    /// 但要能证明它生效，光看代码不算。
    func searchIsFocused() -> Bool {
        guard let window = search.window else { return false }
        // 正在编辑的文本框，firstResponder 是它的 field editor（一块 NSTextView），不是控件本身
        return window.firstResponder === search || window.firstResponder === search.currentEditor()
    }

    func terminate() {
        // 菜单开着时得先把事件跟踪掐掉，不然退不干净
        statusItem?.menu?.cancelTracking()
        NSApp.terminate(nil)
        // 兜底：从终端裸起的进程没有 bundle，退出的 AppleEvent 未必送得到（`ui smoke` 不带
        // --open 时就是这么挂住不退的），`.accessory` 又没有窗口可关。common 模式的 timer 在
        // 菜单的模态跟踪里也跑，一秒钟后直接收摊：这个进程没有窗口状态要保存，agent 线程
        // 跟着进程一起没，SQLite 的 WAL 本来就是崩溃安全的。
        delay(1.0) { exit(0) }
    }

    @objc private func noop(_ sender: Any?) {}

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        // 撤 socket 与 port 文件；漏了这一步就留下一个没人听的 socket（§6.1 收尾那段）
        service.stop()
    }

    // MARK: - NSMenuDelegate

    /// 打开菜单那一刻重建 —— 这就是唯一的刷新时机（§6.2），不轮询也不监听文件。
    func menuWillOpen(_ menu: NSMenu) {
        populate(menu)
        // 菜单窗口是刚建的，view 的 window 要到下一轮才有；不等这一步就得点一下才聚焦。
        // 而且只能挂 common 模式的 timer：紧接着就是模态事件跟踪，asyncAfter 在那儿根本不跑
        // （`ui smoke` 一开始就是在这儿抓到假的 false 的）。
        delay(0.05) { [weak self] in
            guard let self else { return }
            self.search.window?.makeFirstResponder(self.search)
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        query = trimmed(search.stringValue)
        // 打字时原地重建。搜索框那个 view 一直是同一个实例，所以第一响应人不会被顶掉。
        if let menu = statusItem?.menu { populate(menu) }
    }

    private func trimmed(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    // MARK: - 摆菜单

    private func populate(_ menu: NSMenu) {
        menu.removeAllItems()
        lastPort = service.boundPort

        menu.addItem(viewItem(search))
        menu.addItem(.separator())

        // 读库必须排在 agent 的串行队列上：Vault 不加锁（§6.2）
        // 闭包得写全 Result 的类型：`rethrows` 的多语句闭包推不出 `.success` 是谁
        let built: Result<MenuModel, Error> = service.onWork {
            do { return .success(try MenuModel.build(vault: vault, keyring: keyring, query: query)) }
            catch { return .failure(error) }
        }

        let model: MenuModel
        switch built {
        case .failure(let e):
            let bad = NSMenuItem(title: "读不到库：\(e)", action: nil, keyEquivalent: "")
            bad.isEnabled = false
            menu.addItem(bad)
        case .success(let m):
            model = m
            if !m.expiring.isEmpty {
                menu.addItem(header("将到期 / 已过期"))
                for row in m.expiring { menu.addItem(rowItem(row)) }
                menu.addItem(.separator())
            }
            if m.groups.isEmpty {
                let none = NSMenuItem(title: m.query == nil ? "库里没有条目" : "没有匹配的条目",
                                      action: nil, keyEquivalent: "")
                none.isEnabled = false
                menu.addItem(none)
            }
            for g in m.groups {
                menu.addItem(header(g.projectName))
                for row in g.rows { menu.addItem(rowItem(row)) }
            }
            menu.addItem(.separator())
            if m.sshLocked > 0 {
                let hint = NSMenuItem(title: "SSH 有 \(m.sshLocked) 条不能签（keyland unlock NAME）",
                                      action: nil, keyEquivalent: "")
                hint.isEnabled = false
                menu.addItem(hint)
            }
            let foot = NSMenuItem(title: "\(m.matchedItems)/\(m.totalItems) 条 · agent 127.0.0.1:\(lastPort)",
                                  action: nil, keyEquivalent: "")
            foot.isEnabled = false
            menu.addItem(foot)
        }

        for n in notices {
            let hint = NSMenuItem(title: n, action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
        }

        menu.addItem(item("复制 API token", #selector(copyBearer(_:))))
        menu.addItem(item("打开数据目录", #selector(openDataDir(_:))))
        menu.addItem(.separator())
        menu.addItem(item("退出", #selector(quit(_:))))
    }

    private func viewItem(_ view: NSView) -> NSMenuItem {
        let it = NSMenuItem()
        it.view = view
        return it
    }

    private func header(_ title: String) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        it.isEnabled = false
        it.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.boldSystemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        return it
    }

    /// 一行条目。点一下 = 把值复制出去（菜单栏里最常被要的动作），值本身不解到屏幕上。
    private func rowItem(_ row: MenuRow) -> NSMenuItem {
        var title = row.name
        if row.environment != Environment.default { title += " · \(row.environment)" }
        let it = NSMenuItem(title: title, action: #selector(copyValue(_:)), keyEquivalent: "")
        it.target = self
        it.representedObject = RowTag(id: row.id, name: row.name)
        it.toolTip = "\(row.kind.rawValue) · \(row.projectSlug)/\(row.environment) · \(row.bytes) B" +
            (row.hint.map { " · \($0)" } ?? "")

        // 副标题：到期状态 + ssh 状态 + hint。字号小一号、灰色，看着就是次要信息
        var notes: [String] = []
        if row.expiresAt != nil { notes.append(Expiry.describe(row.expiresAt, now: Util.now())) }
        if row.sshUsable == false { notes.append("不能签：\(row.sshReason ?? "")") }
        if let h = row.hint, !h.isEmpty { notes.append(h) }
        if !notes.isEmpty {
            let a = NSMutableAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: 0)])
            a.append(NSAttributedString(string: "   " + notes.joined(separator: " · "), attributes: [
                .font: NSFont.menuFont(ofSize: 11),
                .foregroundColor: row.expiry == .expired ? NSColor.systemRed : NSColor.secondaryLabelColor,
            ]))
            it.attributedTitle = a
        }
        // 过期条目加个记号：颜色在深浅色菜单里不一定显眼，形状才有把握看见
        if row.expiry == .expired { it.image = symbol("exclamationmark.triangle.fill", NSColor.systemRed) }
        else if row.expiry == .dueSoon { it.image = symbol("clock", NSColor.secondaryLabelColor) }
        return it
    }

    /// 菜单里的小图标。`isTemplate = false` 才能保住我们给的 tint（模板图会被菜单染色）。
    private func symbol(_ name: String, _ tint: NSColor) -> NSImage? {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        let cfg = NSImage.SymbolConfiguration(paletteColors: [tint])
        let img = base.withSymbolConfiguration(cfg) ?? base
        img.isTemplate = false
        return img
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: "")
        it.target = self
        return it
    }

    private struct RowTag: Hashable { let id: String; let name: String }

    // MARK: - 动作

    /// 复制条目值。审计走 `actor: "menu"`（§6.2）——`audit` 表里能看出是菜单栏点的还是 CLI。
    @objc private func copyValue(_ sender: NSMenuItem) {
        guard let tag = sender.representedObject as? RowTag else { return }
        let outcome: Result<(Data, String), Error> = service.onWork {
            do {
                guard let item = try vault.item(id: tag.id) else {
                    throw KeylandError("条目不在了（也许刚被删掉）：\(tag.name)")
                }
                return .success((try vault.reveal(item: item, actor: "menu"),
                                 "\(item.projectSlug)/\(item.environment)/\(item.name)"))
            } catch { return .failure(error) }
        }
        switch outcome {
        case .failure(let e): complain("\(tag.name)：\(e)")
        case .success(let got):
            // 元组模式里不能一半 var 一半 let，所以 label 单独取
            var value = got.0
            publish(value, label: got.1)
            Util.wipe(&value)   // 尽力清一下；§5 说过明文生命周期只是尽力
        }
    }

    /// 兼容面要用的 bearer。和 `keyland token` 一样是"本机用户本来就看得见"的东西，不另记审计。
    @objc private func copyBearer(_ sender: NSMenuItem) {
        let outcome: Result<String, Error> = service.onWork {
            do { return .success(try vault.ensureAPIBearer()) } catch { return .failure(error) }
        }
        switch outcome {
        case .failure(let e): complain("API token：\(e)")
        case .success(let t): publish(Data(t.utf8), label: "API token")
        }
    }

    @objc private func openDataDir(_ sender: NSMenuItem) {
        NSWorkspace.shared.open(dataDir)
    }

    @objc private func quit(_ sender: NSMenuItem) {
        // 跟 ui smoke 走同一条退出的路（菜单的模态跟踪得先掐掉）
        terminate()
    }

    // MARK: - 剪贴板

    /// NSPasteboard 没有"到点自动清"这件事，只能自己定时。判 `changeCount` 是必须的：
    /// 用户在这期间复制了别的东西，我们把人家的心血清掉，比不清更糟。
    private func publish(_ value: Data, label: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        // 二进制值别硬转字符串：String(bytes:encoding:) 会给出 nil，转了就是静默换字节的坏值
        if let text = String(bytes: value, encoding: .utf8) {
            pb.declareTypes([.string, Self.concealedType], owner: nil)
            pb.setString(text, forType: .string)
        } else {
            pb.declareTypes([Self.dataType, Self.concealedType], owner: nil)
            pb.setData(value, forType: Self.dataType)
        }
        pb.setString("keyland", forType: Self.concealedType)
        let mine = pb.changeCount
        if copyTTL > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(copyTTL)) {
                if pb.changeCount == mine { pb.clearContents() }
            }
        }
        flash("已复制 \(label)（\(value.count) B"
            + (copyTTL > 0 ? "，\(copyTTL) 秒后清掉剪贴板" : "") + "）")
    }

    /// 菜单栏没有窗口，能用的反馈就两样：图标上打个勾 + 日志。
    /// 系统通知要到 M4 的定期 job 那块一起做 —— `UNUserNotificationCenter` 硬要 bundle id（§6.2），
    /// 复制这个动作发生在裸二进制里，弹不出来，不如不打这个脸。
    private func flash(_ message: String) {
        NSLog("keyland: %@", message)
        guard let button = statusItem?.button else { return }
        button.title = "✓"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.statusItem?.button?.title = ""
        }
    }

    private func complain(_ message: String) {
        NSLog("keyland: 复制失败 %@", message)
        let alert = NSAlert()
        alert.messageText = "复制失败"
        alert.informativeText = message
        alert.runModal()
    }
}
