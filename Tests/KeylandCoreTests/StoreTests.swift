import XCTest
import Foundation
import KeylandCore
@testable import KeylandCore

final class StoreTests: XCTestCase {
    private var dirs: [URL] = []
    private let kekBytes = Data((0..<32).map { UInt8($0 &+ 7) })
    private let marker = "MARKER-PLAINTEXT-9f3a27c1-must-not-hit-disk"

    private func makePaths() -> VaultPaths {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keyland-test-\(UUID().uuidString)")
        dirs.append(dir)
        return VaultPaths(dir: dir)
    }

    private func makeVault(_ paths: VaultPaths) throws -> Vault {
        try Vault(paths: paths, keys: StaticKEKProvider(kek: kekBytes))
    }

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
    }

    func testAddThenRevealAfterReopen() throws {
        let paths = makePaths()
        let vault = try makeVault(paths)
        try vault.addItem(slug: "default", kind: .token, name: "GITHUB_TOKEN", value: Data(marker.utf8),
                          hint: "sha256:deadbeef")
        // 换实例（模拟进程重启）后必须还能取回
        let reopened = try makeVault(paths)
        guard let item = try reopened.item(slug: "default", name: "GITHUB_TOKEN") else {
            return XCTFail("重启后读不到条目")
        }
        XCTAssertEqual(item.kind, .token)
        XCTAssertEqual(item.version, 1)
        XCTAssertEqual(item.publicHint, "sha256:deadbeef")
        XCTAssertEqual(try reopened.plaintext(of: item), Data(marker.utf8))
    }

    /// M0 的核心断言：明文（含条目值）在库文件与 WAL 里都不该出现。
    func testPlaintextNeverHitsDiskFiles() throws {
        let paths = makePaths()
        let vault = try makeVault(paths)
        try vault.addItem(slug: "default", kind: .secret, name: "API_KEY", value: Data(marker.utf8))
        try vault.addItem(slug: "default", kind: .token, name: "SECOND", value: Data("\(marker)-2".utf8))
        _ = try vault.reveal(item: vault.item(slug: "default", name: "API_KEY")!)

        var haystack = Data()
        let fm = FileManager.default
        for name in ["vault.db", "vault.db-wal", "vault.db-shm"] {
            if let d = fm.contents(atPath: paths.dir.appendingPathComponent(name).path) { haystack.append(d) }
        }
        XCTAssertFalse(haystack.isEmpty, "至少要读到库文件本体")
        XCTAssertNil(haystack.range(of: Data(marker.utf8)), "vault 文件里出现了明文")
        XCTAssertNil(haystack.range(of: Data("\(marker)-2".utf8)))
    }

    func testDirIsPrivate() throws {
        let paths = makePaths()
        _ = try makeVault(paths)
        let attrs = try FileManager.default.attributesOfItem(atPath: paths.dir.path)
        let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
        XCTAssertEqual(mode & 0o077, 0, "数据目录不该给组/其他人任何权限，实际 \(String(mode, radix: 8))")
    }

    func testDuplicateNameRejected() throws {
        let vault = try makeVault(makePaths())
        try vault.addItem(slug: "default", kind: .token, name: "DUP", value: Data("a".utf8))
        XCTAssertThrowsError(try vault.addItem(slug: "default", kind: .token, name: "DUP", value: Data("b".utf8)))
        // 不同 kind 允许同名（ssh key 与 token 名字撞车很正常）
        XCTAssertNoThrow(try vault.addItem(slug: "default", kind: .secret, name: "DUP", value: Data("c".utf8)))
    }

    func testEmptyValueRejected() throws {
        let vault = try makeVault(makePaths())
        XCTAssertThrowsError(try vault.addItem(slug: "default", kind: .token, name: "EMPTY", value: Data()))
    }

    func testInvalidSlugRejected() throws {
        let vault = try makeVault(makePaths())
        for bad in ["", "UPPER", "-lead", "with space", String(repeating: "a", count: 64)] {
            XCTAssertThrowsError(try vault.ensureProject(slug: bad), "slug \(bad) 不该通过")
        }
        XCTAssertNoThrow(try vault.ensureProject(slug: "ok-slug_2"))
    }

    func testUpdateBumpsVersionKeepsHistoryAndNewValue() throws {
        let vault = try makeVault(makePaths())
        let first = try vault.addItem(slug: "default", kind: .token, name: "ROT", value: Data("v1-value".utf8))
        let second = try vault.update(item: first, to: Data("v2-value".utf8), reason: "泄露轮换")
        XCTAssertEqual(second.version, 2)
        XCTAssertEqual(try vault.plaintext(of: second), Data("v2-value".utf8))
        let hist = try vault.history(itemId: first.id)
        XCTAssertEqual(hist.count, 1)
        XCTAssertEqual(hist[0].version, 1)
        XCTAssertEqual(hist[0].reason, "泄露轮换")
        // 历史行不能再用当前版本解（AAD 绑 version）
        let sealed = SealedValue(alg: Envelope.alg, kdfVer: 1,
                                 wrappedDEK: first.sealed.wrappedDEK, dekNonce: first.sealed.dekNonce,
                                 cipher: first.sealed.cipher, cipherNonce: first.sealed.cipherNonce)
        XCTAssertThrowsError(try Envelope.open(sealed, kek: kekBytes, itemId: first.id, version: 2))
        XCTAssertEqual(try Envelope.open(sealed, kek: kekBytes, itemId: first.id, version: 1), Data("v1-value".utf8))
    }

    func testHistoryRetentionPrunes() throws {
        let vault = try makeVault(makePaths())
        try vault.setMeta("retain_versions", "3")
        var item = try vault.addItem(slug: "default", kind: .token, name: "PRUNE", value: Data("v1".utf8))
        for i in 2...8 {
            item = try vault.update(item: item, to: Data("v\(i)".utf8), reason: "r\(i)")
        }
        let hist = try vault.history(itemId: item.id)
        XCTAssertEqual(hist.count, 3)
        XCTAssertEqual(hist.map(\.version), [7, 6, 5])
    }

    /// 有人直接改库文件里的密文 → 必须炸，不能返回垃圾。
    func testTamperedRowInDBFails() throws {
        let paths = makePaths()
        let vault = try makeVault(paths)
        try vault.addItem(slug: "default", kind: .token, name: "TAPPER", value: Data("secret-value".utf8))
        let raw = try DB(path: paths.dbPath)
        guard let row = try raw.first("SELECT cipher FROM item WHERE name = 'TAPPER'"),
              var cipher = row.blob("cipher") else { return XCTFail("读不到密文列") }
        cipher[4] ^= 0x02
        try raw.run("UPDATE item SET cipher = ? WHERE name = 'TAPPER'", [.blob(cipher)])
        let reopened = try makeVault(paths)
        let item = try reopened.item(slug: "default", name: "TAPPER")
        XCTAssertThrowsError(try reopened.reveal(item: item!))
        // 失败也要留下审计（ok=0）：谁在试图解一条被改过的密文
        let audit = try reopened.recentAudit(limit: 10).first { $0.action == AuditAction.reveal && !$0.ok }
        XCTAssertNotNil(audit)
    }

    /// 把 A 条目的整行密文六元组覆盖到 B 条目（同项目、同版本）→ 必须失败。
    func testCrossRowCipherSwapFails() throws {
        let paths = makePaths()
        let vault = try makeVault(paths)
        try vault.addItem(slug: "default", kind: .token, name: "A", value: Data("value-a".utf8))
        try vault.addItem(slug: "default", kind: .token, name: "B", value: Data("value-b".utf8))
        let raw = try DB(path: paths.dbPath)
        try raw.run("""
        UPDATE item SET cipher = (SELECT cipher FROM (SELECT cipher FROM item WHERE name='A')),
                        cipher_nonce = (SELECT cipher_nonce FROM (SELECT cipher_nonce FROM item WHERE name='A')),
                        wrapped_dek = (SELECT wrapped_dek FROM (SELECT wrapped_dek FROM item WHERE name='A')),
                        dek_nonce = (SELECT dek_nonce FROM (SELECT dek_nonce FROM item WHERE name='A'))
        WHERE name = 'B'
        """)
        let reopened = try makeVault(paths)
        XCTAssertThrowsError(try reopened.plaintext(of: reopened.item(slug: "default", name: "B")!))
        XCTAssertEqual(try reopened.plaintext(of: reopened.item(slug: "default", name: "A")!), Data("value-a".utf8))
    }

    func testRevealWritesAuditWithoutPlaintext() throws {
        let vault = try makeVault(makePaths())
        try vault.addItem(slug: "default", kind: .sshKey, name: "id_ed25519", value: Data("PRIVATE KEY BODY".utf8),
                          hint: "SHA256:abc")
        let item = try vault.item(slug: "default", name: "id_ed25519")!
        _ = try vault.reveal(item: item, actor: "cli:uid1")
        let rows = try vault.recentAudit(limit: 10)
        XCTAssertTrue(rows.contains { $0.action == AuditAction.reveal && $0.item == "id_ed25519" && $0.ok })
        XCTAssertTrue(rows.contains { $0.action == AuditAction.add && $0.detail?.contains("bytes=") == true })
        XCTAssertFalse(rows.contains { ($0.detail ?? "").contains("PRIVATE KEY BODY") }, "审计里不能有明文")
    }

    func testNewerSchemaThanProgramIsRejected() throws {
        let paths = makePaths()
        _ = try makeVault(paths)
        let raw = try DB(path: paths.dbPath)
        XCTAssertEqual(try raw.userVersion, Vault.schemaVersion)
        try raw.exec("PRAGMA user_version = \(Vault.schemaVersion + 1);")
        XCTAssertThrowsError(try makeVault(paths))
    }

    func testItemsListingFilters() throws {
        let vault = try makeVault(makePaths())
        try vault.ensureProject(slug: "work", name: "Work")
        try vault.addItem(slug: "default", kind: .token, name: "T1", value: Data("x".utf8))
        try vault.addItem(slug: "work", kind: .sshKey, name: "K1", value: Data("y".utf8))
        try vault.addItem(slug: "work", kind: .token, name: "T2", value: Data("z".utf8))
        XCTAssertEqual(try vault.items().count, 3)
        XCTAssertEqual(try vault.items(slug: "work").count, 2)
        XCTAssertEqual(try vault.items(kind: .token).count, 2)
        XCTAssertEqual(try vault.items(slug: "work", kind: .sshKey).map(\.name), ["K1"])
        // 项目 id 也能当 slug 用（Infisical 兼容层要按 projectId 寻址）
        let work = try vault.project(slug: "work")!
        XCTAssertEqual(try vault.items(slug: work.id).count, 2)
    }
}

/// KEK / bearer 在钥匙串里按数据目录分区。固定账号时第二个 KEYLAND_HOME 会悄悄
/// 复用第一个库的主密钥，这是最难查的那种串台。
final class KeychainScopeTests: XCTestCase {
    func testDistinctDirsGetDistinctAccounts() {
        let a = KeychainScope.account("kek", dataDir: URL(fileURLWithPath: "/tmp/kl-a"))
        let b = KeychainScope.account("kek", dataDir: URL(fileURLWithPath: "/tmp/kl-b"))
        // /tmp 是 /private/tmp 的软链，账号里存的是规范路径
        XCTAssertEqual(a, "kek@/private/tmp/kl-a")
        XCTAssertNotEqual(a, b)
    }

    /// /tmp 是 /private/tmp 的软链。换个写法就变成两个账号 = 同一个库找出两把 KEK，直接读不开。
    func testSymlinkedSpellingMapsToOneAccount() {
        XCTAssertEqual(KeychainScope.account("kek", dataDir: URL(fileURLWithPath: "/tmp/kl-x")),
                       KeychainScope.account("kek", dataDir: URL(fileURLWithPath: "/private/tmp/kl-x")))
        XCTAssertEqual(KeychainScope.account("kek", dataDir: URL(fileURLWithPath: "/tmp/kl-x/../kl-x")),
                       KeychainScope.account("kek", dataDir: URL(fileURLWithPath: "/tmp/kl-x")))
    }
}
