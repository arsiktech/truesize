import Foundation
import SQLite3

/// Scan history in SQLite: one row per scan, plus sizes of every node at or
/// above `trackThreshold` so the next scan can show what changed.
public final class ScanStore: @unchecked Sendable {
    public struct ScanRecord: Sendable, Identifiable, Hashable {
        public var id: Int64
        public var date: Date
        public var root: String
        public var seconds: Double
        public var files: Int64
        public var volumeUsed: Int64
        public var free: Int64
        public var attributed: Int64
        /// Whether the scan ran with Full Disk Access. Scans with different
        /// access see different folders, so they are not compared directly.
        public var fullDiskAccess: Bool
    }

    public static let trackThreshold: Int64 = 10_000_000
    private var db: OpaquePointer?
    private let lock = NSLock()
    public let url: URL

    public init(url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw NSError(domain: "ScanStore", code: 1) }
        try exec("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE IF NOT EXISTS scans(id INTEGER PRIMARY KEY, date REAL, root TEXT, seconds REAL, files INTEGER,
                volume_used INTEGER, free INTEGER, attributed INTEGER);
            CREATE TABLE IF NOT EXISTS nodes(scan_id INTEGER, path TEXT, disk INTEGER, reclaim INTEGER, PRIMARY KEY(scan_id, path)) WITHOUT ROWID;
            """)
        // migration: access level per scan (older rows count as unknown = -1)
        try? exec("ALTER TABLE scans ADD COLUMN fda INTEGER DEFAULT -1")
    }

    public static func defaultStore() throws -> ScanStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return try ScanStore(url: base.appendingPathComponent("Truesize/scans.sqlite"))
    }

    deinit { sqlite3_close(db) }

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "sqlite error"
            sqlite3_free(err)
            throw NSError(domain: "ScanStore", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Saves the scan and returns its id.
    @discardableResult
    public func save(_ t: ScanTree, volume: VolumeInfo?, fullDiskAccess: Bool = false) throws -> Int64 {
        lock.lock(); defer { lock.unlock() }
        try exec("BEGIN")
        var st: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT INTO scans(date, root, seconds, files, volume_used, free, attributed, fda) VALUES (?,?,?,?,?,?,?,?)", -1, &st, nil)
        sqlite3_bind_double(st, 1, t.scannedAt.timeIntervalSince1970)
        sqlite3_bind_text(st, 2, t.rootPath, -1, Self.transient)
        sqlite3_bind_double(st, 3, t.duration)
        sqlite3_bind_int64(st, 4, t.totalFiles)
        sqlite3_bind_int64(st, 5, volume?.volumeUsed ?? 0)
        sqlite3_bind_int64(st, 6, volume?.free ?? 0)
        sqlite3_bind_int64(st, 7, t.reclaim[0])
        sqlite3_bind_int64(st, 8, fullDiskAccess ? 1 : 0)
        sqlite3_step(st); sqlite3_finalize(st)
        let id = sqlite3_last_insert_rowid(db)
        sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO nodes(scan_id, path, disk, reclaim) VALUES (?,?,?,?)", -1, &st, nil)
        // walk only through nodes above the threshold: children of small nodes are smaller still
        var stack: [(NodeIndex, String)] = [(0, "")]
        while let (n, p) = stack.popLast() {
            let k = Int(n)
            if t.flags[k].contains(.unaccounted) { continue }
            sqlite3_bind_int64(st, 1, id)
            sqlite3_bind_text(st, 2, p, -1, Self.transient)
            sqlite3_bind_int64(st, 3, t.disk[k])
            sqlite3_bind_int64(st, 4, t.reclaim[k])
            sqlite3_step(st); sqlite3_reset(st)
            for c in t.children[k] where t.disk[Int(c)] >= Self.trackThreshold && !t.flags[Int(c)].contains(.aggregate) {
                stack.append((c, p + "/" + t.name[Int(c)]))
            }
        }
        sqlite3_finalize(st)
        try exec("COMMIT")
        return id
    }

    public func scans(root: String? = nil) -> [ScanRecord] {
        lock.lock(); defer { lock.unlock() }
        var st: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT id, date, root, seconds, files, volume_used, free, attributed, fda FROM scans ORDER BY date DESC", -1, &st, nil)
        var out: [ScanRecord] = []
        while sqlite3_step(st) == SQLITE_ROW {
            let r = ScanRecord(id: sqlite3_column_int64(st, 0), date: Date(timeIntervalSince1970: sqlite3_column_double(st, 1)),
                               root: String(cString: sqlite3_column_text(st, 2)), seconds: sqlite3_column_double(st, 3),
                               files: sqlite3_column_int64(st, 4), volumeUsed: sqlite3_column_int64(st, 5),
                               free: sqlite3_column_int64(st, 6), attributed: sqlite3_column_int64(st, 7),
                               fullDiskAccess: sqlite3_column_int64(st, 8) == 1)
            if root == nil || r.root == root { out.append(r) }
        }
        sqlite3_finalize(st)
        return out
    }

    /// Node sizes of one scan, keyed by root-relative path ("" is the root).
    public func sizes(scanID: Int64) -> [String: Int64] {
        lock.lock(); defer { lock.unlock() }
        var st: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT path, disk FROM nodes WHERE scan_id = ?", -1, &st, nil)
        sqlite3_bind_int64(st, 1, scanID)
        var out: [String: Int64] = [:]
        while sqlite3_step(st) == SQLITE_ROW { out[String(cString: sqlite3_column_text(st, 0))] = sqlite3_column_int64(st, 1) }
        sqlite3_finalize(st)
        return out
    }
}

/// Per-node size change against an earlier scan.
public struct ChangeSet: Sendable {
    public let baseline: ScanStore.ScanRecord
    /// nil = unknown (the node was below the tracking threshold then, or is new and small).
    public let delta: [Int64?]

    public init(tree t: ScanTree, baseline: ScanStore.ScanRecord, sizes: [String: Int64]) {
        self.baseline = baseline
        var d = [Int64?](repeating: nil, count: t.count)
        // Only nodes at or above the tracking threshold were saved, so only those can be compared.
        var stack: [(NodeIndex, String, Bool)] = [(0, "", true)]
        while let (n, p, parentKnown) = stack.popLast() {
            let k = Int(n)
            if let old = sizes[p] { d[k] = t.disk[k] - old }
            else if parentKnown && k > 0 { d[k] = t.disk[k] }  // new, or under 10 MB at the baseline
            let known = sizes[p] != nil
            for c in t.children[k] where t.disk[Int(c)] >= ScanStore.trackThreshold && !t.flags[Int(c)].contains(.aggregate) {
                stack.append((c, p + "/" + t.name[Int(c)], known))
            }
        }
        delta = d
    }
}
