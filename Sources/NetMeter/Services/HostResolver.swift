import Darwin
import Foundation

/// 对端 IP 的反向 DNS 解析（PTR）。
///
/// 约束：
/// - 只处理公网 IP，内网 / 链路本地直接跳过；
/// - 并发上限 4，避免一次启动把几十个查询同时压到系统解析器；
/// - 结果按进程生命周期缓存，失败也记下来，不反复重试；
/// - `getnameinfo` 是阻塞调用，只能放在后台队列。
final class HostResolver: @unchecked Sendable {

    private let queue = DispatchQueue(
        label: "com.mac-utils.netmeter.ptr",
        qos: .utility,
        attributes: .concurrent
    )
    private let limit = DispatchSemaphore(value: 4)
    private let lock = NSLock()

    private var resolved: [String: String] = [:]
    private var attempted: Set<String> = []
    private var pending: Set<String> = []

    func cachedName(for host: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return resolved[host]
    }

    /// 发起一次反查。返回 false 表示已缓存、已尝试过或正在查询中。
    @discardableResult
    func resolve(_ host: String, completion: @escaping @MainActor (String?) -> Void) -> Bool {
        guard !EndpointParser.isLocal(host) else { return false }
        guard host.contains(".") || host.contains(":") else { return false }

        lock.lock()
        if let cached = resolved[host] {
            lock.unlock()
            Task { @MainActor in completion(cached) }
            return false
        }
        if attempted.contains(host) || pending.contains(host) {
            lock.unlock()
            return false
        }
        pending.insert(host)
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }

            self.limit.wait()
            defer { self.limit.signal() }

            let name = Self.reverseLookup(host)

            self.lock.lock()
            self.pending.remove(host)
            self.attempted.insert(host)
            if let name {
                self.resolved[host] = name
            }
            self.lock.unlock()

            Task { @MainActor in
                completion(name)
            }
        }

        return true
    }

    // MARK: 系统调用

    private static func reverseLookup(_ ip: String) -> String? {
        var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))

        let status: Int32
        if ip.contains(":") {
            var address = in6_addr()
            guard inet_pton(AF_INET6, ip, &address) == 1 else { return nil }

            var socketAddress = sockaddr_in6()
            socketAddress.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            socketAddress.sin6_family = sa_family_t(AF_INET6)
            socketAddress.sin6_addr = address

            status = withUnsafePointer(to: socketAddress) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                    getnameinfo(
                        sockaddrPointer,
                        socklen_t(MemoryLayout<sockaddr_in6>.size),
                        &hostBuffer,
                        socklen_t(hostBuffer.count),
                        nil,
                        0,
                        NI_NAMEREQD
                    )
                }
            }
        } else {
            var address = in_addr()
            guard inet_pton(AF_INET, ip, &address) == 1 else { return nil }

            var socketAddress = sockaddr_in()
            socketAddress.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            socketAddress.sin_family = sa_family_t(AF_INET)
            socketAddress.sin_addr = address

            status = withUnsafePointer(to: socketAddress) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                    getnameinfo(
                        sockaddrPointer,
                        socklen_t(MemoryLayout<sockaddr_in>.size),
                        &hostBuffer,
                        socklen_t(hostBuffer.count),
                        nil,
                        0,
                        NI_NAMEREQD
                    )
                }
            }
        }

        guard status == 0 else { return nil }

        let bytes = hostBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let name = String(decoding: bytes, as: UTF8.self)
        return name.isEmpty ? nil : name
    }
}
