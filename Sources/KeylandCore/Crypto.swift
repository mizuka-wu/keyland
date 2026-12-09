import CryptoKit
import Foundation

/// 一条 item 的密文六元组（对应 `item` 表里的密文列）。
public struct SealedValue: Sendable, Equatable {
    public var alg: String
    public var kdfVer: Int
    public var wrappedDEK: Data
    public var dekNonce: Data
    public var cipher: Data
    public var cipherNonce: Data

    public init(alg: String, kdfVer: Int, wrappedDEK: Data, dekNonce: Data, cipher: Data, cipherNonce: Data) {
        self.alg = alg
        self.kdfVer = kdfVer
        self.wrappedDEK = wrappedDEK
        self.dekNonce = dekNonce
        self.cipher = cipher
        self.cipherNonce = cipherNonce
    }
}

/// 信封加密：KEK（Keychain）→ per-item DEK（随机 32 B，wrap 后随行存放）→ 值。
///
/// AAD 绑定（DESIGN.md §4）：
/// - `wrapped_dek` 绑 `item_id`：把别人的 DEK 挂到我这条 item 上会失败。
/// - `cipher` 绑 `item_id + version`：跨行搬运密文、或版本对不上（轮换/回滚写错）会失败，
///   而不是安静地把旧值当新值返回。
public enum Envelope {
    public static let alg = "AES-256-GCM"
    public static let currentKDFVersion = 1
    static let kekWrapContext = "kl-kek-v1|"
    static let itemContext = "kl-item-v1|"

    public static func kekAAD(itemId: String) -> Data { Data((kekWrapContext + itemId).utf8) }

    public static func itemAAD(itemId: String, version: Int) -> Data {
        Data("\(itemContext)\(itemId)|\(version)".utf8)
    }

    public static func key(_ bytes: Data) throws -> SymmetricKey {
        guard bytes.count == 32 else { throw KeylandError("密钥长度 \(bytes.count) B，应为 32 B") }
        return SymmetricKey(data: bytes)
    }

    /// 返回 (ciphertext||tag, nonce)。tag 拼在密文尾部，省两列。
    /// AAD 必须同时进 seal 和 open，否则绑定等于没做（这条踩过：seal 漏传 aad → 永远解不开）。
    /// nonce 交给 CryptoKit 生成，从 `combined`（nonce||ct||tag）里取前 12 B；
    /// 切分一律先转 `[UInt8]`，避开 `Data` 切片共享底层 buffer 的坑。
    private static func aesSeal(_ plain: Data, key: SymmetricKey, aad: Data) throws -> (cipher: Data, nonce: Data) {
        let box = try AES.GCM.seal(plain, using: key, authenticating: aad)
        guard let combined = box.combined else { throw KeylandError("AES-GCM 输出异常（combined 为 nil）") }
        let bytes = [UInt8](combined)
        guard bytes.count >= 12 + 16 else { throw KeylandError("AES-GCM 输出只有 \(bytes.count) B，比 nonce+tag 还短") }
        return (Data(bytes[12...]), Data(bytes[0..<12]))
    }

    private static func aesOpen(cipher: Data, nonce: Data, key: SymmetricKey, aad: Data, layer: String) throws -> Data {
        var bytes = [UInt8](nonce)
        guard bytes.count == 12 else { throw KeylandError("\(layer) 的 nonce 长度 \(bytes.count) B，应为 12 B") }
        let body = [UInt8](cipher)
        guard body.count >= 16 else { throw KeylandError("\(layer) 密文太短（\(body.count) B），库可能被截断") }
        bytes.append(contentsOf: body)
        let box = try AES.GCM.SealedBox(combined: Data(bytes))
        do {
            return try AES.GCM.open(box, using: key, authenticating: aad)
        } catch {
            throw KeylandError("\(layer)解密失败（密钥或 AAD 不匹配，或库被篡改）")
        }
    }

    public static func seal(plaintext: Data, kek: Data, itemId: String, version: Int) throws -> SealedValue {
        let kekKey = try key(kek)
        var dek = Util.randomBytes(32)
        defer { Util.wipe(&dek) }
        let wrapped = try aesSeal(dek, key: kekKey, aad: kekAAD(itemId: itemId))
        let body = try aesSeal(plaintext, key: SymmetricKey(data: dek), aad: itemAAD(itemId: itemId, version: version))
        return SealedValue(
            alg: alg,
            kdfVer: currentKDFVersion,
            wrappedDEK: wrapped.cipher,
            dekNonce: wrapped.nonce,
            cipher: body.cipher,
            cipherNonce: body.nonce
        )
    }

    public static func open(_ s: SealedValue, kek: Data, itemId: String, version: Int) throws -> Data {
        guard s.alg == alg else { throw KeylandError("不支持的算法 \(s.alg)") }
        guard s.kdfVer == currentKDFVersion else {
            throw KeylandError("不支持的 kdf_ver \(s.kdfVer)（当前只认 \(currentKDFVersion)）")
        }
        var dek = try aesOpen(cipher: s.wrappedDEK, nonce: s.dekNonce, key: try key(kek),
                              aad: kekAAD(itemId: itemId), layer: "DEK 解包")
        defer { Util.wipe(&dek) }
        return try aesOpen(cipher: s.cipher, nonce: s.cipherNonce, key: try key(dek),
                           aad: itemAAD(itemId: itemId, version: version), layer: "值")
    }
}
