import Foundation
import UserNotifications
import KeylandCore

/// 真的通知中心（DESIGN §6.2）。
///
/// `UNUserNotificationCenter` 在没有 bundle id 的进程里根本给不出实例（`bundleProxyForCurrentProcess`
/// 是 nil），所以从终端裸跑的 `keyland ui run` / `keyland serve` 这条就是**不可用** —— 按 §6.2 定的
/// 不做静默 no-op：调用方要么在菜单里明写一行，要么退到 `PrintNotifier`（launchd 下就落在 agent.log）。
/// 真发通知得跑打包好的 Keyland.app。
struct CenterNotifier: Notifier {
    /// 这个进程有没有资格用通知中心。所有入口都先看它，`current()` 在没有 bundle 时是会炸的。
    static var available: Bool { Bundle.main.bundleIdentifier != nil }

    init() {
        guard Self.available else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound]) { granted, error in
                if let error {
                    NSLog("keyland: 通知授权没拿到：\(error.localizedDescription)")
                } else {
                    NSLog("keyland: 通知授权 granted=\(granted)")
                }
            }
        }
    }

    func deliver(_ requests: [NotificationRequest]) {
        guard Self.available else {
            for r in requests { NSLog("keyland: 通知发不出去（没有 bundle id）：%@｜%@", r.title, r.body) }
            return
        }
        let center = UNUserNotificationCenter.current()
        for r in requests {
            let content = UNMutableNotificationContent()
            content.title = r.title
            content.body = r.body
            // identifier 就是 meta 里那个去重键：同一条同一档不会重复堆到通知中心里
            let req = UNNotificationRequest(identifier: r.id, content: content, trigger: nil)
            center.add(req) { error in
                if let error { NSLog("keyland: 通知没发出去：%@", error.localizedDescription) }
            }
        }
    }
}
