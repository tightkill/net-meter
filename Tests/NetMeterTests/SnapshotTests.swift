import AppKit
import SwiftUI
import XCTest
@testable import NetMeter

/// 生成 README 用的界面快照：
///
///     NETMETER_SNAPSHOT_DIR=docs/screenshots \
///     DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
///     swift test --disable-sandbox --filter SnapshotTests
///
/// 用临时库和示例数据离屏渲染真实视图，不读写线上数据库；实时速率与 60 秒曲线来自本机网卡采样。
@MainActor
final class SnapshotTests: XCTestCase {

    // MARK: - 示例数据

    private struct DemoApp {
        let key: String
        let name: String
        let share: Double
        let upRatio: Double
    }

    private struct DemoHost {
        let addr: String
        let domain: String?
        let source: DomainSource?
        let hostname: String?
        let asn: Int?
        let organization: String?
        let share: Double
        let upRatio: Double
    }

    private let demoApps: [DemoApp] = [
        DemoApp(key: "com.google.Chrome", name: "Google Chrome", share: 0.30, upRatio: 0.05),
        DemoApp(key: "com.docker.docker", name: "Docker Desktop", share: 0.20, upRatio: 0.04),
        DemoApp(key: "com.tencent.xinWeChat", name: "WeChat", share: 0.14, upRatio: 0.14),
        DemoApp(key: "cn.qoder.desktop", name: "Qoder CN", share: 0.12, upRatio: 0.10),
        DemoApp(key: "com.apple.Safari", name: "Safari", share: 0.08, upRatio: 0.06),
        DemoApp(key: "com.spotify.client", name: "Spotify", share: 0.06, upRatio: 0.03),
        DemoApp(key: "com.apple.dt.Xcode", name: "Xcode", share: 0.06, upRatio: 0.09),
        DemoApp(key: "com.apple.finder", name: "Finder", share: 0.04, upRatio: 0.06),
    ]

    private let demoHosts: [DemoHost] = [
        DemoHost(addr: "140.82.112.3", domain: "github.com", source: .sni, hostname: nil,
                 asn: 36459, organization: "GitHub, Inc.", share: 0.13, upRatio: 0.07),
        DemoHost(addr: "140.82.114.6", domain: "api.github.com", source: .sni, hostname: nil,
                 asn: 36459, organization: "GitHub, Inc.", share: 0.09, upRatio: 0.08),
        DemoHost(addr: "185.199.108.133", domain: "objects.githubusercontent.com", source: .sni, hostname: nil,
                 asn: 36459, organization: "GitHub, Inc.", share: 0.12, upRatio: 0.03),
        DemoHost(addr: "3.5.128.10", domain: "registry-1.docker.io", source: .sni, hostname: nil,
                 asn: 16509, organization: "Amazon.com, Inc.", share: 0.16, upRatio: 0.03),
        DemoHost(addr: "104.18.121.25", domain: "production.cloudflare.docker.com", source: .dns, hostname: nil,
                 asn: 13335, organization: "Cloudflare, Inc.", share: 0.12, upRatio: 0.04),
        DemoHost(addr: "142.250.66.78", domain: "www.google.com", source: .sni, hostname: nil,
                 asn: 15169, organization: "Google LLC", share: 0.08, upRatio: 0.05),
        DemoHost(addr: "142.250.66.74", domain: "update.googleapis.com", source: .sni, hostname: nil,
                 asn: 15169, organization: "Google LLC", share: 0.06, upRatio: 0.06),
        DemoHost(addr: "151.101.1.229", domain: "cdn.jsdelivr.net", source: .sni, hostname: nil,
                 asn: 54113, organization: "Fastly, Inc.", share: 0.08, upRatio: 0.03),
        DemoHost(addr: "101.226.4.6", domain: "weixin.qq.com", source: .sni, hostname: nil,
                 asn: 4134, organization: "Tencent Building, Kejizhongyi Avenue", share: 0.06, upRatio: 0.12),
        DemoHost(addr: "35.186.224.47", domain: "api.spotify.com", source: .sni, hostname: nil,
                 asn: 15169, organization: "Google LLC", share: 0.04, upRatio: 0.04),
        DemoHost(addr: "52.94.236.248", domain: nil, source: nil,
                 hostname: "ec2-52-94-236-248.compute-1.amazonaws.com",
                 asn: 16509, organization: "Amazon.com, Inc.", share: 0.04, upRatio: 0.05),
        DemoHost(addr: "23.45.67.89", domain: nil, source: nil, hostname: nil,
                 asn: 20940, organization: "Akamai International B.V.", share: 0.02, upRatio: 0.04),
    ]

    /// 昨天 → 6 天前的日流量倍率。
    private let dayFactors: [Double] = [1.20, 1.12, 0.72, 1.28, 0.90, 0.58]
    /// 活跃时段平均每分钟下行字节数的基准。
    private let baseDownPerMinute = 4_800_000.0

    private final class SeedState {
        var done = false
        var error: Error?
    }

    // MARK: - 入口

    func testRenderSnapshotsWhenRequested() throws {
        guard let dirPath = ProcessInfo.processInfo.environment["NETMETER_SNAPSHOT_DIR"], !dirPath.isEmpty else {
            throw XCTSkip("设置 NETMETER_SNAPSHOT_DIR 后生成本地界面快照")
        }
        let dir = URL(fileURLWithPath: dirPath, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        NSApplication.shared.setActivationPolicy(.accessory)

        let now = Date()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("netmeter-snapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbPath = tempDir.appendingPathComponent("metrics.db").path
        setenv("NETMETER_DB_PATH", dbPath, 1)
        defer { unsetenv("NETMETER_DB_PATH") }

        let state = SeedState()
        Task { @MainActor in
            do {
                try await self.seedDemoData(at: dbPath, now: now)
            } catch {
                state.error = error
            }
            state.done = true
        }
        pump(until: { state.done }, timeout: 30)
        if let error = state.error { throw error }

        let monitor = TrafficMonitor(collectsFlows: false)
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "com.mac-utils.netmeter.snapshot")!)
        // 快照里展示「已配置规则」的正常状态，而不是默认的注释示例
        settings.groupingRulesText = """
        googlevideo.com => YouTube
        *.github.com => GitHub
        registry-1.docker.io => Docker Hub
        """

        // 实时速率与 60 秒曲线来自本机网卡采样，等曲线填满再截图
        let waitTimeout = ProcessInfo.processInfo.environment["NETMETER_SNAPSHOT_WAIT"].flatMap(Double.init) ?? 75
        pump(until: { monitor.snapshot.history.count >= TrafficMonitor.historyLength }, timeout: waitTimeout)

        for (schemeName, scheme) in [("dark", ColorScheme.dark), ("light", ColorScheme.light)] {
            for section in MainSection.allCases {
                let root = MainWindowView(monitor: monitor, settings: settings, initialSection: section)
                    .environment(\.colorScheme, scheme)
                try captureMainWindow(
                    root,
                    name: "main_\(section.rawValue)_\(schemeName).png",
                    height: contentHeight(for: section),
                    scheme: scheme,
                    in: dir
                )
            }
            let popover = MenuBarContent(monitor: monitor)
                .environment(\.colorScheme, scheme)
            try capturePopover(popover, name: "menubar_\(schemeName).png", scheme: scheme, in: dir)
        }

        monitor.stop()
    }

    /// 概览和设置内容较长，按内容高度取窗口尺寸，避免长页在截图里被截断。
    private func contentHeight(for section: MainSection) -> CGFloat {
        switch section {
        case .overview: return 840
        case .settings: return 940
        default: return 660
        }
    }

    // MARK: - 示例数据

    private func seedDemoData(at path: String, now: Date) async throws {
        let store = try Store(path: path)
        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: now)
        let todayStartEpoch = Int64(todayStart.timeIntervalSince1970)
        let nowEpoch = Int64(now.timeIntervalSince1970)
        let currentMinute = nowEpoch - nowEpoch % 60

        var hourIface: [MinuteBucket] = []
        var hourApps: [MinuteBucket] = []
        var hourHosts: [MinuteBucket] = []
        var minuteIface: [MinuteBucket] = []
        var minuteApps: [MinuteBucket] = []
        var minuteHosts: [MinuteBucket] = []

        // 近 6 天按小时桶写入（历史日期的汇总只读小时桶）
        for offset in 1...6 {
            guard let day = calendar.date(byAdding: .day, value: -offset, to: todayStart) else { continue }
            let dayStart = Int64(day.timeIntervalSince1970)
            let dayFactor = dayFactors[offset - 1]
            for hour in 0..<24 {
                let ts = dayStart + Int64(hour * 3600)
                let down = baseDownPerMinute * 60
                    * activityFactor(hour: Double(hour) + 0.5)
                    * dayFactor
                    * noise(seed: Int(ts / 3600))
                appendBuckets(ts: ts, attributedDown: down, iface: &hourIface, apps: &hourApps, hosts: &hourHosts)
            }
        }

        // 今天按分钟桶写入
        var ts = todayStartEpoch
        while ts <= currentMinute {
            let date = Date(timeIntervalSince1970: TimeInterval(ts))
            let hour = Double(calendar.component(.hour, from: date))
                + Double(calendar.component(.minute, from: date)) / 60
            let down = baseDownPerMinute * activityFactor(hour: hour) * noise(seed: Int(ts / 60))
            appendBuckets(ts: ts, attributedDown: down, iface: &minuteIface, apps: &minuteApps, hosts: &minuteHosts)
            ts += 60
        }

        for host in demoHosts {
            if let asn = host.asn {
                try await store.updateHostASN(host.addr, asn: asn, country: nil, organization: host.organization)
            }
            if let domain = host.domain, let source = host.source {
                try await store.updateHostDomains([
                    DomainEvent(address: host.addr, domain: domain, source: source)
                ])
            }
            if let hostname = host.hostname {
                try await store.updateHostname(host.addr, hostname: hostname)
            }
        }

        let names = Dictionary(uniqueKeysWithValues: demoApps.map { ($0.key, $0.name) })
        try await store.appendIface(hourIface, resolution: 3600)
        try await store.appendApps(hourApps, names: names, resolution: 3600)
        try await store.appendHosts(hourHosts, resolution: 3600)
        try await store.appendIface(minuteIface)
        try await store.appendApps(minuteApps, names: names)
        try await store.appendHosts(minuteHosts)
    }

    private func appendBuckets(
        ts: Int64,
        attributedDown: Double,
        iface: inout [MinuteBucket],
        apps: inout [MinuteBucket],
        hosts: inout [MinuteBucket]
    ) {
        let appIns = distribute(attributedDown, shares: demoApps.map(\.share))
        var sumIn: UInt64 = 0
        var sumOut: UInt64 = 0
        for (index, app) in demoApps.enumerated() {
            let bytesIn = appIns[index]
            let bytesOut = UInt64((Double(bytesIn) * app.upRatio).rounded())
            sumIn &+= bytesIn
            sumOut &+= bytesOut
            apps.append(MinuteBucket(minuteStart: ts, key: app.key, bytesIn: bytesIn, bytesOut: bytesOut))
        }

        let hostIns = distribute(attributedDown, shares: demoHosts.map(\.share))
        for (index, host) in demoHosts.enumerated() {
            let bytesIn = hostIns[index]
            let bytesOut = UInt64((Double(bytesIn) * host.upRatio).rounded())
            hosts.append(MinuteBucket(minuteStart: ts, key: host.addr, bytesIn: bytesIn, bytesOut: bytesOut))
        }

        // 网卡总量比已归因合计略高，给「未归属」留出约 7%
        iface.append(MinuteBucket(
            minuteStart: ts,
            key: "en0",
            bytesIn: UInt64(Double(sumIn) / 0.93),
            bytesOut: UInt64(Double(sumOut) / 0.95)
        ))
    }

    private func distribute(_ total: Double, shares: [Double]) -> [UInt64] {
        var values = shares.map { UInt64((total * $0).rounded()) }
        let target = UInt64(total.rounded())
        let sum = values.reduce(0, +)
        guard let largest = shares.indices.max(by: { shares[$0] < shares[$1] }) else { return values }
        if sum < target {
            values[largest] += target - sum
        } else if sum > target {
            values[largest] -= min(values[largest], sum - target)
        }
        return values
    }

    /// 平滑的日活跃曲线（每小时）：凌晨低，上午与晚间两个高峰。
    private func activityFactor(hour: Double) -> Double {
        func bump(_ center: Double, _ width: Double, _ height: Double) -> Double {
            height * exp(-pow((hour - center) / width, 2))
        }
        return 0.07
            + bump(10.5, 2.1, 0.62)
            + bump(15.5, 2.4, 0.58)
            + bump(20.5, 2.2, 0.72)
    }

    /// 固定种子的伪随机波动，范围 0.80…1.20。
    private func noise(seed: Int) -> Double {
        var x = UInt64(bitPattern: Int64(seed)) &+ 0x9E37_79B9_7F4A_7C15
        x = (x ^ (x >> 30)) &* 0xBF58_476D_1CE4_E5B9
        x = (x ^ (x >> 27)) &* 0x94D0_49BB_1331_11EB
        x ^= x >> 31
        return 0.80 + Double(x % 10_000) / 10_000 * 0.40
    }

    // MARK: - 离屏渲染

    private func pump(until condition: () -> Bool, timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
    }

    private func captureMainWindow<V: View>(
        _ root: V,
        name: String,
        height: CGFloat,
        scheme: ColorScheme,
        in dir: URL
    ) throws {
        let contentSize = NSSize(width: 960, height: height)
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(origin: .zero, size: contentSize)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.title = "NetMeter"
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.backgroundColor = .windowBackgroundColor
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: -8000, y: -8000))
        window.orderFront(nil)
        hosting.layoutSubtreeIfNeeded()

        // 等 SwiftUI 的 .task 拉完数据、Charts 完成首帧布局
        pump(until: { false }, timeout: 1.4)
        hosting.layoutSubtreeIfNeeded()
        pump(until: { false }, timeout: 0.4)

        let target = window.contentView?.superview ?? hosting
        try writePNG(of: target, name: name, in: dir)

        window.orderOut(nil)
        window.contentView = nil
    }

    private func capturePopover<V: View>(
        _ root: V,
        name: String,
        scheme: ColorScheme,
        in dir: URL
    ) throws {
        let hosting = NSHostingView(rootView: PopoverSurface(content: root))
        let fitting = hosting.fittingSize
        let size = NSSize(width: 324, height: ceil(fitting.height))
        hosting.frame = NSRect(origin: .zero, size: size)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: -8000, y: -8000))
        window.orderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        pump(until: { false }, timeout: 0.8)
        hosting.layoutSubtreeIfNeeded()

        try writePNG(of: hosting, name: name, in: dir)

        window.orderOut(nil)
        window.contentView = nil
    }

    private func writePNG(of view: NSView, name: String, in dir: URL) throws {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bounds = view.bounds
        let scale: CGFloat = 2
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(bounds.width * scale),
            pixelsHigh: Int(bounds.height * scale),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw NSError(domain: "NetMeterSnapshot", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "无法为 \(name) 创建位图"])
        }
        rep.size = bounds.size
        view.cacheDisplay(in: bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "NetMeterSnapshot", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "无法编码 PNG \(name)"])
        }
        try data.write(to: dir.appendingPathComponent(name))
        print("SNAPSHOT \(name) \(Int(bounds.width))x\(Int(bounds.height))pt -> \(rep.pixelsWide)x\(rep.pixelsHigh)px")
    }
}

/// 菜单栏弹窗的底色与圆角，模拟系统弹窗外观。
private struct PopoverSurface<Content: View>: View {
    let content: Content

    var body: some View {
        content
            .background(Color(nsColor: .windowBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
