import Darwin
import Foundation

// MARK: - 数据模型

/// 单个网络接口在某一时刻的累计计数器。
///
/// 数值来自内核 `if_data64`，但实测只填了低 32 位（恒等于 `netstat` 读数 mod 2³²），
/// 约 4.29 GB 回绕一次。因此**不能跨接口相加后求差**，必须逐接口差分并处理回绕，
/// 具体见 `RateAccumulator.wrappedDelta`。
struct InterfaceCounters: Sendable, Equatable {
    let name: String
    let inBytes: UInt64
    let outBytes: UInt64
}

/// 一次全量接口采样。
struct InterfaceSample: Sendable, Equatable {
    let timestamp: Date
    let interfaces: [InterfaceCounters]

    /// 主物理网卡集合：`en*`。
    ///
    /// 刻意排除 `lo0`（本地回环）、`awdl*`（AirDrop 直连）、`utun*`（VPN 隧道）、
    /// `bridge*`（虚拟机桥接）、`anpi*`（Apple 私有网卡），避免重复计数。
    var physical: [InterfaceCounters] {
        interfaces.filter { $0.name.hasPrefix("en") }
    }
}

// MARK: - 错误

enum InterfaceSamplerError: Error, Equatable {
    case sysctlFailed(code: Int32)
}

// MARK: - 采样器

/// 通过 `sysctl(NET_RT_IFLIST2)` 读取网卡累计字节数。
///
/// 单次调用实测 < 1 ms，不需要任何权限，因此可以 1 Hz 调用而不影响系统。
enum InterfaceSampler {

    /// `NET_RT_IFLIST2`：返回带 `if_data64` 的接口列表。
    /// 这两个常量在 Swift 里没有稳定导入，直接写数值并在此注释来源（`<net/route.h>`）。
    private static let netRTIFLIST2: Int32 = 6

    /// `RTM_IFINFO2`：`if_msghdr2` 的消息类型。
    private static let rtmIFINFO2: UInt8 = 0x12

    /// 读取当前所有接口的累计计数器。
    static func read(at timestamp: Date = Date()) throws -> InterfaceSample {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, netRTIFLIST2, 0]
        var length = 0

        guard sysctl(&mib, u_int(mib.count), nil, &length, nil, 0) == 0, length > 0 else {
            throw InterfaceSamplerError.sysctlFailed(code: errno)
        }

        var buffer = [UInt8](repeating: 0, count: length)
        let status = buffer.withUnsafeMutableBytes { raw -> Int32 in
            guard let base = raw.baseAddress else { return -1 }
            var size = length
            defer { length = size }
            return sysctl(&mib, u_int(mib.count), base, &size, nil, 0)
        }
        guard status == 0 else {
            throw InterfaceSamplerError.sysctlFailed(code: errno)
        }

        var counters: [InterfaceCounters] = []
        buffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0

            while offset + MemoryLayout<if_msghdr>.size <= length {
                let header = base.advanced(by: offset).assumingMemoryBound(to: if_msghdr.self)
                let messageLength = Int(header.pointee.ifm_msglen)
                guard messageLength > 0, offset + messageLength <= length else { break }

                if header.pointee.ifm_type == rtmIFINFO2 {
                    let info = base.advanced(by: offset)
                        .assumingMemoryBound(to: if_msghdr2.self)
                        .pointee

                    if let name = interfaceName(for: info.ifm_index) {
                        counters.append(
                            InterfaceCounters(
                                name: name,
                                inBytes: info.ifm_data.ifi_ibytes,
                                outBytes: info.ifm_data.ifi_obytes
                            )
                        )
                    }
                }

                offset += messageLength
            }
        }

        return InterfaceSample(
            timestamp: timestamp,
            interfaces: counters.sorted { $0.name < $1.name }
        )
    }

    /// 接口索引 → BSD 名称（`en0` / `utun3` …）。
    private static func interfaceName(for index: UInt16) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(IFNAMSIZ) + 1)
        guard if_indextoname(UInt32(index), &buffer) != nil else { return nil }

        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
