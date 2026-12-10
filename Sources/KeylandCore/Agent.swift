import Foundation

/// 路由：纯函数，输入请求 + 传输类型，输出响应。放 agent 里跑，单元里直接调（不用起 socket）。
///
/// 两套面（DESIGN §6）：
/// - `transport == .tcp`（127.0.0.1 上的 HTTP）：只放 Infisical 兼容的**只读**面，必须带 bearer。
/// - `transport == .uds`（`agent.sock`）：自家产品的面，文件权限 0600 就是凭据，不再要 bearer，能解密。
///
/// 两者的边界是硬性的：TCP 上任何 `/v1/*` 一律 404（连"存在"都不承认），UDS 上不放**改库**的写操作（M2 只做读）；
/// `/v1/ssh/unlock|lock` 只改内存里的签名材料与审计，不动库。

/// 路由里主动抛的业务错误（带 HTTP 状态码）。
public struct APIFailure: Error {
    public let status: Int
    public let message: String
    public let code: String?

    public init(_ status: Int, _ message: String, code: String? = nil) {
        self.status = status
        self.message = message
        self.code = code
    }
}

public struct AgentRouter {
    public enum Transport: Sendable {
        case tcp
        case uds

        public var auditActor: String {
            switch self {
            case .tcp: return "http:tcp"
            case .uds: return "http:uds"
            }
        }
    }

    public static let version = "0.1.0"

    public let vault: Vault
    public let bearer: String
    public let startedAt: Int
    /// agent 起了 `ssh.sock` 时才有；自家面靠它列/解锁 ssh 身份
    public let keyring: (any SSHAgentKeyring)?

    public init(vault: Vault, bearer: String, startedAt: Int = Util.now(),
                keyring: (any SSHAgentKeyring)? = nil) {
        self.vault = vault
        self.bearer = bearer
        self.startedAt = startedAt
        self.keyring = keyring
    }

    public func handle(_ req: HTTPRequest, transport: Transport) -> HTTPResponse {
        switch transport {
        case .tcp: return handleTCP(req)
        case .uds: return handleUDS(req)
        }
    }

    // MARK: - TCP（Infisical 兼容面）

    private func handleTCP(_ req: HTTPRequest) -> HTTPResponse {
        let path = req.path
        // 健康检查不带机密信息，允许匿名（`keyland url` 用它探活）
        if req.method == "GET", path == "/v1/health" || path == "/api/status" {
            return .json(200, .object([
                "status": .string("ok"),
                "agent": .string("keyland"),
                "version": .string(Self.version),
                "startedAt": .int(startedAt),
            ]))
        }
        // 自家面在 TCP 上不承认存在
        if path.hasPrefix("/v1/") { return notFound() }
        // universal-auth 是"拿 token"的端点，卡在读 bearer 后面就没意义了；它自己验 clientSecret
        if req.method == "POST", path == "/api/v1/auth/universal-auth/login" {
            return universalAuthLogin(req)
        }
        guard let token = req.bearerToken(), ConstTime.equals(token, bearer) else {
            // 401 会被官方 CLI 原样打印它的 message（S10 §2.1）
            return .apiError(401, "keyland: token not accepted", code: "UnauthorizedError")
        }

        switch (req.method, path) {
        case ("GET", "/api/v4/secrets"):
            return readSecrets(req)
        case ("GET", "/api/v1/identities/details"):
            return .json(200, .object([
                "identityDetails": .object([
                    "organization": .object([
                        "id": .string(vault.installId ?? "keyland"),
                        "name": .string("keyland"),
                        "slug": .string("keyland"),
                    ])
                ])
            ]))
        default:
            break
        }
        if req.method == "GET", path.hasPrefix("/api/v1/projects/"),
           path.count > "/api/v1/projects/".count {
            // 寻址有三种：裸 id、裸 slug，以及新版 CLI 的 `slug/<slug>`
            // （`infisical secrets-manager projects get work` 打的就是最后这种）。
            var ref = String(path.dropFirst("/api/v1/projects/".count))
            if ref.hasPrefix("slug/") { ref = String(ref.dropFirst("slug/".count)) }
            return projectDetails(ref)
        }
        if req.method == "GET", path == "/api/v1/projects" {
            do {
                let ps = try vault.allProjects()
                return .json(200, .object(["projects": .array(ps.map { p in
                    .object(["id": .string(p.id), "slug": .string(p.slug), "name": .string(p.name)])
                })]))
            } catch let e as KeylandError {
                return .apiError(500, e.message)
            } catch {
                return .apiError(500, "\(error)")
            }
        }
        return notFound()
    }

    /// `GET /api/v4/secrets` —— 官方 CLI 唯一的读端点（S10 §2.1）。
    /// 参数吃 projectId（这里是我们的 slug 或项目 id，Store 两个都认）、environment、secretPath、
    /// expandSecretReferences。`imports` 恒为 `[]`（我们没有导入概念）。
    private func readSecrets(_ req: HTTPRequest) -> HTTPResponse {
        let projectRef = req.queryParam("projectId") ?? req.queryParam("workspaceId") ?? "default"
        let environment = req.queryParam("environment") ?? Environment.default
        let secretPath = req.queryParam("secretPath") ?? "/"
        let expand = req.queryParam("expandSecretReferences").map { $0 != "false" } ?? true
        // 我们的条目没有层级，非根路径判成"路径不存在"，与官方语义一致（CLI 会原样打印 message）
        guard secretPath == "/" || secretPath.isEmpty else {
            return .apiError(404, "keyland: 没有 \(secretPath) 这个路径（条目不分目录）", code: "SecretPathNotFound")
        }
        guard Environment.valid(environment) else {
            return .apiError(404, "keyland: 环境 \(environment) 不存在", code: "SecretPathNotFound")
        }
        do {
            guard try vault.project(slug: projectRef) != nil else {
                return .apiError(404, "keyland: 没有项目 \(projectRef)（keyland project ls 看列表）",
                                 code: "SecretPathNotFound")
            }
            let items = try vault.items(slug: projectRef, environment: environment)
            var secrets: [JSONValue] = []
            for it in items {
                // 明文在这一次请求里必然存在于响应体，不做假装的清零
                let plain = try vault.reveal(item: it, actor: Transport.tcp.auditActor)
                var value = String(decoding: plain, as: UTF8.self)
                if expand { value = try expandRefs(value, project: projectRef, env: environment) }
                secrets.append(.object([
                    "id": .string(it.id),
                    "_id": .string(it.id),
                    "workspace": .string(it.projectId),
                    "environment": .string(it.environment),
                    "type": .string("shared"),
                    "secretKey": .string(it.name),
                    "secretValue": .string(value),
                    "secretPath": .string("/"),
                    "secretComment": .null,
                    "createdAt": .int(it.createdAt),
                    "updatedAt": .int(it.updatedAt),
                ]))
            }
            return .json(200, .object(["secrets": .array(secrets), "imports": .array([])]))
        } catch let e as KeylandError {
            return .apiError(500, e.message)
        } catch {
            return .apiError(500, "\(error)")
        }
    }

    /// `{NAME}` 展开（Infisical 的 interpolation）。同名取本环境本项目的条目；
    /// `{{X}}` 是字面量 `{X}`；找不到、绕圈、超过 8 层都把占位原样留着（官方是报错，我们选"不吞值也不炸"）。
    public func expandRefs(_ value: String, project: String, env: String) throws -> String {
        var cache: [String: String] = [:]
        var stack: Set<String> = []
        return try expand(value, project: project, env: env, cache: &cache, stack: &stack, depth: 0)
    }

    /// `depth`/`stack` 必须跨递归共享，否则 `A={B}`、`B={A}` 会一路递归到爆栈。
    private func expand(_ value: String, project: String, env: String, cache: inout [String: String],
                        stack: inout Set<String>, depth: Int) throws -> String {
        var out = ""
        var i = value.startIndex
        while i < value.endIndex {
            let c = value[i]
            if c == "{", value.index(after: i) < value.endIndex, value[value.index(after: i)] == "{" {
                // {{X}} → 字面 {X}
                guard let close = value.range(of: "}}", range: value.index(i, offsetBy: 2)..<value.endIndex) else {
                    out.append(c); i = value.index(after: i); continue
                }
                out.append("{")
                out += String(value[value.index(i, offsetBy: 2)..<close.lowerBound])
                out.append("}")
                i = close.upperBound
                continue
            }
            if c == "{" {
                guard let close = value.range(of: "}", range: value.index(after: i)..<value.endIndex),
                      close.lowerBound > i else { out.append(c); i = value.index(after: i); continue }
                let name = String(value[value.index(after: i)..<close.lowerBound])
                i = close.upperBound
                if name.isEmpty { out.append("{}"); continue }
                if stack.contains(name) || depth >= 8 { out.append("{\(name)}"); continue } // 绕圈/太深：原样留着
                let resolved: String?
                if let hit = cache[name] {
                    resolved = hit
                } else if let it = try vault.item(slug: project, name: name, environment: env) {
                    resolved = String(decoding: try vault.reveal(item: it, actor: Transport.tcp.auditActor), as: UTF8.self)
                    cache[name] = resolved
                } else {
                    resolved = nil
                }
                guard let r = resolved else { out.append("{\(name)}"); continue }
                stack.insert(name)
                out += try expand(r, project: project, env: env, cache: &cache, stack: &stack, depth: depth + 1)
                stack.remove(name)
                continue
            }
            out.append(c)
            i = value.index(after: i)
        }
        return out
    }

    /// `POST /api/v1/auth/universal-auth/login`：官方只消费顶层 `accessToken`，且只要非空
    /// （S10 §2.4：给了个不是 JWT 的串也照打成功横幅）。我们把 clientSecret 当 bearer 校验。
    private func universalAuthLogin(_ req: HTTPRequest) -> HTTPResponse {
        var clientId: String?
        var clientSecret: String?
        if !req.body.isEmpty {
            guard let body = try? JSON.parse(req.body) else {
                return .apiError(400, "keyland: 请求体不是 JSON")
            }
            clientId = body["clientId"]?.stringValue
            clientSecret = body["clientSecret"]?.stringValue
        }
        guard let secret = clientSecret, ConstTime.equals(secret, bearer) else {
            vault.recordAudit(actor: Transport.tcp.auditActor, action: AuditAction.login, project: clientId ?? "?",
                              item: "-", kind: "-", ok: false, detail: "universal-auth clientSecret 不对")
            return .apiError(401, "Invalid credentials", code: "UnauthorizedError")
        }
        vault.recordAudit(actor: Transport.tcp.auditActor, action: AuditAction.login, project: clientId ?? "?",
                          item: "-", kind: "-", ok: true, detail: "universal-auth")
        return .json(200, .object(["accessToken": .string(bearer)]))
    }

    private func projectDetails(_ ref: String) -> HTTPResponse {
        do {
            guard let p = try vault.project(slug: ref) else {
                return .apiError(404, "keyland: 没有项目 \(ref)")
            }
            let envs = try vault.environments(slug: p.slug)
            return .json(200, .object([
                "project": .object([
                    "id": .string(p.id),
                    "slug": .string(p.slug),
                    "name": .string(p.name),
                    "environments": .array(envs.map { e in
                        .object(["id": .string(e), "slug": .string(e), "name": .string(e.capitalized)])
                    }),
                ])
            ]))
        } catch let e as KeylandError {
            return .apiError(500, e.message)
        } catch {
            return .apiError(500, "\(error)")
        }
    }

    private func notFound() -> HTTPResponse { .apiError(404, "keyland: TCP 面上没有这个端点", code: "NotFoundError") }

    // MARK: - UDS（自家面；能解密）

    private func handleUDS(_ req: HTTPRequest) -> HTTPResponse {
        switch (req.method, req.path) {
        case ("GET", "/v1/health"):
            return .json(200, .object([
                "status": .string("ok"), "agent": .string("keyland"), "version": .string(Self.version),
                "install": .string(vault.installId ?? "?"),
            ]))
        case ("GET", "/v1/projects"):
            return uds(req) { _ in
                .object(["projects": .array(try vault.allProjects().map { p in
                    .object(["id": .string(p.id), "slug": .string(p.slug), "name": .string(p.name)])
                })])
            }
        case ("GET", "/v1/items"):
            return uds(req) { req in
                let kind: ItemKind?
                if let k = req.queryParam("kind") {
                    guard let parsed = ItemKind(rawValue: k) else {
                        throw APIFailure(400, "kind 不认识：\(k)")
                    }
                    kind = parsed
                } else {
                    kind = nil
                }
                let items = try vault.items(slug: req.queryParam("project"), kind: kind,
                                            environment: req.queryParam("environment"))
                return .object(["items": .array(items.map { Self.itemJSON($0, value: nil) })])
            }
        case ("POST", "/v1/reveal"):
            return uds(req) { req in
                guard let body = try? JSON.parse(req.body), let id = body["id"]?.stringValue, !id.isEmpty else {
                    throw APIFailure(400, "得给 {\"id\":\"...\"}")
                }
                guard let item = try vault.item(id: id) else { throw APIFailure(404, "没有 id=\(id) 的条目") }
                let value = try vault.reveal(item: item, actor: Transport.uds.auditActor)
                return .object(["item": Self.itemJSON(item, value: .string(Data(value).base64EncodedString()))])
            }
        case ("GET", "/v1/ssh/identities"):
            return uds(req) { _ in
                guard let keyring = self.keyring else {
                    throw APIFailure(503, "这个 agent 没开 ssh.sock（跑 keyland serve）")
                }
                let rows = try keyring.status()
                return .object([
                    "identities": .array(rows.map { r in
                        var o: [String: JSONValue] = [
                            "project": .string(r.project), "environment": .string(r.environment),
                            "name": .string(r.name), "fingerprint": .string(r.fingerprint),
                            "keyType": .string(r.keyType), "usable": .bool(r.usable),
                        ]
                        if let why = r.reason { o["reason"] = .string(why) }
                        if let exp = r.expiresAt { o["unlockExpiresAt"] = .int(exp) }
                        return .object(o)
                    }),
                    "ephemeral": .int(keyring.ephemeralCount()),
                ])
            }
        case ("POST", "/v1/ssh/unlock"):
            return uds(req) { req in
                guard let keyring = self.keyring else {
                    throw APIFailure(503, "这个 agent 没开 ssh.sock（跑 keyland serve）")
                }
                guard let body = try? JSON.parse(req.body),
                      let name = body["name"]?.stringValue, !name.isEmpty else {
                    throw APIFailure(400, "得给 {\"name\":\"...\", \"passphrase\":\"...\"}")
                }
                guard let passphrase = body["passphrase"]?.stringValue, !passphrase.isEmpty else {
                    throw APIFailure(400, "passphrase 是空的")
                }
                var ttl: Int?
                if let t = body["ttl"]?.intValue {
                    guard t > 0 else { throw APIFailure(400, "ttl 得是正整数秒") }
                    ttl = t
                }
                let expiresAt = try keyring.unlock(project: body["project"]?.stringValue,
                                                   environment: body["environment"]?.stringValue,
                                                   name: name, passphrase: passphrase, ttl: ttl)
                var o: [String: JSONValue] = ["unlocked": .string(name)]
                if let e = expiresAt { o["expiresAt"] = .int(e) }
                return .object(o)
            }
        case ("POST", "/v1/ssh/lock"):
            return uds(req) { req in
                guard let keyring = self.keyring else {
                    throw APIFailure(503, "这个 agent 没开 ssh.sock（跑 keyland serve）")
                }
                guard let body = try? JSON.parse(req.body),
                      let name = body["name"]?.stringValue, !name.isEmpty else {
                    throw APIFailure(400, "得给 {\"name\":\"...\"}")
                }
                let done = try keyring.lock(project: body["project"]?.stringValue,
                                            environment: body["environment"]?.stringValue,
                                            name: name)
                return .object(["locked": .bool(done)])
            }
        default:
            return .apiError(404, "keyland: UDS 面上没有这个端点")
        }
    }

    /// UDS 面的错误映射：库里的话直接给用户看，所以 400 带原文。
    private func uds(_ request: HTTPRequest, _ body: (HTTPRequest) throws -> JSONValue) -> HTTPResponse {
        do { return .json(200, try body(request)) }
        catch let e as APIFailure { return .apiError(e.status, e.message, code: e.code) }
        catch let e as KeylandError { return .apiError(400, e.message) }
        catch { return .apiError(500, "\(error)") }
    }

    static func itemJSON(_ it: Item, value: JSONValue?) -> JSONValue {
        var obj: [String: JSONValue] = [
            "id": .string(it.id),
            "project": .string(it.projectSlug),
            "environment": .string(it.environment),
            "kind": .string(it.kind.rawValue),
            "name": .string(it.name),
            "version": .int(it.version),
            "bytes": .int(it.valueByteCount),
            "createdAt": .int(it.createdAt),
            "updatedAt": .int(it.updatedAt),
        ]
        if let h = it.publicHint { obj["hint"] = .string(h) }
        if let e = it.expiresAt { obj["expiresAt"] = .int(e) }
        if let v = value { obj["valueBase64"] = v }
        return .object(obj)
    }
}

