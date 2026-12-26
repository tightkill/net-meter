import Combine
import Foundation

// MARK: - 模型

/// 秒级速率采样点，用于绘制实时曲线。
struct RatePoint: Sendable, Equatable {
    let down: Double
    let up: Double
}

/// 界面消费的一帧数据。
struct TrafficSnapshot: Sendable, Equatable {
    var downRate: Double = 0
    var upRate: Double = 0
    var sessionIn: UInt64 = 0
    var sessionOut: UInt64 = 0
    var interfaceName: String = "—"
    var history: [RatePoint] = []

    static let empty = TrafficSnapshot()
}

// MARK: - TrafficMonitor

/// 1 Hz 采样网卡计数器，差分出实时速率；同时驱动 2 秒一次的进程级采样，
/// 把增量沉淀成分钟桶落库。
///
/// 网卡采样在主线程（`sysctl` 单次 < 1 ms）；进程采样在后台线程拉起 `nettop`
/// 子进程，解析完再回主线程差分。数据库读写走 `Store` actor。
@MainActor
final class TrafficMonitor: ObservableObject {

    /// 曲线保留的秒数。
    static let historyLength = 60

    /// 每多少秒把已完成的分钟桶冲刷一次。
    static let flushIntervalTicks = 5

    /// 每多少秒重算一次「近 7 天」。
    static let historyRefreshTicks = 60

    /// 两次汇总/清理之间的最小间隔。
    static let maintenanceInterval: TimeInterval = 3600

    @Published private(set) var snapshot: TrafficSnapshot = .empty
    @Published private(set) var today: Totals = .zero
    @Published private(set) var recentDays: [DayTotal] = []
    @Published private(set) var lastError: String?
    @Published private(set) var storageError: String?

    /// 应用排行（窗口用）。
    @Published private(set) var appUsage: [AppUsage] = []
    @Published private(set) var unattributed: Totals = .zero
    @Published private(set) var appUsageDays: Int = 0

    /// 目标排行（窗口用）。
    @Published private(set) var hostUsage: [HostUsage] = []
    @Published private(set) var hostUsageDays: Int = 0
    /// 目标列表的聚合方式，由窗口直接绑定。
    @Published var hostGrouping: HostGrouping = .domain
    /// 抓包状态提示（无权限 / 失败时为文案，正常为 nil）。
    @Published private(set) var captureStatus: String?
    /// 当前是否处于超阈值状态，菜单栏据此变色。
    @Published private(set) var isAlerting = false

    /// 存储层。时间线窗口直接复用同一个 actor，不另开 SQLite 连接。
    let store: Store?
    private let settings = SettingsStore.shared
    private let flowCollector = FlowCollector()
    private let hostResolver = HostResolver()
    private let asnResolver = ASNResolver()
    private let domainCollector = DomainCollector()
    private var alertGate = AlertGate()

    private var timer: Timer?
    private var accumulator = RateAccumulator()
    private var ifaceBuckets = MinuteBucketBuilder()
    private var appBuckets = MinuteBucketBuilder()
    private var hostBuckets = MinuteBucketBuilder()
    private var appNames: [String: String] = [:]
    private var hostNames: [String: String] = [:]
    private var asnCache: [String: ASNInfo] = [:]
    private var domainCache: [String: DomainEvent] = [:]
    private var pendingDomains: [String: DomainEvent] = [:]
    private var captureDevice: String?

    private var sessionIn: UInt64 = 0
    private var sessionOut: UInt64 = 0
    private var history: [RatePoint] = []

    /// 库里已经统计到的今日总量（不含内存里的未落盘部分）。
    private var todayBase: Totals = .zero
    private var currentDayStart: Date
    private var tickCount = 0
    private var lastMaintenance: Date?
    private var isFlushing = false
    private var isClearingHistory = false
    /// 清理历史后递增，丢弃清理前发起、清理后才返回的旧查询结果。
    private var dataGeneration = 0
    /// 为 false 时只采集网卡速率，不跑 nettop / 抓包；界面快照用。
    private let collectsFlows: Bool

    /// 菜单栏标签在窗口从未打开时也要更新，因此采样在初始化时即启动，
    /// 而不是等界面 `.onAppear`。
    init(collectsFlows: Bool = true) {
        self.collectsFlows = collectsFlows
        currentDayStart = Calendar.current.startOfDay(for: Date())

        var opened: Store?
        var openError: String?
        do {
            opened = try Store(path: Store.defaultPath())
        } catch {
            openError = "无法打开数据库：\(error)"
        }
        store = opened

        if collectsFlows {
            wireFlowCollector()
        }
        start()
        storageError = openError

        if opened != nil {
            loadFromStore()
            runMaintenance(force: true)
            // 启动时就补齐今天已出现目标的域名，窗口打开时不必等第二轮刷新。
            loadHostUsage(days: 1)
        }
    }

    func start(interval: TimeInterval = 1) {
        guard timer == nil else { return }

        if let baseline = try? InterfaceSampler.read() {
            _ = accumulator.consume(baseline)
            snapshot.interfaceName = Self.interfaceLabel(for: baseline)
            if collectsFlows {
                startDomainCapture(device: baseline.physical.first?.name)
            }
        }

        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
        timer.tolerance = interval * 0.1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        if collectsFlows {
            flowCollector.start()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        flowCollector.stop()
        domainCollector.stop()
    }

    // MARK: 采样

    private func tick() {
        guard let sample = try? InterfaceSampler.read() else {
            let message = "读取网卡计数器失败"
            if lastError != message { lastError = message }
            return
        }
        if lastError != nil { lastError = nil }

        let output = accumulator.consume(sample)

        if output.didReset {
            // 基线重建：不计入会话累计，也不往曲线里塞一个假尖峰。
        } else {
            for (iface, delta) in output.perInterface {
                ifaceBuckets.add(delta, key: iface, at: sample.timestamp)
            }

            sessionIn += output.deltaIn
            sessionOut += output.deltaOut

            history.append(RatePoint(down: output.downRate, up: output.upRate))
            if history.count > Self.historyLength {
                history.removeFirst(history.count - Self.historyLength)
            }

            let updatedToday = todayBase + ifaceBuckets.pendingTotals
            if updatedToday != today { today = updatedToday }

            tickCount += 1
            if tickCount % Self.flushIntervalTicks == 0 {
                flush(at: sample.timestamp)
            }
            if tickCount % Self.historyRefreshTicks == 0 {
                refreshRecentDays()
            }
        }

        rolloverIfNeeded(at: sample.timestamp)

        // 主网卡变化（Wi-Fi ↔ 有线）时把抓包会话挪过去
        let primary = sample.physical.first?.name
        if collectsFlows, primary != captureDevice {
            startDomainCapture(device: primary)
        }

        snapshot = TrafficSnapshot(
            downRate: output.downRate,
            upRate: output.upRate,
            sessionIn: sessionIn,
            sessionOut: sessionOut,
            interfaceName: Self.interfaceLabel(for: sample),
            history: history
        )

        updateAlert(down: output.downRate, up: output.upRate)
    }

    // MARK: 阈值提醒

    private func updateAlert(down: Double, up: Double) {
        guard settings.alertsEnabled else {
            if isAlerting { isAlerting = false }
            alertGate.reset()
            return
        }

        let peak = max(down, up)
        let result = alertGate.update(
            rate: peak,
            threshold: settings.thresholdBytesPerSecond,
            cooldown: settings.cooldown,
            now: Date()
        )
        if isAlerting != result.active { isAlerting = result.active }

        guard result.notify else { return }
        let direction = down >= up ? "下行" : "上行"
        NotificationPermission.post(
            title: "流量超过阈值",
            body: "\(direction) \(ByteFormat.rate(peak))，阈值 \(ByteFormat.rate(settings.thresholdBytesPerSecond))"
        )
    }

    // MARK: 进程级采集

    private func wireFlowCollector() {
        flowCollector.onAppSample = { [weak self] samples in
            guard let self else { return }
            let now = Date()

            for sample in samples {
                self.appBuckets.add(
                    bytesIn: sample.bytesIn,
                    bytesOut: sample.bytesOut,
                    key: sample.identity.key,
                    at: now
                )
                self.appNames[sample.identity.key] = sample.identity.name
            }
        }

        flowCollector.onHostSample = { [weak self] samples in
            guard let self else { return }
            let now = Date()

            for sample in samples {
                self.hostBuckets.add(
                    bytesIn: sample.bytesIn,
                    bytesOut: sample.bytesOut,
                    key: sample.host,
                    at: now
                )

                if let cached = self.hostResolver.cachedName(for: sample.host) {
                    self.hostNames[sample.host] = cached
                    continue
                }

                _ = self.requestResolution(for: sample.host)
            }
        }
    }

    /// 触发一次域名与 ASN 解析；成功后更新内存缓存并回写数据库。
    @discardableResult
    private func requestResolution(for addr: String) -> Bool {
        var started = hostResolver.resolve(addr) { [weak self] name in
            guard let self, let name else { return }
            self.hostNames[addr] = name

            Task { [weak self] in
                guard let self, let store = self.store else { return }
                try? await store.updateHostname(addr, hostname: name)
            }
        }

        if asnResolver.resolve(addr, completion: { [weak self] info in
            guard let self, let info else { return }
            self.asnCache[addr] = info

            Task { [weak self] in
                guard let self, let store = self.store else { return }
                try? await store.updateHostASN(
                    addr,
                    asn: info.asn,
                    country: info.country,
                    organization: info.organization
                )
            }
        }) {
            started = true
        }

        return started
    }

    // MARK: 域名抓包

    private func startDomainCapture(device: String?) {
        guard let device else { return }
        captureDevice = device

        domainCollector.onStatus = { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch status {
                case .running:
                    self.captureStatus = nil
                case .denied(let message):
                    self.captureStatus = "无抓包权限：\(message)"
                case .failed(let message):
                    self.captureStatus = "抓包失败：\(message)"
                case .idle:
                    self.captureStatus = nil
                }
            }
        }

        domainCollector.onEvents = { [weak self] events in
            Task { @MainActor [weak self] in
                self?.handleDomainEvents(events)
            }
        }

        domainCollector.start(device: device)
    }

    private func handleDomainEvents(_ events: [DomainEvent]) {
        for event in events {
            // 已有更高优先级的来源时忽略，例如先看到 SNI 又来了一条 DNS
            if let existing = domainCache[event.address], existing.source.priority > event.source.priority {
                continue
            }
            domainCache[event.address] = event
            pendingDomains[event.address] = event
        }
    }

    // MARK: 落盘

    /// 把已完成的分钟桶交给数据库；失败时放回内存，下一轮重试。
    private func flush(at date: Date) {
        guard let store, !isFlushing, !isClearingHistory else { return }

        let ifaceBatch = ifaceBuckets.drainCompleted(before: date)
        let appBatch = appBuckets.drainCompleted(before: date)
        let hostBatch = hostBuckets.drainCompleted(before: date)
        let domainBatch = Array(pendingDomains.values)
        pendingDomains.removeAll()

        guard !ifaceBatch.isEmpty || !appBatch.isEmpty || !hostBatch.isEmpty || !domainBatch.isEmpty else {
            return
        }

        isFlushing = true
        let names = appNames

        Task { [weak self] in
            do {
                if !ifaceBatch.isEmpty {
                    try await store.appendIface(ifaceBatch)
                }
                if !appBatch.isEmpty {
                    try await store.appendApps(appBatch, names: names)
                }
                if !hostBatch.isEmpty {
                    try await store.appendHosts(hostBatch)
                }
                if !domainBatch.isEmpty {
                    try await store.updateHostDomains(domainBatch)
                }

                await MainActor.run {
                    guard let self else { return }
                    self.isFlushing = false

                    // 只把属于「今天」的桶计入今日基数：跨天时的昨日残留不能算进来。
                    let dayStart = Int64(self.currentDayStart.timeIntervalSince1970)
                    let todayBuckets = ifaceBatch.filter { $0.minuteStart >= dayStart }
                    self.todayBase += todayBuckets.reduce(Totals.zero) {
                        $0 + Totals(bytesIn: $1.bytesIn, bytesOut: $1.bytesOut)
                    }
                    self.today = self.todayBase + self.ifaceBuckets.pendingTotals
                    if self.storageError != nil {
                        self.storageError = nil
                    }
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    self.ifaceBuckets.restore(ifaceBatch)
                    self.appBuckets.restore(appBatch)
                    self.hostBuckets.restore(hostBatch)
                    for event in domainBatch {
                        self.pendingDomains[event.address] = event
                    }
                    self.isFlushing = false
                    self.storageError = "写入失败：\(error)"
                }
            }
        }
    }

    // MARK: 手动清理

    /// 清理历史记录。`keepingDays == nil` 清空全部；否则保留最近 N 个自然日。
    ///
    /// 返回 nil 表示成功，否则为错误信息。清空全部时会丢弃内存中尚未落盘的桶，
    /// 避免旧数据在下一轮冲刷时又写回数据库。
    func clearHistory(keepingDays: Int?) async -> String? {
        guard let store else { return "数据库不可用" }

        isClearingHistory = true
        defer { isClearingHistory = false }

        // 等在途冲刷完成，避免它和删除交错后把旧桶写回来。
        while isFlushing {
            try? await Task.sleep(for: .milliseconds(50))
        }

        if keepingDays == nil {
            ifaceBuckets.reset()
            appBuckets.reset()
            hostBuckets.reset()
            pendingDomains.removeAll()
        }

        do {
            try await store.clearHistory(keepingDays: keepingDays)
        } catch {
            return "清理失败：\(error)"
        }

        let reloadedToday: Totals
        if keepingDays == nil {
            reloadedToday = .zero
        } else {
            reloadedToday = (try? await store.todayTotals()) ?? .zero
        }
        todayBase = reloadedToday
        today = todayBase + ifaceBuckets.pendingTotals
        recentDays = (try? await store.dailyTotals(days: 7)) ?? []
        appUsage = []
        unattributed = .zero
        hostUsage = []
        dataGeneration &+= 1
        return nil
    }

    private func loadFromStore() {
        guard let store else { return }

        Task {
            let todayTotals = (try? await store.todayTotals()) ?? .zero
            let days = (try? await store.dailyTotals(days: 7)) ?? []

            await MainActor.run {
                self.todayBase = todayTotals
                self.today = todayTotals + self.ifaceBuckets.pendingTotals
                self.recentDays = days
            }
        }
    }

    private func refreshRecentDays() {
        guard let store else { return }

        Task {
            let days = (try? await store.dailyTotals(days: 7)) ?? []
            await MainActor.run { self.recentDays = days }
        }
    }

    /// 应用排行。`days == 0` 表示今天，`1` 表示 24 小时（等同今天），`7` 表示近 7 天。
    func loadAppUsage(days: Int) {
        guard let store else { return }

        let calendar = Calendar.current
        let now = Date()
        let todayStart = calendar.startOfDay(for: now)
        let since: Date = days <= 1
            ? todayStart
            : calendar.date(byAdding: .day, value: -(days - 1), to: todayStart) ?? todayStart
        let generation = dataGeneration

        Task {
            let usage = (try? await store.appUsage(since: since, now: now, calendar: calendar)) ?? []
            let dayTotals = (try? await store.dailyTotals(days: max(days, 1), now: now, calendar: calendar)) ?? []

            let ifaceTotal = dayTotals.reduce(Totals.zero) { $0 + $1.totals }
            let attributed = usage.reduce(Totals.zero) { $0 + $1.totals }

            // 采样有先后，归因可能略超网卡总量，差额按 0 兜底。
            let unattributed = Totals(
                bytesIn: max(0, ifaceTotal.bytesIn - min(ifaceTotal.bytesIn, attributed.bytesIn)),
                bytesOut: max(0, ifaceTotal.bytesOut - min(ifaceTotal.bytesOut, attributed.bytesOut))
            )

            await MainActor.run {
                guard generation == self.dataGeneration else { return }
                self.appUsage = usage
                self.unattributed = unattributed
                self.appUsageDays = days
            }
        }
    }

    /// 目标排行。`days <= 1` 表示今天，`7` 表示近 7 天。
    func loadHostUsage(days: Int) {
        guard let store else { return }

        let calendar = Calendar.current
        let now = Date()
        let todayStart = calendar.startOfDay(for: now)
        let since: Date = days <= 1
            ? todayStart
            : calendar.date(byAdding: .day, value: -(days - 1), to: todayStart) ?? todayStart
        let generation = dataGeneration

        Task {
            let usage = (try? await store.hostUsage(since: since, now: now, calendar: calendar)) ?? []

            await MainActor.run {
                guard generation == self.dataGeneration else { return }
                // 内存里刚解析出的名字 / ASN 优先于库里的旧值，避免窗口刷新滞后。
                self.hostUsage = usage.map { entry in
                    let freshName = self.hostNames[entry.addr]
                    let info = self.asnCache[entry.addr]
                    let cachedDomain = self.domainCache[entry.addr]
                    guard freshName != nil || info != nil || cachedDomain != nil else { return entry }

                    return HostUsage(
                        hostID: entry.hostID,
                        addr: entry.addr,
                        hostname: freshName ?? entry.hostname,
                        domain: cachedDomain?.domain ?? entry.domain,
                        domainPriority: cachedDomain.map { $0.source.priority } ?? entry.domainPriority,
                        asn: info?.asn ?? entry.asn,
                        organization: info?.organization ?? entry.organization,
                        totals: entry.totals
                    )
                }
                self.hostUsageDays = days

                // 打开窗口时按需解析：长连接可能一直没有增量，靠流量触发会永远解析不到。
                var started = false
                for entry in usage.prefix(40) where entry.hostname == nil || entry.asn == nil {
                    if self.requestResolution(for: entry.addr) {
                        started = true
                    }
                }

                if started {
                    Task { [self] in
                        try? await Task.sleep(for: .seconds(2))
                        self.loadHostUsage(days: days)
                    }
                }
            }
        }
    }

    private func runMaintenance(force: Bool = false) {
        guard let store else { return }

        let now = Date()
        if !force, let last = lastMaintenance, now.timeIntervalSince(last) < Self.maintenanceInterval {
            return
        }
        lastMaintenance = now

        Task {
            do {
                try await store.maintain(now: now)
            } catch {
                await MainActor.run { self.storageError = "汇总失败：\(error)" }
            }
        }
    }

    // MARK: 跨天

    private func rolloverIfNeeded(at date: Date) {
        let dayStart = Calendar.current.startOfDay(for: date)
        guard dayStart != currentDayStart else { return }

        currentDayStart = dayStart

        // 昨天的残留先落盘，再清零今日基数；flush 内部只会把今天的桶计入基数。
        flush(at: date)
        todayBase = .zero
        today = ifaceBuckets.pendingTotals
        refreshRecentDays()
    }

    private static func interfaceLabel(for sample: InterfaceSample) -> String {
        let names = sample.physical.map(\.name)
        return names.isEmpty ? "无活动网卡" : names.joined(separator: " + ")
    }
}
