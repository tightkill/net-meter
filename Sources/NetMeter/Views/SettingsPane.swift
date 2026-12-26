import SwiftUI

/// 历史记录清理方式。
enum HistoryCleanup: Int, CaseIterable, Identifiable {
    case keep7 = 7
    case keep30 = 30
    case keep90 = 90
    case all = 0

    var id: Int { rawValue }

    /// nil 表示清空全部。
    var keepingDays: Int? { self == .all ? nil : rawValue }

    var title: String {
        switch self {
        case .keep7: return "保留最近 7 天"
        case .keep30: return "保留最近 30 天"
        case .keep90: return "保留最近 90 天"
        case .all: return "清空全部历史"
        }
    }

    var actionTitle: String {
        self == .all ? "清空" : "清理"
    }

    var confirmationMessage: String {
        switch self {
        case .keep7, .keep30, .keep90:
            return "将只保留今天及之前 \(rawValue - 1) 天的记录，更早的历史会被删除，并压缩数据库文件。此操作不可恢复。"
        case .all:
            return "将删除全部历史记录（包括今日已落盘的数据），并压缩数据库文件。此操作不可恢复。"
        }
    }
}

@MainActor
final class SettingsPaneModel: ObservableObject {
    @Published var stats: HistoryStats?
    @Published var cleanupChoice: HistoryCleanup = .keep30
    @Published var pendingCleanup: HistoryCleanup?
    @Published var isClearing = false
    @Published var message: String?
    @Published var messageIsError = false

    func refreshStats(store: Store?) async {
        guard let store else {
            stats = nil
            return
        }
        stats = try? await store.historyStats()
    }

    func requestCleanup() {
        guard (stats?.bucketRows ?? 0) > 0 else { return }
        pendingCleanup = cleanupChoice
    }

    func performCleanup(_ choice: HistoryCleanup, monitor: TrafficMonitor) async {
        pendingCleanup = nil
        guard !isClearing else { return }

        isClearing = true
        message = nil
        let error = await monitor.clearHistory(keepingDays: choice.keepingDays)
        isClearing = false

        if let error {
            messageIsError = true
            message = error
        } else {
            messageIsError = false
            message = "已清理历史记录"
        }
        await refreshStats(store: monitor.store)
    }
}

struct SettingsPane: View {

    @ObservedObject var settings: SettingsStore
    let monitor: TrafficMonitor

    @StateObject private var model = SettingsPaneModel()

    private var confirmBinding: Binding<Bool> {
        Binding(
            get: { model.pendingCleanup != nil },
            set: { if !$0 { model.pendingCleanup = nil } }
        )
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                PageHeader(title: "设置", subtitle: "提醒、分组规则与本地数据管理")
                alertCard
                rulesCard
                historyCard
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            await model.refreshStats(store: monitor.store)
        }
        .alert("确认\(model.pendingCleanup?.actionTitle ?? "清理")历史记录？", isPresented: confirmBinding) {
            Button("取消", role: .cancel) {
                model.pendingCleanup = nil
            }
            Button(model.pendingCleanup?.actionTitle ?? "清理", role: .destructive) {
                guard let choice = model.pendingCleanup else { return }
                Task { await model.performCleanup(choice, monitor: monitor) }
            }
        } message: {
            Text(model.pendingCleanup?.confirmationMessage ?? "")
        }
    }

    // MARK: 阈值提醒

    private var alertCard: some View {
        SettingsCard(title: "阈值提醒", subtitle: "速率超过阈值时菜单栏变橙，并发送系统通知") {
            Toggle("启用提醒", isOn: $settings.alertsEnabled)
                .toggleStyle(.switch)

            Divider().opacity(0.5)

            HStack(spacing: 12) {
                Text("阈值")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 64, alignment: .leading)
                Slider(value: $settings.thresholdMBps, in: 1...100, step: 1)
                Text("\(Int(settings.thresholdMBps)) MB/s")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .frame(width: 80, alignment: .trailing)
            }

            HStack(spacing: 12) {
                Text("冷却时间")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 64, alignment: .leading)
                Stepper("\(settings.cooldownMinutes) 分钟", value: $settings.cooldownMinutes, in: 1...60)
                Spacer()
            }

            Text("按下行、上行中较大的一侧判断，回落到阈值 80% 后解除；系统通知需要授权。")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: 自定义分组

    private var rulesCard: some View {
        SettingsCard(title: "自定义分组", subtitle: "用「域名后缀 => 分组名」把目标归到自己定义的组里") {
            TextEditor(text: $settings.groupingRulesText)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(minHeight: 130)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.04))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
                )

            if settings.hasInvalidRules {
                Label("没有解析出任何规则，请检查格式：域名后缀 => 分组名", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.alert)
            } else {
                Text("已解析 \(settings.rules.count) 条规则，匹配最长后缀，改动即时生效。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Text("示例：googlevideo.com => YouTube，会把该后缀下的所有地址归到 YouTube。规则只影响「网络目标」按域名分组。")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: 历史记录

    private var historyCard: some View {
        SettingsCard(title: "历史记录", subtitle: "数据保存在本机 SQLite；清理后立即压缩数据库文件，不可恢复") {
            if let stats = model.stats {
                HStack(spacing: 10) {
                    statTile(title: "数据库大小", value: ByteFormat.bytes(UInt64(max(0, stats.databaseBytes))))
                    statTile(title: "历史记录数", value: stats.bucketRows.formatted(.number))
                    statTile(title: "数据范围", value: rangeText(stats))
                }
            } else {
                Text("正在读取…")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Divider().opacity(0.5)

            HStack(spacing: 12) {
                Text("清理方式")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)

                Picker("", selection: $model.cleanupChoice) {
                    ForEach(HistoryCleanup.allCases) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
                .labelsHidden()
                .frame(width: 180)

                Spacer()

                Button {
                    model.requestCleanup()
                } label: {
                    HStack(spacing: 5) {
                        if model.isClearing {
                            ProgressView().controlSize(.small)
                        }
                        Text(model.isClearing ? "清理中…" : "清理历史记录…")
                    }
                }
                .disabled(model.isClearing || (model.stats?.bucketRows ?? 0) == 0)
            }

            if let message = model.message {
                Label(message, systemImage: model.messageIsError ? "xmark.octagon.fill" : "checkmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(model.messageIsError ? .red : Theme.positive)
            } else {
                Text("分钟级数据自动保留 3 天，小时级数据自动保留 180 天；也可以在这里手动清理更早或全部记录。")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func statTile(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    private func rangeText(_ stats: HistoryStats) -> String {
        guard let earliest = stats.earliest, let latest = stats.latest else { return "暂无记录" }
        return "\(DayFormat.date(earliest)) – \(DayFormat.date(latest))"
    }
}

/// 设置页卡片容器。
private struct SettingsCard<Content: View>: View {
    let title: String
    let subtitle: String
    let content: Content

    init(title: String, subtitle: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            content
        }
        .cardStyle(padding: 18)
    }
}
