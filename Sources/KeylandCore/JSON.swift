import Foundation

/// 够用的 JSON 值。不引第三方包：这里只要"能把响应写出去 + 能把小请求体读进来"。
public enum JSONValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var intValue: Int? {
        if case .int(let i) = self { return i }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    public subscript(key: String) -> JSONValue? { objectValue?[key] }

    public func serialized(pretty: Bool = false) -> [UInt8] {
        var out: [UInt8] = []
        write(into: &out, indent: pretty ? 0 : nil)
        if pretty { out.append(UInt8(ascii: "\n")) }
        return out
    }

    private func write(into out: inout [UInt8], indent: Int?) {
        let nl: [UInt8] = indent == nil ? [] : [UInt8(ascii: "\n")]
        let pad: [UInt8] = indent.map { i in Array(repeating: UInt8(ascii: " "), count: i * 2) } ?? []
        let padInner: [UInt8] = indent.map { i in Array(repeating: UInt8(ascii: " "), count: (i + 1) * 2) } ?? []
        switch self {
        case .null: out.append(contentsOf: Array("null".utf8))
        case .bool(let b): out.append(contentsOf: Array((b ? "true" : "false").utf8))
        case .int(let i): out.append(contentsOf: Array(String(i).utf8))
        case .double(let d): out.append(contentsOf: Array(String(d).utf8))
        case .string(let s): JSON.appendString(s, into: &out)
        case .array(let a):
            if a.isEmpty { out.append(contentsOf: Array("[]".utf8)); return }
            out.append(UInt8(ascii: "["))
            for (n, e) in a.enumerated() {
                if n > 0 { out.append(UInt8(ascii: ",")) }
                out.append(contentsOf: nl); out.append(contentsOf: padInner)
                e.write(into: &out, indent: indent.map { $0 + 1 })
            }
            out.append(contentsOf: nl); out.append(contentsOf: pad); out.append(UInt8(ascii: "]"))
        case .object(let o):
            if o.isEmpty { out.append(contentsOf: Array("{}".utf8)); return }
            out.append(UInt8(ascii: "{"))
            for (n, kv) in o.sorted(by: { $0.key < $1.key }).enumerated() {
                if n > 0 { out.append(UInt8(ascii: ",")) }
                out.append(contentsOf: nl); out.append(contentsOf: padInner)
                JSON.appendString(kv.key, into: &out)
                out.append(contentsOf: Array(": ".utf8))
                kv.value.write(into: &out, indent: indent.map { $0 + 1 })
            }
            out.append(contentsOf: nl); out.append(contentsOf: pad); out.append(UInt8(ascii: "}"))
        }
    }
}

/// UTF-32 标量 → UTF-8 字节；非法标量（孤立代理）替换成 `?`，不崩。
func appendUTF8Scalar(_ scalar: UInt32, _ out: inout [UInt8]) {
    guard let u = Unicode.Scalar(scalar) else {
        out.append(UInt8(ascii: "?"))
        return
    }
    out.append(contentsOf: Array(String(u).utf8))
}

public enum JSON {
    public enum ParseError: Error, CustomStringConvertible {
        case truncated, badSyntax(String)
        public var description: String {
            switch self {
            case .truncated: return "JSON 不完整"
            case .badSyntax(let m): return "JSON 语法错误：\(m)"
            }
        }
    }

    public static func parse(_ data: Data) throws -> JSONValue {
        var p = Parser([UInt8](data))
        p.skipSpace()
        let v = try p.value()
        p.skipSpace()
        guard p.pos == p.bytes.count else { throw ParseError.badSyntax("尾部有多余内容") }
        return v
    }

    public static func parse(_ text: String) throws -> JSONValue { try parse(Data(text.utf8)) }

    static func appendString(_ s: String, into out: inout [UInt8]) {
        out.append(UInt8(ascii: "\""))
        for u in s.unicodeScalars {
            switch u {
            case "\"": out.append(contentsOf: Array("\\\"".utf8))
            case "\\": out.append(contentsOf: Array("\\\\".utf8))
            case "\n": out.append(contentsOf: Array("\\n".utf8))
            case "\r": out.append(contentsOf: Array("\\r".utf8))
            case "\t": out.append(contentsOf: Array("\\t".utf8))
            default:
                if u.value < 0x20 {
                    out.append(contentsOf: Array(String(format: "\\u%04x", u.value).utf8))
                } else {
                    out.append(contentsOf: Array(String(u).utf8))
                }
            }
        }
        out.append(UInt8(ascii: "\""))
    }

    private struct Parser {
        let bytes: [UInt8]
        var pos = 0

        init(_ b: [UInt8]) { bytes = b }

        mutating func skipSpace() {
            while pos < bytes.count, [UInt8(ascii: " "), 0x09, 0x0a, 0x0d].contains(bytes[pos]) { pos += 1 }
        }

        mutating func value() throws -> JSONValue {
            skipSpace()
            guard pos < bytes.count else { throw ParseError.truncated }
            switch bytes[pos] {
            case UInt8(ascii: "{"): return try object()
            case UInt8(ascii: "["): return try array()
            case UInt8(ascii: "\""): return .string(try string())
            case UInt8(ascii: "t"): try lit("true"); return .bool(true)
            case UInt8(ascii: "f"): try lit("false"); return .bool(false)
            case UInt8(ascii: "n"): try lit("null"); return .null
            default: return try number()
            }
        }

        mutating func lit(_ s: String) throws {
            for b in s.utf8 {
                guard pos < bytes.count, bytes[pos] == b else { throw ParseError.badSyntax("期望 \(s)") }
                pos += 1
            }
        }

        mutating func object() throws -> JSONValue {
            pos += 1 // {
            var obj: [String: JSONValue] = [:]
            skipSpace()
            if pos < bytes.count, bytes[pos] == UInt8(ascii: "}") { pos += 1; return .object(obj) }
            while true {
                skipSpace()
                guard pos < bytes.count, bytes[pos] == UInt8(ascii: "\"") else {
                    throw ParseError.badSyntax("键得是字符串")
                }
                let key = try string()
                skipSpace()
                guard pos < bytes.count, bytes[pos] == UInt8(ascii: ":") else {
                    throw ParseError.badSyntax("键后面缺冒号")
                }
                pos += 1
                obj[key] = try value()
                skipSpace()
                guard pos < bytes.count else { throw ParseError.truncated }
                if bytes[pos] == UInt8(ascii: ",") { pos += 1; continue }
                if bytes[pos] == UInt8(ascii: "}") { pos += 1; return .object(obj) }
                throw ParseError.badSyntax("对象里该是 , 或 }")
            }
        }

        mutating func array() throws -> JSONValue {
            pos += 1 // [
            var arr: [JSONValue] = []
            skipSpace()
            if pos < bytes.count, bytes[pos] == UInt8(ascii: "]") { pos += 1; return .array(arr) }
            while true {
                arr.append(try value())
                skipSpace()
                guard pos < bytes.count else { throw ParseError.truncated }
                if bytes[pos] == UInt8(ascii: ",") { pos += 1; continue }
                if bytes[pos] == UInt8(ascii: "]") { pos += 1; return .array(arr) }
                throw ParseError.badSyntax("数组里该是 , 或 ]")
            }
        }

        mutating func string() throws -> String {
            pos += 1 // "
            var utf: [UInt8] = []
            while true {
                guard pos < bytes.count else { throw ParseError.truncated }
                let b = bytes[pos]
                pos += 1
                switch b {
                case UInt8(ascii: "\""): return String(decoding: utf, as: UTF8.self)
                case UInt8(ascii: "\\"):
                    guard pos < bytes.count else { throw ParseError.truncated }
                    let e = bytes[pos]; pos += 1
                    switch e {
                    case UInt8(ascii: "\""): utf.append(UInt8(ascii: "\""))
                    case UInt8(ascii: "\\"): utf.append(UInt8(ascii: "\\"))
                    case UInt8(ascii: "/"): utf.append(UInt8(ascii: "/"))
                    case UInt8(ascii: "b"): utf.append(0x08)
                    case UInt8(ascii: "f"): utf.append(0x0c)
                    case UInt8(ascii: "n"): utf.append(UInt8(ascii: "\n"))
                    case UInt8(ascii: "r"): utf.append(UInt8(ascii: "\r"))
                    case UInt8(ascii: "t"): utf.append(UInt8(ascii: "\t"))
                    case UInt8(ascii: "u"):
                        let cp = try hex4()
                        if cp >= 0xD800, cp <= 0xDBFF, pos + 1 < bytes.count,
                           bytes[pos] == UInt8(ascii: "\\"), bytes[pos + 1] == UInt8(ascii: "u") {
                            let save = pos
                            pos += 2
                            let lo = try hex4()
                            if lo >= 0xDC00, lo <= 0xDFFF {
                                appendUTF8Scalar((UInt32(cp - 0xD800) << 10) + UInt32(lo - 0xDC00) + 0x10000, &utf)
                            } else {
                                pos = save
                                appendUTF8Scalar(UInt32(cp), &utf)
                            }
                        } else {
                            appendUTF8Scalar(UInt32(cp), &utf)
                        }
                    default: throw ParseError.badSyntax("不认识的转义 \\\(Character(UnicodeScalar(e)))")
                    }
                default:
                    if b < 0x20 { throw ParseError.badSyntax("字符串里有裸控制字符") }
                    utf.append(b)
                }
            }
        }

        mutating func hex4() throws -> Int {
            guard pos + 4 <= bytes.count else { throw ParseError.truncated }
            var v = 0
            for _ in 0..<4 {
                let b = bytes[pos]; pos += 1
                guard let d = hexDigit(b) else { throw ParseError.badSyntax("\\u 后面不是十六进制") }
                v = v << 4 | Int(d)
            }
            return v
        }

        mutating func number() throws -> JSONValue {
            let start = pos
            var isDouble = false
            while pos < bytes.count {
                let b = bytes[pos]
                if (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(b) { pos += 1; continue }
                if b == UInt8(ascii: "-") || b == UInt8(ascii: "+") { pos += 1; continue }
                if b == UInt8(ascii: ".") || b == UInt8(ascii: "e") || b == UInt8(ascii: "E") {
                    isDouble = true; pos += 1; continue
                }
                break
            }
            guard pos > start, let text = String(bytes: bytes[start..<pos], encoding: .ascii) else {
                throw ParseError.badSyntax("数字读不出来")
            }
            if !isDouble, let i = Int(text) { return .int(i) }
            guard let d = Double(text) else { throw ParseError.badSyntax("数字不合法：\(text)") }
            return isDouble ? .double(d) : .int(Int(d))
        }
    }
}
