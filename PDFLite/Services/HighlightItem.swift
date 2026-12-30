import CoreGraphics
import Foundation

enum BookmarkFilter: String, CaseIterable, Sendable {
    case all = "全部", regions = "区域", text = "文字", important = "重点"

    var title: String { self == .all ? "标注预览" : rawValue + "预览" }

    func rows(in items: [HighlightItem], keeping id: String? = nil) -> [HighlightItem] {
        switch self {
        case .all: items
        case .regions: items.filter(\.isRegion)
        case .text: items.filter { !$0.isRegion }
        case .important: items.filter { $0.isImportant || $0.id == id }
        }
    }
}

/// Logical highlight presented in the Annotations sidebar and hover translation preview.
/// Multi-page highlights persist one `AnnotationRecord` per page sharing a `groupId`; this type
/// collapses them back into a single reading-order item with its resolved translation (if any).
struct HighlightItem: Identifiable, Equatable, Sendable {
    let groupId: String
    let pageIndex: Int
    let endPageIndex: Int
    /// First line rect on `pageIndex` (PDF page coordinates), used to jump to the exact line.
    var anchorRect: CGRect?
    let selectedText: String
    let cleanedText: String
    let colorHex: String?
    var translationId: Int64?
    var translationText: String?
    let createdAt: Date
    var isImportant: Bool = false
    var isRegion: Bool = false
    /// Only uncoloured text marks need their own line geometry in the
    /// preview. Regular highlights are already drawn by the shared PDF.
    var markLines: [Int: [CGRect]]?
    var isTextMark: Bool { markLines != nil }

    var displayText: String {
        isRegion && cleanedText.isEmpty ? "区域收藏" : cleanedText
    }

    var id: String { groupId }

    var hasTranslation: Bool {
        guard let translationText else { return false }
        return !translationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var pageLabel: String {
        if endPageIndex > pageIndex {
            return "第 \(pageIndex + 1)–\(endPageIndex + 1) 页"
        }
        return "第 \(pageIndex + 1) 页"
    }

    /// Group per-page `AnnotationRecord`s into logical highlights ordered by reading position
    /// (page ascending, top-to-bottom on page in PDF coordinates where larger Y is higher, then
    /// creation time). Resolves each highlight's translation via explicit `translation_id` first,
    /// falling back to the latest translation matching its cleaned source text.
    static func buildList(
        from records: [AnnotationRecord],
        translationsById: [Int64: TranslationRecord] = [:],
        translationsBySourceText: [String: TranslationRecord] = [:]
    ) -> [HighlightItem] {
        guard !records.isEmpty else { return [] }

        var grouped: [String: [AnnotationRecord]] = [:]
        for record in records {
            grouped[record.groupId, default: []].append(record)
        }

        var items: [HighlightItem] = []
        items.reserveCapacity(grouped.count)

        for (groupId, groupRows) in grouped {
            let ordered = groupRows.sorted {
                if $0.pageIndex != $1.pageIndex { return $0.pageIndex < $1.pageIndex }
                return $0.createdAt < $1.createdAt
            }
            guard let first = ordered.first, let last = ordered.last else { continue }

            let rawText = ordered
                .compactMap(\.selectedText)
                .filter { !$0.isEmpty }
                .joined(separator: "\n\n")
            let cleaned = TextCleaner.clean(rawText)
            let anchorRect = firstLineRect(from: first.boundsJSON)
            if first.annotationType == "region" {
                guard let anchorRect, !anchorRect.isEmpty else { continue }
                items.append(HighlightItem(
                    groupId: groupId, pageIndex: first.pageIndex, endPageIndex: first.pageIndex,
                    anchorRect: anchorRect, selectedText: "", cleanedText: first.noteContent ?? "",
                    colorHex: nil, createdAt: first.createdAt, isImportant: first.isImportant, isRegion: true
                ))
                continue
            }

            var markLines: [Int: [CGRect]]?
            if first.annotationType == TextAnnotationStyle.mark.rawValue {
                markLines = ordered.reduce(into: [:]) { result, record in
                    if let lines = try? AnnotationRectCoder.decode(record.boundsJSON) {
                        result[record.pageIndex, default: []].append(contentsOf: lines)
                    }
                }
            }
            let boundId = ordered.compactMap(\.translationId).first
            let resolvedRecord: TranslationRecord? = boundId.flatMap { translationsById[$0] }
                ?? (cleaned.isEmpty ? nil : translationsBySourceText[cleaned])

            items.append(HighlightItem(
                groupId: groupId,
                pageIndex: first.pageIndex,
                endPageIndex: last.pageIndex,
                anchorRect: anchorRect,
                selectedText: rawText,
                cleanedText: cleaned.isEmpty ? rawText : cleaned,
                colorHex: first.color,
                translationId: boundId ?? resolvedRecord?.id,
                translationText: resolvedRecord?.targetText,
                createdAt: first.createdAt,
                isImportant: ordered.contains(where: \.isImportant),
                markLines: markLines
            ))
        }

        return sortInReadingOrder(items)
    }

    static func sortInReadingOrder(_ items: [HighlightItem]) -> [HighlightItem] {
        items.sorted { lhs, rhs in
            if lhs.pageIndex != rhs.pageIndex {
                return lhs.pageIndex < rhs.pageIndex
            }
            let ly = lhs.anchorRect?.maxY ?? -Double.infinity
            let ry = rhs.anchorRect?.maxY ?? -Double.infinity
            if abs(ly - ry) > 2 {
                return ly > ry // PDF page Y increases upwards
            }
            return lhs.createdAt < rhs.createdAt
        }
    }

    private static func firstLineRect(from boundsJSON: String) -> CGRect? {
        guard let rects = try? AnnotationRectCoder.decode(boundsJSON), !rects.isEmpty else {
            return nil
        }
        return rects.first
    }
}

/// Formats a document's highlights into clean Markdown suitable for pasting into notes
/// (Obsidian, Notion, Apple Notes). Pure and deterministic for unit testing.
enum HighlightMarkdownExporter {
    static func export(
        title: String,
        items: [HighlightItem],
        includeTranslations: Bool
    ) -> String {
        guard !items.isEmpty else { return "" }
        let ordered = HighlightItem.sortInReadingOrder(items)
        var lines: [String] = []
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTitle.isEmpty {
            lines.append("# \(cleanTitle)")
            lines.append("")
        }

        var currentPage: Int?
        for item in ordered {
            if currentPage != item.pageIndex {
                if currentPage != nil {
                    lines.append("")
                }
                lines.append("## 第 \(item.pageIndex + 1) 页")
                lines.append("")
                currentPage = item.pageIndex
            } else {
                lines.append("")
            }

            if item.isRegion {
                lines.append("**\(item.displayText)**（\(item.pageLabel)）")
                continue
            }
            let source = item.cleanedText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !source.isEmpty {
                lines.append(contentsOf: blockquote(source))
            }

            if includeTranslations,
               let translation = item.translationText?.trimmingCharacters(in: .whitespacesAndNewlines),
               !translation.isEmpty {
                lines.append("")
                lines.append("**译文**：\(translation)")
            }
        }

        return lines.joined(separator: "\n")
    }

    private static func blockquote(_ text: String) -> [String] {
        text.components(separatedBy: "\n").map { line in
            line.isEmpty ? ">" : "> \(line)"
        }
    }
}
