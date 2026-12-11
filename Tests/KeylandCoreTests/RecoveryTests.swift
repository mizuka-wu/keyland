import XCTest
@testable import KeylandCore

/// 恢复口令托管。走 `FileRecoveryStore`（CI 里没钥匙串可用），
/// 但真正要保证的是那几条语义:谁优先、按什么找回来、存的口令真解得开容器。
final class RecoveryTests: XCTestCase {
    private var dir: URL!
    private let phrase = "一条至少二十个字符的口令用来派生密钥"
    private let file = "keyland-20261211T020155Z-033e9c49.klb"
    private var entryName: String { Recovery.defaultName(backupFile: file) }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("kl-recovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func store() -> FileRecoveryStore { FileRecoveryStore(dataDir: dir) }

    private func entry(_ name: String, _ phrase: String, file: String? = nil, tag: String? = nil,
                       at savedAt: Int = 1_000) -> RecoveryEntry {
        RecoveryEntry(name: name, passphrase: phrase, backupFile: file, installTag: tag, savedAt: savedAt)
    }

    func testDefaultNameAndInstallTag() {
        XCTAssertEqual(entryName, "keyland-20261211T020155Z-033e9c49")
        XCTAssertEqual(Recovery.installTag(ofBackupFile: file), "033e9c49")
        // --out 起的名字没有 8 位十六进制尾段 ⇒ 不该瞎猜一个 tag
        XCTAssertNil(Recovery.installTag(ofBackupFile: "my-backup.klb"))
        XCTAssertNil(Recovery.installTag(ofBackupFile: "nohyphen.klb"), "8 个字母不是装机 tag")
        XCTAssertNil(Recovery.installTag(ofBackupFile: "toolong123.klb"))
        // 手工改名但留着尾段 ⇒ 还能认出来;大小写不敏感
        XCTAssertEqual(Recovery.installTag(ofBackupFile: "周五那份-033E9C49.klb"), "033e9c49")
    }

    func testSaveAndFindByFileNameThenByTag() throws {
        let s = store()
        try s.save(entry(entryName, phrase, file: file, tag: "033e9c49"))

        XCTAssertEqual(try s.find(backupFile: file, installTag: "033e9c49")?.passphrase, phrase)
        // 文件被改名后按装机 tag 仍该找得回
        XCTAssertEqual(try s.find(backupFile: nil, installTag: "033e9c49")?.name, entryName)
        // 别的备份不该串台
        XCTAssertNil(try s.find(backupFile: "keyland-20261211T030155Z-aaaa1111.klb", installTag: "aaaa1111"))
        // tag 都不认识 ⇒ nil,让调用方去问用户要口令
        XCTAssertNil(try s.find(backupFile: "随手起的名字.klb", installTag: nil))
    }

    func testSameNameOverwritesAndListIsNewestFirst() throws {
        let s = store()
        try s.save(entry(entryName, "第一次的口令aaaaaaaaaaaaaaaaaaaa", file: file, tag: "033e9c49", at: 100))
        try s.save(entry("别的条目bbbbbbbbbbbbbbbbbbbb", "另一条口令bbbbbbbbbbbbbbbbbb", at: 300))
        try s.save(entry(entryName, "重备份后的口令cccccccccccccc", file: file, tag: "033e9c49", at: 200))

        let all = try s.list()
        XCTAssertEqual(all.map(\.name), ["别的条目bbbbbbbbbbbbbbbbbbbb", entryName])   // 新的在前
        XCTAssertEqual(all.count, 2, "同名条目必须覆盖,不能攒成一串口令账单")
        XCTAssertEqual(try s.read(name: entryName)?.passphrase, "重备份后的口令cccccccccccccc")
    }

    func testDeleteRemovesOnlyThatEntry() throws {
        let s = store()
        try s.save(entry("条目aaaaaaaaaaaaaaaaaaaaaa", "口令aaaaaaaaaaaaaaaaaaaaaaaa", at: 100))
        try s.save(entry("条目bbbbbbbbbbbbbbbbbbbbbb", "口令bbbbbbbbbbbbbbbbbbbbbbbb", at: 200))
        XCTAssertTrue(try s.delete(name: "条目aaaaaaaaaaaaaaaaaaaaaa"))
        XCTAssertFalse(try s.delete(name: "条目aaaaaaaaaaaaaaaaaaaaaa"), "删不存在的条目要说清楚,别假装成功")
        XCTAssertEqual(try s.list().map(\.name), ["条目bbbbbbbbbbbbbbbbbbbbbb"])
    }

    /// 存的是明文口令,文件权限必须跟 bearer.key / kek 文件一个标准。
    func testStoreFileIsOwnerOnly() throws {
        let s = store()
        try s.save(entry(entryName, phrase, file: file, tag: "033e9c49"))
        let mode = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(Recovery.fileName).path)[.posixPermissions] as? mode_t
        XCTAssertEqual(mode, 0o600)
    }

    func testPassphrasePrecedence() throws {
        let s = store()
        try s.save(entry(entryName, phrase, file: file, tag: "033e9c49"))

        // 用户明说了要用自己手里的口令 ⇒ 不能被托管条目抢走
        let given = try Recovery.passphrase(explicit: "用户手里的口令dddddddddddddd", from: s, backupFile: file, name: nil)
        XCTAssertEqual(given?.value, "用户手里的口令dddddddddddddd")
        XCTAssertEqual(given?.source, .provided)

        let stored = try Recovery.passphrase(explicit: nil, from: s, backupFile: file, name: nil)
        XCTAssertEqual(stored?.value, phrase)
        XCTAssertEqual(stored?.source, .stored(entryName))

        // --recovery NAME 点名,比按文件名猜更准
        let named = try Recovery.passphrase(explicit: nil, from: s, backupFile: nil, name: entryName)
        XCTAssertEqual(named?.source, .stored(entryName))

        XCTAssertThrowsError(try Recovery.passphrase(explicit: nil, from: s, backupFile: nil, name: "没这么一条"))

        XCTAssertNil(try Recovery.passphrase(explicit: nil, from: FileRecoveryStore(dataDir: dir.appendingPathComponent("空的")),
                                             backupFile: file, name: nil))
    }

    /// 托管回来的口令必须就是当时派生用的那一串:多个换行、少个字节都会解不开,而这只有真 round-trip 才暴露。
    func testHostedPassphraseOpensTheContainerItCameFrom() throws {
        let paths = VaultPaths(dir: dir.appendingPathComponent("库"))
        let vault = try Vault(paths: paths,
                              keys: StaticKEKProvider(kek: Data((0..<32).map { UInt8($0 &+ 7) })))
        _ = try vault.addItem(slug: "work", kind: .token, name: "GITHUB_TOKEN", value: Data("ghp_abcdef".utf8))

        let salt = Util.randomBytes(Backup.saltSize)
        let rounds: UInt32 = 1_000 // 功能测试不磨 60 万轮
        let key = Backup.deriveKey(passphrase: phrase, salt: salt, rounds: rounds)
        let bytes = try Backup.seal(try Backup.snapshot(of: vault), key: key, kdf: .pbkdf2SHA512,
                                    rounds: rounds, salt: salt)

        let s = store()
        try s.save(entry(entryName, phrase, file: file, tag: "033e9c49"))
        let picked = try XCTUnwrap(Recovery.passphrase(explicit: nil, from: s, backupFile: file, name: nil))
        XCTAssertEqual(picked.source, .stored(entryName))

        let params = try Backup.parameters(of: bytes)
        let opened = try Backup.open(bytes, key: Backup.deriveKey(passphrase: picked.value,
                                                                  salt: params.salt, rounds: params.rounds))
        XCTAssertEqual(opened.items.map { $0.name }, ["GITHUB_TOKEN"])
    }
}
