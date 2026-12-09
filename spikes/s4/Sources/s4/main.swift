// S4 冒烟：KEK 存 macOS 钥匙串 → 只在内存里解包 → 子进程 env 注入。
// 刻意做到的边界：明文密钥既不落盘、也不进 argv；磁盘上只有被 KEK 加密封包的 blob。
// 子命令：
//   kek-fp              打印 KEK 指纹（重启后应恒定，证明不需要重新 bootstrap）
//   vault-init          生成 4 个服务端密钥（内存）→ 封装进 state/blob.bin，打印指纹
//   vault-fp            新进程里解包并打印同一批指纹（证明闭环可用）
//   inject -- CMD ...   解包 → 设为环境变量 → 起子进程（值只经 env 传递）
//   age-init            生成 age X25519 身份，私钥进钥匙串，打印公钥（私钥不落盘）
//   age-priv            把 age 私钥打到 stdout（供管道/fifo 用）
import Foundation
import Security
import CryptoKit

let kService = "com.infshell.spike.s4.v2"
/// S4_DP=1 → 用数据保护钥匙串（按 keychain-access-groups 授权，需要签名带 entitlement）。
/// 不设 → 传统登录钥匙串（按-app ACL，未签名二进制每次重新编译都会重新要求授权）。
let useDP = ProcessInfo.processInfo.environment["S4_DP"] == "1"
func dpFlag(_ d: [String: Any]) -> [String: Any] {
    var m = d
    if useDP { m[kSecUseDataProtectionKeychain as String] = kCFBooleanTrue }
    return m
}
let stateDir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["S4_STATE"] ?? "state", isDirectory: true)
let blobURL = stateDir.appendingPathComponent("blob.bin")

func die(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("s4: \(msg)\n".utf8))
    exit(1)
}
func dieStatus(_ what: String, _ st: OSStatus) -> Never {
    var reason = "OSStatus \(st)"
    if let s = SecCopyErrorMessageString(st, nil) { reason = "\(s) (OSStatus \(st))" }
    die("\(what): \(reason)")
}
func fp(_ data: Data) -> String {
    SHA256.hash(data: data).prefix(6).map { String(format: "%02x", $0) }.joined()
}
func randomBytes(_ n: Int) -> Data {
    var raw = [UInt8](repeating: 0, count: n)
    let st = SecRandomCopyBytes(kSecRandomDefault, n, &raw)
    if st != errSecSuccess { dieStatus("SecRandomCopyBytes", st) }
    return Data(raw)
}
func b64(_ n: Int) -> String { randomBytes(n).base64EncodedString() }

// MARK: - Keychain

func keychainRead(account: String) throws -> Data? {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: kService,
        kSecAttrAccount as String: account,
        kSecReturnData as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var out: CFTypeRef?
    let st = SecItemCopyMatching(dpFlag(query) as CFDictionary, &out)
    switch st {
    case errSecSuccess:
        guard let d = out as? Data else { die("keychain item \(account) 不是 Data") }
        return d
    case errSecItemNotFound:
        return nil
    default:
        dieStatus("SecItemCopyMatching(\(account))", st)
    }
}

func keychainAdd(account: String, value: Data) {
    let attrs: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: kService,
        kSecAttrAccount as String: account,
        kSecValueData as String: value,
        kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        kSecAttrSynchronizable as String: false,
    ]
    let st = SecItemAdd(dpFlag(attrs) as CFDictionary, nil)
    if st != errSecSuccess { dieStatus("SecItemAdd(\(account))", st) }
}

func keychainAccounts() -> [String] {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: kService,
        kSecReturnAttributes as String: true,
        kSecMatchLimit as String: kSecMatchLimitAll,
    ]
    var out: CFTypeRef?
    let st = SecItemCopyMatching(dpFlag(query) as CFDictionary, &out)
    guard st == errSecSuccess, let items = out as? [[String: Any]] else { return [] }
    return items.compactMap { $0[kSecAttrAccount as String] as? String }
}

func kek() -> Data {
    if let existing = try? keychainRead(account: "kek") { return existing }
    let fresh = randomBytes(32)
    keychainAdd(account: "kek", value: fresh)
    return fresh
}

// MARK: - Wrapped vault

func vaultWrite(_ items: [String: String]) throws {
    let plaintext = try JSONSerialization.data(withJSONObject: items, options: [.sortedKeys])
    let sealed = try AES.GCM.seal(plaintext, using: SymmetricKey(data: kek()))
    guard let combined = sealed.combined else { die("SealedBox.combined 为 nil") }
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
    try combined.write(to: blobURL, options: .atomic)
}

func vaultRead() -> [String: String] {
    guard let combined = try? Data(contentsOf: blobURL) else { die("缺 \(blobURL.path)，先跑 vault-init") }
    do {
        let box = try AES.GCM.SealedBox(combined: combined)
        let plain = try AES.GCM.open(box, using: SymmetricKey(data: kek()))
        guard let obj = try JSONSerialization.jsonObject(with: plain) as? [String: String] else { die("blob 内容不是 [String:String]") }
        return obj
    } catch {
        die("解包失败（KEK 换过或 blob 损坏）: \(error)")
    }
}

func printFingerprints(_ items: [String: String]) {
    for k in items.keys.sorted() {
        print("\(k)=\(fp(Data(items[k]!.utf8)))")
    }
}

// MARK: - age 身份

func runCapturing(_ launch: String, _ args: [String], stdinData: Data? = nil) -> Data {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = [launch] + args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.standardError
    if let stdinData {
        let inPipe = Pipe()
        p.standardInput = inPipe
        inPipe.fileHandleForWriting.write(stdinData)
        try? inPipe.fileHandleForWriting.close()
    }
    do { try p.run() } catch { die("起 \(launch) 失败: \(error)") }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { die("\(launch) 退出码 \(p.terminationStatus)") }
    return data
}

func agePrivateKey() -> String {
    if let d = try? keychainRead(account: "age-identity"), let s = String(data: d, encoding: .utf8) { return s }
    die("还没 age 身份，先跑 age-init")
}

// MARK: - 子命令

let argv = Array(CommandLine.arguments.dropFirst())
let cmd = argv.first ?? "help"

switch cmd {
case "kek-fp":
    print("kek=\(fp(kek()))")

case "vault-init":
    guard !FileManager.default.fileExists(atPath: blobURL.path) else {
        printFingerprints(vaultRead())
        exit(0)
    }
    let items: [String: String] = [
        "ENCRYPTION_KEY": b64(32),
        "AUTH_SECRET": randomBytes(32).map { String(format: "%02x", $0) }.joined(),
        "PG_PASSWORD": randomBytes(16).map { String(format: "%02x", $0) }.joined(),
        "INSTANCE_SETUP_TOKEN": randomBytes(8).map { String(format: "%02x", $0) }.joined(),
    ]
    try vaultWrite(items)
    printFingerprints(items)

case "vault-fp":
    printFingerprints(vaultRead())

case "inject":
    guard let dash = argv.firstIndex(of: "--"), dash + 1 < argv.count else { die("用法: s4 inject -- CMD ...") }
    let child = Array(argv[(dash + 1)...])
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = child
    var env = ProcessInfo.processInfo.environment
    for (k, v) in vaultRead() { env[k] = v }
    // 钥匙串里存的单条凭据（account 名即变量名，约定全大写）也一并注入
    for account in keychainAccounts() where account != "kek" && account != "age-identity" {
        if let d = try? keychainRead(account: account), let s = String(data: d, encoding: .utf8) { env[account] = s }
    }
    p.environment = env
    p.standardOutput = FileHandle.standardOutput
    p.standardError = FileHandle.standardError
    p.standardInput = FileHandle.standardInput
    do { try p.run() } catch { die("起子进程失败: \(error)") }
    p.waitUntilExit()
    exit(p.terminationStatus)

case "age-init":
    if try keychainRead(account: "age-identity") != nil {
        print(agePublicKey())
        exit(0)
    }
    let generated = runCapturing("age-keygen", [])
    guard let text = String(data: generated, encoding: .utf8),
          let line = text.split(separator: "\n").first(where: { $0.hasPrefix("AGE-SECRET-KEY-") })
    else { die("age-keygen 输出里没有私钥") }
    let priv = String(line)
    keychainAdd(account: "age-identity", value: Data(priv.utf8))
    print(agePublicKey())

case "age-pub":
    print(agePublicKey())

case "age-priv":
    print(agePrivateKey())

case "token-put":
    // 从 stdin 读一条凭据（例如 bootstrap 拿到的 instance-admin token）存进钥匙串，
    // 磁盘上不留 admin.token 之类的明文文件。
    guard let name = argv.dropFirst().first, name != "kek", name != "age-identity" else { die("用法: s4 token-put <name>（读 stdin）") }
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard !data.isEmpty else { die("stdin 为空") }
    let trimmed = Data(String(data: data, encoding: .utf8)!.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
    if try keychainRead(account: name) != nil {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: kService,
            kSecAttrAccount as String: name,
        ]
        let st = SecItemUpdate(dpFlag(q) as CFDictionary, [kSecValueData as String: trimmed] as CFDictionary)
        if st != errSecSuccess { dieStatus("SecItemUpdate", st) }
    } else {
        keychainAdd(account: name, value: trimmed)
    }
    print("stored \(name) fp=\(fp(trimmed)) len=\(trimmed.count)")

case "token-get":
    guard let name = argv.dropFirst().first else { die("用法: s4 token-get <name>") }
    guard let d = try keychainRead(account: name) else { die("没有条目 \(name)") }
    FileHandle.standardOutput.write(d)

case "envstream":
    // 把 docker 需要的 env 以 env-file 格式打到 stdout：
    // 调用方用 `docker run --env-file /dev/stdin` 直接吃管道 —— 明文不进 argv、不落盘。
    // 之所以要这条通道：DB_CONNECTION_URI 这类"由密码拼出来的值"没法用裸 -e NAME 传。
    guard let profile = argv.dropFirst().first else { die("用法: s4 envstream api|pg") }
    let v = vaultRead()
    let host = ProcessInfo.processInfo.environment["S4_PG_HOST"] ?? "infshell-s4-pg"
    let site = ProcessInfo.processInfo.environment["S4_SITE_URL"] ?? "http://127.0.0.1:18081"
    var lines: [String] = []
    switch profile {
    case "pg":
        lines = [
            "POSTGRES_USER=infisical",
            "POSTGRES_PASSWORD=\(v["PG_PASSWORD"] ?? "")",
            "POSTGRES_DB=infisical",
        ]
    case "api":
        lines = [
            "ENCRYPTION_KEY=\(v["ENCRYPTION_KEY"] ?? "")",
            "AUTH_SECRET=\(v["AUTH_SECRET"] ?? "")",
            "DB_CONNECTION_URI=postgres://infisical:\(v["PG_PASSWORD"] ?? "")@\(host):5432/infisical?sslmode=disable",
            "REDIS_URL=redis://infshell-s4-valkey:6379",
            "SITE_URL=\(site)",
            "INSTANCE_SETUP_TOKEN=\(v["INSTANCE_SETUP_TOKEN"] ?? "")",
            "TELEMETRY_ENABLED=false",
            "LOG_LEVEL=info",
        ]
    default:
        die("未知 profile \(profile)")
    }
    print(lines.joined(separator: "\n"))

default:
    die("未知子命令 \(cmd)；可用: kek-fp vault-init vault-fp inject age-init age-pub age-priv")
}

func agePublicKey() -> String {
    let out = runCapturing("age-keygen", ["-y"], stdinData: Data((agePrivateKey() + "\n").utf8))
    return String(data: out, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
}
