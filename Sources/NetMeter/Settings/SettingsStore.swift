import Combine
import Foundation
import UserNotifications

/// 通知权限。只在用户打开开关时申请一次，避免每次提醒都弹授权。
enum NotificationPermission {

    static func requestIfNeeded() {
        guard Bundle.main.bundlePath.hasSuffix(".app") else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(title: String, body: String) {
        guard Bundle.main.bundlePath.hasSuffix(".app") else { return }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        )
    }
}

/// 用户设置。持久化到 `UserDefaults`，进程内共享一份。
@MainActor
final class SettingsStore: ObservableObject {

    static let shared = SettingsStore()

    private enum Keys {
        static let alertsEnabled = "netmeter.alerts.enabled"
        static let threshold = "netmeter.alerts.thresholdMBps"
        static let cooldown = "netmeter.alerts.cooldownMinutes"
        static let rules = "netmeter.grouping.rules"
    }

    @Published var alertsEnabled: Bool {
        didSet {
            defaults.set(alertsEnabled, forKey: Keys.alertsEnabled)
            if alertsEnabled {
                NotificationPermission.requestIfNeeded()
            }
        }
    }

    @Published var thresholdMBps: Double {
        didSet { defaults.set(thresholdMBps, forKey: Keys.threshold) }
    }

    @Published var cooldownMinutes: Int {
        didSet { defaults.set(cooldownMinutes, forKey: Keys.cooldown) }
    }

    @Published var groupingRulesText: String {
        didSet { defaults.set(groupingRulesText, forKey: Keys.rules) }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        alertsEnabled = defaults.object(forKey: Keys.alertsEnabled) as? Bool ?? false
        thresholdMBps = defaults.object(forKey: Keys.threshold) as? Double ?? 5
        cooldownMinutes = defaults.object(forKey: Keys.cooldown) as? Int ?? 5
        groupingRulesText = defaults.string(forKey: Keys.rules) ?? Self.sampleRules
    }

    var thresholdBytesPerSecond: Double { thresholdMBps * 1_048_576 }

    var cooldown: TimeInterval { TimeInterval(max(1, cooldownMinutes) * 60) }

    var rules: [GroupingRule] { GroupingRules.parse(groupingRulesText) }

    /// 有内容却一条都解析不出来，多半是格式写错了。
    var hasInvalidRules: Bool {
        !groupingRulesText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && rules.isEmpty
    }

    static let sampleRules = """
    # 每行一条：域名后缀 => 分组名
    # googlevideo.com => YouTube
    # *.github.com => GitHub
    """
}
