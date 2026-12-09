import XCTest
@testable import KeylandCore

/// fixture 由 `ssh-keygen -t ed25519` 现造，只用于测试，无使用价值。
let plainEd25519 = """
-----BEGIN OPENSSH PRIVATE KEY-----
b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
QyNTUxOQAAACC3Xo30Q4ZXLzfkOrIlcvCP1f3T6SUsHbPFmos2pQbOtAAAAJj5sZAd+bGQ
HQAAAAtzc2gtZWQyNTUxOQAAACC3Xo30Q4ZXLzfkOrIlcvCP1f3T6SUsHbPFmos2pQbOtA
AAAEDwm1lgLa71c+WWUJtEd9TDlWjTT6eLG66LQFbmYYZfm7dejfRDhlcvN+Q6siVy8I/V
/dPpJSwds8WaizalBs60AAAAD2tleWxhbmQtZml4dHVyZQECAwQFBg==
-----END OPENSSH PRIVATE KEY-----
"""

let plainFingerprint = "SHA256:E9XZYSOoY6cU+Ol35EiElu84AHqACTdPlJvIGHAFtr8"

/// 同一套格式但带口令（-N pw123）：公钥段仍是明文，所以指纹照样能算。
let encryptedEd25519 = """
-----BEGIN OPENSSH PRIVATE KEY-----
b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABAE6wawJm
dlAFt+hhnXKMTlAAAAGAAAAAEAAAAzAAAAC3NzaC1lZDI1NTE5AAAAIEwcTFNSk5i1Gn5v
123NLeBQIgHM3eZBbSH+A70OIzGaAAAAkADJdVTBlUONyOUl29y7uqwgGNgBMOrQtbQ0ms
kUGsnF4OsqHTYwN6oSVjFiLR9Sq8gU/DULzXmPPnKfSJ9F9L+Slh1JySEHXIAfcfiAdLQ5
ZLail/G8kfK9/7rzJ1mUF2GiNBpNSunSSZB5Ch+O1XUUmOJcZT4+8gDZMYnNXiLOSl0mYZ
bzaX69cgf5AJsXhg==
-----END OPENSSH PRIVATE KEY-----
"""

let encryptedFingerprint = "SHA256:em+eJb04JRMkZGYYuR1SvAy08m+bIctBnLVBUVkmbqQ"

final class SSHTests: XCTestCase {
    func testParseUnencrypted() throws {
        let parsed = try SSHKey.parsePrivate(Data(plainEd25519.utf8))
        XCTAssertEqual(parsed.format, .openssh)
        XCTAssertEqual(parsed.keyType, "ssh-ed25519")
        XCTAssertEqual(parsed.cipherName, "none")
        XCTAssertEqual(parsed.kdfName, "none")
        XCTAssertFalse(parsed.isEncrypted)
        XCTAssertEqual(parsed.fingerprint, plainFingerprint)
    }

    /// 带口令的 key 也能离线拿指纹（公钥段是明文），这条决定了"存进库就能列指纹"不用要口令。
    func testEncryptedKeyStillGivesFingerprint() throws {
        let parsed = try SSHKey.parsePrivate(Data(encryptedEd25519.utf8))
        XCTAssertEqual(parsed.format, .openssh)
        XCTAssertTrue(parsed.isEncrypted)
        XCTAssertEqual(parsed.cipherName, "aes256-ctr")
        XCTAssertEqual(parsed.kdfName, "bcrypt")
        XCTAssertEqual(parsed.fingerprint, encryptedFingerprint)
    }

    /// 与 OpenSSH 自己对答案：把它 `ssh-keygen -y` 推出来的公钥算指纹，必须和我们的一致。
    func testFingerprintAgreesWithOpenSSH() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("kl-ssh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let priv = dir.appendingPathComponent("id")
        // OpenSSH 要求 PEM 的 END 行以换行结尾，少了它 ssh-keygen 直接报 bad key file
        try Data((plainEd25519 + "\n").utf8).write(to: priv)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: priv.path)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        p.arguments = ["-y", "-f", priv.path]
        let pipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = pipe
        p.standardError = errPipe
        do { try p.run() } catch { throw XCTSkip("这台机器跑不了 ssh-keygen：\(error)") }
        p.waitUntilExit()
        let pub = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let err = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(p.terminationStatus == 0, "ssh-keygen -y 失败（rc=\(p.terminationStatus)）：\(err)")

        guard let blob = SSHKey.blob(fromPublicKeyLine: pub) else { return XCTFail("公钥行解析失败：\(pub)") }
        XCTAssertEqual(SSHKey.fingerprintSHA256(blob: blob), plainFingerprint)
        XCTAssertEqual(try SSHKey.parsePrivate(Data(plainEd25519.utf8)).fingerprint,
                       SSHKey.fingerprintSHA256(blob: blob))
    }

    func testPublicKeyLineRoundTrip() throws {
        let parsed = try SSHKey.parsePrivate(Data(plainEd25519.utf8))
        let blob = try XCTUnwrap(parsed.publicKeyBlob)
        let line = try XCTUnwrap(SSHKey.publicKeyLine(blob: blob, comment: "keyland"))
        XCTAssertTrue(line.hasPrefix("ssh-ed25519 "))
        XCTAssertTrue(line.hasSuffix(" keyland"))
        XCTAssertEqual(SSHKey.blob(fromPublicKeyLine: line), blob)
    }

    func testLegacyPEMHasNoOfflineFingerprint() throws {
        // 只需触发分支：这条路径不解析 base64，只看 PEM 头
        let pem = "-----BEGIN RSA PRIVATE KEY-----\nMIIBOgIBAAJb6qj\n-----END RSA PRIVATE KEY-----\n"
        let parsed = try SSHKey.parsePrivate(Data(pem.utf8))
        XCTAssertEqual(parsed.format, .pem)
        XCTAssertEqual(parsed.keyType, "ssh-rsa")
        XCTAssertNil(parsed.publicKeyBlob)
        XCTAssertNil(parsed.fingerprint)
    }

    func testLegacyEncryptedPEMIsDetected() throws {
        let pem = "-----BEGIN ENCRYPTED PRIVATE KEY-----\nMIIF...\n-----END ENCRYPTED PRIVATE KEY-----\n"
        let parsed = try SSHKey.parsePrivate(Data(pem.utf8))
        XCTAssertTrue(parsed.isEncrypted)
    }

    func testNonPrivateKeyRejected() throws {
        XCTAssertThrowsError(try SSHKey.parsePrivate(Data("just some text".utf8)))
        XCTAssertThrowsError(try SSHKey.parsePrivate(Data("-----BEGIN PUBLIC KEY-----\nAAAA\n-----END PUBLIC KEY-----".utf8)))
    }

    /// 被截断/改坏的 openssh blob 要报错，不能返回半截指纹。
    func testTruncatedBlobRejected() throws {
        let body = plainEd25519
            .replacingOccurrences(of: "-----BEGIN OPENSSH PRIVATE KEY-----\n", with: "")
            .replacingOccurrences(of: "\n-----END OPENSSH PRIVATE KEY-----", with: "")
            .replacingOccurrences(of: "\n", with: "")
        let raw = try XCTUnwrap(Data(base64Encoded: body))
        for cut in [4, 20, 40, 70] {
            let folded = Data(raw.prefix(raw.count - cut)).base64EncodedString().prefix(every: 70)
            let pem = "-----BEGIN OPENSSH PRIVATE KEY-----\n\(folded)-----END OPENSSH PRIVATE KEY-----"
            XCTAssertThrowsError(try SSHKey.parsePrivate(Data(pem.utf8)), "截掉 \(cut) B 应该报错")
        }
    }

    func testVaultStoresSSHKeyWithDerivedFingerprint() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("kl-ssh-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let vault = try Vault(paths: VaultPaths(dir: dir),
                              keys: StaticKEKProvider(kek: Data(repeating: 11, count: 32)))
        let parsed = try SSHKey.parsePrivate(Data(plainEd25519.utf8))
        let item = try vault.addItem(slug: "default", kind: .sshKey, name: "id_ed25519",
                                     value: Data(plainEd25519.utf8), hint: parsed.fingerprint)
        XCTAssertEqual(item.publicHint, plainFingerprint)
        // 取回原字节（导出路径的正确性前提）
        XCTAssertEqual(try vault.plaintext(of: item), Data(plainEd25519.utf8))
    }
}

private extension String {
    /// 简单折行，只为拼出"合法但被截断"的 PEM。
    func prefix(every n: Int) -> String {
        var out = ""
        var idx = startIndex
        while idx < endIndex {
            let next = index(idx, offsetBy: n, limitedBy: endIndex) ?? endIndex
            out += self[idx..<next] + "\n"
            idx = next
        }
        return out
    }
}