import Foundation

/// 字节与速率的显示格式化。
///
/// 统一用 1024 进制（与 Finder、活动监视器一致），不使用 1000 进制，
/// 避免同一个数字在系统别处对不上。
enum ByteFormat {
    private static let units = ["B", "KB", "MB", "GB", "TB"]

    /// 速率，如 `8.4 MB/s`。
    /// - Parameter compact: 为 true 时去掉数字与单位间的空格，用于菜单栏窄空间。
    static func rate(_ bytesPerSecond: Double, compact: Bool = false) -> String {
        format(bytesPerSecond, suffix: "/s", compact: compact)
    }

    /// 累计字节，如 `1.2 GB`。
    static func bytes(_ count: UInt64) -> String {
        format(Double(count), suffix: "", compact: false)
    }

    private static func format(_ value: Double, suffix: String, compact: Bool) -> String {
        let clamped = max(0, value)
        var scaled = clamped
        var unitIndex = 0

        while scaled >= 1024, unitIndex < units.count - 1 {
            scaled /= 1024
            unitIndex += 1
        }

        let number: String
        if unitIndex == 0 || scaled >= 100 {
            number = String(format: "%.0f", scaled)
        } else {
            number = String(format: "%.1f", scaled)
        }

        let separator = compact ? "" : " "
        return "\(number)\(separator)\(units[unitIndex])\(suffix)"
    }
}
