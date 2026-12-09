import CryptoKit
import Foundation

/// agent 的钥匙环：把库里的 `kind=ssh_key` 条目变成能签名的身份（DESIGN §7）。
///
/// 三条规矩：
/// - **只碰 ed25519**（CryptoKit 直接签；rsa/ecdsa 的 SSH blob 签名 M3.5 再说），其余条目
///   在 `status()` 里看得见、在 `identities()` 里不出现 —— 报"能签"又签不出来比不出现更坏。
/// - **有口令的 key 默认不出现**。口令只能由用户现给（`keyland unlock` → UDS → 这里），
///   派生出的 seed 只进内存，可选 TTL；到期或 `keyland lock` 就收回。
/// - 明文只在需要的瞬间存在。刷新身份用 `plaintext(of:)`（不写审计），
///   真的**签**一次才落一条 `agent_sign`（DESIGN §5：审计记的是"谁用了哪把 key"）。
///
/// 并发：所有方法都假定在 agent 的那条串行队列上跑（HTTP 面与 agent 面共用同一条，
/// `Vault` 自己不加锁）。
public final class VaultKeyring: SSHAgentKeyring {
    private struct Entry {
        let itemID: String
        let version: Int
        let project: String
        let environment: String
        let name: String
        let blob: Data
        let fingerprint: String
        let keyType: String
        var seed: Data?
        /// 由 `keyland unlock` 拿到的 seed 才有；本来就没口令的 key 是 nil
        var unlockedAt: Int?
        var expiresAt: Int?
        /// 不能签的原因；nil = 能签
        var reason: String?
    }

    private struct Ephemeral {
        let blob: Data
        let seed: Data
        let comment: String
    }

    private let vault: Vault
    private var entries: [String: Entry] = [:]
    private var ephemeral: [Ephemeral] = []
    public var onNote: ((String) -> Void)?

    public init(vault: Vault) {
        self.vault = vault
    }

    // MARK: - SSHAgentKeyring

    public func identities() -> [SSHAgentIdentity] {
        refresh()
        purgeExpired()
        var out: [SSHAgentIdentity] = []
        for e in entries.values where e.seed != nil {
            out.append(SSHAgentIdentity(publicKeyBlob: e.blob,
                                        comment: "keyland:\(e.project)/\(e.environment)/\(e.name)"))
        }
        for e in ephemeral {
            out.append(SSHAgentIdentity(publicKeyBlob: e.blob, comment: e.comment))
        }
        // ssh 按列表顺序试 key，顺序不稳的话每次 `ssh -v` 都不一样，没法比对
        return out.sorted { $0.comment < $1.comment }
    }

    public func sign(blob: Data, data: Data) throws -> Data {
        refresh()
        purgeExpired()
        let fp = SSHKey.fingerprintSHA256(blob: blob)
        if let e = entries.values.first(where: { $0.blob == blob }) {
            guard let seed = e.seed else {
                let why = e.reason ?? "现在不能签"
                audit(e, ok: false, "fp=\(fp) \(why)")
                throw KeylandError("\(why)（\(e.project)/\(e.environment)/\(e.name)）")
            }
            let sig = try rawSign(seed: seed, data: data)
            audit(e, ok: true, "env=\(e.environment) fp=\(fp) data=\(data.count)B")
            return sig
        }
        if let e = ephemeral.first(where: { $0.blob == blob }) {
            let sig = try rawSign(seed: e.seed, data: data)
            vault.recordAudit(actor: "ssh-agent", action: AuditAction.agentSign, project: nil,
                              item: e.comment, kind: "ssh_key(临时)", ok: true,
                              detail: "fp=\(fp) data=\(data.count)B")
            return sig
        }
        vault.recordAudit(actor: "ssh-agent", action: AuditAction.agentSign, project: nil,
                          item: nil, kind: "ssh_key", ok: false,
                          detail: "fp=\(fp) 不在身份列表里")
        throw KeylandError("agent 没这把 key：\(fp)")
    }

    public func addEphemeral(publicKey: Data, seed: Data, comment: String) throws {
        refresh()   // 得先知道库里现在提供着哪些身份，否则重复登记看不出来
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        guard key.publicKey.rawRepresentation == publicKey else {
            throw KeylandError("给的 seed 推不出给的公钥")
        }
        var blob = SSHOut()
        blob.text("ssh-ed25519")
        blob.data(publicKey)
        // 库里已经有这把：再当"临时的"塞一份会让 ssh-add -l 出现两条一模一样的身份。
        // 已经在提供的身份就是已经提供的身份 —— 报成功，但不重复登记。
        if entries.values.contains(where: { $0.blob == blob.payload() && $0.seed != nil }) {
            onNote?("ssh-add 加的这把库里已有（\(comment)），不重复登记")
            return
        }
        ephemeral.removeAll { $0.blob == blob.payload() }
        ephemeral.append(Ephemeral(blob: blob.payload(), seed: seed,
                                   comment: comment.isEmpty ? "临时" : comment))
        vault.recordAudit(actor: "ssh-agent", action: AuditAction.agentAdd, project: nil,
                          item: comment, kind: "ssh_key", ok: true,
                          detail: "ssh-add 临时加了一把 fp=\(SSHKey.fingerprintSHA256(blob: blob.payload()))")

    }

    public func removeEphemeral(blob: Data) -> SSHRemoveOutcome {
        if let i = ephemeral.firstIndex(where: { $0.blob == blob }) {
            let gone = ephemeral.remove(at: i)
            vault.recordAudit(actor: "ssh-agent", action: AuditAction.agentRemove, project: nil,
                              item: gone.comment, kind: "ssh_key", ok: true,
                              detail: "fp=\(SSHKey.fingerprintSHA256(blob: blob))")
            return .removed
        }
        if entries.values.contains(where: { $0.blob == blob }) { return .storedKey }
        return .unknown
    }

    @discardableResult
    public func removeAllEphemeral() -> Int {
        let n = ephemeral.count
        ephemeral.removeAll()
        return n
    }

    public func status() throws -> [SSHIdentityState] {
        refresh()
        purgeExpired()
        return entries.values.map { e in
            SSHIdentityState(project: e.project, environment: e.environment, name: e.name,
                             fingerprint: e.fingerprint, keyType: e.keyType,
                             usable: e.seed != nil, reason: e.reason, expiresAt: e.expiresAt)
        }
        .sorted { ($0.project, $0.environment, $0.name) < ($1.project, $1.environment, $1.name) }
    }

    public func ephemeralCount() -> Int { ephemeral.count }

    @discardableResult
    public func unlock(project: String?, environment: String?, name: String,
                       passphrase: String, ttl: Int?) throws -> Int? {
        let slug = project ?? "default"
        guard let found = try matchItem(slug: slug, environment: environment, name: name) else {
            vault.recordAudit(actor: "cli", action: AuditAction.agentUnlock, project: slug,
                              item: name, kind: ItemKind.sshKey.rawValue, ok: false,
                              detail: "没有这条 ssh key")
            throw KeylandError("\(slug) 里没有名为 \(name) 的 ssh key")
        }
        do {
            let parsed = try SSHKey.parsePrivate(try vault.plaintext(of: found))
            guard parsed.isEncrypted else {
                throw KeylandError("这把 key 没口令，本来就能签，不用 unlock")
            }
            let kp = try SSHKey.ed25519Secret(parsed, passphrase: passphrase) // 口令错就在这儿抛
            refresh()
            let key = found.id
            guard var e = entries[key] else { throw KeylandError("刷新后找不到这条") }
            e.seed = kp.seed
            e.unlockedAt = Util.now()
            e.expiresAt = ttl.map { Util.now() + $0 }
            e.reason = nil
            entries[key] = e
            vault.recordAudit(actor: "cli", action: AuditAction.agentUnlock, project: found.projectSlug,
                              item: found.name, kind: found.kind.rawValue, ok: true,
                              detail: "env=\(found.environment) fp=\(e.fingerprint) ttl=\(ttl.map { "\($0)s" } ?? "永久")")
            onNote?("unlock \(found.projectSlug)/\(found.environment)/\(found.name) fp=\(e.fingerprint)")
            return e.expiresAt
        } catch {
            vault.recordAudit(actor: "cli", action: AuditAction.agentUnlock, project: found.projectSlug,
                              item: found.name, kind: found.kind.rawValue, ok: false,
                              detail: "env=\(found.environment) \(error)")
            throw error
        }
    }

    @discardableResult
    public func lock(project: String?, environment: String?, name: String) throws -> Bool {
        let slug = project ?? "default"
        guard let found = try matchItem(slug: slug, environment: environment, name: name) else {
            throw KeylandError("\(slug) 里没有名为 \(name) 的 ssh key")
        }
        refresh()
        // 没口令的 key 没有"锁"可上：它的 seed 是 refresh 时从库里解出来的，
        // 抹掉也只会在下一次 refresh 又出现，假装 lock 成功是骗人。
        guard var e = entries[found.id], e.unlockedAt != nil else { return false }
        e.seed = nil
        e.unlockedAt = nil
        e.expiresAt = nil
        e.reason = "有口令（先 keyland unlock）"
        entries[found.id] = e
        vault.recordAudit(actor: "cli", action: AuditAction.agentLock, project: found.projectSlug,
                          item: found.name, kind: found.kind.rawValue, ok: true,
                          detail: "env=\(found.environment) fp=\(e.fingerprint)")
        return true
    }

    // MARK: - 内部

    /// `--name` 找条目；不给 `--env` 且多个环境都有同名条目时报错，别猜。
    private func matchItem(slug: String, environment: String?, name: String) throws -> Item? {
        if let env = environment {
            return try vault.item(slug: slug, name: name, kind: .sshKey, environment: env)
        }
        let hits = try vault.items(slug: slug, kind: .sshKey).filter { $0.name == name }
        guard hits.count > 1 else { return hits.first }
        let envs = hits.map(\.environment).sorted().joined(separator: ",")
        throw KeylandError("\(slug) 里 \(name) 在多个环境都有（\(envs)），加 --env 指明")
    }

    /// 与库对齐。只在版本变了/新增/删除时重新解析（bcrypt 一次约 1 s，不能每次 identities 都跑）。
    private func refresh() {
        guard let items = try? vault.items(kind: .sshKey) else { return }
        var alive: Set<String> = []
        for item in items {
            alive.insert(item.id)
            if let old = entries[item.id], old.version == item.version { continue }
            rebuild(item)
        }
        entries = entries.filter { alive.contains($0.key) }
    }

    private func rebuild(_ item: Item) {
        guard let pem = try? vault.plaintext(of: item),
              let parsed = try? SSHKey.parsePrivate(pem) else {
            entries[item.id] = Entry(itemID: item.id, version: item.version, project: item.projectSlug,
                                     environment: item.environment, name: item.name,
                                     blob: Data(), fingerprint: "?", keyType: "?",
                                     seed: nil, unlockedAt: nil, expiresAt: nil,
                                     reason: "存的值不是一把私钥")
            return
        }
        let keyType = parsed.keyType ?? "?"
        guard let blob = parsed.publicKeyBlob, keyType == "ssh-ed25519" else {
            // 老式 PEM 连公钥都推不出来，指纹只能打个问号
            entries[item.id] = Entry(itemID: item.id, version: item.version, project: item.projectSlug,
                                     environment: item.environment, name: item.name,
                                     blob: parsed.publicKeyBlob ?? Data(),
                                     fingerprint: parsed.fingerprint ?? "?",
                                     keyType: keyType, seed: nil, unlockedAt: nil,
                                     expiresAt: nil,
                                     reason: keyType == "ssh-ed25519" ? "推不出公钥" :
                                         "M3 只签 ed25519（这把是 \(keyType)）")
            return
        }
        let fp = SSHKey.fingerprintSHA256(blob: blob)
        var seed: Data?
        var reason: String?
        if parsed.isEncrypted {
            // 走到这里说明版本变了（refresh 只在版本变化时 rebuild）⇒ 旧的 seed 不再算对，
            // 用户得重新 unlock，不能拿上一版的签名材料继续签新内容。
            reason = "有口令（先 keyland unlock）"
        } else {
            do {
                seed = try SSHKey.ed25519Secret(parsed).seed
            } catch {
                reason = "解不开：\(error)"
            }
        }
        entries[item.id] = Entry(itemID: item.id, version: item.version, project: item.projectSlug,
                                 environment: item.environment, name: item.name, blob: blob,
                                 fingerprint: fp, keyType: keyType, seed: seed,
                                 unlockedAt: nil, expiresAt: nil, reason: reason)
    }

    private func purgeExpired() {
        let now = Util.now()
        for (id, var e) in entries {
            guard let exp = e.expiresAt, exp <= now, e.unlockedAt != nil else { continue }
            e.seed = nil
            e.unlockedAt = nil
            e.expiresAt = nil
            e.reason = "unlock 已过期"
            entries[id] = e
            onNote?("unlock 过期：\(e.project)/\(e.environment)/\(e.name)")
        }
    }

    private func rawSign(seed: Data, data: Data) throws -> Data {
        do {
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            var out = SSHOut()
            out.text("ssh-ed25519")
            out.data(Data(try key.signature(for: data)))
            return out.payload()
        } catch {
            throw KeylandError("ed25519 签名失败：\(error)")
        }
    }

    private func audit(_ e: Entry, ok: Bool, _ detail: String) {
        vault.recordAudit(actor: "ssh-agent", action: AuditAction.agentSign, project: e.project,
                          item: e.name, kind: e.keyType, ok: ok, detail: detail)
    }
}
