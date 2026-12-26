import Darwin
import Foundation

/// 对端 IP 的 ASN / 组织归属。
struct ASNInfo: Sendable, Equatable {
    let asn: Int
    let country: String?
    let organization: String?
}

/// 通过 Team Cymru 的 DNS 接口查 ASN，不依赖任何授权数据库。
///
/// 查询形式（TXT）：
/// - `30.188.128.23.origin.asn.cymru.com` → `"8143 | 23.128.188.0/24 | US | arin | 2024-11-06"`
/// - `AS8143.asn.cymru.com` → `"8143 | US | arin | 2002-03-01 | CLOUDFLARENET, US"`
///
/// 用 `dig` 而不是自己解析 DNS 报文：TXT 记录要做名字压缩解析，几十行代码很容易错；
/// 这里每个 IP 只查一次，进程启动开销可以接受。
final class ASNResolver: @unchecked Sendable {

    private let queue = DispatchQueue(
        label: "com.mac-utils.netmeter.asn",
        qos: .utility,
        attributes: .concurrent
    )
    private let limit = DispatchSemaphore(value: 3)
    private let lock = NSLock()

    private var resolved: [String: ASNInfo] = [:]
    private var attempted: Set<String> = []
    private var pending: Set<String> = []

    func cachedInfo(for ip: String) -> ASNInfo? {
        lock.lock()
        defer { lock.unlock() }
        return resolved[ip]
    }

    /// 返回 false 表示已缓存、已尝试过或正在查询中。
    @discardableResult
    func resolve(_ ip: String, completion: @escaping @MainActor (ASNInfo?) -> Void) -> Bool {
        guard !EndpointParser.isLocal(ip) else { return false }
        guard let qname = Self.cymruName(ip) else { return false }

        lock.lock()
        if let cached = resolved[ip] {
            lock.unlock()
            Task { @MainActor in completion(cached) }
            return false
        }
        if attempted.contains(ip) || pending.contains(ip) {
            lock.unlock()
            return false
        }
        pending.insert(ip)
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }

            self.limit.wait()
            defer { self.limit.signal() }

            let info = Self.query(qname)

            self.lock.lock()
            self.pending.remove(ip)
            self.attempted.insert(ip)
            if let info {
                self.resolved[ip] = info
            }
            self.lock.unlock()

            Task { @MainActor in
                completion(info)
            }
        }

        return true
    }

    // MARK: 查询

    /// Cymru 的查询名：IPv4 反序八位组，IPv6 反序十六进制半字节。
    static func cymruName(_ ip: String) -> String? {
        if ip.contains(":") {
            var address = in6_addr()
            guard inet_pton(AF_INET6, ip, &address) == 1 else { return nil }

            let bytes = withUnsafeBytes(of: address) { Array($0) }
            guard bytes.count == 16 else { return nil }

            let hex = bytes.map { String(format: "%02x", $0) }.joined()
            let reversed = hex.reversed().map(String.init).joined(separator: ".")
            return reversed + ".origin6.asn.cymru.com"
        }

        let octets = ip.split(separator: ".")
        guard octets.count == 4, octets.allSatisfy({ UInt8($0) != nil }) else { return nil }
        return octets.reversed().joined(separator: ".") + ".origin.asn.cymru.com"
    }

    /// 解析 origin 记录的第一段，返回 (asn, country)。
    static func parseOrigin(_ text: String) -> (asn: Int, country: String?)? {
        let fields = text
            .trimmingCharacters(in: CharacterSet(charactersIn: "\" \n"))
            .split(separator: "|")
            .map { $0.trimmingCharacters(in: .whitespaces) }

        guard let first = fields.first, let asn = Int(first) else { return nil }
        let country = fields.count > 2 && !fields[2].isEmpty ? fields[2] : nil
        return (asn, country)
    }

    /// 解析 AS 名称记录：`8143 | US | arin | 2002-03-01 | CLOUDFLARENET, US`
    static func parseOrganization(_ text: String) -> String? {
        let fields = text
            .trimmingCharacters(in: CharacterSet(charactersIn: "\" \n"))
            .split(separator: "|")
            .map { $0.trimmingCharacters(in: .whitespaces) }

        guard fields.count >= 5 else { return nil }
        var name = fields[4]
        // 末尾通常带 ", US"，去掉国家后缀
        if let comma = name.lastIndex(of: ","), name.distance(from: comma, to: name.endIndex) <= 4 {
            name = String(name[..<comma])
        }
        return name.isEmpty ? nil : name
    }

    private static func query(_ qname: String) -> ASNInfo? {
        guard let origin = runDig(qname), let parsed = parseOrigin(origin) else { return nil }

        let organization = runDig("AS\(parsed.asn).asn.cymru.com").flatMap(parseOrganization)
        return ASNInfo(asn: parsed.asn, country: parsed.country, organization: organization)
    }

    private static func runDig(_ name: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/dig")
        process.arguments = ["+short", "+time=2", "+tries=1", "TXT", name]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else { return nil }
        guard let text = String(data: data, encoding: .utf8) else { return nil }

        return text
            .split(separator: "\n")
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map(String.init)
    }
}
