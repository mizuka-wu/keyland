import CryptoKit
import Foundation

/// OpenSSH agent 协议（DESIGN §7）。
///
/// 线上格式与 HTTP 那套完全不同：每条消息 `uint32 长度 + payload`，payload 首字节是消息号，
/// 字符串是 `uint32 长度 + 字节`。消息号抄自 OpenSSH 的 `authfd.h:77`，帧上限抄
/// `ssh-agent.c` 的 `AGENT_MAX_LEN`（256 KiB）。
/// 我们**不**实现 protocol 1 的身份列表、smartcard、以及 `SSH_AGENTC_LOCK`（那是
/// ssh-agent 自己的口令锁，keyland 的锁是 `keyland lock`）——一律回 `SSH_AGENT_FAILURE`。
public enum SSHAgent {
    static let cRequestIdentities = 11
    static let sIdentitiesAnswer = 12
    static let cSignRequest = 13
    static let sSignResponse = 14
    static let cAddIdentity = 17
    static let cRemoveIdentity = 18
    static let cRemoveAllIdentities = 19
    static let sFailure = 5
    static let sSuccess = 6
    static let cExtension = 27
    static let sExtensionFailure = 28
    static let maxFrame = 256 * 1024
    static let maxSignData = 256 * 1024
}

/// 一条可签的身份：公钥 blob + 给 `ssh-add -l` 看的注释。
public struct SSHAgentIdentity: Sendable, Equatable {
    public let publicKeyBlob: Data
    public let comment: String

    public init(publicKeyBlob: Data, comment: String) {
        self.publicKeyBlob = publicKeyBlob
        self.comment = comment
    }
}

/// 库里的 ssh 条目的可签状态（`GET /v1/ssh/identities` 用）。
public struct SSHIdentityState: Sendable, Equatable {
    public let project: String
    public let environment: String
    public let name: String
    public let fingerprint: String
    public let keyType: String
    /// 现在就能签（没口令，或已经 unlock）
    public let usable: Bool
    /// 不能签的原因，能签时是 nil
    public let reason: String?
    /// unlock 的到期时间（unix 秒），长期有效的条目是 nil
    public let expiresAt: Int?

    public init(project: String, environment: String, name: String, fingerprint: String,
                keyType: String, usable: Bool, reason: String?, expiresAt: Int?) {
        self.project = project
        self.environment = environment
        self.name = name
        self.fingerprint = fingerprint
        self.keyType = keyType
        self.usable = usable
        self.reason = reason
        self.expiresAt = expiresAt
    }
}

public enum SSHRemoveOutcome: Sendable {
    case removed       // 临时加的 key 撤掉了
    case storedKey     // 这是库里的条目，agent 无权替你删库
    case unknown
}

/// agent 需要的能力。协议层只认这个接口，密钥从哪来（库、临时、以后 hardware）它不管，
/// 这样消息编解码能拿假实现单测。
public protocol SSHAgentKeyring: AnyObject {
    /// 现在能签的身份（库里的 + `ssh-add` 临时加的）
    func identities() -> [SSHAgentIdentity]
    /// 用 blob 指定的那把签 `data`，返回**完整签名 blob**（`string alg || string sig`）。
    /// 签不了就抛（协议层翻成 `SSH_AGENT_FAILURE`）。
    func sign(blob: Data, data: Data) throws -> Data
    func addEphemeral(publicKey: Data, seed: Data, comment: String) throws
    func removeEphemeral(blob: Data) -> SSHRemoveOutcome
    /// 只清临时加的；返回清掉几条
    @discardableResult func removeAllEphemeral() -> Int
    /// 详细状态（给 CLI/菜单用），按库里的条目列
    func status() throws -> [SSHIdentityState]
    /// `ssh-add` 临时加进来几条
    func ephemeralCount() -> Int
    /// 口令解锁库里的某把 key；`ttl` 为 nil 表示到 agent 退出为止。返回到期时间（nil = 不过期）。
    @discardableResult func unlock(project: String?, environment: String?, name: String,
                                   passphrase: String, ttl: Int?) throws -> Int?
    /// 立刻收回内存里的签名材料
    @discardableResult func lock(project: String?, environment: String?, name: String) throws -> Bool
}

// MARK: - 线上编码

/// agent 消息的读端（带越界检查；对端是别的程序，不能信长度字段）。
struct SSHIn {
    private let b: [UInt8]
    private var i = 0

    init(_ data: Data) {
        b = [UInt8](data)
    }

    var isEmpty: Bool { i >= b.count }

    mutating func u8() -> Int? {
        guard i < b.count else { return nil }
        defer { i += 1 }
        return Int(b[i])
    }

    mutating func u32() -> Int? {
        guard b.count - i >= 4 else { return nil }
        let v = (Int(b[i]) << 24) | (Int(b[i + 1]) << 16) | (Int(b[i + 2]) << 8) | Int(b[i + 3])
        i += 4
        return v
    }

    mutating func data() -> Data? {
        guard let n = u32(), n >= 0, b.count - i >= n else { return nil }
        defer { i += n }
        return Data(b[i..<(i + n)])
    }

    /// 剩下没读的字节
    mutating func rest() -> Data {
        defer { i = b.count }
        return Data(b[i...])
    }
}

/// agent 消息的写端。
struct SSHOut {
    private var b = [UInt8]()

    mutating func u8(_ v: Int) { b.append(UInt8(truncatingIfNeeded: v)) }

    mutating func u32(_ v: Int) {
        b.append(UInt8((v >> 24) & 0xff))
        b.append(UInt8((v >> 16) & 0xff))
        b.append(UInt8((v >> 8) & 0xff))
        b.append(UInt8(v & 0xff))
    }

    mutating func data(_ d: Data) {
        u32(d.count)
        b.append(contentsOf: d)
    }

    mutating func text(_ s: String) { data(Data(s.utf8)) }

    func framed() -> Data { SSHFrame.wrap(payload()) }

    /// 不加分帧头的裸 payload（嵌进别的消息时用）
    func payload() -> Data { Data(b) }
}

/// 一帧 = `uint32 长度 + payload`。收的方向 `take`，发的方向 `wrap`，
/// 两头必须成对用：漏了 `wrap` 的话客户端读到的第一条 4 字节就是应答的开头，
/// 直接判 "invalid format"（真撞上过一次，`ssh-add -l` 立刻罢工）。
enum SSHFrame {
    /// 给 payload 加分帧头
    static func wrap(_ payload: Data) -> Data {
        var out = Data(capacity: payload.count + 4)
        let n = payload.count
        out.append(UInt8((n >> 24) & 0xff))
        out.append(UInt8((n >> 16) & 0xff))
        out.append(UInt8((n >> 8) & 0xff))
        out.append(UInt8(n & 0xff))
        out.append(payload)
        return out
    }

    /// 返回 (帧 payload, 是否超限)。超限是致命错误，调用方该断开连接。
    static func take(_ buf: inout Data) -> (payload: Data?, tooBig: Bool) {
        guard buf.count >= 4 else { return (nil, false) }
        let n = (Int(buf[buf.startIndex]) << 24) | (Int(buf[buf.startIndex + 1]) << 16)
            | (Int(buf[buf.startIndex + 2]) << 8) | Int(buf[buf.startIndex + 3])
        if n < 0 || n > SSHAgent.maxFrame { return (nil, true) }
        guard buf.count - 4 >= n else { return (nil, false) }
        let payload = buf.subdata(in: (buf.startIndex + 4)..<(buf.startIndex + 4 + n))
        buf.removeSubrange(buf.startIndex..<(buf.startIndex + 4 + n))
        return (payload, false)
    }
}

// MARK: - 消息分发

/// agent 协议的消息分发。没有 socket、没有密钥，纯函数式：给它一条 payload，
/// 它回一条 payload（nil = 不该有回应）。
public final class SSHAgentCore {
    private let keyring: any SSHAgentKeyring
    /// 拒绝/异常的人类可读原因，进 agent 日志（不进协议响应——协议只有 FAILURE）
    public var onNote: ((String) -> Void)?

    public init(keyring: any SSHAgentKeyring) {
        self.keyring = keyring
    }

    public func handle(_ message: Data) -> Data? {
        var r = SSHIn(message)
        guard let type = r.u8() else { return nil }
        switch type {
        case SSHAgent.cRequestIdentities:
            return identities()
        case SSHAgent.cSignRequest:
            return sign(&r)
        case SSHAgent.cAddIdentity:
            return add(&r)
        case SSHAgent.cRemoveIdentity:
            return remove(&r)
        case SSHAgent.cRemoveAllIdentities:
            let n = keyring.removeAllEphemeral()
            note("撤掉 \(n) 条临时加的 key（库里的条目不动）")
            return success()
        case SSHAgent.cExtension:
            let name = r.data().map { String(decoding: $0, as: UTF8.self) } ?? "?"
            note("不支持的扩展：\(name)")
            var out = SSHOut()
            out.u8(SSHAgent.sExtensionFailure)
            return out.payload()
        default:
            note("消息号 \(type) 不支持")
            return failure()
        }
    }

    // MARK: 各消息

    private func identities() -> Data {
        let ids = keyring.identities()
        var out = SSHOut()
        out.u8(SSHAgent.sIdentitiesAnswer)
        out.u32(ids.count)
        for id in ids {
            out.data(id.publicKeyBlob)
            out.text(id.comment)
        }
        return out.payload()
    }

    private func sign(_ r: inout SSHIn) -> Data? {
        guard let blob = r.data(), let data = r.data(), let flags = r.u32() else {
            note("签名请求残缺")
            return failure()
        }
        // flags 里只有 RSA 的 sha2 选择位与 ssh1 的 OLD_SIGNATURE；ed25519 必须是 0。
        // 客户端要求的行为我们做不到时**不能装成做到了**，所以非 0 直接拒。
        guard flags == 0 else {
            note("签名请求带了 flags=\(flags)，我们只有 ed25519，做不到照单执行")
            return failure()
        }
        guard data.count <= SSHAgent.maxSignData else {
            note("签名请求的数据太大：\(data.count) B")
            return failure()
        }
        do {
            let sig = try keyring.sign(blob: blob, data: data)
            var out = SSHOut()
            out.u8(SSHAgent.sSignResponse)
            out.data(sig)
            return out.payload()
        } catch let e as KeylandError {
            note("签名被拒：\(e.message)")
            return failure()
        } catch {
            note("签名失败：\(error)")
            return failure()
        }
    }

    private func add(_ r: inout SSHIn) -> Data? {
        guard let typeData = r.data(), let pk = r.data(), let sk = r.data(), let comment = r.data() else {
            note("ADD_IDENTITY 残缺")
            return failure()
        }
        let keyType = String(decoding: typeData, as: UTF8.self)
        guard keyType == "ssh-ed25519" else {
            note("临时加 key 只支持 ed25519，拿到 \(keyType)")
            return failure()
        }
        guard sk.count == 32 || sk.count == 64, pk.count == 32 else {
            note("临时加的 ed25519 长度不对（pk=\(pk.count) sk=\(sk.count)）")
            return failure()
        }
        do {
            try keyring.addEphemeral(publicKey: pk, seed: sk.prefix(32),
                                     comment: String(decoding: comment, as: UTF8.self))
            return success()
        } catch let e as KeylandError {
            note("临时加 key 被拒：\(e.message)")
            return failure()
        } catch {
            note("临时加 key 失败：\(error)")
            return failure()
        }
    }

    private func remove(_ r: inout SSHIn) -> Data? {
        guard let blob = r.data() else { return failure() }
        switch keyring.removeEphemeral(blob: blob) {
        case .removed:
            return success()
        case .storedKey:
            note("REMOVE_IDENTITY 指的是库里的条目：agent 不替你删库（要删跑 keyland rm）")
            return failure()
        case .unknown:
            note("REMOVE_IDENTITY：没有这把 key")
            return failure()
        }
    }

    private func success() -> Data {
        var out = SSHOut()
        out.u8(SSHAgent.sSuccess)
        return out.payload()
    }

    private func failure() -> Data {
        var out = SSHOut()
        out.u8(SSHAgent.sFailure)
        return out.payload()
    }

    private func note(_ msg: String) { onNote?(msg) }
}
