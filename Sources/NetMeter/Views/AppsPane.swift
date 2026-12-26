import SwiftUI

/// 应用用量窗口：按应用查看区间内的上下行与占比，底部展示「未归属」用于对账。
///
/// 区间状态放在 `TrafficMonitor` 而不是本地 `@State`：Command Line Tools 的 SDK
/// 不带 SwiftUI 宏插件，用 `@State` 会让 `swift build` 直接失败。
struct AppsPane: View {

    @ObservedObject var monitor: TrafficMonitor

    private var rows: [AppUsage] { monitor.appUsage }

    private var grandTotal: UInt64 {
        rows.reduce(0) { $0 &+ $1.totals.total } &+ monitor.unattributed.total
    }

    private var rangeBinding: Binding<Int> {
        Binding(
            get: { monitor.appUsageDays >= 7 ? 7 : 1 },
            set: { monitor.loadAppUsage(days: $0) }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            listCard
                .padding(.horizontal, 24)
                .padding(.bottom, 20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: monitor.appUsageDays) {
            monitor.loadAppUsage(days: monitor.appUsageDays >= 7 ? 7 : 1)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled else { break }
                monitor.loadAppUsage(days: monitor.appUsageDays >= 7 ? 7 : 1)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageHeader(title: "应用排行", subtitle: "按应用统计流量，每 2 秒采样一次") {
                Picker("", selection: rangeBinding) {
                    Text("今日").tag(1)
                    Text("近 7 天").tag(7)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 160)
            }

            HStack(spacing: 8) {
                PillBadge(text: "合计 \(ByteFormat.bytes(grandTotal))", color: Theme.flat)
                if monitor.unattributed.total > 0 {
                    PillBadge(text: "未归属 \(ByteFormat.bytes(monitor.unattributed.total))", color: Theme.alert)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 22)
        .padding(.bottom, 14)
    }

    private var listCard: some View {
        VStack(spacing: 0) {
            columnHeader
            Divider().opacity(0.6)

            if rows.isEmpty {
                EmptyStateView(
                    icon: "square.grid.2x2",
                    title: "暂无应用数据",
                    message: "进程级采样每 2 秒一次，稍等片刻"
                )
                .frame(minHeight: 320)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, usage in
                            row(rank: index + 1, name: usage.name, totals: usage.totals, emphasized: false)
                            Divider().opacity(0.5).padding(.leading, 16)
                        }

                        if monitor.unattributed.total > 0 {
                            row(rank: nil, name: "未归属（系统 / 短连接）", totals: monitor.unattributed, emphasized: true)
                        }
                    }
                }
            }
        }
        .cardStyle(padding: 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var columnHeader: some View {
        HStack(spacing: 12) {
            Text("应用")
                .padding(.leading, 70)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("下行").frame(width: 76, alignment: .trailing)
            Text("上行").frame(width: 76, alignment: .trailing)
            Text("占比").frame(width: 110, alignment: .leading)
            Text("").frame(width: 42)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    @ViewBuilder
    private func row(rank: Int?, name: String, totals: Totals, emphasized: Bool) -> some View {
        HStack(spacing: 12) {
            if let rank {
                Text("\(rank)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .frame(width: 20, alignment: .trailing)
            } else {
                Spacer().frame(width: 20)
            }

            avatar(name: name, emphasized: emphasized)

            Text(name)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(emphasized ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(ByteFormat.bytes(totals.bytesIn))
                .frame(width: 76, alignment: .trailing)
            Text(ByteFormat.bytes(totals.bytesOut))
                .foregroundStyle(.secondary)
                .frame(width: 76, alignment: .trailing)

            ShareBar(ratio: ratio(totals.total), tint: emphasized ? .gray : Theme.down)
                .frame(width: 110)

            Text(percentText(totals.total))
                .frame(width: 42, alignment: .trailing)
                .foregroundStyle(.secondary)
        }
        .font(.system(size: 12, design: .monospaced))
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func avatar(name: String, emphasized: Bool) -> some View {
        let tint = emphasized ? Color.gray : color(for: name)
        return ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(tint.opacity(0.16))
            if emphasized {
                Image(systemName: "questionmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            } else {
                Text(initials(name))
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(tint)
            }
        }
        .frame(width: 26, height: 26)
    }

    private func color(for name: String) -> Color {
        let palette: [Color] = [.blue, .orange, .green, .purple, .pink, .teal, .indigo]
        let hash = name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0x7FFF_FFFF }
        return palette[hash % palette.count]
    }

    private func initials(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let words = trimmed.split(separator: " ")
        if words.count >= 2, let first = words[0].first, let second = words[1].first {
            return String([first, second]).uppercased()
        }
        guard let first = trimmed.first else { return "?" }
        return String(first).uppercased()
    }

    private func ratio(_ value: UInt64) -> Double {
        guard grandTotal > 0 else { return 0 }
        return min(1, Double(value) / Double(grandTotal))
    }

    private func percentText(_ value: UInt64) -> String {
        guard grandTotal > 0 else { return "—" }
        let percent = Double(value) / Double(grandTotal) * 100
        return percent < 1 ? "<1%" : String(format: "%.0f%%", percent)
    }
}
