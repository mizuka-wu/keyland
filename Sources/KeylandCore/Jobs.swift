import Foundation

// 定期 job（DESIGN §2）：没有队列、没有分布式锁 —— 就一张 `job` 表加一个 tick。
// 抢占靠 `UPDATE ... WHERE id=? AND status='pending'` 的受影响行数：同一台机器上
// `serve`、`ui run`、手跑的 `keyland jobs run` 都可能同时醒着，谁把行改成 running
// 谁就赢，输的那个跳过这一轮。SQLite 的行锁够用，不需要 advisory lock。

// MARK: - 种类与状态

public enum JobKind: String, Sendable, CaseIterable {
    /// 到期健康检测。跑完 6 小时醒一次：到期提醒不是"到 7 天整那一秒"的精确事，
    /// 但也不能一天一次都错过 —— 提醒本身在 7 天/1 天/已过期三档上各发一次。
    case expiryScan = "expiry-scan"
    /// 备份保留数清理（DESIGN §8：本地 14 份、iCloud 7 份）。一周一次足够，
    /// 一天一次纯属白跑：本地那 14 份的量本来就删不出几份。
    case backupPrune = "backup-prune"

    public var every: Int {
        switch self {
        case .expiryScan: return 6 * 3600
        case .backupPrune: return 7 * 24 * 3600
        }
    }

    /// 人话名字，`jobs` 列表与日志都用它。
    public var label: String {
        switch self {
        case .expiryScan: return "到期扫描"
        case .backupPrune: return "备份清理"
        }
    }
}

public enum JobStatus: String, Sendable {
    case pending = "pending"
    case running = "running"
    case failed = "failed"     // 只是"上一次失败了"，行还在表里，到点照跑
}

public struct Job: Sendable, Equatable {
    public let id: Int
    /// 表里的原值。以后版本加了新 kind，老二进制读到不能直接崩，所以留原文。
    public let kindRaw: String
    public let runAt: Int
    public let status: JobStatus
    public let attempts: Int
    public let lastError: String?

    public var kind: JobKind? { JobKind(rawValue: kindRaw) }
}

// MARK: - 备份保留数（CLI 的默认值和 job 用的是同一对常量）

public enum BackupRetention {
    public static let local = 14
    public static let cloud = 7
}

// MARK: - job 表读写

extension Vault {
    /// 表里所有 job，按该跑的先后排。
    public func allJobs() throws -> [Job] {
        try db.rows("SELECT id, kind, run_at, status, attempts, last_error FROM job ORDER BY run_at, id")
            .map { row in
                Job(id: row.int("id") ?? 0,
                    kindRaw: row.text("kind") ?? "",
                    runAt: row.int("run_at") ?? 0,
                    status: JobStatus(rawValue: row.text("status") ?? "") ?? .pending,
                    attempts: row.int("attempts") ?? 0,
                    lastError: row.text("last_error"))
            }
    }

    /// 每个种类保证表里有一行 pending；已有的不动它的 `run_at`（否则每次启动都把
    /// 下一次提前的时间拨回当下，定期就变成"每次开机都跑一遍"）。
    /// 返回新插了几条。
    @discardableResult
    public func ensureJobs(now: Int = Util.now()) throws -> Int {
        var inserted = 0
        for kind in JobKind.allCases {
            let has = try db.first("SELECT 1 AS x FROM job WHERE kind = ? AND status IN ('pending','running')",
                                   [.text(kind.rawValue)]) != nil
            guard !has else { continue }
            try db.run("INSERT INTO job(kind, payload, run_at, status, attempts, created_at) VALUES(?, NULL, ?, 'pending', 0, ?)",
                       [.text(kind.rawValue), .int(now), .int(now)])
            inserted += 1
        }
        return inserted
    }

    /// 抢下一个到点的 job。返回 nil = 没到点的，或者这一行被别人先抢走了。
    func claimJob(now: Int) throws -> Job? {
        guard let row = try db.first(
            "SELECT id FROM job WHERE status = 'pending' AND run_at <= ? ORDER BY run_at, id LIMIT 1",
            [.int(now)]) else { return nil }
        let id = row.int("id") ?? 0
        try db.run("UPDATE job SET status = 'running', attempts = attempts + 1 WHERE id = ? AND status = 'pending'",
                   [.int(id)])
        guard db.changes == 1 else { return nil }
        guard let fresh = try db.first(
            "SELECT id, kind, run_at, status, attempts, last_error FROM job WHERE id = ?", [.int(id)]) else { return nil }
        return Job(id: id,
                   kindRaw: fresh.text("kind") ?? "",
                   runAt: fresh.int("run_at") ?? now,
                   status: .running,
                   attempts: fresh.int("attempts") ?? 1,
                   lastError: fresh.text("last_error"))
    }

    /// 跑完就回到 pending 并把 `run_at` 推到下一次；定期 job 不发"完成"状态。
    func finishJob(id: Int, nextRunAt: Int, error: String?) throws {
        try db.run("UPDATE job SET status = ?, run_at = ?, last_error = ? WHERE id = ?",
                   [.text(error == nil ? JobStatus.pending.rawValue : JobStatus.failed.rawValue),
                    .int(nextRunAt),
                    error.map { Bind.text($0) } ?? .null,
                    .int(id)])
    }
}

// MARK: - 通知

public struct NotificationRequest: Sendable, Equatable {
    public let id: String
    public let title: String
    public let body: String

    public init(id: String, title: String, body: String) {
        self.id = id
        self.title = title
        self.body = body
    }
}

/// 通知的出口。Core 不碰 `UserNotifications`：那东西硬要 bundle id（DESIGN §6.2），
/// 而 job 的判定逻辑必须在裸二进制与测试里也能跑 —— 所以这儿只给协议，
/// 真的实现（`UNUserNotificationCenter` 或打印）由调用方注进来。
public protocol Notifier: Sendable {
    func deliver(_ requests: [NotificationRequest])
}

/// 打到标准输出：`keyland jobs run` 与 CI 用它，等于"没有通知中心时人还能看见"。
public struct PrintNotifier: Notifier {
    public init() {}
    public func deliver(_ requests: [NotificationRequest]) {
        for r in requests { print("通知「\(r.title)」 \(r.body)") }
    }
}

/// 测试与"先把通知攒起来再说"的调用方用的收件盒。
public final class CollectedNotifier: Notifier, @unchecked Sendable {
    private var items: [NotificationRequest] = []
    private let lock = NSLock()
    public init() {}
    public func deliver(_ requests: [NotificationRequest]) {
        lock.lock(); defer { lock.unlock() }
        items.append(contentsOf: requests)
    }
    public var collected: [NotificationRequest] {
        lock.lock(); defer { lock.unlock() }
        return items
    }
}

// MARK: - 到期检测

/// 一条到期提醒。判定复用 `Expiry`（§6.2：菜单显示"还剩 3 天"、通知说别的，是最难查的不一致）。
public struct ExpiryFinding: Sendable, Equatable {
    /// 提醒的档位。一条条目在一档上只提醒一次（meta 里记着），换档再提醒一次：
    /// "还剩 6 天"知道一次、"还剩 20 小时"再知道一次，然后才是"已经过期"。
    public enum Stage: String, Sendable, CaseIterable {
        case week = "7d"
        case day = "1d"
        case past = "expired"
    }

    public let item: Item
    public let stage: Stage
    public let expiresAt: Int
    public let now: Int

    /// 去重的键。带上 `expiresAt` 是为了"续期之后能重新提醒"：把到期时间往后改，
    /// 键就变了，旧的留在那儿不再命中（不清理，一张 meta 表里几十条键不算事）。
    public var metaKey: String { "notify:expiry:\(stage.rawValue):\(item.id):\(expiresAt)" }

    public var notification: NotificationRequest {
        let headline: String
        switch stage {
        case .week: headline = "\(item.name) 一周内要到期"
        case .day:  headline = "\(item.name) 一天内要到期"
        case .past: headline = "\(item.name) 已经过期"
        }
        return NotificationRequest(id: metaKey,
                                   title: "keyland：\(headline)",
                                   body: "\(item.projectSlug)/\(item.environment) · "
                                       + Expiry.describe(expiresAt, now: now))
    }
}

public enum ExpiryScan {
    /// 当前处在哪一档（最窄的那档）。没设到期时间或还早 ⇒ nil。
    public static func stage(_ expiresAt: Int?, now: Int) -> ExpiryFinding.Stage? {
        guard let exp = expiresAt else { return nil }
        if exp <= now { return .past }
        if exp - now <= 24 * 3600 { return .day }
        if Expiry.state(exp, now: now) == .dueSoon { return .week }
        return nil
    }

    /// 要提醒的那些。`isNotified` 查 meta（"这档发过没有"），跑一次 job 就把发过的写进去。
    /// 查不到就抛：meta 读失败还照发，等于把"不刷屏"这条承诺丢了。
    public static func findings(items: [Item], now: Int, isNotified: (String) throws -> Bool) throws
        -> [ExpiryFinding] {
        var out: [ExpiryFinding] = []
        for item in items {
            guard let stage = stage(item.expiresAt, now: now), let exp = item.expiresAt else { continue }
            let probe = ExpiryFinding(item: item, stage: stage, expiresAt: exp, now: now)
            if !(try isNotified(probe.metaKey)) { out.append(probe) }
        }
        return out.sorted {
            if $0.expiresAt != $1.expiresAt { return $0.expiresAt < $1.expiresAt }
            return $0.item.name < $1.item.name
        }
    }

    /// 库里所有条目里"要留意"的（不论提醒发没发过）—— 给 `jobs` 列表与菜单用。
    public static func watchables(_ items: [Item], now: Int) -> [ExpiryFinding] {
        items.compactMap { item in
            guard let stage = stage(item.expiresAt, now: now), let exp = item.expiresAt else { return nil }
            return ExpiryFinding(item: item, stage: stage, expiresAt: exp, now: now)
        }
    }
}

// MARK: - 跑 job

/// job 的执行器。它自己不管线程：`tick` 要在能安全碰库的那个串行队列上被调用
/// （`AgentService.onWork`），定时器由外面装（DESIGN §12 那条 `DispatchSource`
/// 出作用域就没了的教训，见 §14 M2）。
public final class JobRunner {
    private let vault: Vault
    private let backups: BackupStore
    private let notifier: any Notifier
    private let log: (String) -> Void
    /// 备份清理的实际动作，测试可以换掉：默认那个会连 iCloud Drive 里的 `keyland/` 一起清，
    /// 谁都不想跑个单测就删掉用户云端真备份。
    private let prune: (Int, Int) throws -> [URL]

    public init(vault: Vault, backups: BackupStore, notifier: any Notifier,
                log: @escaping (String) -> Void = { _ in },
                prune: ((Int, Int) throws -> [URL])? = nil) {
        self.vault = vault
        self.backups = backups
        self.notifier = notifier
        self.log = log
        self.prune = prune ?? { l, c in try backups.prune(keepLocal: l, keepCloud: c) }
    }

    /// 保证该有定时任务的种类都有行；新装的种类当次就跑。
    public func prepare(now: Int = Util.now()) throws {
        let n = try vault.ensureJobs(now: now)
        if n > 0 { log("job：新排了 \(n) 项（\(JobKind.allCases.map(\.rawValue).joined(separator: ", "))）") }
    }

    /// 把到点的 job 都跑掉，返回给人看的行。没到点 ⇒ 空数组。
    @discardableResult
    public func tick(now: Int = Util.now()) throws -> [String] {
        var lines: [String] = []
        // 每次抢一行：跑 job 期间可能又有新行到期，循环到抢不到为止
        while let job = try vault.claimJob(now: now) {
            do {
                lines.append(try perform(job, now: now))
                try vault.finishJob(id: job.id, nextRunAt: now + (job.kind?.every ?? 3600), error: nil)
            } catch {
                lines.append("\(job.kindRaw) 跑失败了：\(error)（\(job.kind?.every ?? 3600) 秒后再试）")
                try vault.finishJob(id: job.id, nextRunAt: now + (job.kind?.every ?? 3600), error: "\(error)")
            }
        }
        for l in lines { log(l) }
        return lines
    }

    private func perform(_ job: Job, now: Int) throws -> String {
        guard let kind = job.kind else {
            throw KeylandError("不认识的 job 类型「\(job.kindRaw)」，这个二进制不会跑它")
        }
        switch kind {
        case .expiryScan:
            let items = try vault.items()
            let watch = ExpiryScan.watchables(items, now: now)
            let fresh = try ExpiryScan.findings(items: items, now: now) { try vault.metaValue($0) != nil }
            var sent = 0
            for f in fresh {
                notifier.deliver([f.notification])
                try vault.setMeta(f.metaKey, String(now))
                sent += 1
            }
            return "\(kind.label)：\(watch.count) 条要留意，这次新提醒 \(sent) 条"
        case .backupPrune:
            let gone = try prune(BackupRetention.local, BackupRetention.cloud)
            return "\(kind.label)：删掉 \(gone.count) 份最旧的（本地留 \(BackupRetention.local)、"
                + "云端留 \(BackupRetention.cloud)）"
        }
    }
}
