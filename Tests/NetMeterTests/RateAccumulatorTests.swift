import XCTest
@testable import NetMeter

// MARK: - 速率差分

final class RateAccumulatorTests: XCTestCase {

    private let epoch = Date(timeIntervalSince1970: 1_700_000_000)

    private func sample(
        seconds: TimeInterval,
        interfaces: [String: (inBytes: UInt64, outBytes: UInt64)]
    ) -> InterfaceSample {
        InterfaceSample(
            timestamp: epoch.addingTimeInterval(seconds),
            interfaces: interfaces
                .map { InterfaceCounters(name: $0.key, inBytes: $0.value.inBytes, outBytes: $0.value.outBytes) }
                .sorted { $0.name < $1.name }
        )
    }

    func testFirstSampleOnlyBuildsBaseline() {
        var accumulator = RateAccumulator()
        let output = accumulator.consume(sample(seconds: 0, interfaces: ["en0": (1000, 500)]))

        XCTAssertTrue(output.didReset)
        XCTAssertEqual(output.downRate, 0)
        XCTAssertEqual(output.deltaIn, 0)
    }

    func testRateUsesRawValueOnFirstDelta() {
        var accumulator = RateAccumulator()
        _ = accumulator.consume(sample(seconds: 0, interfaces: ["en0": (0, 0)]))

        let output = accumulator.consume(sample(seconds: 1, interfaces: ["en0": (1000, 400)]))

        XCTAssertFalse(output.didReset)
        XCTAssertEqual(output.downRate, 1000, accuracy: 0.001)
        XCTAssertEqual(output.upRate, 400, accuracy: 0.001)
        XCTAssertEqual(output.deltaIn, 1000)
        XCTAssertEqual(output.deltaOut, 400)
    }

    func testSmoothedOnSubsequentSamples() {
        var accumulator = RateAccumulator()
        _ = accumulator.consume(sample(seconds: 0, interfaces: ["en0": (0, 0)]))
        _ = accumulator.consume(sample(seconds: 1, interfaces: ["en0": (1000, 0)]))

        // 第二秒来了 2000 B：0.6 × 1000 + 0.4 × 2000 = 1400
        let output = accumulator.consume(sample(seconds: 2, interfaces: ["en0": (3000, 0)]))
        XCTAssertEqual(output.downRate, 1400, accuracy: 0.001)
    }

    func testSubSecondIntervalScalesRate() {
        var accumulator = RateAccumulator()
        _ = accumulator.consume(sample(seconds: 0, interfaces: ["en0": (0, 0)]))

        // 0.5 秒内 500 B → 1000 B/s
        let output = accumulator.consume(sample(seconds: 0.5, interfaces: ["en0": (500, 0)]))
        XCTAssertEqual(output.downRate, 1000, accuracy: 0.001)
    }

    func testCounterRollbackIsClampedNotNegative() {
        var accumulator = RateAccumulator()
        _ = accumulator.consume(sample(seconds: 0, interfaces: ["en0": (10_000, 10_000)]))

        // 接口重建，计数器归零
        let output = accumulator.consume(sample(seconds: 1, interfaces: ["en0": (100, 50)]))

        XCTAssertFalse(output.didReset)
        XCTAssertEqual(output.deltaIn, 0)
        XCTAssertEqual(output.deltaOut, 0)
        XCTAssertEqual(output.downRate, 0, accuracy: 0.001)
    }

    func test32BitWrapIsCounted() {
        var accumulator = RateAccumulator()
        // 32 位里程计走到接近上限
        _ = accumulator.consume(sample(seconds: 0, interfaces: ["en0": (4_294_967_000, 0)]))

        // 回绕到 1000：真实增量 = 296 + 1000 = 1296，而不是负数或 0
        let output = accumulator.consume(sample(seconds: 1, interfaces: ["en0": (1_000, 0)]))

        XCTAssertFalse(output.didReset)
        XCTAssertEqual(output.deltaIn, 1_296)
        XCTAssertEqual(output.downRate, 1_296, accuracy: 0.001)
    }

    func testLargeRollbackTreatedAsReset() {
        var accumulator = RateAccumulator()
        _ = accumulator.consume(sample(seconds: 0, interfaces: ["en0": (3_000_000_000, 0)]))

        // 回退超过半个量程，判定为接口重建而非回绕
        let output = accumulator.consume(sample(seconds: 1, interfaces: ["en0": (0, 0)]))
        XCTAssertEqual(output.deltaIn, 0)
    }

    func testInterfaceSwitchRebuildsBaseline() {
        var accumulator = RateAccumulator()
        _ = accumulator.consume(sample(seconds: 0, interfaces: ["en0": (0, 0)]))

        // Wi-Fi 关掉改用有线：接口集合变化，跨接口求差无意义
        let output = accumulator.consume(sample(seconds: 1, interfaces: ["en1": (9_999_999, 9_999_999)]))

        XCTAssertTrue(output.didReset)
        XCTAssertEqual(output.deltaIn, 0)
    }

    func testLongGapRebuildsBaseline() {
        var accumulator = RateAccumulator()
        _ = accumulator.consume(sample(seconds: 0, interfaces: ["en0": (0, 0)]))

        // 睡眠 60 秒后唤醒，其间计数器跨了不可信区间
        let output = accumulator.consume(sample(seconds: 60, interfaces: ["en0": (50_000_000, 0)]))

        XCTAssertTrue(output.didReset)
        XCTAssertEqual(output.deltaIn, 0)
        XCTAssertEqual(output.downRate, 0)
    }

    func testMultiplePhysicalInterfacesAreSummed() {
        var accumulator = RateAccumulator()
        _ = accumulator.consume(sample(seconds: 0, interfaces: ["en0": (0, 0), "en5": (0, 0)]))

        let output = accumulator.consume(sample(seconds: 1, interfaces: ["en0": (600, 0), "en5": (400, 0)]))
        XCTAssertEqual(output.downRate, 1000, accuracy: 0.001)
    }
}

// MARK: - 格式化

final class ByteFormatTests: XCTestCase {

    func testZero() {
        XCTAssertEqual(ByteFormat.rate(0), "0 B/s")
        XCTAssertEqual(ByteFormat.bytes(0), "0 B")
    }

    func testRateUnits() {
        XCTAssertEqual(ByteFormat.rate(1024), "1.0 KB/s")
        XCTAssertEqual(ByteFormat.rate(1024 * 1024 * 8.4), "8.4 MB/s")
        XCTAssertEqual(ByteFormat.rate(1024 * 1024 * 1024 * 2.5), "2.5 GB/s")
    }

    func testLargeValuesDropDecimal() {
        XCTAssertEqual(ByteFormat.rate(1024 * 150), "150 KB/s")
    }

    func testCompactModeHasNoSpace() {
        XCTAssertEqual(ByteFormat.rate(1024, compact: true), "1.0KB/s")
    }

    func testBytesFormatting() {
        XCTAssertEqual(ByteFormat.bytes(1536), "1.5 KB")
        XCTAssertEqual(ByteFormat.bytes(1024 * 1024 * 1024 * 12), "12.0 GB")
    }

    func testNegativeInputClamped() {
        XCTAssertEqual(ByteFormat.rate(-100), "0 B/s")
    }
}
