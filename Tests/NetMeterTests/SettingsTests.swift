import XCTest
@testable import NetMeter

// MARK: - 阈值状态机

final class AlertGateTests: XCTestCase {

    private let base = Date(timeIntervalSince1970: 1_700_000_000)

    func testBelowThresholdDoesNotFire() {
        var gate = AlertGate()
        let result = gate.update(rate: 100, threshold: 1_000, cooldown: 60, now: base)

        XCTAssertFalse(result.active)
        XCTAssertFalse(result.notify)
    }

    func testFiresOnceThenRespectsCooldown() {
        var gate = AlertGate()

        XCTAssertTrue(gate.update(rate: 2_000, threshold: 1_000, cooldown: 300, now: base).notify)

        let withinCooldown = gate.update(rate: 2_000, threshold: 1_000, cooldown: 300, now: base.addingTimeInterval(10))
        XCTAssertTrue(withinCooldown.active)
        XCTAssertFalse(withinCooldown.notify, "冷却期内不重复提醒")

        let afterCooldown = gate.update(rate: 2_000, threshold: 1_000, cooldown: 300, now: base.addingTimeInterval(301))
        XCTAssertTrue(afterCooldown.notify)
    }

    func testHysteresisKeepsActiveUntilEightyPercent() {
        var gate = AlertGate()
        _ = gate.update(rate: 2_000, threshold: 1_000, cooldown: 300, now: base)

        let dropped = gate.update(rate: 850, threshold: 1_000, cooldown: 300, now: base.addingTimeInterval(1))
        XCTAssertTrue(dropped.active, "回落到阈值 85% 仍视为超限")

        let cleared = gate.update(rate: 700, threshold: 1_000, cooldown: 300, now: base.addingTimeInterval(2))
        XCTAssertFalse(cleared.active)
    }

    func testZeroThresholdNeverFires() {
        var gate = AlertGate()
        let result = gate.update(rate: 10_000, threshold: 0, cooldown: 60, now: base)

        XCTAssertFalse(result.active)
        XCTAssertFalse(result.notify)
    }

    func testResetClearsState() {
        var gate = AlertGate()
        _ = gate.update(rate: 2_000, threshold: 1_000, cooldown: 300, now: base)
        gate.reset()

        let result = gate.update(rate: 2_000, threshold: 1_000, cooldown: 300, now: base.addingTimeInterval(1))
        XCTAssertTrue(result.notify, "重置后冷却也一并清空")
    }
}

// MARK: - 自定义分组

final class GroupingRulesTests: XCTestCase {

    func testParseSkipsCommentsAndBadLines() {
        let rules = GroupingRules.parse(
            """
            # 注释
            googlevideo.com => YouTube
            *.github.com = GitHub

            这行没有等号
            """
        )

        XCTAssertEqual(rules.count, 2)
        XCTAssertEqual(rules[0].pattern, "googlevideo.com")
        XCTAssertEqual(rules[0].name, "YouTube")
        XCTAssertEqual(rules[1].pattern, "github.com", "通配前缀应被剥掉")
        XCTAssertEqual(rules[1].name, "GitHub")
    }

    func testLongestPatternWins() {
        let rules = GroupingRules.parse(
            """
            google.com => Google
            video.google.com => Video
            """
        )

        XCTAssertEqual(GroupingRules.group(for: "a.video.google.com", rules: rules), "Video")
        XCTAssertEqual(GroupingRules.group(for: "mail.google.com", rules: rules), "Google")
    }

    func testSuffixMustAlignOnLabelBoundary() {
        let rules = GroupingRules.parse("google.com => Google")

        XCTAssertEqual(GroupingRules.group(for: "google.com", rules: rules), "Google")
        XCTAssertEqual(GroupingRules.group(for: "www.google.com", rules: rules), "Google")
        XCTAssertNil(GroupingRules.group(for: "notgoogle.com", rules: rules), "不能命中半个标签")
    }

    func testCaseInsensitive() {
        let rules = GroupingRules.parse("GitHub.com => GitHub")
        XCTAssertEqual(GroupingRules.group(for: "API.GITHUB.COM", rules: rules), "GitHub")
    }

    func testEmptyRules() {
        XCTAssertTrue(GroupingRules.parse("").isEmpty)
        XCTAssertNil(GroupingRules.group(for: "example.com", rules: []))
    }
}
