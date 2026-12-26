import Foundation
import XCTest
@testable import NetMeter

// MARK: - 采样器

final class InterfaceSamplerTests: XCTestCase {

    func testReadReturnsInterfaces() throws {
        let sample = try InterfaceSampler.read()
        XCTAssertFalse(sample.interfaces.isEmpty, "至少应读到一个接口")
        XCTAssertTrue(sample.interfaces.contains { $0.name == "lo0" }, "应包含回环接口 lo0")
    }

    func testPhysicalFilterKeepsOnlyEthernetLikeInterfaces() throws {
        let sample = try InterfaceSampler.read()

        for interface in sample.physical {
            XCTAssertTrue(
                interface.name.hasPrefix("en"),
                "物理网卡筛选应只保留 en*，实际出现 \(interface.name)"
            )
        }
        XCTAssertFalse(sample.physical.contains { $0.name.hasPrefix("utun") }, "VPN 隧道不应计入")
        XCTAssertFalse(sample.physical.contains { $0.name.hasPrefix("lo") }, "回环不应计入")
        XCTAssertFalse(sample.physical.contains { $0.name.hasPrefix("awdl") }, "AirDrop 直连不应计入")
    }

    /// 与 `netstat -ib` 交叉验证：sysctl 报的只有低 32 位，两者必须是同一个里程计。
    ///
    /// 这比「数值相等」更强：即使计数器已经回绕过若干轮，
    /// `sysctl % 2³²` 也应当与 `netstat % 2³²` 只差采样间隙内的那点流量。
    func testCountersMatchNetstatModulo32Bit() throws {
        guard let netstat = try netstatCounters(for: "en0") else {
            throw XCTSkip("当前环境没有 en0")
        }

        let sample = try InterfaceSampler.read()
        guard let en0 = sample.interfaces.first(where: { $0.name == "en0" }) else {
            throw XCTSkip("采样结果里没有 en0")
        }

        assertSameOdometer(en0.inBytes, netstat.inBytes, label: "en0 下行累计")
        assertSameOdometer(en0.outBytes, netstat.outBytes, label: "en0 上行累计")
    }

    func testCountersAdvanceOrWrap() throws {
        guard let first = try InterfaceSampler.read().interfaces.first(where: { $0.name == "en0" }) else {
            throw XCTSkip("当前环境没有 en0")
        }

        Thread.sleep(forTimeInterval: 0.3)

        guard let second = try InterfaceSampler.read().interfaces.first(where: { $0.name == "en0" }) else {
            throw XCTSkip("当前环境没有 en0")
        }

        // 只允许「前进」或「32 位回绕」，不允许小幅度回退（那说明读错了字段）。
        if second.inBytes < first.inBytes {
            XCTAssertGreaterThan(first.inBytes, 4_000_000_000, "下行计数器出现非回绕式回退")
        }
        if second.outBytes < first.outBytes {
            XCTAssertGreaterThan(first.outBytes, 4_000_000_000, "上行计数器出现非回绕式回退")
        }
    }

    // MARK: 辅助

    private struct NetstatCounters {
        let inBytes: UInt64
        let outBytes: UInt64
    }

    private func netstatCounters(for interface: String) throws -> NetstatCounters? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/netstat")
        process.arguments = ["-ibn"]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard let text = String(data: data, encoding: .utf8) else { return nil }

        for line in text.split(separator: "\n") {
            let columns = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            // en0 1500 <Link#14> b6:c1:... Ipkts Ierrs Ibytes Opkts Oerrs Obytes Coll
            guard columns.count >= 10,
                  columns[0] == interface,
                  columns[2].hasPrefix("<Link#"),
                  let inBytes = UInt64(columns[6]),
                  let outBytes = UInt64(columns[9])
            else { continue }

            return NetstatCounters(inBytes: inBytes, outBytes: outBytes)
        }

        return nil
    }

    /// 断言两个读数落在同一个 32 位里程计上，允许两轮读取之间新增少量流量。
    private func assertSameOdometer(
        _ lhs: UInt64,
        _ rhs: UInt64,
        label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let mask: UInt64 = 1 << 32
        let a = lhs % mask
        let b = rhs % mask
        let clockwise = a >= b ? a - b : a &+ mask &- b
        let counterClockwise = b >= a ? b - a : b &+ mask &- a
        let distance = min(clockwise, counterClockwise)

        XCTAssertLessThan(
            distance,
            32 * 1024 * 1024,
            "\(label) 与 netstat 不是同一个里程计（模 2³² 距离 \(distance) 字节）",
            file: file,
            line: line
        )
    }
}
