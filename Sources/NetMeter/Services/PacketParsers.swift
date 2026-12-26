import Darwin
import Foundation

/// 域名的来源，优先级从低到高。
enum DomainSource: String, Sendable, Equatable {
    case ptr
    case dns
    case sni

    /// 数字越大越可信：SNI 与连接强绑定，DNS 只是应答，PTR 只作兜底。
    var priority: Int {
        switch self {
        case .ptr: return 0
        case .dns: return 1
        case .sni: return 2
        }
    }
}

/// 从报文里解析出的一条「地址 → 域名」映射。
struct DomainEvent: Sendable, Equatable {
    let address: String
    let domain: String
    let source: DomainSource
}

/// 解析以太网帧里的 DNS 应答与 TLS ClientHello。
///
/// 只做归因需要的最小解析，不重组 TCP 流：SNI 在握手首包里，DNS 应答通常单包可达。
/// 所有读取都带边界检查，畸形包一律返回空。
enum PacketParsers {

    static func parse(_ packet: [UInt8]) -> [DomainEvent] {
        guard packet.count >= 14 else { return [] }
        let etherType = UInt16(packet[12]) << 8 | UInt16(packet[13])

        switch etherType {
        case 0x0800:
            return parseIPv4(packet, offset: 14)
        case 0x86DD:
            return parseIPv6(packet, offset: 14)
        default:
            return []
        }
    }

    // MARK: IP

    private static func parseIPv4(_ packet: [UInt8], offset: Int) -> [DomainEvent] {
        guard packet.count >= offset + 20, packet[offset] >> 4 == 4 else { return [] }

        let headerLength = Int(packet[offset] & 0x0F) * 4
        guard headerLength >= 20, packet.count >= offset + headerLength else { return [] }

        let protocolNumber = packet[offset + 9]
        let totalLength = Int(UInt16(packet[offset + 2]) << 8 | UInt16(packet[offset + 3]))
        let end = min(packet.count, offset + max(totalLength, headerLength))

        let destination = "\(packet[offset + 16]).\(packet[offset + 17]).\(packet[offset + 18]).\(packet[offset + 19])"
        return parseTransport(packet, start: offset + headerLength, end: end, proto: protocolNumber, remote: destination)
    }

    private static func parseIPv6(_ packet: [UInt8], offset: Int) -> [DomainEvent] {
        guard packet.count >= offset + 40, packet[offset] >> 4 == 6 else { return [] }

        let payloadLength = Int(UInt16(packet[offset + 4]) << 8 | UInt16(packet[offset + 5]))
        let nextHeader = packet[offset + 6]
        let end = min(packet.count, offset + 40 + payloadLength)

        let addressBytes = Array(packet[(offset + 24)..<(offset + 40)])
        guard let destination = ipv6String(addressBytes) else { return [] }

        return parseTransport(packet, start: offset + 40, end: end, proto: nextHeader, remote: destination)
    }

    // MARK: 传输层

    private static func parseTransport(
        _ packet: [UInt8],
        start: Int,
        end: Int,
        proto: UInt8,
        remote: String
    ) -> [DomainEvent] {
        guard start < end, end <= packet.count else { return [] }

        switch proto {
        case 6:
            guard end - start >= 20 else { return [] }
            let destinationPort = UInt16(packet[start + 2]) << 8 | UInt16(packet[start + 3])
            let dataOffset = Int(packet[start + 12] >> 4) * 4
            guard dataOffset >= 20, start + dataOffset <= end else { return [] }

            // 只关心客户端发往 443 的首包
            guard destinationPort == 443 else { return [] }
            let payload = Array(packet[(start + dataOffset)..<end])
            guard let domain = parseSNI(payload) else { return [] }
            return [DomainEvent(address: remote, domain: domain, source: .sni)]

        case 17:
            guard end - start >= 8 else { return [] }
            let sourcePort = UInt16(packet[start]) << 8 | UInt16(packet[start + 1])
            let destinationPort = UInt16(packet[start + 2]) << 8 | UInt16(packet[start + 3])
            guard sourcePort == 53 || destinationPort == 53 else { return [] }

            let payload = Array(packet[(start + 8)..<end])
            return parseDNSResponse(payload)

        default:
            return []
        }
    }

    // MARK: DNS

    private static func parseDNSResponse(_ payload: [UInt8]) -> [DomainEvent] {
        guard payload.count >= 12 else { return [] }

        let flags = UInt16(payload[2]) << 8 | UInt16(payload[3])
        guard flags & 0x8000 != 0 else { return [] }  // 只处理应答

        let questionCount = Int(UInt16(payload[4]) << 8 | UInt16(payload[5]))
        let answerCount = Int(UInt16(payload[6]) << 8 | UInt16(payload[7]))
        guard questionCount > 0, answerCount > 0 else { return [] }

        var offset = 12
        guard let question = readName(payload, &offset) else { return [] }
        offset += 4  // QTYPE + QCLASS
        guard offset <= payload.count else { return [] }

        var events: [DomainEvent] = []
        for _ in 0..<answerCount {
            guard readName(payload, &offset) != nil else { break }
            guard offset + 10 <= payload.count else { break }

            let type = UInt16(payload[offset]) << 8 | UInt16(payload[offset + 1])
            let length = Int(UInt16(payload[offset + 8]) << 8 | UInt16(payload[offset + 9]))
            offset += 10
            guard offset + length <= payload.count else { break }

            if type == 1, length == 4 {
                let address = "\(payload[offset]).\(payload[offset + 1]).\(payload[offset + 2]).\(payload[offset + 3])"
                events.append(DomainEvent(address: address, domain: question, source: .dns))
            } else if type == 28, length == 16 {
                if let address = ipv6String(Array(payload[offset..<(offset + 16)])) {
                    events.append(DomainEvent(address: address, domain: question, source: .dns))
                }
            }

            offset += length
        }

        return events
    }

    /// 读取域名，支持压缩指针。
    private static func readName(_ data: [UInt8], _ offset: inout Int) -> String? {
        var labels: [String] = []
        var cursor = offset
        var nextOffset = offset
        var jumped = false
        var jumps = 0

        while cursor < data.count {
            let length = Int(data[cursor])

            if length == 0 {
                cursor += 1
                if !jumped { nextOffset = cursor }
                break
            }

            if length & 0xC0 == 0xC0 {
                guard cursor + 1 < data.count else { return nil }
                let pointer = (length & 0x3F) << 8 | Int(data[cursor + 1])
                if !jumped { nextOffset = cursor + 2 }
                jumped = true
                jumps += 1
                guard jumps <= 10, pointer < data.count else { return nil }
                cursor = pointer
                continue
            }

            guard cursor + 1 + length <= data.count else { return nil }
            let bytes = data[(cursor + 1)..<(cursor + 1 + length)]
            guard let label = String(bytes: bytes, encoding: .utf8), !label.isEmpty else { return nil }
            labels.append(label)
            cursor += 1 + length
            if !jumped { nextOffset = cursor }
        }

        offset = nextOffset
        return labels.isEmpty ? nil : labels.joined(separator: ".")
    }

    // MARK: TLS

    /// 从 TCP 载荷里取 ClientHello 的 SNI。
    private static func parseSNI(_ payload: [UInt8]) -> String? {
        // TLS 记录头 5 字节 + 握手头 4 字节
        guard payload.count > 9, payload[0] == 0x16, payload[1] == 0x03, payload[5] == 0x01 else {
            return nil
        }

        var offset = 9
        guard payload.count >= offset + 34 else { return nil }
        offset += 2   // client_version
        offset += 32  // random

        guard offset < payload.count else { return nil }
        let sessionLength = Int(payload[offset])
        offset += 1 + sessionLength

        guard offset + 2 <= payload.count else { return nil }
        let cipherLength = Int(UInt16(payload[offset]) << 8 | UInt16(payload[offset + 1]))
        offset += 2 + cipherLength

        guard offset < payload.count else { return nil }
        let compressionLength = Int(payload[offset])
        offset += 1 + compressionLength

        guard offset + 2 <= payload.count else { return nil }
        let extensionsLength = Int(UInt16(payload[offset]) << 8 | UInt16(payload[offset + 1]))
        offset += 2
        let extensionsEnd = min(payload.count, offset + extensionsLength)

        while offset + 4 <= extensionsEnd {
            let type = UInt16(payload[offset]) << 8 | UInt16(payload[offset + 1])
            let length = Int(UInt16(payload[offset + 2]) << 8 | UInt16(payload[offset + 3]))
            offset += 4
            guard offset + length <= extensionsEnd else { return nil }

            if type == 0 {
                var cursor = offset
                guard cursor + 2 <= offset + length else { return nil }
                let listLength = Int(UInt16(payload[cursor]) << 8 | UInt16(payload[cursor + 1]))
                cursor += 2
                let listEnd = min(offset + length, cursor + listLength)

                while cursor + 3 <= listEnd {
                    let nameType = payload[cursor]
                    let nameLength = Int(UInt16(payload[cursor + 1]) << 8 | UInt16(payload[cursor + 2]))
                    cursor += 3
                    guard cursor + nameLength <= listEnd else { return nil }

                    if nameType == 0 {
                        return String(bytes: payload[cursor..<(cursor + nameLength)], encoding: .utf8)
                    }
                    cursor += nameLength
                }
            }

            offset += length
        }

        return nil
    }

    // MARK: 工具

    private static func ipv6String(_ bytes: [UInt8]) -> String? {
        guard bytes.count == 16 else { return nil }

        var address = in6_addr()
        withUnsafeMutableBytes(of: &address) { $0.copyBytes(from: bytes) }

        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil else { return nil }

        let output = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: output, as: UTF8.self)
    }
}
