import CommonCrypto
import CryptoKit
import Foundation

/// 备份容器的密钥来源,就是容器里 `kdf` 字段的取值。
public enum BackupKDF: UInt8, Sendable, CaseIterable {
    /// 口令派生:异地可读,不依赖这台机器。
    case pbkdf2SHA512 = 1
    /// 直接用本机 KEK 派生:同机灾备,不需要口令,但也只能在能开这把 KEK 的机器上解。
    case kekHKDF = 2
}

/// 备份里的一条值。值走 base64(值是任意字节,JSON 塞不下裸字节)。
///
/// 字段名钉死在 CodingKeys 上:这是**容器格式**,不能因为 Swift 侧重命名就悄悄变。
public struct BackupItem: Sendable, Equatable, Codable {
    public var projectSlug: String
    public var environment: String
    public var kind: String
    public var name: String
    public var publicHint: String?
    public var expiresAt: Int?
    public var rotationDueAt: Int?
    public var valueBase64: String

    public init(projectSlug: String, environment: String, kind: String, name: String,
                publicHint: String?, expiresAt: Int?, rotationDueAt: Int?, valueBase64: String)
    {
        self.projectSlug = projectSlug
        self.environment = environment
        self.kind = kind
        self.name = name
        self.publicHint = publicHint
        self.expiresAt = expiresAt
        self.rotationDueAt = rotationDueAt
        self.valueBase64 = valueBase64
    }

    private enum CodingKeys: String, CodingKey {
        case projectSlug = "project"
        case environment = "env"
        case kind
        case name
        case publicHint = "hint"
        case expiresAt = "expires_at"
        case rotationDueAt = "rotation_due_at"
        case valueBase64 = "value_b64"
    }

    /// 同一份库两次备份出同一个条目顺序,方便 diff 两份备份。
    static func sortsBefore(_ a: BackupItem, _ b: BackupItem) -> Bool {
        let ka = (a.projectSlug, a.environment, a.kind, a.name)
        let kb = (b.projectSlug, b.environment, b.kind, b.name)
        return ka < kb
    }

    var coordinate: String { "\(projectSlug)/\(environment)/\(kind)/\(name)" }
}

public struct BackupManifest: Sendable, Equatable, Codable {
    public var installId: String
    public var schemaVersion: Int
    public var createdAt: Int
    public var items: [BackupItem]

    public init(installId: String, schemaVersion: Int, createdAt: Int, items: [BackupItem]) {
        self.installId = installId
        self.schemaVersion = schemaVersion
        self.createdAt = createdAt
        self.items = items
    }

    private enum CodingKeys: String, CodingKey {
        case installId = "install_id"
        case schemaVersion = "schema"
        case createdAt = "created_at"
        case items
    }
}

/// 备份容器:
///
/// ```text
/// magic      4 B  "KLB1"
/// ver        1 B  = 1
/// kdf        1 B  1=PBKDF2-HMAC-SHA512(口令)  2=HKDF(本机 KEK)
/// rounds     4 B  大端;kdf=1 是轮数,kdf=2 恒为 0
/// salt      16 B  kdf=2 时是 16 个 0
/// nonce     12 B  AES-GCM
/// body           密文 + 16 B tag
/// ```
///
/// **AAD 是明文头那 38 个字节**(magic..nonce 全含)。这样 `kdf`/`rounds`/`salt` 被人改一个 bit
/// 就是认证失败,而不是"悄悄换成了弱派生然后解出一堆垃圾"。
public enum Backup {
    public static let magic = Data([0x4B, 0x4C, 0x42, 0x31]) // "KLB1"
    public static let containerVersion: UInt8 = 1
    public static let defaultRounds: UInt32 = 600_000
    public static let minPassphraseCount = 20
    public static let headerSize = 38
    public static let saltSize = 16
    public static let keySize = 32

    static func header(kdf: BackupKDF, rounds: UInt32, salt: Data, nonce: Data) -> Data {
        var h = Data(magic)
        h.append(containerVersion)
        h.append(kdf.rawValue)
        var r = rounds.bigEndian
        withUnsafeBytes(of: &r) { h.append(contentsOf: $0) }
        h.append(salt)
        h.append(nonce)
        return h
    }

    /// PBKDF2-HMAC-SHA512 → 32 B。CommonCrypto 是系统库,`Cipher.swift` 已经在用它。
    public static func deriveKey(passphrase: String, salt: Data, rounds: UInt32) -> Data {
        var dk = [UInt8](repeating: 0, count: keySize)
        let pwLen = passphrase.utf8.count
        salt.withUnsafeBytes { sb in
            passphrase.withCString { pw in
                _ = CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2), pw, pwLen,
                    sb.baseAddress, salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512), rounds,
                    &dk, dk.count
                )
            }
        }
        return Data(dk)
    }

    /// 同机灾备那条路:KEK → HKDF-SHA256 → 32 B,info 定长,免得跟别的用途的 HKDF 撞。
    public static func deriveKey(kek: Data) -> Data {
        let dk = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: kek),
            info: Data("keyland-backup-v1".utf8),
            outputByteCount: keySize
        )
        return dk.withUnsafeBytes { Data($0) }
    }

    /// nil 表示口令能用;否则返回中文原因(带出路)。
    ///
    /// 这是**离线可爆破**的东西:备份文件被人拷走了,口令是唯一屏障,所以门槛按口令而不是按"手感"定。
    public static func passphraseProblem(_ s: String) -> String? {
        let scalars = s.unicodeScalars.count
        if s.isEmpty || s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "口令是空的。备份文件的口令会被拿去离线爆破,空口令等于没加密。\n"
                + "要么给一条至少 \(minPassphraseCount) 个字符的,要么用 `keyland backup --from-kek`(只在本机可解,不需要口令)。"
        }
        if s != s.trimmingCharacters(in: .whitespacesAndNewlines) {
            return "口令首尾带了空白或里面有换行,多半是粘贴时多带了一个空行。清干净再试;"
                + "想要不用动脑的口令,跑 `keyland backup --gen-passphrase`。"
        }
        guard scalars < minPassphraseCount else { return nil }
        return "口令只有 \(scalars) 个字符,少于 \(minPassphraseCount) 个。备份文件是拷走就能慢慢试的东西,短口令等于没加密。\n"
            + "跑 `keyland backup --gen-passphrase` 生成一条,存进你的密码管理器。"
    }

    /// 24 字符、去易混字母、每 6 个一组。字母表 31 个字符,用拒绝采样,不做取模(取模会有偏)。
    public static func generatePassphrase() -> String {
        let alphabet = Array("abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        let limit = 256 - (256 % alphabet.count)
        var picked = [Character]()
        picked.reserveCapacity(24)
        while picked.count < 24 {
            for b in [UInt8](Util.randomBytes(64)) where Int(b) < limit {
                picked.append(alphabet[Int(b) % alphabet.count])
                if picked.count == 24 { break }
            }
        }
        return stride(from: 0, to: picked.count, by: 6).map {
            String(picked[$0..<min($0 + 6, picked.count)])
        }.joined(separator: "-")
    }

    /// 加密成容器。`kdf = .kekHKDF` 时 rounds/salt 由本函数钉成 0/16 个 0,调用方传什么都不认。
    public static func seal(_ manifest: BackupManifest, key: Data, kdf: BackupKDF,
                            rounds: UInt32, salt: Data?) throws -> Data
    {
        guard key.count == keySize else {
            throw KeylandError("备份密钥得是 \(keySize) 字节,现在 \(key.count) 字节。别自己拼密钥,用 Backup.deriveKey。")
        }
        let realRounds: UInt32
        let realSalt: Data
        switch kdf {
        case .pbkdf2SHA512:
            guard rounds > 0 else { throw KeylandError("口令派生需要轮数,rounds 不能是 0") }
            realRounds = rounds
            if let salt {
                guard salt.count == saltSize else {
                    throw KeylandError("salt 得是 \(saltSize) 字节,现在 \(salt.count)")
                }
                realSalt = salt
            } else {
                realSalt = Util.randomBytes(saltSize)
            }
        case .kekHKDF:
            realRounds = 0
            realSalt = Data(repeating: 0, count: saltSize)
        }

        var items = manifest.items
        items.sort(by: BackupItem.sortsBefore)
        var head = manifest
        head.items = items

        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let plain = try enc.encode(head)

        let nonce = Util.randomBytes(12)
        let hdr = header(kdf: kdf, rounds: realRounds, salt: realSalt, nonce: nonce)
        let box = try AES.GCM.seal(
            plain,
            using: SymmetricKey(data: key),
            nonce: AES.GCM.Nonce(data: nonce),
            authenticating: hdr
        )
        var out = hdr
        out.append(box.ciphertext)
        out.append(box.tag)
        return out
    }

    /// 容器拆开后的样子(不含明文)。
    struct Container {
        var header: Data
        var kdf: BackupKDF
        var rounds: UInt32
        var salt: Data
        var nonce: Data
        var body: Data // 密文 + 16 B tag
    }

    /// 只查头部结构,不解密。恢复要先拿 kdf/rounds/salt 才能派生密钥,所以这步必须能单独跑。
    static func inspect(_ file: Data) throws -> Container {
        let f = Data(file) // 别让切片带来的 startIndex 咬人
        guard f.count >= headerSize + 16 else {
            throw KeylandError("这文件只有 \(f.count) 字节,连头部加认证标签都放不下,不像完整的备份文件(是被截断了吗?)")
        }
        let hdr = f.prefix(headerSize)
        guard hdr.prefix(4) == magic else {
            throw KeylandError("开头不是 KLB1:这不是 keyland 的备份文件,或者头 4 个字节坏了")
        }
        guard hdr[4] == containerVersion else {
            throw KeylandError("容器版本 \(hdr[4]),这个构建只认 \(containerVersion)。先升级 keyland 再解这份备份")
        }
        guard let kdf = BackupKDF(rawValue: hdr[5]) else {
            throw KeylandError("不认识的密钥派生方式 kdf=\(hdr[5]),这个构建解不了")
        }
        let rounds = hdr.subdata(in: 6..<10).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
        if kdf == .kekHKDF, rounds != 0 {
            throw KeylandError("kdf=2 的容器 rounds 必须是 0,现在是 \(rounds):这个文件被动过")
        }
        if kdf == .pbkdf2SHA512, rounds == 0 {
            throw KeylandError("kdf=1 的容器 rounds 不能是 0:这个文件被动过")
        }
        return Container(header: Data(hdr), kdf: kdf, rounds: rounds,
                         salt: hdr.subdata(in: 10..<26), nonce: hdr.subdata(in: 26..<38),
                         body: f.subdata(in: headerSize..<f.count))
    }

    /// 备份文件的密钥参数(恢复前得先知道这些才能派生密钥)。
    public static func parameters(of file: Data) throws -> (kdf: BackupKDF, rounds: UInt32, salt: Data) {
        let c = try inspect(file)
        return (c.kdf, c.rounds, c.salt)
    }

    /// 解容器。口令错与格式坏给的是两句不同的话:用户下一步该做的事完全不一样。
    public static func open(_ file: Data, key: Data) throws -> BackupManifest {
        let c = try inspect(file)
        guard key.count == keySize else {
            throw KeylandError("备份密钥得是 \(keySize) 字节,现在 \(key.count) 字节")
        }
        let sealed = try AES.GCM.SealedBox(
            nonce: AES.GCM.Nonce(data: c.nonce),
            ciphertext: c.body.dropLast(16),
            tag: c.body.suffix(16)
        )
        let plain: Data
        do {
            plain = try AES.GCM.open(sealed, using: SymmetricKey(data: key), authenticating: c.header)
        } catch {
            // 到这一步格式已经查过一轮,剩下的失败就一件事:认证不过。
            // CryptoKit 各家 SDK 的错误码名字不一样,不值得为它写分支 —— 用户下一步都一样。
            throw KeylandError("解不开:口令不对,或者这个文件被改过(认证标签不匹配)。"
                + "确信口令没错的话,这份文件已经不可信了,别拿它覆盖库。")
        }
        do {
            return try JSONDecoder().decode(BackupManifest.self, from: plain)
        } catch {
            throw KeylandError("解开了但里面的东西读不懂:这份备份可能来自更新的 keyland,或者文件坏了一部分")
        }
    }

    /// 整库快照成 manifest。**任何一条解不开就整体失败**:一份悄悄少了条目的备份比备份失败更危险。
    ///
    /// 注意 `rotationDueAt`:目前 `Vault.addItem` 不收这个字段(库里该列恒为 NULL),所以它只是被带在
    /// 容器里往下传,恢复时落不回库。等哪天有轮换策略了再补写入路径。
    public static func snapshot(of vault: Vault) throws -> BackupManifest {
        let all = try vault.items()
        var out: [BackupItem] = []
        out.reserveCapacity(all.count)
        for it in all {
            var plain: Data
            do {
                plain = try vault.plaintext(of: it)
            } catch {
                throw KeylandError("备份中止:\(it.projectSlug)/\(it.environment) 的 \(it.kind.rawValue) \(it.name)"
                    + "(v\(it.version))解不开。先把它修好再备份 —— 宁可现在失败,也不能给你一份缺东西的备份。")
            }
            out.append(
                BackupItem(projectSlug: it.projectSlug, environment: it.environment,
                           kind: it.kind.rawValue, name: it.name,
                           publicHint: it.publicHint, expiresAt: it.expiresAt,
                           rotationDueAt: it.rotationDueAt,
                           valueBase64: plain.base64EncodedString())
            )
            Util.wipe(&plain)
        }
        out.sort(by: BackupItem.sortsBefore)
        return BackupManifest(installId: vault.installId ?? "", schemaVersion: Vault.schemaVersion,
                              createdAt: Util.now(), items: out)
    }

    public enum RestoreMode: Sendable, Equatable {
        /// 同名同环境同类型:值相同就跳过,不同就记冲突并保持库里原值不动。
        case merge
        /// 先删光库里所有条目再全量写入(动手前照样先做一份 pre-restore 快照)。
        case replace
    }

    public struct RestoreReport: Sendable, Equatable {
        public var written: Int
        public var skipped: Int
        /// `project/env/kind/name`,merge 下"备份与库里不一样"的那些 —— 我们没覆盖它们。
        public var conflicts: [String]
        public var dryRun: Bool

        public init(written: Int, skipped: Int, conflicts: [String], dryRun: Bool) {
            self.written = written
            self.skipped = skipped
            self.conflicts = conflicts
            self.dryRun = dryRun
        }
    }

    /// 恢复。**两遍**:第一遍只校验,第二遍才写库。任何一条不过就抛错,库里一条都不动 ——
    /// 半恢复的库比不恢复难收拾得多。
    ///
    /// `rotationDueAt` 落不回库,原因见 `snapshot`。
    public static func restore(_ manifest: BackupManifest, into vault: Vault,
                               mode: RestoreMode, dryRun: Bool) throws -> RestoreReport
    {
        guard manifest.schemaVersion <= Vault.schemaVersion else {
            throw KeylandError("这份备份的库结构是 v\(manifest.schemaVersion),当前 keyland 只到 v\(Vault.schemaVersion)。"
                + "先升级 keyland 再恢复,别拿老程序改新库。")
        }

        struct Planned {
            let item: BackupItem
            let kind: ItemKind
            let value: Data
        }
        var plan: [Planned] = []
        plan.reserveCapacity(manifest.items.count)
        for bi in manifest.items {
            guard Vault.validSlug(bi.projectSlug) else {
                throw KeylandError("备份里 \(bi.coordinate) 的项目 slug 不合法(\(bi.projectSlug))")
            }
            guard Environment.valid(bi.environment) else {
                throw KeylandError("备份里 \(bi.coordinate) 的环境名不合法(\(bi.environment)):只能是 1-32 个小写字母/数字/_/-")
            }
            guard !bi.name.isEmpty else {
                throw KeylandError("备份里有一条没名字:\(bi.projectSlug)/\(bi.environment)/\(bi.kind)")
            }
            guard let kind = ItemKind(rawValue: bi.kind) else {
                throw KeylandError("备份里有不认识的类型 \(bi.kind)(条目 \(bi.coordinate))。"
                    + "这个构建只认 \(ItemKind.allCases.map { $0.rawValue }.joined(separator: "/"))")
            }
            guard let value = Data(base64Encoded: bi.valueBase64), !value.isEmpty else {
                throw KeylandError("备份里 \(bi.coordinate) 的值解不出字节:base64 坏了或者是空的")
            }
            if kind == .sshKey {
                let parsed: ParsedSSHKey
                do {
                    parsed = try SSHKey.parsePrivate(value)
                } catch let e as KeylandError {
                    throw KeylandError("备份里 \(bi.coordinate) 不是能解析的 OpenSSH/PEM 私钥:\(e.message)")
                } catch {
                    throw KeylandError("备份里 \(bi.coordinate) 的私钥解析失败:\(error)")
                }
                if let fp = parsed.fingerprint {
                    if let hint = bi.publicHint, hint != fp {
                        throw KeylandError("备份里 \(bi.coordinate) 的指纹和私钥对不上:"
                            + "备份记的是 \(hint),私钥算出来是 \(fp)。这份备份别用。")
                    }
                } else if bi.publicHint != nil {
                    throw KeylandError("备份里 \(bi.coordinate) 带着指纹,但那把私钥推不出指纹(老式 PEM 存了指纹?):两者矛盾,别用")
                }
            }
            plan.append(Planned(item: bi, kind: kind, value: value))
        }

        var rep = RestoreReport(written: 0, skipped: 0, conflicts: [], dryRun: dryRun)
        if dryRun {
            for p in plan {
                guard let existing = try vault.item(slug: p.item.projectSlug, name: p.item.name,
                                                    kind: p.kind, environment: p.item.environment)
                else {
                    rep.written += 1
                    continue
                }
                var cur = try vault.plaintext(of: existing)
                let same = cur == p.value
                Util.wipe(&cur)
                if same { rep.skipped += 1 } else { rep.conflicts.append(p.item.coordinate) }
            }
            return rep
        }

        // 动库之前先给自己留一份,用的是本机 KEK 派生的密钥:同机可解,不需要口令。
        let store = BackupStore(paths: vault.paths, installTag: vault.installId ?? "")
        let guard0 = try seal(try snapshot(of: vault), key: deriveKey(kek: try vault.kek()),
                              kdf: .kekHKDF, rounds: 0, salt: nil)
        _ = try store.write(guard0, prefix: "pre-restore")

        if mode == .replace {
            for it in try vault.items() { try vault.delete(item: it, actor: "restore") }
        }
        for p in plan {
            if mode == .merge,
               let existing = try vault.item(slug: p.item.projectSlug, name: p.item.name,
                                             kind: p.kind, environment: p.item.environment)
            {
                var cur = try vault.plaintext(of: existing)
                let same = cur == p.value
                Util.wipe(&cur)
                if same { rep.skipped += 1 } else { rep.conflicts.append(p.item.coordinate) }
                continue // merge 不覆盖:冲突的保持库里原值,由人决定
            }
            try vault.ensureProject(slug: p.item.projectSlug)
            _ = try vault.addItem(slug: p.item.projectSlug, kind: p.kind, name: p.item.name, value: p.value,
                                  hint: p.item.publicHint, expiresAt: p.item.expiresAt,
                                  environment: p.item.environment, actor: "restore")
            rep.written += 1
        }
        vault.recordAudit(actor: "cli", action: AuditAction.restore, project: nil, item: nil, kind: nil, ok: true,
                          detail: "mode=\(mode == .replace ? "replace" : "merge") 写入 \(rep.written) 条,"
                              + "跳过 \(rep.skipped) 条,冲突 \(rep.conflicts.count) 条,install=\(manifest.installId)")
        return rep
    }
}

/// 备份文件放哪儿、留几份。
///
/// 文件名形如 `keyland-20261210T093000Z-19cb5146.klb`:前缀(用途)+ UTC 时间戳 + 装机标识前 8 位。
/// 排序按文件名里的时间戳,不按整条名字 —— 不同前缀长度不一样,整串比会乱。
public struct BackupStore: Sendable {
    public let paths: VaultPaths
    /// 装机标识(`vault.installId`)。VaultPaths 读不到库,所以由调用方传进来。
    public let installTag: String

    public init(paths: VaultPaths, installTag: String = "") {
        self.paths = paths
        self.installTag = installTag
    }

    static func stamp(_ t: Int = Util.now()) -> String {
        // DateFormatter 不是 Sendable,塞进 static let 只是给自己埋并发警告,这里每次造一个
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(t)))
    }

    private static let namePattern = try! NSRegularExpression(pattern: "(\\d{8}T\\d{6}Z)")

    private static func stampOf(_ name: String) -> String {
        let ns = NSRange(location: 0, length: (name as NSString).length)
        guard let m = namePattern.firstMatch(in: name, range: ns),
              let r = Range(m.range(at: 1), in: name)
        else { return "" }
        return String(name[r])
    }

    private static func newestFirst(_ names: [String]) -> [String] {
        names.sorted { a, b in
            let (sa, sb) = (stampOf(a), stampOf(b))
            if sa != sb { return sa > sb }
            return a > b
        }
    }

    /// 写一个 `.klb`,权限钉 0600。同一秒里撞名就加后缀,不覆盖上一份。
    @discardableResult
    public func write(_ bytes: Data, prefix: String) throws -> URL {
        try paths.ensureBackups()
        let fm = FileManager.default
        let tag = installTag.isEmpty ? "no-tag" : String(installTag.prefix(8))
        let base = "\(prefix)-\(Self.stamp())-\(tag)"
        var name = "\(base).klb"
        var n = 2
        while fm.fileExists(atPath: paths.backupsDir.appendingPathComponent(name).path) {
            name = "\(base)-\(n).klb"
            n += 1
        }
        let url = paths.backupsDir.appendingPathComponent(name)
        try bytes.write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }

    /// 本地备份,新的在前。
    public func list() throws -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: paths.backupsDir.path) else { return [] }
        let names = try fm.contentsOfDirectory(atPath: paths.backupsDir.path)
            .filter { $0.hasSuffix(".klb") }
        return Self.newestFirst(names).map { paths.backupsDir.appendingPathComponent($0) }
    }

    private func prune(in dir: URL, keep: Int) throws -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else { return [] }
        let names = try fm.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".klb") }
        let files = Self.newestFirst(names).map { dir.appendingPathComponent($0) }
        guard files.count > keep else { return [] }
        var removed: [URL] = []
        for u in files.dropFirst(keep) {
            try fm.removeItem(at: u)
            removed.append(u)
        }
        return removed
    }

    /// 本地留 `keepLocal` 份、云端留 `keepCloud` 份,删的都是最旧的。返回删掉的那些。
    ///
    /// 两个下限都是 1:prune 一把清空这种脚伤不该由参数打出来。
    public func prune(keepLocal: Int, keepCloud: Int) throws -> [URL] {
        guard keepLocal >= 1 else { throw KeylandError("本地至少得留 1 份备份,keepLocal 不能小于 1") }
        guard keepCloud >= 1 else { throw KeylandError("云端至少得留 1 份备份,keepCloud 不能小于 1") }
        var removed = try prune(in: paths.backupsDir, keep: keepLocal)
        if let cloud = Self.cloudDir() {
            removed += try prune(in: cloud.appendingPathComponent("keyland"), keep: keepCloud)
        }
        return removed
    }

    /// iCloud Drive 容器;没开 iCloud Drive 就没有这个目录,返回 nil(不算错误)。
    public static func cloudDir() -> URL? {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        return dir
    }

    /// 拷一份到 iCloud Drive 的 `keyland/`。没有 iCloud 就返回 nil,不算失败。
    @discardableResult
    public func copyToCloud(_ url: URL, keep: Int) throws -> URL? {
        guard let cloud = Self.cloudDir() else { return nil }
        let fm = FileManager.default
        let dir = cloud.appendingPathComponent("keyland", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let dst = dir.appendingPathComponent(url.lastPathComponent)
        if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
        try fm.copyItem(at: url, to: dst)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
        _ = try prune(in: dir, keep: keep)
        return dst
    }

    /// iCloud 上的文件可能只是占位(evicted),读之前过一道。
    ///
    /// 走 `URLResourceValues` 而不是 `brctl`:macOS 27 上 brctl 早就不给用了。
    public static func ensureDownloaded(_ url: URL) throws {
        guard url.path.contains("Mobile Documents") else { return } // 普通本地文件,没什么可下载
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.ubiquitousItemDownloadingStatusKey]
        if try url.resourceValues(forKeys: keys).ubiquitousItemDownloadingStatus == .current { return }
        try fm.startDownloadingUbiquitousItem(at: url)
        for _ in 0..<300 { // 最多 30 s
            usleep(100_000)
            let st = try? url.resourceValues(forKeys: keys).ubiquitousItemDownloadingStatus
            if st == .current, fm.fileExists(atPath: url.path) { return }
        }
        throw KeylandError("这份备份还在 iCloud 上,30 秒内没下载下来。确认这台机器开了 iCloud Drive、网络通着;"
            + "否则先用数据目录 backups/ 里的本地那份。")
    }
}
