import CryptoKit
import Foundation

public struct ParsedSSHKey: Sendable, Equatable {
    public enum Format: String, Sendable {
        case openssh  // openssh-key-v1（现代默认，公钥明文在文件里）
        case pem      // 老式 PEM（RSA/ECDSA `BEGIN RSA PRIVATE KEY`），离线推不出公钥
    }

    public let format: Format
    public let cipherName: String     // "none" / "aes256-ctr" / ...
    public let kdfName: String        // "none" / "bcrypt"
    public let keyType: String?       // "ssh-ed25519" / "ssh-rsa" / ...；老式 PEM 为 nil
    public let publicKeyBlob: Data?
    public let comment: String?       // openssh 私钥里没有 comment，留给调用方填
    public let kdfOptions: Data       // bcrypt 时是 string salt + uint32 rounds
    public let privateSection: Data   // 原样（可能被加密），未解密

    public var isEncrypted: Bool { cipherName != "none" }
    public var fingerprint: String? { publicKeyBlob.map { SSHKey.fingerprintSHA256(blob: $0) } }
}

/// 解出来的 ed25519 签名材料。只活在内存里（DESIGN §5）。
public struct Ed25519KeyPair: Sendable, Equatable {
    public let seed: Data        // 32 B
    public let publicKey: Data   // 32 B
    public let comment: String?
}

/// OpenSSH 私钥的离线读取（只解析，不解密）。
///
/// 关键点：`openssh-key-v1` 格式里 **公钥 blob 是明文存放的**，即使私钥段被
/// bcrypt+AES 加密。所以指纹可以离线算出来，不需要临时明文落盘、也不需要口令。
/// 老式 PEM（`BEGIN RSA PRIVATE KEY`）没有这个性质 ⇒ `publicKeyBlob == nil`，
/// 那种情况只能靠 `ssh-keygen -y`（要把私钥写成临时文件），M1 不做，交给调用方警告。
public enum SSHKey {
    static let magic = Data("openssh-key-v1\0".utf8)

    private struct Reader {
        let b: [UInt8]
        var i = 0

        mutating func u32() throws -> Int {
            guard b.count - i >= 4 else { throw KeylandError("openssh 私钥被截断（读长度）") }
            let v = (Int(b[i]) << 24) | (Int(b[i + 1]) << 16) | (Int(b[i + 2]) << 8) | Int(b[i + 3])
            i += 4
            return v
        }

        mutating func take(_ n: Int) throws -> [UInt8] {
            guard n >= 0, b.count - i >= n else { throw KeylandError("openssh 私钥被截断（读内容）") }
            defer { i += n }
            return Array(b[i..<(i + n)])
        }

        mutating func data() throws -> Data {
            let n = try u32()
            return Data(try take(n))
        }

        mutating func text() throws -> String {
            String(decoding: try data(), as: UTF8.self)
        }
    }

    /// 从 PEM 文本里取出 base64 主体。
    private static func derBody(_ pem: Data, beginMarker: String, endMarker: String) -> Data? {
        guard let text = String(data: pem, encoding: .utf8) else { return nil }
        guard let begin = text.range(of: beginMarker), let end = text.range(of: endMarker), begin.upperBound <= end.lowerBound
        else { return nil }
        let body = text[begin.upperBound..<end.lowerBound]
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: " ", with: "")
        return Data(base64Encoded: body)
    }

    public static func parsePrivate(_ pem: Data) throws -> ParsedSSHKey {
        let text = String(decoding: pem, as: UTF8.self)
        guard text.contains("PRIVATE KEY") else {
            throw KeylandError("不像私钥：文件里没有 \"PRIVATE KEY\" 标记（要存公钥/证书请当 secret 存）")
        }
        if let blob = derBody(pem, beginMarker: "-----BEGIN OPENSSH PRIVATE KEY-----",
                              endMarker: "-----END OPENSSH PRIVATE KEY-----") {
            return try parseOpenSSH(blob)
        }
        // 老式 PEM：`proc-type: 4,ENCRYPTED,DEK-MICROSOFT-...` 或 PKCS#8 `ENCRYPTED`
        let legacyEncrypted = text.contains("proc-type: 4,ENCRYPTED") || text.contains("BEGIN ENCRYPTED PRIVATE KEY")
        let type: String?
        if text.contains("BEGIN RSA PRIVATE KEY") { type = "ssh-rsa" }
        else if text.contains("BEGIN DSA PRIVATE KEY") { type = "ssh-dss" }
        else if text.contains("BEGIN EC PRIVATE KEY") { type = "ecdsa-sha2-nistp256" }
        else { type = nil }
        if type == nil, !legacyEncrypted {
            throw KeylandError("认不出的私钥格式：既不是 openssh-key-v1 也不是常见 PEM")
        }
        return ParsedSSHKey(format: .pem, cipherName: legacyEncrypted ? "pem-encrypted" : "none",
                            kdfName: legacyEncrypted ? "pem-dek-info" : "none",
                            keyType: type, publicKeyBlob: nil, comment: nil,
                            kdfOptions: Data(), privateSection: Data())
    }

    private static func parseOpenSSH(_ all: Data) throws -> ParsedSSHKey {
        var r = Reader(b: [UInt8](all))
        let head = try r.take(magic.count)
        guard Data(head) == magic else { throw KeylandError("openssh 私钥 magic 不对") }
        let cipherName = try r.text()
        let kdfName = try r.text()
        let kdfOptions = try r.data()
        let nkeys = try r.u32()
        guard nkeys == 1 else { throw KeylandError("暂不支持一个文件里放多把 key（nkeys=\(nkeys)）") }
        let pubBlob = try r.data()
        guard !pubBlob.isEmpty else { throw KeylandError("openssh 私钥里的公钥 blob 是空的") }
        // 私钥段长度必须和剩余字节吻合：存进去一把被截断的 key 等于让用户以为备份好了。
        // 带认证 tag 的算法（chacha20-poly1305）多 16 B tag，所以允许 privLen + authLen。
        let privLen = try r.u32()
        let remaining = r.b.count - r.i
        let authLen = Self.authTagLen(cipherName)
        guard privLen >= 4, privLen + authLen == remaining else {
            throw KeylandError("openssh 私钥不完整：私钥段声明 \(privLen) B（+\(authLen) B tag），实际剩 \(remaining) B")
        }
        let priv = Data(try r.take(privLen))
        var pr = Reader(b: [UInt8](pubBlob))
        let keyType = try pr.text()
        return ParsedSSHKey(format: .openssh, cipherName: cipherName, kdfName: kdfName,
                            keyType: keyType, publicKeyBlob: pubBlob, comment: nil,
                            kdfOptions: kdfOptions, privateSection: priv)
    }

    /// 有认证 tag 的私钥段算法：长度校验要把它算进去。解密另外拦（见 `ed25519Secret`）。
    static func authTagLen(_ cipherName: String) -> Int {
        cipherName == "chacha20-poly1305@openssh.com" ? 16 : 0
    }

    /// `aes{128,192,256}-ctr` → 密钥字节数；别的算法返回 nil。
    static func aesCTRKeyLen(_ cipherName: String) -> Int? {
        switch cipherName {
        case "aes128-ctr": return 16
        case "aes192-ctr": return 24
        case "aes256-ctr": return 32
        default: return nil
        }
    }

    /// 解出 ed25519 的签名材料（M3 只签 ed25519，见 DESIGN §7）。
    ///
    /// 私钥段**明文**布局（`sshkey.c:2959` 往后）：
    /// `uint32 check; uint32 check; string keytype; string pk(32); string sk(32|64); string comment;`
    /// 末尾填 `1,2,3,…`（`sshkey.c:2969`，校验在 `private2_check_padding`）。
    /// 口令路线是 `bcrypt` 派生 `key || iv` 一次拿全（`sshkey.c:3172`）再 AES-CTR ——
    /// 文件头 kdfoptions 里没有 IV，IV 是派生结果的第 keyLen 字节往后，别去找"存起来的 IV"。
    /// CTR 没有认证 tag ⇒ 完整性只能靠 check1==check2 + 那串填充，两者任一对不上就报口令错。
    public static func ed25519Secret(_ parsed: ParsedSSHKey, passphrase: String = "") throws -> Ed25519KeyPair {
        guard parsed.format == .openssh else {
            throw KeylandError("老式 PEM 私钥解不了（没有 openssh-key-v1 的私钥段），请用 openssh 格式")
        }
        guard parsed.keyType == "ssh-ed25519" else {
            throw KeylandError("暂时只会签 ed25519，这把是 \(parsed.keyType ?? "?")")
        }
        var plain = parsed.privateSection
        if parsed.isEncrypted {
            guard !passphrase.isEmpty else {
                throw KeylandError("这把 key 有口令（\(parsed.cipherName)/\(parsed.kdfName)），先跑 keyland unlock")
            }
            guard parsed.kdfName == "bcrypt" else {
                throw KeylandError("不支持的 kdf：\(parsed.kdfName)（openssh 私钥只认 bcrypt）")
            }
            guard let keyLen = aesCTRKeyLen(parsed.cipherName) else {
                throw KeylandError("不支持的私钥段算法：\(parsed.cipherName)"
                    + "（chacha20-poly1305 那层要单独写；用 ssh-keygen -Z aes256-ctr 重新导一份）")
            }
            var kr = Reader(b: [UInt8](parsed.kdfOptions))
            let salt = try kr.data()
            let rounds = try kr.u32()
            guard rounds >= 1 else { throw KeylandError("bcrypt rounds 是 0，文件不对") }
            guard let derived = BcryptPBKDF.derive(password: Data(passphrase.utf8), salt: salt,
                                                   keyLen: keyLen + 16, rounds: rounds) else {
                throw KeylandError("bcrypt_pbkdf 参数非法（rounds=\(rounds)）")
            }
            plain = try AESCTR.crypt(key: derived[0..<keyLen],
                                     counter: derived[keyLen..<(keyLen + 16)],
                                     parsed.privateSection)
        }
        var pr = Reader(b: [UInt8](plain))
        let check1 = try pr.u32()
        let check2 = try pr.u32()
        guard check1 == check2 else {
            throw KeylandError(parsed.isEncrypted ? "口令不对（check 值不匹配）" : "私钥段 check 值不匹配，文件被改过")
        }
        let keytype = try pr.text()
        guard keytype == "ssh-ed25519" else {
            throw KeylandError("私钥段里的类型是 \(keytype)，和文件头的 \(parsed.keyType ?? "?") 不一致")
        }
        let pk = try pr.data()
        guard pk.count == 32 else { throw KeylandError("ed25519 公钥段得是 32 B，拿到 \(pk.count) B") }
        let sk = try pr.data()
        guard sk.count == 32 || sk.count == 64 else {
            throw KeylandError("ed25519 私钥段得是 32 B（只有 seed）或 64 B（seed||pub），拿到 \(sk.count) B")
        }
        let comment = try pr.text()
        try checkPadding(&pr)
        // 真正的私钥 = 前 32 B；OpenSSH 存的是 seed||pub，Go 那边只存 seed
        let seed = sk.prefix(32)
        // 自证：从 seed 推出的公钥必须就是文件头里那个明文公钥。口令对了但取错了
        // 半截（比如把 pub 当 seed）也会在这里被抓住，不用等 ssh 认证失败再猜。
        do {
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            guard key.publicKey.rawRepresentation == pk else {
                throw KeylandError("从私钥段推出的公钥和文件里的对不上")
            }
        } catch let e as KeylandError {
            throw e
        } catch {
            throw KeylandError("ed25519 seed 不能用：\(error)")
        }
        if let blob = parsed.publicKeyBlob {
            var br = Reader(b: [UInt8](blob))
            _ = try br.text()
            let blobPK = try br.data()
            guard blobPK == pk else { throw KeylandError("私钥段里的公钥 ≠ 文件头里的公钥 blob") }
        }
        return Ed25519KeyPair(seed: Data(seed), publicKey: pk,
                              comment: comment.isEmpty ? nil : comment)
    }

    /// `private2_check_padding`：剩余字节必须是 1,2,3,…（255 之后回到 0 继续）。
    private static func checkPadding(_ r: inout Reader) throws {
        var i = 0
        while r.i < r.b.count {
            let pad = try r.take(1)[0]
            i += 1
            guard pad == UInt8(i & 0xff) else {
                throw KeylandError("私钥段填充不对（口令不对或文件被改过）")
            }
        }
    }

    /// OpenSSH 风格指纹：`SHA256:` + base64(sha256(blob))，去掉 padding（与 `ssh-keygen -lf` 一致）。
    public static func fingerprintSHA256(blob: Data) -> String {
        let digest = SHA256.hash(data: blob)
        return "SHA256:" + Data(digest).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    /// `ssh-ed25519 AAAAC3Nza... comment` → 公钥 blob（校验用）。
    public static func blob(fromPublicKeyLine line: String) -> Data? {
        let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
        guard parts.count >= 2 else { return nil }
        return Data(base64Encoded: String(parts[1]))
    }

    public static func publicKeyLine(blob: Data, comment: String = "") -> String? {
        guard var r = Optional(Reader(b: [UInt8](blob))) else { return nil }
        guard let type = try? r.text(), !type.isEmpty else { return nil }
        let b64 = blob.base64EncodedString()
        return comment.isEmpty ? "\(type) \(b64)" : "\(type) \(b64) \(comment)"
    }
}
