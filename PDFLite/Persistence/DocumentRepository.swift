import Foundation
import GRDB
import os.log

final class DocumentRepository: Sendable {
    static let shared = DocumentRepository()

    private let logger = Logger(subsystem: "com.pdflite.app", category: "DocumentRepo")
    private let db: Database

    var isPersistent: Bool { db.isPersistent }

    init(database: Database = .shared) {
        db = database
    }

    /// Insert if absent, otherwise update file_url + title + page_count + last_opened_at.
    /// Returns the persisted record (with id).
    func upsert(fileHash: String, fileURL: URL, title: String?, pageCount: Int) async throws -> DocumentRecord {
        let now = Date()
        let path = fileURL.path
        return try await db.writer.write { db in
            if var existing = try DocumentRecord
                .filter(Column("file_hash") == fileHash)
                .fetchOne(db)
            {
                existing.fileURL = path
                existing.title = title
                existing.pageCount = pageCount
                existing.lastOpenedAt = now
                existing.updatedAt = now
                try existing.update(db)
                return existing
            }

            var fresh = DocumentRecord(
                id: nil,
                fileHash: fileHash,
                fileURL: path,
                title: title,
                pageCount: pageCount,
                lastOpenedAt: now,
                lastPage: 0,
                lastZoom: nil,
                lastScrollY: nil,
                displayMode: nil,
                createdAt: now,
                updatedAt: now
            )
            try fresh.insert(db)
            return fresh
        }
    }

    func updateReadingState(documentId: Int64, location: ReadingLocation) async throws {
        try await db.writer.write { db in
            try Self.executeReadingStateUpdate(
                db,
                documentId: documentId,
                location: location
            )
        }
    }

    /// Synchronous variant reserved for window-close / app-quit flushes, where the write must
    /// land before teardown continues. Everything else goes through the async API.
    func updateReadingStateNow(documentId: Int64, location: ReadingLocation) throws {
        try db.writer.write { db in
            try Self.executeReadingStateUpdate(
                db,
                documentId: documentId,
                location: location
            )
        }
    }

    private static func executeReadingStateUpdate(_ db: GRDB.Database,
                                                  documentId: Int64,
                                                  location: ReadingLocation) throws {
        try db.execute(
            sql: """
            UPDATE documents
            SET last_page = ?, last_zoom = ?, display_mode = ?,
                last_scroll_x = ?, last_scroll_y = ?, last_auto_scales = ?, updated_at = ?
            WHERE id = ?
            """,
            arguments: [location.pageIndex, location.scale, location.displayMode,
                        location.point.map { Double($0.x) }, location.point.map { Double($0.y) },
                        location.autoScales, Date(), documentId]
        )
    }

    func find(byHash hash: String) async throws -> DocumentRecord? {
        try await db.writer.read { db in
            try DocumentRecord.filter(Column("file_hash") == hash).fetchOne(db)
        }
    }

    /// Fast lookup by path, used to restore reading state immediately on open — before the
    /// (potentially slow) full-file hash confirms document identity.
    func find(byURL url: URL) async throws -> DocumentRecord? {
        let path = url.path
        return try await db.writer.read { db in
            try DocumentRecord
                .filter(Column("file_url") == path)
                .order(Column("updated_at").desc)
                .fetchOne(db)
        }
    }

    /// Lightweight reading progress snapshot for bookshelf cards. Keyed by `url.standardizedFileURL.path`.
    struct ReadingProgress: Equatable, Sendable {
        let lastPage: Int
        let pageCount: Int

        /// Progress fraction (0...1) once the reader has moved past page 1 of a multi-page PDF.
        /// Nil on page 1 or single-page docs so unopened/cover-only cards stay visually quiet.
        var fraction: Double? {
            guard pageCount > 1, lastPage > 0 else { return nil }
            return min(max(Double(lastPage + 1) / Double(pageCount), 0), 1)
        }
    }

    func readingProgress(forURLs urls: [URL]) async throws -> [String: ReadingProgress] {
        let paths = Array(Set(urls.map { $0.standardizedFileURL.path }))
        guard !paths.isEmpty else { return [:] }
        return try await db.writer.read { db in
            let records = try DocumentRecord
                .filter(paths.contains(Column("file_url")))
                .order(Column("updated_at").desc, Column("id").desc)
                .fetchAll(db)
            var result: [String: ReadingProgress] = [:]
            result.reserveCapacity(records.count)
            for record in records where result[record.fileURL] == nil {
                result[record.fileURL] = ReadingProgress(
                    lastPage: record.lastPage,
                    pageCount: record.pageCount
                )
            }
            return result
        }
    }
}
