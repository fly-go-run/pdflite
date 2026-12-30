import AppKit
import GRDB
import Observation
import PDFKit

struct RecallSource: Decodable, FetchableRecord, Hashable, Sendable {
    let id: Int64
    let hash: String
    let path: String
    let title: String?

    var url: URL { URL(fileURLWithPath: path) }
    var name: String {
        let value = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? RecentFile(url: url).shelfTitle : BookshelfTitle.clean(value)
    }
}

struct RecallEntry: Identifiable, Sendable {
    let source: RecallSource
    let item: HighlightItem
    let records: [AnnotationRecord]
    var id: String { "\(source.id)/\(item.id)" }

    static func collect(sources: [RecallSource], records: [AnnotationRecord]) -> [Self] {
        let byPaper = Dictionary(grouping: records, by: \.documentId)
        var entries: [Self] = []
        for source in sources {
            let rows = byPaper[source.id] ?? []
            let byID = Dictionary(grouping: rows, by: \.groupId)
            for item in HighlightItem.buildList(from: rows) {
                entries.append(Self(source: source, item: item, records: byID[item.id] ?? []))
            }
        }
        return entries.sorted {
            if $0.item.createdAt == $1.item.createdAt { return $0.id < $1.id }
            return $0.item.createdAt > $1.item.createdAt
        }
    }
}

struct RecallSection: Identifiable {
    let id: String
    let name: String
    let entries: [RecallEntry]

    static func sections(_ entries: [RecallEntry], byPaper: Bool, query: String,
                         filter: BookmarkFilter, calendar: Calendar = .current) -> [Self] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        var keys: [String] = []
        var rows: [String: [RecallEntry]] = [:]
        for entry in entries {
            let item = entry.item
            switch filter {
            case .regions where !item.isRegion, .text where item.isRegion, .important where !item.isImportant:
                continue
            default: break
            }
            if !words.isEmpty {
                let text = [entry.source.name, entry.source.url.lastPathComponent, item.displayText,
                            item.selectedText].joined(separator: " ")
                guard words.allSatisfy({ text.localizedStandardContains($0) }) else { continue }
            }
            let date = calendar.startOfDay(for: item.createdAt)
            let key = byPaper ? "paper-\(entry.source.id)" : "day-\(date.timeIntervalSinceReferenceDate)"
            if rows[key] == nil { keys.append(key) }
            rows[key, default: []].append(entry)
        }
        return keys.compactMap { key in
            guard var items = rows[key], let first = items.first else { return nil }
            let date = first.item.createdAt
            let name: String
            if byPaper {
                name = first.source.name
                items.sort {
                    if $0.item.pageIndex != $1.item.pageIndex { return $0.item.pageIndex < $1.item.pageIndex }
                    let a = $0.item.anchorRect?.maxY ?? 0, b = $1.item.anchorRect?.maxY ?? 0
                    return a == b ? $0.id < $1.id : a > b
                }
            } else if calendar.isDateInToday(date) { name = "今天" }
            else if calendar.isDateInYesterday(date) { name = "昨天" }
            else { name = date.formatted(.dateTime.year().month().day().locale(Locale(identifier: "zh_CN"))) }
            return Self(id: key, name: name, entries: items)
        }
    }
}

enum RecallFileError: LocalizedError {
    case missing, changed, locked, invalid
    var errorDescription: String? {
        switch self {
        case .missing: "原文件已移动或暂时无法读取"
        case .changed: "文件内容与收藏时不同，请选择原来的 PDF"
        case .locked: "请打开原文并输入密码"
        case .invalid: "无法显示这一页"
        }
    }
}

/// Only the private thumbnail document stays on this actor. A preview gets a separate
/// instance that is transferred to the main actor and never touched here again.
actor RecallFiles {
    private struct Stamp: Equatable {
        let path: String
        let size: Int
        let modified: Date
        let created: Date
    }
    private var verified: [String: Stamp] = [:]
    private var thumbnailSource: RecallSource?
    private var thumbnailDocument: PDFDocument?

    private func verify(_ source: RecallSource, at url: URL) throws {
        try Task.checkCancellation()
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .creationDateKey]),
              let size = values.fileSize, let date = values.contentModificationDate else { throw RecallFileError.missing }
        let stamp = Stamp(path: url.path, size: size, modified: date, created: values.creationDate ?? date)
        if verified[source.hash] == stamp { return }
        guard try FileHash.sha256(of: url) == source.hash else { throw RecallFileError.changed }
        verified[source.hash] = stamp
        if thumbnailSource?.id == source.id { thumbnailDocument = nil }
    }

    func validateReplacement(_ url: URL, for source: RecallSource) throws {
        try verify(source, at: url)
        guard PDFDocument(url: url) != nil else { throw RecallFileError.invalid }
    }

    func preview(_ entry: RecallEntry) throws -> sending PDFDocument {
        try verify(entry.source, at: entry.source.url)
        guard let document = PDFDocument(url: entry.source.url) else { throw RecallFileError.invalid }
        guard !document.isLocked else { throw RecallFileError.locked }
        guard (0..<document.pageCount).contains(entry.item.pageIndex) else { throw RecallFileError.invalid }
        return document
    }

    func thumbnail(_ entry: RecallEntry, compact: Bool = false) throws -> NSImage {
        let source = entry.source
        try verify(source, at: source.url)
        if thumbnailDocument == nil || thumbnailSource != source {
            thumbnailDocument = PDFDocument(url: source.url)
            thumbnailSource = source
        }
        guard let document = thumbnailDocument, !document.isLocked,
              (0..<document.pageCount).contains(entry.item.pageIndex),
              let page = document.page(at: entry.item.pageIndex), let rect = entry.item.anchorRect,
              let image = FigurePreviewService.renderRegion(rect, of: page, maxDimension: compact ? 600 : 1440)
        else { throw RecallFileError.invalid }
        return image
    }

    func releaseThumbnail() {
        thumbnailDocument = nil
        thumbnailSource = nil
    }
}

@MainActor @Observable
final class RecallLibrary {
    let repository: AnnotationRepository
    let files = RecallFiles()
    var isPresented = false
    var byPaper = false
    var query = ""
    var filter: BookmarkFilter = .all
    var previewID: String? {
        didSet { if previewID == nil { holdingSpace = false } }
    }
    private(set) var holdingSpace = false
    var focusSearch = false

    func borrow(_ entry: RecallEntry) {
        guard previewID == nil else { return }
        holdingSpace = true
        previewID = entry.id
    }

    @discardableResult
    func releaseBorrowedPreview() -> Bool {
        guard holdingSpace else { return false }
        previewID = nil
        return true
    }

    var returnID: String?
    var shelfReturnPath: String?
    var failure: String?
    var writing: Set<String> = []
    private(set) var entries: [RecallEntry] = []
    private(set) var loading = true

    init(repository: AnnotationRepository) { self.repository = repository }

    func observe() async {
        do {
            for try await snapshot in repository.recallChanges() {
                guard !Task.isCancelled else { return }
                entries = snapshot
                loading = false
                if let previewID, !snapshot.contains(where: { $0.id == previewID }) { self.previewID = nil }
            }
        } catch {
            if !Task.isCancelled { loading = false; failure = "无法读取标注，请重新打开回顾" }
        }
    }

    func toggleStar(_ entry: RecallEntry) {
        guard writing.insert(entry.id).inserted else { return }
        Task {
            defer { writing.remove(entry.id) }
            do {
                try await repository.setImportant(!entry.item.isImportant, documentId: entry.source.id, groupId: entry.item.id)
                DocumentOpener.applyRecallStar(entry, value: !entry.item.isImportant)
            } catch { failure = "无法更新重点，请重试" }
        }
    }

    func relocate(_ source: RecallSource, to url: URL) async throws {
        try await files.validateReplacement(url, for: source)
        try await repository.relocate(source, to: url)
    }
}
