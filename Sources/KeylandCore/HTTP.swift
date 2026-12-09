import Foundation

public struct HTTPRequest: Sendable {
    public let method: String
    /// 不含 query 的路径，已百分号解码
    public let path: String
    /// 同名参数取最后一个
    public let query: [String: String]
    /// 键已小写
    public let headers: [String: String]
    public let body: Data

    public func header(_ name: String) -> String? { headers[name.lowercased()] }
    public func queryParam(_ name: String) -> String? { query[name] }

    public func bearerToken() -> String? {
        guard let a = header("authorization") else { return nil }
        let parts = a.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        return String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public struct HTTPResponse: Sendable {
    public let status: Int
    public let headers: [String: String]
    public let body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    public static func json(_ status: Int, _ value: JSONValue) -> HTTPResponse {
        HTTPResponse(status: status,
                     headers: ["Content-Type": "application/json; charset=utf-8"],
                     body: Data(value.serialized()))
    }

    public static func text(_ status: Int, _ message: String) -> HTTPResponse {
        HTTPResponse(status: status, headers: ["Content-Type": "text/plain; charset=utf-8"],
                     body: Data(message.utf8))
    }

    /// Infisical 的客户端只读 `message`（S10 §2.1 实测），但它期望的结构是这个形状，照抄。
    public static func apiError(_ status: Int, _ message: String, code: String? = nil) -> HTTPResponse {
        var obj: [String: JSONValue] = ["statusCode": .int(status), "message": .string(message)]
        if let code { obj["error"] = .string(code) }
        return .json(status, .object(obj))
    }

    public func serialized() -> Data {
        let reason = HTTP.statusReason(status)
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        var sent = headers
        sent["Content-Length"] = String(body.count)
        sent["Connection"] = "close"
        sent["Cache-Control"] = "no-store"
        for (k, v) in sent.sorted(by: { $0.key < $1.key }) { head += "\(k): \(v)\r\n" }
        var out = Data(head.utf8)
        out.append(Data("\r\n".utf8))
        out.append(body)
        return out
    }
}

public enum HTTPError: Error, CustomStringConvertible {
    case malformed(String)
    case tooLarge(String)

    public var description: String {
        switch self {
        case .malformed(let m): return "请求格式不对：\(m)"
        case .tooLarge(let m): return "请求太大：\(m)"
        }
    }
}

/// HTTP/1.1 的一小块：请求行 + 头 + `Content-Length` 体。
/// 不支持 chunked —— 抓包确认官方 CLI 用 `Connection: close` + 定长体（`spikes/s10` §0）。
public enum HTTP {
    public static let headLimit = 32 * 1024
    public static let bodyLimit = 1 << 20

    /// 攒够一个完整请求就返回它和吃掉的字节数；没攒够返回 nil，调用方继续读。
    public static func parse(_ buf: Data) throws -> (request: HTTPRequest, consumed: Int)? {
        guard let headEnd = rangeOfSequence(Data("\r\n\r\n".utf8), in: buf) else {
            if buf.count > headLimit { throw HTTPError.tooLarge("头部超过 \(headLimit) B") }
            return nil
        }
        guard headEnd.lowerBound <= HTTP.headLimit else {
            throw HTTPError.tooLarge("头部超过 \(HTTP.headLimit) B")
        }
        let headData = buf.subdata(in: 0..<headEnd.lowerBound)
        guard let headText = String(data: headData, encoding: .utf8) else {
            throw HTTPError.malformed("请求行/头不是 UTF-8")
        }
        let lines = headText.components(separatedBy: "\r\n")
        guard lines.count >= 1 else { throw HTTPError.malformed("空请求") }
        let requestLine = lines[0].split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard requestLine.count == 3 else { throw HTTPError.malformed("请求行得是 `METHOD path HTTP/x.y`：\(lines[0])") }
        let method = String(requestLine[0]).uppercased()
        guard method.allSatisfy({ $0.isLetter }) else { throw HTTPError.malformed("方法名不合法") }
        let target = String(requestLine[1])
        guard target.hasPrefix("/") else { throw HTTPError.malformed("请求目标得是绝对路径（我们不做代理 CONNECT）") }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            guard let colon = line.firstIndex(of: ":") else { throw HTTPError.malformed("头行缺冒号：\(line)") }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { throw HTTPError.malformed("空头名") }
            headers[name] = value // 重复头：后写覆盖，够用且不留歧义
        }

        let bodyStart = headEnd.upperBound
        let declared = headers["content-length"].flatMap { Int($0) } ?? 0
        guard declared >= 0 else { throw HTTPError.malformed("Content-Length 为负") }
        if declared > bodyLimit { throw HTTPError.tooLarge("body \(declared) B > \(bodyLimit) B") }
        let available = buf.count - bodyStart
        guard available >= declared else { return nil }
        let body = buf.subdata(in: bodyStart..<(bodyStart + declared))

        let (rawPath, rawQuery) = target.splitQuery()
        guard let path = percentDecode(rawPath) else { throw HTTPError.malformed("路径百分号编码不合法：\(rawPath)") }
        var query: [String: String] = [:]
        if let rawQuery {
            for pair in rawQuery.split(separator: "&", omittingEmptySubsequences: true) {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let key = String(kv[0])
                let value = kv.count > 1 ? String(kv[1]) : ""
                guard let k = percentDecode(key) else { throw HTTPError.malformed("query 键编码不合法") }
                guard let v = percentDecode(value) else { throw HTTPError.malformed("query 值编码不合法") }
                query[k] = v
            }
        }
        return (HTTPRequest(method: method, path: path, query: query, headers: headers, body: body),
                consumed: bodyStart + declared)
    }

    /// 大小写不敏感取头（外部已把键小写，这里给方便用）
    public static func header(_ req: HTTPRequest, _ name: String) -> String? { req.header(name) }

    static func statusReason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 201: return "Created"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "Unknown"
        }
    }
}

private extension String {
    func splitQuery() -> (String, String?) {
        guard let q = firstIndex(of: "?") else { return (self, nil) }
        return (String(prefix(upTo: q)), String(suffix(from: index(after: q))))
    }
}

/// 找子序列（memmem 的 Swift 版；小 buffer，线性扫描够快）
private func rangeOfSequence(_ needle: Data, in haystack: Data) -> Range<Data.Index>? {
    guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
    return haystack.range(of: needle)
}

func percentDecode(_ s: String) -> String? {
    if !s.contains("%") { return s }
    var bytes: [UInt8] = []
    var it = s.utf8.makeIterator()
    while let b = it.next() {
        if b == UInt8(ascii: "%") {
            guard let h1 = it.next(), let h2 = it.next(),
                  let hi = hexDigit(h1), let lo = hexDigit(h2) else { return nil }
            bytes.append(hi << 4 | lo)
        } else {
            bytes.append(b)
        }
    }
    return String(decoding: bytes, as: UTF8.self)
}

func hexDigit(_ b: UInt8) -> UInt8? {
    switch b {
    case UInt8(ascii: "0")...UInt8(ascii: "9"): return b - UInt8(ascii: "0")
    case UInt8(ascii: "a")...UInt8(ascii: "f"): return b - UInt8(ascii: "a") + 10
    case UInt8(ascii: "A")...UInt8(ascii: "F"): return b - UInt8(ascii: "A") + 10
    default: return nil
    }
}
