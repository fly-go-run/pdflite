import Foundation
import GRDB

final class AnnotationRepository: Sendable {
    static let shared = AnnotationRepository()

    private let db: Database

    func resizeRegion(documentId: Int64, groupId: String, rect: CGRect) async throws {
        let bounds = try AnnotationRectCoder.encode([rect])
        try await db.writer.write { db in
            let count = try AnnotationRecord
                .filter(Column("document_id") == documentId && Column("group_id") == groupId)
                .filter(Column("annotation_type") == "region")
                .updateAll(db, Column("bounds_json").set(to: bounds), Column("updated_at").set(to: Date()))
            guard count == 1 else {
                throw RecordError.recordNotFound(databaseTableName: "annotations", key: ["group_id": groupId.databaseValue])
            }
        }
    }

    func setImportant(_ value: Bool, documentId: Int64, groupId: String) async throws {
        try await db.writer.write { db in
            let count = try AnnotationRecord
                .filter(Column("document_id") == documentId && Column("group_id") == groupId)
                .updateAll(db, Column("is_important").set(to: value), Column("updated_at").set(to: Date()))
            guard count > 0 else {
                throw RecordError.recordNotFound(databaseTableName: "annotations", key: ["group_id": groupId.databaseValue])
            }
        }
    }

    init(database: Database = .shared) {
        db = database
    }

    /// The recent-file list is capped and can be cleared independently of the marks.
    func recallChanges(recentPaths: [String]? = nil) -> AsyncValueObservation<[RecallEntry]> {
        ValueObservation.tracking { db -> [RecallEntry] in
            let sources: [RecallSource]
            if let recentPaths {
                // A replaced file can leave several historical documents at one path.
                // Match the most recent reading-progress record, even when it has no marks.
                let docs = try DocumentRecord.filter(recentPaths.contains(Column("file_url")))
                    .order(Column("updated_at").desc, Column("id").desc).fetchAll(db)
                var seen = Set<String>()
                sources = docs.compactMap { doc in
                    guard let id = doc.id, seen.insert(doc.fileURL).inserted else { return nil }
                    return RecallSource(id: id, hash: doc.fileHash, path: doc.fileURL, title: doc.title)
                }
            } else {
                sources = try RecallSource.fetchAll(db, sql: """
                    SELECT id, file_hash AS hash, file_url AS path, title
                    FROM documents WHERE id IN (SELECT document_id FROM annotations)
                    """)
            }
            var query = AnnotationRecord
                .filter(["region", "highlight", "mark"].contains(Column("annotation_type")))
            if recentPaths != nil { query = query.filter(sources.map(\.id).contains(Column("document_id"))) }
            let records = try query.order(Column("page_index"), Column("created_at")).fetchAll(db)
            return RecallEntry.collect(sources: sources, records: records)
        }.values(in: db.writer, bufferingPolicy: .bufferingNewest(1))
    }

    func relocate(_ source: RecallSource, to url: URL) async throws {
        try await db.writer.write { db in
            try db.execute(sql: """
                UPDATE documents SET file_url = ?, updated_at = ?
                WHERE id = ? AND file_hash = ? AND file_url = ?
                """, arguments: [url.path, Date(), source.id, source.hash, source.path])
            guard db.changesCount == 1 else { throw RecallFileError.changed }
        }
    }

    func list(forDocumentId documentId: Int64) async throws -> [AnnotationRecord] {
        try await db.writer.read { db in
            try AnnotationRecord
                .filter(Column("document_id") == documentId)
                .order(Column("page_index"), Column("created_at"))
                .fetchAll(db)
        }
    }

    /// Insert one or more rows that share a `groupId`. Multi-page highlights call this with one
    /// record per page; single-page highlights call it with a one-element array.
    func insertAll(_ records: [AnnotationRecord]) async throws {
        try await db.writer.write { db in
            for record in records {
                try record.insert(db)
            }
        }
    }

    /// Delete every row with the given `groupId`. Matches the runtime behavior of
    /// `AnnotationService.removeRuntimeAnnotations(groupId:)` so the DB and PDFView stay in sync.
    func delete(groupId: String) async throws {
        _ = try await db.writer.write { db in
            try AnnotationRecord.filter(Column("group_id") == groupId).deleteAll(db)
        }
    }

    /// Set `translation_id` on every record in a group. Auto-translate-on-highlight calls this
    /// after the translation lands so any per-page row in the group can resolve its bound
    /// translation later.
    func updateTranslationId(groupId: String, translationId: Int64?) async throws {
        _ = try await db.writer.write { db in
            try AnnotationRecord
                .filter(Column("group_id") == groupId)
                .updateAll(
                    db,
                    Column("translation_id").set(to: translationId),
                    Column("updated_at").set(to: Date())
                )
        }
    }

    /// Concatenated `selected_text` for every row in a group, in document order. Used by the
    /// right-click "复制原文" menu.
    func concatenatedSelectedText(groupId: String) async throws -> String {
        try await db.writer.read { db in
            let rows = try AnnotationRecord
                .filter(Column("group_id") == groupId)
                .order(Column("page_index"), Column("created_at"))
                .fetchAll(db)
            return rows.compactMap { $0.selectedText }.joined(separator: "\n\n")
        }
    }
}
