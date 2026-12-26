import SwiftUI

/// NetMeter：菜单栏常驻的上网流量监控。
///
/// 菜单栏弹窗只做速览，详细内容集中在唯一的应用窗口里（侧边栏切换分区）。
@main
struct NetMeterApp: App {

    /// 仅用于持有长生命周期对象，本身不发布任何变化。
    ///
    /// 如果把 `TrafficMonitor` 直接作为 App 的 `@StateObject`，它每秒发布的速率快照
    /// 会连带重建整个 `MenuBarExtra` 场景与主窗口场景，弹窗打开时容易卡顿。
    @MainActor
    final class Environment: ObservableObject {
        let monitor = TrafficMonitor()
        let settings = SettingsStore.shared
    }

    @StateObject private var environment = Environment()

    var body: some Scene {
        MenuBarExtra {
            MenuBarContent(monitor: environment.monitor)
        } label: {
            MenuBarLabel(monitor: environment.monitor)
        }
        .menuBarExtraStyle(.window)

        Window("NetMeter", id: "main") {
            MainWindowView(monitor: environment.monitor, settings: environment.settings)
        }
        .defaultSize(width: 960, height: 660)
    }
}
