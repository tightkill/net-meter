import CPcap
import Foundation

/// 用 libpcap 抓 DNS 应答与 TLS 握手，产出「地址 → 域名」映射。
///
/// 不需要 root：只要当前用户在 `access_bpf` 组里，就能打开 `/dev/bpf*`。
/// 没有权限时 `pcap_open_live` 会失败，此时通过 `onStatus` 上报，主功能照常。
final class DomainCollector: @unchecked Sendable {

    enum Status: Sendable, Equatable {
        case idle
        case running(device: String)
        case denied(String)
        case failed(String)
    }

    var onEvents: (@Sendable ([DomainEvent]) -> Void)?
    var onStatus: (@Sendable (Status) -> Void)?

    private let queue = DispatchQueue(label: "com.mac-utils.netmeter.pcap", qos: .utility)
    private let lock = NSLock()

    private var running = false
    private var handle: OpaquePointer?
    private var device: String?

    /// 开始抓包。重复调用会先停掉旧会话。
    func start(device: String) {
        stop()
        lock.lock()
        running = true
        self.device = device
        lock.unlock()

        queue.async { [weak self] in
            self?.loop(device: device)
        }
    }

    func stop() {
        lock.lock()
        running = false
        lock.unlock()
        // 循环有 200 ms 超时，无需强杀；handle 只在抓包队列上使用。
    }

    private func isRunning() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    private func loop(device: String) {
        var errorBuffer = [CChar](repeating: 0, count: Int(PCAP_ERRBUF_SIZE))

        guard let session = pcap_open_live(device, 700, 0, 200, &errorBuffer) else {
            let message = String(decoding: errorBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let detail = message.isEmpty ? "无法打开 \(device)" : message
            onStatus?(detail.contains("permission") || detail.contains("Permission")
                ? .denied(detail)
                : .failed(detail))
            return
        }

        handle = session
        defer {
            pcap_close(session)
            handle = nil
        }

        // 只看 DNS 与 TLS 握手首包：
        // `tcp[((tcp[12] & 0xf0) >> 2)] = 0x16` 表示 TCP 载荷第一个字节是 TLS 记录类型
        // handshake，能把 99% 的 443 数据流量挡在内核层，不让它进用户态。
        var program = bpf_program()
        let filter = "udp port 53 or (tcp port 443 and tcp[((tcp[12] & 0xf0) >> 2)] = 0x16)"

        guard pcap_compile(session, &program, filter, 1, PCAP_NETMASK_UNKNOWN) == 0 else {
            // 过滤器编译失败就不要抓了：无过滤会抓全量流量，代价远大于收益。
            onStatus?(.failed("BPF 过滤器编译失败"))
            return
        }
        pcap_setfilter(session, &program)
        pcap_freecode(&program)

        onStatus?(.running(device: device))

        var header: UnsafeMutablePointer<pcap_pkthdr>?
        var data: UnsafePointer<UInt8>?

        while isRunning() {
            let result = pcap_next_ex(session, &header, &data)

            switch result {
            case 1:
                guard let header, let data else { continue }
                let length = Int(header.pointee.caplen)
                guard length > 0 else { continue }

                let packet = Array(UnsafeBufferPointer(start: data, count: length))
                let events = PacketParsers.parse(packet)
                if !events.isEmpty {
                    onEvents?(events)
                }

            case 0:
                continue

            default:
                lock.lock()
                running = false
                lock.unlock()
            }
        }
    }
}
