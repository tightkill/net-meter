import Foundation

/// 一条待落盘的时间桶（分钟粒度）。
///
/// `key` 复用同一套逻辑承载两类维度：网卡名（`en0`）或应用身份键（bundle id / 路径）。
struct MinuteBucket: Sendable, Equatable {
    let minuteStart: Int64
    let key: String
    let bytesIn: UInt64
    let bytesOut: UInt64
}

/// 把逐秒增量聚成分钟桶，供落盘使用。
///
/// 只保留当前分钟与尚未落盘的桶；`drainCompleted` 会把已经走完的分钟整批取走。
/// 纯逻辑，不碰时钟也不碰数据库，边界可以单测。
struct MinuteBucketBuilder: Sendable {

    private struct Key: Hashable {
        let minuteStart: Int64
        let key: String
    }

    private var buckets: [Key: Totals] = [:]

    mutating func add(bytesIn: UInt64, bytesOut: UInt64, key: String, at date: Date) {
        guard bytesIn > 0 || bytesOut > 0 else { return }

        let minute = Int64(date.timeIntervalSince1970) / 60 * 60
        let bucketKey = Key(minuteStart: minute, key: key)
        buckets[bucketKey, default: .zero] += Totals(bytesIn: bytesIn, bytesOut: bytesOut)
    }

    mutating func add(_ delta: RateAccumulator.Delta, key: String, at date: Date) {
        add(bytesIn: delta.bytesIn, bytesOut: delta.bytesOut, key: key, at: date)
    }

    /// 取出所有早于当前分钟的桶；当前这一分钟留在内存里继续累加。
    mutating func drainCompleted(before date: Date) -> [MinuteBucket] {
        let currentMinute = Int64(date.timeIntervalSince1970) / 60 * 60
        let completed = buckets.keys.filter { $0.minuteStart < currentMinute }
        guard !completed.isEmpty else { return [] }

        var result: [MinuteBucket] = []
        result.reserveCapacity(completed.count)

        for key in completed {
            guard let totals = buckets.removeValue(forKey: key) else { continue }
            result.append(
                MinuteBucket(
                    minuteStart: key.minuteStart,
                    key: key.key,
                    bytesIn: totals.bytesIn,
                    bytesOut: totals.bytesOut
                )
            )
        }

        return result.sorted {
            $0.minuteStart == $1.minuteStart
                ? $0.key < $1.key
                : $0.minuteStart < $1.minuteStart
        }
    }

    /// 写入失败时把桶放回内存，避免丢数据。
    mutating func restore(_ drained: [MinuteBucket]) {
        for bucket in drained {
            let key = Key(minuteStart: bucket.minuteStart, key: bucket.key)
            buckets[key, default: .zero] += Totals(bytesIn: bucket.bytesIn, bytesOut: bucket.bytesOut)
        }
    }

    /// 尚未落盘的总量（含当前这一分钟），用于界面上「今日」的实时补足。
    var pendingTotals: Totals {
        buckets.values.reduce(.zero, +)
    }

    /// 丢弃内存中尚未落盘的桶（清空历史时使用）。
    mutating func reset() {
        buckets.removeAll()
    }

    var pendingBucketCount: Int { buckets.count }
}
