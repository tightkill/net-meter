import Foundation

/// 时间线窗口的时间范围。
enum TimelineRange: Int, CaseIterable, Identifiable, Sendable {
    case today = 1
    case week = 7
    case month = 30

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .today: return "今日"
        case .week: return "近 7 天"
        case .month: return "近 30 天"
        }
    }
}

/// 堆叠维度。
enum TimelineDimension: String, CaseIterable, Identifiable, Sendable {
    case total
    case app
    case host

    var id: String { rawValue }

    var label: String {
        switch self {
        case .total: return "总量"
        case .app: return "应用"
        case .host: return "目标"
        }
    }
}

/// 展示指标。
enum TimelineMetric: String, CaseIterable, Identifiable, Sendable {
    case down
    case up

    var id: String { rawValue }

    var label: String {
        switch self {
        case .down: return "下行"
        case .up: return "上行"
        }
    }
}

/// 一条堆叠曲线。
struct TimelineSerie: Sendable, Equatable, Identifiable {
    let name: String
    let bytesIn: [UInt64]
    let bytesOut: [UInt64]

    var id: String { name }

    func value(at index: Int, metric: TimelineMetric) -> UInt64 {
        guard index >= 0, index < bytesIn.count else { return 0 }
        return metric == .down ? bytesIn[index] : bytesOut[index]
    }

    var total: UInt64 {
        bytesIn.reduce(0, &+) &+ bytesOut.reduce(0, &+)
    }
}

/// 时间线数据：等宽桶 + 多条堆叠系列。
struct TimelineSeries: Sendable, Equatable {
    let buckets: [Date]
    let series: [TimelineSerie]
    let step: TimeInterval

    var isEmpty: Bool {
        series.isEmpty || buckets.isEmpty || series.allSatisfy { $0.total == 0 }
    }
}

/// CSV 导出。纯逻辑，便于单测引号转义。
enum TimelineCSV {

    static func make(_ series: TimelineSeries, timeZone: TimeZone = .current) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone

        var lines = ["时间,系列,下行字节,上行字节"]
        for (index, date) in series.buckets.enumerated() {
            for serie in series.series {
                let bytesIn = index < serie.bytesIn.count ? serie.bytesIn[index] : 0
                let bytesOut = index < serie.bytesOut.count ? serie.bytesOut[index] : 0
                lines.append("\(formatter.string(from: date)),\(escape(serie.name)),\(bytesIn),\(bytesOut)")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func escape(_ text: String) -> String {
        guard text.contains(",") || text.contains("\"") || text.contains("\n") else { return text }
        return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
