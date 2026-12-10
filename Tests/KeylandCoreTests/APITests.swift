import XCTest
@testable import KeylandCore

/// 路由层（不起 socket，直接喂 HTTPRequest）。契约来自 `spikes/s10`：官方 CLI 只吃
/// `GET /api/v4/secrets` 的 `secrets[].secretKey/secretValue`，错误只吃 `message`。
final class APITests: XCTestCase {
    private var dirs: [URL] = []
    private let kekBytes = Data((0..<32).map { UInt8($0 &+ 11) })
    private let bearer = "kl-test-bearer-8d1c"

    /// bearer 走临时文件，别把测试条目写进真钥匙串。
    private func makeVault() throws -> Vault {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keyland-api-test-\(UUID().uuidString)")
        dirs.append(dir)
        return try Vault(paths: VaultPaths(dir: dir), keys: StaticKEKProvider(kek: kekBytes),
                         bearers: FileBearerStore(url: dir.appendingPathComponent("bearer.key")))
    }

    private func request(_ method: String, _ target: String, body: String = "", token: String? = nil) -> HTTPRequest {
        let pieces = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = String(pieces[0])
        var query: [String: String] = [:]
        if pieces.count > 1 {
            for pair in String(pieces[1]).split(separator: "&", omittingEmptySubsequences: true) {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                query[String(kv[0])] = kv.count > 1 ? String(kv[1]) : ""
            }
        }
        var headers: [String: String] = [:]
        if let token { headers["authorization"] = "Bearer \(token)" }
        if !body.isEmpty { headers["content-length"] = String(body.utf8.count) }
        return HTTPRequest(method: method, path: path, query: query, headers: headers, body: Data(body.utf8))
    }

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
    }

    // MARK: - 认证边界

    func testTCPRejectsMissingAndWrongBearer() throws {
        let router = AgentRouter(vault: try makeVault(), bearer: bearer)
        let open = router.handle(request("GET", "/api/v4/secrets?projectId=default"), transport: .tcp)
        XCTAssertEqual(open.status, 401)
        XCTAssertEqual(try JSON.parse(open.body)["message"]?.stringValue, "keyland: token not accepted")

        let wrong = router.handle(request("GET", "/api/v4/secrets", token: bearer + "x"), transport: .tcp)
        XCTAssertEqual(wrong.status, 401, "只差一个字符也得拒")
        // 健康检查是唯一免认证的，且不吐任何值
        let health = router.handle(request("GET", "/v1/health"), transport: .tcp)
        XCTAssertEqual(health.status, 200)
        XCTAssertNil(try JSON.parse(health.body)["secrets"])
    }

    /// TCP 面上不许出现自家面（`/v1/*`），也不许有写端点——写了就等於把解密口暴露给任意本机进程。
    func testTCPNeverExposesPlainValueOrWriteSurface() throws {
        let vault = try makeVault()
        try vault.addItem(slug: "default", kind: .token, name: "GITHUB_TOKEN", value: Data("ghp_secret".utf8))
        let router = AgentRouter(vault: vault, bearer: bearer)
        for target in ["/v1/items", "/v1/reveal", "/v1/projects"] {
            for method in ["GET", "POST"] {
                let req = request(method, target, body: "{\"id\":\"x\"}", token: bearer)
                XCTAssertEqual(router.handle(req, transport: .tcp).status, 404, "TCP 上还放出了 \(method) \(target)")
            }
        }
        // 写路径也一个都不给
        for path in ["/api/v3/secrets/raw/NEW", "/api/v1/projects/default"] {
            XCTAssertEqual(router.handle(request("POST", path, body: "{}", token: bearer), transport: .tcp).status,
                           404, "TCP 上多了写端点 \(path)")
        }
    }

    // MARK: - 兼容读端点

    func testCompatReadShapeAndEnvironmentIsolation() throws {
        let vault = try makeVault()
        try vault.addItem(slug: "default", kind: .token, name: "B_TOKEN", value: Data("dev-B".utf8))
        try vault.addItem(slug: "default", kind: .token, name: "A_TOKEN", value: Data("dev-A".utf8))
        try vault.addItem(slug: "default", kind: .token, name: "A_TOKEN", value: Data("prod-A".utf8),
                          environment: "prod")
        let router = AgentRouter(vault: vault, bearer: bearer)

        let dev = router.handle(request("GET", "/api/v4/secrets?projectId=default&environment=dev", token: bearer),
                                transport: .tcp)
        XCTAssertEqual(dev.status, 200)
        let body = try JSON.parse(dev.body)
        XCTAssertEqual(body["imports"]?.arrayValue, [])
        let secrets = body["secrets"]?.arrayValue ?? []
        XCTAssertEqual(secrets.count, 2, "prod 那条不该混进 dev")
        let pairs = secrets.reduce(into: [String: String]()) { $0[$1["secretKey"]?.stringValue ?? "?"] = $1["secretValue"]?.stringValue }
        XCTAssertEqual(pairs, ["A_TOKEN": "dev-A", "B_TOKEN": "dev-B"])

        let prod = router.handle(request("GET", "/api/v4/secrets?projectId=default&environment=prod", token: bearer),
                                 transport: .tcp)
        let prodSecrets = (try JSON.parse(prod.body)["secrets"]?.arrayValue) ?? []
        XCTAssertEqual(prodSecrets.count, 1)
        XCTAssertEqual(prodSecrets.first?["secretValue"]?.stringValue, "prod-A")

        // 审计必须分得清读的是哪个环境——同名条目跨环境值不同，只记名字等于没记
        let rows = try vault.recentAudit(limit: 20)
        XCTAssertTrue(rows.contains { $0.item == "A_TOKEN" && $0.detail?.contains("env=prod") == true
            && $0.detail?.contains("bytes=6") == true },
                      "没有一条 env=prod 且长度对得上的读取记录：\(rows.map { $0.detail ?? "-" })")
    }

    func testCompatReadByProjectIdAndErrors() throws {
        let vault = try makeVault()
        try vault.ensureProject(slug: "web", name: "Web")
        let item = try vault.addItem(slug: "web", kind: .token, name: "K", value: Data("v".utf8))
        let router = AgentRouter(vault: vault, bearer: bearer)

        // projectId 位置塞我们的 slug 或项目 id 都得认
        for ref in ["web", item.projectId] {
            let r = router.handle(request("GET", "/api/v4/secrets?projectId=\(ref)", token: bearer), transport: .tcp)
            XCTAssertEqual(r.status, 200)
            XCTAssertEqual(try JSON.parse(r.body)["secrets"]?.arrayValue?.count, 1, "projectId=\(ref) 没读到")
        }
        let missing = router.handle(request("GET", "/api/v4/secrets?projectId=nope", token: bearer), transport: .tcp)
        XCTAssertEqual(missing.status, 404)
        XCTAssertEqual(try JSON.parse(missing.body)["error"]?.stringValue, "SecretPathNotFound")
        XCTAssertFalse(try JSON.parse(missing.body)["message"]?.stringValue?.isEmpty == true, "CLI 只打印 message")

        let path = router.handle(request("GET", "/api/v4/secrets?projectId=web&secretPath=/db", token: bearer),
                                 transport: .tcp)
        XCTAssertEqual(path.status, 404, "我们没有目录概念，得明确拒绝而不是默默返回全部")
        // 方法不匹配不能当成功
        XCTAssertEqual(router.handle(request("POST", "/api/v4/secrets", body: "{}", token: bearer),
                                     transport: .tcp).status, 404)
    }

    func testInterpolationEscapesAndCycles() throws {
        let vault = try makeVault()
        try vault.addItem(slug: "default", kind: .secret, name: "USER", value: Data("root".utf8))
        try vault.addItem(slug: "default", kind: .secret, name: "URL", value: Data("postgres://{USER}@h/db".utf8))
        try vault.addItem(slug: "default", kind: .secret, name: "LITERAL", value: Data("{{USER}}".utf8))
        try vault.addItem(slug: "default", kind: .secret, name: "MISSING", value: Data("x{NOPE}y".utf8))
        try vault.addItem(slug: "default", kind: .secret, name: "A", value: Data("{B}".utf8))
        try vault.addItem(slug: "default", kind: .secret, name: "B", value: Data("{A}".utf8))
        let router = AgentRouter(vault: vault, bearer: bearer)

        XCTAssertEqual(try router.expandRefs("postgres://{USER}@h", project: "default", env: Environment.default),
                       "postgres://root@h")
        XCTAssertEqual(try router.expandRefs("{{USER}}", project: "default", env: Environment.default), "{USER}")
        XCTAssertEqual(try router.expandRefs("x{NOPE}y", project: "default", env: Environment.default), "x{NOPE}y")
        XCTAssertEqual(try router.expandRefs("no braces", project: "default", env: Environment.default), "no braces")
        // 互引：必须自己停下来，且把占位留着（这条以前会爆栈）
        XCTAssertEqual(try router.expandRefs("{A}", project: "default", env: Environment.default), "{A}")

        let r = router.handle(request("GET", "/api/v4/secrets?projectId=default", token: bearer), transport: .tcp)
        let got = (try JSON.parse(r.body)["secrets"]?.arrayValue ?? [])
            .reduce(into: [String: String]()) { $0[$1["secretKey"]?.stringValue ?? "?"] = $1["secretValue"]?.stringValue }
        XCTAssertEqual(got["URL"], "postgres://root@h/db")
        XCTAssertEqual(got["LITERAL"], "{USER}")
        XCTAssertEqual(got["MISSING"], "x{NOPE}y")
        // expandSecretReferences=false 就该原样给
        let raw = router.handle(request("GET", "/api/v4/secrets?projectId=default&expandSecretReferences=false",
                                        token: bearer), transport: .tcp)
        let rawPairs = (try JSON.parse(raw.body)["secrets"]?.arrayValue ?? [])
            .reduce(into: [String: String]()) { $0[$1["secretKey"]?.stringValue ?? "?"] = $1["secretValue"]?.stringValue }
        XCTAssertEqual(rawPairs["URL"], "postgres://{USER}@h/db")
    }

    func testProjectDetailsAndIdentities() throws {
        let vault = try makeVault()
        try vault.ensureProject(slug: "web")
        try vault.addItem(slug: "web", kind: .token, name: "K", value: Data("v".utf8), environment: "staging")
        let router = AgentRouter(vault: vault, bearer: bearer)

        let p = router.handle(request("GET", "/api/v1/projects/web", token: bearer), transport: .tcp)
        XCTAssertEqual(p.status, 200)
        let project = try JSON.parse(p.body)["project"]
        XCTAssertFalse(project?["id"]?.stringValue?.isEmpty ?? true)
        XCTAssertEqual(project?["slug"]?.stringValue, "web")
        let envs = (project?["environments"]?.arrayValue ?? []).compactMap { $0["slug"]?.stringValue }
        XCTAssertEqual(envs, ["dev", "staging"], "dev 要始终在，CLI 的 --env 默认就是它")
        // 用 id 也要能查
        let byID = router.handle(request("GET", "/api/v1/projects/\(project?["id"]?.stringValue ?? "")",
                                         token: bearer), transport: .tcp)
        XCTAssertEqual(byID.status, 200)
        XCTAssertEqual(try JSON.parse(byID.body)["project"]?["slug"]?.stringValue, "web")
        // 新版 CLI 用 `slug/<slug>` 寻址（projects get <slug> 打的是这个形状）
        let bySlugPath = router.handle(request("GET", "/api/v1/projects/slug/web", token: bearer), transport: .tcp)
        XCTAssertEqual(bySlugPath.status, 200)
        XCTAssertEqual(try JSON.parse(bySlugPath.body)["project"]?["slug"]?.stringValue, "web")
        let noEnv = router.handle(request("GET", "/api/v1/projects/nothing", token: bearer), transport: .tcp)
        XCTAssertEqual(noEnv.status, 404)
        XCTAssertEqual(router.handle(request("GET", "/api/v1/projects/slug/nothing", token: bearer),
                                     transport: .tcp).status, 404)

        let me = router.handle(request("GET", "/api/v1/identities/details", token: bearer), transport: .tcp)
        XCTAssertEqual(me.status, 200)
        XCTAssertNotNil(try JSON.parse(me.body)["identityDetails"])
    }

    func testUniversalAuthLogin() throws {
        let vault = try makeVault()
        let router = AgentRouter(vault: vault, bearer: bearer)
        // 这个端点是"拿 token"用的：手里没 bearer 也得能走到（它自己验 clientSecret）
        let ok = router.handle(request("POST", "/api/v1/auth/universal-auth/login",
                                       body: "{\"clientId\":\"default\",\"clientSecret\":\"\(bearer)\"}"),
                               transport: .tcp)
        XCTAssertEqual(ok.status, 200, String(decoding: ok.body, as: UTF8.self))
        // 官方 CLI 只吃顶层 accessToken，且必须非空（S10 §2.4）
        XCTAssertEqual(try JSON.parse(ok.body)["accessToken"]?.stringValue, bearer)

        let bad = router.handle(request("POST", "/api/v1/auth/universal-auth/login",
                                        body: "{\"clientId\":\"default\",\"clientSecret\":\"wrong\"}"), transport: .tcp)
        XCTAssertEqual(bad.status, 401)
        XCTAssertEqual(try JSON.parse(bad.body)["message"]?.stringValue, "Invalid credentials")
        let rows = try vault.recentAudit(limit: 10)
        XCTAssertEqual(rows.filter { $0.action == AuditAction.login }.count, 2, "成功和失败都得留痕")
        XCTAssertTrue(rows.contains { $0.action == AuditAction.login && !$0.ok })
    }

    // MARK: - UDS 面

    func testUDSRevealNeedsNoBearerButAudits() throws {
        let vault = try makeVault()
        let added = try vault.addItem(slug: "default", kind: .token, name: "T", value: Data("plain-value".utf8))
        let router = AgentRouter(vault: vault, bearer: bearer)

        let list = router.handle(request("GET", "/v1/items"), transport: .uds)
        XCTAssertEqual(list.status, 200)
        let items = try JSON.parse(list.body)["items"]?.arrayValue ?? []
        XCTAssertEqual(items.count, 1)
        XCTAssertNil(items.first?["valueBase64"], "列表不许带值")
        XCTAssertEqual(items.first?["hint"], added.publicHint.map { JSONValue.string($0) })

        let reveal = router.handle(request("POST", "/v1/reveal", body: "{\"id\":\"\(added.id)\"}"), transport: .uds)
        XCTAssertEqual(reveal.status, 200)
        let b64 = try JSON.parse(reveal.body)["item"]?["valueBase64"]?.stringValue
        XCTAssertEqual(Data(base64Encoded: b64 ?? ""), Data("plain-value".utf8))

        let missing = router.handle(request("POST", "/v1/reveal", body: "{\"id\":\"nope\"}"), transport: .uds)
        XCTAssertEqual(missing.status, 404)
        let junk = router.handle(request("POST", "/v1/reveal", body: "not json"), transport: .uds)
        XCTAssertEqual(junk.status, 400, "烂 JSON 得报 400，不能当空 body 走")
        XCTAssertTrue(try vault.recentAudit(limit: 10).contains { $0.actor == "http:uds" })
    }

    func testRotatedBearerRejectsOld() throws {
        let vault = try makeVault()
        try vault.ensureProject(slug: "default")
        try vault.ensureAPIBearer()
        let first = try vault.apiBearer()
        let second = try vault.rotateAPIBearer()
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try vault.apiBearer(), second, "换完要能读回来（bearer 落盘通了吗）")
        let router = AgentRouter(vault: vault, bearer: second)
        XCTAssertEqual(router.handle(request("GET", "/api/v4/secrets", token: first ?? ""), transport: .tcp).status, 401)
        XCTAssertEqual(router.handle(request("GET", "/api/v4/secrets", token: second), transport: .tcp).status, 200)
    }
}

/// 手写的 HTTP/JSON 层，得有它自己的用例：这层错了整条兼容链就断，而且错法很安静。
final class HTTPTests: XCTestCase {
    private func bytes(_ s: String) -> Data { Data(s.utf8) }

    func testParseWaitsForFullRequest() throws {
        let head = "GET /api/v4/secrets?projectId=x HTTP/1.1\r\nHost: h\r\n\r\n"
        XCTAssertNil(try HTTP.parse(bytes(String(head.dropLast(2)))), "头没读全不该硬解")
        let full = try XCTUnwrap(try HTTP.parse(bytes(head)))
        XCTAssertEqual(full.request.method, "GET")
        XCTAssertEqual(full.request.path, "/api/v4/secrets")
        XCTAssertEqual(full.request.queryParam("projectId"), "x")
        XCTAssertEqual(full.request.header("HOST"), "h", "头名要大小写不敏感")
        XCTAssertEqual(full.consumed, head.utf8.count)
    }

    func testParseBodyAndQuery() throws {
        let body = "{\"clientId\":\"a\"}"
        let raw = "POST /api/v1/auth/universal-auth/login?flag=1&flag=2&a=b%20c+d HTTP/1.1\r\n"
            + "Content-Length: \(body.utf8.count)\r\n\r\n\(body)"
        let parsed = try XCTUnwrap(try HTTP.parse(bytes(raw)))
        XCTAssertEqual(String(decoding: parsed.request.body, as: UTF8.self), body)
        XCTAssertEqual(parsed.request.queryParam("flag"), "2", "同名参数取最后一个，别留歧义")
        XCTAssertEqual(parsed.request.queryParam("a"), "b c+d", "%20 要解，+ 不当空格")
        XCTAssertNil(parsed.request.queryParam("nope"))
    }

    func testParseRejectsJunkAndOversize() throws {
        XCTAssertThrowsError(try HTTP.parse(bytes("NOT HTTP\r\n\r\n")))
        XCTAssertThrowsError(try HTTP.parse(bytes("CONNECT example.com:443 HTTP/1.1\r\n\r\n")),
                             "不做代理，绝对形式才收")
        XCTAssertThrowsError(try HTTP.parse(bytes("POST /x HTTP/1.1\r\nContent-Length: 999999999\r\n\r\n")),
                             "Content-Length 超上限要立刻拒，不能等")
        let hugeHead = "GET / HTTP/1.1\r\nX-Big: " + String(repeating: "a", count: HTTP.headLimit) + "\r\n\r\n"
        XCTAssertThrowsError(try HTTP.parse(bytes(hugeHead)))
    }

    func testBearerHeaderParsing() throws {
        let raw = "GET /x HTTP/1.1\r\nAuthorization: Bearer  abc123 \r\n\r\n"
        let parsed = try XCTUnwrap(try HTTP.parse(bytes(raw)))
        XCTAssertEqual(parsed.request.bearerToken(), "abc123")
        let basic = try XCTUnwrap(try HTTP.parse(bytes("GET /x HTTP/1.1\r\nAuthorization: Basic zz\r\n\r\n")))
        XCTAssertNil(basic.request.bearerToken(), "不是 Bearer 就不能当凭据")
    }

    func testResponseSerialization() throws {
        let resp = HTTPResponse.apiError(404, "没有", code: "SecretPathNotFound")
        let text = String(decoding: resp.serialized(), as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 404 Not Found\r\n"), text)
        XCTAssertTrue(text.contains("Content-Length: \(resp.body.count)"), "长度必须跟实际 body 一致")
        XCTAssertTrue(text.lowercased().contains("connection: close"))
        let split = text.range(of: "\r\n\r\n")!
        XCTAssertEqual(String(text[split.upperBound...]), String(decoding: resp.body, as: UTF8.self))
    }

    func testJSONRoundTripAndEscapes() throws {
        let value: JSONValue = .object([
            "s": .string("a\"\n\t\\b € \u{1F600}"),
            "n": .int(-7),
            "t": .bool(true),
            "z": .null,
            "a": .array([.int(1), .string("x")]),
        ])
        let text = String(decoding: value.serialized(), as: UTF8.self)
        XCTAssertEqual(try JSON.parse(text), value)
        // \u 转义（含代理对）得能进来
        XCTAssertEqual(try JSON.parse("\"\\u00e9\\uD83D\\uDE00\"").stringValue, "é\u{1F600}")
        XCTAssertEqual(try JSON.parse("{\"a\":1,\"b\":[],\"c\":{}}").objectValue?.keys.sorted().map { String($0) },
                       ["a", "b", "c"])
        XCTAssertThrowsError(try JSON.parse("{\"a\":"))
        XCTAssertThrowsError(try JSON.parse("{} extra"))
        XCTAssertThrowsError(try JSON.parse("[1 2]"))
    }

    /// `X-Api-Key` 直喂我们的 bearer，编码不能出 `=`，`+` 也不能被当成空格。
    func testTokenEncoding() {
        let t = Token.encode(Data([0xff, 0xfe, 0xfd, 0x00, 0x01, 0x02]))
        XCTAssertFalse(t.contains("="))
        XCTAssertFalse(t.contains("+"))
        XCTAssertFalse(t.contains("/"))
        // 还原成标准 base64 再解回来，必须还是原字节（编码对不对， round-trip 才算）
        var b64 = t.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        XCTAssertEqual(Data(base64Encoded: b64), Data([0xff, 0xfe, 0xfd, 0x00, 0x01, 0x02]))
        let long = Token.encode(Util.randomBytes(32))
        XCTAssertEqual(long.count, 43, "256 bit → 43 个 base64URL 字符")
    }

    func testConstTimeEquals() {
        XCTAssertTrue(ConstTime.equals("abc", "abc"))
        XCTAssertFalse(ConstTime.equals("abc", "abd"), "差最后一个字节也得判不等")
        XCTAssertFalse(ConstTime.equals("abc", "ab"), "长度不等不能因为短路先看长度就当相等")
        XCTAssertFalse(ConstTime.equals("", "a"))
        XCTAssertTrue(ConstTime.equals("", ""))
    }
}
