import Foundation

/// 周期性拉起 `nettop` 采样，差分出「每个应用这一轮用了多少流量」。
///
/// 采样本身在后台线程（进程启动约 30 ms），解析完再回主线程做差分与身份解析，
/// 避免阻塞菜单栏的 1 Hz 刷新。
@MainActor
final class FlowCollector {

    struct Sample: Sendable, Equatable {
        let identity: AppIdentity
        let bytesIn: UInt64
        let bytesOut: UInt64
    }

    struct HostSample: Sendable, Equatable {
        let host: String
        let bytesIn: UInt64
        let bytesOut: UInt64
    }

    var onAppSample: (([Sample]) -> Void)?
    var onHostSample: (([HostSample]) -> Void)?

    private(set) var lastSampleAt: Date?
    private(set) var lastError: String?
    private(set) var trackedFlows = 0

    private let interval: TimeInterval
    private var timer: Timer?
    private var diff = FlowDiff()
    private var identities: [Int32: (name: String, identity: AppIdentity)] = [:]
    private var isSampling = false

    init(interval: TimeInterval = 2) {
        self.interval = interval
    }

    func start() {
        guard timer == nil else { return }

        // 立刻采一次建立基线，否则第一轮所有连接都会被当成「首次出现」而漏掉。
        tick()

        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
        timer.tolerance = interval * 0.2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        guard !isSampling else { return }
        isSampling = true

        Task.detached(priority: .utility) { [weak self] in
            let snapshot = Self.capture()
            await MainActor.run {
                guard let self else { return }
                self.isSampling = false
                self.handle(snapshot)
            }
        }
    }

    private func handle(_ snapshot: NettopSnapshot?) {
        guard let snapshot else {
            lastError = "nettop 采样失败"
            return
        }

        lastError = nil
        lastSampleAt = Date()
        trackedFlows = snapshot.flows.count

        let deltas = diff.consume(snapshot)
        guard !deltas.isEmpty else { return }

        var byPID: [Int32: Totals] = [:]
        var byHost: [String: Totals] = [:]
        for delta in deltas {
            var pidTotals = byPID[delta.pid, default: .zero]
            pidTotals.bytesIn += delta.bytesIn
            pidTotals.bytesOut += delta.bytesOut
            byPID[delta.pid] = pidTotals

            var hostTotals = byHost[delta.host, default: .zero]
            hostTotals.bytesIn += delta.bytesIn
            hostTotals.bytesOut += delta.bytesOut
            byHost[delta.host] = hostTotals
        }

        let namesByPID = Dictionary(
            snapshot.processes.map { ($0.pid, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )

        // 同一个 bundle 可能有多个进程（如多个浏览器渲染进程），按身份合并。
        var merged: [String: Sample] = [:]
        for (pid, totals) in byPID {
            let identity = identity(for: pid, fallbackName: namesByPID[pid] ?? "pid \(pid)")
            var sample = merged[identity.key] ?? Sample(identity: identity, bytesIn: 0, bytesOut: 0)
            sample = Sample(
                identity: identity,
                bytesIn: sample.bytesIn + totals.bytesIn,
                bytesOut: sample.bytesOut + totals.bytesOut
            )
            merged[identity.key] = sample
        }

        onAppSample?(Array(merged.values))
        onHostSample?(
            byHost.map { HostSample(host: $0.key, bytesIn: $0.value.bytesIn, bytesOut: $0.value.bytesOut) }
        )
    }

    private func identity(for pid: Int32, fallbackName: String) -> AppIdentity {
        if let cached = identities[pid], cached.name == fallbackName {
            return cached.identity
        }

        let identity = AppResolver.resolve(pid: pid, fallbackName: fallbackName)
        identities[pid] = (fallbackName, identity)
        return identity
    }

    // MARK: 子进程

    /// `Process` 不是 Sendable，看门狗需要一个可跨线程持有的包装。
    private final class ProcessBox: @unchecked Sendable {
        let process: Process
        init(_ process: Process) { self.process = process }
    }

    nonisolated private static func capture() -> NettopSnapshot? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        // `-n` 关闭反向解析：开启时单次采样要 4.2 s，关掉只要 30 ms。
        process.arguments = ["-x", "-n", "-m", "tcp", "-l", "1", "-J", "bytes_in,bytes_out,state"]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }

        // 看门狗：nettop 万一卡住，1.5 s 后结束它，避免采集永久停摆。
        let box = ProcessBox(process)
        let watchdog = DispatchWorkItem {
            if box.process.isRunning {
                box.process.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5, execute: watchdog)

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()

        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return nil }
        return NettopParser.parse(text)
    }
}
