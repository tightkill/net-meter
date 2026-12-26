import XCTest
@testable import NetMeter

// MARK: - 分钟桶

final class MinuteBucketBuilderTests: XCTestCase {

    /// 分钟对齐的基准时间。
    private let base = Date(timeIntervalSince1970: 1_700_000_040)

    func testSameMinuteIsMerged() {
        var builder = MinuteBucketBuilder()
        builder.add(.init(bytesIn: 100, bytesOut: 10), key: "en0", at: base)
        builder.add(.init(bytesIn: 50, bytesOut: 5), key: "en0", at: base.addingTimeInterval(20))

        XCTAssertEqual(builder.pendingTotals, Totals(bytesIn: 150, bytesOut: 15))

        let drained = builder.drainCompleted(before: base.addingTimeInterval(60))
        XCTAssertEqual(drained.count, 1)
        XCTAssertEqual(drained[0].minuteStart, Int64(base.timeIntervalSince1970))
        XCTAssertEqual(drained[0].bytesIn, 150)
        XCTAssertEqual(drained[0].bytesOut, 15)
    }

    func testCurrentMinuteIsKept() {
        var builder = MinuteBucketBuilder()
        builder.add(.init(bytesIn: 100, bytesOut: 10), key: "en0", at: base)

        XCTAssertTrue(builder.drainCompleted(before: base.addingTimeInterval(30)).isEmpty)
        XCTAssertEqual(builder.pendingTotals.bytesIn, 100)

        XCTAssertEqual(builder.drainCompleted(before: base.addingTimeInterval(61)).count, 1)
        XCTAssertEqual(builder.pendingTotals, .zero)
    }

    func testKeysAreBucketedSeparately() {
        var builder = MinuteBucketBuilder()
        builder.add(.init(bytesIn: 100, bytesOut: 0), key: "en0", at: base)
        builder.add(.init(bytesIn: 200, bytesOut: 0), key: "com.apple.Safari", at: base)

        let drained = builder.drainCompleted(before: base.addingTimeInterval(60))
        XCTAssertEqual(drained.count, 2)
        XCTAssertEqual(drained.map(\.key), ["com.apple.Safari", "en0"])
        XCTAssertEqual(drained.map(\.bytesIn), [200, 100])
    }

    func testZeroDeltaIsIgnored() {
        var builder = MinuteBucketBuilder()
        builder.add(.init(), key: "en0", at: base)

        XCTAssertEqual(builder.pendingTotals, .zero)
        XCTAssertTrue(builder.drainCompleted(before: base.addingTimeInterval(120)).isEmpty)
    }

    func testRestorePutsBucketsBack() {
        var builder = MinuteBucketBuilder()
        builder.add(.init(bytesIn: 100, bytesOut: 10), key: "en0", at: base)

        let drained = builder.drainCompleted(before: base.addingTimeInterval(60))
        XCTAssertEqual(builder.pendingTotals, .zero)

        builder.restore(drained)
        XCTAssertEqual(builder.pendingTotals, Totals(bytesIn: 100, bytesOut: 10))
    }

    func testAppAndIfaceKeysShareBuilder() {
        var builder = MinuteBucketBuilder()
        builder.add(.init(bytesIn: 1_000, bytesOut: 100), key: "en0", at: base)
        builder.add(.init(bytesIn: 600, bytesOut: 60), key: "com.tencent.xinWeChat", at: base)

        XCTAssertEqual(builder.pendingTotals, Totals(bytesIn: 1_600, bytesOut: 160))
    }
}

// MARK: - 存储

final class StoreTests: XCTestCase {

    private func minuteStart(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970) / 60 * 60
    }

    func testAppendAndTodayTotals() async throws {
        let store = try Store(inMemory: true)
        let now = Date()

        try await store.appendIface([
            MinuteBucket(minuteStart: minuteStart(now), key: "en0", bytesIn: 1_000, bytesOut: 100)
        ])

        let totals = try await store.todayTotals(now: now)
        XCTAssertEqual(totals, Totals(bytesIn: 1_000, bytesOut: 100))
    }

    func testAppendIsAdditiveWithinSameMinute() async throws {
        let store = try Store(inMemory: true)
        let now = Date()
        let minute = minuteStart(now)

        try await store.appendIface([MinuteBucket(minuteStart: minute, key: "en0", bytesIn: 1_000, bytesOut: 100)])
        try await store.appendIface([MinuteBucket(minuteStart: minute, key: "en0", bytesIn: 500, bytesOut: 50)])

        let totals = try await store.todayTotals(now: now)
        XCTAssertEqual(totals, Totals(bytesIn: 1_500, bytesOut: 150))
    }

    func testDailyTotalsAlwaysReturnsRequestedNumberOfDays() async throws {
        let store = try Store(inMemory: true)
        let days = try await store.dailyTotals(days: 7)

        XCTAssertEqual(days.count, 7)
        XCTAssertEqual(days.map(\.totals), Array(repeating: Totals.zero, count: 7))
        XCTAssertEqual(days.map(\.dayStart), days.map(\.dayStart).sorted())
    }

    func testHistoricalDayUsesHourBuckets() async throws {
        let store = try Store(inMemory: true)
        let calendar = Calendar.current
        let now = Date()
        let todayStart = calendar.startOfDay(for: now)

        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)!
        try await store.appendIface([
            MinuteBucket(minuteStart: minuteStart(yesterday), key: "en0", bytesIn: 4_096, bytesOut: 512)
        ])

        try await store.maintain(now: now)

        let days = try await store.dailyTotals(days: 2, now: now)
        XCTAssertEqual(days.count, 2)

        guard let yesterdayRow = days.first(where: { $0.dayStart < todayStart }) else {
            return XCTFail("缺少昨天的行")
        }
        XCTAssertEqual(yesterdayRow.totals, Totals(bytesIn: 4_096, bytesOut: 512))
    }

    func testMaintainRollsMinutesIntoHoursIdempotently() async throws {
        let store = try Store(inMemory: true)
        let now = Date()
        let epoch = Int64(now.timeIntervalSince1970)
        let hourStart = (epoch / 3600) * 3600 - 3 * 3600

        let buckets = (0..<60).map { index in
            MinuteBucket(minuteStart: hourStart + Int64(index * 60), key: "en0", bytesIn: 10, bytesOut: 1)
        }
        try await store.appendIface(buckets)

        let from = Date(timeIntervalSince1970: TimeInterval(hourStart))
        let to = Date(timeIntervalSince1970: TimeInterval(hourStart + 3600))

        try await store.maintain(now: now)
        let first = try await store.totals(resolution: 3600, from: from, to: to)
        XCTAssertEqual(first, Totals(bytesIn: 600, bytesOut: 60))

        try await store.maintain(now: now)
        let second = try await store.totals(resolution: 3600, from: from, to: to)
        XCTAssertEqual(second, Totals(bytesIn: 600, bytesOut: 60))
    }

    // MARK: 应用维度

    func testAppBucketsAreAggregatedByApp() async throws {
        let store = try Store(inMemory: true)
        let now = Date()
        let minute = minuteStart(now)

        try await store.appendApps(
            [
                MinuteBucket(minuteStart: minute, key: "com.apple.Safari", bytesIn: 2_000, bytesOut: 200),
                MinuteBucket(minuteStart: minute, key: "com.tencent.xinWeChat", bytesIn: 5_000, bytesOut: 800)
            ],
            names: ["com.apple.Safari": "Safari", "com.tencent.xinWeChat": "微信"]
        )
        try await store.appendApps(
            [MinuteBucket(minuteStart: minute, key: "com.apple.Safari", bytesIn: 1_000, bytesOut: 100)],
            names: ["com.apple.Safari": "Safari"]
        )

        let usage = try await store.appUsage(since: Calendar.current.startOfDay(for: now), now: now)
        XCTAssertEqual(usage.map(\.name), ["微信", "Safari"])
        XCTAssertEqual(usage.first?.totals, Totals(bytesIn: 5_000, bytesOut: 800))
        XCTAssertEqual(usage.last?.totals, Totals(bytesIn: 3_000, bytesOut: 300))
    }

    func testAppUsageCoversYesterdayFromHourBuckets() async throws {
        let store = try Store(inMemory: true)
        let calendar = Calendar.current
        let now = Date()
        let todayStart = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)!

        try await store.appendApps(
            [MinuteBucket(minuteStart: minuteStart(yesterday), key: "com.apple.Safari", bytesIn: 7_000, bytesOut: 700)],
            names: ["com.apple.Safari": "Safari"]
        )
        try await store.appendIface(
            [MinuteBucket(minuteStart: minuteStart(yesterday), key: "en0", bytesIn: 9_000, bytesOut: 900)]
        )

        try await store.maintain(now: now)

        let weekUsage = try await store.appUsage(since: yesterday, now: now, calendar: calendar)
        XCTAssertEqual(weekUsage.count, 1)
        XCTAssertEqual(weekUsage.first?.totals, Totals(bytesIn: 7_000, bytesOut: 700))

        // 今天没有应用数据
        let todayUsage = try await store.appUsage(since: todayStart, now: now, calendar: calendar)
        XCTAssertTrue(todayUsage.isEmpty)
    }

    func testTodayTotalsIgnoresHourBuckets() async throws {        let store = try Store(inMemory: true)
        let now = Date()

        try await store.appendIface([
            MinuteBucket(minuteStart: minuteStart(now), key: "en0", bytesIn: 100, bytesOut: 10)
        ])
        try await store.maintain(now: now)

        let totals = try await store.todayTotals(now: now)
        XCTAssertEqual(totals, Totals(bytesIn: 100, bytesOut: 10))
    }

    // MARK: 目标维度

    func testHostUsageShowsResolvedHostname() async throws {
        let store = try Store(inMemory: true)
        let now = Date()
        let minute = minuteStart(now)

        try await store.appendHosts([
            MinuteBucket(minuteStart: minute, key: "142.250.1.1", bytesIn: 2_000, bytesOut: 200)
        ])
        try await store.updateHostname("142.250.1.1", hostname: "r1.googlevideo.com")

        let usage = try await store.hostUsage(since: Calendar.current.startOfDay(for: now), now: now)
        XCTAssertEqual(usage.count, 1)
        XCTAssertEqual(usage.first?.addr, "142.250.1.1")
        XCTAssertEqual(usage.first?.hostname, "r1.googlevideo.com")
        XCTAssertEqual(usage.first?.groupingDomain, "googlevideo.com")
        XCTAssertNil(usage.first?.domain, "PTR 结果不算抓包域名")
        XCTAssertEqual(usage.first?.totals, Totals(bytesIn: 2_000, bytesOut: 200))
    }

    func testHostnameCanBeStoredBeforeFirstBucket() async throws {
        let store = try Store(inMemory: true)

        // 反查可能早于落盘完成：此时 host 行还不存在
        try await store.updateHostname("1.1.1.1", hostname: "one.one.one.one")

        let now = Date()
        try await store.appendHosts([
            MinuteBucket(minuteStart: minuteStart(now), key: "1.1.1.1", bytesIn: 10, bytesOut: 1)
        ])

        let usage = try await store.hostUsage(since: Calendar.current.startOfDay(for: now), now: now)
        XCTAssertEqual(usage.first?.hostname, "one.one.one.one", "先解析后落盘也不能把名字丢掉")
    }

    func testHostASNIsShownInUsage() async throws {
        let store = try Store(inMemory: true)

        // ASN 可能在首次落盘之前就查到了
        try await store.updateHostASN("23.128.188.30", asn: 8143, country: "US", organization: "CLOUDFLARENET")

        let now = Date()
        try await store.appendHosts([
            MinuteBucket(minuteStart: minuteStart(now), key: "23.128.188.30", bytesIn: 100, bytesOut: 10)
        ])

        let usage = try await store.hostUsage(since: Calendar.current.startOfDay(for: now), now: now)
        XCTAssertEqual(usage.first?.asn, 8143)
        XCTAssertEqual(usage.first?.organization, "CLOUDFLARENET")
        XCTAssertEqual(usage.first?.displayName, "CLOUDFLARENET")
        XCTAssertEqual(usage.first?.organizationKey, "CLOUDFLARENET")
    }

    func testHostUsageRollsUpYesterday() async throws {        let store = try Store(inMemory: true)
        let calendar = Calendar.current
        let now = Date()
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)!

        try await store.appendHosts([
            MinuteBucket(minuteStart: minuteStart(yesterday), key: "8.8.8.8", bytesIn: 5_000, bytesOut: 500)
        ])

        try await store.maintain(now: now)

        let usage = try await store.hostUsage(since: yesterday, now: now, calendar: calendar)
        XCTAssertEqual(usage.count, 1)
        XCTAssertEqual(usage.first?.addr, "8.8.8.8")
        XCTAssertEqual(usage.first?.totals, Totals(bytesIn: 5_000, bytesOut: 500))

        // 今天没有目标数据
        let today = try await store.hostUsage(since: calendar.startOfDay(for: now), now: now)
        XCTAssertTrue(today.isEmpty)
    }

    // MARK: 手动清理

    func testClearHistoryKeepingDaysRemovesOldRowsAndOrphans() async throws {
        let store = try Store(inMemory: true)
        let calendar = Calendar.current
        let now = Date()
        let todayStart = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)!

        try await store.appendIface([
            MinuteBucket(minuteStart: minuteStart(yesterday), key: "en0", bytesIn: 4_096, bytesOut: 512),
            MinuteBucket(minuteStart: minuteStart(now), key: "en0", bytesIn: 1_000, bytesOut: 100)
        ])
        try await store.appendApps(
            [
                MinuteBucket(minuteStart: minuteStart(yesterday), key: "com.old", bytesIn: 500, bytesOut: 50),
                MinuteBucket(minuteStart: minuteStart(now), key: "com.today", bytesIn: 600, bytesOut: 60)
            ],
            names: ["com.old": "旧应用", "com.today": "今日应用"]
        )
        try await store.appendHosts([
            MinuteBucket(minuteStart: minuteStart(yesterday), key: "8.8.8.8", bytesIn: 700, bytesOut: 70),
            MinuteBucket(minuteStart: minuteStart(now), key: "1.1.1.1", bytesIn: 800, bytesOut: 80)
        ])
        try await store.updateHostname("8.8.8.8", hostname: "dns.google")

        try await store.clearHistory(keepingDays: 1, now: now, calendar: calendar)

        let todayTotals = try await store.todayTotals(now: now, calendar: calendar)
        XCTAssertEqual(todayTotals, Totals(bytesIn: 1_000, bytesOut: 100))

        let stats = try await store.historyStats()
        XCTAssertEqual(stats.bucketRows, 3, "只保留今天的网卡、应用、目标三条桶")

        let apps = try await store.appUsage(since: todayStart, now: now, calendar: calendar)
        XCTAssertEqual(apps.map(\.name), ["今日应用"])

        let hosts = try await store.hostUsage(since: todayStart, now: now, calendar: calendar)
        XCTAssertEqual(hosts.map(\.addr), ["1.1.1.1"])

        // 旧 host 行应随清理删除：再次出现时不带旧 hostname
        try await store.appendHosts([
            MinuteBucket(minuteStart: minuteStart(now), key: "8.8.8.8", bytesIn: 1, bytesOut: 1)
        ])
        let hostsAfter = try await store.hostUsage(since: todayStart, now: now, calendar: calendar)
        XCTAssertNil(hostsAfter.first(where: { $0.addr == "8.8.8.8" })?.hostname)

        // 维度 id 缓存清空后，已删除的 app 重新写入仍能正确关联名称
        try await store.appendApps(
            [MinuteBucket(minuteStart: minuteStart(now), key: "com.old", bytesIn: 2, bytesOut: 2)],
            names: ["com.old": "旧应用"]
        )
        let appsAfter = try await store.appUsage(since: todayStart, now: now, calendar: calendar)
        XCTAssertEqual(appsAfter.first(where: { $0.key == "com.old" })?.name, "旧应用")
    }

    func testClearHistoryAllEmptiesBucketsAndDimensions() async throws {
        let store = try Store(inMemory: true)
        let calendar = Calendar.current
        let now = Date()
        let todayStart = calendar.startOfDay(for: now)

        try await store.appendIface([
            MinuteBucket(minuteStart: minuteStart(now), key: "en0", bytesIn: 1_000, bytesOut: 100)
        ])
        try await store.appendApps(
            [MinuteBucket(minuteStart: minuteStart(now), key: "com.apple.Safari", bytesIn: 600, bytesOut: 60)],
            names: ["com.apple.Safari": "Safari"]
        )
        try await store.appendHosts([
            MinuteBucket(minuteStart: minuteStart(now), key: "1.1.1.1", bytesIn: 800, bytesOut: 80)
        ])
        try await store.updateHostname("1.1.1.1", hostname: "one.one.one.one")

        try await store.clearHistory(keepingDays: nil, now: now, calendar: calendar)

        let stats = try await store.historyStats()
        XCTAssertEqual(stats.bucketRows, 0)
        XCTAssertNil(stats.earliest)
        XCTAssertNil(stats.latest)

        let totals = try await store.todayTotals(now: now, calendar: calendar)
        XCTAssertEqual(totals, .zero)
        let apps = try await store.appUsage(since: todayStart, now: now, calendar: calendar)
        XCTAssertTrue(apps.isEmpty)
        let hosts = try await store.hostUsage(since: todayStart, now: now, calendar: calendar)
        XCTAssertTrue(hosts.isEmpty)

        // 清空后继续写入正常
        try await store.appendIface([
            MinuteBucket(minuteStart: minuteStart(now), key: "en0", bytesIn: 10, bytesOut: 1)
        ])
        let after = try await store.todayTotals(now: now, calendar: calendar)
        XCTAssertEqual(after, Totals(bytesIn: 10, bytesOut: 1))
    }

    func testClearHistoryCompactsDatabaseFile() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("netmeter-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let path = directory.appendingPathComponent("metrics.db").path
        let store = try Store(path: path)
        let base = Int64(Date().timeIntervalSince1970) - 3 * 86_400
        let buckets = (0..<15_000).map { index in
            MinuteBucket(minuteStart: base + Int64(index) * 60, key: "en0", bytesIn: 100, bytesOut: 10)
        }
        try await store.appendIface(buckets)

        let before = try await store.historyStats().databaseBytes
        XCTAssertGreaterThan(before, 0)

        try await store.clearHistory(keepingDays: nil)

        let after = try await store.historyStats()
        XCTAssertEqual(after.bucketRows, 0)
        XCTAssertLessThan(after.databaseBytes, before / 2, "清理后应回收大部分磁盘空间")
    }
}
