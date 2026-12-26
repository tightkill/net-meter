import Foundation

// MARK: - 模型

struct Totals: Sendable, Equatable {
    var bytesIn: UInt64 = 0
    var bytesOut: UInt64 = 0

    static let zero = Totals()

    var total: UInt64 { bytesIn &+ bytesOut }

    static func + (lhs: Totals, rhs: Totals) -> Totals {
        Totals(bytesIn: lhs.bytesIn &+ rhs.bytesIn, bytesOut: lhs.bytesOut &+ rhs.bytesOut)
    }

    static func += (lhs: inout Totals, rhs: Totals) {
        lhs = lhs + rhs
    }
}

/// 某一天（本地时区零点）的合计。
struct DayTotal: Sendable, Equatable, Identifiable {
    let dayStart: Date
    let totals: Totals

    var id: Date { dayStart }
}

/// 历史数据概览，用于设置页展示与清理前确认。
struct HistoryStats: Sendable, Equatable {
    let earliest: Date?
    let latest: Date?
    let bucketRows: Int64
    let databaseBytes: Int64
}

/// 某个应用在区间内的合计。
struct AppUsage: Sendable, Equatable, Identifiable {
    let appID: Int64
    let key: String
    let name: String
    let totals: Totals

    var id: Int64 { appID }
}

/// 某个对端地址在区间内的合计。
struct HostUsage: Sendable, Equatable, Identifiable {
    let hostID: Int64
    let addr: String
    /// PTR 反查结果
    let hostname: String?
    /// SNI / DNS 解析出的域名
    let domain: String?
    /// 域名来源：2 = SNI，1 = DNS，0 = PTR
    let domainPriority: Int?
    let asn: Int?
    let organization: String?
    let totals: Totals

    var id: Int64 { hostID }

    /// 优先域名，其次 PTR，再退到组织、ASN 号或 IP。
    var displayName: String {
        if let domain, !domain.isEmpty { return domain }
        if let hostname, !hostname.isEmpty { return hostname }
        if let organization, !organization.isEmpty { return organization }
        if let asn { return "AS\(asn)" }
        return addr
    }

    var domainSourceLabel: String? {
        switch domainPriority {
        case 2: return "SNI"
        case 1: return "DNS"
        case 0: return "PTR"
        default: return nil
        }
    }

    /// 「按域名」聚合的键：优先 SNI/DNS，其次 PTR，最后退化为地址。
    var groupingDomain: String {
        if let domain { return HostNaming.registrableDomain(domain) }
        if let hostname { return HostNaming.registrableDomain(hostname) }
        return addr
    }

    /// 「按组织」聚合的键。
    var organizationKey: String {
        if let organization, !organization.isEmpty { return organization }
        if let asn { return "AS\(asn)" }
        return addr
    }
}

/// 目标列表的聚合方式。
enum HostGrouping: String, CaseIterable, Identifiable, Sendable {
    case domain
    case organization
    case address

    var id: String { rawValue }

    var label: String {
        switch self {
        case .domain: return "按域名"
        case .organization: return "按组织"
        case .address: return "按地址"
        }
    }
}

// MARK: - Store

/// SQLite 持久层：分钟桶写入、按天/按应用读取、小时汇总与保留期清理。
///
/// 用 actor 隔离，所有 SQL 都在同一条串行执行线上，避免 `SQLiteDatabase`
/// 被多线程同时使用。
actor Store {

    /// 分钟桶保留 3 天。
    static let minuteRetention: TimeInterval = 3 * 24 * 3600

    /// 小时桶保留 180 天。
    static let hourRetention: TimeInterval = 180 * 24 * 3600

    private let db: SQLiteDatabase
    private let filePath: String
    private var ifaceIDs: [String: Int64] = [:]
    private var appIDs: [String: Int64] = [:]
    private var hostIDs: [String: Int64] = [:]

    init(path: String) throws {
        filePath = path
        db = try SQLiteDatabase(path: path)
        try Self.migrate(db)
    }

    /// 测试用：内存库，进程退出即消失。
    init(inMemory: Bool) throws {
        precondition(inMemory, "仅用于测试")
        filePath = ":memory:"
        db = try SQLiteDatabase(path: ":memory:")
        try Self.migrate(db)
    }

    /// `~/Library/Application Support/NetMeter/metrics.db`
    static func defaultPath() throws -> String {
        if let override = getenv("NETMETER_DB_PATH"), override.pointee != 0 {
            let path = String(cString: override)
            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true
            )
            return path
        }
        let manager = FileManager.default
        let base = try manager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = base.appendingPathComponent("NetMeter", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("metrics.db").path
    }

    // MARK: 建表

    private static func migrate(_ db: SQLiteDatabase) throws {
        try db.execute(
            """
            CREATE TABLE IF NOT EXISTS iface (
                id   INTEGER PRIMARY KEY,
                name TEXT UNIQUE NOT NULL,
                kind TEXT NOT NULL DEFAULT 'other'
            );

            CREATE TABLE IF NOT EXISTS iface_bucket (
                ts         INTEGER NOT NULL,
                resolution INTEGER NOT NULL,
                iface_id   INTEGER NOT NULL,
                bytes_in   INTEGER NOT NULL,
                bytes_out  INTEGER NOT NULL,
                PRIMARY KEY (ts, resolution, iface_id)
            ) WITHOUT ROWID;

            CREATE INDEX IF NOT EXISTS idx_bucket_resolution_ts
                ON iface_bucket(resolution, ts);

            CREATE TABLE IF NOT EXISTS app (
                id         INTEGER PRIMARY KEY,
                key        TEXT UNIQUE NOT NULL,
                name       TEXT NOT NULL,
                first_seen INTEGER NOT NULL
            );

            CREATE TABLE IF NOT EXISTS app_bucket (
                ts         INTEGER NOT NULL,
                resolution INTEGER NOT NULL,
                app_id     INTEGER NOT NULL,
                bytes_in   INTEGER NOT NULL,
                bytes_out  INTEGER NOT NULL,
                PRIMARY KEY (ts, resolution, app_id)
            ) WITHOUT ROWID;

            CREATE INDEX IF NOT EXISTS idx_app_bucket_resolution_ts
                ON app_bucket(resolution, ts);

            CREATE TABLE IF NOT EXISTS host (
                id          INTEGER PRIMARY KEY,
                addr        TEXT UNIQUE NOT NULL,
                hostname    TEXT,
                resolved_at INTEGER
            );

            CREATE TABLE IF NOT EXISTS host_bucket (
                ts         INTEGER NOT NULL,
                resolution INTEGER NOT NULL,
                host_id    INTEGER NOT NULL,
                bytes_in   INTEGER NOT NULL,
                bytes_out  INTEGER NOT NULL,
                PRIMARY KEY (ts, resolution, host_id)
            ) WITHOUT ROWID;

            CREATE INDEX IF NOT EXISTS idx_host_bucket_resolution_ts
                ON host_bucket(resolution, ts);

            CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v TEXT);
            """
        )
        try db.execute(
            "INSERT INTO meta(k, v) VALUES('schema_version', '5') ON CONFLICT(k) DO NOTHING;"
        )

        // 老库升级：M3 之前没有 ASN 字段，M4 之前没有域名来源字段
        try addColumnIfNeeded(db, table: "host", column: "asn", definition: "INTEGER")
        try addColumnIfNeeded(db, table: "host", column: "country", definition: "TEXT")
        try addColumnIfNeeded(db, table: "host", column: "organization", definition: "TEXT")
        try addColumnIfNeeded(db, table: "host", column: "domain", definition: "TEXT")
        try addColumnIfNeeded(db, table: "host", column: "domain_priority", definition: "INTEGER")
    }

    private static func addColumnIfNeeded(
        _ db: SQLiteDatabase,
        table: String,
        column: String,
        definition: String
    ) throws {
        let statement = try db.prepare("PRAGMA table_info(\(table))")
        while try statement.step() {
            if statement.string(1) == column { return }
        }
        try db.execute("ALTER TABLE \(table) ADD COLUMN \(column) \(definition)")
    }

    // MARK: 写入

    /// 追加网卡分钟桶。同一分钟多次写入会累加，允许部分分钟被重复冲刷。
    func appendIface(_ buckets: [MinuteBucket], resolution: Int64 = 60) throws {
        guard !buckets.isEmpty else { return }

        try db.transaction {
            let statement = try db.prepare(
                """
                INSERT INTO iface_bucket(ts, resolution, iface_id, bytes_in, bytes_out)
                VALUES(?, ?, ?, ?, ?)
                ON CONFLICT(ts, resolution, iface_id) DO UPDATE SET
                    bytes_in  = bytes_in  + excluded.bytes_in,
                    bytes_out = bytes_out + excluded.bytes_out
                """
            )

            for bucket in buckets {
                let id = try ifaceID(for: bucket.key)
                statement.reset()
                try statement.bind(1, bucket.minuteStart)
                try statement.bind(2, resolution)
                try statement.bind(3, id)
                try statement.bind(4, bucket.bytesIn)
                try statement.bind(5, bucket.bytesOut)
                try statement.step()
            }
        }
    }

    /// 追加应用分钟桶。`names` 提供 key → 展示名，用于补齐应用维度表。
    func appendApps(_ buckets: [MinuteBucket], names: [String: String], resolution: Int64 = 60) throws {
        guard !buckets.isEmpty else { return }

        try db.transaction {
            let statement = try db.prepare(
                """
                INSERT INTO app_bucket(ts, resolution, app_id, bytes_in, bytes_out)
                VALUES(?, ?, ?, ?, ?)
                ON CONFLICT(ts, resolution, app_id) DO UPDATE SET
                    bytes_in  = bytes_in  + excluded.bytes_in,
                    bytes_out = bytes_out + excluded.bytes_out
                """
            )

            for bucket in buckets {
                let id = try appID(for: bucket.key, name: names[bucket.key] ?? bucket.key)
                statement.reset()
                try statement.bind(1, bucket.minuteStart)
                try statement.bind(2, resolution)
                try statement.bind(3, id)
                try statement.bind(4, bucket.bytesIn)
                try statement.bind(5, bucket.bytesOut)
                try statement.step()
            }
        }
    }

    /// 追加目标（对端地址）分钟桶。
    func appendHosts(_ buckets: [MinuteBucket], resolution: Int64 = 60) throws {
        guard !buckets.isEmpty else { return }

        try db.transaction {
            let statement = try db.prepare(
                """
                INSERT INTO host_bucket(ts, resolution, host_id, bytes_in, bytes_out)
                VALUES(?, ?, ?, ?, ?)
                ON CONFLICT(ts, resolution, host_id) DO UPDATE SET
                    bytes_in  = bytes_in  + excluded.bytes_in,
                    bytes_out = bytes_out + excluded.bytes_out
                """
            )

            for bucket in buckets {
                let id = try hostID(for: bucket.key)
                statement.reset()
                try statement.bind(1, bucket.minuteStart)
                try statement.bind(2, resolution)
                try statement.bind(3, id)
                try statement.bind(4, bucket.bytesIn)
                try statement.bind(5, bucket.bytesOut)
                try statement.step()
            }
        }
    }

    /// 回填 ASN / 组织。同样用 upsert，允许早于首次落盘完成。
    func updateHostASN(_ addr: String, asn: Int, country: String?, organization: String?) throws {
        let statement = try db.prepare(
            """
            INSERT INTO host(addr, asn, country, organization) VALUES(?, ?, ?, ?)
            ON CONFLICT(addr) DO UPDATE SET
                asn          = excluded.asn,
                country      = excluded.country,
                organization = excluded.organization
            """
        )
        try statement.bind(1, addr)
        try statement.bind(2, Int64(asn))
        if let country {
            try statement.bind(3, country)
        } else {
            try statement.bindNull(3)
        }
        if let organization {
            try statement.bind(4, organization)
        } else {
            try statement.bindNull(4)
        }
        try statement.step()
    }

    /// 批量回填 SNI / DNS 域名。
    ///
    /// 只有优先级不低于已有记录时才覆盖：SNI(2) > DNS(1) > PTR(0)，
    /// 避免后续一个泛泛的 DNS 应答把精确的 SNI 结果冲掉。
    func updateHostDomains(_ events: [DomainEvent]) throws {
        guard !events.isEmpty else { return }

        try db.transaction {
            let statement = try db.prepare(
                """
                INSERT INTO host(addr, domain, domain_priority) VALUES(?, ?, ?)
                ON CONFLICT(addr) DO UPDATE SET
                    domain          = excluded.domain,
                    domain_priority = excluded.domain_priority
                WHERE host.domain_priority IS NULL
                   OR host.domain_priority <= excluded.domain_priority
                """
            )

            for event in events {
                statement.reset()
                try statement.bind(1, event.address)
                try statement.bind(2, event.domain)
                try statement.bind(3, Int64(event.source.priority))
                try statement.step()
            }
        }
    }

    /// 反查成功后回填域名。
    ///
    /// 用 upsert 而不是 UPDATE：反查通常几十毫秒就返回，而 host 行要等
    /// 5 秒一次的落盘才创建，纯 UPDATE 会命中 0 行、名字直接丢掉。
    func updateHostname(_ addr: String, hostname: String) throws {
        let statement = try db.prepare(
            """
            INSERT INTO host(addr, hostname, resolved_at) VALUES(?, ?, ?)
            ON CONFLICT(addr) DO UPDATE SET
                hostname    = excluded.hostname,
                resolved_at = excluded.resolved_at
            """
        )
        try statement.bind(1, addr)
        try statement.bind(2, hostname)
        try statement.bind(3, Int64(Date().timeIntervalSince1970))
        try statement.step()
    }

    private func hostID(for addr: String) throws -> Int64 {
        if let cached = hostIDs[addr] { return cached }

        let insert = try db.prepare("INSERT INTO host(addr) VALUES(?) ON CONFLICT(addr) DO NOTHING")
        try insert.bind(1, addr)
        try insert.step()

        let select = try db.prepare("SELECT id FROM host WHERE addr = ?")
        try select.bind(1, addr)
        guard try select.step() else { return 0 }

        let id = select.int64(0)
        hostIDs[addr] = id
        return id
    }

    private func ifaceID(for name: String) throws -> Int64 {
        if let cached = ifaceIDs[name] { return cached }

        let insert = try db.prepare("INSERT INTO iface(name) VALUES(?) ON CONFLICT(name) DO NOTHING")
        try insert.bind(1, name)
        try insert.step()

        let select = try db.prepare("SELECT id FROM iface WHERE name = ?")
        try select.bind(1, name)
        guard try select.step() else { return 0 }

        let id = select.int64(0)
        ifaceIDs[name] = id
        return id
    }

    private func appID(for key: String, name: String) throws -> Int64 {
        if let cached = appIDs[key] {
            // 展示名可能随语言/版本变化，顺手刷新。
            let update = try db.prepare("UPDATE app SET name = ? WHERE id = ? AND name <> ?")
            try update.bind(1, name)
            try update.bind(2, cached)
            try update.bind(3, name)
            try update.step()
            return cached
        }

        let insert = try db.prepare(
            """
            INSERT INTO app(key, name, first_seen) VALUES(?, ?, ?)
            ON CONFLICT(key) DO UPDATE SET name = excluded.name
            """
        )
        try insert.bind(1, key)
        try insert.bind(2, name)
        try insert.bind(3, Int64(Date().timeIntervalSince1970))
        try insert.step()

        let select = try db.prepare("SELECT id FROM app WHERE key = ?")
        try select.bind(1, key)
        guard try select.step() else { return 0 }

        let id = select.int64(0)
        appIDs[key] = id
        return id
    }

    // MARK: 读取

    /// 今天零点到现在的合计（分钟桶）。
    func todayTotals(now: Date = Date(), calendar: Calendar = .current) throws -> Totals {
        let start = Int64(calendar.startOfDay(for: now).timeIntervalSince1970)
        let end = Int64(now.timeIntervalSince1970) + 60
        return try sum(resolution: 60, from: start, to: end)
    }

    /// 最近 N 天，按时间正序返回，缺失的日期补零，方便界面画固定行数。
    ///
    /// 今天用分钟桶（当前小时还没进小时桶），历史日期用小时桶。
    func dailyTotals(
        days: Int,
        now: Date = Date(),
        calendar: Calendar = .current
    ) throws -> [DayTotal] {
        guard days > 0 else { return [] }

        let todayStart = calendar.startOfDay(for: now)
        guard let rangeStart = calendar.date(byAdding: .day, value: -(days - 1), to: todayStart) else {
            return []
        }

        var byDay: [Date: Totals] = [:]
        for offset in 0..<days {
            guard let day = calendar.date(byAdding: .day, value: offset, to: rangeStart) else { continue }
            byDay[day] = .zero
        }

        let historical = try sumsByLocalDay(
            resolution: 3600,
            from: Int64(rangeStart.timeIntervalSince1970),
            to: Int64(todayStart.timeIntervalSince1970),
            calendar: calendar
        )
        for (day, totals) in historical {
            byDay[day, default: .zero] += totals
        }

        let today = try sumsByLocalDay(
            resolution: 60,
            from: Int64(todayStart.timeIntervalSince1970),
            to: Int64(now.timeIntervalSince1970) + 60,
            calendar: calendar
        )
        for (day, totals) in today {
            byDay[day, default: .zero] += totals
        }

        return byDay
            .map { DayTotal(dayStart: $0.key, totals: $0.value) }
            .sorted { $0.dayStart < $1.dayStart }
    }

    /// 应用维度合计，按总量降序。今天用分钟桶，历史用小时桶，两者不重叠。
    func appUsage(
        since: Date,
        now: Date = Date(),
        calendar: Calendar = .current
    ) throws -> [AppUsage] {
        let todayStart = calendar.startOfDay(for: now)
        var merged: [Int64: (key: String, name: String, totals: Totals)] = [:]

        if since < todayStart {
            // 历史数据是小时粒度，起点向下取整到整点；否则 14:30 起查会漏掉
            // 覆盖 14:00–14:59 的那个小时桶（桶的 ts 是 14:00，小于起点）。
            let aligned = Date(timeIntervalSince1970: TimeInterval(Int64(since.timeIntervalSince1970) / 3600 * 3600))
            try accumulateApps(resolution: 3600, from: aligned, to: todayStart, into: &merged)
        }

        let start = max(since, todayStart)
        try accumulateApps(resolution: 60, from: start, to: now.addingTimeInterval(60), into: &merged)

        return merged
            .map { AppUsage(appID: $0.key, key: $0.value.key, name: $0.value.name, totals: $0.value.totals) }
            .sorted { $0.totals.total > $1.totals.total }
    }

    /// 目标聚合的中间结构，避免七元组在代码里来回展开。
    private struct HostAccumulator {
        var addr: String
        var hostname: String?
        var domain: String?
        var domainPriority: Int?
        var asn: Int?
        var organization: String?
        var totals: Totals = .zero
    }

    /// 目标（对端地址）维度合计，按总量降序。今天用分钟桶，历史用小时桶。
    func hostUsage(
        since: Date,
        now: Date = Date(),
        calendar: Calendar = .current
    ) throws -> [HostUsage] {
        let todayStart = calendar.startOfDay(for: now)
        var merged: [Int64: HostAccumulator] = [:]

        if since < todayStart {
            // 历史数据是小时粒度，起点向下取整到整点，避免漏掉当前小时桶。
            let aligned = Date(timeIntervalSince1970: TimeInterval(Int64(since.timeIntervalSince1970) / 3600 * 3600))
            try accumulateHosts(resolution: 3600, from: aligned, to: todayStart, into: &merged)
        }

        let start = max(since, todayStart)
        try accumulateHosts(resolution: 60, from: start, to: now.addingTimeInterval(60), into: &merged)

        return merged
            .map {
                HostUsage(
                    hostID: $0.key,
                    addr: $0.value.addr,
                    hostname: $0.value.hostname,
                    domain: $0.value.domain,
                    domainPriority: $0.value.domainPriority,
                    asn: $0.value.asn,
                    organization: $0.value.organization,
                    totals: $0.value.totals
                )
            }
            .sorted { $0.totals.total > $1.totals.total }
    }

    /// 任意区间的合计，指定桶精度（60 / 3600）。主要给测试与后续自定义区间复用。
    func totals(resolution: Int64, from: Date, to: Date) throws -> Totals {
        try sum(
            resolution: resolution,
            from: Int64(from.timeIntervalSince1970),
            to: Int64(to.timeIntervalSince1970)
        )
    }

    private func sum(resolution: Int64, from: Int64, to: Int64) throws -> Totals {
        guard from < to else { return .zero }

        let statement = try db.prepare(
            """
            SELECT COALESCE(SUM(bytes_in), 0), COALESCE(SUM(bytes_out), 0)
            FROM iface_bucket
            WHERE resolution = ? AND ts >= ? AND ts < ?
            """
        )
        try statement.bind(1, resolution)
        try statement.bind(2, from)
        try statement.bind(3, to)
        guard try statement.step() else { return .zero }

        return Totals(
            bytesIn: UInt64(max(0, statement.int64(0))),
            bytesOut: UInt64(max(0, statement.int64(1)))
        )
    }

    private func sumsByLocalDay(
        resolution: Int64,
        from: Int64,
        to: Int64,
        calendar: Calendar
    ) throws -> [Date: Totals] {
        guard from < to else { return [:] }

        let statement = try db.prepare(
            """
            SELECT ts, bytes_in, bytes_out
            FROM iface_bucket
            WHERE resolution = ? AND ts >= ? AND ts < ?
            """
        )
        try statement.bind(1, resolution)
        try statement.bind(2, from)
        try statement.bind(3, to)

        var result: [Date: Totals] = [:]
        while try statement.step() {
            let timestamp = statement.int64(0)
            let day = calendar.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(timestamp)))
            var totals = result[day, default: .zero]
            totals.bytesIn += UInt64(max(0, statement.int64(1)))
            totals.bytesOut += UInt64(max(0, statement.int64(2)))
            result[day] = totals
        }
        return result
    }

    private func accumulateApps(
        resolution: Int64,
        from: Date,
        to: Date,
        into merged: inout [Int64: (key: String, name: String, totals: Totals)]
    ) throws {
        let start = Int64(from.timeIntervalSince1970)
        let end = Int64(to.timeIntervalSince1970)
        guard start < end else { return }

        let statement = try db.prepare(
            """
            SELECT b.app_id, a.key, a.name, SUM(b.bytes_in), SUM(b.bytes_out)
            FROM app_bucket b
            JOIN app a ON a.id = b.app_id
            WHERE b.resolution = ? AND b.ts >= ? AND b.ts < ?
            GROUP BY b.app_id
            """
        )
        try statement.bind(1, resolution)
        try statement.bind(2, start)
        try statement.bind(3, end)

        while try statement.step() {
            let appID = statement.int64(0)
            let key = statement.string(1) ?? ""
            let name = statement.string(2) ?? key
            let totals = Totals(
                bytesIn: UInt64(max(0, statement.int64(3))),
                bytesOut: UInt64(max(0, statement.int64(4)))
            )

            var entry = merged[appID] ?? (key, name, .zero)
            entry.key = key
            entry.name = name
            entry.totals += totals
            merged[appID] = entry
        }
    }

    private func accumulateHosts(
        resolution: Int64,
        from: Date,
        to: Date,
        into merged: inout [Int64: HostAccumulator]
    ) throws {
        let start = Int64(from.timeIntervalSince1970)
        let end = Int64(to.timeIntervalSince1970)
        guard start < end else { return }

        let statement = try db.prepare(
            """
            SELECT b.host_id, h.addr, h.hostname, h.domain, h.domain_priority,
                   h.asn, h.organization, SUM(b.bytes_in), SUM(b.bytes_out)
            FROM host_bucket b
            JOIN host h ON h.id = b.host_id
            WHERE b.resolution = ? AND b.ts >= ? AND b.ts < ?
            GROUP BY b.host_id
            """
        )
        try statement.bind(1, resolution)
        try statement.bind(2, start)
        try statement.bind(3, end)

        while try statement.step() {
            let hostID = statement.int64(0)
            let addr = statement.string(1) ?? ""
            let hostname = statement.string(2)
            let domain = statement.string(3)
            let priority = statement.isNull(4) ? nil : Int(statement.int64(4))
            let asn = statement.isNull(5) ? nil : Int(statement.int64(5))
            let organization = statement.string(6)
            let totals = Totals(
                bytesIn: UInt64(max(0, statement.int64(7))),
                bytesOut: UInt64(max(0, statement.int64(8)))
            )

            var entry = merged[hostID] ?? HostAccumulator(
                addr: addr,
                hostname: hostname,
                domain: domain,
                domainPriority: priority,
                asn: asn,
                organization: organization
            )
            entry.addr = addr
            entry.hostname = hostname
            entry.domain = domain
            entry.domainPriority = priority
            entry.asn = asn
            entry.organization = organization
            entry.totals += totals
            merged[hostID] = entry
        }
    }

    // MARK: 时间线

    /// 按等宽桶聚合出堆叠曲线。今天用分钟桶，历史用小时桶，两者拼进同一组桶里。
    ///
    /// 今天的部分必须走分钟桶：小时桶只汇总「已完整且过了一小时」的时段，
    /// 直接用小时桶画今日会缺最近两小时。
    func timeline(
        dimension: TimelineDimension,
        days: Int,
        now: Date = Date(),
        calendar: Calendar = .current
    ) throws -> TimelineSeries {
        let todayStart = calendar.startOfDay(for: now)

        let start: Date
        let resolution: Int64
        let step: Int64
        var capacity: Int

        switch days {
        case 1:
            start = todayStart
            resolution = 60
            step = 300
            capacity = 288
        case 7:
            start = calendar.date(byAdding: .day, value: -6, to: todayStart) ?? todayStart
            resolution = 3600
            step = 3600
            capacity = 168
        default:
            start = calendar.date(byAdding: .day, value: -29, to: todayStart) ?? todayStart
            resolution = 3600
            step = 14400
            capacity = 180
        }

        let startEpoch = Int64(start.timeIntervalSince1970)
        let endEpoch = Int64(now.timeIntervalSince1970) + 60
        let needed = Int((endEpoch - startEpoch + step - 1) / step)
        capacity = max(1, min(capacity, needed))

        var incoming: [String: [UInt64]] = [:]
        var outgoing: [String: [UInt64]] = [:]

        let todayEpoch = Int64(todayStart.timeIntervalSince1970)
        if startEpoch < todayEpoch {
            try accumulateTimeline(
                dimension: dimension,
                resolution: resolution,
                from: startEpoch,
                to: todayEpoch,
                startEpoch: startEpoch,
                step: step,
                capacity: capacity,
                incoming: &incoming,
                outgoing: &outgoing
            )
        }

        try accumulateTimeline(
            dimension: dimension,
            resolution: 60,
            from: max(startEpoch, todayEpoch),
            to: endEpoch,
            startEpoch: startEpoch,
            step: step,
            capacity: capacity,
            incoming: &incoming,
            outgoing: &outgoing
        )

        let buckets = (0..<capacity).map {
            start.addingTimeInterval(TimeInterval(Int64($0) * step))
        }

        guard !incoming.isEmpty else {
            return TimelineSeries(buckets: buckets, series: [], step: TimeInterval(step))
        }

        let totals = incoming.mapValues { $0.reduce(0, &+) }
        let ordered = incoming.keys.sorted { lhs, rhs in
            let left = (totals[lhs] ?? 0) &+ (outgoing[lhs]?.reduce(0, &+) ?? 0)
            let right = (totals[rhs] ?? 0) &+ (outgoing[rhs]?.reduce(0, &+) ?? 0)
            return left > right
        }

        var series: [TimelineSerie] = []
        let head = dimension == .total ? ordered : Array(ordered.prefix(5))
        for name in head {
            series.append(
                TimelineSerie(
                    name: name,
                    bytesIn: incoming[name] ?? Array(repeating: 0, count: capacity),
                    bytesOut: outgoing[name] ?? Array(repeating: 0, count: capacity)
                )
            )
        }

        if dimension != .total, ordered.count > head.count {
            var restIn = Array(repeating: UInt64(0), count: capacity)
            var restOut = Array(repeating: UInt64(0), count: capacity)
            for name in ordered.dropFirst(head.count) {
                for index in 0..<capacity {
                    restIn[index] &+= incoming[name]?[index] ?? 0
                    restOut[index] &+= outgoing[name]?[index] ?? 0
                }
            }
            series.append(TimelineSerie(name: "其他", bytesIn: restIn, bytesOut: restOut))
        }

        return TimelineSeries(buckets: buckets, series: series, step: TimeInterval(step))
    }

    private func accumulateTimeline(
        dimension: TimelineDimension,
        resolution: Int64,
        from: Int64,
        to: Int64,
        startEpoch: Int64,
        step: Int64,
        capacity: Int,
        incoming: inout [String: [UInt64]],
        outgoing: inout [String: [UInt64]]
    ) throws {
        guard from < to else { return }

        let sql: String
        switch dimension {
        case .total:
            sql = """
            SELECT ts, '总量', SUM(bytes_in), SUM(bytes_out)
            FROM iface_bucket
            WHERE resolution = ? AND ts >= ? AND ts < ?
            GROUP BY ts
            """
        case .app:
            sql = """
            SELECT b.ts, a.name, SUM(b.bytes_in), SUM(b.bytes_out)
            FROM app_bucket b
            JOIN app a ON a.id = b.app_id
            WHERE b.resolution = ? AND b.ts >= ? AND b.ts < ?
            GROUP BY b.ts, b.app_id
            """
        case .host:
            sql = """
            SELECT b.ts, COALESCE(h.domain, h.hostname, h.organization, h.addr),
                   SUM(b.bytes_in), SUM(b.bytes_out)
            FROM host_bucket b
            JOIN host h ON h.id = b.host_id
            WHERE b.resolution = ? AND b.ts >= ? AND b.ts < ?
            GROUP BY b.ts, b.host_id
            """
        }

        let statement = try db.prepare(sql)
        try statement.bind(1, resolution)
        try statement.bind(2, from)
        try statement.bind(3, to)

        while try statement.step() {
            let index = Int((statement.int64(0) - startEpoch) / step)
            guard index >= 0, index < capacity else { continue }

            let name = statement.string(1) ?? ""
            let bytesIn = UInt64(max(0, statement.int64(2)))
            let bytesOut = UInt64(max(0, statement.int64(3)))

            var inArray = incoming[name] ?? Array(repeating: UInt64(0), count: capacity)
            var outArray = outgoing[name] ?? Array(repeating: UInt64(0), count: capacity)
            inArray[index] &+= bytesIn
            outArray[index] &+= bytesOut
            incoming[name] = inArray
            outgoing[name] = outArray
        }
    }

    // MARK: 汇总与清理

    /// 把已完整的分钟桶汇总成小时桶，并清理超期数据。
    ///
    /// 只汇总「整小时都还在分钟保留期内」的时段：否则分钟被删掉一部分后
    /// 再次汇总会把小时桶改小。
    func maintain(now: Date = Date()) throws {
        let epoch = Int64(now.timeIntervalSince1970)
        let minuteCutoff = epoch - Int64(Self.minuteRetention)
        let hourCutoff = epoch - Int64(Self.hourRetention)
        let currentHour = epoch / 3600 * 3600

        // 留出一小时余量，避免刚跨点但还有分钟未落盘时把小时汇总成半截。
        let rollupUpperBound = currentHour - 3600
        let rollupLowerBound = minuteCutoff + 3600

        if rollupUpperBound > rollupLowerBound {
            for (table, dimension) in [
                ("iface_bucket", "iface_id"),
                ("app_bucket", "app_id"),
                ("host_bucket", "host_id")
            ] {
                try db.execute(
                    """
                    INSERT INTO \(table)(ts, resolution, \(dimension), bytes_in, bytes_out)
                    SELECT (ts / 3600) * 3600, 3600, \(dimension), SUM(bytes_in), SUM(bytes_out)
                    FROM \(table)
                    WHERE resolution = 60
                      AND (ts / 3600) * 3600 >= \(rollupLowerBound)
                      AND (ts / 3600) * 3600 <  \(rollupUpperBound)
                    GROUP BY (ts / 3600) * 3600, \(dimension)
                    ON CONFLICT(ts, resolution, \(dimension)) DO UPDATE SET
                        bytes_in  = excluded.bytes_in,
                        bytes_out = excluded.bytes_out
                    """
                )
            }
        }

        try db.execute("DELETE FROM iface_bucket WHERE resolution = 60 AND ts < \(minuteCutoff)")
        try db.execute("DELETE FROM app_bucket WHERE resolution = 60 AND ts < \(minuteCutoff)")
        try db.execute("DELETE FROM host_bucket WHERE resolution = 60 AND ts < \(minuteCutoff)")
        try db.execute("DELETE FROM iface_bucket WHERE resolution = 3600 AND ts < \(hourCutoff)")
        try db.execute("DELETE FROM app_bucket WHERE resolution = 3600 AND ts < \(hourCutoff)")
        try db.execute("DELETE FROM host_bucket WHERE resolution = 3600 AND ts < \(hourCutoff)")
    }

    // MARK: 手动清理

    /// 历史数据概览：时间范围、桶记录数与数据库文件占用。
    func historyStats() throws -> HistoryStats {
        let rows = try db.scalarInt64(
            """
            SELECT (SELECT COUNT(*) FROM iface_bucket)
                 + (SELECT COUNT(*) FROM app_bucket)
                 + (SELECT COUNT(*) FROM host_bucket)
            """
        )

        var earliest: Date?
        var latest: Date?
        let statement = try db.prepare(
            """
            SELECT MIN(ts), MAX(ts) FROM (
                SELECT ts FROM iface_bucket
                UNION ALL SELECT ts FROM app_bucket
                UNION ALL SELECT ts FROM host_bucket
            )
            """
        )
        if try statement.step() {
            if !statement.isNull(0) {
                earliest = Date(timeIntervalSince1970: TimeInterval(statement.int64(0)))
            }
            if !statement.isNull(1) {
                latest = Date(timeIntervalSince1970: TimeInterval(statement.int64(1)))
            }
        }

        return HistoryStats(
            earliest: earliest,
            latest: latest,
            bucketRows: rows,
            databaseBytes: databaseSize()
        )
    }

    /// 清理历史数据并回收磁盘空间。
    ///
    /// - `keepingDays == nil`：清空全部桶与维度表。
    /// - `keepingDays > 0`：保留最近 N 个自然日（含今天），删除更早的桶以及不再被引用的维度行。
    func clearHistory(
        keepingDays: Int?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) throws {
        if let keepingDays, keepingDays > 0 {
            let todayStart = calendar.startOfDay(for: now)
            let cutoff = calendar.date(byAdding: .day, value: -(keepingDays - 1), to: todayStart) ?? todayStart
            let cutoffEpoch = Int64(cutoff.timeIntervalSince1970)

            try db.transaction {
                try db.execute("DELETE FROM iface_bucket WHERE ts < \(cutoffEpoch)")
                try db.execute("DELETE FROM app_bucket WHERE ts < \(cutoffEpoch)")
                try db.execute("DELETE FROM host_bucket WHERE ts < \(cutoffEpoch)")
                try db.execute("DELETE FROM iface WHERE id NOT IN (SELECT iface_id FROM iface_bucket)")
                try db.execute("DELETE FROM app WHERE id NOT IN (SELECT app_id FROM app_bucket)")
                try db.execute("DELETE FROM host WHERE id NOT IN (SELECT host_id FROM host_bucket)")
            }
        } else {
            try db.transaction {
                try db.execute("DELETE FROM iface_bucket")
                try db.execute("DELETE FROM app_bucket")
                try db.execute("DELETE FROM host_bucket")
                try db.execute("DELETE FROM iface")
                try db.execute("DELETE FROM app")
                try db.execute("DELETE FROM host")
            }
        }

        // 维度行被删除后 id 缓存失效，必须清空，否则后续写入会引用不存在的行。
        ifaceIDs.removeAll()
        appIDs.removeAll()
        hostIDs.removeAll()

        // 删除只释放页不缩小文件，VACUUM + 截断 WAL 才能真正回收磁盘。
        try db.execute("VACUUM;")
        try db.execute("PRAGMA wal_checkpoint(TRUNCATE);")
    }

    private func databaseSize() -> Int64 {
        guard filePath != ":memory:" else { return 0 }
        let manager = FileManager.default
        var total: Int64 = 0
        for suffix in ["", "-wal", "-shm"] {
            if let attributes = try? manager.attributesOfItem(atPath: filePath + suffix),
               let size = attributes[.size] as? NSNumber {
                total += size.int64Value
            }
        }
        return total
    }
}
