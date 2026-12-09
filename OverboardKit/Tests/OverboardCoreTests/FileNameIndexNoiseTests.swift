import Foundation
import GRDB
@testable import OverboardCore
import Testing

/// Noise rows live in `file_entry` but not in the `file_fts` trigram index.
struct FileNameIndexNoiseTests {
    private func entry(_ path: String, noise: Bool = false, generation: String = "one") -> IndexedFile {
        IndexedFile(path: path, name: (path as NSString).lastPathComponent, root: "/fixture",
                    generation: generation, isNoise: noise)
    }

    private func trigramMatches(_ fragment: String, in index: FileNameIndex) async throws -> [String] {
        try await index.database.read { db in
            try String.fetchAll(db, sql: """
            SELECT file_entry.path FROM file_fts JOIN file_entry ON file_entry.rowid = file_fts.rowid
            WHERE file_fts MATCH ? ORDER BY file_entry.path
            """, arguments: ["\"\(fragment)\""])
        }
    }

    /// FTS5's own `integrity-check` can't vouch for a partial external-content
    /// index (rank 1 compares against every content row; the default doesn't
    /// notice stale postings), so this compares the index's actual postings
    /// with a reference index built from the clean rows alone.
    private func expectIndexMatchesCleanRows(_ index: FileNameIndex) async throws {
        try await index.database.write { db in
            try db.execute(sql: """
            CREATE VIRTUAL TABLE temp.fts_reference USING fts5(foldedName, foldedPath, tokenize='trigram');
            INSERT INTO temp.fts_reference(rowid, foldedName, foldedPath)
                SELECT rowid, foldedName, foldedPath FROM file_entry WHERE isNoise = 0;
            CREATE VIRTUAL TABLE temp.fts_live_terms USING fts5vocab(main, file_fts, instance);
            CREATE VIRTUAL TABLE temp.fts_reference_terms USING fts5vocab(temp, fts_reference, instance);
            """)
            let columns = "term, doc, col, offset"
            let extra = try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM (SELECT \(columns) FROM temp.fts_live_terms
            EXCEPT SELECT \(columns) FROM temp.fts_reference_terms)
            """)
            let missing = try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM (SELECT \(columns) FROM temp.fts_reference_terms
            EXCEPT SELECT \(columns) FROM temp.fts_live_terms)
            """)
            #expect(extra == 0, "postings in file_fts that no clean row has")
            #expect(missing == 0, "clean-row postings missing from file_fts")
            try db.execute(sql: """
            DROP TABLE temp.fts_live_terms;
            DROP TABLE temp.fts_reference_terms;
            DROP TABLE temp.fts_reference;
            """)
            try db.execute(sql: "INSERT INTO file_fts(file_fts, rank) VALUES('integrity-check', 0)")
            #expect(try String.fetchAll(db, sql: "PRAGMA integrity_check") == ["ok"])
        }
    }

    @Test func noiseRowsStayOutOfTheTrigramIndexThroughEveryTransition() async throws {
        let index = try FileNameIndex()
        let clean = "/fixture/own/shell.txt", noisy = "/fixture/cache/helmet.txt"
        try await index.upsert([self.entry(clean), self.entry(noisy, noise: true)])
        #expect(try await index.count() == 2)
        #expect(try await self.trigramMatches("hel", in: index) == [clean])
        try await self.expectIndexMatchesCleanRows(index)

        // Noise -> clean, then clean -> noise.
        try await index.upsert([self.entry(noisy)])
        #expect(try await self.trigramMatches("hel", in: index) == [noisy, clean])
        try await index.upsert([self.entry(clean, noise: true)])
        #expect(try await self.trigramMatches("hel", in: index) == [noisy])
        try await self.expectIndexMatchesCleanRows(index)

        // A rename that keeps trigrams in common ("hel") must not lose them,
        // and a rename together with a noise flip must land on the right side.
        try await index.database.write { db in
            try db.execute(sql: """
            UPDATE file_entry SET foldedName = 'helix.txt', foldedPath = '/fixture/cache/helix.txt' WHERE path = ?
            """, arguments: [noisy])
            try db.execute(sql: """
            UPDATE file_entry SET foldedName = 'shelf.txt', foldedPath = '/fixture/own/shelf.txt', isNoise = 0
            WHERE path = ?
            """, arguments: [clean])
        }
        #expect(try await self.trigramMatches("hel", in: index) == [noisy, clean])
        #expect(try await self.trigramMatches("helmet", in: index).isEmpty)
        try await index.database.write { db in
            try db.execute(sql: """
            UPDATE file_entry SET foldedName = 'helm.txt', foldedPath = '/fixture/cache/helm.txt', isNoise = 1
            WHERE path = ?
            """, arguments: [noisy])
        }
        #expect(try await self.trigramMatches("hel", in: index) == [clean])
        try await self.expectIndexMatchesCleanRows(index)

        // Deleting a noise row and a clean row both leave a consistent index.
        try await index.remove(under: noisy)
        try await index.remove(under: clean)
        #expect(try await index.count() == 0)
        #expect(try await self.trigramMatches("hel", in: index).isEmpty)
        try await self.expectIndexMatchesCleanRows(index)
    }

    @Test func noiseFilesStayFindableByExactName() async throws {
        let index = try FileNameIndex()
        try await index.upsert([
            self.entry("/fixture/cache/reporter.bin", noise: true), self.entry("/fixture/own/report.pdf"),
        ])
        // Substring retrieval runs on the trigram index, which noise is left out of...
        #expect(try await !index.search("eporte").map(\.id).contains("file:/fixture/cache/reporter.bin"))
        // ...but an exact name still reaches it through `file_entry`.
        #expect(try await index.search("reporter").map(\.id).contains("file:/fixture/cache/reporter.bin"))
    }

    @Test func scanDeletionsOfNoiseRowsKeepTheIndexConsistent() async throws {
        let index = try FileNameIndex()
        try await index.upsert([
            self.entry("/fixture/own/notes.md"), self.entry("/fixture/cache/notes-copy.md", noise: true),
        ])
        try await index.beginScan("two")
        try await index.finishScan(root: "/fixture", generation: "two")
        #expect(try await index.count() == 0)
        try await self.expectIndexMatchesCleanRows(index)
    }

    @Test func reopeningAVersionOneIndexDropsNoiseFromTheTrigramIndex() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("files.sqlite")
        let clean = "/fixture/own/report.pdf", noisy = "/fixture/cache/reporter.bin"
        try await self.writeVersionOneIndex(at: url, rows: [self.entry(clean), self.entry(noisy, noise: true)])

        let index = try FileNameIndex(url: url)
        let schema = try await index.database.read { db in
            try (
                String.fetchAll(db, sql: "SELECT name FROM pragma_index_info('file_root')"),
                String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE type = 'trigger' ORDER BY name")
            )
        }
        #expect(schema.0 == ["root"])
        #expect(schema.1.count == 3)
        #expect(schema.1.allSatisfy { $0.contains("isNoise = 0") })

        #expect(try await index.compactIfNeeded() == true)
        #expect(try await index.compactIfNeeded() == false)
        #expect(try await self.trigramMatches("report", in: index) == [clean])
        try await self.expectIndexMatchesCleanRows(index)

        // The noise row, now outside the index, deletes cleanly; so does the clean one.
        try await index.remove(under: noisy)
        try await index.upsert([self.entry(clean, noise: true)])
        #expect(try await self.trigramMatches("report", in: index).isEmpty)
        try await index.remove(under: clean)
        #expect(try await index.count() == 0)
        try await self.expectIndexMatchesCleanRows(index)
    }

    @Test func resettingAnUncompactedVersionOneIndexClearsNoisePostingsCleanly() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("files.sqlite")
        try await self.writeVersionOneIndex(at: url, rows: [self.entry("/fixture/cache/reporter.bin", noise: true)])

        let index = try FileNameIndex(url: url)
        try await index.reset()
        try await index.upsert([self.entry("/fixture/own/report.pdf")])
        #expect(try await self.trigramMatches("report", in: index) == ["/fixture/own/report.pdf"])
        try await self.expectIndexMatchesCleanRows(index)
        try await index.remove(under: "/fixture/own/report.pdf")
        #expect(try await index.search("report").isEmpty)
    }

    /// Recreates maintenance version 1's schema: triggers that indexed every
    /// row, and `file_root` over `(root, generation)`.
    private func writeVersionOneIndex(at url: URL, rows: [IndexedFile]) async throws {
        let legacy = try FileNameIndex(url: url)
        try await legacy.database.write { db in
            try db.execute(sql: """
            DROP TRIGGER file_insert; DROP TRIGGER file_delete; DROP TRIGGER file_update;
            DROP INDEX file_root;
            CREATE INDEX file_root ON file_entry(root, generation);
            CREATE TRIGGER file_insert AFTER INSERT ON file_entry BEGIN
                INSERT INTO file_fts(rowid, foldedName, foldedPath)
                VALUES (new.rowid, new.foldedName, new.foldedPath);
            END;
            CREATE TRIGGER file_delete AFTER DELETE ON file_entry BEGIN
                INSERT INTO file_fts(file_fts, rowid, foldedName, foldedPath)
                VALUES ('delete', old.rowid, old.foldedName, old.foldedPath);
            END;
            CREATE TRIGGER file_update AFTER UPDATE OF foldedName, foldedPath ON file_entry
            WHEN old.foldedName IS NOT new.foldedName OR old.foldedPath IS NOT new.foldedPath BEGIN
                INSERT INTO file_fts(file_fts, rowid, foldedName, foldedPath)
                VALUES ('delete', old.rowid, old.foldedName, old.foldedPath);
                INSERT INTO file_fts(rowid, foldedName, foldedPath)
                VALUES (new.rowid, new.foldedName, new.foldedPath);
            END;
            PRAGMA user_version = 1;
            """)
        }
        try await legacy.upsert(rows)
        // Every row reached the trigram index, noise included.
        #expect(try await self.trigramMatches("report", in: legacy).count == rows.count)
    }
}
