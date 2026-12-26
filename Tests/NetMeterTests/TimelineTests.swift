import XCTest
@testable import NetMeter

final class TimelineTests: XCTestCase {

    private func date(hour: Int, minute: Int = 0, dayOffset: Int = 0, from now: Date) -> Date {
        let calendar = Calendar.current
        let base = calendar.date(byAdding: .day, value: dayOffset, to: now)!
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: base)!
    }

    func testTodayTimelineUsesFiveMinuteBuckets() async throws {
        let store = try Store(inMemory: true)
        let now = date(hour: 12, from: Date())
        let tenAM = date(hour: 10, from: now)

        try await store.appendIface([
            MinuteBucket(minuteStart: Int64(tenAM.timeIntervalSince1970), key: "en0", bytesIn: 1_500, bytesOut: 300)
        ])

        let series = try await store.timeline(dimension: .total, days: 1, now: now)

        XCTAssertEqual(series.step, 300)
        XCTAssertEqual(series.series.count, 1)
        XCTAssertEqual(series.series.first?.name, "总量")

        guard let index = series.buckets.firstIndex(of: tenAM) else {
            return XCTFail("找不到 10:00 对应的桶")
        }
        XCTAssertEqual(series.series[0].bytesIn[index], 1_500)
        XCTAssertEqual(series.series[0].bytesOut[index], 300)
    }

    func testAppDimensionKeepsTopFivePlusRest() async throws {
        let store = try Store(inMemory: true)
        let now = date(hour: 12, from: Date())
        let minute = Int64(date(hour: 9, from: now).timeIntervalSince1970)

        var buckets: [MinuteBucket] = []
        for index in 0..<7 {
            buckets.append(
                MinuteBucket(
                    minuteStart: minute,
                    key: "app-\(index)",
                    bytesIn: UInt64((7 - index) * 1_000),
                    bytesOut: 0
                )
            )
        }
        try await store.appendApps(buckets, names: Dictionary(uniqueKeysWithValues: (0..<7).map { ("app-\($0)", "应用\($0)") }))

        let series = try await store.timeline(dimension: .app, days: 1, now: now)

        XCTAssertEqual(series.series.count, 6, "Top 5 + 其他")
        XCTAssertEqual(series.series.last?.name, "其他")

        let restTotal = series.series.last?.bytesIn.reduce(0, &+) ?? 0
        XCTAssertEqual(restTotal, 3_000, "第 6、7 名合计 2000 + 1000")
    }

    func testHistoricalRangeReadsHourBuckets() async throws {
        let store = try Store(inMemory: true)
        let calendar = Calendar.current
        let now = date(hour: 12, from: Date())
        let yesterdayNoon = date(hour: 12, dayOffset: -1, from: now)

        try await store.appendApps(
            [MinuteBucket(minuteStart: Int64(yesterdayNoon.timeIntervalSince1970), key: "com.example.app", bytesIn: 8_000, bytesOut: 800)],
            names: ["com.example.app": "示例"]
        )
        try await store.appendIface([
            MinuteBucket(minuteStart: Int64(yesterdayNoon.timeIntervalSince1970), key: "en0", bytesIn: 8_000, bytesOut: 800)
        ])

        try await store.maintain(now: now)

        let series = try await store.timeline(dimension: .app, days: 7, now: now, calendar: calendar)

        XCTAssertEqual(series.step, 3_600)
        XCTAssertEqual(series.series.count, 1)
        XCTAssertEqual(series.series.first?.name, "示例")
        XCTAssertEqual(series.series.first?.bytesIn.reduce(0, &+), 8_000)
    }

    func testEmptyTimelineIsMarkedEmpty() async throws {
        let store = try Store(inMemory: true)
        let now = date(hour: 12, from: Date())

        let series = try await store.timeline(dimension: .host, days: 1, now: now)
        XCTAssertTrue(series.isEmpty)
    }

    // MARK: CSV

    func testCSVQuotesNamesWithCommas() {
        XCTAssertEqual(TimelineCSV.escape("Safari"), "Safari")
        XCTAssertEqual(TimelineCSV.escape("Foo, Inc."), "\"Foo, Inc.\"")
        XCTAssertEqual(TimelineCSV.escape("a\"b"), "\"a\"\"b\"")
    }

    func testCSVContainsHeaderAndRows() {
        let series = TimelineSeries(
            buckets: [Date(timeIntervalSince1970: 1_700_000_000)],
            series: [TimelineSerie(name: "示例", bytesIn: [100], bytesOut: [10])],
            step: 300
        )

        let csv = TimelineCSV.make(series, timeZone: TimeZone(secondsFromGMT: 0)!)
        let lines = csv.split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0], "时间,系列,下行字节,上行字节")
        XCTAssertTrue(lines[1].hasSuffix(",示例,100,10"))
    }
}
