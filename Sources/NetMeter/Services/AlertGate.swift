import Foundation

/// 阈值提醒的状态机。
///
/// 两个约束：
/// - **滞回**：超过阈值点亮后，要回落到阈值的 80% 以下才熄灭，避免在阈值附近抖动；
/// - **冷却**：同一次持续超限只提醒一次，冷却结束仍在超限才再提醒。
struct AlertGate: Sendable, Equatable {

    private(set) var isActive = false
    private var lastNotified: Date?

    /// 返回当前是否处于超限状态，以及本轮是否应该发通知。
    mutating func update(
        rate: Double,
        threshold: Double,
        cooldown: TimeInterval,
        now: Date
    ) -> (active: Bool, notify: Bool) {
        guard threshold > 0 else { return (false, false) }

        if rate >= threshold {
            isActive = true
        } else if rate < threshold * 0.8 {
            isActive = false
        }

        guard isActive, rate >= threshold else { return (isActive, false) }

        if let lastNotified, now.timeIntervalSince(lastNotified) < cooldown {
            return (true, false)
        }

        lastNotified = now
        return (true, true)
    }

    mutating func reset() {
        isActive = false
        lastNotified = nil
    }
}
