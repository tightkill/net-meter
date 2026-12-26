import Foundation

// MARK: - 模型

/// `nettop` 输出里的一行进程汇总。
struct NettopProcess: Sendable, Equatable {
    /// nettop 给的截断名（≤15 字符，可能含点），只作兜底。
    let name: String
    let pid: Int32
    let bytesIn: UInt64
    let bytesOut: UInt64
}

/// `nettop` 输出里的一行连接。
struct NettopFlow: Sendable, Equatable {
    let pid: Int32
    let proto: String
    let local: String
    let remote: String
    let state: String?
    let bytesIn: UInt64
    let bytesOut: UInt64

    /// 差分用的稳定标识。不含字节数，也不含状态。
    var key: String { "\(pid)|\(proto)|\(local)|\(remote)" }
}

struct NettopSnapshot: Sendable, Equatable {
    let processes: [NettopProcess]
    let flows: [NettopFlow]
}

// MARK: - 解析

/// 解析 `nettop -x -n -J bytes_in,bytes_out,state` 的纯文本输出。
///
/// 格式未文档化，因此按「结构」而不是固定列宽解析：
/// - 行首无缩进 → 进程行：`名称.pid  累计入  累计出`
/// - 行首有缩进 → 连接行：`tcp4 本地<->远端  [状态]  [累计入 累计出]`
///
/// 数值一律从行尾取，状态从数值前取，这样即使 Apple 调整列顺序也不会错位。
enum NettopParser {

    static func parse(_ text: String) -> NettopSnapshot {
        var processes: [NettopProcess] = []
        var flows: [NettopFlow] = []

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }

            let tokens = trimmed.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard !tokens.isEmpty else { continue }

            // 表头：`state bytes_in bytes_out`
            if tokens.contains("bytes_in") { continue }

            let isIndented = line.first?.isWhitespace ?? false

            if isIndented {
                guard let flow = parseFlow(tokens, pid: processes.last?.pid) else { continue }
                flows.append(flow)
            } else {
                guard let process = parseProcess(tokens) else { continue }
                processes.append(process)
            }
        }

        return NettopSnapshot(processes: processes, flows: flows)
    }

    private static func parseProcess(_ tokens: [String]) -> NettopProcess? {
        guard tokens.count >= 3 else { return nil }

        let label = tokens[0]
        guard let pid = pid(from: label) else { return nil }

        let numbers = tokens.suffix(2).compactMap { UInt64($0) }
        guard numbers.count == 2 else { return nil }

        let name = String(label.dropLast(pidTextLength(label) + 1))
        return NettopProcess(
            name: name.isEmpty ? label : name,
            pid: pid,
            bytesIn: numbers[0],
            bytesOut: numbers[1]
        )
    }

    private static func parseFlow(_ tokens: [String], pid: Int32?) -> NettopFlow? {
        guard let pid, tokens.count >= 2 else { return nil }

        let proto = tokens[0]
        guard proto.hasPrefix("tcp") || proto.hasPrefix("udp") else { return nil }

        let endpoint = tokens[1]
        guard let separator = endpoint.range(of: "<->") else { return nil }

        let local = String(endpoint[endpoint.startIndex..<separator.lowerBound])
        let remote = String(endpoint[separator.upperBound...])

        // 监听 socket 没有对端，纯本地回环连接也不产生网卡流量：
        // 两者都排除，否则应用合计会比网卡总量还大，对账直接失真。
        guard !isWildcard(remote) else { return nil }
        guard !(isLoopback(local) && isLoopback(remote)) else { return nil }

        // 从尾部剥出两个数字（Listen 行没有）
        var rest = Array(tokens.dropFirst(2))
        var bytesIn: UInt64 = 0
        var bytesOut: UInt64 = 0

        if rest.count >= 2,
           let out = UInt64(rest[rest.count - 1]),
           let input = UInt64(rest[rest.count - 2]) {
            bytesIn = input
            bytesOut = out
            rest.removeLast(2)
        }

        let state = rest.first
        return NettopFlow(
            pid: pid,
            proto: proto,
            local: local,
            remote: remote,
            state: state,
            bytesIn: bytesIn,
            bytesOut: bytesOut
        )
    }

    /// `name.123` → 123。从最后一个点取值，容忍名称里带点（如 `com.docker.back.58527`）。
    private static func pid(from label: String) -> Int32? {
        guard let dot = label.lastIndex(of: ".") else { return nil }
        let suffix = label[label.index(after: dot)...]
        guard let value = Int32(suffix) else { return nil }
        return value
    }

    /// `*:*` / `*.*`：监听态，没有对端。
    private static func isWildcard(_ endpoint: String) -> Bool {
        endpoint.hasPrefix("*")
    }

    /// nettop 的 IPv6 端点用点分隔端口（`::1.8021`），因此按前缀判断。
    private static func isLoopback(_ endpoint: String) -> Bool {
        endpoint.hasPrefix("127.")
            || endpoint.hasPrefix("::1.")
            || endpoint.hasPrefix("[::1]")
            || endpoint.hasPrefix("localhost")
    }

    private static func pidTextLength(_ label: String) -> Int {
        guard let dot = label.lastIndex(of: ".") else { return 0 }
        return label.distance(from: label.index(after: dot), to: label.endIndex)
    }
}
