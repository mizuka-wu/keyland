import Foundation
import Darwin

/// 常驻监听：`127.0.0.1:port` 上的 HTTP + `agent.sock` 上的同一套 HTTP（不同面）。
///
/// 为什么自己写 socket 而不是 Network.framework：只需要"绑 loopback、accept、读满一个定长体、写回、关闭"，
/// POSIX 版 120 行、没有异步回调地狱，且 `keyland serve` 是前台进程，一条 select 循环足够。
/// 安全边界（DESIGN §7）：只 bind 127.0.0.1；UDS 文件 0600；HTTP 面无 TLS，因为是回环——
/// 一旦要 bind 非回环就必须先加 TLS，这条路我们不走。
public final class AgentService {
    public struct Config: Sendable {
        public var host: String = "127.0.0.1"
        /// 0 = 让内核挑一个端口，写完 port 文件
        public var port: UInt16 = 0
        public var socketPath: String
        public var portFilePath: String
        public var lockPath: String
        /// OpenSSH agent 协议的 socket（DESIGN §7：与 `agent.sock` 必须分开）；nil = 不开
        public var sshSocketPath: String?

        public init(host: String = "127.0.0.1", port: UInt16 = 0, socketPath: String,
                    portFilePath: String, lockPath: String, sshSocketPath: String? = nil) {
            self.host = host
            self.port = port
            self.socketPath = socketPath
            self.portFilePath = portFilePath
            self.lockPath = lockPath
            self.sshSocketPath = sshSocketPath
        }
    }

    public let router: AgentRouter
    public private(set) var boundPort: UInt16 = 0
    public var onLog: ((String) -> Void)?

    private let tcpFD: Int32
    private let udsFD: Int32
    /// 没开 ssh.sock 时是 -1
    private let sshFD: Int32
    private let sshCore: SSHAgentCore?
    private let config: Config
    private let work = DispatchQueue(label: "com.keyland.agent.work") // 串行 ⇒ Vault 不并发
    private let signalQueue = DispatchQueue(label: "com.keyland.agent.signal")
    /// DispatchSourceSignal 必须被住：出了作用域就释放，信号处置退回 SIG_IGN，进程再也杀不掉
    private var signalSources: [DispatchSourceSignal] = []
    private let stopPipe = Pipe()
    private var stopped = false
    private let stopLock = NSLock()

    /// 绑定并 listen；失败就抛，不留下半个 socket。
    ///
    /// `keyring` 非 nil 且 `config.sshSocketPath` 有值时，同一个 service 再开一条
    /// OpenSSH agent socket。三条 accept 线程共用来一条串行队列 `work`：
    /// `Vault` 自己不加锁，两个面并发碰库会打架。
    public init(router: AgentRouter, config: Config, keyring: (any SSHAgentKeyring)? = nil) throws {
        self.router = router
        self.config = config
        if config.sshSocketPath != nil, keyring == nil {
            throw KeylandError("配了 ssh.sock 但没给钥匙环：不知道该拿什么签名")
        }
        if let sshPath = config.sshSocketPath, sshPath == config.socketPath {
            throw KeylandError("ssh.sock 与 agent.sock 必须是两个文件：协议不一样，撞在同一个路径上只会有一条听得到")
        }
        let core: SSHAgentCore?
        if let keyring, config.sshSocketPath != nil {
            core = SSHAgentCore(keyring: keyring)
        } else {
            core = nil
        }
        self.sshCore = core

        let tcp = try Self.listenTCP(host: config.host, port: config.port)
        let uds: Int32
        do {
            uds = try Self.listenUNIX(config.socketPath)
        } catch {
            close(tcp.fd)
            throw error
        }
        var ssh: Int32 = -1
        do {
            if let path = config.sshSocketPath { ssh = try Self.listenUNIX(path) }
        } catch {
            // 三条里任一条没起来就整个失败，不能留半个 agent 在听
            close(tcp.fd)
            close(uds)
            unlink(config.socketPath)
            throw error
        }
        self.tcpFD = tcp.fd
        self.udsFD = uds
        self.sshFD = ssh
        self.boundPort = tcp.port
        // 所有属性齐了才捕获 self（早一步就是"self 还没初始化完就被闭包抓住"）
        core?.onNote = { [weak self] msg in self?.log("ssh: \(msg)") }
        try Self.writePortFile(config.portFilePath, boundPort)
    }

    /// 把 SIGINT/SIGTERM 接到 `stop()`。调用方负责先 `signal(sig, SIG_IGN)` 之外的事——这里自己来。
    /// 坑：source 没被住的话信号会变成"永久忽略"，`kill -TERM` 与 launchd bootout 都弄不死它
    /// （实测过：bootout 之后 agent 还在正常服务，socket/port 文件也留着）。
    public func handleSignals() {
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: signalQueue)
            src.setEventHandler { [self] in
                self.stop()
                exit(0)
            }
            src.resume()
            signalSources.append(src)
        }
    }

    /// 别人（菜单栏）要碰库时走这里。`Vault` 自己不加锁，三条 accept 线程共用来一条串行
    /// 队列 `work`；再多一个不排队的使用者就是数据竞争（DESIGN §6.2）。
    /// 别在 `work` 上面调它（自己 sync 自己 = 死锁）。
    public func onWork<T>(_ body: () throws -> T) rethrows -> T { try work.sync(execute: body) }

    /// 前台阻塞，直到 `stop()`。每个监听 fd 一条 accept 线程。
    public func run() {
        let done = DispatchSemaphore(value: 0)
        var pending = sshFD >= 0 ? 3 : 2
        let pendingLock = NSLock()
        let finished: () -> Void = {
            pendingLock.lock()
            pending -= 1
            let left = pending
            pendingLock.unlock()
            if left == 0 { done.signal() }
        }
        Thread.detachNewThread { self.acceptLoop(fd: self.tcpFD, transport: .tcp, exit: finished) }
        Thread.detachNewThread { self.acceptLoop(fd: self.udsFD, transport: .uds, exit: finished) }
        if sshFD >= 0 {
            Thread.detachNewThread { self.acceptLoop(fd: self.sshFD, binary: true, exit: finished) }
        }
        done.wait()
    }

    private func acceptLoop(fd: Int32, transport: AgentRouter.Transport, exit: () -> Void) {
        acceptLoop(fd: fd, binary: false, transport: transport, exit: exit)
    }

    private func acceptLoop(fd: Int32, binary: Bool, transport: AgentRouter.Transport? = nil,
                            exit: () -> Void) {
        defer { exit() }
        while true {
            var addr = sockaddr()
            var len = socklen_t(MemoryLayout<sockaddr>.size)
            let client = accept(fd, &addr, &len)
            if client < 0 {
                // stop() 关掉监听 fd 会走到这里：EBADF/EINVAL 就是"该收了"
                if errno == EINTR { continue }
                return
            }
            if binary {
                // ssh 客户端一条连接要用整个会话，不能设读超时；所以每条连接自己一条线程，
                // 每条消息再 hop 到 work 上串行碰库（空闲连接不占队列）。
                Thread.detachNewThread { self.serveSSH(fd: client) }
            } else {
                var tv = timeval(tv_sec: 10, tv_usec: 0)
                setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                guard let transport else { close(client); return }
                work.async { self.serve(fd: client, transport: transport) }
            }
        }
    }

    /// 幂等：并发/重复调用只清一次，后来的调用**等清完**才返回。
    /// 不加锁会看到这种半截收尾：信号处理线程刚 unlink 掉 socket，主线程那边 run() 返回、
    /// main 走到结尾直接 exit，port 文件就留在了原地。
    public func stop() {
        stopLock.lock()
        defer { stopLock.unlock() }
        guard !stopped else { return }
        stopped = true
        // shutdown 叫醒卡在 accept 上的线程，再 close 释放 fd
        shutdown(tcpFD, SHUT_RDWR)
        close(tcpFD)
        shutdown(udsFD, SHUT_RDWR)
        close(udsFD)
        unlink(config.socketPath)
        if sshFD >= 0 {
            shutdown(sshFD, SHUT_RDWR)
            close(sshFD)
        }
        if let path = config.sshSocketPath { unlink(path) }
        try? FileManager.default.removeItem(atPath: config.portFilePath)
        try? stopPipe.fileHandleForWriting.write(contentsOf: Data([1]))
    }

    // MARK: - 单条连接

    private func serve(fd: Int32, transport: AgentRouter.Transport) {
        defer { close(fd) }
        var buf = Data()
        var request: HTTPRequest?
        // 一次请求一条连接（官方 CLI 就是 Connection: close）
        while request == nil {
            var chunk = [UInt8](repeating: 0, count: 16 * 1024)
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return }
            buf.append(contentsOf: chunk[0..<n])
            do {
                if let (req, _) = try HTTP.parse(buf) { request = req }
            } catch let e as HTTPError {
                let status = (e is HTTPError) && e.description.contains("太大") ? 413 : 400
                writeAll(fd, HTTPResponse.apiError(status, "\(e)").serialized())
                return
            } catch {
                writeAll(fd, HTTPResponse.apiError(400, "\(error)").serialized())
                return
            }
            if buf.count > HTTP.headLimit + HTTP.bodyLimit {
                writeAll(fd, HTTPResponse.apiError(413, "请求太大").serialized())
                return
            }
        }
        guard let req = request else { return }
        let response: HTTPResponse
        do {
            response = router.handle(req, transport: transport)
        } catch let e as KeylandError {
            response = .apiError(500, e.message)
        } catch {
            response = .apiError(500, "\(error)")
        }
        if let log = onLog {
            let auth = req.bearerToken() == nil ? "-" : "bearer"
            log("\(transport == .tcp ? "tcp" : "uds") \(req.method) \(req.path) → \(response.status) (\(auth))")
        }
        writeAll(fd, response.serialized())
    }

    /// OpenSSH agent 连接：`uint32 长度 + payload` 来回，一条连接可以问很多次。
    private func serveSSH(fd: Int32) {
        defer { close(fd) }
        guard let core = sshCore else { return }
        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return }   // 对端关了或超时
            buf.append(contentsOf: chunk[0..<n])
            while true {
                let (payload, tooBig) = SSHFrame.take(&buf)
                if tooBig {
                    log("ssh: 帧超过 \(SSHAgent.maxFrame) B，断开")
                    return
                }
                guard let payload else { break }   // 半截，回去继续收
                // 库与钥匙环都在 work 上串行；空闲等待不占它
                let reply: Data? = work.sync { core.handle(payload) }
                guard let reply else { continue }
                writeAll(fd, SSHFrame.wrap(reply))   // 协议是"长度 + payload"，裸 payload 客户端读不懂
            }
        }
    }

    private func log(_ msg: String) { onLog?(msg) }

    // MARK: - socket 原语

    private static func listenTCP(host: String, port: UInt16) throws -> (fd: Int32, port: UInt16) {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else {
            throw KeylandError("只能 bind 点分 IPv4，且我们只允许 127.0.0.1：\(host)")
        }
        guard host == "127.0.0.1" || host == "localhost" else {
            throw KeylandError("拒绝 bind \(host)：keyland 只监听回环（DESIGN §7）")
        }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw KeylandError("socket() 失败：\(String(cString: strerror(errno)))") }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        let bound = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let msg = String(cString: strerror(errno))
            close(fd)
            throw KeylandError("bind \(host):\(port) 失败：\(msg)")
        }
        guard listen(fd, 32) == 0 else {
            let msg = String(cString: strerror(errno))
            close(fd)
            throw KeylandError("listen 失败：\(msg)")
        }
        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in getsockname(fd, sa, &len) }
        }
        return (fd, UInt16(bigEndian: actual.sin_port))
    }

    private static func listenUNIX(_ path: String) throws -> Int32 {
        var probe = sockaddr_un()
        guard path.utf8.count < MemoryLayout.size(ofValue: probe.sun_path) else {
            throw KeylandError("socket 路径太长（>104 B）：\(path)")
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        bindUNIXPath(path, to: &addr)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw KeylandError("socket(AF_UNIX) 失败：\(String(cString: strerror(errno)))") }
        // 上次的残骸：只有确认没人在听才删，别把活着的 agent 的 socket 抢掉
        if FileManager.default.fileExists(atPath: path) {
            if probeUNIX(path) {
                close(fd)
                throw KeylandError("\(path) 上已经有 agent 在听，先停掉它")
            }
            unlink(path)
        }
        let bound = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let msg = String(cString: strerror(errno))
            close(fd)
            throw KeylandError("bind \(path) 失败：\(msg)")
        }
        guard listen(fd, 32) == 0 else {
            let msg = String(cString: strerror(errno))
            close(fd)
            unlink(path)
            throw KeylandError("listen(uds) 失败：\(msg)")
        }
        chmod(path, mode_t(0o600)) // 文件权限就是 UDS 面的凭据
        return fd
    }

    private static func writePortFile(_ path: String, _ port: UInt16) throws {
        try Data(String(port).utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }

    /// 探活：能连上就算有人活着
    public static func probeUNIX(_ path: String) -> Bool {
        guard FileManager.default.fileExists(atPath: path) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        bindUNIXPath(path, to: &addr)
        let r = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        return r == 0
    }

    public static func probeTCP(host: String = "127.0.0.1", port: UInt16, timeoutMs: Int = 300) -> Bool {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var tv = timeval(tv_sec: timeoutMs / 1000, tv_usec: Int32((timeoutMs % 1000) * 1000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let r = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return r == 0
    }
}

/// `sockaddr_un.sun_path` 是个固定长度元组，只能这么塞进去（调用方先检查路径长度）
func bindUNIXPath(_ path: String, to addr: inout sockaddr_un) {
    let cap = MemoryLayout.size(ofValue: addr.sun_path)
    precondition(path.utf8.count + 1 <= cap, "socket 路径太长")
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: cap) { dst in
            _ = memcpy(dst, path, path.utf8.count)
            dst[path.utf8.count] = 0
        }
    }
}

private func writeAll(_ fd: Int32, _ data: Data) {
    var remaining = data[...]
    while !remaining.isEmpty {
        let n = remaining.withUnsafeBytes { raw in
            send(fd, raw.baseAddress!.assumingMemoryBound(to: UInt8.self), raw.count, 0)
        }
        if n <= 0 { return }
        remaining = remaining.dropFirst(n)
    }
}
