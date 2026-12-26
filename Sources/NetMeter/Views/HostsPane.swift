import SwiftUI

/// 目标用量窗口：按对端地址或域名查看流量，展示域名识别覆盖率与抓包状态。
struct HostsPane: View {

    private struct Row: Identifiable {
        let id: String
        let name: String
        let subtitle: String?
        let source: String?
        let addresses: Int
        let totals: Totals
    }

    @ObservedObject var monitor: TrafficMonitor
    @ObservedObject var settings: SettingsStore

    private var rangeBinding: Binding<Int> {
        Binding(
            get: { monitor.hostUsageDays >= 7 ? 7 : 1 },
            set: { monitor.loadHostUsage(days: $0) }
        )
    }

    private var groupingBinding: Binding<HostGrouping> {
        Binding(
            get: { monitor.hostGrouping },
            set: { monitor.hostGrouping = $0 }
        )
    }

    private var rows: [Row] {
        switch monitor.hostGrouping {
        case .address:
            return monitor.hostUsage.map { entry in
                var parts: [String] = []
                if let organization = entry.organization, !organization.isEmpty, organization != entry.displayName {
                    parts.append(organization)
                }
                if entry.addr != entry.displayName {
                    parts.append(entry.addr)
                }
                return Row(
                    id: entry.addr,
                    name: entry.displayName,
                    subtitle: parts.isEmpty ? nil : parts.joined(separator: " · "),
                    source: entry.domainSourceLabel,
                    addresses: 1,
                    totals: entry.totals
                )
            }
        case .domain:
            return grouped { entry in
                let host = entry.domain ?? entry.hostname
                if let host, let custom = GroupingRules.group(for: host, rules: settings.rules) {
                    return custom
                }
                return entry.groupingDomain
            }
        case .organization:
            return grouped { $0.organizationKey }
        }
    }

    private func grouped(by key: @escaping (HostUsage) -> String) -> [Row] {
        var merged: [String: (totals: Totals, addresses: Int)] = [:]
        for entry in monitor.hostUsage {
            var value = merged[key(entry)] ?? (.zero, 0)
            value.totals += entry.totals
            value.addresses += 1
            merged[key(entry)] = value
        }
        return merged
            .map {
                Row(
                    id: $0.key,
                    name: $0.key,
                    subtitle: nil,
                    source: nil,
                    addresses: $0.value.addresses,
                    totals: $0.value.totals
                )
            }
            .sorted { $0.totals.total > $1.totals.total }
    }

    private var grandTotal: UInt64 {
        rows.reduce(0) { $0 &+ $1.totals.total }
    }

    private var resolvedRatio: Double {
        guard !monitor.hostUsage.isEmpty else { return 0 }
        let resolved = monitor.hostUsage.filter { $0.domain != nil }.count
        return Double(resolved) / Double(monitor.hostUsage.count)
    }

    private var asnRatio: Double {
        guard !monitor.hostUsage.isEmpty else { return 0 }
        let resolved = monitor.hostUsage.filter { $0.asn != nil }.count
        return Double(resolved) / Double(monitor.hostUsage.count)
    }

    private let maxRows = 60

    var body: some View {
        VStack(spacing: 0) {
            header
            listCard
                .padding(.horizontal, 24)
                .padding(.bottom, 8)
            footer
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: monitor.hostUsageDays) {
            monitor.loadHostUsage(days: monitor.hostUsageDays >= 7 ? 7 : 1)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled else { break }
                monitor.loadHostUsage(days: monitor.hostUsageDays >= 7 ? 7 : 1)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            PageHeader(title: "网络目标", subtitle: "按域名、组织或地址查看流量去向") {
                HStack(spacing: 8) {
                    Picker("", selection: groupingBinding) {
                        ForEach(HostGrouping.allCases) { grouping in
                            Text(grouping.label).tag(grouping)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 196)

                    Picker("", selection: rangeBinding) {
                        Text("今日").tag(1)
                        Text("近 7 天").tag(7)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 140)
                }
            }

            HStack(spacing: 8) {
                PillBadge(text: "合计 \(ByteFormat.bytes(grandTotal))", color: Theme.flat)
                PillBadge(text: "域名识别 \(Int(resolvedRatio * 100))%", color: Theme.down)
                PillBadge(text: "ASN 覆盖 \(Int(asnRatio * 100))%", color: .purple)
            }

            if let status = monitor.captureStatus {
                Label(status, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.alert)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Theme.alert.opacity(0.1))
                    )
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
                    icon: "globe",
                    title: "暂无目标数据",
                    message: "进程级采样每 2 秒一次，稍等片刻"
                )
                .frame(minHeight: 300)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows.prefix(maxRows)) { row in
                            hostRow(row)
                            Divider().opacity(0.5).padding(.leading, 16)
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
            Text("目标")
                .padding(.leading, 38)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("地址数").frame(width: 44, alignment: .trailing)
            Text("下行").frame(width: 76, alignment: .trailing)
            Text("上行").frame(width: 76, alignment: .trailing)
            Text("占比").frame(width: 90, alignment: .leading)
            Text("").frame(width: 42)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    private func hostRow(_ row: Row) -> some View {
        HStack(spacing: 12) {
            IconBadge(symbol: "globe", tint: Theme.down, size: 26)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(row.name)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let source = row.source {
                        PillBadge(text: source, color: sourceColor(source), fontSize: 9)
                    }
                }
                if let subtitle = row.subtitle {
                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(row.addresses > 1 ? "\(row.addresses)" : "—")
                .frame(width: 44, alignment: .trailing)
                .foregroundStyle(.secondary)

            Text(ByteFormat.bytes(row.totals.bytesIn))
                .frame(width: 76, alignment: .trailing)
            Text(ByteFormat.bytes(row.totals.bytesOut))
                .frame(width: 76, alignment: .trailing)
                .foregroundStyle(.secondary)

            ShareBar(ratio: ratio(row.totals.total), tint: Theme.down)
                .frame(width: 90)

            Text(percentText(row.totals.total))
                .frame(width: 42, alignment: .trailing)
                .foregroundStyle(.secondary)
        }
        .font(.system(size: 12, design: .monospaced))
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private func sourceColor(_ source: String) -> Color {
        switch source {
        case "SNI": return Theme.down
        case "DNS": return .purple
        default: return Theme.flat
        }
    }

    private var footer: some View {
        HStack {
            if rows.count > maxRows {
                Text("仅显示前 \(maxRows) 项（共 \(rows.count) 项）")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                Text("共 \(rows.count) 个目标")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer()
            Text("未识别的目标按 IP 展示")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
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
