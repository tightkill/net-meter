import AppKit
import SwiftUI

// MARK: - 菜单栏标签

/// 菜单栏常驻标签：`↓ 8.4MB/s ↑ 1.2MB/s`。
///
/// 直接观察 `TrafficMonitor`，这样只有标签本身随速率刷新，
/// 不会连带重建整个 `MenuBarExtra` 场景。
struct MenuBarLabel: View {
    @ObservedObject var monitor: TrafficMonitor

    var body: some View {
        let snapshot = monitor.snapshot
        HStack(spacing: 4) {
            Text("↓")
                .font(.system(size: 10, weight: .bold))
            Text(ByteFormat.rate(snapshot.downRate, compact: true))
            Text("↑")
                .font(.system(size: 10, weight: .bold))
                .padding(.leading, 2)
            Text(ByteFormat.rate(snapshot.upRate, compact: true))
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .monospacedDigit()
        .foregroundStyle(monitor.isAlerting ? Color.orange : Color.primary)
        .accessibilityLabel("下行 \(ByteFormat.rate(snapshot.downRate))，上行 \(ByteFormat.rate(snapshot.upRate))")
    }
}

// MARK: - 弹出面板

struct MenuBarContent: View {
    @ObservedObject var monitor: TrafficMonitor
    @Environment(\.openWindow) private var openWindow

    private var snapshot: TrafficSnapshot { monitor.snapshot }

    private struct HistoryRow: Identifiable {
        let id: Date
        let label: String
        let totals: Totals
        let isToday: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            rateTiles
            sparklineCard
            sessionRow

            Divider().opacity(0.5)
            historySection

            Divider().opacity(0.5)
            footer
        }
        .padding(14)
        .frame(width: 324)
    }

    // MARK: 顶部

    private var header: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(monitor.isAlerting ? Theme.alert : Theme.positive)
                .frame(width: 7, height: 7)

            Text("实时流量")
                .font(.system(size: 12, weight: .semibold))

            if monitor.isAlerting {
                PillBadge(text: "超阈值", color: Theme.alert, fontSize: 9)
            }

            Spacer(minLength: 6)

            HStack(spacing: 4) {
                Image(systemName: "network")
                    .font(.system(size: 9))
                Text(snapshot.interfaceName)
                    .font(.system(size: 10, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.primary.opacity(0.05)))
        }
    }

    private var rateTiles: some View {
        HStack(spacing: 10) {
            rateTile(title: "下行", symbol: "arrow.down", value: snapshot.downRate, tint: Theme.down)
            rateTile(title: "上行", symbol: "arrow.up", value: snapshot.upRate, tint: Theme.up)
        }
    }

    private func rateTile(title: String, symbol: String, value: Double, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            Text(ByteFormat.rate(value))
                .font(.system(size: 20, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(tint)
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(tint.opacity(0.08))
        )
    }

    private var sparklineCard: some View {
        VStack(spacing: 5) {
            Sparkline(points: snapshot.history, showsGrid: true)
                .frame(height: 50)
            HStack {
                Text("60 秒前")
                Spacer()
                Text("峰值 \(ByteFormat.rate(peakRate))")
                Spacer()
                Text("现在")
            }
            .font(.system(size: 9))
            .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        )
    }

    private var peakRate: Double {
        snapshot.history.reduce(0) { max($0, max($1.down, $1.up)) }
    }

    private var sessionRow: some View {
        HStack(spacing: 8) {
            Text("本次运行")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
            DirectionBytes(symbol: "arrow.down", tint: Theme.down, value: snapshot.sessionIn)
            DirectionBytes(symbol: "arrow.up", tint: Theme.up, value: snapshot.sessionOut)
        }
    }

    // MARK: 历史

    private var historyRows: [HistoryRow] {
        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: Date())
        let previous: [HistoryRow] = Array(
            monitor.recentDays
                .filter { calendar.startOfDay(for: $0.dayStart) < todayStart }
                .suffix(6)
        ).map {
            HistoryRow(id: $0.dayStart, label: DayFormat.label($0.dayStart), totals: $0.totals, isToday: false)
        }
        let today = HistoryRow(id: todayStart, label: "今天", totals: monitor.today, isToday: true)
        return [today] + previous.reversed()
    }

    private var historyPeak: UInt64 {
        max(historyRows.map(\.totals.total).max() ?? 0, 1)
    }

    private var historySection: some View {
        let rows = historyRows
        let peak = historyPeak
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("近 7 天")
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
                if monitor.today.total > 0 {
                    Text("今日 \(ByteFormat.bytes(monitor.today.total))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            if monitor.recentDays.isEmpty && monitor.today.total == 0 {
                Text("暂无历史数据")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 2)
            } else {
                ForEach(rows) { row in
                    HStack(spacing: 8) {
                        Text(row.label)
                            .font(.system(size: 10, weight: row.isToday ? .semibold : .regular, design: .monospaced))
                            .foregroundStyle(row.isToday ? .primary : .secondary)
                            .frame(width: 34, alignment: .leading)

                        ShareBar(
                            ratio: Double(row.totals.total) / Double(peak),
                            tint: row.isToday ? Theme.down : Theme.down.opacity(0.55),
                            height: 5
                        )

                        Text(ByteFormat.bytes(row.totals.total))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(row.isToday ? .primary : .secondary)
                            .frame(width: 62, alignment: .trailing)
                    }
                    .frame(height: 17)
                }
            }
        }
    }

    // MARK: 底部

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = monitor.lastError ?? monitor.storageError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }

            HStack(spacing: 8) {
                Button {
                    openWindow(id: "main")
                    NSApplication.shared.activate(ignoringOtherApps: true)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "macwindow")
                        Text("打开主窗口")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Theme.down.opacity(0.14))
                    )
                    .foregroundStyle(Theme.down)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    NSApplication.shared.terminate(nil)
                } label: {
                    Image(systemName: "power")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 34, height: 30)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.primary.opacity(0.06))
                        )
                        .foregroundStyle(.secondary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("退出 NetMeter")
                .keyboardShortcut("q")
            }
        }
    }
}
