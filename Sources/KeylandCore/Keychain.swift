import Foundation
import Security

/// macOS Keychain（file-based generic password）读写。
///
/// 实测约束（`docs/RESEARCH.md` §5/§12/§19）：
/// - 单项 ≈1 MiB 上限（64 KB/256 KB 可存并完整读回，1 MB 写失败）→ 这里显式拒绝而不是让系统截断。
/// - `kSecAttrAccessible` 只有走数据保护钥匙串（`kSecUseDataProtectionKeychain`）才生效；
///   那条路要受限 entitlement + 真签名身份，ad-hoc 加上会被系统直接杀（rc=137）。
///   所以本项目写的是普通钥匙串，`accessible` 只是给将来迁移留的字段。
/// - 未签名二进制**重新编译后**读自己创建的条目会弹 SecurityAgent 并阻塞；同一构建内静默。
///   ⇒ 开发期要么固定一个构建产物，要么用 `KEYLAND_INSECURE_KEK_FILE`（见 `KeyProvider`）。
public struct KeychainStore {
    public static let maxItemBytes = 900 * 1024

    public let service: String

    public init(service: String = "com.keyland") {
        self.service = service
    }

    private func baseQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    @discardableResult
    public func set(_ account: String, data: Data, label: String? = nil) throws -> Bool {
        guard data.count <= Self.maxItemBytes else {
            throw KeylandError(
                "值太大（\(data.count) B），Keychain 单项上限约 1 MiB，keyland 限制 \(Self.maxItemBytes) B；大的密钥/文件请存 vault 而不是 Keychain")
        }
        var attributes: [String: Any] = [:]
        attributes[kSecValueData as String] = data
        if let label { attributes[kSecAttrLabel as String] = label }
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock

        let updated = SecItemUpdate(baseQuery(account) as CFDictionary, attributes as CFDictionary)
        switch updated {
        case errSecSuccess:
            return false
        case errSecItemNotFound:
            var attrs = attributes
            for (k, v) in baseQuery(account) { attrs[k] = v }
            let added = SecItemAdd(attrs as CFDictionary, nil)
            guard added == errSecSuccess else { throw Self.fail(added, "写入 \(service)/\(account)") }
            return true
        default:
            throw Self.fail(updated, "更新 \(service)/\(account)")
        }
    }

    public func get(_ account: String) throws -> Data {
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let st = SecItemCopyMatching(query as CFDictionary, &out)
        guard st != errSecItemNotFound else {
            throw KeylandError("Keychain 里没有 \(service)/\(account)")
        }
        guard st == errSecSuccess, let data = out as? Data else {
            throw Self.fail(st, "读取 \(service)/\(account)")
        }
        return data
    }

    public func contains(_ account: String) -> Bool {
        var query = baseQuery(account)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess
    }

    @discardableResult
    public func delete(_ account: String) -> Bool {
        SecItemDelete(baseQuery(account) as CFDictionary) == errSecSuccess
    }

    private static func fail(_ status: OSStatus, _ what: String) -> KeylandError {
        var hint = ""
        if status == errSecAuthFailed || status == errSecInteractionNotAllowed {
            hint = "（可能被钥匙串授权弹窗拦住了：见 docs/RESEARCH.md §12，需要固定签名身份或 KEYLAND_INSECURE_KEK_FILE）"
        }
        return KeylandError("\(what) 失败，OSStatus=\(status)\u{2025}\(hint)")
    }
}

/// KEK 来源。生产 = Keychain；测试/无签名身份的开发机 = 0600 文件（显式 opt-in）。
public protocol KeyProvider {
    /// 已存在的 KEK；不存在应抛错。
    func kek() throws -> Data
    /// 取现有 KEK，没有就生成并落盘/落钥匙串。
    func ensureKEK() throws -> Data
    /// 给用户看的来源描述（进 `keyland status`）。
    var description: String { get }
    /// 非安全模式的告警；nil 表示安全。
    var warning: String? { get }
}

public struct KeychainKEKProvider: KeyProvider {
    public let store: KeychainStore
    public let account: String

    public init(service: String = "com.keyland.kek", account: String = "kek") {
        self.store = KeychainStore(service: service)
        self.account = account
    }

    public func kek() throws -> Data {
        let d = try store.get(account)
        guard d.count == 32 else { throw KeylandError("Keychain 里的 KEK 长度是 \(d.count) B，应为 32 B") }
        return d
    }

    public func ensureKEK() throws -> Data {
        if store.contains(account) { return try kek() }
        let fresh = Util.randomBytes(32)
        try store.set(account, data: fresh, label: "keyland master key")
        return fresh
    }

    public var description: String { "Keychain \(store.service)/\(account)" }
    public var warning: String? { nil }
}

/// **只给开发/测试**：KEK 落在指定文件（0600）。显式 env 打开，每次都用都会打警告。
public struct FileKEKProvider: KeyProvider {
    public let url: URL

    public init(url: URL) { self.url = url }

    public func kek() throws -> Data {
        guard let d = try? Data(contentsOf: url) else {
            throw KeylandError("KEK 文件不存在：\(url.path)")
        }
        guard d.count == 32 else { throw KeylandError("KEK 文件 \(url.path) 长度 \(d.count) B，应为 32 B") }
        return d
    }

    public func ensureKEK() throws -> Data {
        if FileManager.default.fileExists(atPath: url.path) { return try kek() }
        let fresh = Util.randomBytes(32)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            try fresh.write(to: url, options: .atomic)
        } catch {
            throw KeylandError("写 KEK 文件失败：\(url.path)：\(error.localizedDescription)")
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return fresh
    }

    public var description: String { "文件 \(url.path)" }
    public var warning: String? {
        "KEK 存在文件 \(url.path)（KEYLAND_INSECURE_KEK_FILE），不是 Keychain——别拿这个存真密钥"
    }
}

/// 测试/嵌入方直接给 KEK，不碰 Keychain。
public struct StaticKEKProvider: KeyProvider {
    public let value: Data
    public init(kek: Data) { value = kek }
    public func kek() throws -> Data {
        guard value.count == 32 else { throw KeylandError("KEK 长度 \(value.count) B，应为 32 B") }
        return value
    }
    public func ensureKEK() throws -> Data { try kek() }
    public var description: String { "内存（调用方提供）" }
    public var warning: String? { nil }
}

/// HTTP bearer 的存放处。生产进 Keychain；没有签名身份的开发机上退到 0600 文件
/// （跟 `KEYLAND_INSECURE_KEK_FILE` 同一个开关，见 `Bearers.fromEnvironment`）。
public protocol BearerStore: Sendable {
    func get() throws -> String?
    func set(_ bearer: String) throws
    func delete()
    var description: String { get }
}

public struct KeychainBearerStore: BearerStore {
    public let store: KeychainStore
    public let account: String

    public init(service: String = "com.keyland.api", account: String = "bearer") {
        store = KeychainStore(service: service)
        self.account = account
    }

    public func get() throws -> String? {
        guard store.contains(account) else { return nil }
        let data = try store.get(account)
        guard let s = String(data: data, encoding: .utf8), !s.isEmpty else {
            throw KeylandError("钥匙串里 \(store.service)/\(account) 不是非空 UTF-8 字符串")
        }
        return s
    }

    public func set(_ bearer: String) throws {
        guard try store.set(account, data: Data(bearer.utf8), label: "keyland HTTP API bearer") else {
            throw KeylandError("写 API bearer 进钥匙串失败")
        }
    }

    public func delete() { store.delete(account) }
    public var description: String { "Keychain \(store.service)/\(account)" }
}

public struct FileBearerStore: BearerStore {
    public let url: URL
    public init(url: URL) { self.url = url }

    public func get() throws -> String? {
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        let s = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { throw KeylandError("\(url.path) 是空的，删掉它再重试") }
        return s
    }

    public func set(_ bearer: String) throws {
        try Data(bearer.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public func delete() { try? FileManager.default.removeItem(atPath: url.path) }
    public var description: String { "文件 \(url.path)" }
}

/// 钥匙串里的账号名按**数据目录**分区。
///
/// 固定账号（以前的 `kek` / `bearer`）会让两个 `KEYLAND_HOME` 共用同一把 KEK：第二个库 `init` 时
/// 悄悄拿到第一个库的主密钥，`token --rotate` 也会打到别的库上。
/// 路径要规范化：`/tmp` 与 `/private/tmp` 是同一个目录，必须算同一个账号，
/// 否则同一个库换个写法就找出两把 KEK，直接读不开了（见 `PathUtil`）。
public enum KeychainScope {
    public static func account(_ prefix: String, dataDir: URL) -> String {
        "\(prefix)@\(PathUtil.canonical(dataDir))"
    }
}

public enum Bearers {
    /// 与 KEK 同一个 dev 开关：`KEYLAND_INSECURE_KEK_FILE` 设了就用数据目录下的文件。
    public static func fromEnvironment(dataDir: URL) -> any BearerStore {
        if let p = ProcessInfo.processInfo.environment["KEYLAND_INSECURE_KEK_FILE"], !p.isEmpty {
            return FileBearerStore(url: dataDir.appendingPathComponent("bearer.key"))
        }
        return KeychainBearerStore(account: KeychainScope.account("bearer", dataDir: dataDir))
    }
}

public enum KeyProviders {
    /// `KEYLAND_INSECURE_KEK_FILE` 未设 → Keychain（账号带数据目录，见 `KeychainScope`）。
    public static func fromEnvironment(dataDir: URL) -> any KeyProvider {
        let env = ProcessInfo.processInfo.environment
        if let p = env["KEYLAND_INSECURE_KEK_FILE"], !p.isEmpty {
            let url = p.hasPrefix("/") ? URL(fileURLWithPath: p) : URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(p)
            return FileKEKProvider(url: url)
        }
        return KeychainKEKProvider(account: KeychainScope.account("kek", dataDir: dataDir))
    }
}
