import Foundation
import KeylandCore

// keyland CLI。M0 形态：短命令直接开库干活（agent / HTTP 兼容层是 M2 的事）。
// 进程一进来就把 umask 设成 0077：vault.db、-wal、-shm、导出文件都不该给别人读。
umask(0o077)

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("keyland: \(msg)\n".utf8))
    exit(2)
}

func note(_ msg: String) {
    FileHandle.standardError.write(Data("keyland: \(msg)\n".utf8))
}

func out(_ s: String) {
    FileHandle.standardOutput.write(Data((s + "\n").utf8))
}

let boolFlags: Set<String> = ["stdin", "help", "strip-trailing-newline", "force", "ssh-add", "ssh-add-plain",
                              "print-env", "rotate"]

struct ParsedArgs {
    var positional: [String] = []
    var flags: [String: String] = [:]
    var bools: Set<String> = []

    func flag(_ name: String) -> String? { flags[name] }
    func bool(_ name: String) -> Bool { bools.contains(name) }
    func need(_ index: Int, _ what: String) -> String {
        guard positional.count > index else { fail("缺参数：\(what)") }
        return positional[index]
    }
}

func parseArgs(_ args: [String]) -> ParsedArgs {
    var p = ParsedArgs()
    var i = 0
    while i < args.count {
        let a = args[i]
        if a == "--" {
            p.positional.append(contentsOf: args.suffix(from: i + 1))
            break
        }
        if a.hasPrefix("--") {
            let body = String(a.dropFirst(2))
            if let eq = body.firstIndex(of: "=") {
                p.flags[String(body[..<eq])] = String(body[body.index(after: eq)...])
                i += 1
                continue
            }
            if boolFlags.contains(body) {
                p.bools.insert(body)
                i += 1
                continue
            }
            if i + 1 < args.count, !args[i + 1].hasPrefix("--") {
                p.flags[body] = args[i + 1]
                i += 2
                continue
            }
            p.bools.insert(body)
            i += 1
            continue
        }
        p.positional.append(a)
        i += 1
    }
    return p
}

func parseDate(_ s: String) -> Int? {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    // 按本机时区解析：写 --expires 2027-03-01 想的是自己那儿的 3 月 1 号零点。
    // 按 UTC 解析的话，东八区 `ls` 会显示 `2027-03-01 08:00:00`，看着像差了一天。
    f.timeZone = TimeZone.current
    f.dateFormat = "yyyy-MM-dd"
    guard let d = f.date(from: s) else { return nil }
    return Int(d.timeIntervalSince1970)
}

func iso(_ ts: Int) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
}

func readValue(_ p: ParsedArgs) -> Data {
    var data: Data
    if let envName = p.flag("value-from-env") {
        guard let v = ProcessInfo.processInfo.environment[envName] else {
            fail("环境变量 \(envName) 没设")
        }
        data = Data(v.utf8)
    } else if let path = p.flag("value-from-file") {
        let expanded = (path as NSString).expandingTildeInPath
        guard let d = FileManager.default.contents(atPath: expanded) else {
            fail("读不到文件 \(expanded)")
        }
        data = d
    } else if p.bool("stdin") {
        data = FileHandle.standardInput.readDataToEndOfFile()
        if data.isEmpty { fail("stdin 空；用 printf 'xxx' | keyland add … （echo 会带换行，需要就去掉）") }
    } else {
        fail("得给值：--value-from-env NAME / --value-from-file PATH / --stdin。故意不提供 --value，值不该进 argv")
    }
    if p.bool("strip-trailing-newline"), data.last == 0x0a {
        data.removeLast()
    }
    return data
}

/// 只看调用方**显式**给的口令来源(env / 文件 / stdin),不给就返回 nil —— 不提示、不报错、不读 tty。
/// `restore` 要靠它决定"用户自己给了口令"还是"该去钥匙串里找托管的那条"。
func peekSecretFromArgs(_ p: ParsedArgs, noun: String) -> String? {
    if let envName = p.flag("\(noun)-from-env") {
        guard let v = ProcessInfo.processInfo.environment[envName], !v.isEmpty else {
            fail("环境变量 \(envName) 没设或为空")
        }
        return v
    }
    if let path = p.flag("\(noun)-from-file") {
        let expanded = (path as NSString).expandingTildeInPath
        guard let d = FileManager.default.contents(atPath: expanded) else { fail("读不到 \(expanded)") }
        var data = d
        if data.last == 0x0a { data.removeLast() }
        return String(decoding: data, as: UTF8.self)
    }
    if p.bool("stdin") {
        let d = FileHandle.standardInput.readDataToEndOfFile()
        if d.isEmpty { fail("stdin 空；printf 'xxx' | keyland … ") }
        var data = d
        if data.last == 0x0a { data.removeLast() }
        return String(decoding: data, as: UTF8.self)
    }
    return nil
}

/// 口令只能从 env / 文件 / stdin / 交互输入进来 —— 故意不提供 `--passphrase`，
/// 口令进 argv 就等于进 `ps` 和其他人的 /proc。
func readSecretFromArgs(_ p: ParsedArgs, noun: String) -> String {
    if let v = peekSecretFromArgs(p, noun: noun) { return v }
    if let s = Util.readSecret(prompt: "\(noun)（不回显）：") { return s }
    fail("得给口令：--\(noun)-from-env V / --\(noun)-from-file P / --stdin，或者在终端里直接敲（不进 argv）")
}

/// 恢复口令也是明文出口:库在就记一行审计(库都还没建就没任何东西可记)。
func recordRecoveryAudit(_ detail: String) {
    guard paths.isInitialized else { return }
    guard let v = try? Vault(paths: paths, keys: keyProvider, bearers: bearerProvider) else { return }
    v.recordAudit(actor: "cli:uid\(getuid())", action: AuditAction.recovery, project: nil, item: nil, kind: nil,
                  ok: true, detail: detail)
}

/// ssh.sock 的状态只能问正在跑的 agent（内存里 unlock 过什么只有它知道）
func printSSHStatus() {
    guard AgentService.probeUNIX(paths.sshSocketURL.path) else {
        if FileManager.default.fileExists(atPath: paths.sshSocketURL.path) {
            out("ssh     socket 是残骸（agent 没在听）")
        }
        return
    }
    out("ssh     在听 \(paths.sshSocketURL.path)")
    // 身份状态在自家面（agent.sock）上问；ssh.sock 只会说 agent 协议
    do {
        let reply = try UDSClient.request(socketPath: paths.agentSocketURL.path, method: "GET",
                                         path: "/v1/ssh/identities")
        guard reply.status == 200 else {
            out("        问不到身份：agent 说（\(reply.status)）\(reply.message)")
            return
        }
        let v = try JSON.parse(reply.body)
        var rows: [[String]] = [["条目", "指纹", "状态"]]
        for r in v["identities"]?.arrayValue ?? [] {
            let proj = r["project"]?.stringValue ?? "?"
            let env = r["environment"]?.stringValue ?? "?"
            let nm = r["name"]?.stringValue ?? "?"
            let fp = r["fingerprint"]?.stringValue ?? "?"
            let state = (r["usable"]?.boolValue ?? false) ? "可签" : (r["reason"]?.stringValue ?? "不能签")
            rows.append(["\(proj)/\(env)/\(nm)", fp, state])
        }
        if rows.count > 1 { out(columnar(rows)) }
        if let n = v["ephemeral"]?.intValue, n > 0 { out("        另有 \(n) 条 ssh-add 临时加的（不落库）") }
    } catch {
        out("        问不到身份：\(error)")
    }
}

func columnar(_ rows: [[String]]) -> String {
    guard let first = rows.first else { return "" }
    var widths = [Int](repeating: 0, count: first.count)
    for r in rows {
        for (i, c) in r.enumerated() where i < widths.count {
            widths[i] = max(widths[i], c.count)
        }
    }
    return rows.map { r in
        zip(r, widths).enumerated().map { i, pair in
            i == widths.count - 1 ? pair.0 : pair.0.padding(toLength: pair.1, withPad: " ", startingAt: 0)
        }.joined(separator: "  ")
    }.joined(separator: "\n")
}

func positionalName(fallbackHint: String) -> String {
    if let n = args.flag("name") { return n }
    if args.positional.count > 1 { return args.positional[1] }
    fail("缺 --name（\(fallbackHint)）")
}

func requiredFlag(_ name: String, _ why: String) -> String {
    if let v = args.flag(name) { return v }
    fail("缺 --\(name)：\(why)")
}

@discardableResult
func runTool(_ path: String, _ arguments: [String]) -> (rc: Int32, out: String, err: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = arguments
    let outPipe = Pipe()
    let errPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = errPipe
    do {
        try p.run()
    } catch {
        return (-1, "", "\(path) 起不来：\(error.localizedDescription)")
    }
    p.waitUntilExit()
    let od = outPipe.fileHandleForReading.readDataToEndOfFile()
    let ed = errPipe.fileHandleForReading.readDataToEndOfFile()
    return (p.terminationStatus, String(decoding: od, as: UTF8.self), String(decoding: ed, as: UTF8.self))
}

let helpText = """
keyland — macOS 原生 SSH 密钥 / token 保管器（M3）

  keyland init                                  建库 + KEK（默认进 Keychain）+ default 项目
  keyland status                                库在哪、KEK 在哪、有多少条
  keyland project add SLUG [--name 名字]         建项目
  keyland project ls                            列项目
  keyland add NAME --project SLUG [--kind token|ssh_key|secret]
                    (--value-from-env V | --value-from-file P | --stdin)
                    [--hint 指纹] [--expires YYYY-MM-DD] [--strip-trailing-newline]
                    --kind ssh_key 会当场解析私钥并自动记 SHA256 指纹（推不出就警告）
  keyland ls [--project SLUG] [--env ENV] [--kind K]   列条目（不解密，只显示指纹/长度）
  keyland add NAME --env ENV                     存进某个环境（默认 dev）
  keyland get NAME [--project SLUG] [--env ENV] [--out PATH] 取明文（stdout 原样字节，不加换行）
  keyland rm NAME [--project SLUG] [--kind K]   删
  keyland export ssh --name NAME [--dest ~/.ssh/NAME] [--force] [--ssh-add|--ssh-add-plain]
  keyland verify ssh --name NAME --pub PATH     拿 OpenSSH 自己算的公钥对指纹
  keyland audit [--limit N]                     谁在什么时候取过什么
  keyland serve [--port N] [--tick 30]           前台起 agent：127.0.0.1 上的 Infisical 兼容只读面 + agent.sock + ssh.sock
  keyland url [--print-env]                      agent 地址（--print-env 连 export 行一起打，能直接 eval）
  keyland token [--rotate]                       HTTP bearer
  keyland agent install|uninstall|status          开机自启（~/Library/LaunchAgents/com.keyland.agent.plist）
  keyland ssh-sock [--print-env]                 OpenSSH agent 的 socket 路径（eval 那行能直接设 SSH_AUTH_SOCK）
  keyland unlock NAME [--project SLUG] [--env ENV] [--ttl 秒]
                    (--passphrase-from-env V | --passphrase-from-file P | --stdin | 交互输入)
                                                 有口令的 ssh key 得先解锁，agent 才会把它列给 ssh
  keyland lock NAME [--project SLUG] [--env ENV]  立刻收回内存里的签名材料
  keyland backup [--out PATH] [--force] [--cloud] [--keep 14] [--cloud-keep 7]
                    [--recovery NAME] [--no-keychain | --icloud-sync]
                    [--from-kek | --gen-passphrase | --passphrase-from-file P | --stdin]
                                                 整库加密备份成 .klb;口令走 PBKDF2-HMAC-SHA512 60 万轮
  keyland restore FILE [--merge | --replace] [--dry-run] [--yes]
                    [--recovery NAME]
                    [--passphrase-from-file P | --passphrase-from-env V | --stdin]
                                                 从 .klb 恢复;先全量校验再写库,动手前自己留一份 pre-restore
  keyland recovery [ls | show NAME | rm NAME]     本机托管的恢复口令(默认 ls)

菜单与到期：
  keyland ui run [--copy-ttl 15] [--port N] [--tick 30]
                                                菜单栏(列表/搜索/复制)+ 就地起 agent：它就是 serve 的宿主
  keyland ui dump [--json] [--query Q] [--now TS] [--ssh]
                                                菜单栏的 view-model，没 GUI 也能看；CI 靠它验收
  keyland ui smoke [--open] [--query Q] [--click NAME] [--print-menu]
                   [--stay N] [--copy-ttl S] [--port N]
                                                渲染层的验收口：填搜索框、弹菜单、点一行都脚本化，
                                                菜单打成文本，剪贴板与审计留给外面的命令去查。
                                                --open 才真弹菜单（--stay 秒后自己收，默认 2，
                                                那段时间是给截图用的）；--click 只触发那一行的动作，
                                                要弹开着点就 --open --click 一起给

定期 job（没有队列，就一张 job 表；serve / ui run 里那个 tick 跑的是这两个）：
  keyland jobs ls [--now TS]                    排期、试了几次、上次失败的原因
  keyland jobs run [--now TS]                   把到点的 job 立刻跑一遍。到期提醒在命令行这一侧是
                                                打印出来的（真通知要跑打包好的 Keyland.app）；
                                                到期扫描 6 小时一轮、备份清理一周一轮，
                                                7 天 / 1 天 / 已过期 三档各提醒一次，不刷屏

当 OpenSSH 的 agent 用（库里 kind=ssh_key 的 ed25519 条目）：
  keyland serve &                                 # 或 keyland agent install
  eval "$(keyland ssh-sock --print-env)"          # 设 SSH_AUTH_SOCK
  ssh-add -l                                      # 看 agent 里有哪些身份
  ssh -T git@localhost                            # 签名走 agent，~/.ssh 里不落私钥
  有口令的 key 默认不出现：keyland unlock NAME 之后才会被列出来

接官方 infisical CLI（0.45.19 实测，只读）：
  keyland serve &
  eval "$(keyland url --print-env)"
  infisical secrets-manager secrets export --domain=$INFISICAL_URL_NO_UPDATE --projectId=default --env=dev --format=json
  infisical secrets-manager run --domain=$INFISICAL_URL_NO_UPDATE --projectId=default --env=dev -- printenv GITHUB_TOKEN
  注意 -o 是"输出到文件"，--format 才是格式
  keyland version

环境变量：KEYLAND_HOME 换数据目录；KEYLAND_INSECURE_KEK_FILE 把 KEK 存文件（仅开发）。
"""

let argv = Array(CommandLine.arguments.dropFirst())
let command = argv.first ?? "help"
let args = parseArgs(Array(argv.dropFirst()))
let paths = VaultPaths.resolve()
let keyProvider = KeyProviders.fromEnvironment(dataDir: paths.dir)
let bearerProvider = Bearers.fromEnvironment(dataDir: paths.dir)
if let w = keyProvider.warning { note("警告：\(w)") }

func openVault() -> Vault {
    // status 自己先判过未建库，不会走到这（见 case "status"）。
    if command != "init", !paths.isInitialized {
        fail("\(paths.dir.path) 还没建库，先跑：keyland init")
    }
    do {
        return try Vault(paths: paths, keys: keyProvider, bearers: bearerProvider)
    } catch let e as KeylandError {
        fail(e.message)
    } catch {
        fail("\(error)")
    }
}

let projectSlug = args.flag("project") ?? "default"

/// flock 的 fd。纯裸 fd，Swift 不会替我们关，进程活着锁就在；留着只为看得明白。
private var agentLockFD: Int32 = -1

/// `serve` 的启动顺序，`ui run` 也走它 —— §2 说 ".app 就是 serve 的宿主"，两种模式共用一份
/// 装配代码，省得以后只改一边（比如多开一条 socket）留下另一种模式不知道。
/// 返回 nil = 这个数据目录已经有 agent 在跑（锁没抢到），调用方自己决定怎么说。
func startRuntime(portFlag: String?) -> (vault: Vault, keyring: VaultKeyring, service: AgentService, jobs: JobRunner)? {
    let vault = openVault()
    let bearer: String
    do {
        bearer = try vault.ensureAPIBearer()
    } catch let e as KeylandError {
        fail("API bearer 拿不到：\(e.message)（跑一次 keyland init）")
    } catch {
        fail("API bearer 拿不到：\(error)")
    }
    let port = UInt16(portFlag ?? "0") ?? 0
    guard portFlag == nil || port != 0 else { fail("--port 得是 1-65535") }

    // 同一数据目录只允许一个 agent；flock 挂在 fd 上，进程死了锁自己没
    let lockFD = open(paths.lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard lockFD >= 0 else { fail("开 \(paths.lockURL.path) 失败：\(String(cString: strerror(errno)))") }
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: paths.lockURL.path)
    guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { return nil }
    agentLockFD = lockFD
    do { try paths.ensure() }
    catch let e as KeylandError { fail(e.message) }
    catch { fail("建数据目录失败：\(error)") }

    // 钥匙环是 ssh.sock 与自家面共用的：解锁一次，两边都看得见
    let keyring = VaultKeyring(vault: vault)
    keyring.onNote = { note($0) }
    let router = AgentRouter(vault: vault, bearer: bearer, keyring: keyring)
    let config = AgentService.Config(port: port, socketPath: paths.agentSocketURL.path,
                                     portFilePath: paths.portURL.path, lockPath: paths.lockURL.path,
                                     sshSocketPath: paths.sshSocketURL.path)
    let service: AgentService
    do {
        service = try AgentService(router: router, config: config, keyring: keyring)
    } catch let e as KeylandError {
        fail(e.message)
    } catch {
        fail("起监听失败：\(error)")
    }
    service.onLog = { note($0) }
    // 定期 job 的执行器。通知中心在没有 bundle id 的进程里用不了（§6.2），那种情况下退到
    // 打印 —— launchd 跑的话就落在 agent.log 里，不是静默丢掉。
    let notifier: any Notifier = CenterNotifier.available ? CenterNotifier() : PrintNotifier()
    let jobs = JobRunner(vault: vault,
                         backups: BackupStore(paths: paths, installTag: vault.installId ?? ""),
                         notifier: notifier,
                         log: { note($0) })
    return (vault, keyring, service, jobs)
}

/// `--tick` 的读法：默认 30 秒（§2），下限 1 秒是给验收用的（等半分钟才能证明 tick 会跑，
/// 那条验收就没人跑）。
private func tickSeconds(_ raw: String?) -> Int {
    guard let raw else { return 30 }
    guard let n = Int(raw), n >= 1 else { fail("--tick 要的是秒数（至少 1）") }
    return n
}

/// 定时器必须有个长命的东西拿着：`DispatchSource` 一出作用域就被释放（§14 M2 里信号源
/// 踩过同一个坑，那次的后果是 `kill -TERM` 都弄不死 agent）。
private var jobTimer: DispatchSourceTimer?

/// 给常驻进程装 job 的 tick。跑 job 这件事必须挪到 agent 那条串行队列上 —— `Vault`
/// 不加锁（§6.2），两个线程同时摸它是会出事的。
private func attachJobTick(_ runner: JobRunner, service: AgentService, interval: Int) {
    let src = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
    // 第一次不立刻跑：起进程的时候 agent 自己那摊事更要紧
    src.schedule(deadline: .now() + Double(interval), repeating: Double(interval), leeway: .seconds(2))
    src.setEventHandler {
        do { _ = try service.onWork { try runner.tick() } }
        catch { note("job 这一轮没跑成：\(error)") }
    }
    src.resume()
    jobTimer = src
}

private func detachJobTick() {
    jobTimer?.cancel()
    jobTimer = nil
}

/// 子命令都在这下面跑；顶层兜住抛出的错误，别把 Swift 的 fatal error 甩给用户看。
func dispatch() throws {
    // 多余的位置参数不该被静悄悄忽略：`add ssh X` 会默默存出一个名叫 "ssh" 的条目。
    let maxPositional = ["export": 2, "verify": 2, "project": 2, "backup": 0, "recovery": 2][command] ?? 1
    if args.positional.count > maxPositional {
        fail("\(command) 最多 \(maxPositional) 个位置参数，多出来的是「\(args.positional[maxPositional])」（名字用位置参数，其余走 --kind/--name/--value-from-*）")
    }

    switch command {
    case "help", "-h", "--help":
        out(helpText)

    case "version", "--version":
        out("keyland \(AgentRouter.version) (schema \(Vault.schemaVersion), M3)")

    case "init":
        let vault = openVault()
        do {
            try vault.ensureKEK()
        } catch let e as KeylandError {
            fail("KEK 没能落到 \(vault.kekSource)：\(e.message)")
        } catch {
            fail("KEK 没能落到 \(vault.kekSource)：\(error)")
        }
        if (try? vault.ensureProject(slug: "default")) == nil {
            fail("建 default 项目失败（库能打开但写不进去？）")
        }
        // bearer 是 HTTP 面的唯一凭据，init 就建好，省得用户第一次 serve 时才发现没钥匙串权限
        do {
            _ = try vault.ensureAPIBearer()
        } catch let e as KeylandError {
            fail("API bearer 存不进钥匙串：\(e.message)")
        } catch {
            fail("API bearer 存不进钥匙串：\(error)")
        }
        out("数据目录 \(paths.dir.path)")
        out("库      \(paths.dbPath)")
        out("KEK     \(vault.kekSource)")
        out("bearer  \(vault.bearerSource)（HTTP 面的凭据，keyland token 看）")
        out("install \(vault.installId ?? "?")")
        out("下一步：printf 'ghp_xxx' | keyland add GITHUB_TOKEN --stdin；keyland serve")

    case "status":
        // status 是只读诊断。Vault 一构造就 migrate（建表 + WAL），所以没建库时
        // 必须先判断再打印，否则"未建库"这行是自己骗自己。
        if !paths.isInitialized {
            out("数据目录 \(paths.dir.path)  （未建库）")
            out("KEK     \(keyProvider.description)")
            fail("\(paths.dir.path) 还没建库，先跑：keyland init")
        }
        let vault = openVault()
        out("数据目录 \(paths.dir.path)  （已建库）")
        out("KEK     \(vault.kekSource)")
        out("install \(vault.installId ?? "?")")
        out("条目    \(try vault.itemCount())")
        for row in try vault.countsByKind() { out("  \(row.kind)  \(row.count)") }
        var envs: [String] = []
        for row in try vault.countsByEnvironment() { envs.append("\(row.environment)=\(row.count)") }
        if !envs.isEmpty { out("环境    \(envs.joined(separator: " "))") }
        if let port = (try? vault.agentPort()) ?? nil, AgentService.probeTCP(port: port) {
            out("agent   在跑 http://127.0.0.1:\(port)（UDS \(paths.agentSocketURL.path)）")
        } else if let port = (try? vault.agentPort()) ?? nil {
            out("agent   没在跑（port 文件还写着 \(port)，是残骸）")
        } else {
            out("agent   没在跑（keyland serve）")
        }
        printSSHStatus()

    case "serve", "agent":
        // keyland agent serve / keyland serve —— 前台常驻，Ctrl-C 收
        let sub = command == "agent" ? (args.positional.first ?? "serve") : "serve"
        if sub != "serve" {
            do {
                switch sub {
                case "status":
                    out(try LaunchAgent.status(paths: paths))
                case "install":
                    // launchd 起的进程 cwd/HOME 都不一样，路径必须写死成现在这个
                    let exe = args.flag("executable") ?? CommandLine.arguments[0]
                    // launchd 起的进程看不到你的 shell env，KEK/bearer 的来源必须原样带过去，
                    // 不然装完的 agent 会去开一个空 Keychain
                    var env: [String: String] = [:]
                    for key in ["KEYLAND_HOME", "KEYLAND_INSECURE_KEK_FILE"] {
                        if let v = ProcessInfo.processInfo.environment[key], !v.isEmpty { env[key] = v }
                    }
                    out(try LaunchAgent.install(paths: paths, executable: exe, environment: env))
                case "uninstall":
                    out(try LaunchAgent.uninstall(paths: paths))
                default:
                    fail("agent 子命令不认识：\(sub)（serve / install / uninstall / status）")
                }
            } catch let e as LaunchAgent.Error {
                fail(e.message)
            } catch let e as KeylandError {
                fail(e.message)
            }
            break
        }
        guard let rt = startRuntime(portFlag: args.flag("port")) else {
            fail("这个数据目录已经有 agent 在跑了（\(paths.lockURL.path) 被锁着）；先 keyland agent status")
        }
        let service = rt.service
        out("keyland agent 起在 http://127.0.0.1:\(service.boundPort)（UDS \(paths.agentSocketURL.path)）")
        out("Infisical 兼容面：--domain http://127.0.0.1:\(service.boundPort) + INFISICAL_TOKEN=keyland token")
        out("OpenSSH agent：eval \"$(keyland ssh-sock --print-env)\"  （只签 ed25519；带口令的先 keyland unlock）")
        out("Ctrl-C 停")
        let tick = tickSeconds(args.flag("tick"))
        try service.onWork { try rt.jobs.prepare() }
        attachJobTick(rt.jobs, service: service, interval: tick)
        out("定期 job：每 \(tick) 秒扫一次 job 表（到期提醒 / 备份清理），排期看 keyland jobs ls")
        // Ctrl-C / kill / launchd bootout 都得走 stop()：撤 socket 与 port 文件，别留下没人听的 socket
        service.handleSignals()
        service.run()
        detachJobTick()
        service.stop() // 可能是信号线程先起的头，这里等它把 socket 与 port 文件收干净
        out("停了")

    case "url":
        let vault = openVault()
        let asEnv = args.bool("print-env")
        // port 文件可能是残骸（agent 被 kill -9），所以必须探活再报地址
        guard let port = (try? vault.agentPort()) ?? nil, port > 0 else {
            if !asEnv { out("(agent 没在跑：keyland serve)") }
            fail("agent 没在跑，先 keyland serve")
        }
        guard AgentService.probeTCP(port: port) else {
            if !asEnv { out("(port 文件说该在 127.0.0.1:\(port)，但连不上 —— agent 掉了，那是残骸)") }
            fail("127.0.0.1:\(port) 连不上，agent 掉了（重跑 keyland serve）")
        }
        if asEnv {
            // `eval "$(keyland url --print-env)"` 是这个模式唯一的用法：只能打 export 行。
            // 多打一行裸 URL 就会被 zsh 当命令执行（"... is a virtual file"），
            // 括号提示语同理会把 eval 打成语法错误 —— 所以失败路径一律走 fail（stderr）。
            guard let bearer = try? vault.apiBearer(), bearer.isEmpty == false else {
                fail("port 文件说 agent 在 \(port)，但钥匙串里没有 bearer（跑 keyland init）")
            }
            out("export INFISICAL_URL_NO_UPDATE=http://127.0.0.1:\(port)/api")
            out("export INFISICAL_TOKEN=\(bearer)")
        } else {
            out("http://127.0.0.1:\(port)")
        }

    case "token":
        let vault = openVault()
        do {
            let bearer: String
            if args.bool("rotate") {
                bearer = try vault.rotateAPIBearer()
                note("换了把新的 bearer；老的立刻失效，正在跑的 agent 要重启才认新的")
            } else if let existing = try vault.apiBearer() {
                bearer = existing
            } else {
                fail("还没有 bearer：跑 keyland init，或 keyland token --rotate 现生成一把")
            }
            out(bearer)
        } catch let e as KeylandError {
            fail(e.message)
        }

    case "project":
        let sub = args.need(0, "project 子命令：add / ls")
        let vault = openVault()
        switch sub {
        case "add":
            let slug = args.need(1, "SLUG")
            let p = try vault.ensureProject(slug: slug, name: args.flag("name"))
            out("\(p.slug)\t\(p.name)\t\(p.id)")
        case "ls":
            let ps = try vault.allProjects()
            let rows: [[String]] = [["SLUG", "NAME", "ID"]] + ps.map { [$0.slug, $0.name, $0.id] }
            out(columnar(rows))
        default:
            fail("project 子命令不认识：\(sub)")
        }

    case "add":
        let name = args.need(0, "条目名")
        let kindRaw = args.flag("kind") ?? "token"
        guard let kind = ItemKind(rawValue: kindRaw) else {
            fail("kind 只能是 \(ItemKind.allCases.map { $0.rawValue }.joined(separator: "/"))")
        }
        let value = readValue(args)
        var hint = args.flag("hint")
        if kind == .sshKey {
            let parsed: ParsedSSHKey
            do {
                parsed = try SSHKey.parsePrivate(value)
            } catch let e as KeylandError {
                fail(e.message)
            } catch {
                fail("私钥解析失败：\(error)")
            }
            if parsed.format == .pem {
                note("警告：老式 PEM 私钥，离线推不出公钥指纹；存下后用 keyland verify ssh --pub 对一下")
            } else if parsed.isEncrypted {
                note("提示：这把 key 自带口令（\(parsed.kdfName)/\(parsed.cipherName)），agent 默认不把它列给 ssh；要用就跑 keyland unlock \(name)")
            }
            if hint == nil { hint = parsed.fingerprint }
            out("私钥：\(parsed.keyType ?? "类型未知") \(parsed.format.rawValue) \(parsed.isEncrypted ? "带口令 " : "")\(hint ?? "无指纹")")
        }
        let vault = openVault()
        var expires: Int?
        if let e = args.flag("expires") {
            guard let ts = parseDate(e) else { fail("--expires 要 YYYY-MM-DD，例 2027-01-31") }
            expires = ts
        }
        let environment = args.flag("env") ?? Environment.default
        guard Environment.valid(environment) else { fail("--env 只能是 1-32 个小写字母/数字/_/-：\(environment)") }
        let item = try vault.addItem(slug: projectSlug, kind: kind, name: name, value: value, hint: hint,
                                     expiresAt: expires, environment: environment, actor: "cli:uid\(getuid())")
        out("已存 \(item.projectSlug)/\(item.environment)/\(item.kind.rawValue)/\(item.name) v\(item.version)（\(value.count) B）")

    case "ls":
        let vault = openVault()
        let kind: ItemKind?
        if let k = args.flag("kind") {
            guard let parsed = ItemKind(rawValue: k) else { fail("kind 不认识：\(k)") }
            kind = parsed
        } else {
            kind = nil
        }
        let items = try vault.items(slug: args.flag("project"), kind: kind, environment: args.flag("env"))
        var rows = [["KIND", "PROJECT", "ENV", "NAME", "HINT", "SIZE", "UPDATED"]]
        for it in items {
            let hint = it.publicHint ?? "-"
            let suffix = (it.expiresAt.map { $0 < Int(Date().timeIntervalSince1970) ? " EXPIRED" : " exp \(iso($0))" }) ?? ""
            rows.append([it.kind.rawValue, it.projectSlug, it.environment, it.name, hint,
                         "\(it.valueByteCount) B\(suffix)", iso(it.updatedAt)])
        }
        out(columnar(rows))

    case "get":
        let name = args.need(0, "条目名")
        let vault = openVault()
        let environment = args.flag("env")
        guard let item = try vault.item(slug: projectSlug, name: name, environment: environment) else {
            fail("\(projectSlug) 里没有 \(name)（keyland ls 看全列表；同名不同环境用 --env 指定）")
        }
        let value = try vault.reveal(item: item, actor: "cli:uid\(getuid())")
        if let dest = args.flag("out") {
            let expanded = (dest as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded)
            guard FileManager.default.createFile(atPath: expanded, contents: value, attributes: [.posixPermissions: 0o600]) else {
                fail("写 \(expanded) 失败（已存在就先删，故意不覆盖）")
            }
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            out("写了 \(expanded)（0600，\(value.count) B）")
        } else {
            FileHandle.standardOutput.write(value)
        }

    case "rm":
        let name = args.need(0, "条目名")
        let vault = openVault()
        let kind: ItemKind?
        if let k = args.flag("kind") {
            guard let parsed = ItemKind(rawValue: k) else { fail("kind 不认识：\(k)") }
            kind = parsed
        } else {
            kind = nil
        }
        guard let item = try vault.item(slug: projectSlug, name: name, kind: kind, environment: args.flag("env")) else {
            fail("\(projectSlug) 里没有 \(name)")
        }
        try vault.delete(item: item, actor: "cli:uid\(getuid())")
        out("删了 \(item.projectSlug)/\(item.kind.rawValue)/\(item.name)")

    case "export":
        let sub = args.need(0, "export 子命令：ssh")
        guard sub == "ssh" else { fail("export 只支持 ssh；token 直接 keyland get --out") }
        let name = positionalName(fallbackHint: "要导出的 ssh_key 条目名")
        let vault = openVault()
        guard let item = try vault.item(slug: projectSlug, name: name, kind: .sshKey, environment: args.flag("env")) else {
            fail("\(projectSlug) 里没有 ssh_key \(name)")
        }
        let dest = ((args.flag("dest") ?? "~/.ssh/\(item.name)") as NSString).expandingTildeInPath
        let value = try vault.reveal(item: item, actor: "cli:uid\(getuid())")
        // O_EXCL：默认拒绝覆盖已有私钥，覆盖要显式 --force；权限靠 open 的 mode + fchmod 兜住 umask 窗口
        let flags = O_WRONLY | O_CREAT | (args.bool("force") ? O_TRUNC : O_EXCL)
        let fd = open(dest, flags, mode_t(0o600))
        guard fd >= 0 else {
            let why = String(cString: strerror(errno))
            fail(errno == EEXIST ? "\(dest) 已存在，不给覆盖（要覆盖加 --force）" : "打开 \(dest) 失败：\(why)")
        }
        let written = value.withUnsafeBytes { buf in write(fd, buf.baseAddress, buf.count) }
        _ = fchmod(fd, mode_t(0o600))
        close(fd)
        guard written == value.count else { fail("写 \(dest) 不完整（\(written)/\(value.count) B）") }
        vault.recordAudit(actor: "cli:uid\(getuid())", action: AuditAction.export, project: item.projectSlug,
                          item: item.name, kind: item.kind.rawValue, ok: true, detail: "dest=\(dest) bytes=\(value.count)")
        var suffix = ""
        if args.bool("ssh-add") || args.bool("ssh-add-plain") {
            var sshAddArgs = [String]()
            if args.bool("ssh-add") { sshAddArgs.append("--apple-use-keychain") }
            sshAddArgs.append(dest)
            let r = runTool("/usr/bin/ssh-add", sshAddArgs)
            guard r.rc == 0 else { fail("ssh-add 失败（rc=\(r.rc)）：\(r.err.trimmingCharacters(in: .whitespacesAndNewlines))") }
            suffix = "，已 ssh-add\(args.bool("ssh-add") ? " --apple-use-keychain" : "")"
        }
        out("导出 \(item.projectSlug)/\(item.name) → \(dest)（0600，\(value.count) B）\(suffix)")

    case "verify":
        let sub = args.need(0, "verify 子命令：ssh")
        guard sub == "ssh" else { fail("verify 只支持 ssh") }
        let name = positionalName(fallbackHint: "要校验的 ssh_key 条目名")
        let pubRaw = requiredFlag("pub", "OpenSSH 自己算出来的公钥文件，例 ssh-keygen -y -f 私钥 > x.pub")
        let pubPath = (pubRaw as NSString).expandingTildeInPath
        guard let pubData = FileManager.default.contents(atPath: pubPath) else {
            fail("读不到 \(pubPath)")
        }
        guard let pubBlob = SSHKey.blob(fromPublicKeyLine: String(decoding: pubData, as: UTF8.self)) else {
            fail("\(pubPath) 不像一行 OpenSSH 公钥")
        }
        let vault = openVault()
        guard let item = try vault.item(slug: projectSlug, name: name, kind: .sshKey, environment: args.flag("env")) else {
            fail("\(projectSlug) 里没有 ssh_key \(name)")
        }
        let stored = try vault.reveal(item: item, actor: "cli:uid\(getuid())")
        let derived = try SSHKey.parsePrivate(stored).fingerprint
        let sshFp = SSHKey.fingerprintSHA256(blob: pubBlob)
        out("库里记的指纹   \(item.publicHint ?? "（没记）")")
        out("库里字节推的    \(derived ?? "（推不出：老式 PEM？）")")
        out("OpenSSH 算的    \(sshFp)")
        guard let storedFP = item.publicHint, let derivedFP = derived, storedFP == sshFp, derivedFP == sshFp else {
            vault.recordAudit(actor: "cli:uid\(getuid())", action: AuditAction.verify, project: item.projectSlug, item: item.name,
                              kind: item.kind.rawValue, ok: false, detail: "指纹不一致")
            fail("指纹不一致")
        }
        vault.recordAudit(actor: "cli:uid\(getuid())", action: AuditAction.verify, project: item.projectSlug, item: item.name,
                          kind: item.kind.rawValue, ok: true, detail: "指纹一致 \(sshFp)")
        out("一致 ✓")

    case "ssh-sock":
        let sock = paths.sshSocketURL.path
        guard AgentService.probeUNIX(sock) else {
            if FileManager.default.fileExists(atPath: sock) {
                fail("\(sock) 在，但没人听（agent 被 kill -9 过）；重跑 keyland serve")
            }
            fail("没有 \(sock)；先跑 keyland serve（或 keyland agent install）")
        }
        if args.bool("print-env") { out("export SSH_AUTH_SOCK=\"" + sock + "\"") } else { out(sock) }

    case "unlock", "lock":
        // 这两个命令自己不碰 KEK，口令只是转交给正在跑的 agent —— 库里那份解密由 agent 做
        // 这里 args 已经不含命令名，所以条目名是 positional[0]
        let name = args.flag("name") ?? args.need(0, "要解锁/收回的 ssh_key 条目名")
        var obj: [String: JSONValue] = ["name": .string(name)]
        if let p = args.flag("project") { obj["project"] = .string(p) }
        if let e = args.flag("env") { obj["environment"] = .string(e) }
        let path: String
        if command == "unlock" {
            obj["passphrase"] = .string(readSecretFromArgs(args, noun: "passphrase"))
            if let ttl = args.flag("ttl") {
                guard let n = Int(ttl), n > 0 else { fail("--ttl 得是正整数秒") }
                obj["ttl"] = .int(n)
            }
            path = "/v1/ssh/unlock"
        } else {
            path = "/v1/ssh/lock"
        }
        let body = Data(JSONValue.object(obj).serialized())
        let reply: UDSClient.Reply
        do {
            // bcrypt_pbkdf 是按轮数算钱的，别拿 5 s 的默认超时去卡它
            reply = try UDSClient.request(socketPath: paths.agentSocketURL.path, method: "POST",
                                          path: path, body: body, timeoutMs: 120_000)
        } catch let e as KeylandError {
            fail(e.message)
        } catch {
            fail("\(error)")
        }
        guard reply.status == 200 else { fail("agent 说（\(reply.status)）：\(reply.message)") }
        if command == "unlock" {
            let v = (try? JSON.parse(reply.body)) ?? .null
            if let exp = v["expiresAt"]?.intValue {
                out("可以签了 ✓ 到期 \(iso(exp))（到期后 agent 自己收回）")
            } else {
                out("可以签了 ✓ 到 agent 退出为止")
            }
        } else {
            let v = (try? JSON.parse(reply.body)) ?? .null
            if v["locked"]?.boolValue == true {
                out("已收回 ✓ agent 不再拿它签名")
            } else {
                out("没什么可收回：这把本来就不在 unlock 状态（没口令的 key 一直可签）")
            }
        }

    case "audit":
        let vault = openVault()
        let limit = Int(args.flag("limit") ?? "30") ?? 30
        var rows = [["WHEN", "ACTOR", "ACTION", "PROJECT", "ITEM", "KIND", "OK", "DETAIL"]]
        for r in try vault.recentAudit(limit: limit) {
            rows.append([iso(r.ts), r.actor, r.action, r.project ?? "-", r.item ?? "-", r.kind ?? "-",
                         r.ok ? "y" : "n", r.detail ?? "-"])
        }
        out(columnar(rows))

    case "backup":
        let vault = openVault()
        let store = BackupStore(paths: paths, installTag: vault.installId ?? "")
        // 口令一律不进 argv:ps 里躺着的口令等于写在备份文件旁边
        let useKEK = args.bool("from-kek")
        let key: Data
        let salt: Data?
        let rounds: UInt32
        var shown: String? // 只有 --gen-passphrase 才会把口令打出来一次
        var phrase: String? // 口令派生时留一份,交给钥匙串托管用(不进 argv、不进审计)
        if useKEK {
            key = Backup.deriveKey(kek: try vault.kek())
            salt = nil
            rounds = 0
        } else {
            let p: String
            if args.bool("gen-passphrase") {
                p = Backup.generatePassphrase()
                shown = p
            } else {
                p = readSecretFromArgs(args, noun: "passphrase")
                if let why = Backup.passphraseProblem(p) { fail(why) }
            }
            phrase = p
            // 派生用的 salt 必须就是写进头部那一串,所以在这里生成再交给 seal
            let s = Util.randomBytes(Backup.saltSize)
            rounds = Backup.defaultRounds
            key = Backup.deriveKey(passphrase: p, salt: s, rounds: rounds)
            salt = s
        }
        let manifest = try Backup.snapshot(of: vault)
        if manifest.items.isEmpty { note("库里一条都没有,这份备份是空的") }
        let bytes = try Backup.seal(manifest, key: key, kdf: useKEK ? .kekHKDF : .pbkdf2SHA512,
                                    rounds: rounds, salt: salt)
        let written: URL
        if let outRaw = args.flag("out") {
            // 显式 --out 就是"我要这个文件名",不参与 backups/ 的排序与保留
            let dest = (outRaw as NSString).expandingTildeInPath
            let fd = open(dest, O_WRONLY | O_CREAT | (args.bool("force") ? O_TRUNC : O_EXCL), mode_t(0o600))
            guard fd >= 0 else {
                let why = String(cString: strerror(errno))
                fail(errno == EEXIST
                    ? "\(dest) 已存在,不给覆盖(确实要覆盖加 --force;想按时间存就别给 --out)"
                    : "打开 \(dest) 失败:\(why)")
            }
            let n = bytes.withUnsafeBytes { write(fd, $0.baseAddress, bytes.count) }
            _ = fchmod(fd, mode_t(0o600))
            close(fd)
            guard n == bytes.count else { fail("写 \(dest) 不完整(\(n)/\(bytes.count) B)") }
            written = URL(fileURLWithPath: dest)
        } else {
            written = try store.write(bytes, prefix: "keyland")
        }
        var lines = ["备份 \(manifest.items.count) 条 → \(written.path)(\(bytes.count) B,0600)"]
        lines.append(useKEK
            ? "密钥:本机 KEK 派生(HKDF)—— 换台机器解不开,别把它当异地备份"
            : "密钥:口令派生 PBKDF2-HMAC-SHA512,\(rounds) 轮")
        if let p = shown {
            lines.append("口令(只打这一次,抄进密码管理器):\(p)")
        }
        // 口令交给系统托管:同机恢复不再问人。--no-keychain 关掉;交给 iCloud 要显式 --icloud-sync。
        if let p = phrase, !args.bool("no-keychain") {
            let rec = Recoveries.fromEnvironment(dataDir: paths.dir)
            if let w = rec.warning { note("警告：\(w)") }
            let name = args.flag("recovery") ?? Recovery.defaultName(backupFile: written.lastPathComponent)
            let sync = args.bool("icloud-sync")
            do {
                try rec.save(RecoveryEntry(name: name, passphrase: p,
                                           backupFile: written.lastPathComponent,
                                           installTag: vault.installId.map { String($0.prefix(8)) },
                                           synchronizable: sync, savedAt: Util.now()))
                lines.append(sync
                    ? "口令也托管了:\(name) → \(rec.description),并交给 iCloud 钥匙串同步(端到端加密,新机器上能不能拿到取决于你的 Apple ID)"
                    : "口令也托管了:\(name) → \(rec.description)(不进 iCloud ⇒ 换机器还是得靠口令本身)")
            } catch let e as KeylandError {
                note("口令没能托管:\(e.message)\n  备份文件本身没问题;自己把口令抄到安全的地方,否则这份备份只有握着口令的人才解得开")
            }
        } else if !useKEK {
            lines.append("口令没记在 keyland 里。忘了就谁也解不开这份备份,包括 keyland 自己。")
        }
        if args.flag("out") == nil {
            let keep = Int(args.flag("keep") ?? "\(BackupRetention.local)") ?? BackupRetention.local
            let cloudKeep = Int(args.flag("cloud-keep") ?? "\(BackupRetention.cloud)") ?? BackupRetention.cloud
            if args.bool("cloud") {
                if let cloud = try store.copyToCloud(written, keep: cloudKeep) {
                    lines.append("也放进 iCloud Drive 了:\(cloud.path)(云端留 \(cloudKeep) 份)")
                } else {
                    note("这台机器没有 iCloud Drive 容器,只留了本地那份")
                }
            }
            let gone = try store.prune(keepLocal: keep, keepCloud: cloudKeep)
            lines.append("本地留 \(keep) 份,这次清掉 \(gone.count) 份最旧的")
        }
        vault.recordAudit(actor: "cli:uid\(getuid())", action: AuditAction.backup, project: nil, item: nil, kind: nil,
                          ok: true,
                          detail: "\(manifest.items.count) 条 kdf=\(useKEK ? "kek" : "pbkdf2:\(rounds)") file=\(written.lastPathComponent)")
        out(lines.joined(separator: "\n"))

    case "restore":
        let raw = args.need(0, "备份文件路径(.klb)")
        let src = (raw as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: src) else { fail("没有这个文件:\(src)") }
        let vault = openVault()
        // iCloud 上可能只是个占位,先确保真落到盘上再读
        do { try BackupStore.ensureDownloaded(URL(fileURLWithPath: src)) } catch let e as KeylandError { fail(e.message) }
        guard let bytes = FileManager.default.contents(atPath: src) else { fail("读不到 \(src)") }
        let params: (kdf: BackupKDF, rounds: UInt32, salt: Data)
        do { params = try Backup.parameters(of: bytes) } catch let e as KeylandError { fail(e.message) }
        let key: Data
        var keySource = "kek"
        if params.kdf == .kekHKDF {
            key = Backup.deriveKey(kek: try vault.kek())
        } else {
            // 口令来源:显式给的 > 本机托管的 > 问用户。用了托管的要说出来,不能悄悄用。
            let rec = Recoveries.fromEnvironment(dataDir: paths.dir)
            let stem = URL(fileURLWithPath: src).lastPathComponent
            let picked: (value: String, source: Recovery.Source)?
            do {
                picked = try Recovery.passphrase(explicit: peekSecretFromArgs(args, noun: "passphrase"),
                                                 from: rec, backupFile: stem, name: args.flag("recovery"))
            } catch let e as KeylandError { fail(e.message) }
            let phrase: String
            if let p = picked {
                phrase = p.value
                switch p.source {
                case .provided: keySource = "provided"
                case .stored(let name):
                    keySource = "stored:\(name)"
                    note("用了本机托管的口令:\(name)(\(rec.description))。要改用手里的口令:--stdin / --passphrase-from-file P")
                }
            } else {
                phrase = readSecretFromArgs(args, noun: "passphrase")
                keySource = "provided"
            }
            key = Backup.deriveKey(passphrase: phrase, salt: params.salt, rounds: params.rounds)
        }
        let manifest: BackupManifest
        do { manifest = try Backup.open(bytes, key: key) } catch let e as KeylandError { fail(e.message) }
        if manifest.installId != (vault.installId ?? "") {
            note("这份备份来自另一次装机(install \(manifest.installId.prefix(8))),恢复就是把那边的条目搬进这个库")
        }
        let mode: Backup.RestoreMode = args.bool("replace") ? .replace : .merge
        if mode == .replace, !args.bool("yes") {
            fail("--replace 会先把库里所有条目删掉再写。想清楚加 --yes;先想看看结果就跑 --dry-run")
        }
        let report: Backup.RestoreReport
        do { report = try Backup.restore(manifest, into: vault, mode: mode, dryRun: args.bool("dry-run")) }
        catch let e as KeylandError { fail(e.message) }
        let label = report.dryRun ? "试演(库没动):" : (mode == .replace ? "重建:" : "合并:")
        var lines = ["\(label)备份 \(manifest.items.count) 条 → 写入 \(report.written),"
            + "跳过 \(report.skipped),冲突 \(report.conflicts.count)"]
        if !report.conflicts.isEmpty {
            lines.append("冲突的这几条库里原有值保持不动(merge 不覆盖):")
            lines.append(contentsOf: report.conflicts.map { "  \($0)" })
        }
        if !report.dryRun {
            lines.append("动手前给库留了一份:在 \(paths.backupsDir.path) 里找 pre-restore-*.klb")
        }
        vault.recordAudit(actor: "cli:uid\(getuid())", action: AuditAction.restore, project: nil, item: nil, kind: nil,
                          ok: true,
                          detail: "\(report.dryRun ? "dry-run " : "")\(manifest.items.count) 条"
                              + " mode=\(mode == .replace ? "replace" : "merge")"
                              + " kdf=\(params.kdf == .kekHKDF ? "kek" : "pbkdf2") key=\(keySource)"
                              + " 写入\(report.written) 跳过\(report.skipped) 冲突\(report.conflicts.count)"
                              + " file=\(URL(fileURLWithPath: src).lastPathComponent)")
        out(lines.joined(separator: "\n"))

    case "recovery":
        let rec = Recoveries.fromEnvironment(dataDir: paths.dir)
        if let w = rec.warning { note("警告：\(w)") }
        let sub = args.positional.isEmpty ? "ls" : args.positional[0]
        guard ["ls", "show", "rm"].contains(sub) else {
            fail("recovery 不认识子命令「\(sub)」:ls(列表)/ show NAME(打印口令)/ rm NAME(删掉)")
        }
        if sub == "rm" {
            let name = args.need(1, "要删掉的条目名(keyland recovery 先看列表)")
            let gone = ((try? rec.delete(name: name)) ?? false)
            guard gone else { fail("\(rec.description) 里没有名叫「\(name)」的条目") }
            recordRecoveryAudit("rm \(name)")
            out("删了 \(rec.description) 里的 \(name)。备份文件还在你手里,口令删掉不影响它 —— 只是以后得你自己报口令了")
        } else if sub == "show" {
            let name = args.need(1, "条目名")
            let found = (try? rec.read(name: name)) ?? nil
            guard let entry = found else { fail("\(rec.description) 里没有名叫「\(name)」的条目") }
            recordRecoveryAudit("show \(name) file=\(entry.backupFile ?? "-")")
            out(entry.passphrase)
        } else {
            let all = (try? rec.list()) ?? []
            if all.isEmpty {
                out("本机没托管任何恢复口令(\(rec.description))。keyland backup 之后自动进来;--no-keychain 会跳过这一步。")
            } else {
                let f = DateFormatter()
                f.dateFormat = "yyyy-MM-dd HH:mm"
                var rows = [["NAME", "BACKUP FILE", "INSTALL", "SAVED", "SYNC"]]
                for e in all {
                    rows.append([e.name, e.backupFile ?? "-", e.installTag ?? "-",
                                 f.string(from: Date(timeIntervalSince1970: TimeInterval(e.savedAt))),
                                 e.synchronizable ? "iCloud" : "本机"])
                }
                out(columnar(rows))
            }
        }

    case "jobs":
        // 定期 job（§2）。`serve` / `ui run` 里那个 tick 跑的就是这一套；这里给的是能手跑、
        // 能在 CI 里钉住的那一面。不抢 flock：同一数据目录里多个进程同时醒着是允许的，
        // 谁把那一行从 pending 改成 running 谁跑（Jobs.swift）。
        let vault = openVault()
        let sink = CollectedNotifier()
        let runner = JobRunner(vault: vault,
                               backups: BackupStore(paths: paths, installTag: vault.installId ?? ""),
                               notifier: sink,
                               log: { _ in })   // tick 把行返回给我们了，别再从 note() 重复打一遍
        let sub = args.positional.first ?? "ls"
        let now = args.flag("now").flatMap { Int($0) } ?? Util.now()
        switch sub {
        case "ls":
            try runner.prepare(now: now)
            var rows = [["KIND", "STATUS", "RUN AT", "ATTEMPTS", "LAST ERROR"]]
            for j in try vault.allJobs() {
                rows.append([j.kindRaw, j.status.rawValue, iso(j.runAt), String(j.attempts), j.lastError ?? "-"])
            }
            out(columnar(rows))
        case "run":
            try runner.prepare(now: now)
            let lines = try runner.tick(now: now)
            if lines.isEmpty {
                let next = try vault.allJobs().map(\.runAt).min()
                out("没有到点的 job" + (next.map { "，下一次排在 \(iso($0))" } ?? ""))
            } else {
                out(lines.joined(separator: "\n"))
            }
            // 通知中心在没有 bundle id 的地方用不了，所以命令行这一侧就是把该发的打出来
            for n in sink.collected { out("通知「\(n.title)」 \(n.body)") }
        default:
            fail("jobs 子命令不认识：\(sub)（ls / run）")
        }

    case "ui":
        let sub = args.positional.first ?? "dump"
        if sub == "run" {
            // 菜单栏就是 serve 的宿主（§2）：一个进程里既有三条 accept 线程也有 NSStatusItem。
            guard let rt = startRuntime(portFlag: args.flag("port")) else {
                fail("这个数据目录已经有 agent 在跑了（\(paths.lockURL.path) 被锁着）。"
                     + "菜单栏要独占它：先 keyland agent uninstall，或者只跑菜单栏、别再跑 headless serve")
            }
            let ttl = Int(args.flag("copy-ttl") ?? "15") ?? -1
            guard ttl >= 0 else { fail("--copy-ttl 要的是秒数（0 = 不清剪贴板）") }
            let controller = MenuBarController(vault: rt.vault, keyring: rt.keyring, service: rt.service,
                                              dataDir: paths.dir, copyTTL: ttl)
            out("菜单栏起来了：http://127.0.0.1:\(rt.service.boundPort)　UDS \(paths.agentSocketURL.path)")
            out("图标在屏幕右上角；Ctrl-C 或菜单里「退出」停。SSH_AUTH_SOCK：eval \"$(keyland ssh-sock --print-env)\"")
            let tick = tickSeconds(args.flag("tick"))
            try rt.service.onWork { try rt.jobs.prepare() }
            attachJobTick(rt.jobs, service: rt.service, interval: tick)
            if !CenterNotifier.available {
                // §6.2：裸二进制拿不到通知授权。不装死，也不静默 no-op —— 菜单里明写一行
                controller.notices = ["通知不可用：到期提醒只能打印，真通知要跑打包好的 Keyland.app"]
            }
            // Ctrl-C / kill 也要走 stop()，别留下没人听的 socket（和 serve 同一个理由）
            rt.service.handleSignals()
            Thread.detachNewThread { rt.service.run(); rt.service.stop() }
            controller.start()   // 主线程交给 AppKit，一直不返回
            detachJobTick()
        } else if sub == "smoke" {
            // 渲染层的验收口。菜单栏的东西平时只能靠眼睛，而这个进程可能连屏幕录制权限都没有
            // （CI 里更是没屏幕）：smoke 把同样的动作脚本化 —— 填搜索框、弹菜单、点某一行 ——
            // 然后把 NSMenu 打成文本、把剪贴板与审计留给外面的命令去查。
            guard let rt = startRuntime(portFlag: args.flag("port")) else {
                fail("这个数据目录已经有 agent 在跑了（\(paths.lockURL.path) 被锁着）")
            }
            let ttl = Int(args.flag("copy-ttl") ?? "15") ?? -1
            guard ttl >= 0 else { fail("--copy-ttl 要的是秒数（0 = 不清剪贴板）") }
            let stay = Int(args.flag("stay") ?? "0") ?? -1
            guard stay >= 0 else { fail("--stay 要的是秒数（菜单开着等多久再退，给截图用）") }
            let controller = MenuBarController(vault: rt.vault, keyring: rt.keyring, service: rt.service,
                                              dataDir: paths.dir, copyTTL: ttl)
            let q = args.flag("query")
            let click = args.flag("click")
            let open = args.bool("open")
            let printMenu = args.bool("print-menu")
            controller.start {
                if let q { controller.setQuery(q) }
                if printMenu { out("菜单（未弹开）：\n" + controller.menuDump()) }
                if let click {
                    out("点 \(click)：" + (controller.clickRow(named: click) ? "已触发" : "菜单里没有这一行"))
                }
                if open {
                    // 菜单一弹开 AppKit 就进模态事件跟踪，`asyncAfter` 不跑，所以后头这几步都
                    // 得挂 common 模式的 timer；`openMenu()` 自己会卡在模态里，直到那个
                    // terminate 的 timer 把它收场。hold 的秒数就是留给外面 screencapture 的窗口。
                    let hold = max(stay, 2)
                    controller.delay(0.5) { out("搜索框拿到键盘：\(controller.searchIsFocused())") }
                    controller.delay(Double(hold)) { controller.terminate() }
                    controller.openMenu()
                } else if ttl > 0 {
                    // 进程点完就退的话，剪贴板那个定时清理根本没机会跑 —— 活着等它落刀
                    controller.delay(Double(ttl) + 1) { controller.terminate() }
                } else {
                    controller.terminate()
                }
            }
            out("smoke 停了")
        } else if sub == "dump" || args.positional.isEmpty {
            // 菜单栏的 view-model。GUI 没起来时也能看：这就是「列表 / 搜索 / 到期」三件事的
            // 无头验收口（§6.2）—— CI 里没屏幕，靠它判 UI 逻辑对不对。
            let vault = openVault()
            let now = args.flag("now").flatMap { Int($0) } ?? Util.now()
            if let raw = args.flag("now"), Int(raw) == nil { fail("--now 要的是 unix 秒：\(raw)") }
            // --ssh 才问 ssh 状态：SSHKeyring.status() 会顺手把过了 TTL 的 unlock 收掉
            // （跟 agent 的周期清理是同一个函数），所以不加 flag 就不碰那部分状态。
            let keyring = args.bool("ssh") ? VaultKeyring(vault: vault) : nil
            let model = try MenuModel.build(vault: vault, keyring: keyring, now: now,
                                           query: args.flag("query"))
            if args.bool("json") {
                out(String(decoding: model.json.serialized(pretty: true), as: UTF8.self))
            } else {
                out(model.text)
            }
        } else {
            fail("ui 只认 dump / run / smoke（keyland help）")
        }

    default:
        fail("命令不认识：\(command)（keyland help）")
    }
}

do {
    try dispatch()
} catch let e as KeylandError {
    fail(e.message)
} catch {
    fail("\(error)")
}
