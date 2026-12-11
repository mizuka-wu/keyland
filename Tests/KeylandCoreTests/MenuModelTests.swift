import XCTest
@testable import KeylandCore

/// 菜单栏 view-model（DESIGN §6.2）。这份逻辑是 UI 的全部实质内容：列表、搜索、到期。
/// GUI 起来以后验收还是跑这些断言 —— 屏幕上的东西由 `keyland ui dump` 打同一份数据。
final class MenuModelTests: XCTestCase {
    private var dirs: [URL] = []
    private let kekBytes = Data((0..<32).map { UInt8($0 &+ 11) })
    private let marker = "MARKER-VALUE-4d1e8c07-must-not-reach-menu"
    private let now = 1_800_000_000   // 2026-12-21 前后，钉死即可，值本身不重要

    private func makeVault() throws -> Vault {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keyland-menu-test-\(UUID().uuidString)")
        dirs.append(dir)
        return try Vault(paths: VaultPaths(dir: dir), keys: StaticKEKProvider(kek: kekBytes))
    }

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
    }

    // MARK: - 到期判定

    func testExpiryStatesAndBoundaries() {
        let w = Expiry.soonSeconds
        XCTAssertEqual(Expiry.state(nil, now: now), .none, "没设时间就是永不过期")
        XCTAssertEqual(Expiry.state(now - 1, now: now), .expired)
        XCTAssertEqual(Expiry.state(now, now: now), .expired, "正好等于 now 算已过期，不留暧昧")
        XCTAssertEqual(Expiry.state(now + w, now: now), .dueSoon, "窗口边界当天算将到期")
        XCTAssertEqual(Expiry.state(now + w + 1, now: now), .ok)
        XCTAssertEqual(Expiry.state(now + w + 1, now: now, window: w + 1), .dueSoon, "窗口可窄可宽，判定只这一处")
    }

    func testExpiryDescribeText() {
        XCTAssertEqual(Expiry.describe(nil, now: now), "不过期")
        XCTAssertEqual(Expiry.describe(now - 3 * 86400, now: now), "已过期 3 天")
        XCTAssertEqual(Expiry.describe(now + 3600 + 60, now: now), "还剩 1 小时")
        XCTAssertEqual(Expiry.describe(now + 50, now: now), "还剩 50 秒")
        XCTAssertTrue(Expiry.describe(now + 40 * 86400, now: now).hasPrefix("有效期到 "),
                      "远的走绝对时间：\(Expiry.describe(now + 40 * 86400, now: now))")
    }

    // MARK: - 列表与分组

    func testGroupsOrderAndExpiringList() throws {
        let vault = try makeVault()
        try vault.ensureProject(slug: "default", name: "个人")
        try vault.ensureProject(slug: "work", name: "工作")
        try vault.addItem(slug: "default", kind: .token, name: "ZZZ_TOKEN", value: Data("z".utf8))
        try vault.addItem(slug: "default", kind: .token, name: "AAA_TOKEN", value: Data("a".utf8),
                          environment: "prod")
        try vault.addItem(slug: "default", kind: .token, name: "AAA_TOKEN", value: Data("b".utf8),
                          environment: "dev")
        // 过期时间故意倒着插，看 expiring 是不是按时间升序
        try vault.addItem(slug: "work", kind: .token, name: "SOON_30D", value: Data("x".utf8),
                          expiresAt: now - 30 * 86400)
        try vault.addItem(slug: "work", kind: .token, name: "SOON_2D", value: Data("y".utf8),
                          expiresAt: now + 2 * 86400)
        try vault.addItem(slug: "work", kind: .secret, name: "FAR", value: Data("w".utf8),
                          expiresAt: now + 400 * 86400)

        let m = try MenuModel.build(vault: vault, now: now)
        XCTAssertEqual(m.totalItems, 6)
        XCTAssertEqual(m.matchedItems, 6, "没查询时命中数等于总数")
        XCTAssertNil(m.query)
        XCTAssertEqual(m.groups.map(\.projectSlug), ["default", "work"], "组按 slug 排")
        XCTAssertEqual(m.groups[0].projectName, "个人", "显示名用项目名，不是 slug")
        XCTAssertEqual(m.groups[1].projectName, "工作")
        XCTAssertEqual(m.groups[0].rows.map(\.name), ["AAA_TOKEN", "AAA_TOKEN", "ZZZ_TOKEN"])
        XCTAssertEqual(m.groups[0].rows.map(\.environment), ["dev", "prod", "dev"],
                       "同名条目按环境排，别把 dev/prod 混在一起")
        XCTAssertEqual(m.expiring.map(\.name), ["SOON_30D", "SOON_2D"], "过期与将到期一起，按时间升序")
        XCTAssertEqual(m.expiring.map(\.expiry), [.expired, .dueSoon])
        XCTAssertEqual(Expiry.describe(m.expiring[1].expiresAt, now: now), "还剩 2 天")
    }

    // MARK: - 搜索

    func testSearchMatchesNameHintAndProjectName() throws {
        let vault = try makeVault()
        try vault.ensureProject(slug: "work", name: "工作")
        try vault.addItem(slug: "work", kind: .token, name: "GITHUB_TOKEN", value: Data("v".utf8),
                          hint: "ghp_abc")
        try vault.addItem(slug: "work", kind: .secret, name: "DB_URL", value: Data("v".utf8),
                          environment: "staging")

        // 用户记的是项目显示名，不是 slug
        XCTAssertEqual(try MenuModel.build(vault: vault, now: now, query: "工作").matchedItems, 2)
        // 多词是 AND，且跨字段
        let two = try MenuModel.build(vault: vault, now: now, query: "ghp github")
        XCTAssertEqual(two.matchedItems, 1)
        XCTAssertEqual(two.groups.first?.rows.first?.name, "GITHUB_TOKEN")
        // 大小写不敏感、kind 也能搜
        XCTAssertEqual(try MenuModel.build(vault: vault, now: now, query: "SECRET").matchedItems, 1)
        XCTAssertEqual(try MenuModel.build(vault: vault, now: now, query: "staging db").matchedItems, 1)
        // 命中不到不能把总数改掉
        let none = try MenuModel.build(vault: vault, now: now, query: "不可能存在的名字")
        XCTAssertEqual(none.matchedItems, 0)
        XCTAssertEqual(none.totalItems, 2, "总数是库里的总数")
        XCTAssertTrue(none.groups.isEmpty)
        XCTAssertTrue(none.text.contains("没有匹配"), none.text)
    }

    func testEmptyQueryNormalizesToNil() throws {
        let vault = try makeVault()
        let m = try MenuModel.build(vault: vault, now: now, query: "")
        XCTAssertNil(m.query, "空串别当成一个查询条件")
        XCTAssertEqual(m.matchedItems, 0)
    }

    // MARK: - 不解密

    /// 列表解密切密文长度就够了（`Item.valueByteCount`）。这条断言看的是：
    /// view-model 的两条出口（文本与 JSON）里都不许出现明文。
    func testDumpNeverCarriesPlaintext() throws {
        let vault = try makeVault()
        try vault.addItem(slug: "default", kind: .token, name: "TOKEN", value: Data(marker.utf8),
                          hint: "sha256:cafe")
        let m = try MenuModel.build(vault: vault, now: now)
        let json = String(decoding: m.json.serialized(), as: UTF8.self)
        XCTAssertFalse(m.text.contains(marker), "文本出口漏了明文")
        XCTAssertFalse(json.contains(marker), "JSON 出口漏了明文")
        XCTAssertTrue(m.text.contains("sha256:cafe"), "hint 是给 UI 看的，该在")
        XCTAssertEqual(m.groups[0].rows[0].bytes, marker.utf8.count, "字节数=明文长度（密文减 16 B tag）")
    }

    // MARK: - ssh 状态拼接

    func testSSHStateOnlyAttachesToSSHKeys() throws {
        let vault = try makeVault()
        // 一条不是私钥的 ssh_key：真实存在的状态（reason 由 SSHKeyring 给），
        // 用它就不必在单测里跑一次 bcrypt
        try vault.addItem(slug: "default", kind: .sshKey, name: "GH", value: Data("不是私钥".utf8))
        try vault.addItem(slug: "default", kind: .token, name: "TOKEN", value: Data("v".utf8))

        let withoutSSH = try MenuModel.build(vault: vault, now: now)
        XCTAssertEqual(withoutSSH.sshTotal, 0, "不传 keyring 就不该编 ssh 数字")
        XCTAssertNil(withoutSSH.groups[0].rows.first { $0.name == "GH" }?.sshUsable,
                     "没问 ssh 状态时是 nil，不是 false")

        let withSSH = try MenuModel.build(vault: vault, keyring: VaultKeyring(vault: vault), now: now)
        XCTAssertEqual(withSSH.sshTotal, 1, "只有 kind=ssh_key 算 ssh 身份")
        XCTAssertEqual(withSSH.sshLocked, 1)
        guard let gh = withSSH.groups[0].rows.first(where: { $0.name == "GH" }) else {
            return XCTFail("少了一行")
        }
        XCTAssertEqual(gh.sshUsable, false)
        XCTAssertEqual(gh.sshReason, "存的值不是一把私钥")
        XCTAssertNil(withSSH.groups[0].rows.first(where: { $0.name == "TOKEN" })?.sshUsable,
                     "token 行不带 ssh 状态，免得 UI 把它显示成「不能用」")
        XCTAssertTrue(withSSH.text.contains("不能签：存的值不是一把私钥"), withSSH.text)
    }
}
