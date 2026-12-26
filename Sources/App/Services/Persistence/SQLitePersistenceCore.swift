import Foundation
import SQLite3

/// The SQLite-backed `PersistenceCore`: the real generic store that domain
/// repositories persist against, the production counterpart to
/// `InMemoryPersistenceCore`. Everything lives in one table of opaque
/// `PersistedRecord`s — a `payload` blob identified by `(kind, id)` and scoped by
/// `ownerID`/`itemID` — so the store knows nothing clinical. The *domain adapter*
/// above it decides what a `kind` means and how to encode/decode `payload`
/// (including any at-rest field encryption); the core just moves bytes.
///
/// The file lives inside the chosen data folder so it backs up with everything
/// else and never leaves the Mac, and is built on the OS's own `SQLite3` (a
/// system library, no third-party dependency).
///
/// Not internally synchronised: like `InMemoryPersistenceCore`, callers serialise
/// access (the app's core becomes actor-isolated in Arch v2 (5)). `FULLMUTEX`
/// keeps concurrent handle use from corrupting the file, but ordering is the
/// caller's job.
final class SQLitePersistenceCore: PersistenceCore {
    private var db: OpaquePointer?
    /// The database file, retained so a pre-migration snapshot can be written
    /// beside it before a schema upgrade transforms the data.
    private let url: URL
    private let migrations: [SchemaMigrator.Migration]
    /// The database is only read: every write fails, and the schema stays as it is.
    private let readOnly: Bool

    // SQLite needs to know whether a bound value outlives the call; TRANSIENT
    // tells it to copy, which is always safe here.
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Non-throwing convenience kept for existing callers and tests: `nil` on any
    /// failure. Use `init(opening:)` to learn *why* the database couldn't open.
    convenience init?(url: URL) {
        do {
            try self.init(opening: url)
        } catch {
            return nil
        }
    }

    /// Opens (creating and migrating if needed) the database at `url`, or throws a
    /// `DatabaseOpenFailure` saying why it couldn't: a newer schema, a refused or
    /// failed migration, a corrupt file, or a locked/full/unreadable one.
    ///
    /// `migrations` is the schema history to apply; it is only ever anything but
    /// the shipped list in tests, which need a step that fails.
    ///
    /// `readOnly` is for a data folder a newer version wrote: an existing database
    /// is opened for reading, and nothing is created, upgraded or written.
    init(
        opening url: URL, migrations: [SchemaMigrator.Migration] = SchemaMigrator.migrations, readOnly: Bool = false
    ) throws {
        self.url = url
        self.migrations = migrations
        self.readOnly = readOnly
        if readOnly, !FileManager.default.fileExists(atPath: url.path) { throw Self.newerFolderFailure }
        do {
            try SecureFS.createDirectory(at: url.deletingLastPathComponent())
        } catch {
            throw DatabaseOpenFailure(kind: .cannotOpen, reason: "The data folder couldn't be created.")
        }
        var handle: OpaquePointer?
        let create = readOnly ? 0 : SQLITE_OPEN_CREATE
        let openCode = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | create | SQLITE_OPEN_FULLMUTEX, nil)
        guard openCode == SQLITE_OK else {
            // SQLite may hand back a handle even when the open fails; it must
            // still be closed.
            if let handle { sqlite3_close(handle) }
            throw DatabaseOpenFailure(sqliteCode: openCode)
        }
        db = handle
        sqlite3_busy_timeout(handle, 5000)
        // The journal and WAL files take the database file's mode, so narrow it
        // (and any left from an earlier run) before the first write.
        for suffix in ["", "-wal", "-shm", "-journal"] {
            try? SecureFS.tightenFile(at: URL(fileURLWithPath: url.path + suffix))
        }
        // PHI hygiene: zero freed pages so payload bytes from a removed or
        // replaced record can't survive in the file's free space. The bytes are
        // adapter-sealed when encryption is on, but a defence in depth for the
        // plaintext (`.passthrough`) case costs nothing here.
        _ = exec("PRAGMA secure_delete = ON;")
        if readOnly { _ = exec("PRAGMA query_only = ON;") }
        if let failure = migrateSchema() {
            sqlite3_close(db)
            db = nil
            throw failure
        }
    }

    deinit { sqlite3_close(db) }

    /// The data folder was written by a newer version, and its database can't be
    /// used as it is.
    private static let newerFolderFailure = DatabaseOpenFailure(
        kind: .schemaNewerThanApp, reason: "The data folder was written by a newer version of Aletheia.")

    // MARK: - Schema

    /// The database's current schema version (`PRAGMA user_version`); 0 for a
    /// brand-new file or one written before migrations existed.
    var schemaVersion: Int { userVersion() }

    /// Bring the database up to `SchemaMigrator.latestVersion`, or refuse to open
    /// a file a newer build wrote. Returns nil on success, or the
    /// `DatabaseOpenFailure` that makes `init(opening:)` throw (and the legacy
    /// `init?(url:)` return nil). A newer database is left untouched.
    private func migrateSchema() -> DatabaseOpenFailure? {
        // A file that isn't a database (or is damaged) fails on this first read,
        // which is how corruption is told apart from an ordinary empty database.
        let read = readUserVersion()
        guard let current = read.version else {
            return failure(code: read.code, fallback: .cannotOpen)
        }
        switch SchemaMigrator.plan(current: current, migrations: migrations) {
        case .upToDate:
            return nil
        case .needsNewerApp(let dataVersion, let appVersion):
            // Written by a newer app; an older schema must not silently rewrite
            // it. The file-level `SchemaCompatibility` guard surfaces the
            // "please update" message; here we just decline to open.
            return DatabaseOpenFailure(
                kind: .schemaNewerThanApp,
                reason: "Database format v\(dataVersion); this version of Aletheia understands up to v\(appVersion).",
                dataVersion: dataVersion,
                appVersion: appVersion
            )
        case .migrate where readOnly:
            return Self.newerFolderFailure
        case .migrate(let steps, let target):
            // Never transform existing data without a recoverable pre-image.
            // For a database that already holds data (current > 0), snapshot it
            // first; if that snapshot can't be written, refuse to migrate and
            // leave the data untouched at its old version, rather than upgrade
            // with no way back (docs/DATA-SAFETY.md). A fresh/baseline database
            // (current 0) has nothing to protect, so no snapshot is taken.
            if let backupURL = MigrationBackup.snapshotURL(forDatabaseAt: url, fromVersion: current),
               let problem = takePreMigrationImage(to: backupURL) {
                return Self.migrationRefusedFailure(
                    problem: problem,
                    from: current,
                    to: target,
                    sqliteCode: sqlite3_extended_errcode(db)
                )
            }
            // One transaction: either the schema reaches `target` or nothing
            // changes. DDL is transactional in SQLite, and every step is
            // idempotent, so re-running after an interrupted upgrade is safe.
            guard exec("BEGIN;") else { return currentFailure(fallback: .migrationFailed) }
            for step in steps {
                guard exec(step.sql) else {
                    let failure = currentFailure(fallback: .migrationFailed)
                    _ = exec("ROLLBACK;")
                    return failure
                }
            }
            guard exec("PRAGMA user_version = \(target);") else {
                let failure = currentFailure(fallback: .migrationFailed)
                _ = exec("ROLLBACK;")
                return failure
            }
            guard exec("COMMIT;") else { return currentFailure(fallback: .migrationFailed) }
            return nil
        }
    }

    /// Builds the `.migrationRefused` failure for a pre-migration image problem.
    /// Database snapshot failures include the SQLite error code (when non-OK);
    /// file-copy failures include the file error detail and never attach an
    /// unrelated SQLite error code.
    static func migrationRefusedFailure(
        problem: PreImageFailure,
        from current: Int,
        to target: Int,
        sqliteCode rawCode: Int32
    ) -> DatabaseOpenFailure {
        let what: String
        let detail: String
        let sqliteCode: Int32?
        switch problem {
        case .database:
            what = "the database"
            sqliteCode = rawCode == SQLITE_OK ? nil : rawCode
            detail = sqliteCode.map { " (\(DatabaseOpenFailure.describe(sqliteCode: $0)))" } ?? ""
        case .files(let message):
            what = "the patient and session files"
            sqliteCode = nil
            detail = message.isEmpty ? "" : " (\(message))"
        }
        return DatabaseOpenFailure(
            kind: .migrationRefused,
            reason: "Couldn't write the safety copy of \(what) needed before upgrading the database from v\(current) to v\(target)\(detail).",
            sqliteCode: sqliteCode,
            dataVersion: current,
            appVersion: target
        )
    }

    /// The failure for whatever SQLite last reported on this connection. A code
    /// that maps to a specific kind (corrupt, locked/full, unreadable) keeps it;
    /// anything else takes `fallback`.
    private func currentFailure(fallback: DatabaseOpenFailure.Kind) -> DatabaseOpenFailure {
        failure(code: sqlite3_extended_errcode(db), fallback: fallback)
    }

    private func failure(code: Int32, fallback: DatabaseOpenFailure.Kind) -> DatabaseOpenFailure {
        let classified = DatabaseOpenFailure(sqliteCode: code)
        guard classified.kind == .unknown else { return classified }
        return DatabaseOpenFailure(kind: fallback, reason: classified.reason, sqliteCode: code)
    }

    /// Reads `PRAGMA user_version` (0 if it can't be read).
    private func userVersion() -> Int { readUserVersion().version ?? 0 }

    /// Reads `PRAGMA user_version`. `version` is nil when SQLite can't read the
    /// database at all (e.g. the file isn't a database, or is damaged), in which
    /// case `code` is the SQLite result code, captured before the statement is
    /// finalized.
    private func readUserVersion() -> (version: Int?, code: Int32) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK else {
            return (nil, sqlite3_extended_errcode(db))
        }
        defer { sqlite3_finalize(stmt) }
        if sqlite3_step(stmt) == SQLITE_ROW {
            return (Int(sqlite3_column_int(stmt, 0)), SQLITE_OK)
        }
        return (nil, sqlite3_extended_errcode(db))
    }

    /// Takes the pre-migration image: a consistent copy of the database
    /// (`VACUUM INTO`) plus a copy of the data folder's `patient.json` and
    /// `session.json` files, so a restore returns both to one point. Creates the
    /// `.backups/migrations/` directory (folding in any legacy `Backups/` first,
    /// best-effort) and never overwrites an existing pre-image. Returns nil on
    /// success; any failure aborts the migration, and a half-written image is
    /// removed so every listed pre-image is complete.
    func takePreMigrationImage(to destination: URL) -> PreImageFailure? {
        // Best-effort: a legacy-folder problem must never block (or fake) a pre-image.
        let dataRoot = url.deletingLastPathComponent()
        BackupLayout.adoptLegacy(dataRoot: dataRoot)
        try? SecureFS.createDirectory(at: destination.deletingLastPathComponent())
        guard !FileManager.default.fileExists(atPath: destination.path) else { return .database }
        guard snapshot(to: destination) else { return .database }
        // The small structured JSON a migration could also rewrite goes into the
        // same pre-image, so a restore returns database and files to one point.
        do {
            try MigrationBackup.copyStructuredJSON(
                fromDataRoot: dataRoot, to: MigrationBackup.filesBundleURL(forSnapshot: destination))
        } catch {
            // Never leave a pre-image that is only half there.
            try? FileManager.default.removeItem(at: destination)
            return .files(error.localizedDescription)
        }
        return nil
    }

    enum PreImageFailure: Equatable {
        case database
        case files(String)
    }

    // MARK: - PersistenceCore

    func record(kind: String, id: String) -> PersistedRecord? {
        (try? readRecord(kind: kind, id: id)) ?? nil
    }

    func readRecord(kind: String, id: String) throws -> PersistedRecord? {
        let sql = "SELECT kind, id, owner_id, item_id, payload, created_at, updated_at FROM records WHERE kind = ? AND id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw currentFailure(fallback: .unknown) }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, kind)
        bindText(stmt, 2, id)
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return row(stmt)
        case SQLITE_DONE: return nil
        default: throw currentFailure(fallback: .unknown)
        }
    }

    func records(kind: String, itemID: UUID) -> [PersistedRecord] {
        query(Self.recordsOfItem, kind: kind, scope: itemID.uuidString).rows
    }

    func readRecords(kind: String, itemID: UUID) throws -> [PersistedRecord] {
        let result = query(Self.recordsOfItem, kind: kind, scope: itemID.uuidString)
        if let failure = result.failure { throw failure }
        return result.rows
    }

    private static let recordsOfItem =
        "SELECT kind, id, owner_id, item_id, payload, created_at, updated_at FROM records WHERE kind = ? AND item_id = ? ORDER BY created_at ASC;"

    func records(kind: String, ownerID: UUID) -> [PersistedRecord] {
        query("SELECT kind, id, owner_id, item_id, payload, created_at, updated_at FROM records WHERE kind = ? AND owner_id = ? ORDER BY created_at ASC;",
              kind: kind, scope: ownerID.uuidString).rows
    }

    func allRecords(kind: String) -> [PersistedRecord] {
        let sql = "SELECT kind, id, owner_id, item_id, payload, created_at, updated_at FROM records WHERE kind = ? ORDER BY created_at ASC;"
        var result: [PersistedRecord] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, kind)
        while sqlite3_step(stmt) == SQLITE_ROW {
            result.append(row(stmt))
        }
        return result
    }

    /// Every record of every kind, or an error when SQLite stopped before the end.
    /// The reads above return what they got; a pass that converts the database, or
    /// decides whether its key can go, has to know it saw everything.
    func readEveryRecord() throws -> [PersistedRecord] {
        let sql = "SELECT kind, id, owner_id, item_id, payload, created_at, updated_at FROM records ORDER BY created_at ASC;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw currentFailure(fallback: .unknown) }
        defer { sqlite3_finalize(stmt) }
        var result: [PersistedRecord] = []
        var code = sqlite3_step(stmt)
        while code == SQLITE_ROW {
            result.append(row(stmt))
            code = sqlite3_step(stmt)
        }
        guard code == SQLITE_DONE else { throw currentFailure(fallback: .unknown) }
        return result
    }

    @discardableResult
    func put(_ record: PersistedRecord) -> Bool {
        // INSERT OR REPLACE swaps the whole row by (kind, id), matching the
        // in-memory core's "replace by identity" semantics; the caller's
        // created_at/updated_at are stored verbatim.
        let sql = "INSERT OR REPLACE INTO records (kind, id, owner_id, item_id, payload, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, record.kind)
        bindText(stmt, 2, record.id)
        bindOptionalText(stmt, 3, record.ownerID?.uuidString)
        bindOptionalText(stmt, 4, record.itemID?.uuidString)
        bindBlob(stmt, 5, record.payload)
        sqlite3_bind_double(stmt, 6, record.createdAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 7, record.updatedAt.timeIntervalSince1970)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    @discardableResult
    func remove(kind: String, id: String) -> Bool {
        let sql = "DELETE FROM records WHERE kind = ? AND id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, kind)
        bindText(stmt, 2, id)
        // DELETE of an absent row still reports DONE, so "already gone" is a
        // success — the same contract the in-memory core honours.
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    @discardableResult
    func removeAll(ownerID: UUID) -> Bool {
        let sql = "DELETE FROM records WHERE owner_id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, ownerID.uuidString)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    @discardableResult
    func removeAll(itemID: UUID) -> Bool {
        let sql = "DELETE FROM records WHERE item_id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, itemID.uuidString)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    /// Removes every record owned by `ownerID` or hanging off one of `itemIDs`
    /// and stores `marker`, all or nothing: on any failure (returns false) every
    /// record is still there and there is no marker.
    func removeAll(ownerID: UUID, itemIDs: [UUID], recording marker: PersistedRecord) -> Bool {
        guard exec("BEGIN IMMEDIATE;") else { return false }
        let removed = removeAll(ownerID: ownerID) && itemIDs.allSatisfy { removeAll(itemID: $0) } && put(marker)
        if removed, exec("COMMIT;") { return true }
        _ = exec("ROLLBACK;")
        return false
    }

    /// Whether the record `(kind, id)` is stored; nil when the database couldn't
    /// say, which `record(kind:id:)` can't tell from "no".
    func contains(kind: String, id: String) -> Bool? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM records WHERE kind = ? AND id = ?;", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, kind)
        bindText(stmt, 2, id)
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: return nil
        }
    }

    // MARK: - Snapshot

    /// Writes a consistent, compact copy of the store to `destination` using
    /// SQLite's `VACUUM INTO` — safe to call while open, and never a half-written
    /// file. `destination` must not already exist and its parent must. Returns
    /// false on any SQLite error.
    @discardableResult
    func snapshot(to destination: URL) -> Bool {
        // VACUUM INTO takes a string literal, not a bound parameter; escape any
        // single quotes so the path stays a safe single-quoted literal.
        let escaped = destination.path.replacingOccurrences(of: "'", with: "''")
        return exec("VACUUM INTO '\(escaped)';")
    }

    /// Whether any record in the database copy at `url` has a payload that `matches`.
    /// The copy is opened for reading only, whatever its schema version, and isn't
    /// changed. An empty payload holds nothing and is passed over. Throws a
    /// `DatabaseOpenFailure` when the copy can't be read to the end.
    static func anyPayload(inCopyAt url: URL, where matches: (Data) -> Bool) throws -> Bool {
        var handle: OpaquePointer?
        let openCode = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        defer { if let handle { sqlite3_close(handle) } }
        guard openCode == SQLITE_OK else { throw DatabaseOpenFailure(sqliteCode: openCode) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT payload FROM records;", -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseOpenFailure(sqliteCode: sqlite3_extended_errcode(handle))
        }
        defer { sqlite3_finalize(stmt) }
        var code = sqlite3_step(stmt)
        while code == SQLITE_ROW {
            if let bytes = sqlite3_column_blob(stmt, 0),
               matches(Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))) { return true }
            code = sqlite3_step(stmt)
        }
        guard code == SQLITE_DONE else { throw DatabaseOpenFailure(sqliteCode: sqlite3_extended_errcode(handle)) }
        return false
    }

    // MARK: - Row / query helpers

    /// The rows `sql` finds, and why it stopped early if it did.
    private func query(
        _ sql: String, kind: String, scope: String
    ) -> (rows: [PersistedRecord], failure: DatabaseOpenFailure?) {
        var rows: [PersistedRecord] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            return ([], currentFailure(fallback: .unknown))
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, kind)
        bindText(stmt, 2, scope)
        var code = sqlite3_step(stmt)
        while code == SQLITE_ROW {
            rows.append(row(stmt))
            code = sqlite3_step(stmt)
        }
        return (rows, code == SQLITE_DONE ? nil : currentFailure(fallback: .unknown))
    }

    /// Builds a `PersistedRecord` from the 7-column projection used by every read.
    private func row(_ stmt: OpaquePointer?) -> PersistedRecord {
        PersistedRecord(
            id: columnText(stmt, 1),
            kind: columnText(stmt, 0),
            ownerID: columnUUID(stmt, 2),
            itemID: columnUUID(stmt, 3),
            payload: columnBlob(stmt, 4),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5)),
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6))
        )
    }

    // MARK: - SQLite helpers

    @discardableResult
    private func exec(_ sql: String) -> Bool {
        sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, Self.transient)
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value { bindText(stmt, index, value) } else { sqlite3_bind_null(stmt, index) }
    }

    private func bindBlob(_ stmt: OpaquePointer?, _ index: Int32, _ data: Data) {
        // An empty Data has no stable base address, and a NULL blob pointer would
        // bind SQL NULL — which the NOT NULL payload column rejects. Bind an
        // explicit zero-length BLOB so an empty payload stays a value, not NULL.
        if data.isEmpty {
            sqlite3_bind_zeroblob(stmt, index, 0)
        } else {
            _ = data.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(raw.count), Self.transient)
            }
        }
    }

    private func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String {
        guard let cString = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cString)
    }

    private func columnUUID(_ stmt: OpaquePointer?, _ index: Int32) -> UUID? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return UUID(uuidString: columnText(stmt, index))
    }

    private func columnBlob(_ stmt: OpaquePointer?, _ index: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(stmt, index) else { return Data() }
        let count = Int(sqlite3_column_bytes(stmt, index))
        return Data(bytes: bytes, count: count)
    }

    // MARK: - Audit ledger (Migration v2)

    struct AuditRow: Equatable {
        let seq: Int64
        let at: String
        let actor: String
        let action: String
        let subjectID: String?
        let detail: String?
        let appVersion: String
        let prevMac: Data?
        let mac: Data?
    }

    /// An audit row to append; `seq`, `prev_mac` and `mac` are assigned on insert.
    struct NewAuditRow: Equatable {
        let at: String
        let actor: String
        let action: String
        let subjectID: String?
        let detail: String?
        let appVersion: String
    }

    /// Appends `rows` in order, chaining each to the row before it. Reading the
    /// current tail and inserting happen inside one `BEGIN IMMEDIATE`
    /// transaction, so a second connection (or another `AuditLog` on the same
    /// file) can't read the same tail and fork the chain, and a failure part-way
    /// leaves none of `rows` written. `mac` computes a row's tag from the
    /// previous row's tag (nil means "record without a tag").
    func appendAuditEvents(
        _ rows: [NewAuditRow],
        mac: (_ prevMac: Data?, _ row: NewAuditRow) -> Data?
    ) throws -> [AuditRow] {
        guard !rows.isEmpty else { return [] }
        guard exec("BEGIN IMMEDIATE;") else { throw currentFailure(fallback: .unknown) }
        do {
            var prevMac = try lastAuditEvent()?.mac
            var written: [AuditRow] = []
            for row in rows {
                let tag = mac(prevMac, row)
                let seq = try insertAuditEvent(
                    at: row.at, actor: row.actor, action: row.action,
                    subjectID: row.subjectID, detail: row.detail, appVersion: row.appVersion,
                    prevMac: prevMac, mac: tag)
                written.append(AuditRow(
                    seq: seq, at: row.at, actor: row.actor, action: row.action,
                    subjectID: row.subjectID, detail: row.detail, appVersion: row.appVersion,
                    prevMac: prevMac, mac: tag))
                prevMac = tag
            }
            guard exec("COMMIT;") else { throw currentFailure(fallback: .unknown) }
            return written
        } catch {
            _ = exec("ROLLBACK;")
            throw error
        }
    }

    @discardableResult
    private func insertAuditEvent(
        at: String,
        actor: String,
        action: String,
        subjectID: String?,
        detail: String?,
        appVersion: String,
        prevMac: Data?,
        mac: Data?
    ) throws -> Int64 {
        let sql = """
        INSERT INTO audit_events (at, actor, action, subject_id, detail, app_version, prev_mac, mac)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw currentFailure(fallback: .cannotOpen)
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, at)
        bindText(stmt, 2, actor)
        bindText(stmt, 3, action)
        bindOptionalText(stmt, 4, subjectID)
        bindOptionalText(stmt, 5, detail)
        bindText(stmt, 6, appVersion)
        if let prevMac { bindBlob(stmt, 7, prevMac) } else { sqlite3_bind_null(stmt, 7) }
        if let mac { bindBlob(stmt, 8, mac) } else { sqlite3_bind_null(stmt, 8) }

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            let code = sqlite3_extended_errcode(db)
            let msg = String(cString: sqlite3_errmsg(db))
            throw DatabaseOpenFailure(kind: .unknown, reason: msg, sqliteCode: code)
        }
        return sqlite3_last_insert_rowid(db)
    }

    /// The newest row, nil when there is none. Throws when it can't be read: a row
    /// appended as if the log were empty would break the chain for good.
    func lastAuditEvent() throws -> AuditRow? {
        let sql = """
        SELECT seq, at, actor, action, subject_id, detail, app_version, prev_mac, mac
        FROM audit_events ORDER BY seq DESC LIMIT 1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw currentFailure(fallback: .unknown) }
        defer { sqlite3_finalize(stmt) }
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return auditRow(stmt)
        case SQLITE_DONE: return nil
        default: throw currentFailure(fallback: .unknown)
        }
    }

    /// The rows that can be read, oldest first.
    func allAuditEvents() -> [AuditRow] {
        readAuditRows("ORDER BY seq ASC;").rows
    }

    /// A page of the rows that can be read, newest first, without reading the rest.
    func newestAuditEvents(offset: Int, limit: Int) -> [AuditRow] {
        readAuditRows("ORDER BY seq DESC LIMIT ? OFFSET ?;", Int64(limit), Int64(offset)).rows
    }

    /// How many rows there are; 0 when that can't be read.
    func auditEventCount() -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM audit_events;", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    /// The first `limit` rows numbered from `start` through `end`, oldest first, or
    /// an error when SQLite stopped early. Reads a long log in pieces.
    func readAuditEvents(from start: Int64, through end: Int64, limit: Int) throws -> [AuditRow] {
        let read = readAuditRows("WHERE seq >= ? AND seq <= ? ORDER BY seq ASC LIMIT ?;", start, end, Int64(limit))
        if let failure = read.failure { throw failure }
        return read.rows
    }

    /// The highest `seq` ever given to a row. SQLite keeps it for an
    /// AUTOINCREMENT column, and a rolled-back insert takes its number back.
    func lastAssignedAuditSeq() throws -> Int64 {
        let sql = "SELECT seq FROM sqlite_sequence WHERE name = 'audit_events';"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw currentFailure(fallback: .unknown) }
        defer { sqlite3_finalize(stmt) }
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return sqlite3_column_int64(stmt, 0)
        case SQLITE_DONE: return 0
        default: throw currentFailure(fallback: .unknown)
        }
    }

    private func readAuditRows(_ clauses: String, _ values: Int64...) -> (rows: [AuditRow], failure: DatabaseOpenFailure?) {
        let sql = """
        SELECT seq, at, actor, action, subject_id, detail, app_version, prev_mac, mac
        FROM audit_events \(clauses)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return ([], currentFailure(fallback: .unknown)) }
        defer { sqlite3_finalize(stmt) }
        for (offset, value) in values.enumerated() { sqlite3_bind_int64(stmt, Int32(offset + 1), value) }
        var rows: [AuditRow] = []
        var code = sqlite3_step(stmt)
        while code == SQLITE_ROW {
            rows.append(auditRow(stmt))
            code = sqlite3_step(stmt)
        }
        return (rows, code == SQLITE_DONE ? nil : currentFailure(fallback: .unknown))
    }

    func executeRaw(_ sql: String) throws {
        guard exec(sql) else {
            let code = sqlite3_extended_errcode(db)
            let msg = String(cString: sqlite3_errmsg(db))
            throw DatabaseOpenFailure(kind: .unknown, reason: msg, sqliteCode: code)
        }
    }

    private func auditRow(_ stmt: OpaquePointer?) -> AuditRow {
        AuditRow(
            seq: sqlite3_column_int64(stmt, 0),
            at: columnText(stmt, 1),
            actor: columnText(stmt, 2),
            action: columnText(stmt, 3),
            subjectID: sqlite3_column_type(stmt, 4) != SQLITE_NULL ? columnText(stmt, 4) : nil,
            detail: sqlite3_column_type(stmt, 5) != SQLITE_NULL ? columnText(stmt, 5) : nil,
            appVersion: columnText(stmt, 6),
            prevMac: sqlite3_column_type(stmt, 7) != SQLITE_NULL ? columnBlob(stmt, 7) : nil,
            mac: sqlite3_column_type(stmt, 8) != SQLITE_NULL ? columnBlob(stmt, 8) : nil
        )
    }
}
