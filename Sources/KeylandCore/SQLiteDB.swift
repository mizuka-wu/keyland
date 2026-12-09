import CSQLite
import Foundation

struct SQLiteError: Error, CustomStringConvertible {
    let code: Int32
    let message: String
    var description: String { "sqlite \(code): \(message)" }
}

enum Bind {
    case null
    case int(Int)
    case int64(Int64)
    case text(String)
    case blob(Data)
}

enum Col: Equatable {
    case null
    case int(Int64)
    case real(Double)
    case text(String)
    case blob(Data)

    var int64: Int64? { if case .int(let v) = self { return v }; return nil }
    var int: Int? { int64.map { Int($0) } }
    var text: String? { if case .text(let v) = self { return v }; return nil }
    var blob: Data? { if case .blob(let v) = self { return v }; return nil }
}

struct Row {
    let names: [String]
    let values: [Col]

    func col(_ name: String) -> Col? {
        guard let i = names.firstIndex(of: name) else { return nil }
        return values[i]
    }

    func text(_ name: String) -> String? { col(name)?.text }
    func int(_ name: String) -> Int? { col(name)?.int }
    func int64(_ name: String) -> Int64? { col(name)?.int64 }
    func blob(_ name: String) -> Data? { col(name)?.blob }
    func isNull(_ name: String) -> Bool { col(name) == nil || col(name) == .null }
}

/// 极薄的 sqlite3 封装：只做我们需要的东西，线程外不加锁（单进程串行用）。
final class DB {
    private let handle: OpaquePointer

    init(path: String) throws {
        var raw: OpaquePointer?
        let rc: Int32 = path.withCString { cPath in
            sqlite3_open_v2(cPath, &raw, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        }
        guard rc == SQLITE_OK, let raw else {
            let msg = raw.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开 \(path)"
            if let raw { sqlite3_close_v2(raw) }
            throw SQLiteError(code: rc, message: msg)
        }
        handle = raw
        for pragma in [
            "PRAGMA journal_mode=WAL;",
            "PRAGMA synchronous=NORMAL;",
            "PRAGMA foreign_keys=ON;",
            "PRAGMA trusted_schema=OFF;",
            "PRAGMA busy_timeout=5000;",
        ] {
            try exec(pragma)
        }
    }

    deinit { sqlite3_close_v2(handle) }

    func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &err)
        guard rc == SQLITE_OK else {
            let msg = err.map { String(cString: $0) } ?? "code \(rc)"
            sqlite3_free(err)
            throw SQLiteError(code: rc, message: msg)
        }
        sqlite3_free(err)
    }

    var lastRowid: Int64 { sqlite3_last_insert_rowid(handle) }
    var changes: Int { Int(sqlite3_changes(handle)) }
    var userVersion: Int {
        get throws { try rows("PRAGMA user_version").first?.values.first?.int ?? 0 }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw SQLiteError(code: rc, message: String(cString: sqlite3_errmsg(handle)))
        }
        return stmt
    }

    private func bind(_ stmt: OpaquePointer, _ args: [Bind]) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, arg) in args.enumerated() {
            let i = Int32(offset + 1)
            let rc: Int32
            switch arg {
            case .null:
                rc = sqlite3_bind_null(stmt, i)
            case .int(let v):
                rc = sqlite3_bind_int64(stmt, i, Int64(v))
            case .int64(let v):
                rc = sqlite3_bind_int64(stmt, i, v)
            case .text(let v):
                rc = v.withCString { sqlite3_bind_text(stmt, i, $0, -1, transient) }
            case .blob(let v):
                rc = v.withUnsafeBytes { buf in
                    sqlite3_bind_blob(stmt, i, buf.baseAddress, Int32(v.count), transient)
                }
            }
            guard rc == SQLITE_OK else {
                throw SQLiteError(code: rc, message: "绑定第 \(i) 个参数失败")
            }
        }
    }

    private func column(_ stmt: OpaquePointer, _ i: Int32) -> Col {
        switch sqlite3_column_type(stmt, i) {
        case SQLITE_INTEGER: return .int(sqlite3_column_int64(stmt, i))
        case SQLITE_FLOAT: return .real(sqlite3_column_double(stmt, i))
        case SQLITE_BLOB:
            let n = Int(sqlite3_column_bytes(stmt, i))
            guard n > 0, let p = sqlite3_column_blob(stmt, i) else { return .blob(Data()) }
            return .blob(Data(bytes: p, count: n))
        case SQLITE_NULL:
            return .null
        default:
            guard let p = sqlite3_column_text(stmt, i) else { return .null }
            let n = Int(sqlite3_column_bytes(stmt, i))
            return .text(String(decoding: Data(bytes: p, count: n), as: UTF8.self))
        }
    }

    func run(_ sql: String, _ args: [Bind] = []) throws {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, args)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw SQLiteError(code: rc, message: String(cString: sqlite3_errmsg(handle)))
        }
    }

    func rows(_ sql: String, _ args: [Bind] = []) throws -> [Row] {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, args)
        let n = sqlite3_column_count(stmt)
        var names: [String] = []
        names.reserveCapacity(Int(n))
        for i in 0..<n {
            names.append(String(cString: sqlite3_column_name(stmt, i)))
        }
        var out: [Row] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                var vals: [Col] = []
                vals.reserveCapacity(Int(n))
                for i in 0..<n { vals.append(column(stmt, i)) }
                out.append(Row(names: names, values: vals))
                continue
            }
            guard rc == SQLITE_DONE else {
                throw SQLiteError(code: rc, message: String(cString: sqlite3_errmsg(handle)))
            }
            break
        }
        return out
    }

    func first(_ sql: String, _ args: [Bind] = []) throws -> Row? { try rows(sql, args).first }
}
