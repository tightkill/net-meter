import Charts
import SwiftUI

/// 概览：实时速率、60 秒曲线、本次运行与今日，以及近 7 天趋势。
struct OverviewPane: View {

    @ObservedObject var monitor: TrafficMonitor

    private var snapshot: TrafficSnapshot { monitor.snapshot }

    private struct DayRow: Identifiable {
        let dayStart: Date
        let label: String
        let totals: Totals
        var id: Date { dayStart }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                heroCard
                statCards
                weekCard
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: 头部

    private var header: some View {
        PageHeader(title: "概览", subtitle: "实时速率与近期用量") {
            HStack(spacing: 8) {
                if monitor.isAlerting {
                    PillBadge(text: "超阈值", color: Theme.alert)
                }
                PillBadge(text: snapshot.interfaceName, color: Theme.flat)
            }
        }
    }

    // MARK: 实时速率

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 20) {
                rateHero(title: "下行速率", symbol: "arrow.down", value: snapshot.downRate, tint: Theme.down)

                Rectangle()
                    .fill(Color.primary.opacity(0.08))
                    .frame(width: 1, height: 44)

                rateHero(title: "上行速率", symbol: "arrow.up", value: snapshot.upRate, tint: Theme.up)
            }

            VStack(spacing: 6) {
                Sparkline(points: snapshot.history, showsGrid: true, lineWidth: 2)
                    .frame(height: 112)
                HStack {
                    Text("60 秒前")
                    Spacer()
                    Text("峰值 \(ByteFormat.rate(peakRate))")
                    Spacer()
                    Text("现在")
                }
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            }
        }
        .cardStyle(padding: 18)
    }

    private var peakRate: Double {
        snapshot.history.reduce(0) { max($0, max($1.down, $1.up)) }
    }

    private func rateHero(title: String, symbol: String, value: Double, tint: Color) -> some View {
        HStack(spacing: 12) {
            IconBadge(symbol: symbol, tint: tint, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(ByteFormat.rate(value))
                    .font(.system(size: 30, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(tint)
                    .contentTransition(.numericText())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 统计卡片

    private var statCards: some View {
        HStack(spacing: 14) {
            statCard(
                title: "本次运行",
                symbol: "timer",
                detail: "自本次启动以来",
                totals: Totals(bytesIn: snapshot.sessionIn, bytesOut: snapshot.sessionOut)
            )
            statCard(
                title: "今日",
                symbol: "calendar",
                detail: "含尚未落盘的实时增量",
                totals: monitor.today
            )
        }
    }

    private func statCard(title: String, symbol: String, detail: String, totals: Totals) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.down)
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
            }

            Text(ByteFormat.bytes(totals.total))
                .font(.system(size: 24, weight: .semibold, design: .rounded))
                .monospacedDigit()

            HStack(spacing: 14) {
                DirectionBytes(symbol: "arrow.down", tint: Theme.down, value: totals.bytesIn)
                DirectionBytes(symbol: "arrow.up", tint: Theme.up, value: totals.bytesOut)
            }

            Text(detail)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
        .cardStyle(padding: 16)
    }

    // MARK: 近 7 天

    private var weekRows: [DayRow] {
        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: Date())
        return monitor.recentDays.map { day in
            let isToday = calendar.isDate(day.dayStart, inSameDayAs: todayStart)
            return DayRow(
                dayStart: day.dayStart,
                label: DayFormat.label(day.dayStart),
                totals: isToday ? monitor.today : day.totals
            )
        }
    }

    private var weekTotal: UInt64 {
        weekRows.reduce(0) { $0 &+ $1.totals.total }
    }

    private var weekCard: some View {
        let rows = weekRows
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("近 7 天")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                HStack(spacing: 12) {
                    legendDot("下行", Theme.down)
                    legendDot("上行", Theme.up)
                }
            }

            if !rows.contains(where: { $0.totals.total > 0 }) {
                Text("暂无历史数据")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, minHeight: 140)
            } else {
                Chart(rows) { row in
                    BarMark(
                        x: .value("日期", row.label),
                        y: .value("流量", Double(row.totals.bytesIn)),
                        stacking: .standard
                    )
                    .foregroundStyle(by: .value("方向", "下行"))
                    .cornerRadius(3)

                    BarMark(
                        x: .value("日期", row.label),
                        y: .value("流量", Double(row.totals.bytesOut)),
                        stacking: .standard
                    )
                    .foregroundStyle(by: .value("方向", "上行"))
                    .cornerRadius(3)
                }
                .chartForegroundStyleScale(["下行": Theme.down, "上行": Theme.up])
                .chartLegend(.hidden)
                .chartXAxis {
                    AxisMarks { value in
                        AxisValueLabel {
                            if let label = value.as(String.self) {
                                Text(label)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                        AxisGridLine()
                            .foregroundStyle(Color.primary.opacity(0.06))
                        AxisValueLabel {
                            if let bytes = value.as(Double.self) {
                                Text(ByteFormat.bytes(UInt64(max(0, bytes))))
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .frame(height: 180)
            }

            HStack {
                Text("7 天合计 \(ByteFormat.bytes(weekTotal))")
                Spacer()
                Text("今日 \(ByteFormat.bytes(monitor.today.total))")
            }
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(.secondary)
        }
        .cardStyle(padding: 16)
    }

    private func legendDot(_ title: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
    }
}
