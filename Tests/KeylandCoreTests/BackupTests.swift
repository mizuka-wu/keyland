import Foundation
import XCTest

@testable import KeylandCore

/// 备份容器与恢复语义。ed25519 fixture 复用 `SSHTests.swift` 里那两个模块级常量。
final class BackupTests: XCTestCase {
    private var dirs: [URL] = []
    private let kekBytes = Data((0..<32).map { UInt8($0 &+ 11) })
    private let pw = "correct-horse-battery-staple-7Q"
    private let salt = Data((0..<16).map { UInt8($0 &* 3 &+ 1) })
    /// 功能测试用低轮数,否则每条测试都要等 PBKDF2 磨 60 万轮。
    private let rounds: UInt32 = 1_000

    private var pwKey: Data { Backup.deriveKey(passphrase: pw, salt: salt, rounds: rounds) }
    private var kekKey: Data { Backup.deriveKey(kek: kekBytes) }

    private func makePaths() -> VaultPaths {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keyland-backup-test-\(UUID().uuidString)")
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

    private func manifest(_ items: [BackupItem] = []) -> BackupManifest {
        BackupManifest(installId: "19cb5146-0f9a-455e-a42e-532e8987bda6",
                       schemaVersion: Vault.schemaVersion, createdAt: 1_765_000_000, items: items)
    }

    private func item(_ name: String, value: String, project: String = "work",
                      env: String = "dev", kind: String = "token",
                      hint: String? = nil, expires: Int? = nil) -> BackupItem
    {
        BackupItem(projectSlug: project, environment: env, kind: kind, name: name,
                   publicHint: hint, expiresAt: expires, rotationDueAt: nil,
                   valueBase64: Data(value.utf8).base64EncodedString())
    }

    private func sealWithPassphrase(_ m: BackupManifest) throws -> Data {
        try Backup.seal(m, key: pwKey, kdf: .pbkdf2SHA512, rounds: rounds, salt: salt)
    }

    /// 出错时把消息取出来,好断言"是哪一句"。
    private func message(_ body: () throws -> Void) -> String {
        do {
            try body()
            return ""
        } catch let e as KeylandError {
            return e.message
        } catch {
            return "\(error)"
        }
    }

    // MARK: - 容器

    func testRoundTripBothKDFs() throws {
        // base64 里会出现 + 和 /,顺带证明没有把值当文本处理
        let weird = Data([0x00, 0x01, 0xFF, 0xFE, 0x7F, 0x00, 0x2F, 0x2B, 0x0A])
        let m = manifest([
            BackupItem(projectSlug: "work", environment: "dev", kind: "token", name: "A_TOKEN",
                       publicHint: nil, expiresAt: 1_770_000_000, rotationDueAt: nil,
                       valueBase64: weird.base64EncodedString()),
            BackupItem(projectSlug: "work", environment: "prod", kind: "secret", name: "B_SECRET",
                       publicHint: "sha256:beef", expiresAt: nil, rotationDueAt: 1_780_000_000,
                       valueBase64: Data("x".utf8).base64EncodedString()),
        ])

        for (kdf, key) in [(BackupKDF.pbkdf2SHA512, pwKey), (BackupKDF.kekHKDF, kekKey)] {
            let file = try Backup.seal(m, key: key, kdf: kdf, rounds: rounds, salt: salt)
            XCTAssertEqual(file.prefix(4), Backup.magic, "\(kdf)")
            XCTAssertEqual(file[4], Backup.containerVersion)
            XCTAssertEqual(file[5], kdf.rawValue)
            if kdf == .kekHKDF {
                // 契约:kekHKDF 不派生自口令,rounds/salt 钉死成 0 与全零,免得看着像有口令其实没有
                XCTAssertEqual(file.subdata(in: 6..<10), Data([0, 0, 0, 0]), "rounds 该钉成 0")
                XCTAssertEqual(file.subdata(in: 10..<26), Data(repeating: 0, count: 16))
            } else {
                XCTAssertEqual(file.subdata(in: 10..<26), salt, "salt 得原样写进头部,AAD 才绑得住")
            }
            let back = try Backup.open(file, key: key)
            XCTAssertEqual(back, m, "\(kdf) 往返回来不是原样")
            XCTAssertEqual(back.installId, m.installId)
            XCTAssertEqual(back.schemaVersion, Vault.schemaVersion)
            XCTAssertEqual(back.createdAt, m.createdAt)
            XCTAssertEqual(Data(base64Encoded: back.items[0].valueBase64), weird)
            XCTAssertEqual(back.items[0].expiresAt, 1_770_000_000)
            XCTAssertNil(back.items[0].publicHint)
            XCTAssertEqual(back.items[1].publicHint, "sha256:beef")
            XCTAssertNil(back.items[1].expiresAt)
            XCTAssertEqual(back.items[1].rotationDueAt, 1_780_000_000)
        }
    }

    func testItemsGetSortedDeterministically() throws {
        let m = manifest([item("zeta", value: "1"), item("alpha", value: "2", project: "aaa")])
        let back = try Backup.open(try sealWithPassphrase(m), key: pwKey)
        XCTAssertEqual(back.items.map(\.name), ["alpha", "zeta"])
        // 顺序稳定才能拿两份备份直接 diff
        let again = try Backup.open(try sealWithPassphrase(m), key: pwKey)
        XCTAssertEqual(again.items, back.items)
    }

    func testDefaultRoundsIsSlowerAndSameLength() throws {
        let t0 = Date()
        let strong = Backup.deriveKey(passphrase: pw, salt: salt, rounds: Backup.defaultRounds)
        let slow = Date().timeIntervalSince(t0)
        let weak = Backup.deriveKey(passphrase: pw, salt: salt, rounds: rounds)
        XCTAssertEqual(strong.count, 32)
        XCTAssertEqual(weak.count, 32)
        XCTAssertNotEqual(strong, weak, "轮数不同必须出不同的密钥")
        XCTAssertGreaterThan(slow, 0.02, "60 万轮 SHA512 不该比 1 千轮还快")
        XCTAssertLessThan(slow, 8, "默认轮数把 CLI 卡住十秒以上就没法用了")
    }

    // MARK: - 解密失败要分层

    func testWrongPassphraseMessageDiffersFromFormatMessage() throws {
        let file = try sealWithPassphrase(manifest([item("A", value: "v")]))
        let wrongKey = Backup.deriveKey(passphrase: "a-completely-different-passphrase", salt: salt, rounds: rounds)
        let auth = message { _ = try Backup.open(file, key: wrongKey) }
        XCTAssertTrue(auth.contains("口令不对"), auth)

        var notOurs = file
        notOurs.replaceSubrange(0..<4, with: Data("XXXX".utf8))
        let format = message { _ = try Backup.open(notOurs, key: pwKey) }
        XCTAssertTrue(format.contains("KLB1"), format)
        XCTAssertFalse(auth.contains("KLB1"), "两句必须能区分开:\(auth) / \(format)")
    }

    func testBitFlipInCiphertextFails() throws {
        var file = try sealWithPassphrase(manifest([item("A", value: "v")]))
        file[file.count - 40] ^= 0x01
        let msg = message { _ = try Backup.open(file, key: pwKey) }
        XCTAssertTrue(msg.contains("解不开"), msg)
    }

    /// AAD 把整个明文头绑住了:改 kdf/rounds/salt 任一处都该认证失败,而不是"换个弱派生继续解"。
    func testHeaderTamperingFails() throws {
        for (offset, what) in [(5, "kdf"), (7, "rounds"), (12, "salt"), (0, "magic"), (4, "版本")] {
            var file = try sealWithPassphrase(manifest([item("A", value: "v")]))
            file[offset] ^= 0x40
            let msg = message { _ = try Backup.open(file, key: pwKey) }
            XCTAssertFalse(msg.isEmpty, "改了 \(what) 字节(\(offset))却解开了")
        }
    }

    func testTruncatedOrGarbageFileThrowsNotCrash() throws {
        let file = try sealWithPassphrase(manifest([item("A", value: "v")]))
        for cut in [0, 10, Backup.headerSize, file.count - 20] {
            let msg = message { _ = try Backup.open(file.prefix(cut), key: pwKey) }
            XCTAssertFalse(msg.isEmpty, "截到 \(cut) 字节居然还能解")
        }
        let junk = message { _ = try Backup.open(Data(repeating: 0x41, count: 4096), key: pwKey) }
        XCTAssertTrue(junk.contains("KLB1"), junk)
    }

    func testSealRejectsBadKeyMaterial() throws {
        let m = manifest([item("A", value: "v")])
        let short = message { _ = try Backup.seal(m, key: Data(repeating: 0, count: 8),
                                                  kdf: .pbkdf2SHA512, rounds: rounds, salt: salt) }
        XCTAssertTrue(short.contains("32 字节"), short)
        let zeroRounds = message { _ = try Backup.seal(m, key: pwKey, kdf: .pbkdf2SHA512, rounds: 0, salt: salt) }
        XCTAssertTrue(zeroRounds.contains("轮数"), zeroRounds)
        let badSalt = message { _ = try Backup.seal(m, key: pwKey, kdf: .pbkdf2SHA512, rounds: rounds,
                                                    salt: Data(repeating: 7, count: 4)) }
        XCTAssertTrue(badSalt.contains("salt"), badSalt)
    }

    func testOneMiBValueRoundTrips() throws {
        // 备份走文件,不受钥匙串单项 ~1 MiB 的限制;这条就是钉住这一点
        let big = Data((0..<(1024 * 1024)).map { UInt8($0 & 0xFF) })
        let m = manifest([BackupItem(projectSlug: "work", environment: "dev", kind: "secret", name: "BIG",
                                     publicHint: nil, expiresAt: nil, rotationDueAt: nil,
                                     valueBase64: big.base64EncodedString())])
        let back = try Backup.open(try sealWithPassphrase(m), key: pwKey)
        XCTAssertEqual(Data(base64Encoded: back.items[0].valueBase64)?.count, big.count)
        XCTAssertEqual(Data(base64Encoded: back.items[0].valueBase64), big)
    }

    // MARK: - 口令策略

    func testPassphrasePolicy() throws {
        XCTAssertNotNil(Backup.passphraseProblem(""))
        XCTAssertNotNil(Backup.passphraseProblem("short"))
        XCTAssertNotNil(Backup.passphraseProblem("   "))
        XCTAssertNotNil(Backup.passphraseProblem("twenty-chars-with-newline\n"), "粘贴多带换行得指出来")
        XCTAssertNotNil(Backup.passphraseProblem(" padded-passphrase-with-space "))
        XCTAssertNil(Backup.passphraseProblem(pw), Backup.passphraseProblem(pw) ?? "")
        XCTAssertEqual(Backup.minPassphraseCount, 20)
    }

    func testGeneratedPassphraseUsableAndVaries() throws {
        let a = Backup.generatePassphrase()
        let b = Backup.generatePassphrase()
        XCTAssertGreaterThanOrEqual(a.count, Backup.minPassphraseCount, a)
        XCTAssertNotEqual(a, b)
        XCTAssertNil(Backup.passphraseProblem(a), "自己生成的口令不该被自己的策略拒掉")
        for ch in "01OIl" {
            XCTAssertFalse(a.contains(ch), "生成结果里有易混字符 \(ch):\(a)")
        }
    }

    // MARK: - 快照与恢复

    func testSnapshotThenRestoreIntoFreshVault() throws {
        let vault = try makeVault(makePaths())
        _ = try vault.addItem(slug: "work", kind: .token, name: "GITHUB_TOKEN", value: Data("ghp_x".utf8),
                              expiresAt: 1_770_000_000)
        _ = try vault.addItem(slug: "work", kind: .sshKey, name: "id_work", value: Data(plainEd25519.utf8),
                              hint: plainFingerprint)

        let snap = try Backup.snapshot(of: vault)
        XCTAssertEqual(snap.items.count, 2)
        XCTAssertEqual(snap.schemaVersion, Vault.schemaVersion)
        XCTAssertEqual(snap.installId, vault.installId ?? "")
        XCTAssertEqual(Set(snap.items.map(\.name)), ["GITHUB_TOKEN", "id_work"])
        XCTAssertGreaterThan(snap.createdAt, 1_700_000_000)

        let fresh = try makeVault(makePaths())
        let rep = try Backup.restore(try Backup.open(
            try Backup.seal(snap, key: kekKey, kdf: .kekHKDF, rounds: 0, salt: nil), key: kekKey
        ), into: fresh, mode: .merge, dryRun: false)
        XCTAssertEqual(rep.written, 2)
        XCTAssertEqual(try fresh.itemCount(), 2)

        let tok = try XCTUnwrap(try fresh.item(slug: "work", name: "GITHUB_TOKEN"))
        XCTAssertEqual(try fresh.plaintext(of: tok), Data("ghp_x".utf8))
        XCTAssertEqual(tok.expiresAt, 1_770_000_000)
        let key = try XCTUnwrap(try fresh.item(slug: "work", name: "id_work"))
        XCTAssertEqual(try fresh.plaintext(of: key), Data(plainEd25519.utf8))
        XCTAssertEqual(key.publicHint, plainFingerprint)
        // 项目也得跟着回来,否则恢复出来的东西挂在不存在的项目上
        XCTAssertNotNil(try fresh.project(slug: "work"))
    }

    func testMergeSkipsSameKeepsDifferent() throws {
        let vault = try makeVault(makePaths())
        _ = try vault.addItem(slug: "work", kind: .token, name: "A", value: Data("same".utf8))
        _ = try vault.addItem(slug: "work", kind: .token, name: "B", value: Data("old".utf8))
        let before = try vault.itemCount()

        let rep = try Backup.restore(
            manifest([item("A", value: "same"), item("B", value: "new"), item("C", value: "fresh")]),
            into: vault, mode: .merge, dryRun: false
        )
        XCTAssertEqual(rep.written, 1)
        XCTAssertEqual(rep.skipped, 1)
        XCTAssertEqual(rep.conflicts, ["work/dev/token/B"])
        XCTAssertEqual(try vault.itemCount(), before + 1)

        // merge 的铁律:冲突的那条保持库里原值,由人决定,绝不悄悄覆盖
        let b = try XCTUnwrap(try vault.item(slug: "work", name: "B"))
        XCTAssertEqual(try vault.plaintext(of: b), Data("old".utf8))
        let a = try XCTUnwrap(try vault.item(slug: "work", name: "A"))
        XCTAssertEqual(try vault.plaintext(of: a), Data("same".utf8))
    }

    func testReplaceClearsThenWritesAndLeavesWorkingPreRestore() throws {
        let paths = makePaths()
        let vault = try makeVault(paths)
        _ = try vault.addItem(slug: "work", kind: .token, name: "OLD_TOKEN", value: Data("old".utf8))
        _ = try vault.addItem(slug: "home", kind: .secret, name: "OLD_SECRET", value: Data("old2".utf8),
                              environment: "prod")

        let rep = try Backup.restore(manifest([item("NEW_TOKEN", value: "new")]),
                                     into: vault, mode: .replace, dryRun: false)
        XCTAssertEqual(rep.written, 1)
        XCTAssertEqual(try vault.itemCount(), 1)
        XCTAssertNotNil(try vault.item(slug: "work", name: "NEW_TOKEN"))

        // 出事时能不能回生,就看这份 pre-restore 是不是真解得开、真装着旧东西
        let store = BackupStore(paths: paths, installTag: "19cb5146-0f9a")
        let names = try store.list().map(\.lastPathComponent)
        let pre = try XCTUnwrap(names.first { $0.hasPrefix("pre-restore-") }, "没留 pre-restore:\(names)")
        let bytes = try Data(contentsOf: paths.backupsDir.appendingPathComponent(pre))
        let rescued = try Backup.open(bytes, key: kekKey)
        XCTAssertEqual(Set(rescued.items.map(\.name)), ["OLD_SECRET", "OLD_TOKEN"],
                       "pre-restore 必须真装着删掉之前的东西,不然这条安全网是假的")
    }

    func testDryRunChangesNothing() throws {
        let paths = makePaths()
        let vault = try makeVault(paths)
        _ = try vault.addItem(slug: "work", kind: .token, name: "A", value: Data("same".utf8))
        _ = try vault.addItem(slug: "work", kind: .token, name: "B", value: Data("old".utf8))

        let rep = try Backup.restore(
            manifest([item("A", value: "same"), item("B", value: "new"), item("C", value: "fresh")]),
            into: vault, mode: .merge, dryRun: true
        )
        XCTAssertEqual(rep.dryRun, true)
        XCTAssertEqual(rep.written, 1)
        XCTAssertEqual(rep.skipped, 1)
        XCTAssertEqual(rep.conflicts, ["work/dev/token/B"])
        XCTAssertEqual(try vault.itemCount(), 2, "dryRun 不该写库")
        XCTAssertNil(try vault.item(slug: "work", name: "C"), "dryRun 里 C 不该被建出来")
        XCTAssertTrue(try BackupStore(paths: paths).list().isEmpty, "dryRun 连 pre-restore 都不该写")
    }

    func testSSHFingerprintMismatchAbortsBeforeTouchingVault() throws {
        let paths = makePaths()
        let fresh = try makeVault(paths)
        let poisoned = manifest([
            item("T1", value: "will-not-be-written"),
            BackupItem(projectSlug: "work", environment: "dev", kind: "ssh_key", name: "id_work",
                       publicHint: "SHA256:deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdee",
                       expiresAt: nil, rotationDueAt: nil,
                       valueBase64: Data(plainEd25519.utf8).base64EncodedString()),
        ])
        let msg = message { _ = try Backup.restore(poisoned, into: fresh, mode: .merge, dryRun: false) }
        XCTAssertTrue(msg.contains("指纹"), msg)
        XCTAssertEqual(try fresh.itemCount(), 0, "校验没过就不该有任何一条落库")
        XCTAssertTrue(try BackupStore(paths: paths).list().isEmpty, "中止在写库之前,连 pre-restore 都不该有")
    }

    func testBadEntriesAbortWholeRestore() throws {
        for (label, bad) in [
            ("类型", item("X", value: "v", kind: "totem_pole")),
            ("base64", BackupItem(projectSlug: "work", environment: "dev", kind: "token", name: "X",
                                  publicHint: nil, expiresAt: nil, rotationDueAt: nil, valueBase64: "not base64 !!!")),
            ("环境名", item("X", value: "v", env: "DEV!!")),
            ("空值", item("X", value: "")),
            ("私钥", item("X", value: "不是私钥", kind: "ssh_key")),
            ("没名字", item("", value: "v")),
        ] {
            let fresh = try makeVault(makePaths())
            let msg = message { _ = try Backup.restore(manifest([item("GOOD", value: "g"), bad]),
                                                       into: fresh, mode: .merge, dryRun: false) }
            XCTAssertFalse(msg.isEmpty, "\(label):坏条目 \((bad.name).isEmpty ? "(空名)" : bad.name) 居然过了校验")
            XCTAssertEqual(try fresh.itemCount(), 0, "\(label):校验失败却还是写了库")
        }
    }

    func testNewerSchemaIsRefused() throws {
        let fresh = try makeVault(makePaths())
        var m = manifest([item("A", value: "v")])
        m.schemaVersion = Vault.schemaVersion + 1
        let msg = message { _ = try Backup.restore(m, into: fresh, mode: .merge, dryRun: false) }
        XCTAssertTrue(msg.contains("升级"), msg)
        XCTAssertEqual(try fresh.itemCount(), 0)
    }

    // MARK: - 落盘与保留

    func testWriteNamesAndPermissions() throws {
        let paths = makePaths()
        let store = BackupStore(paths: paths, installTag: "19cb5146-0f9a-455e-a42e")
        let url = try store.write(Data("payload".utf8), prefix: "keyland")
        let name = url.lastPathComponent
        // 时间戳取的是"现在",拿 BackupStore.stamp() 再算一次会跨秒飘掉,所以只核格式
        XCTAssertNotNil(name.range(of: #"^keyland-\d{8}T\d{6}Z-19cb5146\.klb$"#, options: .regularExpression),
                        "文件名得是 前缀-UTC时间戳-装机标识前8位,现在: \(name)")
        let fm = FileManager.default
        let mode = try XCTUnwrap((try fm.attributesOfItem(atPath: url.path))[.posixPermissions] as? NSNumber)
        XCTAssertEqual(mode.uint16Value, mode_t(0o600), "备份文件不该给同组或别人读")
        let dirMode = try XCTUnwrap((try fm.attributesOfItem(atPath: paths.backupsDir.path))[.posixPermissions] as? NSNumber)
        XCTAssertEqual(dirMode.uint16Value, mode_t(0o700))
        XCTAssertEqual(try Data(contentsOf: url), Data("payload".utf8))
    }

    func testTwoWritesInSameSecondDoNotOverwrite() throws {
        let store = BackupStore(paths: makePaths(), installTag: "19cb5146")
        let a = try store.write(Data("first".utf8), prefix: "keyland")
        let b = try store.write(Data("second".utf8), prefix: "keyland")
        XCTAssertNotEqual(a, b, "同一秒里第二次备份必须落在新文件上")
        XCTAssertEqual(try Data(contentsOf: a), Data("first".utf8), "上一份被覆盖了")
        XCTAssertEqual(try Data(contentsOf: b), Data("second".utf8))
        XCTAssertEqual(try store.list().count, 2)
    }

    func testListSortsByTimestampNotByPrefixLength() throws {
        // "keyland-" 比 "pre-restore-" 短,整串比大小的话旧的 pre-restore 会排到前面 —— 曾经真踩过
        let paths = makePaths()
        try paths.ensureBackups()
        for name in ["keyland-20261102T000000Z-abcd1234.klb",
                     "pre-restore-20261103T000000Z-abcd1234.klb",
                     "keyland-20261104T000000Z-abcd1234.klb"] {
            try Data("x".utf8).write(to: paths.backupsDir.appendingPathComponent(name))
        }
        let listed = try BackupStore(paths: paths).list().map(\.lastPathComponent)
        XCTAssertEqual(listed, ["keyland-20261104T000000Z-abcd1234.klb",
                                "pre-restore-20261103T000000Z-abcd1234.klb",
                                "keyland-20261102T000000Z-abcd1234.klb"])
    }

    func testPruneDeletesOldestOnly() throws {
        let paths = makePaths()
        try paths.ensureBackups()
        let fm = FileManager.default
        let all = (1...20).map { String(format: "keyland-202611%02dT000000Z-abcd1234.klb", $0) }
        for name in all { try Data("x".utf8).write(to: paths.backupsDir.appendingPathComponent(name)) }
        XCTAssertEqual(try BackupStore(paths: paths).list().count, 20)

        let removed = try BackupStore(paths: paths).prune(keepLocal: 14, keepCloud: 1)
        XCTAssertEqual(removed.count, 6)
        XCTAssertEqual(Set(removed.map(\.lastPathComponent)), Set<String>(all.prefix(6)), "删的必须是最旧的 6 份")
        let left = try BackupStore(paths: paths).list().map(\.lastPathComponent)
        XCTAssertEqual(left.count, 14)
        XCTAssertEqual(left.first, "keyland-20261120T000000Z-abcd1234.klb")
        // 边界:留 14 份 ⇒ 第 14 旧的(20261107)还在,第 15 旧的(20261106)出局
        XCTAssertTrue(left.contains("keyland-20261107T000000Z-abcd1234.klb"), "边界上那份被多删了")
        XCTAssertFalse(left.contains("keyland-20261106T000000Z-abcd1234.klb"), "该删的最旧那份还在")
    }

    func testPruneRefusesToEmptyTheShelf() throws {
        let store = BackupStore(paths: makePaths())
        XCTAssertTrue(message { _ = try store.prune(keepLocal: 0, keepCloud: 1) }.contains("keepLocal"))
        XCTAssertTrue(message { _ = try store.prune(keepLocal: 7, keepCloud: 0) }.contains("keepCloud"))
    }
}
