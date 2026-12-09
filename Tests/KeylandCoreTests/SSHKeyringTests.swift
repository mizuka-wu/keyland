import CryptoKit
import XCTest
@testable import KeylandCore

/// 钥匙环：库里的 `kind=ssh_key` 条目变成 agent 身份的全过程。
///
/// bcrypt 一次约 1 s，所以带口令的用例只留必要的几个（跑完这个文件大约要十几秒）。
final class SSHKeyringTests: XCTestCase {
    private var dirs: [URL] = []
    private let kekBytes = Data((0..<32).map { UInt8($0 &+ 31) })

    /// 另一把 ed25519（`ssh-keygen -t ecdsa` 造的见 `ecdsaPEM`）
    private let ecdsaPEM = """
-----BEGIN OPENSSH PRIVATE KEY-----
b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAaAAAABNlY2RzYS
1zaGEyLW5pc3RwMjU2AAAACG5pc3RwMjU2AAAAQQSMsxF38QFDFIe6BDIqzUkH9HMEA2z4
Xd7eHgSZizDR4YEqvBXwWuy4DNkH/OgGi+o2WuRhDkgWSr8OAPQghQSgAAAAsKKAW/iigF
v4AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBIyzEXfxAUMUh7oE
MirNSQf0cwQDbPhd3t4eBJmLMNHhgSq8FfBa7LgM2Qf86AaL6jZa5GEOSBZKvw4A9CCFBK
AAAAAhAMKpluTEj2xOiwCSXtbFyJH/nvtkhU6a1cGxPTCiBtvjAAAAFWtleWxhbmQtZWNk
c2EtZml4dHVyZQEC
-----END OPENSSH PRIVATE KEY-----
"""

    private func makeVault() throws -> Vault {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keyland-sshkeyring-test-\(UUID().uuidString)")
        dirs.append(dir)
        return try Vault(paths: VaultPaths(dir: dir), keys: StaticKEKProvider(kek: kekBytes),
                         bearers: FileBearerStore(url: dir.appendingPathComponent("bearer.key")))
    }

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
    }

    @discardableResult
    private func add(_ vault: Vault, _ pem: String, name: String, env: String = "dev") throws -> Item {
        try vault.addItem(slug: "default", kind: .sshKey, name: name, value: Data(pem.utf8),
                          environment: env)
    }

    /// 公钥 blob 里的裸公钥（`string type || string pk`）
    private func rawPK(blob: Data) -> Data {
        var r = SSHIn(blob)
        _ = r.data()
        return r.data() ?? Data()
    }

    private func signRequest(blob: Data, data: Data = Data("会话里要签的东西".utf8)) -> Data {
        var out = SSHOut()
        out.u8(SSHAgent.cSignRequest)
        out.data(blob)
        out.data(data)
        out.u32(0)
        return out.payload()
    }

    // MARK: - 能签的

    func testUnencryptedKeyIsOfferedAndSignatureVerifies() throws {
        let vault = try makeVault()
        try add(vault, plainEd25519, name: "github", env: "prod")
        let keyring = VaultKeyring(vault: vault)
        let ids = keyring.identities()
        XCTAssertEqual(ids.count, 1)
        // 注释要能一眼认出库里的条目（ssh -v 里只有这一行可看）
        XCTAssertEqual(ids[0].comment, "keyland:default/prod/github")
        XCTAssertEqual(SSHKey.fingerprintSHA256(blob: ids[0].publicKeyBlob), plainFingerprint)

        let data = Data("challenge-42".utf8)
        let core = SSHAgentCore(keyring: keyring)
        let reply = try XCTUnwrap(core.handle(signRequest(blob: ids[0].publicKeyBlob, data: data)))
        var r = SSHIn(reply)
        XCTAssertEqual(r.u8(), SSHAgent.sSignResponse)
        var sig = SSHIn(try XCTUnwrap(r.data()))
        XCTAssertEqual(String(decoding: try XCTUnwrap(sig.data()), as: UTF8.self), "ssh-ed25519")
        let raw = try XCTUnwrap(sig.data())
        let pk = rawPK(blob: ids[0].publicKeyBlob)
        XCTAssertTrue(try Curve25519.Signing.PublicKey(rawRepresentation: pk)
                        .isValidSignature(raw, for: data), "签名对不上公钥")
    }

    func testSignatureIsAuditedPerUse() throws {
        let vault = try makeVault()
        try add(vault, plainEd25519, name: "github")
        let keyring = VaultKeyring(vault: vault)
        let blob = keyring.identities()[0].publicKeyBlob
        _ = try keyring.sign(blob: blob, data: Data("x".utf8))
        // 不认识的 blob：必须拒 + 留一条失败记录（有人在拿别的 key 试探要能看见）
        XCTAssertThrowsError(try keyring.sign(blob: blob.dropLast() + Data([1]), data: Data("x".utf8)))
        let rows = try vault.recentAudit(limit: 10)
        XCTAssertTrue(rows.contains { $0.action == AuditAction.agentSign && $0.ok && $0.item == "github" }, "\(rows)")
        XCTAssertTrue(rows.contains { $0.action == AuditAction.agentSign && !$0.ok }, "\(rows)")
        XCTAssertFalse(rows.contains { $0.action == AuditAction.reveal },
                       "agent 刷新身份不该被记成「取明文」")
    }

    func testDeletedItemStopsBeingOffered() throws {
        let vault = try makeVault()
        let item = try add(vault, plainEd25519, name: "github")
        let keyring = VaultKeyring(vault: vault)
        XCTAssertEqual(keyring.identities().count, 1)
        try vault.delete(item: item)
        XCTAssertTrue(keyring.identities().isEmpty, "删掉的条目还挂在 agent 上 = 缓存没跟上")
        XCTAssertTrue(try keyring.status().isEmpty)
    }

    // MARK: - 有口令的

    func testEncryptedKeyHiddenUntilUnlock() throws {
        let vault = try makeVault()
        try add(vault, encryptedEd25519, name: "locked")
        let keyring = VaultKeyring(vault: vault)
        XCTAssertTrue(keyring.identities().isEmpty, "有口令的 key 不许出现在 agent 里")
        let state = try keyring.status()
        XCTAssertEqual(state.count, 1)
        XCTAssertFalse(state[0].usable)
        XCTAssertEqual(state[0].reason, "有口令（先 keyland unlock）")

        // 先试错口令：必须失败、必须留审计，且不能因为"知道有这把"就变可签
        XCTAssertThrowsError(try keyring.unlock(project: "default", environment: nil, name: "locked",
                                                passphrase: "错的", ttl: nil))
        XCTAssertTrue(keyring.identities().isEmpty)
        let fail = try vault.recentAudit(limit: 5)
        XCTAssertTrue(fail.contains { $0.action == AuditAction.agentUnlock && !$0.ok }, "\(fail)")

        let expires = try keyring.unlock(project: "default", environment: nil, name: "locked",
                                         passphrase: "pw123", ttl: nil)
        XCTAssertNil(expires, "没给 ttl 就不该有到期时间")
        XCTAssertEqual(keyring.identities().count, 1)
        XCTAssertEqual(SSHKey.fingerprintSHA256(blob: keyring.identities()[0].publicKeyBlob),
                       encryptedFingerprint)
        let ok = try vault.recentAudit(limit: 5)
        XCTAssertTrue(ok.contains { $0.action == AuditAction.agentUnlock && $0.ok }, "\(ok)")
    }

    func testLockTakesItBack() throws {
        let vault = try makeVault()
        try add(vault, encryptedEd25519, name: "locked")
        let keyring = VaultKeyring(vault: vault)
        _ = try keyring.unlock(project: "default", environment: nil, name: "locked",
                               passphrase: "pw123", ttl: nil)
        XCTAssertEqual(keyring.identities().count, 1)
        XCTAssertTrue(try keyring.lock(project: "default", environment: nil, name: "locked"))
        XCTAssertTrue(keyring.identities().isEmpty)
        let locked = try keyring.status().first
        XCTAssertEqual(locked?.reason, "有口令（先 keyland unlock）")
        // 没口令的 key 没有"锁"可上，假装成功是骗人
        try add(vault, plainEd25519, name: "plain")
        XCTAssertFalse(try keyring.lock(project: "default", environment: nil, name: "plain"))
        XCTAssertEqual(keyring.identities().count, 1, "plain 那把该一直在")
    }

    /// 库里已有的 key 被 `ssh-add` 再塞一遍：算成功，但不能出现两条一样的身份
    func testAddingStoredKeyAgainDoesNotDuplicate() throws {
        let vault = try makeVault()
        try add(vault, plainEd25519, name: "github")
        let keyring = VaultKeyring(vault: vault)
        let kp = try SSHKey.ed25519Secret(SSHKey.parsePrivate(Data(plainEd25519.utf8)))
        try keyring.addEphemeral(publicKey: kp.publicKey, seed: kp.seed, comment: "又加了一次")
        XCTAssertEqual(keyring.identities().count, 1, "\(keyring.identities().map(\.comment))")
        XCTAssertEqual(keyring.ephemeralCount(), 0)
    }

    func testRotationRequiresUnlockAgain() throws {
        let vault = try makeVault()
        let item = try add(vault, encryptedEd25519, name: "locked")
        let keyring = VaultKeyring(vault: vault)
        _ = try keyring.unlock(project: "default", environment: nil, name: "locked",
                               passphrase: "pw123", ttl: nil)
        XCTAssertEqual(keyring.identities().count, 1)
        // 换个环境再存一遍（版本 +1）：旧 seed 不能再拿来签新版本的内容
        _ = try vault.update(item: item, to: Data(encryptedEd25519.utf8), reason: "轮换")
        XCTAssertTrue(keyring.identities().isEmpty, "版本变了还继续用旧 seed = 拿旧 key 签新内容")
    }

    func testUnlockExpiry() throws {
        let vault = try makeVault()
        try add(vault, encryptedEd25519, name: "locked")
        let keyring = VaultKeyring(vault: vault)
        let expires = try keyring.unlock(project: "default", environment: nil, name: "locked",
                                         passphrase: "pw123", ttl: 1)
        XCTAssertNotNil(expires)
        XCTAssertEqual(keyring.identities().count, 1)
        Thread.sleep(forTimeInterval: 1.1)
        XCTAssertTrue(keyring.identities().isEmpty, "ttl 到了 agent 得自己收回")
        XCTAssertEqual(try keyring.status().first?.reason, "unlock 已过期")
    }

    // MARK: - 不支持的类型

    func testNonEd25519IsVisibleButNotOffered() throws {
        let vault = try makeVault()
        try add(vault, ecdsaPEM, name: "legacy")
        let keyring = VaultKeyring(vault: vault)
        XCTAssertTrue(keyring.identities().isEmpty, "签不了的 key 不能报「我能签」")
        let state = try keyring.status()
        XCTAssertEqual(state.first?.keyType, "ecdsa-sha2-nistp256")
        XCTAssertEqual(state.first?.reason, "M3 只签 ed25519（这把是 ecdsa-sha2-nistp256）")
    }

    func testNonKeyItemIsReported() throws {
        let vault = try makeVault()
        try vault.addItem(slug: "default", kind: .sshKey, name: "oops", value: Data("ghp_not_a_key".utf8))
        let keyring = VaultKeyring(vault: vault)
        XCTAssertTrue(keyring.identities().isEmpty)
        XCTAssertEqual(try keyring.status().first?.reason, "存的值不是一把私钥")
    }

    func testAmbiguousNameNeedsEnv() throws {
        let vault = try makeVault()
        try add(vault, encryptedEd25519, name: "same", env: "dev")
        try add(vault, plainEd25519, name: "same", env: "prod")
        let keyring = VaultKeyring(vault: vault)
        XCTAssertThrowsError(try keyring.unlock(project: "default", environment: nil, name: "same",
                                                passphrase: "pw123", ttl: nil)) { e in
            XCTAssertTrue("\(e)".contains("--env"), "\(e)")
        }
        _ = try keyring.unlock(project: "default", environment: "dev", name: "same",
                               passphrase: "pw123", ttl: nil)
        XCTAssertEqual(keyring.identities().count, 2, "prod 那把没口令，本来就能签")
    }
}

/// 自家面上的 ssh 端点（UDS 免 bearer；TCP 上 `/v1/*` 必须连存在都不承认）
final class SSHAgentEndpointTests: XCTestCase {
    private var dirs: [URL] = []
    private let kekBytes = Data((0..<32).map { UInt8($0 &+ 51) })
    private let bearer = "kl-test-bearer-3f7a"

    private func makeRouter() throws -> (AgentRouter, Vault, VaultKeyring) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keyland-sshapi-test-\(UUID().uuidString)")
        dirs.append(dir)
        let vault = try Vault(paths: VaultPaths(dir: dir), keys: StaticKEKProvider(kek: kekBytes),
                              bearers: FileBearerStore(url: dir.appendingPathComponent("bearer.key")))
        let keyring = VaultKeyring(vault: vault)
        return (AgentRouter(vault: vault, bearer: bearer, keyring: keyring), vault, keyring)
    }

    private func request(_ method: String, _ path: String, _ body: String = "") -> HTTPRequest {
        HTTPRequest(method: method, path: path, query: [:],
                    headers: body.isEmpty ? [:] : ["content-length": String(body.utf8.count)],
                    body: Data(body.utf8))
    }

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
    }

    func testIdentitiesListingOverUDS() throws {
        let (router, vault, _) = try makeRouter()
        try vault.addItem(slug: "default", kind: .sshKey, name: "github", value: Data(plainEd25519.utf8))
        let res = router.handle(request("GET", "/v1/ssh/identities"), transport: .uds)
        XCTAssertEqual(res.status, 200)
        let v = try JSON.parse(res.body)
        let rows = try XCTUnwrap(v["identities"]?.arrayValue)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0]["name"]?.stringValue, "github")
        XCTAssertEqual(rows[0]["usable"]?.boolValue, true)
        XCTAssertEqual(rows[0]["fingerprint"]?.stringValue, plainFingerprint)
    }

    func testUnlockOverUDS() throws {
        let (router, vault, _) = try makeRouter()
        try vault.addItem(slug: "default", kind: .sshKey, name: "locked", value: Data(encryptedEd25519.utf8))
        let bad = router.handle(request("POST", "/v1/ssh/unlock",
                                        #"{"name":"locked","passphrase":"错的"}"#), transport: .uds)
        XCTAssertEqual(bad.status, 400, "口令错得让用户看见：\(String(decoding: bad.body, as: UTF8.self))")

        let good = router.handle(request("POST", "/v1/ssh/unlock",
                                         #"{"name":"locked","passphrase":"pw123","ttl":60}"#), transport: .uds)
        XCTAssertEqual(good.status, 200, String(decoding: good.body, as: UTF8.self))
        let v = try JSON.parse(good.body)
        XCTAssertNotNil(v["expiresAt"]?.intValue, "给了 ttl 就得把到期时间还回去")

        let listed = try JSON.parse(router.handle(request("GET", "/v1/ssh/identities"), transport: .uds).body)
        XCTAssertEqual(listed["identities"]?.arrayValue?.first?["usable"]?.boolValue, true)

        let back = router.handle(request("POST", "/v1/ssh/lock", #"{"name":"locked"}"#), transport: .uds)
        XCTAssertEqual(back.status, 200)
        XCTAssertEqual(try JSON.parse(back.body)["locked"]?.boolValue, true)
        let after = try JSON.parse(router.handle(request("GET", "/v1/ssh/identities"), transport: .uds).body)
        XCTAssertEqual(after["identities"]?.arrayValue?.first?["usable"]?.boolValue, false)
    }

    /// 口令不在 argv 里，也不该出现在任何响应体里
    func testPassphraseNeverEchoed() throws {
        let (router, vault, _) = try makeRouter()
        try vault.addItem(slug: "default", kind: .sshKey, name: "locked", value: Data(encryptedEd25519.utf8))
        let res = router.handle(request("POST", "/v1/ssh/unlock",
                                        #"{"name":"locked","passphrase":"pw123"}"#), transport: .uds)
        XCTAssertFalse(String(decoding: res.body, as: UTF8.self).contains("pw123"))
        for row in try vault.recentAudit(limit: 10) {
            XCTAssertFalse((row.detail ?? "").contains("pw123"), "审计里不许有口令")
        }
    }

    func testTCPFaceDoesNotAdmitSSHRoutes() throws {
        let (router, _, _) = try makeRouter()
        for (method, path) in [("GET", "/v1/ssh/identities"), ("POST", "/v1/ssh/unlock")] {
            let res = router.handle(request(method, path), transport: .tcp)
            XCTAssertEqual(res.status, 404, "\(method) \(path) 在 TCP 上不该存在")
        }
    }

    func testEndpointWithoutKeyringIsNotPretending() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keyland-sshapi-none-\(UUID().uuidString)")
        dirs.append(dir)
        let vault = try Vault(paths: VaultPaths(dir: dir), keys: StaticKEKProvider(kek: kekBytes),
                              bearers: FileBearerStore(url: dir.appendingPathComponent("bearer.key")))
        let router = AgentRouter(vault: vault, bearer: bearer)   // 没起 ssh.sock
        let res = router.handle(request("GET", "/v1/ssh/identities"), transport: .uds)
        XCTAssertEqual(res.status, 503)
    }
}
