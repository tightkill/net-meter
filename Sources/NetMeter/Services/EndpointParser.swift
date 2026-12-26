import Foundation

/// 解析后的网络端点。
struct Endpoint: Hashable, Sendable {
    let host: String
    let port: UInt16?
}

/// `nettop` 的端点格式随地址族变化：
/// - IPv4：`10.130.110.49:65249`
/// - IPv6：`2001:2::15a.5223`（端口用点分隔）
/// - 带作用域：`fe80::1%en0.123`
/// - 监听：`*:*` / `*.*`（调用方已过滤）
enum EndpointParser {

    static func parse(_ raw: String) -> Endpoint? {
        var text = raw.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !text.hasPrefix("*") else { return nil }

        // 去掉 IPv6 的 zone id（%en0），但保留其后的端口段：
        // `fe80::1%en0.1234` → `fe80::1.1234`
        if let percent = text.firstIndex(of: "%") {
            let head = String(text[..<percent])
            let tail = text[text.index(after: percent)...]
            if let dot = tail.firstIndex(of: ".") {
                text = head + String(tail[dot...])
            } else {
                text = head
            }
        }

        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            let host = String(text[text.index(after: text.startIndex)..<close])
            let rest = text[text.index(after: close)...]
            var port: UInt16?
            if rest.hasPrefix(":"), let value = UInt16(rest.dropFirst()) {
                port = value
            }
            return host.isEmpty ? nil : Endpoint(host: host, port: port)
        }

        let colonCount = text.reduce(0) { $0 + ($1 == ":" ? 1 : 0) }

        if colonCount == 1 {
            let parts = text.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            return Endpoint(host: String(parts[0]), port: UInt16(parts[1]))
        }

        if colonCount > 1 {
            // IPv6：端口在最后一个点之后
            if let dot = text.lastIndex(of: ".") {
                let suffix = text[text.index(after: dot)...]
                if let port = UInt16(suffix) {
                    return Endpoint(host: String(text[..<dot]), port: port)
                }
            }
            return Endpoint(host: text, port: nil)
        }

        return Endpoint(host: text, port: nil)
    }

    /// 内网 / 链路本地地址不需要反查，也没必要展示组织。
    static func isLocal(_ host: String) -> Bool {
        if host == "::1" || host == "0.0.0.0" { return true }
        if host.hasPrefix("127.") || host.hasPrefix("10.") || host.hasPrefix("192.168.") || host.hasPrefix("169.254.") {
            return true
        }
        if host.hasPrefix("172.") {
            let parts = host.split(separator: ".")
            if parts.count >= 2, let second = Int(parts[1]), (16...31).contains(second) {
                return true
            }
        }
        if host.hasPrefix("fe80:") || host.hasPrefix("fc") || host.hasPrefix("fd") {
            return true
        }
        return false
    }
}

/// 把主机名收敛成「可注册域」，用于按组织/服务聚合。
///
/// 只做后缀归并，不追求 Public Suffix List 的完整度：桌面工具里
/// `*.1e100.net` 这种长尾比 `co.uk` 罕见得多，够用即可。
enum HostNaming {

    private static let multiPartSuffixes: Set<String> = [
        "co.uk", "org.uk", "ac.uk", "gov.uk",
        "com.cn", "net.cn", "org.cn", "gov.cn", "edu.cn",
        "com.hk", "com.tw", "com.sg", "com.au",
        "co.jp", "co.kr", "co.in"
    ]

    static func registrableDomain(_ hostname: String) -> String {
        let trimmed = hostname.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let labels = trimmed.split(separator: ".").map(String.init)
        guard labels.count > 2 else { return trimmed }

        let lastTwo = labels.suffix(2).joined(separator: ".")
        if multiPartSuffixes.contains(lastTwo), labels.count >= 3 {
            return labels.suffix(3).joined(separator: ".")
        }
        return lastTwo
    }
}
