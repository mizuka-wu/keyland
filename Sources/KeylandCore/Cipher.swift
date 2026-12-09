import CommonCrypto
import Foundation

/// OpenSSH 私钥段用的流密码（AES-CTR）。CryptoKit 故意不给 CTR，所以走 CommonCrypto。
///
/// CTR 加解密同一个操作，OpenSSH 的 `aes256-ctr` 计数器是整块 16 B 大端自增
/// （不是 `-ctr@openssh.com` 那种 8 B "ng" 变体），对应 `kCCModeOptionCTR_BE`。
enum AESCTR {
    /// key 决定 AES-128/192/256；counter 必须是 16 B 的初始计数器块。
    static func crypt(key: Data, counter: Data, _ data: Data) throws -> Data {
        guard [16, 24, 32].contains(key.count) else {
            throw KeylandError("AES 密钥长度得是 16/24/32 B，拿到 \(key.count) B")
        }
        guard counter.count == 16 else {
            throw KeylandError("AES-CTR 的计数器块得是 16 B，拿到 \(counter.count) B")
        }
        var out = Data(count: data.count)
        guard !data.isEmpty else { return out }
        var ref: CCCryptorRef?
        let created: CCCryptorStatus = key.withUnsafeBytes { kp in
            counter.withUnsafeBytes { cp in
                CCCryptorCreateWithMode(CCOperation(kCCDecrypt), CCMode(kCCModeCTR),
                                        CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
                                        cp.baseAddress, kp.baseAddress, key.count,
                                        nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &ref)
            }
        }
        guard created == kCCSuccess, let ref else {
            throw KeylandError("CCCryptorCreateWithMode 失败：\(created)")
        }
        defer { CCCryptorRelease(ref) }
        var moved = 0
        let status: CCCryptorStatus = data.withUnsafeBytes { sp in
            out.withUnsafeMutableBytes { dp in
                CCCryptorUpdate(ref, sp.baseAddress, data.count,
                                dp.baseAddress, dp.count, &moved)
            }
        }
        guard status == kCCSuccess else {
            throw KeylandError("CCCryptorUpdate 失败：\(status)")
        }
        out.count = moved
        return out
    }
}
