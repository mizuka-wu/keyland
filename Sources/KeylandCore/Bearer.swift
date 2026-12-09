import Foundation

/// HTTP bearer 的格式。
///
/// 长成一个 JWT 形状（三段 + claims）不是为了自校验，是因为**官方 CLI 会把它当 JWT 解析**：
/// 给它不透明串，`infisical login status` 直接报 `token is malformed: token contains an invalid number of segments`，
/// 而身份/组织那一栏是从 claims 里拿的（`spikes/s10` §2.4 也记了这点）。
///
/// 签名段放的是随机数——整串本身就是凭据（只存 Keychain/0600 文件，比对走 `ConstTime`），
/// 我们不做自校验，也**不许**把 claims 当可信输入。以后要发自校验或短命令牌，换成
/// HKDF(KEK) 派生密钥的 HMAC，并把 `alg` 说清楚。
public enum Bearer {
    /// 有效时长：10 年。轮换用 `keyland token --rotate`。
    public static let lifetime: TimeInterval = 60 * 60 * 24 * 365 * 10

    public static func mint(now: Int, installId: String) -> String {
        let header = Token.encode(Data(#"{"alg":"HS256","typ":"JWT"}"#.utf8))
        let claims: [String: JSONValue] = [
            "iss": .string("keyland"),
            "sub": .string("keyland:api"),
            "aud": .string("infisical-cli"),
            "iat": .int(now),
            "exp": .int(now + Int(lifetime)),
            "is_machine_identity": .string("true"),
            "identity_id": .string("keyland:api"),
            "organization_id": .string(installId),
        ]
        let payload = Token.encode(Data(JSONValue.object(claims).serialized()))
        // 签名位就是凭据的一部分：256 bit 随机数
        let signature = Token.encode(Util.randomBytes(32))
        return "\(header).\(payload).\(signature)"
    }

    /// 只用来读 claims（展示/审计），不做校验。
    public static func claims(_ token: String) -> [String: JSONValue]? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        guard let data = Token.decode(String(parts[1])),
              case let .object(obj) = (try? JSON.parse(data)) ?? .null else { return nil }
        return obj
    }
}

public extension Token {
    /// `encode` 的反向：补回 padding 再解。
    static func decode(_ s: String) -> Data? {
        var b64 = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        return Data(base64Encoded: b64)
    }
}
