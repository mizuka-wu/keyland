import Foundation

/// 备份口令的本机托管。
///
/// 定位要说清楚:它解决的是"自己机器上别逼人手抄口令",不是跨机方案。
/// - 默认条目写普通登录钥匙串(`com.keyland.recovery`,账号按数据目录分区,
///   `kSecAttrAccessibleAfterFirstUnlock`),**不进 iCloud** ⇒ 换机器/重装系统时它帮不上忙,
///   还是得 `.klb` 文件 + 口令。
/// - `--icloud-sync` 才把条目交给 iCloud 钥匙串(端到端加密,但信任面扩大到 Apple ID)。
/// - 口令进了本机钥匙串,意味着"备份文件 + 口令"在这台机器上落在同一把锁后面;
///   本机已被攻破的攻击者本来就能读你的库,所以这笔交换划算 —— 但它确实**没有**给
///   `.klb` 文件本身增加任何强度(见 `docs/security-model.md`)。
public struct RecoveryEntry: Codable, Equatable, Sendable {
    /// 条目名。默认是 `.klb` 文件名去掉扩展名(时间戳与装机 tag 都在里面,认得出)。
    public var name: String
    public var passphrase: String
    /// 这份口令对应哪个备份文件(给用户看的,匹配时也用它)。
    public var backupFile: String?
    /// 备份来源装机的 tag(`.klb` 文件名尾段或库的 installId 前 8 位)。
    public var installTag: String?
    /// 条目是否交给 iCloud 钥匙串。
    public var synchronizable: Bool
    /// Unix 秒。
    public var savedAt: Int

    public init(name: String, passphrase: String, backupFile: String? = nil, installTag: String? = nil,
                synchronizable: Bool = false, savedAt: Int) {
        self.name = name
        self.passphrase = passphrase
        self.backupFile = backupFile
        self.installTag = installTag
        self.synchronizable = synchronizable
        self.savedAt = savedAt
    }
}

public protocol RecoveryStore {
    /// 同名覆盖(重备份同一份文件名不该留两条口令)。
    func save(_ entry: RecoveryEntry) throws
    func read(name: String) throws -> RecoveryEntry?
    /// 按备份文件名或装机 tag 找口令;多条命中取最新。找不到返回 nil,让调用方去问用户要口令。
    func find(backupFile: String?, installTag: String?) throws -> RecoveryEntry?
    /// 新的在前。
    func list() throws -> [RecoveryEntry]
    @discardableResult
    func delete(name: String) throws -> Bool
    var description: String { get }
    /// 非安全模式的告警;nil 表示安全。
    var warning: String? { get }
}

public enum Recovery {
    public static let service = "com.keyland.recovery"
    public static let fileName = "recovery.json"

    /// 口令从哪来的 —— restore 要把它说出来,"我默默用了你看不见的口令"是不可接受的。
    public enum Source: Equatable {
        /// 调用方显式给的(--stdin / --passphrase-from-file / --passphrase-from-env)
        case provided
        /// 本机托管的条目,带条目名
        case stored(String)
    }

    /// `.klb` → 默认条目名。
    public static func defaultName(backupFile: String) -> String {
        (backupFile as NSString).deletingPathExtension
    }

    /// `keyland-20261211T020155Z-033e9c49.klb` → `033e9c49`。
    /// 装机 tag 恒为 installId 前 8 位十六进制,所以只认这个形状 —— 否则 `nohyphen.klb`
    /// 这种自己起的名字会被当成 tag,把不该配对的条目配上。
    public static func installTag(ofBackupFile file: String) -> String? {
        let stem = (file as NSString).deletingPathExtension
        guard let last = stem.split(separator: "-").last, last.count == 8,
              last.allSatisfy(\.isHexDigit)
        else { return nil }
        return String(last).lowercased()
    }

    /// restore 时口令的取值顺序:**显式给的输入 > 本机托管的条目 > 没有**。
    ///
    /// `explicit` 是非交互那三条(--stdin / --passphrase-from-file / --passphrase-from-env)读到的值,
    /// 由调用方在读之前判断有没有给 —— 这里的职责只是别让"钥匙串里有条目"变成"用户明说要用的口令被忽略"。
    public static func passphrase(explicit: String?, from store: any RecoveryStore, backupFile: String?,
                                 name: String?) throws -> (value: String, source: Source)? {
        if let explicit { return (explicit, .provided) }
        if let name {
            guard let hit = try store.read(name: name) else {
                throw KeylandError(
                    "本机没存名叫「\(name)」的恢复口令(\(store.description) 里查不到)。\n"
                        + "要用别的口令：--passphrase-from-env V / --passphrase-from-file P / --stdin")
            }
            return (hit.passphrase, .stored(hit.name))
        }
        guard let hit = try store.find(backupFile: backupFile, installTag: backupFile.flatMap(installTag(ofBackupFile:))) else {
            return nil
        }
        return (hit.passphrase, .stored(hit.name))
    }
}

/// 普通登录钥匙串版。iCloud 同步的条目与本机条目在查询上是分开的两拨,
/// 所以 list/find 都要问两次再合并 —— 这一点不做对,`--icloud-sync` 存进去的口令就像丢了。
public struct KeychainRecoveryStore: RecoveryStore {
    private let store: KeychainStore
    private let dataDir: URL

    public init(dataDir: URL, service: String = Recovery.service) {
        store = KeychainStore(service: service)
        self.dataDir = dataDir
    }

    private func account(_ name: String) -> String { KeychainScope.account(name, dataDir: dataDir) }

    public func save(_ entry: RecoveryEntry) throws {
        let data = try RecoveryJSON.encode(entry)
        _ = try store.set(account(entry.name), data: data,
                          label: "keyland 恢复口令 \(entry.name)",
                          synchronizable: entry.synchronizable)
    }

    public func read(name: String) throws -> RecoveryEntry? {
        // 先按条目自己的同步属性找;找不到再找另一拨(--icloud-sync 改过的主能在这兜住)
        for sync in [false, true] {
            guard let data = try store.dataIfPresent(account(name), synchronizable: sync) else { continue }
            return try decode(data, name: name)
        }
        return nil
    }

    public func list() throws -> [RecoveryEntry] {
        var out: [RecoveryEntry] = []
        var seen = Set<String>()
        for sync in [false, true] {
            for (account, data) in try store.all(synchronizable: sync) {
                guard let e = try? decode(data, name: name(ofAccount: account)) else { continue }
                if seen.insert(e.name).inserted { out.append(e) }
            }
        }
        return out.sorted { $0.savedAt > $1.savedAt }
    }

    public func find(backupFile: String?, installTag: String?) throws -> RecoveryEntry? {
        let all = try list()
        let stem = backupFile.map { Recovery.defaultName(backupFile: $0) }
        if let stem, let hit = all.first(where: { $0.name == stem }) { return hit }
        if let bf = backupFile, let hit = all.first(where: { $0.backupFile == bf }) { return hit }
        if let tag = installTag { return all.first(where: { $0.installTag == tag }) }
        return nil
    }

    public func delete(name: String) throws -> Bool {
        var gone = false
        for sync in [false, true] {
            if store.delete(account(name), synchronizable: sync) { gone = true }
        }
        return gone
    }

    public var description: String { "Keychain \(store.service)/<名字>@\(PathUtil.canonical(dataDir))" }
    public var warning: String? { nil }

    private func name(ofAccount account: String) -> String {
        // 账号形如 <name>@<数据目录>;name 自己可能含 '-' 但不含 '@'
        guard let at = account.lastIndex(of: "@") else { return account }
        return String(account[..<at])
    }

    private func decode(_ data: Data, name: String) throws -> RecoveryEntry {
        guard var e = try? JSONDecoder().decode(RecoveryEntry.self, from: data) else {
            throw KeylandError("钥匙串里 \(store.service)/\(name) 不是 keyland 认的记录格式,别手动往里写东西")
        }
        // 账号是权威的:name 与账号对不上时以账号为准(手改 JSON 的情形不哄用户)
        e.name = name
        return e
    }
}

/// 文件版:`KEYLAND_INSECURE_KEK_FILE` 设了就走它(CI 与未签名开发机)。
/// 与 `FileKEKProvider` 同一个开关,否则测试里根本跑不到这条路径。
public struct FileRecoveryStore: RecoveryStore {
    public let url: URL

    public init(dataDir: URL, fileName: String = Recovery.fileName) {
        url = dataDir.appendingPathComponent(fileName)
    }

    private func load() throws -> [RecoveryEntry] {
        guard let data = FileManager.default.contents(atPath: url.path) else { return [] }
        guard let all = try? RecoveryJSON.decodeList(data) else {
            throw KeylandError("\(url.path) 不是 keyland 认的记录格式,删掉它再来")
        }
        return all
    }

    private func saveAll(_ all: [RecoveryEntry]) throws {
        let data = try RecoveryJSON.encodeList(all.sorted { $0.savedAt > $1.savedAt })
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public func save(_ entry: RecoveryEntry) throws {
        var all = try load().filter { $0.name != entry.name }
        all.append(entry)
        try saveAll(all)
    }

    public func read(name: String) throws -> RecoveryEntry? {
        try load().first { $0.name == name }
    }

    public func list() throws -> [RecoveryEntry] {
        try load().sorted { $0.savedAt > $1.savedAt }
    }

    public func find(backupFile: String?, installTag: String?) throws -> RecoveryEntry? {
        let all = try list()
        let stem = backupFile.map { Recovery.defaultName(backupFile: $0) }
        if let stem, let hit = all.first(where: { $0.name == stem }) { return hit }
        if let bf = backupFile, let hit = all.first(where: { $0.backupFile == bf }) { return hit }
        if let tag = installTag { return all.first(where: { $0.installTag == tag }) }
        return nil
    }

    public func delete(name: String) throws -> Bool {
        let all = try load()
        let kept = all.filter { $0.name != name }
        guard kept.count != all.count else { return false }
        try saveAll(kept)
        return true
    }

    public var description: String { "文件 \(url.path)" }
    public var warning: String? {
        "恢复口令存在文件 \(url.path)（KEYLAND_INSECURE_KEK_FILE 模式），不是 Keychain——别拿这个存真口令"
    }
}

public enum Recoveries {
    /// 与 KEK / bearer 同一个 dev 开关。
    public static func fromEnvironment(dataDir: URL) -> any RecoveryStore {
        let p = ProcessInfo.processInfo.environment["KEYLAND_INSECURE_KEK_FILE"] ?? ""
        if !p.isEmpty { return FileRecoveryStore(dataDir: dataDir) }
        return KeychainRecoveryStore(dataDir: dataDir)
    }
}

/// 口令条目的 JSON:键序稳定(同名条目重写出来的字节一样,方便 diff 与断言)。
/// 每次现造 encoder —— 全局 `static let JSONEncoder` 在严格并发下就是个数据竞争。
enum RecoveryJSON {
    static func encode(_ entry: RecoveryEntry) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return try e.encode(entry)
    }

    static func encodeList(_ all: [RecoveryEntry]) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return try e.encode(all)
    }

    static func decodeList(_ data: Data) throws -> [RecoveryEntry] {
        try JSONDecoder().decode([RecoveryEntry].self, from: data)
    }
}
