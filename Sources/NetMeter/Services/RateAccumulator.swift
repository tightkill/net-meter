import Foundation

/// 把相邻两次接口采样差分成功速率。
///
/// 抽成纯类型的目的：睡眠唤醒、网卡切换、计数器回退这些边界全都可以脱离时钟单测。
struct RateAccumulator: Sendable {

    /// 一阶低通系数：越大越跟手，越小越平滑。
    static let smoothing: Double = 0.4

    /// 超过这个间隔视为采样中断（睡眠 / 挂起），跨区间求差不可信。
    static let gapThreshold: TimeInterval = 10

    /// 判断「回绕」还是「重置」的速率上限：10 Gbps。
    static let maxPlausibleRate: Double = 1_250_000_000

    /// 单个接口在一个采样周期内的增量。
    struct Delta: Sendable, Equatable {
        var bytesIn: UInt64 = 0
        var bytesOut: UInt64 = 0
    }

    struct Output: Sendable, Equatable {
        var downRate: Double = 0
        var upRate: Double = 0
        var deltaIn: UInt64 = 0
        var deltaOut: UInt64 = 0
        /// 各接口的增量，按接口分别落盘；顺序与 `physical` 一致。
        var perInterface: [String: Delta] = [:]
        /// 本次为基线重建，`deltaIn/deltaOut` 不应计入会话累计。
        var didReset: Bool = false
    }

    private var previous: InterfaceSample?
    private var previousNames: Set<String> = []
    private var smoothedDown: Double = 0
    private var smoothedUp: Double = 0
    /// 首个有效差分直接取原始值，避免从 0 缓慢爬升导致菜单栏数字偏小。
    private var hasRate = false

    mutating func consume(_ sample: InterfaceSample) -> Output {
        let names = Set(sample.physical.map(\.name))

        defer {
            previous = sample
            previousNames = names
        }

        // 首次采样，或网卡集合变化（Wi-Fi ↔ 有线 ↔ 插拔）：跨接口求差没有意义。
        guard let last = previous, names == previousNames, !names.isEmpty else {
            smoothedDown = 0
            smoothedUp = 0
            hasRate = false
            return Output(didReset: true)
        }

        let elapsed = sample.timestamp.timeIntervalSince(last.timestamp)
        guard elapsed > 0, elapsed < Self.gapThreshold else {
            smoothedDown = 0
            smoothedUp = 0
            hasRate = false
            return Output(didReset: true)
        }

        // 逐接口求差：每个接口是独立的里程计，跨接口相加再相减会丢回绕边界。
        let maxDelta = UInt64(Self.maxPlausibleRate * elapsed)
        var deltaIn: UInt64 = 0
        var deltaOut: UInt64 = 0
        var perInterface: [String: Delta] = [:]

        for interface in sample.physical {
            guard let old = last.physical.first(where: { $0.name == interface.name }) else { continue }

            let inDelta = Self.wrappedDelta(current: interface.inBytes, previous: old.inBytes, maxDelta: maxDelta)
            let outDelta = Self.wrappedDelta(current: interface.outBytes, previous: old.outBytes, maxDelta: maxDelta)
            deltaIn += inDelta
            deltaOut += outDelta

            if inDelta > 0 || outDelta > 0 {
                perInterface[interface.name] = Delta(bytesIn: inDelta, bytesOut: outDelta)
            }
        }

        let rawDown = Double(deltaIn) / elapsed
        let rawUp = Double(deltaOut) / elapsed

        if hasRate {
            smoothedDown = smoothedDown * (1 - Self.smoothing) + rawDown * Self.smoothing
            smoothedUp = smoothedUp * (1 - Self.smoothing) + rawUp * Self.smoothing
        } else {
            smoothedDown = rawDown
            smoothedUp = rawUp
            hasRate = true
        }

        return Output(
            downRate: smoothedDown,
            upRate: smoothedUp,
            deltaIn: deltaIn,
            deltaOut: deltaOut,
            perInterface: perInterface,
            didReset: false
        )
    }

    /// 相邻两次计数之差，兼顾 32 位回绕与接口重置。
    ///
    /// `NET_RT_IFLIST2` 报给第三方进程的字节计数实际只有 32 位（实测恒等于
    /// `netstat` 读数 mod 2³²），约 4.29 GB 就回绕一次。回绕后的增量若超过
    /// 「间隔 × 10 Gbps」这个物理上限，说明更可能是接口重建导致归零，按 0 处理，
    /// 避免凭空多出一笔几 GB 的流量。
    static func wrappedDelta(current: UInt64, previous: UInt64, maxDelta: UInt64) -> UInt64 {
        if current >= previous {
            return current - previous
        }

        let wrapped = current &+ (1 << 32) &- previous
        return wrapped <= maxDelta ? wrapped : 0
    }
}
