import Foundation

/// 一条连接在本轮的增量。
struct FlowDelta: Sendable, Equatable {
    let pid: Int32
    let host: String
    let port: UInt16?
    let bytesIn: UInt64
    let bytesOut: UInt64
}

/// 把相邻两次 `nettop` 快照差分成本轮新增流量。
///
/// 关键取舍：**第一次见到的连接不计入本轮**。应用刚启动时，长连接（如 IM 的
/// 心跳连接）已经累积了几百 MB，如果直接算进来会在启动瞬间冒出一个巨大尖峰。
/// 因此首次出现只建立基线，之后只算增量。
struct FlowDiff: Sendable {

    private var previousFlows: [String: (bytesIn: UInt64, bytesOut: UInt64)] = [:]

    /// 返回每条连接的增量，由调用方按 pid（应用）或 host（目标）各自聚合。
    mutating func consume(_ snapshot: NettopSnapshot) -> [FlowDelta] {
        var deltas: [FlowDelta] = []
        var current: [String: (bytesIn: UInt64, bytesOut: UInt64)] = [:]
        current.reserveCapacity(snapshot.flows.count)

        for flow in snapshot.flows {
            current[flow.key] = (flow.bytesIn, flow.bytesOut)

            guard let last = previousFlows[flow.key] else {
                // 首次出现：只建立基线。
                continue
            }

            // 计数值回退说明四元组被复用或 socket 重建，这一轮按 0 处理。
            let deltaIn = flow.bytesIn >= last.bytesIn ? flow.bytesIn - last.bytesIn : 0
            let deltaOut = flow.bytesOut >= last.bytesOut ? flow.bytesOut - last.bytesOut : 0
            guard deltaIn > 0 || deltaOut > 0 else { continue }

            guard let endpoint = EndpointParser.parse(flow.remote) else { continue }
            deltas.append(
                FlowDelta(
                    pid: flow.pid,
                    host: endpoint.host,
                    port: endpoint.port,
                    bytesIn: deltaIn,
                    bytesOut: deltaOut
                )
            )
        }

        // 已被关闭的连接不再保留：它们的最后一段增量已在上一轮计入。
        previousFlows = current
        return deltas
    }

    mutating func reset() {
        previousFlows.removeAll(keepingCapacity: true)
    }

    var trackedFlowCount: Int { previousFlows.count }
}
