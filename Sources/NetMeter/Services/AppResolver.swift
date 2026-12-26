import AppKit
import Darwin

/// 一个可用来聚合流量的应用身份。
struct AppIdentity: Sendable, Hashable {
    /// 稳定键：bundle id > 可执行路径 > `pid:`
    let key: String
    let name: String
}

/// pid → 应用身份。
///
/// `nettop` 给的名字被截断到 15 字符（`com.docker.back.58527`），不能直接展示；
/// 这里用 `NSRunningApplication` 反查真实名称，查不到再退回可执行路径。
@MainActor
enum AppResolver {

    static func resolve(pid: Int32, fallbackName: String) -> AppIdentity {
        if let app = NSRunningApplication(processIdentifier: pid_t(pid)) {
            let path = app.executableURL?.path ?? executablePath(pid: pid)

            let key = app.bundleIdentifier ?? path ?? "pid:\(pid)"
            let name = app.localizedName
                ?? path.map { ($0 as NSString).lastPathComponent }
                ?? fallbackName

            return AppIdentity(key: key, name: name)
        }

        if let path = executablePath(pid: pid) {
            return AppIdentity(key: path, name: (path as NSString).lastPathComponent)
        }

        return AppIdentity(key: "pid:\(pid)", name: fallbackName)
    }

    /// 系统守护进程通常不在 `NSRunningApplication` 里，只能用 libproc 取路径。
    private static func executablePath(pid: Int32) -> String? {
        // PROC_PIDPATHINFO_MAXSIZE 没有导入 Swift，值就是 4 × MAXPATHLEN。
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }

        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
