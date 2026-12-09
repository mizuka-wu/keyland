import CryptoKit
import XCTest
@testable import KeylandCore

// MARK: - M3 私钥段解密（bcrypt_pbkdf + AES-256-CTR）

/// 上游 OpenSSH 的回归 fixture（`regress/unittests/sshkey/testdata/ed25519_1{,_pw}`，
/// 口令 `mekmitasdigoat`，aes256-ctr/bcrypt/rounds=16）。用**别的实现**造的文件当向量：
/// Blowfish 的 endian、魔术串、pbkdf2 打散下标任何一处写错都解不回同一把 seed。
private let upstreamPlain = """
-----BEGIN OPENSSH PRIVATE KEY-----
b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
QyNTUxOQAAACBThupGO0X+FLQhbz8CoKPwc7V3JNsQuGtlsgN+F7SMGQAAAJjnj4Ao54+A
KAAAAAtzc2gtZWQyNTUxOQAAACBThupGO0X+FLQhbz8CoKPwc7V3JNsQuGtlsgN+F7SMGQ
AAAED3KgoDbjR54V7bdNpfKlQY5m20UK1QaHytkCR+6rZEDFOG6kY7Rf4UtCFvPwKgo/Bz
tXck2xC4a2WyA34XtIwZAAAAE0VEMjU1MTkgdGVzdCBrZXkgIzEBAg==
-----END OPENSSH PRIVATE KEY-----
"""

private let upstreamEncrypted = """
-----BEGIN OPENSSH PRIVATE KEY-----
b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABDKT56mBA
tXIMsWqmuuA2gdAAAAEAAAAAEAAAAzAAAAC3NzaC1lZDI1NTE5AAAAIFOG6kY7Rf4UtCFv
PwKgo/BztXck2xC4a2WyA34XtIwZAAAAoC13U47yfUOSZJePNUAwWXuFOk3aOKwPM5PMvK
0zwRnMZZjgn+tsMAYPwhsT3Mx3h5QzvVGFyFEqsiK7j4vAotD+LVQeBN5TwWbUBx4lnoGs
3iAfYVDakO/gNvVBDDGOqv5kdCc4cgn5HacjHQLKOAx6KzHe7JFn7uCywMdVVQjlpI6LHb
mHkaKiVX/C2oiRnsoe17HZ8Fxyt3vd1qNM8BE=
-----END OPENSSH PRIVATE KEY-----
"""

private let upstreamPublicLine = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFOG6kY7Rf4UtCFvPwKgo/BztXck2xC4a2WyA34XtIwZ ED25519 test key #1"

final class SSHDecryptTests: XCTestCase {
    func testUnencryptedSeedDerivesStoredPublicKey() throws {
        let parsed = try SSHKey.parsePrivate(Data(plainEd25519.utf8))
        let kp = try SSHKey.ed25519Secret(parsed)
        XCTAssertEqual(kp.seed.count, 32)
        XCTAssertEqual(kp.publicKey.count, 32)
        XCTAssertEqual(kp.comment, "keyland-fixture")
        // 文件头里的明文公钥 == seed 推出来的公钥（函数内部已经比过，这里把结论钉住）
        let blob = parsed.publicKeyBlob!
        XCTAssertEqual(SSHKey.publicKeyLine(blob: blob, comment: "c")?
            .hasPrefix("ssh-ed25519 AAAA"), true)
        XCTAssertEqual(SSHKey.fingerprintSHA256(blob: blob), plainFingerprint)
    }

    func testPassphraseDecryptMatchesStoredFingerprint() throws {
        let parsed = try SSHKey.parsePrivate(Data(encryptedEd25519.utf8))
        let kp = try SSHKey.ed25519Secret(parsed, passphrase: "pw123")
        // 解出来的公钥拼成 blob 之后，指纹必须等于 M1 从明文公钥段算出的那个
        var blob = Data()
        func put(_ d: Data) {
            blob.append(UInt8(d.count >> 24)); blob.append(UInt8(d.count >> 16))
            blob.append(UInt8(d.count >> 8)); blob.append(UInt8(d.count)); blob.append(d)
        }
        put(Data("ssh-ed25519".utf8)); put(kp.publicKey)
        XCTAssertEqual(SSHKey.fingerprintSHA256(blob: blob), encryptedFingerprint)
    }

    func testWrongPassphraseFailsLoud() throws {
        let parsed = try SSHKey.parsePrivate(Data(encryptedEd25519.utf8))
        XCTAssertThrowsError(try SSHKey.ed25519Secret(parsed, passphrase: "pw124")) { e in
            XCTAssertTrue("\(e)".contains("口令"), "报错没说清是口令问题：\(e)")
        }
    }

    /// 空口令不许硬试 KDF（一次 bcrypt 要几百毫秒），得直接指路 unlock
    func testEmptyPassphrasePointsAtUnlock() throws {
        let parsed = try SSHKey.parsePrivate(Data(encryptedEd25519.utf8))
        XCTAssertThrowsError(try SSHKey.ed25519Secret(parsed)) { e in
            XCTAssertTrue("\(e)".contains("unlock"), "\(e)")
        }
    }

    /// 跨实现向量：上游明文版与加密版是同一把 key ⇒ seed 必须逐字节相同
    func testUpstreamOpenSSHFixtureCrossCheck() throws {
        let plain = try SSHKey.parsePrivate(Data(upstreamPlain.utf8))
        let enc = try SSHKey.parsePrivate(Data(upstreamEncrypted.utf8))
        XCTAssertEqual(enc.cipherName, "aes256-ctr")
        XCTAssertEqual(enc.kdfName, "bcrypt")
        XCTAssertEqual(plain.fingerprint, enc.fingerprint, "两个 fixture 本该是同一把 key")
        let fromPlain = try SSHKey.ed25519Secret(plain)
        let fromEnc = try SSHKey.ed25519Secret(enc, passphrase: "mekmitasdigoat")
        XCTAssertEqual(fromEnc.seed, fromPlain.seed, "解出来的 seed 与上游明文版不同 = KDF 写错了")
        XCTAssertEqual(fromEnc.publicKey, fromPlain.publicKey)
        XCTAssertEqual(fromEnc.comment, "ED25519 test key #1")
        XCTAssertEqual(SSHKey.blob(fromPublicKeyLine: upstreamPublicLine), enc.publicKeyBlob)
    }

    func testUpstreamWrongPassphraseRejected() throws {
        let enc = try SSHKey.parsePrivate(Data(upstreamEncrypted.utf8))
        XCTAssertThrowsError(try SSHKey.ed25519Secret(enc, passphrase: "mekmitasdigoatX"))
    }

    /// CTR 没有认证 tag ⇒ 改一个字节必须被 check 值/填充抓住，不能解出垃圾 key
    func testTamperedPrivateSectionRejected() throws {
        let pem = flipLastBodyByte(encryptedEd25519)
        let parsed = try SSHKey.parsePrivate(Data(pem.utf8))
        XCTAssertThrowsError(try SSHKey.ed25519Secret(parsed, passphrase: "pw123")) { e in
            XCTAssertTrue("\(e)".contains("填充") || "\(e)".contains("check"), "\(e)")
        }
    }

    func testOldPEMRefusedWithAdvice() throws {
        let legacy = """
-----BEGIN RSA PRIVATE KEY-----
MAAAAwAAAADmgf9B
-----END RSA PRIVATE KEY-----
"""
        let parsed = try SSHKey.parsePrivate(Data(legacy.utf8))
        XCTAssertThrowsError(try SSHKey.ed25519Secret(parsed)) { e in
            XCTAssertTrue("\(e)".contains("PEM"), "\(e)")
        }
    }

    private func flipLastBodyByte(_ pem: String) -> String {
        let body = pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        var raw = [UInt8](Data(base64Encoded: body)!)
        raw[raw.count - 1] ^= 0x01
        let b64 = Data(raw).base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed])
        return "-----BEGIN OPENSSH PRIVATE KEY-----\n\(b64)\n-----END OPENSSH PRIVATE KEY-----"
    }
}
