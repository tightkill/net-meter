import XCTest
@testable import NetMeter

// MARK: - nettop 解析

final class NettopParserTests: XCTestCase {

    /// 取自真实 `nettop -x -n -m tcp -l 1 -J bytes_in,bytes_out,state` 输出。
    private var fixture: String {
        [
            "                                                                                                           state        bytes_in       bytes_out",
            "launchd.1                                                                                                                      0               0",
            "   tcp6 ::1.8021<->*.*                                                                                    Listen",
            "   tcp4 127.0.0.1:8021<->*:*                                                                              Listen",
            "apsd.385                                                                                                                    5431           16757",
            "   tcp4 10.130.110.49:65249<->17.57.145.27:5223                                                      Established            5431           16757",
            "com.docker.back.58527                                                                                                  2844528        57153655",
            "   tcp4 127.0.0.1:54428<->*:*                                                                           Listen",
            "   tcp4 127.0.0.1:54428<->127.0.0.1:56714                                                            Established         4815771        56881690"
        ].joined(separator: "\n")
    }

    func testParsesProcesses() {
        let snapshot = NettopParser.parse(fixture)
        XCTAssertEqual(snapshot.processes.count, 3)

        XCTAssertEqual(snapshot.processes[0].name, "launchd")
        XCTAssertEqual(snapshot.processes[0].pid, 1)

        XCTAssertEqual(snapshot.processes[1].pid, 385)
        XCTAssertEqual(snapshot.processes[1].bytesIn, 5431)
        XCTAssertEqual(snapshot.processes[1].bytesOut, 16757)
    }

    func testProcessNameWithDotsKeepsTruncatedName() {
        let snapshot = NettopParser.parse(fixture)
        guard let docker = snapshot.processes.first(where: { $0.pid == 58527 }) else {
            return XCTFail("没解析到 docker 进程")
        }
        XCTAssertEqual(docker.name, "com.docker.back")
        XCTAssertEqual(docker.bytesIn, 2_844_528)
    }

    func testParsesFlowsAndAttachesPID() {
        let snapshot = NettopParser.parse(fixture)
        // 监听态与纯回环连接被过滤，只剩 apsd 的真实外连
        XCTAssertEqual(snapshot.flows.count, 1)

        guard let established = snapshot.flows.first(where: { $0.remote == "17.57.145.27:5223" }) else {
            return XCTFail("没解析到 apsd 的连接")
        }
        XCTAssertEqual(established.pid, 385)
        XCTAssertEqual(established.proto, "tcp4")
        XCTAssertEqual(established.state, "Established")
        XCTAssertEqual(established.bytesIn, 5_431)
        XCTAssertEqual(established.bytesOut, 16_757)
    }

    func testListenAndLoopbackFlowsAreExcluded() {
        let snapshot = NettopParser.parse(fixture)

        XCTAssertFalse(snapshot.flows.contains { $0.remote.hasPrefix("*") }, "监听态不应进入统计")
        XCTAssertFalse(
            snapshot.flows.contains { $0.local.hasPrefix("127.") && $0.remote.hasPrefix("127.") },
            "纯本地回环不应计入，否则应用合计会超过网卡总量"
        )
    }

    func testIgnoresHeaderAndGarbage() {
        let text = """
        \(fixture)

        not a valid line

        """
        let snapshot = NettopParser.parse(text)
        XCTAssertEqual(snapshot.processes.count, 3)
        XCTAssertEqual(snapshot.flows.count, 1)
    }

    func testEmptyInput() {
        let snapshot = NettopParser.parse("")
        XCTAssertTrue(snapshot.processes.isEmpty)
        XCTAssertTrue(snapshot.flows.isEmpty)
    }
}

// MARK: - 流量差分

final class FlowDiffTests: XCTestCase {

    private func snapshot(_ flows: [(pid: Int32, remote: String, bytesIn: UInt64, bytesOut: UInt64)]) -> NettopSnapshot {
        NettopSnapshot(
            processes: [],
            flows: flows.map {
                NettopFlow(
                    pid: $0.pid,
                    proto: "tcp4",
                    local: "10.0.0.2:50000",
                    remote: $0.remote,
                    state: "Established",
                    bytesIn: $0.bytesIn,
                    bytesOut: $0.bytesOut
                )
            }
        )
    }

    func testFirstSampleOnlyBuildsBaseline() {
        var diff = FlowDiff()
        let deltas = diff.consume(snapshot([(pid: 42, remote: "1.1.1.1:443", bytesIn: 10_000, bytesOut: 500)]))

        XCTAssertTrue(deltas.isEmpty, "首次出现不能把历史累计算成这一轮的增量")
        XCTAssertEqual(diff.trackedFlowCount, 1)
    }

    func testSecondSampleProducesDelta() {
        var diff = FlowDiff()
        _ = diff.consume(snapshot([(pid: 42, remote: "1.1.1.1:443", bytesIn: 10_000, bytesOut: 500)]))

        let deltas = diff.consume(snapshot([(pid: 42, remote: "1.1.1.1:443", bytesIn: 10_800, bytesOut: 540)]))

        XCTAssertEqual(deltas.count, 1)
        XCTAssertEqual(deltas.first?.pid, 42)
        XCTAssertEqual(deltas.first?.host, "1.1.1.1")
        XCTAssertEqual(deltas.first?.port, 443)
        XCTAssertEqual(deltas.first?.bytesIn, 800)
        XCTAssertEqual(deltas.first?.bytesOut, 40)
    }

    func testEachFlowIsReportedSeparately() {
        var diff = FlowDiff()
        _ = diff.consume(snapshot([
            (pid: 7, remote: "1.1.1.1:443", bytesIn: 100, bytesOut: 10),
            (pid: 7, remote: "2.2.2.2:443", bytesIn: 200, bytesOut: 20)
        ]))

        let deltas = diff.consume(snapshot([
            (pid: 7, remote: "1.1.1.1:443", bytesIn: 300, bytesOut: 30),
            (pid: 7, remote: "2.2.2.2:443", bytesIn: 500, bytesOut: 50)
        ]))

        // 按 host 汇总由调用方完成，这里只保证每条连接各自上报
        XCTAssertEqual(deltas.count, 2)
        let byHost = Dictionary(uniqueKeysWithValues: deltas.map { ($0.host, $0.bytesIn) })
        XCTAssertEqual(byHost["1.1.1.1"], 200)
        XCTAssertEqual(byHost["2.2.2.2"], 300)
    }

    func testCounterRollbackIsTreatedAsReset() {
        var diff = FlowDiff()
        _ = diff.consume(snapshot([(pid: 9, remote: "1.1.1.1:443", bytesIn: 10_000, bytesOut: 1_000)]))

        // 四元组被复用：计数突然变小
        let deltas = diff.consume(snapshot([(pid: 9, remote: "1.1.1.1:443", bytesIn: 500, bytesOut: 50)]))

        XCTAssertTrue(deltas.isEmpty, "回退不能记成负增量")
    }

    func testClosedFlowStopsAccumulating() {
        var diff = FlowDiff()
        _ = diff.consume(snapshot([
            (pid: 3, remote: "1.1.1.1:443", bytesIn: 1_000, bytesOut: 100),
            (pid: 3, remote: "2.2.2.2:443", bytesIn: 2_000, bytesOut: 200)
        ]))

        // 第一条连接消失，第二条继续增长
        let deltas = diff.consume(snapshot([(pid: 3, remote: "2.2.2.2:443", bytesIn: 2_500, bytesOut: 250)]))

        XCTAssertEqual(deltas.count, 1)
        XCTAssertEqual(deltas.first?.bytesIn, 500)
        XCTAssertEqual(diff.trackedFlowCount, 1)
    }

    func testReappearingFlowNeedsNewBaseline() {
        var diff = FlowDiff()
        _ = diff.consume(snapshot([(pid: 5, remote: "1.1.1.1:443", bytesIn: 1_000, bytesOut: 100)]))
        _ = diff.consume(snapshot([]))

        let deltas = diff.consume(snapshot([(pid: 5, remote: "1.1.1.1:443", bytesIn: 9_000, bytesOut: 900)]))
        XCTAssertTrue(deltas.isEmpty, "连接重新出现时同样只建立基线")
    }
}

// MARK: - 端点解析

final class EndpointParserTests: XCTestCase {

    func testIPv4WithPort() {
        let endpoint = EndpointParser.parse("10.130.110.49:65249")
        XCTAssertEqual(endpoint?.host, "10.130.110.49")
        XCTAssertEqual(endpoint?.port, 65249)
    }

    func testIPv6UsesDotSeparatedPort() {
        let endpoint = EndpointParser.parse("2001:2::15a.5223")
        XCTAssertEqual(endpoint?.host, "2001:2::15a")
        XCTAssertEqual(endpoint?.port, 5223)
    }

    func testBracketedIPv6() {
        let endpoint = EndpointParser.parse("[2606:4700::1]:443")
        XCTAssertEqual(endpoint?.host, "2606:4700::1")
        XCTAssertEqual(endpoint?.port, 443)
    }

    func testZoneIdentifierIsStripped() {
        let endpoint = EndpointParser.parse("fe80::1%en0.1234")
        XCTAssertEqual(endpoint?.host, "fe80::1")
        XCTAssertEqual(endpoint?.port, 1234)
    }

    func testWildcardReturnsNil() {
        XCTAssertNil(EndpointParser.parse("*:*"))
        XCTAssertNil(EndpointParser.parse("*.*"))
    }

    func testLocalAddressDetection() {
        XCTAssertTrue(EndpointParser.isLocal("192.168.1.5"))
        XCTAssertTrue(EndpointParser.isLocal("10.0.0.2"))
        XCTAssertTrue(EndpointParser.isLocal("172.20.3.4"))
        XCTAssertTrue(EndpointParser.isLocal("127.0.0.1"))
        XCTAssertTrue(EndpointParser.isLocal("fe80::1"))
        XCTAssertFalse(EndpointParser.isLocal("172.32.0.1"))
        XCTAssertFalse(EndpointParser.isLocal("1.1.1.1"))
    }

    func testRegistrableDomain() {
        XCTAssertEqual(HostNaming.registrableDomain("r1---sn-a5mekn6k.googlevideo.com"), "googlevideo.com")
        XCTAssertEqual(HostNaming.registrableDomain("api.example.co.uk"), "example.co.uk")
        XCTAssertEqual(HostNaming.registrableDomain("1e100.net"), "1e100.net")
    }
}

// MARK: - ASN 查询

final class ASNResolverTests: XCTestCase {

    func testIPv4QueryNameIsReversed() {
        XCTAssertEqual(
            ASNResolver.cymruName("23.128.188.30"),
            "30.188.128.23.origin.asn.cymru.com"
        )
    }

    func testIPv6QueryNameUsesReversedNibbles() {
        guard let name = ASNResolver.cymruName("2001:4860:4860::8888") else {
            return XCTFail("IPv6 查询名生成失败")
        }
        XCTAssertTrue(name.hasPrefix("8.8.8.8."), "应以地址末尾的半字节开头：\(name)")
        XCTAssertTrue(name.hasSuffix(".origin6.asn.cymru.com"))
    }

    func testParseOriginRecord() {
        let parsed = ASNResolver.parseOrigin("\"8143 | 23.128.188.0/24 | US | arin | 2024-11-06\"")
        XCTAssertEqual(parsed?.asn, 8143)
        XCTAssertEqual(parsed?.country, "US")
    }

    func testParseOrganizationRecord() {
        let org = ASNResolver.parseOrganization("\"8143 | US | arin | 2002-03-01 | CLOUDFLARENET, US\"")
        XCTAssertEqual(org, "CLOUDFLARENET")
    }

    func testParseGarbage() {
        XCTAssertNil(ASNResolver.parseOrigin("no record"))
        XCTAssertNil(ASNResolver.parseOrganization(""))
        XCTAssertNil(ASNResolver.cymruName("not-an-ip"))
    }
}
