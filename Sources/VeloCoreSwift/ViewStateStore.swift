import Foundation
import os
import SQLite3

public enum VeloLayoutMode: String, Sendable, Codable, CaseIterable {
    case outline = "outline"
    case miller = "miller"
    case dualPane = "dual_pane"
    case grid = "grid"

    public var displayName: String {
        switch self {
        case .outline: return "Outline"
        case .miller: return "Miller"
        case .dualPane: return "Dual-Pane"
        case .grid: return "Grid"
        }
    }
}

public enum VeloSortColumn: String, Sendable, Codable, CaseIterable {
    case name = "name"
    case git = "git"
    case size = "size"
    case modified = "modified"
    case lastUsed = "last_used"
    case kind = "kind"
    case permissions = "permissions"
    case owner = "owner"
    case tags = "tags"
    case ext = "ext"

    public var title: String {
        switch self {
        case .name: return "Name"
        case .git: return "Git"
        case .size: return "Size"
        case .modified: return "Modified"
        case .lastUsed: return "Last Used"
        case .kind: return "Kind"
        case .permissions: return "Permissions"
        case .owner: return "Owner"
        case .tags: return "Tags"
        case .ext: return "Extension"
        }
    }

    public static let defaultVisibleColumns: [VeloSortColumn] = [
        .name, .git, .size, .modified, .kind
    ]
}

public struct DirectoryViewState: Sendable, Codable, Equatable {
    public var directoryPath: String
    public var sortColumn: VeloSortColumn
    public var sortAscending: Bool
    public var visibleColumns: [VeloSortColumn]
    public var layoutMode: VeloLayoutMode
    public var updatedAt: Int64

    public init(
        directoryPath: String,
        sortColumn: VeloSortColumn = .name,
        sortAscending: Bool = true,
        visibleColumns: [VeloSortColumn] = VeloSortColumn.defaultVisibleColumns,
        layoutMode: VeloLayoutMode = .outline,
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970)
    ) {
        self.directoryPath = directoryPath
        self.sortColumn = sortColumn
        self.sortAscending = sortAscending
        self.visibleColumns = visibleColumns
        self.layoutMode = layoutMode
        self.updatedAt = updatedAt
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private struct SqliteHandleBox: @unchecked Sendable {
    var db: OpaquePointer?
}

/// Stores per-directory view state in SQLite (`~/Library/Application Support/VeloFS/view_state.sqlite`).
/// Never reads or writes `.DS_Store` files.
public final class ViewStateStore: @unchecked Sendable {
    public static let shared: ViewStateStore = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = appSupport.appendingPathComponent("VeloFS", isDirectory: true)
        let dbURL = dir.appendingPathComponent("view_state.sqlite", isDirectory: false)
        return ViewStateStore(databaseURL: dbURL)
    }()

    private let dbLock: OSAllocatedUnfairLock<SqliteHandleBox>
    public let databaseURL: URL

    public init(databaseURL: URL) {
        self.databaseURL = databaseURL
        try? FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(databaseURL.path, &db, flags, nil) == SQLITE_OK, let handle = db {
            sqlite3_busy_timeout(handle, 2000)
            let schemaSQL = """
            PRAGMA journal_mode = WAL;
            CREATE TABLE IF NOT EXISTS directory_view_state (
                dir_path TEXT PRIMARY KEY NOT NULL,
                sort_column TEXT NOT NULL,
                sort_ascending INTEGER NOT NULL,
                visible_columns TEXT NOT NULL,
                layout_mode TEXT NOT NULL,
                updated_at INTEGER NOT NULL
            );
            """
            sqlite3_exec(handle, schemaSQL, nil, nil, nil)
            self.dbLock = OSAllocatedUnfairLock(initialState: SqliteHandleBox(db: handle))
        } else {
            if let db { sqlite3_close(db) }
            self.dbLock = OSAllocatedUnfairLock(initialState: SqliteHandleBox(db: nil))
        }
    }

    deinit {
        let box = dbLock.withLock { current -> SqliteHandleBox in
            let p = current
            current = SqliteHandleBox(db: nil)
            return p
        }
        if let ptr = box.db {
            sqlite3_close(ptr)
        }
    }

    public func state(for directoryPath: String) -> DirectoryViewState? {
        let normalized = normalizePath(directoryPath)
        return dbLock.withLock { box in
            guard let db = box.db else { return nil }
            let sql = """
            SELECT sort_column, sort_ascending, visible_columns, layout_mode, updated_at
            FROM directory_view_state
            WHERE dir_path = ?1
            LIMIT 1;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                return nil
            }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, normalized, -1, sqliteTransient)
            guard sqlite3_step(stmt) == SQLITE_ROW else {
                return nil
            }

            let sortColStr = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "name"
            let asc = sqlite3_column_int(stmt, 1) != 0
            let colsStr = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            let layoutStr = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? "outline"
            let updatedAt = sqlite3_column_int64(stmt, 4)

            let cols = colsStr
                .split(separator: ",")
                .compactMap { VeloSortColumn(rawValue: String($0)) }

            return DirectoryViewState(
                directoryPath: normalized,
                sortColumn: VeloSortColumn(rawValue: sortColStr) ?? .name,
                sortAscending: asc,
                visibleColumns: cols.isEmpty ? VeloSortColumn.defaultVisibleColumns : cols,
                layoutMode: VeloLayoutMode(rawValue: layoutStr) ?? .outline,
                updatedAt: updatedAt
            )
        }
    }

    public func save(_ state: DirectoryViewState) {
        let normalized = normalizePath(state.directoryPath)
        let colsEncoded = state.visibleColumns.map(\.rawValue).joined(separator: ",")
        let now = Int64(Date().timeIntervalSince1970)

        dbLock.withLock { box in
            guard let db = box.db else { return }
            let sql = """
            INSERT INTO directory_view_state (dir_path, sort_column, sort_ascending, visible_columns, layout_mode, updated_at)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6)
            ON CONFLICT(dir_path) DO UPDATE SET
                sort_column = excluded.sort_column,
                sort_ascending = excluded.sort_ascending,
                visible_columns = excluded.visible_columns,
                layout_mode = excluded.layout_mode,
                updated_at = excluded.updated_at;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                return
            }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, normalized, -1, sqliteTransient)
            sqlite3_bind_text(stmt, 2, state.sortColumn.rawValue, -1, sqliteTransient)
            sqlite3_bind_int(stmt, 3, state.sortAscending ? 1 : 0)
            sqlite3_bind_text(stmt, 4, colsEncoded, -1, sqliteTransient)
            sqlite3_bind_text(stmt, 5, state.layoutMode.rawValue, -1, sqliteTransient)
            sqlite3_bind_int64(stmt, 6, now)
            sqlite3_step(stmt)
        }
    }

    public func deleteState(for directoryPath: String) {
        let normalized = normalizePath(directoryPath)
        dbLock.withLock { box in
            guard let db = box.db else { return }
            let sql = "DELETE FROM directory_view_state WHERE dir_path = ?1;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                return
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, normalized, -1, sqliteTransient)
            sqlite3_step(stmt)
        }
    }

    private func normalizePath(_ path: String) -> String {
        if path == "/" { return "/" }
        var p = path
        while p.count > 1 && p.hasSuffix("/") {
            p.removeLast()
        }
        return p
    }
}
