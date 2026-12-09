import Darwin
import Foundation

/// CLI 侧走 `agent.sock` 发一个 HTTP 请求（自家面免 bearer，文件权限就是凭据）。
///
/// 只写"发一个、读完就关"这一种用法：请求带 `Connection: close`，响应读到 EOF 为止，
/// 所以不用管 chunked/keep-alive。为的是 `keyland unlock` 这类命令能把口令递给**正在跑的**
/// agent（agent 才有 KEK 与内存里的签名材料），而不是自己再开一次库。
public enum UDSClient {
    public struct Reply: Sendable {
        public let status: Int
        public let body: Data

        public var message: String {
            guard let v = try? JSON.parse(body) else { return String(decoding: body, as: UTF8.self) }
            return v["message"]?.stringValue ?? String(decoding: body, as: UTF8.self)
        }
    }

    public static func request(socketPath: String, method: String, path: String,
                               body: Data? = nil, timeoutMs: Int = 5000) throws -> Reply {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw KeylandError("socket(AF_UNIX) 失败：\(String(cString: strerror(errno)))") }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        guard socketPath.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            throw KeylandError("socket 路径太长（>104 B）：\(socketPath)")
        }
        bindUNIXPath(socketPath, to: &addr)
        let r = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard r == 0 else {
            throw KeylandError("连不上 \(socketPath)：\(String(cString: strerror(errno)))（agent 没在跑？）")
        }
        var tv = timeval(tv_sec: timeoutMs / 1000, tv_usec: Int32(timeoutMs % 1000) * 1000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var head = "\(method) \(path) HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n"
        if let body {
            head += "Content-Type: application/json\r\nContent-Length: \(body.count)\r\n"
        }
        head += "\r\n"
        var out = Data(head.utf8)
        if let body { out.append(body) }
        var written = 0
        while written < out.count {
            let n = out.withUnsafeBytes { p in send(fd, p.baseAddress!.advanced(by: written), out.count - written, 0) }
            if n <= 0 { throw KeylandError("发送失败：\(String(cString: strerror(errno)))") }
            written += n
        }
        var buf = Data()
        while true {
            var chunk = [UInt8](repeating: 0, count: 8 * 1024)
            let n = recv(fd, &chunk, chunk.count, 0)
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                // 超时也当"对端不再说话"：上面的响应头里已经带完整 body 了
                break
            }
            buf.append(contentsOf: chunk[0..<n])
            if buf.count > HTTP.headLimit + HTTP.bodyLimit { throw KeylandError("响应太大") }
        }
        return try parse(buf)
    }

    /// 状态行 + 空行之后的全部字节（配合 `Connection: close` 读满）。
    static func parse(_ buf: Data) throws -> Reply {
        guard let sep = range(of: Data("\r\n\r\n".utf8), in: buf) else {
            throw KeylandError("响应不完整（没看到空行）：\(String(decoding: buf.prefix(120), as: UTF8.self))")
        }
        let head = String(decoding: buf.subdata(in: buf.startIndex..<sep.lowerBound), as: UTF8.self)
        guard let statusLine = head.split(separator: "\r\n").first,
              let code = statusLine.split(separator: " ").dropFirst().first, let status = Int(code) else {
            throw KeylandError("响应状态行看不懂：\(head.prefix(80))")
        }
        return Reply(status: status, body: buf.subdata(in: sep.upperBound..<buf.endIndex))
    }

    private static func range(of needle: Data, in hay: Data) -> Range<Data.Index>? {
        let n = [UInt8](needle)
        let h = [UInt8](hay)
        guard h.count >= n.count else { return nil }
        var i = 0
        while i + n.count <= h.count {
            if Array(h[i..<(i + n.count)]) == n {
                return (hay.startIndex + i)..<(hay.startIndex + i + n.count)
            }
            i += 1
        }
        return nil
    }
}
