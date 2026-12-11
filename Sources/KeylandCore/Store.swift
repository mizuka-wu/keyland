import Foundation

public enum ItemKind: String, Sendable, CaseIterable, Equatable {
    case sshKey = "ssh_key"
    case token
    case secret
}

public struct Project: Sendable, Equatable {
    public let id: String
    public let slug: String
    public let name: String
    public let createdAt: Int
}

public struct Item: Sendable, Equatable {
    public let id: String
    public let projectId: String
    public let projectSlug: String
    public let environment: String
    public let kind: ItemKind
    public let name: String
    public let publicHint: String?
    public let version: Int
    public let expiresAt: Int?
    public let rotationDueAt: Int?
    public let createdAt: Int
    public let updatedAt: Int
    /// 密文六元组，不对外参与打印；解密必须带 `id + version`（AAD）。
    let sealed: SealedValue

    /// ≈明文字节数（密文含 16 B tag）。UI 列表用，不解密。
    public var valueByteCount: Int { max(0, sealed.cipher.count - 16) }
}

public struct AuditRow: Sendable, Equatable {
    public let ts: Int
    public let actor: String
    public let action: String
    public let project: String?
    public let item: String?
    public let kind: String?
    public let ok: Bool
    public let detail: String?
}

public enum AuditAction {
    public static let add = "add"
    public static let reveal = "reveal"
    public static let update = "update"
    public static let delete = "delete"
    public static let export = "export"
    public static let verify = "verify"
    public static let run = "run"
    public static let login = "login"
    public static let agentSign = "agent_sign"
    public static let agentAdd = "agent_add"
    public static let agentRemove = "agent_remove"
    public static let agentUnlock = "agent_unlock"
    public static let agentLock = "agent_lock"
    public static let backup = "backup"
    public static let restore = "restore"
    /// 读/删本机托管的恢复口令(明文出口,和 reveal 同等对待)
    public static let recovery = "recovery"
}

/// 库。单进程串行使用（CLI 短命令 / agent 常驻），不加自己的锁。
public final class Vault {
    public let paths: VaultPaths
    public static let schemaVersion = 1
    public static let defaultRetainedVersions = 8

    /// 不是 `private`：`private` 在 Swift 里只到"同一个文件里的扩展"为止，而 job 表的读写
    /// 在 `Jobs.swift`（挨着 job 的语义放，比全塞进 Store.swift 好读）。模块内部可见，不对外。
    let db: DB
    private let keys: any KeyProvider
    private let bearers: any BearerStore

    public init(paths: VaultPaths, keys: any KeyProvider, bearers: any BearerStore = KeychainBearerStore()) throws {
        self.paths = paths
        self.keys = keys
        self.bearers = bearers
        try paths.ensure()
        db = try DB(path: paths.dbPath)
        try migrate()
    }

    public var kekSource: String { keys.description }
    public var bearerSource: String { bearers.description }
    public var kekWarning: String? { keys.warning }
    public func kek() throws -> Data { try keys.kek() }

    /// `keyland init` 用：没有 KEK 就生成并落 Keychain（或 dev 文件）。
    public func ensureKEK() throws { _ = try keys.ensureKEK() }

    // MARK: - 迁移

    private func migrate() throws {
        let v = try db.userVersion
        guard v <= Self.schemaVersion else {
            throw KeylandError("库结构版本 \(v) 比这个 keyland 程序（\(Self.schemaVersion)）还新，先升级 keyland")
        }
        guard v < Self.schemaVersion else { return }
        try db.exec("BEGIN;")
        do {
            try db.exec(Self.schemaSQL)
            try db.exec("PRAGMA user_version = \(Self.schemaVersion);")
            try db.exec("COMMIT;")
        } catch {
            try? db.exec("ROLLBACK;")
            throw error
        }
        if try metaValue("install_id") == nil {
            try setMeta("install_id", UUID().uuidString.lowercased())
        }
        if try metaValue("retain_versions") == nil {
            try setMeta("retain_versions", String(Self.defaultRetainedVersions))
        }
    }

    static let schemaSQL = """
    CREATE TABLE IF NOT EXISTS meta(
      key TEXT PRIMARY KEY,
      value TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS project(
      id TEXT PRIMARY KEY,
      slug TEXT NOT NULL UNIQUE,
      name TEXT NOT NULL,
      created_at INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS item(
      id TEXT PRIMARY KEY,
      project_id TEXT NOT NULL REFERENCES project(id) ON DELETE CASCADE,
      environment TEXT NOT NULL DEFAULT 'dev',
      kind TEXT NOT NULL CHECK(kind IN ('ssh_key','token','secret')),
      name TEXT NOT NULL,
      public_hint TEXT,
      alg TEXT NOT NULL,
      kdf_ver INTEGER NOT NULL,
      wrapped_dek BLOB NOT NULL,
      dek_nonce BLOB NOT NULL,
      cipher BLOB NOT NULL,
      cipher_nonce BLOB NOT NULL,
      version INTEGER NOT NULL,
      expires_at INTEGER,
      rotation_due_at INTEGER,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL,
      UNIQUE(project_id, environment, kind, name)
    );
    CREATE INDEX IF NOT EXISTS item_project_idx ON item(project_id, environment, kind);
    CREATE INDEX IF NOT EXISTS item_hint_idx ON item(public_hint);
    CREATE TABLE IF NOT EXISTS item_history(
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      item_id TEXT NOT NULL REFERENCES item(id) ON DELETE CASCADE,
      version INTEGER NOT NULL,
      alg TEXT NOT NULL,
      kdf_ver INTEGER NOT NULL,
      wrapped_dek BLOB NOT NULL,
      dek_nonce BLOB NOT NULL,
      cipher BLOB NOT NULL,
      cipher_nonce BLOB NOT NULL,
      created_at INTEGER NOT NULL,
      reason TEXT
    );
    CREATE INDEX IF NOT EXISTS item_history_item_idx ON item_history(item_id, version DESC);
    CREATE TABLE IF NOT EXISTS job(
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      kind TEXT NOT NULL,
      payload TEXT,
      run_at INTEGER NOT NULL,
      status TEXT NOT NULL DEFAULT 'pending',
      attempts INTEGER NOT NULL DEFAULT 0,
      last_error TEXT,
      created_at INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS job_due_idx ON job(status, run_at);
    CREATE TABLE IF NOT EXISTS audit(
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      ts INTEGER NOT NULL,
      actor TEXT NOT NULL,
      action TEXT NOT NULL,
      project TEXT,
      item TEXT,
      kind TEXT,
      ok INTEGER NOT NULL,
      detail TEXT
    );
    CREATE INDEX IF NOT EXISTS audit_ts_idx ON audit(ts DESC);
    """

    // MARK: - meta

    public func metaValue(_ key: String) throws -> String? {
        try db.first("SELECT value FROM meta WHERE key = ?", [.text(key)])?.text("value")
    }

    public func setMeta(_ key: String, _ value: String) throws {
        try db.run(
            "INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            [.text(key), .text(value)]
        )
    }

    public var installId: String? { try? metaValue("install_id") }

    // MARK: - project

    public static func validSlug(_ slug: String) -> Bool {
        slug.range(of: "^[a-z0-9][a-z0-9_-]{0,62}$", options: .regularExpression) != nil
    }

    @discardableResult
    public func ensureProject(slug: String, name: String? = nil) throws -> Project {
        guard Self.validSlug(slug) else {
            throw KeylandError("项目 slug 只能是 1-63 个小写字母/数字/_/-，且以字母或数字开头：\(slug)")
        }
        if let p = try project(slug: slug) { return p }
        let p = Project(id: UUID().uuidString.lowercased(), slug: slug, name: name ?? slug, createdAt: Util.now())
        try db.run(
            "INSERT INTO project(id, slug, name, created_at) VALUES(?, ?, ?, ?)",
            [.text(p.id), .text(p.slug), .text(p.name), .int(p.createdAt)]
        )
        return p
    }

    public func project(slug: String) throws -> Project? {
        guard let r = try db.first(
            "SELECT id, slug, name, created_at FROM project WHERE slug = ? OR id = ?",
            [.text(slug), .text(slug)]
        ) else { return nil }
        return Project(
            id: r.text("id") ?? "", slug: r.text("slug") ?? "", name: r.text("name") ?? "",
            createdAt: r.int("created_at") ?? 0
        )
    }

    public func allProjects() throws -> [Project] {
        try db.rows("SELECT id, slug, name, created_at FROM project ORDER BY slug").map {
            Project(id: $0.text("id") ?? "", slug: $0.text("slug") ?? "", name: $0.text("name") ?? "",
                    createdAt: $0.int("created_at") ?? 0)
        }
    }

    // MARK: - item

    private static let itemSelect = """
    SELECT i.id AS id, i.project_id AS project_id, p.slug AS project_slug, i.environment AS environment, i.kind AS kind,
           i.name AS name, i.public_hint AS public_hint, i.alg AS alg, i.kdf_ver AS kdf_ver,
           i.wrapped_dek AS wrapped_dek, i.dek_nonce AS dek_nonce, i.cipher AS cipher,
           i.cipher_nonce AS cipher_nonce, i.version AS version, i.expires_at AS expires_at,
           i.rotation_due_at AS rotation_due_at, i.created_at AS created_at, i.updated_at AS updated_at
    FROM item i JOIN project p ON p.id = i.project_id
    """

    private func item(from r: Row) throws -> Item {
        guard let kindRaw = r.text("kind"), let kind = ItemKind(rawValue: kindRaw) else {
            throw KeylandError("item \(r.text("id") ?? "?") 的 kind 不认识")
        }
        let sealed = SealedValue(
            alg: r.text("alg") ?? "",
            kdfVer: r.int("kdf_ver") ?? 0,
            wrappedDEK: r.blob("wrapped_dek") ?? Data(),
            dekNonce: r.blob("dek_nonce") ?? Data(),
            cipher: r.blob("cipher") ?? Data(),
            cipherNonce: r.blob("cipher_nonce") ?? Data()
        )
        return Item(
            id: r.text("id") ?? "",
            projectId: r.text("project_id") ?? "",
            projectSlug: r.text("project_slug") ?? "",
            environment: r.text("environment") ?? Environment.default,
            kind: kind,
            name: r.text("name") ?? "",
            publicHint: r.isNull("public_hint") ? nil : r.text("public_hint"),
            version: r.int("version") ?? 0,
            expiresAt: r.isNull("expires_at") ? nil : r.int("expires_at"),
            rotationDueAt: r.isNull("rotation_due_at") ? nil : r.int("rotation_due_at"),
            createdAt: r.int("created_at") ?? 0,
            updatedAt: r.int("updated_at") ?? 0,
            sealed: sealed
        )
    }

    @discardableResult
    public func addItem(
        slug: String, kind: ItemKind, name: String, value: Data,
        hint: String? = nil, expiresAt: Int? = nil,
        environment: String = Environment.default, actor: String = "cli"
    ) throws -> Item {
        guard !name.isEmpty else { throw KeylandError("名字不能为空") }
        guard Environment.valid(environment) else {
            throw KeylandError("环境名只能是 1-32 个小写字母/数字/_/-：\(environment)")
        }
        guard !value.isEmpty else { throw KeylandError("值为空；确实要存空值请显式传空串（当前拒绝，避免误存）") }
        let project = try ensureProject(slug: slug)
        if try item(slug: project.slug, name: name, kind: kind, environment: environment) != nil {
            throw KeylandError("\(project.slug)/\(environment) 里已经有 \(kind.rawValue) 类型的 \(name)")
        }
        let id = UUID().uuidString.lowercased()
        let now = Util.now()
        let sealed = try Envelope.seal(plaintext: value, kek: try keys.kek(), itemId: id, version: 1)
        try db.run(
            """
            INSERT INTO item(id, project_id, environment, kind, name, public_hint, alg, kdf_ver, wrapped_dek, dek_nonce,
                             cipher, cipher_nonce, version, expires_at, rotation_due_at, created_at, updated_at)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """,
            [
                .text(id), .text(project.id), .text(environment), .text(kind.rawValue), .text(name),
                hint.map { Bind.text($0) } ?? .null,
                .text(sealed.alg), .int(sealed.kdfVer), .blob(sealed.wrappedDEK), .blob(sealed.dekNonce),
                .blob(sealed.cipher), .blob(sealed.cipherNonce), .int(1),
                expiresAt.map { Bind.int($0) } ?? .null, .null,
                .int(now), .int(now),
            ]
        )
        recordAudit(actor: actor, action: AuditAction.add, project: project.slug, item: name, kind: kind.rawValue,
                    ok: true, detail: "env=\(environment) bytes=\(value.count)" + (hint.map { " hint=\($0)" } ?? ""))
        guard let created = try item(slug: project.slug, name: name, kind: kind, environment: environment) else {
            throw KeylandError("内部错误：写入后读不到 \(name)")
        }
        return created
    }

    /// 项目寻址：slug 或项目 id 都认（Infisical 兼容层收到的是 `projectId`，值可能是我们的 slug）。
    public func item(slug: String, name: String, kind: ItemKind? = nil, environment: String? = nil) throws -> Item? {
        var where_ = "(p.slug = ? OR p.id = ?) AND i.name = ?"
        var args: [Bind] = [.text(slug), .text(slug), .text(name)]
        if let kind { where_ += " AND i.kind = ?"; args.append(.text(kind.rawValue)) }
        if let environment { where_ += " AND i.environment = ?"; args.append(.text(environment)) }
        guard let r = try db.first("\(Self.itemSelect) WHERE \(where_) ORDER BY i.kind, i.environment LIMIT 1", args)
        else { return nil }
        return try item(from: r)
    }

    /// 某项目下出现过的环境（`dev` 始终排在最前，即使还没有条目）。
    public func environments(slug: String) throws -> [String] {
        let project = try project(slug: slug)
        var names: [String] = [Environment.default]
        guard let project else { return names }
        let rows = try db.rows(
            "SELECT DISTINCT environment FROM item WHERE project_id = ? ORDER BY environment",
            [.text(project.id)]
        )
        for r in rows {
            if let e = r.text("environment"), !names.contains(e) { names.append(e) }
        }
        return names
    }

    public func item(id: String) throws -> Item? {
        guard let r = try db.first("\(Self.itemSelect) WHERE i.id = ? LIMIT 1", [.text(id)]) else { return nil }
        return try item(from: r)
    }

    public func items(slug: String? = nil, kind: ItemKind? = nil, environment: String? = nil) throws -> [Item] {
        var sql = Self.itemSelect
        var where_: [String] = []
        var args: [Bind] = []
        if let slug {
            where_.append("(p.slug = ? OR p.id = ?)")
            args.append(.text(slug))
            args.append(.text(slug))
        }
        if let kind { where_.append("i.kind = ?"); args.append(.text(kind.rawValue)) }
        if let environment { where_.append("i.environment = ?"); args.append(.text(environment)) }
        if !where_.isEmpty { sql += " WHERE " + where_.joined(separator: " AND ") }
        sql += " ORDER BY p.slug, i.environment, i.kind, i.name"
        return try db.rows(sql, args).map { try item(from: $0) }
    }

    // MARK: - 解密 / 改 / 删

    public func plaintext(of item: Item) throws -> Data {
        try Envelope.open(item.sealed, kek: try keys.kek(), itemId: item.id, version: item.version)
    }

    /// 解密并落审计。所有"给人看明文"的路径都应该走这里。
    public func reveal(item: Item, actor: String = "cli") throws -> Data {
        do {
            let value = try plaintext(of: item)
            recordAudit(actor: actor, action: AuditAction.reveal, project: item.projectSlug, item: item.name,
                        kind: item.kind.rawValue, ok: true,
                        detail: "env=\(item.environment) v\(item.version) bytes=\(value.count)")
            return value
        } catch {
            recordAudit(actor: actor, action: AuditAction.reveal, project: item.projectSlug, item: item.name,
                        kind: item.kind.rawValue, ok: false,
                        detail: "env=\(item.environment) \(String(describing: error))")
            throw error
        }
    }

    @discardableResult
    public func update(item: Item, to value: Data, reason: String, actor: String = "cli") throws -> Item {
        let now = Util.now()
        try db.run(
            """
            INSERT INTO item_history(item_id, version, alg, kdf_ver, wrapped_dek, dek_nonce,
                                     cipher, cipher_nonce, created_at, reason)
            VALUES(?,?,?,?,?,?,?,?,?,?)
            """,
            [
                .text(item.id), .int(item.version), .text(item.sealed.alg), .int(item.sealed.kdfVer),
                .blob(item.sealed.wrappedDEK), .blob(item.sealed.dekNonce),
                .blob(item.sealed.cipher), .blob(item.sealed.cipherNonce), .int(now), .text(reason),
            ]
        )
        let newVersion = item.version + 1
        let sealed = try Envelope.seal(plaintext: value, kek: try keys.kek(), itemId: item.id, version: newVersion)
        try db.run(
            """
            UPDATE item SET alg=?, kdf_ver=?, wrapped_dek=?, dek_nonce=?, cipher=?, cipher_nonce=?,
                            version=?, updated_at=? WHERE id=?
            """,
            [
                .text(sealed.alg), .int(sealed.kdfVer), .blob(sealed.wrappedDEK), .blob(sealed.dekNonce),
                .blob(sealed.cipher), .blob(sealed.cipherNonce), .int(newVersion), .int(now), .text(item.id),
            ]
        )
        try pruneHistory(itemId: item.id)
        recordAudit(actor: actor, action: AuditAction.update, project: item.projectSlug, item: item.name,
                    kind: item.kind.rawValue, ok: true, detail: "v\(newVersion) \(reason)")
        guard let updated = try self.item(id: item.id) else { throw KeylandError("内部错误：更新后读不到 \(item.name)") }
        return updated
    }

    public func delete(item: Item, actor: String = "cli") throws {
        try db.run("DELETE FROM item WHERE id = ?", [.text(item.id)])
        recordAudit(actor: actor, action: AuditAction.delete, project: item.projectSlug, item: item.name,
                    kind: item.kind.rawValue, ok: true, detail: "v\(item.version)")
    }

    private func pruneHistory(itemId: String) throws {
        let keep = Int(try metaValue("retain_versions") ?? String(Self.defaultRetainedVersions)) ?? Self.defaultRetainedVersions
        try db.run(
            """
            DELETE FROM item_history WHERE item_id = ? AND id NOT IN (
              SELECT id FROM item_history WHERE item_id = ? ORDER BY version DESC LIMIT ?
            )
            """,
            [.text(itemId), .text(itemId), .int(max(0, keep))]
        )
    }

    public func history(itemId: String) throws -> [(version: Int, createdAt: Int, reason: String?)] {
        try db.rows(
            "SELECT version, created_at, reason FROM item_history WHERE item_id = ? ORDER BY version DESC",
            [.text(itemId)]
        ).map { ($0.int("version") ?? 0, $0.int("created_at") ?? 0, $0.isNull("reason") ? nil : $0.text("reason")) }
    }

    // MARK: - 审计

    public func recordAudit(actor: String, action: String, project: String?, item: String?, kind: String?,
                            ok: Bool, detail: String?) {
        // detail 只允许指纹/长度类信息，明文永不进这张表（DESIGN.md §3）。
        try? db.run(
            "INSERT INTO audit(ts, actor, action, project, item, kind, ok, detail) VALUES(?,?,?,?,?,?,?,?)",
            [
                .int(Util.now()), .text(actor), .text(action),
                project.map { Bind.text($0) } ?? .null,
                item.map { Bind.text($0) } ?? .null,
                kind.map { Bind.text($0) } ?? .null,
                .int(ok ? 1 : 0),
                detail.map { Bind.text($0) } ?? .null,
            ]
        )
    }

    public func recentAudit(limit: Int = 50) throws -> [AuditRow] {
        try db.rows("SELECT * FROM audit ORDER BY id DESC LIMIT ?", [.int(max(1, limit))]).map {
            AuditRow(
                ts: $0.int("ts") ?? 0, actor: $0.text("actor") ?? "", action: $0.text("action") ?? "",
                project: $0.isNull("project") ? nil : $0.text("project"),
                item: $0.isNull("item") ? nil : $0.text("item"),
                kind: $0.isNull("kind") ? nil : $0.text("kind"),
                ok: ($0.int("ok") ?? 0) != 0,
                detail: $0.isNull("detail") ? nil : $0.text("detail")
            )
        }
    }

    // MARK: - 状态

    public func countsByKind() throws -> [(kind: String, count: Int)] {
        try db.rows("SELECT kind, COUNT(*) AS n FROM item GROUP BY kind ORDER BY kind")
            .map { ($0.text("kind") ?? "?", $0.int("n") ?? 0) }
    }

    public func countsByEnvironment() throws -> [(environment: String, count: Int)] {
        try db.rows("SELECT environment, COUNT(*) AS n FROM item GROUP BY environment ORDER BY environment")
            .map { ($0.text("environment") ?? "?", $0.int("n") ?? 0) }
    }

    // MARK: - HTTP API bearer（DESIGN §7：一把不透明长随机串，只走 127.0.0.1）

    public static let apiService = "com.keyland.api"
    public static let apiBearerAccount = "bearer"

    public func apiBearer() throws -> String? { try bearers.get() }

    /// 有就返回，没有就铸一个（JWT 形状，理由见 `Bearer`）。
    @discardableResult
    public func ensureAPIBearer() throws -> String {
        if let b = try apiBearer() { return b }
        let fresh = Bearer.mint(now: Util.now(), installId: installId ?? "keyland")
        try bearers.set(fresh)
        return fresh
    }

    /// 换一把新的，旧的立刻失效。
    @discardableResult
    public func rotateAPIBearer() throws -> String {
        bearers.delete()
        return try ensureAPIBearer()
    }

    /// port 文件里写的端口。写得烂/没写过都当"没在跑"；是不是真活着要调用方自己探活
    /// （agent 被 kill -9 之后文件会留在那儿）。
    public func agentPort() throws -> UInt16? {
        guard let data = FileManager.default.contents(atPath: paths.portURL.path),
              let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              let port = UInt16(text), port > 0 else { return nil }
        return port
    }

    public func itemCount() throws -> Int { try db.first("SELECT COUNT(*) AS n FROM item")?.int("n") ?? 0 }
}
