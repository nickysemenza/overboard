import Foundation
import GRDB

extension FileNameIndex {
    static func makeDatabase(url: URL?) throws -> any DatabaseWriter {
        var configuration = Configuration()
        // Searches are one launcher keystroke at a time; two readers cover a
        // search overlapping a settings-pane count without idling more caches.
        configuration.maximumReaderCount = 2
        configuration.prepareDatabase { db in
            // A full scan records every path in `temp.file_scan_seen`
            // (~300K rows for a large home folder). In memory those pages sit
            // in SQLite's page cache for the life of the connection; on disk
            // they spill to a temp file the OS reclaims.
            try db.execute(sql: "PRAGMA temp_store = FILE")
            // 2 MB per connection instead of SQLite's 8 MB default, plus a
            // small cap on the temp pager that holds `file_scan_seen`.
            try db.execute(sql: "PRAGMA cache_size = -2000")
            try db.execute(sql: "PRAGMA temp.cache_size = -500")
        }
        if let url {
            return try DatabasePool(path: url.path, configuration: configuration)
        }
        return try DatabaseQueue(configuration: configuration)
    }

    static func createSchema(in database: any DatabaseWriter) throws {
        try database.write { db in
            try Self.createTables(in: db)
            try Self.addRankingColumns(in: db)
            try Self.migrateIndexes(in: db)
            try Self.migrateTriggers(in: db)
        }
    }

    private static func createTables(in db: Database) throws {
        if try !db.tableExists("file_entry") {
            try db.execute(sql: "PRAGMA user_version = \(maintenanceVersion)")
        }
        try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS file_entry (
            path TEXT PRIMARY KEY NOT NULL, name TEXT NOT NULL,
            foldedName TEXT NOT NULL, foldedPath TEXT NOT NULL,
            root TEXT NOT NULL, generation TEXT NOT NULL,
            modifiedAt DATETIME NOT NULL, availability TEXT NOT NULL,
            isDirectory BOOLEAN NOT NULL, location TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS file_root ON file_entry(root);
        CREATE INDEX IF NOT EXISTS file_recent ON file_entry(modifiedAt DESC);
        CREATE INDEX IF NOT EXISTS file_name ON file_entry(foldedName);
        CREATE VIRTUAL TABLE IF NOT EXISTS file_fts USING fts5(
            foldedName, foldedPath, content='file_entry', content_rowid='rowid', tokenize='trigram'
        );
        CREATE TEMP TABLE IF NOT EXISTS file_scan_seen (
            scanID TEXT NOT NULL, path TEXT NOT NULL,
            PRIMARY KEY (scanID, path)
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS scan_state (
            root TEXT PRIMARY KEY NOT NULL, deviceUUID TEXT NOT NULL,
            eventID INTEGER NOT NULL, configHash TEXT NOT NULL,
            completedAt DATETIME NOT NULL
        );
        """)
    }

    /// Columns added after the first release. Existing rows start as clean
    /// and never opened; the next scan and Spotlight sync fill them in.
    private static func addRankingColumns(in db: Database) throws {
        let columns = try Set(db.columns(in: "file_entry").map(\.name))
        if !columns.contains("isNoise") {
            try db.execute(sql: "ALTER TABLE file_entry ADD COLUMN isNoise BOOLEAN NOT NULL DEFAULT 0")
        }
        if !columns.contains("lastOpenedAt") {
            try db.execute(sql: "ALTER TABLE file_entry ADD COLUMN lastOpenedAt DATETIME")
        }
    }

    /// `file_root` used to cover `(root, generation)`; nothing filters on
    /// `generation` any more, so the second column only cost index pages.
    private static func migrateIndexes(in db: Database) throws {
        let columns = try String.fetchAll(db, sql: "SELECT name FROM pragma_index_info('file_root')")
        if columns != ["root"] {
            try db.execute(sql: "DROP INDEX IF EXISTS file_root")
            try db.execute(sql: "CREATE INDEX file_root ON file_entry(root)")
        }
    }

    /// Noise rows stay in `file_entry` (exact-name and learned-path lookups,
    /// short-query scans, and recency listings still read them) but are left
    /// out of the trigram index, which they would otherwise dominate: a
    /// package cache or vendored tree holds far more files than the user's own.
    ///
    /// The update trigger is one trigger on purpose: SQLite fires triggers
    /// in an unspecified order, and an insert running before its matching
    /// delete would strip trigrams the old and new names share. Its two
    /// statements are conditional `INSERT … SELECT … WHERE`, since a trigger
    /// body has no `IF`.
    ///
    /// An index whose FTS table still holds noise rows from before this
    /// filter is rebuilt by `compactIfNeeded()` (maintenance version 2).
    private static func migrateTriggers(in db: Database) throws {
        let current = try Dictionary(uniqueKeysWithValues: Row.fetchAll(
            db, sql: "SELECT name, sql FROM sqlite_master WHERE type = 'trigger' AND tbl_name = 'file_entry'"
        ).map { row -> (String, String) in (row["name"], row["sql"]) })
        guard current["file_insert"]?.contains(Self.noiseFilterMarker) != true
            || current["file_delete"]?.contains(Self.noiseFilterMarker) != true
            || current["file_update"]?.contains(Self.noiseFilterMarker) != true
        else { return }
        for name in current.keys {
            try db.execute(sql: "DROP TRIGGER IF EXISTS \(name.quotedDatabaseIdentifier)")
        }
        try db.execute(sql: """
        CREATE TRIGGER file_insert AFTER INSERT ON file_entry WHEN new.isNoise = 0 BEGIN
            INSERT INTO file_fts(rowid, foldedName, foldedPath) VALUES (new.rowid, new.foldedName, new.foldedPath);
        END;
        CREATE TRIGGER file_delete AFTER DELETE ON file_entry WHEN old.isNoise = 0 BEGIN
            INSERT INTO file_fts(file_fts, rowid, foldedName, foldedPath) VALUES \
        ('delete', old.rowid, old.foldedName, old.foldedPath);
        END;
        CREATE TRIGGER file_update AFTER UPDATE OF foldedName, foldedPath, isNoise ON file_entry
        WHEN old.foldedName IS NOT new.foldedName OR old.foldedPath IS NOT new.foldedPath
            OR old.isNoise IS NOT new.isNoise BEGIN
            INSERT INTO file_fts(file_fts, rowid, foldedName, foldedPath)
                SELECT 'delete', old.rowid, old.foldedName, old.foldedPath WHERE old.isNoise = 0;
            INSERT INTO file_fts(rowid, foldedName, foldedPath)
                SELECT new.rowid, new.foldedName, new.foldedPath WHERE new.isNoise = 0;
        END;
        """)
    }

    /// Present in every trigger body that keeps noise out of `file_fts`.
    private static let noiseFilterMarker = "isNoise = 0"
}
