import Foundation

/// 路径规范化。
///
/// 不能用 `URL.resolvingSymlinksInPath()`：目录还不存在时它什么都不做，于是
/// `/tmp/x` 和 `/private/tmp/x` 算成两个东西 —— 钥匙串账号（同一个库两把 KEK）和
/// LaunchAgent 里的 program 路径（launchd 的 cwd 是 `/`）都栽在这上面。
public enum PathUtil {
    /// realpath 最近的**已存在**祖先，还不存在的那截原样接回去。
    public static func canonical(_ path: String) -> String {
        var missing: [String] = []
        var cur = path
        while !FileManager.default.fileExists(atPath: cur) {
            let base = (cur as NSString).lastPathComponent
            let parent = (cur as NSString).deletingLastPathComponent
            if base.isEmpty || base == "/" || parent == cur { break }
            missing.insert(base, at: 0)
            cur = parent
        }
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let resolved = cur.withCString { realpath($0, &buf) }
        let head: String
        if let resolved { head = String(cString: resolved) } else { head = cur }
        guard !missing.isEmpty else { return head }
        return (head.hasSuffix("/") ? head : head + "/") + missing.joined(separator: "/")
    }

    public static func canonical(_ url: URL) -> String { canonical(url.standardizedFileURL.path) }
}

/// keyland 的数据目录布局（DESIGN.md §2）。
public struct VaultPaths: Sendable {
    public let dir: URL

    public init(dir: URL) { self.dir = dir }

    public var dbURL: URL { dir.appendingPathComponent("vault.db") }
    public var dbPath: String { dbURL.path }
    public var backupsDir: URL { dir.appendingPathComponent("backups") }
    public var agentSocketURL: URL { dir.appendingPathComponent("agent.sock") }
    public var sshSocketURL: URL { dir.appendingPathComponent("ssh.sock") }
    public var portURL: URL { dir.appendingPathComponent("port") }
    public var lockURL: URL { dir.appendingPathComponent("agent.lock") }
    public var agentLogURL: URL { dir.appendingPathComponent("agent.log") }
    /// 开机自启的 plist（`keyland agent install` 写它）
    public var launchAgentPlistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(LaunchAgent.label).plist")
    }

    public static func defaultDir() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("keyland")
    }

    /// `KEYLAND_HOME` 覆盖（多库/测试用），相对路径按当前目录展开。
    public static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> VaultPaths {
        if let custom = environment["KEYLAND_HOME"], !custom.isEmpty {
            if custom.hasPrefix("/") { return VaultPaths(dir: URL(fileURLWithPath: custom)) }
            return VaultPaths(dir: URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(custom))
        }
        return VaultPaths(dir: defaultDir())
    }

    /// 目录 0700；`umask` 由调用方在进程启动时设成 0077，这样 `.db-wal`/`.db-shm` 建出来就是 0600。
    public func ensure() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch {
                throw KeylandError("建目录失败 \(dir.path)：\(error.localizedDescription)")
            }
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    }

    public func ensureBackups() throws {
        try ensure()
        let fm = FileManager.default
        if !fm.fileExists(atPath: backupsDir.path) {
            try fm.createDirectory(at: backupsDir, withIntermediateDirectories: true)
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backupsDir.path)
    }

    public var isInitialized: Bool { FileManager.default.fileExists(atPath: dbPath) }
}
