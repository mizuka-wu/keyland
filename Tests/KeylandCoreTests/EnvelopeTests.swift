import XCTest
@testable import KeylandCore

final class EnvelopeTests: XCTestCase {
    let kek = Data((0..<32).map { UInt8($0 &+ 1) })
    let plain = Data("ghp_abcdefghijklmnop0123456789".utf8)

    func testRoundTrip() throws {
        let sealed = try Envelope.seal(plaintext: plain, kek: kek, itemId: "item-a", version: 1)
        XCTAssertNotEqual(sealed.cipher, plain)
        XCTAssertEqual(sealed.alg, Envelope.alg)
        XCTAssertEqual(sealed.kdfVer, Envelope.currentKDFVersion)
        XCTAssertEqual(try Envelope.open(sealed, kek: kek, itemId: "item-a", version: 1), plain)
    }

    func testSamePlaintextSealsDifferently() throws {
        let a = try Envelope.seal(plaintext: plain, kek: kek, itemId: "item-a", version: 1)
        let b = try Envelope.seal(plaintext: plain, kek: kek, itemId: "item-a", version: 1)
        XCTAssertNotEqual(a.cipher, b.cipher)
        XCTAssertNotEqual(a.dekNonce, b.dekNonce)
    }

    func testWrongKEKFailswithReadableError() throws {
        let sealed = try Envelope.seal(plaintext: plain, kek: kek, itemId: "item-a", version: 1)
        let other = Data((0..<32).map { UInt8($0 &+ 2) })
        XCTAssertThrowsError(try Envelope.open(sealed, kek: other, itemId: "item-a", version: 1)) { error in
            XCTAssertTrue(String(describing: error).contains("解密失败"), "错误文案要能看懂: \(error)")
        }
    }

    /// 跨行搬密文（同机 root 改库最常见的手法）必须失败；顺带确认正常路径没被我一起弄坏。
    func testCipherSwapAcrossItemsFails() throws {
        let a = try Envelope.seal(plaintext: plain, kek: kek, itemId: "item-a", version: 1)
        let other = Data("别的值".utf8)
        let b = try Envelope.seal(plaintext: other, kek: kek, itemId: "item-b", version: 1)
        XCTAssertEqual(try Envelope.open(b, kek: kek, itemId: "item-b", version: 1), other)
        XCTAssertThrowsError(try Envelope.open(b, kek: kek, itemId: "item-a", version: 1))
        XCTAssertThrowsError(try Envelope.open(a, kek: kek, itemId: "item-b", version: 1))
    }

    /// DEK 也不能换着挂（否则 A 的 DEK 能解 A 的值就等于绑定无效）。
    func testWrappedDEKSwapFails() throws {
        let a = try Envelope.seal(plaintext: plain, kek: kek, itemId: "item-a", version: 1)
        let b = try Envelope.seal(plaintext: plain, kek: kek, itemId: "item-b", version: 1)
        XCTAssertEqual(try Envelope.open(b, kek: kek, itemId: "item-b", version: 1), plain)
        let frankenstein = SealedValue(alg: a.alg, kdfVer: a.kdfVer, wrappedDEK: b.wrappedDEK,
                                       dekNonce: b.dekNonce, cipher: a.cipher, cipherNonce: a.cipherNonce)
        XCTAssertThrowsError(try Envelope.open(frankenstein, kek: kek, itemId: "item-a", version: 1))
    }

    /// 版本对不上（轮换/回滚写错）不能安静返回旧值。
    func testVersionMismatchFails() throws {
        let v1 = try Envelope.seal(plaintext: plain, kek: kek, itemId: "item-a", version: 1)
        XCTAssertEqual(try Envelope.open(v1, kek: kek, itemId: "item-a", version: 1), plain)
        XCTAssertThrowsError(try Envelope.open(v1, kek: kek, itemId: "item-a", version: 2))
    }

    func testSingleBitFlipFails() throws {
        for field in 0..<2 {
            var sealed = try Envelope.seal(plaintext: plain, kek: kek, itemId: "item-a", version: 1)
            var target = field == 0 ? sealed.cipher : sealed.wrappedDEK
            target[3] = target[3] ^ 0x01
            if field == 0 { sealed.cipher = target } else { sealed.wrappedDEK = target }
            XCTAssertThrowsError(try Envelope.open(sealed, kek: kek, itemId: "item-a", version: 1),
                                 "字段 \(field) 被改 1 bit 必须解密失败")
        }
    }

    func testTruncatedCipherFails() throws {
        var sealed = try Envelope.seal(plaintext: plain, kek: kek, itemId: "item-a", version: 1)
        sealed.cipher = Data(sealed.cipher.dropLast(1))
        XCTAssertThrowsError(try Envelope.open(sealed, kek: kek, itemId: "item-a", version: 1))
    }

    func testEmptyPlaintextStillRoundTrips() throws {
        // 业务层（Vault）拒绝空值，但密码学层不该因此炸。
        let sealed = try Envelope.seal(plaintext: Data(), kek: kek, itemId: "item-a", version: 1)
        XCTAssertEqual(try Envelope.open(sealed, kek: kek, itemId: "item-a", version: 1), Data())
    }

    func testKeyLengthIsEnforced() throws {
        XCTAssertThrowsError(try Envelope.seal(plaintext: plain, kek: Data(repeating: 0, count: 16), itemId: "a", version: 1))
        XCTAssertThrowsError(try Envelope.key(Data(repeating: 0, count: 31)))
    }
}
