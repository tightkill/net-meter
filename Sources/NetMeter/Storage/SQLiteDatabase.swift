import Foundation
import SQLite3

/// `sqlite3_bind_text` 要求的内存语义：SQLite 自己拷贝一份字符串。
private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum SQLiteError: Error, CustomStringConvertible {
    case open(code: Int32, message: String)
    case statement(code: Int32, sql: String, message: String)

    var description: String {
        switch self {
        case let .open(code, message):
            return "打开数据库失败（\(code)）：\(message)"
        case let .statement(code, sql, message):
            return "SQL 执行失败（\(code)）：\(message)\n\(sql)"
        }
    }
}

/// 对 `libsqlite3` 的最小封装。
///
/// 不引入第三方依赖：项目只需要 open / exec / prepare / transaction 这几个能力，
/// 一层两百行的封装比拉一个 ORM 更可控，也让 `swift build` 不需要联网解析依赖。
final class SQLiteDatabase {

    private var handle: OpaquePointer?

    init(path: String) throws {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let code = sqlite3_open_v2(path, &db, flags, nil)

        guard code == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "未知错误"
            sqlite3_close(db)
            throw SQLiteError.open(code: code, message: message)
        }

        handle = db
        sqlite3_busy_timeout(db, 2_000)

        // WAL 让读写不互相阻塞；内存库会返回 "memory"，不影响。
        try execute("PRAGMA journal_mode = WAL;")
        try execute("PRAGMA synchronous = NORMAL;")
    }

    deinit {
        sqlite3_close(handle)
    }

    var errorMessage: String {
        guard let handle else { return "数据库已关闭" }
        return String(cString: sqlite3_errmsg(handle))
    }

    func execute(_ sql: String) throws {
        guard let handle else {
            throw SQLiteError.statement(code: SQLITE_MISUSE, sql: sql, message: "数据库已关闭")
        }

        var errorPointer: UnsafeMutablePointer<CChar>?
        let code = sqlite3_exec(handle, sql, nil, nil, &errorPointer)
        defer { sqlite3_free(errorPointer) }

        guard code == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? errorMessage
            throw SQLiteError.statement(code: code, sql: sql, message: message)
        }
    }

    func prepare(_ sql: String) throws -> SQLiteStatement {
        try SQLiteStatement(database: self, sql: sql)
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE;")
        do {
            let value = try body()
            try execute("COMMIT;")
            return value
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    func scalarInt64(_ sql: String, _ bind: (SQLiteStatement) throws -> Void = { _ in }) throws -> Int64 {
        let statement = try prepare(sql)
        try bind(statement)
        guard try statement.step() else { return 0 }
        return statement.int64(0)
    }

    func close() {
        sqlite3_close(handle)
        handle = nil
    }
}

/// 预编译语句。生命周期内由 `deinit` 负责 finalize。
final class SQLiteStatement {

    private let handle: OpaquePointer
    private let database: SQLiteDatabase
    private let sql: String

    init(database: SQLiteDatabase, sql: String) throws {
        guard let raw = database.rawHandle else {
            throw SQLiteError.statement(code: SQLITE_MISUSE, sql: sql, message: "数据库已关闭")
        }

        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(raw, sql, -1, &statement, nil)

        guard code == SQLITE_OK, let statement else {
            throw SQLiteError.statement(
                code: code,
                sql: sql,
                message: String(cString: sqlite3_errmsg(raw))
            )
        }

        self.handle = statement
        self.database = database
        self.sql = sql
    }

    deinit {
        sqlite3_finalize(handle)
    }

    func bind(_ index: Int32, _ value: Int64) throws {
        guard sqlite3_bind_int64(handle, index, value) == SQLITE_OK else {
            throw failure()
        }
    }

    func bind(_ index: Int32, _ value: UInt64) throws {
        try bind(index, Int64(clamping: value))
    }

    func bind(_ index: Int32, _ value: String) throws {
        guard sqlite3_bind_text(handle, index, value, -1, sqliteTransient) == SQLITE_OK else {
            throw failure()
        }
    }

    func bindNull(_ index: Int32) throws {
        guard sqlite3_bind_null(handle, index) == SQLITE_OK else {
            throw failure()
        }
    }

    /// 返回 true 表示有一行结果，false 表示执行完毕。
    @discardableResult
    func step() throws -> Bool {
        let code = sqlite3_step(handle)
        switch code {
        case SQLITE_ROW:
            return true
        case SQLITE_DONE:
            return false
        default:
            throw failure(code: code)
        }
    }

    func reset() {
        sqlite3_reset(handle)
        sqlite3_clear_bindings(handle)
    }

    func int64(_ index: Int32) -> Int64 {
        sqlite3_column_int64(handle, index)
    }

    func isNull(_ index: Int32) -> Bool {
        sqlite3_column_type(handle, index) == SQLITE_NULL
    }

    func string(_ index: Int32) -> String? {
        guard let pointer = sqlite3_column_text(handle, index) else { return nil }
        return String(cString: pointer)
    }

    private func failure(code: Int32 = SQLITE_ERROR) -> SQLiteError {
        SQLiteError.statement(code: code, sql: sql, message: database.errorMessage)
    }
}

extension SQLiteDatabase {
    var rawHandle: OpaquePointer? { handle }
}
