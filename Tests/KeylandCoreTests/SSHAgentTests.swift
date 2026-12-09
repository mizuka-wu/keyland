import CryptoKit
import XCTest
@testable import KeylandCore

/// 假钥匙环：协议层测试只关心消息编解码与"该拒的必须拒"，密钥从哪来不重要。
private final class FakeKeyring: SSHAgentKeyring {
    var ids: [SSHAgentIdentity] = []
    var signCalls: [(blob: Data, data: Data)] = []
    var sigToReturn = Data([0xAA, 0xBB])
    var failSign = false
    var adds: [(pk: Data, seed: Data, comment: String)] = []
    var storedBlob: Data?
    var ephemeral: [(blob: Data, comment: String)] = []
    var removeAllCalls = 0
    var statusRows: [SSHIdentityState] = []
    var unlockReturn: Int?
    var unlockSeen: (name: String, passphrase: String, ttl: Int?)?

    func identities() -> [SSHAgentIdentity] {
        ids + ephemeral.map { SSHAgentIdentity(publicKeyBlob: $0.blob, comment: $0.comment) }
    }

    func sign(blob: Data, data: Data) throws -> Data {
        signCalls.append((blob: blob, data: data))
        if failSign { throw KeylandError("签不了这把") }
        var out = SSHOut()
        out.text("ssh-ed25519")
        out.data(sigToReturn)
        return out.payload()
    }

    func addEphemeral(publicKey: Data, seed: Data, comment: String) throws {
        guard publicKey.count == 32 else { throw KeylandError("公钥得是 32 B") }
        adds.append((publicKey, seed, comment))
        var b = SSHOut()
        b.text("ssh-ed25519")
        b.data(publicKey)
        ephemeral.append((b.payload(), comment))
    }

    func removeEphemeral(blob: Data) -> SSHRemoveOutcome {
        if let i = ephemeral.firstIndex(where: { $0.blob == blob }) {
            ephemeral.remove(at: i)
            return .removed
        }
        return blob == storedBlob ? .storedKey : .unknown
    }

    @discardableResult
    func removeAllEphemeral() -> Int {
        removeAllCalls += 1
        let n = ephemeral.count
        ephemeral.removeAll()
        return n
    }

    func status() throws -> [SSHIdentityState] { statusRows }
    func ephemeralCount() -> Int { ephemeral.count }

    @discardableResult
    func unlock(project: String?, environment: String?, name: String, passphrase: String, ttl: Int?) throws -> Int? {
        unlockSeen = (name, passphrase, ttl)
        return unlockReturn
    }

    @discardableResult
    func lock(project: String?, environment: String?, name: String) throws -> Bool { true }
}

final class SSHAgentProtocolTests: XCTestCase {
    private let blobA = Data(base64Encoded: "AAAAC3NzaC1lZDI1NTE5AAAAIJ8k1QtT0kMM6wS8uGvXv3pQn7Zc+LqBx3mDk0Y2h1s=")!
    private let blobB = Data(base64Encoded: "AAAAC3NzaC1lZDI1NTE5AAAAIP6sQ0kq3wLW3hiQ2C0cGx2mJ8H1PvYd5R7tN9KcAqBE")!

    private func core(_ keyring: FakeKeyring) -> SSHAgentCore { SSHAgentCore(keyring: keyring) }

    /// 组一条 payload（首字节是消息号）
    private func message(_ type: Int, _ build: (inout SSHOut) -> Void = { _ in }) -> Data {
        var out = SSHOut()
        out.u8(type)
        build(&out)
        return out.payload()
    }

    func testIdentitiesAnswerWireFormat() throws {
        let keyring = FakeKeyring()
        keyring.ids = [SSHAgentIdentity(publicKeyBlob: blobA, comment: "keyland:default/dev/a"),
                       SSHAgentIdentity(publicKeyBlob: blobB, comment: "b")]
        var r = SSHIn(try XCTUnwrap(core(keyring).handle(message(SSHAgent.cRequestIdentities))))
        XCTAssertEqual(r.u8(), SSHAgent.sIdentitiesAnswer)
        XCTAssertEqual(r.u32(), 2)
        XCTAssertEqual(r.data(), blobA)
        XCTAssertEqual(r.data().map { String(decoding: $0, as: UTF8.self) }, "keyland:default/dev/a")
        XCTAssertEqual(r.data(), blobB)
        XCTAssertEqual(r.data().map { String(decoding: $0, as: UTF8.self) }, "b")
        XCTAssertTrue(r.isEmpty, "应答不该带尾巴")
    }

    func testEmptyIdentitiesStillAnswers() throws {
        var r = SSHIn(try XCTUnwrap(core(FakeKeyring()).handle(message(SSHAgent.cRequestIdentities))))
        XCTAssertEqual(r.u8(), SSHAgent.sIdentitiesAnswer)
        XCTAssertEqual(r.u32(), 0)
    }

    func testSignRequestRoundTrip() throws {
        let keyring = FakeKeyring()
        let payload = message(SSHAgent.cSignRequest) { out in
            out.data(blobA)
            out.data(Data("要签的东西".utf8))
            out.u32(0)
        }
        let reply = try XCTUnwrap(core(keyring).handle(payload))
        var r = SSHIn(reply)
        XCTAssertEqual(r.u8(), SSHAgent.sSignResponse)
        var sig = SSHIn(try XCTUnwrap(r.data()))
        XCTAssertEqual(sig.data().map { String(decoding: $0, as: UTF8.self) }, "ssh-ed25519")
        XCTAssertEqual(sig.data(), keyring.sigToReturn)
        XCTAssertEqual(keyring.signCalls.count, 1)
        XCTAssertEqual(keyring.signCalls[0].blob, blobA)
        XCTAssertEqual(keyring.signCalls[0].data, Data("要签的东西".utf8))
    }

    /// flags 里的位我们一个都实现不了；装成做到了比拒绝更坏
    func testSignRejectsFlags() throws {
        let keyring = FakeKeyring()
        let payload = message(SSHAgent.cSignRequest) { out in
            out.data(blobA); out.data(Data("x".utf8)); out.u32(2)   // RSA_SHA2_256
        }
        XCTAssertEqual(core(keyring).handle(payload), Data([UInt8(SSHAgent.sFailure)]))
        XCTAssertTrue(keyring.signCalls.isEmpty, "被拒的请求不该送到钥匙环")
    }

    func testSignRejectsUnknownKeyAndOversizedData() throws {
        let keyring = FakeKeyring()
        keyring.failSign = true
        let one = message(SSHAgent.cSignRequest) { out in
            out.data(blobA); out.data(Data("x".utf8)); out.u32(0)
        }
        XCTAssertEqual(core(keyring).handle(one), Data([UInt8(SSHAgent.sFailure)]))

        let big = message(SSHAgent.cSignRequest) { out in
            out.data(blobA)
            out.u32(SSHAgent.maxSignData + 1)
            out.u8(0)
        }
        XCTAssertEqual(core(FakeKeyring()).handle(big), Data([UInt8(SSHAgent.sFailure)]))
    }

    /// 半截消息不能崩、也不能装成处理过了
    func testTruncatedMessagesGetFailure() throws {
        let c = core(FakeKeyring())
        var cut = SSHOut()
        cut.u8(SSHAgent.cSignRequest)
        cut.data(blobA)   // 少了 data 与 flags
        XCTAssertEqual(c.handle(cut.payload()), Data([UInt8(SSHAgent.sFailure)]))
        XCTAssertNil(c.handle(Data()), "空 payload 不该有回应")
    }

    func testUnsupportedMessagesFailClosed() throws {
        let c = core(FakeKeyring())
        // protocol-1 身份列表 / smartcard / ssh-agent 自己的 LOCK-UNLOCK / 带约束的 add
        for type in [1, 3, 20, 21, 22, 23, 24, 25, 99] {
            XCTAssertEqual(c.handle(message(type)), Data([UInt8(SSHAgent.sFailure)]), "消息号 \(type) 必须回 FAILURE")
        }
    }

    /// 拒绝不能是静默的：协议只有 FAILURE，原因得在 agent 日志里看得见
    func testRejectionsAreLogged() throws {
        let c = SSHAgentCore(keyring: FakeKeyring())
        var notes: [String] = []
        c.onNote = { notes.append($0) }
        _ = c.handle(message(22))                       // SSH_AGENTC_LOCK
        _ = c.handle(message(SSHAgent.cExtension) { $0.text("query@openssh.com") })
        XCTAssertTrue(notes.contains { $0.contains("22") }, "\(notes)")
        XCTAssertTrue(notes.contains { $0.contains("query@openssh.com") }, "\(notes)")
    }

    func testExtensionGetsExtensionFailure() throws {
        var r = SSHIn(try XCTUnwrap(core(FakeKeyring()).handle(message(SSHAgent.cExtension) { $0.text("query@openssh.com") })))
        XCTAssertEqual(r.u8(), SSHAgent.sExtensionFailure)
    }

    func testAddRemoveEphemeralIdentity() throws {
        let keyring = FakeKeyring()
        let c = core(keyring)
        let pk = Data((0..<32).map { UInt8($0) })
        let add = message(SSHAgent.cAddIdentity) { out in
            out.text("ssh-ed25519")
            out.data(pk)
            out.data(Data(repeating: 7, count: 64))   // OpenSSH 存的是 seed||pub
            out.text("别人借用的 key")
        }
        XCTAssertEqual(c.handle(add), Data([UInt8(SSHAgent.sSuccess)]))
        XCTAssertEqual(keyring.adds.count, 1)
        XCTAssertEqual(keyring.adds[0].seed.count, 32, "只该留 seed")
        XCTAssertEqual(keyring.identities().count, 1)

        let blob = keyring.identities()[0].publicKeyBlob
        var rm = SSHOut()
        rm.u8(SSHAgent.cRemoveIdentity)
        rm.data(blob)
        XCTAssertEqual(c.handle(rm.payload()), Data([UInt8(SSHAgent.sSuccess)]))
        XCTAssertTrue(keyring.identities().isEmpty)
        XCTAssertEqual(c.handle(rm.payload()), Data([UInt8(SSHAgent.sFailure)]), "再删一次该说没有")
    }

    func testAddRejectsOtherTypesAndMismatchedKey() throws {
        let c = core(FakeKeyring())
        let rsa = message(SSHAgent.cAddIdentity) { out in
            out.text("ssh-rsa"); out.data(Data([1])); out.data(Data([2])); out.text("x")
        }
        XCTAssertEqual(c.handle(rsa), Data([UInt8(SSHAgent.sFailure)]))
        let shortSeed = message(SSHAgent.cAddIdentity) { out in
            out.text("ssh-ed25519"); out.data(Data(repeating: 1, count: 32))
            out.data(Data(repeating: 1, count: 4)); out.text("x")
        }
        XCTAssertEqual(c.handle(shortSeed), Data([UInt8(SSHAgent.sFailure)]))
    }

    /// 库里那把不许被 REMOVE/REMOVE_ALL 顺手"删掉"
    func testRemoveOnlyTouchesEphemeral() throws {
        let keyring = FakeKeyring()
        keyring.storedBlob = blobA
        let c = core(keyring)
        var rm = SSHOut()
        rm.u8(SSHAgent.cRemoveIdentity)
        rm.data(blobA)
        XCTAssertEqual(c.handle(rm.payload()), Data([UInt8(SSHAgent.sFailure)]))

        keyring.ids = [SSHAgentIdentity(publicKeyBlob: blobA, comment: "库里的")]
        keyring.ephemeral = [(blobB, "临时的")]
        XCTAssertEqual(c.handle(message(SSHAgent.cRemoveAllIdentities)), Data([UInt8(SSHAgent.sSuccess)]))
        XCTAssertEqual(keyring.removeAllCalls, 1)
        XCTAssertEqual(keyring.ids.count, 1, "库里的身份不能靠 REMOVE_ALL 撤掉")
        XCTAssertTrue(keyring.ephemeral.isEmpty)
    }

    // MARK: - 分帧

    func testFrameSplitAcrossReads() throws {
        var out = SSHOut()
        out.u8(SSHAgent.cRequestIdentities)
        let framed = out.framed()
        var buf = Data(framed.prefix(2))
        XCTAssertNil(SSHFrame.take(&buf).payload)
        buf.append(Data(framed.dropFirst(2)))
        let (payload, tooBig) = SSHFrame.take(&buf)
        XCTAssertFalse(tooBig)
        XCTAssertEqual(payload, out.payload())
        XCTAssertTrue(buf.isEmpty, "取完一帧该把字节吃掉")
    }

    func testOversizedFrameIsFatal() throws {
        var buf = Data([0xFF, 0xFF, 0xFF, 0xFF])
        let r = SSHFrame.take(&buf)
        XCTAssertNil(r.payload)
        XCTAssertTrue(r.tooBig)
    }

    func testTwoFramesInOneRead() throws {
        var a = SSHOut(); a.u8(SSHAgent.cRequestIdentities)
        var b = SSHOut(); b.u8(SSHAgent.cRemoveAllIdentities)
        var buf = a.framed()
        buf.append(b.framed())
        XCTAssertEqual(SSHFrame.take(&buf).payload, a.payload())
        XCTAssertEqual(SSHFrame.take(&buf).payload, b.payload())
        XCTAssertNil(SSHFrame.take(&buf).payload)
    }
}

/// 真 socket 上的往返。单元层直接喂 payload，看不见分帧头这类错误 ——
/// 曾经应答漏发 4 字节长度头，`ssh-add -l` 立刻 `invalid format`，这里必须能自己抓住。
final class SSHAgentSocketTests: XCTestCase {
    private var dirs: [URL] = []
    private let kekBytes = Data((0..<32).map { UInt8($0 &+ 71) })

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
    }

    private func connectUNIX(_ path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw KeylandError("socket 失败") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        bindUNIXPath(path, to: &addr)
        let r = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard r == 0 else {
            close(fd)
            throw KeylandError("connect \(path) 失败：\(String(cString: strerror(errno)))")
        }
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    /// 发一帧，读一帧（长度头对不上就是 agent 的错）
    private func ask(_ fd: Int32, _ payload: Data) throws -> Data? {
        let framed = SSHFrame.wrap(payload)
        var sent = 0
        while sent < framed.count {
            let n = framed.withUnsafeBytes { p in
                send(fd, p.baseAddress!.advanced(by: sent), framed.count - sent, 0)
            }
            guard n > 0 else { throw KeylandError("send 失败") }
            sent += n
        }
        guard let head = try recvExact(fd, 4) else { return nil }
        let n = (Int(head[0]) << 24) | (Int(head[1]) << 16) | (Int(head[2]) << 8) | Int(head[3])
        XCTAssertLessThanOrEqual(n, SSHAgent.maxFrame, "应答长度字段本身就该守规矩")
        guard n > 0 else { return Data() }
        return try recvExact(fd, n)
    }

    private func recvExact(_ fd: Int32, _ n: Int) throws -> Data? {
        var out = Data()
        while out.count < n {
            var buf = [UInt8](repeating: 0, count: n - out.count)
            let r = recv(fd, &buf, buf.count, 0)
            if r == 0 { return out.isEmpty ? nil : out }
            guard r > 0 else {
                if errno == EINTR { continue }
                throw KeylandError("recv 失败：\(String(cString: strerror(errno)))")
            }
            out.append(contentsOf: buf[0..<r])
        }
        return out
    }

    private func startService() throws -> (AgentService, VaultPaths, VaultKeyring, Vault) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kl-sshsock-\(UUID().uuidString.prefix(8))")
        dirs.append(dir)
        let paths = VaultPaths(dir: dir)
        try paths.ensure()
        let vault = try Vault(paths: paths, keys: StaticKEKProvider(kek: kekBytes),
                              bearers: FileBearerStore(url: dir.appendingPathComponent("bearer.key")))
        try vault.addItem(slug: "default", kind: .sshKey, name: "github", value: Data(plainEd25519.utf8))
        let keyring = VaultKeyring(vault: vault)
        let config = AgentService.Config(port: 0, socketPath: paths.agentSocketURL.path,
                                         portFilePath: paths.portURL.path, lockPath: paths.lockURL.path,
                                         sshSocketPath: paths.sshSocketURL.path)
        let service = try AgentService(router: AgentRouter(vault: vault, bearer: "b", keyring: keyring),
                                       config: config, keyring: keyring)
        Thread { service.run() }.start()
        return (service, paths, keyring, vault)
    }

    func testIdentitiesRoundTripAndSecondRequestOnSameConnection() throws {
        let (service, paths, keyring, _) = try startService()
        defer { service.stop() }
        XCTAssertTrue(AgentService.probeUNIX(paths.sshSocketURL.path), "ssh.sock 该在听")
        let fd = try connectUNIX(paths.sshSocketURL.path)
        defer { close(fd) }

        var want = SSHOut()
        want.u8(SSHAgent.cRequestIdentities)
        guard let reply = try ask(fd, want.payload()) else { return XCTFail("没应答") }
        var r = SSHIn(reply)
        XCTAssertEqual(r.u8(), SSHAgent.sIdentitiesAnswer)
        XCTAssertEqual(r.u32(), 1)
        let blob = try XCTUnwrap(r.data())
        XCTAssertEqual(String(decoding: try XCTUnwrap(r.data()), as: UTF8.self), "keyland:default/dev/github")
        XCTAssertEqual(SSHKey.fingerprintSHA256(blob: blob), plainFingerprint)

        // 同一条连接再问一次：ssh 客户端整轮认证都复用这一条
        guard let again = try ask(fd, want.payload()) else { return XCTFail("第二条没应答") }
        XCTAssertEqual(again, reply)

        // 真的签一次，指纹对得上
        var sign = SSHOut()
        sign.u8(SSHAgent.cSignRequest)
        sign.data(blob)
        sign.data(Data("session".utf8))
        sign.u32(0)
        guard let sig = try ask(fd, sign.payload()) else { return XCTFail("签名没应答") }
        var sr = SSHIn(sig)
        XCTAssertEqual(sr.u8(), SSHAgent.sSignResponse)
        XCTAssertNotNil(sr.data())
        XCTAssertEqual(try keyring.status().filter { $0.usable }.count, 1)
    }

    /// 长度字段超上限：直接断连（不能内存里攒着）
    func testOversizedFrameClosesConnection() throws {
        let (service, paths, _, _) = try startService()
        defer { service.stop() }
        let fd = try connectUNIX(paths.sshSocketURL.path)
        defer { close(fd) }
        let bad: [UInt8] = [0x00, 0x20, 0x00, 0x00, 0x0b]   // 2 MiB + REQUEST_IDENTITIES
        _ = bad.withUnsafeBytes { send(fd, $0.baseAddress, bad.count, 0) }
        var buf = [UInt8](repeating: 0, count: 8)
        let n = recv(fd, &buf, buf.count, 0)
        XCTAssertEqual(n, 0, "超限之后 agent 必须把连接关掉，拿到 EOF 才算")
    }

    /// 三条监听里任一条没起来就整个失败，不能留下"http 在听但 ssh 没在听"的半截 agent
    func testRefusesToShareOnePathWithAgentSocket() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kl-sshsock-\(UUID().uuidString.prefix(8))")
        dirs.append(dir)
        let paths = VaultPaths(dir: dir)
        try paths.ensure()
        let vault = try Vault(paths: paths, keys: StaticKEKProvider(kek: kekBytes),
                              bearers: FileBearerStore(url: dir.appendingPathComponent("bearer.key")))
        let keyring = VaultKeyring(vault: vault)
        let config = AgentService.Config(port: 0, socketPath: paths.agentSocketURL.path,
                                         portFilePath: paths.portURL.path, lockPath: paths.lockURL.path,
                                         sshSocketPath: paths.agentSocketURL.path)
        XCTAssertThrowsError(try AgentService(router: AgentRouter(vault: vault, bearer: "b", keyring: keyring),
                                              config: config, keyring: keyring))
        // 只配路径没给钥匙环 = 不知道该拿什么签
        let config2 = AgentService.Config(port: 0, socketPath: paths.agentSocketURL.path,
                                          portFilePath: paths.portURL.path, lockPath: paths.lockURL.path,
                                          sshSocketPath: paths.sshSocketURL.path)
        XCTAssertThrowsError(try AgentService(router: AgentRouter(vault: vault, bearer: "b"), config: config2))
    }
}
