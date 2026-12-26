import XCTest
@testable import NetMeter

// MARK: - 报文解析

final class PacketParsersTests: XCTestCase {

    // MARK: 构造报文

    private func ethernetIPv4UDP(payload: [UInt8], sourcePort: UInt16, destinationPort: UInt16) -> [UInt8] {
        var packet: [UInt8] = Array(repeating: 0, count: 14)
        packet[12] = 0x08
        packet[13] = 0x00

        var ip: [UInt8] = Array(repeating: 0, count: 20)
        ip[0] = 0x45
        let totalLength = UInt16(20 + 8 + payload.count)
        ip[2] = UInt8(totalLength >> 8)
        ip[3] = UInt8(totalLength & 0xFF)
        ip[9] = 17
        ip[12] = 10
        ip[15] = 1
        ip[16] = 93
        ip[17] = 184
        ip[18] = 216
        ip[19] = 34
        packet += ip

        var udp: [UInt8] = Array(repeating: 0, count: 8)
        udp[0] = UInt8(sourcePort >> 8)
        udp[1] = UInt8(sourcePort & 0xFF)
        udp[2] = UInt8(destinationPort >> 8)
        udp[3] = UInt8(destinationPort & 0xFF)
        let udpLength = UInt16(8 + payload.count)
        udp[4] = UInt8(udpLength >> 8)
        udp[5] = UInt8(udpLength & 0xFF)
        packet += udp
        packet += payload

        return packet
    }

    private func ethernetIPv4TCP(payload: [UInt8], destinationPort: UInt16) -> [UInt8] {
        var packet: [UInt8] = Array(repeating: 0, count: 14)
        packet[12] = 0x08
        packet[13] = 0x00

        var ip: [UInt8] = Array(repeating: 0, count: 20)
        ip[0] = 0x45
        let totalLength = UInt16(20 + 20 + payload.count)
        ip[2] = UInt8(totalLength >> 8)
        ip[3] = UInt8(totalLength & 0xFF)
        ip[9] = 6
        ip[12] = 10
        ip[15] = 1
        ip[16] = 93
        ip[17] = 184
        ip[18] = 216
        ip[19] = 34
        packet += ip

        var tcp: [UInt8] = Array(repeating: 0, count: 20)
        tcp[0] = 0x30
        tcp[1] = 0x39
        tcp[2] = UInt8(destinationPort >> 8)
        tcp[3] = UInt8(destinationPort & 0xFF)
        tcp[12] = 0x50
        packet += tcp
        packet += payload

        return packet
    }

    private func dnsResponse(question: String, answer: String) -> [UInt8] {
        var bytes: [UInt8] = [0x12, 0x34, 0x81, 0x80]
        bytes += [0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00]

        for label in question.split(separator: ".") {
            bytes.append(UInt8(label.count))
            bytes += Array(label.utf8)
        }
        bytes += [0x00, 0x00, 0x01, 0x00, 0x01]

        bytes += [0xC0, 0x0C, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3C, 0x00, 0x04]
        bytes += answer.split(separator: ".").compactMap { UInt8($0) }

        return bytes
    }

    private func clientHello(sni: String) -> [UInt8] {
        let nameBytes = Array(sni.utf8)

        var serverNameList: [UInt8] = [0x00]  // host_name
        serverNameList += [UInt8(nameBytes.count >> 8), UInt8(nameBytes.count & 0xFF)]
        serverNameList += nameBytes

        var serverName: [UInt8] = [UInt8(serverNameList.count >> 8), UInt8(serverNameList.count & 0xFF)]
        serverName += serverNameList

        var extensionBytes: [UInt8] = [0x00, 0x00]  // server_name
        extensionBytes += [UInt8(serverName.count >> 8), UInt8(serverName.count & 0xFF)]
        extensionBytes += serverName

        var body: [UInt8] = [0x03, 0x03]
        body += Array(repeating: UInt8(0x11), count: 32)
        body += [0x00]
        body += [0x00, 0x02, 0x13, 0x01]
        body += [0x01, 0x00]
        body += [UInt8(extensionBytes.count >> 8), UInt8(extensionBytes.count & 0xFF)]
        body += extensionBytes

        var handshake: [UInt8] = [0x01]
        handshake += [0x00, UInt8((body.count >> 8) & 0xFF), UInt8(body.count & 0xFF)]
        handshake += body

        var record: [UInt8] = [0x16, 0x03, 0x01]
        record += [UInt8(handshake.count >> 8), UInt8(handshake.count & 0xFF)]
        record += handshake
        return record
    }

    // MARK: 用例

    func testDNSResponseYieldsDomain() {
        let payload = dnsResponse(question: "api.example.com", answer: "93.184.216.34")
        let packet = ethernetIPv4UDP(payload: payload, sourcePort: 53, destinationPort: 52000)

        let events = PacketParsers.parse(packet)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.address, "93.184.216.34")
        XCTAssertEqual(events.first?.domain, "api.example.com")
        XCTAssertEqual(events.first?.source, .dns)
    }

    func testDNSQueryIsIgnored() {
        var payload = dnsResponse(question: "api.example.com", answer: "93.184.216.34")
        payload[2] = 0x01  // 清掉 QR 位

        let packet = ethernetIPv4UDP(payload: payload, sourcePort: 52000, destinationPort: 53)
        XCTAssertTrue(PacketParsers.parse(packet).isEmpty)
    }

    func testTLSClientHelloYieldsSNI() {
        let payload = clientHello(sni: "cdn.example.org")
        let packet = ethernetIPv4TCP(payload: payload, destinationPort: 443)

        let events = PacketParsers.parse(packet)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.address, "93.184.216.34")
        XCTAssertEqual(events.first?.domain, "cdn.example.org")
        XCTAssertEqual(events.first?.source, .sni)
    }

    func testTLSOnOtherPortIsIgnored() {
        let payload = clientHello(sni: "cdn.example.org")
        let packet = ethernetIPv4TCP(payload: payload, destinationPort: 8443)
        XCTAssertTrue(PacketParsers.parse(packet).isEmpty)
    }

    func testNonTLSPayloadIsIgnored() {
        let payload = Array("GET / HTTP/1.1\r\nHost: example.com\r\n\r\n".utf8)
        let packet = ethernetIPv4TCP(payload: payload, destinationPort: 443)
        XCTAssertTrue(PacketParsers.parse(packet).isEmpty)
    }

    func testTruncatedPacketsDoNotCrash() {
        let payload = clientHello(sni: "cdn.example.org")
        let packet = ethernetIPv4TCP(payload: payload, destinationPort: 443)

        for length in stride(from: 0, to: packet.count, by: 7) {
            XCTAssertNoThrow(PacketParsers.parse(Array(packet.prefix(length))))
        }
    }

    func testGarbageIsIgnored() {
        XCTAssertTrue(PacketParsers.parse([]).isEmpty)
        XCTAssertTrue(PacketParsers.parse(Array(repeating: 0xFF, count: 64)).isEmpty)
    }
}

// MARK: - 域名优先级

final class DomainPriorityTests: XCTestCase {

    private func minuteStart(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970) / 60 * 60
    }

    func testSNIOutranksDNS() async throws {
        let store = try Store(inMemory: true)
        let now = Date()

        try await store.appendHosts([
            MinuteBucket(minuteStart: minuteStart(now), key: "93.184.216.34", bytesIn: 100, bytesOut: 10)
        ])

        try await store.updateHostDomains([
            DomainEvent(address: "93.184.216.34", domain: "cdn.example.com", source: .sni)
        ])
        // 后来的 DNS 应答不能覆盖更可信的 SNI
        try await store.updateHostDomains([
            DomainEvent(address: "93.184.216.34", domain: "example.com", source: .dns)
        ])

        let usage = try await store.hostUsage(since: Calendar.current.startOfDay(for: now), now: now)
        XCTAssertEqual(usage.first?.domain, "cdn.example.com")
        XCTAssertEqual(usage.first?.domainPriority, 2)
        XCTAssertEqual(usage.first?.displayName, "cdn.example.com")
    }

    func testDNSUpgradesToSNI() async throws {
        let store = try Store(inMemory: true)
        let now = Date()

        try await store.appendHosts([
            MinuteBucket(minuteStart: minuteStart(now), key: "1.1.1.1", bytesIn: 10, bytesOut: 1)
        ])

        try await store.updateHostDomains([
            DomainEvent(address: "1.1.1.1", domain: "one.one.one.one", source: .dns)
        ])
        try await store.updateHostDomains([
            DomainEvent(address: "1.1.1.1", domain: "cloudflare-dns.com", source: .sni)
        ])

        let usage = try await store.hostUsage(since: Calendar.current.startOfDay(for: now), now: now)
        XCTAssertEqual(usage.first?.domain, "cloudflare-dns.com")
        XCTAssertEqual(usage.first?.domainPriority, 2)
    }

    func testGroupingUsesCapturedDomain() async throws {
        let store = try Store(inMemory: true)
        let now = Date()

        try await store.appendHosts([
            MinuteBucket(minuteStart: minuteStart(now), key: "142.250.1.1", bytesIn: 10, bytesOut: 1)
        ])
        try await store.updateHostDomains([
            DomainEvent(address: "142.250.1.1", domain: "r1.googlevideo.com", source: .sni)
        ])

        let usage = try await store.hostUsage(since: Calendar.current.startOfDay(for: now), now: now)
        XCTAssertEqual(usage.first?.groupingDomain, "googlevideo.com")
    }
}
