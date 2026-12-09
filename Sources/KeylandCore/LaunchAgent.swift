import Foundation

/// `~/Library/LaunchAgents/com.keyland.agent.plist` 的读写。
/// 为什么显式 `install`/`uninstall` 而不是 init 时偷偷写：这是往用户的开机启动里塞东西，
/// 得让用户看得见、删得掉（DESIGN §7）。
public enum LaunchAgent {
    public struct Error: Swift.Error, CustomStringConvertible {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var description: String { message }
    }

    public static let label = "com.keyland.agent"
    public static var domain: String { "gui/\(getuid())" }
    static var serviceTarget: String { "\(domain)/\(label)" }

    private static let launchctl = "/bin/launchctl"

    /// plist 里的 ProgramArguments 必须是绝对路径：launchd 的 cwd 是 `/`。
    /// 写 `./.build/debug/keyland` 的话装的时候能执行、plist 里永远起不来
    /// （状态卡在 spawn scheduled，日志一个字都不写）。裸名字按 PATH 找。
    public static func absoluteExecutable(_ raw: String) throws -> String {
        let candidate: String
        if raw.contains("/") {
            candidate = (raw as NSString).isAbsolutePath ? raw
                : (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(raw)
        } else {
            let dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "")
                .split(separator: ":").map { ($0 as NSString).appendingPathComponent(raw) }
            guard let hit = dirs.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                throw Error("PATH 里找不到可执行的 \(raw)（或者用 --executable 给绝对路径）")
            }
            candidate = hit
        }
        let canonical = PathUtil.canonical(candidate)
        var st = stat()
        // 目录也能过 access(X_OK)，得自己看它是不是普通文件
        guard stat(canonical, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, access(canonical, X_OK) == 0 else {
            throw Error("\(raw) 不能用：解析成 \(canonical)，那儿没有可执行的普通文件")
        }
        return canonical
    }

    /// 写 plist 并 bootstrap。已装着就 bootout 再装（相当于重启配置）。
    @discardableResult
    public static func install(paths: VaultPaths, executable: String, environment: [String: String] = [:]) throws -> String {
        let exe = try absoluteExecutable(executable)
        try paths.ensure()
        let plist = paths.launchAgentPlistURL
        let xml = try plistText(paths: paths, executable: exe, environment: environment)
        try xml.write(to: plist, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: plist.path)
        // 已注册的话先卸，bootstrap 不接受重复 label
        _ = run(launchctl, ["bootout", serviceTarget])
        let out = run(launchctl, ["bootstrap", domain, plist.path])
        guard out.status == 0 else {
            throw Error("launchctl bootstrap 失败：\((out.stdout + out.stderr).trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        _ = run(launchctl, ["kickstart", "-k", serviceTarget])
        return "装好并起了：\(plist.path)\n  日志 \(paths.agentLogURL.path)"
    }

    @discardableResult
    public static func uninstall(paths: VaultPaths) throws -> String {
        let plist = paths.launchAgentPlistURL
        let out = run(launchctl, ["bootout", serviceTarget])
        // 没装着时 bootout 会报错，那正是我们要的结果
        if FileManager.default.fileExists(atPath: plist.path) {
            try FileManager.default.removeItem(atPath: plist.path)
        }
        let note = out.status == 0 ? "已从 \(domain) 注销" : "(本来就没注册)"
        return "\(note)，删掉 \(plist.path)"
    }

    public static func status(paths: VaultPaths) throws -> String {
        let plist = paths.launchAgentPlistURL
        let installed = FileManager.default.fileExists(atPath: plist.path)
        let out = run(launchctl, ["print", serviceTarget])
        guard out.status == 0 else {
            return installed ? "plist 在（\(plist.path)），但没注册进 \(domain)" : "没装"
        }
        let text = out.stdout
        func field(_ name: String) -> String? {
            for line in text.split(separator: "\n") {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("\(name) = ") { return String(t.dropFirst(name.count + 3)) }
            }
            return nil
        }
        let state = field("state") ?? "?"
        var lines = ["注册在 \(serviceTarget)"]
        // bootout 之后 launchd 还会把记录留着（state = SIGTERMed 之类），别把它当"在跑"
        lines.append("  state = \(state)  pid = \(field("pid") ?? "-")  \(state == "running" ? "（在跑）" : "（没在跑）")")
        if let exe = field("program") { lines.append("  program = \(exe)") }
        lines.append("  plist = \(installed ? plist.path : "(plist 文件不见了)")")
        return lines.joined(separator: "\n")
    }

    static func plistText(paths: VaultPaths, executable: String, environment: [String: String]) throws -> String {
        guard !executable.contains("\"") else { throw Error("可执行路径里有引号，不写 plist：\(executable)") }
        for (k, v) in environment where k.contains("\"") || v.contains("\"") {
            throw Error("环境变量 \(k) 的值里有引号，不写 plist")
        }
        var env = environment
        env["KEYLAND_HOME"] = paths.dir.path
        let envLines = env.sorted { $0.key < $1.key }
            .map { "\t\t<key>\($0.key)</key><string>\($0.value)</string>" }
            .joined(separator: "\n")
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \t<key>Label</key><string>\(label)</string>
        \t<key>ProgramArguments</key>
        \t<array>
        \t\t<string>\(executable)</string>
        \t\t<string>serve</string>
        \t</array>
        \t<key>EnvironmentVariables</key>
        \t<dict>
        \(envLines)
        \t</dict>
        \t<key>RunAtLoad</key><true/>
        \t<key>KeepAlive</key>
        \t<dict><key>SuccessfulExit</key><false/></dict>
        \t<key>StandardOutPath</key><string>\(paths.agentLogURL.path)</string>
        \t<key>StandardErrorPath</key><string>\(paths.agentLogURL.path)</string>
        \t<key>ProcessType</key><string>Interactive</string>
        </dict>
        </plist>
        """
    }

    private static func run(_ exe: String, _ args: [String]) -> (status: Int32, stdout: String, stderr: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let o = Pipe(), e = Pipe()
        p.standardOutput = o
        p.standardError = e
        do {
            try p.run()
        } catch {
            return (127, "", "起不了 \(exe)：\(error)")
        }
        p.waitUntilExit()
        return (p.terminationStatus,
                String(decoding: o.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                String(decoding: e.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }
}
