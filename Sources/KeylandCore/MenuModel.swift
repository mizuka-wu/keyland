import Foundation

/// 到期状态。**UI 和定期 job 共用这一处判定**（DESIGN §6.2）：两边各写一份的话，
/// 菜单里显示"还剩 3 天"、通知里却说别的，是最难查的那种不一致。
public enum ExpiryState: String, Sendable, Equatable {
    case none      // 没设 expiresAt
    case ok        // 设了，但还早
    case dueSoon   // 窗口内（默认 7 天）
    case expired   // 已经过期
}

public enum Expiry {
    /// "快到期"的窗口。UI 与 M4 定期 job 用同一个常量。
    public static let soonSeconds = 7 * 24 * 3600

    public static func state(_ expiresAt: Int?, now: Int, window: Int = soonSeconds) -> ExpiryState {
        guard let exp = expiresAt else { return .none }
        if exp <= now { return .expired }
        if exp - now <= window { return .dueSoon }
        return .ok
    }

    /// 相对时间一行，给菜单当副标题。刻意不用 `DateFormatter` 的相对格式：那套跟 locale
    /// 走、单测钉不住；`ui dump` 的输出要能直接 diff。
    public static func describe(_ expiresAt: Int?, now: Int, window: Int = soonSeconds) -> String {
        switch state(expiresAt, now: now, window: window) {
        case .none: return "不过期"
        case .ok:   return "有效期到 \(absolute(expiresAt!))"
        case .dueSoon: return "还剩 \(human(expiresAt! - now))"
        case .expired: return "已过期 \(human(now - expiresAt!))"
        }
    }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    private static func absolute(_ ts: Int) -> String {
        formatter.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
    }

    /// 秒 → "41 分钟" / "3 天"。超过一天就走 `.ok` 分支报绝对时间了，所以到"天"就够。
    private static func human(_ seconds: Int) -> String {
        if seconds < 60 { return "\(max(seconds, 0)) 秒" }
        if seconds < 3600 { return "\(seconds / 60) 分钟" }
        if seconds < 86400 { return "\(seconds / 3600) 小时" }
        return "\(seconds / 86400) 天"
    }
}

/// 菜单里的一行。只带能显示的字段：列表全程不解密（`bytes` = 密文长度减 16 B tag）。
public struct MenuRow: Sendable, Equatable {
    public let id: String
    public let projectSlug: String
    public let kind: ItemKind
    public let name: String
    public let environment: String
    public let hint: String?
    public let bytes: Int
    public let expiresAt: Int?
    public let expiry: ExpiryState
    /// kind=ssh_key 才有值：现在能不能签（有口令且未解锁就是 false）。别的 kind 是 nil，
    /// 免得渲染层把"没有这个信息"当成"这条不能用"。
    public let sshUsable: Bool?
    public let sshReason: String?

    public init(id: String, projectSlug: String, kind: ItemKind, name: String, environment: String,
                hint: String?, bytes: Int, expiresAt: Int?, expiry: ExpiryState,
                sshUsable: Bool?, sshReason: String?) {
        self.id = id
        self.projectSlug = projectSlug
        self.kind = kind
        self.name = name
        self.environment = environment
        self.hint = hint
        self.bytes = bytes
        self.expiresAt = expiresAt
        self.expiry = expiry
        self.sshUsable = sshUsable
        self.sshReason = sshReason
    }

    public func json(now: Int) -> JSONValue {
        var o: [String: JSONValue] = [
            "id": .string(id),
            "project": .string(projectSlug),
            "kind": .string(kind.rawValue),
            "name": .string(name),
            "environment": .string(environment),
            "bytes": .int(bytes),
            "expiry": .string(expiry.rawValue),
            "expiryText": .string(Expiry.describe(expiresAt, now: now)),
        ]
        if let h = hint { o["hint"] = .string(h) }
        if let e = expiresAt { o["expiresAt"] = .int(e) }
        if let u = sshUsable { o["sshUsable"] = .bool(u) }
        if let r = sshReason { o["sshReason"] = .string(r) }
        return .object(o)
    }

    /// 一行给人看的文本（`ui dump` 的默认输出）。
    public func text(now: Int) -> String {
        var s = "\(kind.rawValue) \(name) [\(environment)] \(bytes)B"
        if let h = hint, !h.isEmpty { s += " · \(h)" }
        switch expiry {
        case .dueSoon, .expired: s += " · \(Expiry.describe(expiresAt, now: now))"
        default: break
        }
        if sshUsable == false { s += " · 不能签：\(sshReason ?? "未知原因")" }
        return s
    }
}

public struct MenuGroup: Sendable, Equatable {
    public let projectSlug: String
    public let projectName: String
    public let rows: [MenuRow]

    public init(projectSlug: String, projectName: String, rows: [MenuRow]) {
        self.projectSlug = projectSlug
        self.projectName = projectName
        self.rows = rows
    }

    public func json(now: Int) -> JSONValue {
        .object([
            "projectSlug": .string(projectSlug),
            "projectName": .string(projectName),
            "rows": .array(rows.map { $0.json(now: now) }),
        ])
    }
}

/// 菜单栏要显示的全部内容。纯函数产物、不 import AppKit ⇒ `keyland ui dump` 能在没 GUI 的
/// CI 里验收"列表 / 搜索 / 到期"三件事（§6.2、§11 M4）。渲染层只是把它摆成 `NSMenu`。
public struct MenuModel: Sendable, Equatable {
    public let generatedAt: Int
    public let query: String?
    public let groups: [MenuGroup]
    /// 库里条目总数（不受 `query` 影响），菜单底部"5 / 42 条"用
    public let totalItems: Int
    /// 命中 `query` 的行数
    public let matchedItems: Int
    /// 过期/将到期，按时间升序；菜单顶部单独一块
    public let expiring: [MenuRow]
    /// ssh 身份总数 / 其中不能签的（缺口令未解锁、或只有 rsa-ecdsa 这类不支持的类型）
    public let sshTotal: Int
    public let sshLocked: Int

    public init(generatedAt: Int, query: String?, groups: [MenuGroup], totalItems: Int,
                matchedItems: Int, expiring: [MenuRow], sshTotal: Int, sshLocked: Int) {
        self.generatedAt = generatedAt
        self.query = query
        self.groups = groups
        self.totalItems = totalItems
        self.matchedItems = matchedItems
        self.expiring = expiring
        self.sshTotal = sshTotal
        self.sshLocked = sshLocked
    }

    /// `now` 传进来才能测；`keyring` 传 nil 就不问 ssh 状态（CI 里没有常驻 agent，
    /// 或用户只想看库里的东西）。
    public static func build(vault: Vault, keyring: (any SSHAgentKeyring)? = nil, now: Int = Util.now(),
                             query: String? = nil, window: Int = Expiry.soonSeconds) throws -> MenuModel {
        let nameBySlug = Dictionary(uniqueKeysWithValues: try vault.allProjects().map { ($0.slug, $0.name) })
        let items = try vault.items()

        // ssh 状态按 (project, environment, name) 索引；这三元组正是条目的唯一键
        var sshByKey: [String: (usable: Bool, reason: String?)] = [:]
        var sshTotal = 0, sshLocked = 0
        if let kr = keyring {
            for st in try kr.status() {
                sshTotal += 1
                sshByKey["\(st.project)\u{1}\(st.environment)\u{1}\(st.name)"] = (st.usable, st.reason)
                if !st.usable { sshLocked += 1 }
            }
        }

        let terms = (query ?? "").lowercased()
            .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
            .map(String.init)

        var rows: [MenuRow] = []
        rows.reserveCapacity(items.count)
        for it in items {
            if !terms.isEmpty {
                // 命中范围带上项目（slug 与显示名）：用户记的是项目名，不是 slug
                let hay = [it.name, it.environment, it.projectSlug, nameBySlug[it.projectSlug] ?? "",
                           it.publicHint ?? "", it.kind.rawValue]
                    .joined(separator: "\u{1}").lowercased()
                if !terms.allSatisfy({ hay.contains($0) }) { continue }
            }
            let ssh = it.kind == .sshKey
                ? sshByKey["\(it.projectSlug)\u{1}\(it.environment)\u{1}\(it.name)"] : nil
            rows.append(MenuRow(id: it.id, projectSlug: it.projectSlug, kind: it.kind, name: it.name,
                                environment: it.environment, hint: it.publicHint, bytes: it.valueByteCount,
                                expiresAt: it.expiresAt,
                                expiry: Expiry.state(it.expiresAt, now: now, window: window),
                                sshUsable: ssh?.usable, sshReason: ssh?.reason))
        }
        rows.sort { ($0.name.lowercased(), $0.environment, $0.kind.rawValue)
                  < ($1.name.lowercased(), $1.environment, $1.kind.rawValue) }

        var bySlug: [String: [MenuRow]] = [:]
        for r in rows { bySlug[r.projectSlug, default: []].append(r) }
        let groups = bySlug.keys.sorted().map { slug in
            MenuGroup(projectSlug: slug, projectName: nameBySlug[slug] ?? slug, rows: bySlug[slug]!)
        }
        let expiring = rows
            .filter { $0.expiry == .dueSoon || $0.expiry == .expired }
            .sorted { ($0.expiresAt ?? 0, $0.name) < ($1.expiresAt ?? 0, $1.name) }

        return MenuModel(generatedAt: now, query: (query?.isEmpty ?? true) ? nil : query,
                         groups: groups, totalItems: items.count, matchedItems: rows.count,
                         expiring: expiring, sshTotal: sshTotal, sshLocked: sshLocked)
    }

    public var json: JSONValue {
        .object([
            "generatedAt": .int(generatedAt),
            "query": query.map { JSONValue.string($0) } ?? .null,
            "totalItems": .int(totalItems),
            "matchedItems": .int(matchedItems),
            "sshTotal": .int(sshTotal),
            "sshLocked": .int(sshLocked),
            "expiring": .array(expiring.map { $0.json(now: generatedAt) }),
            "groups": .array(groups.map { $0.json(now: generatedAt) }),
        ])
    }

    /// 给人看的树；`keyland ui dump` 默认打这个，`--json` 才打 `json`。
    public var text: String {
        var lines: [String] = [
            "条目 \(matchedItems)/\(totalItems)　ssh 身份 \(sshTotal)（不能签 \(sshLocked)）　查询：\(query ?? "无")",
        ]
        if !expiring.isEmpty {
            lines.append("将到期 / 已过期")
            for r in expiring { lines.append("  \(r.text(now: generatedAt))") }
        }
        for g in groups {
            lines.append("\(g.projectName)（\(g.projectSlug)）· \(g.rows.count) 条")
            for r in g.rows { lines.append("  \(r.text(now: generatedAt))") }
        }
        if groups.isEmpty { lines.append("（没有匹配的条目）") }
        return lines.joined(separator: "\n")
    }
}
