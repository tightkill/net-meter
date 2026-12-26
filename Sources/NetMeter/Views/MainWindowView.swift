import SwiftUI

/// 主窗口的导航分区。
enum MainSection: String, CaseIterable, Identifiable {
    case overview
    case timeline
    case apps
    case hosts
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return "概览"
        case .timeline: return "时间线"
        case .apps: return "应用排行"
        case .hosts: return "网络目标"
        case .settings: return "设置"
        }
    }

    var icon: String {
        switch self {
        case .overview: return "speedometer"
        case .timeline: return "chart.xyaxis.line"
        case .apps: return "square.grid.2x2"
        case .hosts: return "globe"
        case .settings: return "gearshape"
        }
    }

    static let monitoring: [MainSection] = [.overview, .timeline, .apps, .hosts]
}

/// 侧边栏选中项。放 ObservableObject 里而不是 `@State`：
/// Command Line Tools 的 SDK 不带 SwiftUI 宏插件。
@MainActor
final class NavigationModel: ObservableObject {
    @Published var section: MainSection?

    init(section: MainSection? = .overview) {
        self.section = section
    }
}

/// 唯一的应用窗口：左侧导航，右侧内容。
struct MainWindowView: View {

    // 只负责转发对象，不订阅其变化：各分区按需观察，避免整窗每秒重算。
    let monitor: TrafficMonitor
    let settings: SettingsStore

    @StateObject private var navigation: NavigationModel

    init(monitor: TrafficMonitor, settings: SettingsStore, initialSection: MainSection = .overview) {
        self.monitor = monitor
        self.settings = settings
        _navigation = StateObject(wrappedValue: NavigationModel(section: initialSection))
    }

    var body: some View {
        HStack(spacing: 0) {
            SidebarView(navigation: navigation, monitor: monitor)
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(width: 1)
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 920, minHeight: 600)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder
    private var detail: some View {
        switch navigation.section ?? .overview {
        case .overview:
            OverviewPane(monitor: monitor)
        case .timeline:
            TimelinePane(store: monitor.store)
        case .apps:
            AppsPane(monitor: monitor)
        case .hosts:
            HostsPane(monitor: monitor, settings: settings)
        case .settings:
            SettingsPane(settings: settings, monitor: monitor)
        }
    }
}

// MARK: - 侧边栏

private struct SidebarView: View {

    @ObservedObject var navigation: NavigationModel
    let monitor: TrafficMonitor

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            brand

            VStack(alignment: .leading, spacing: 4) {
                sectionCaption("监控")
                ForEach(MainSection.monitoring) { section in
                    item(section)
                }
            }
            .padding(.top, 18)

            Spacer(minLength: 16)

            SidebarLiveSummary(monitor: monitor)
                .padding(.bottom, 10)

            Rectangle()
                .fill(Color.primary.opacity(0.07))
                .frame(height: 1)
                .padding(.bottom, 8)

            item(.settings)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 16)
        .frame(width: 204)
        .background(Color.primary.opacity(0.025))
    }

    private var brand: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Theme.down, Theme.down.opacity(0.65)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
            }
            .frame(width: 32, height: 32)

            VStack(alignment: .leading, spacing: 1) {
                Text("NetMeter")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                Text("实时流量监控")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 4)
    }

    private func sectionCaption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
    }

    private func item(_ section: MainSection) -> some View {
        let selected = navigation.section == section
        return Button {
            navigation.section = section
        } label: {
            HStack(spacing: 9) {
                Image(systemName: section.icon)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Theme.down : .secondary)
                    .frame(width: 20)
                Text(section.title)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? .primary : .secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected ? Theme.down.opacity(0.12) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 侧边栏底部的实时速率摘要；单独观察 monitor，避免整列导航每秒重算。
private struct SidebarLiveSummary: View {

    @ObservedObject var monitor: TrafficMonitor

    var body: some View {
        let snapshot = monitor.snapshot
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Circle()
                    .fill(monitor.isAlerting ? Theme.alert : Theme.positive)
                    .frame(width: 6, height: 6)
                Text(monitor.isAlerting ? "超出阈值" : "实时")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(snapshot.interfaceName)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            HStack(spacing: 10) {
                miniRate(symbol: "arrow.down", tint: Theme.down, value: snapshot.downRate)
                miniRate(symbol: "arrow.up", tint: Theme.up, value: snapshot.upRate)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    private func miniRate(symbol: String, tint: Color, value: Double) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol)
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(tint)
            Text(ByteFormat.rate(value, compact: true))
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
