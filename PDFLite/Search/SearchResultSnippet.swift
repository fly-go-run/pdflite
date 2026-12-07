import Foundation
import PDFKit

/// Context snippet surrounding a single search match on its page. Built lazily per visible row
/// in `SearchResultsSidebar` so a 2000-match query never pays upfront string slicing cost.
struct SearchResultSnippet: Equatable, Sendable {
    let pageIndex: Int
    let prefix: String
    let match: String
    let suffix: String

    /// Extract surrounding characters on the match's first page using PDFKit's character ranges
    /// (https://developer.apple.com/documentation/pdfkit/pdfselection/range(at:on:)).
    static func extract(
        from selection: PDFSelection,
        in document: PDFDocument?,
        leadingChars: Int = 28,
        trailingChars: Int = 52
    ) -> SearchResultSnippet? {
        guard let page = selection.pages.first else { return nil }
        let pageIndex: Int
        if let doc = document ?? page.document {
            let idx = doc.index(for: page)
            pageIndex = idx == NSNotFound ? 0 : idx
        } else {
            pageIndex = 0
        }

        let fallbackMatch = collapseWhitespace(selection.string ?? "")
        guard let pageText = page.string,
              selection.numberOfTextRanges(on: page) > 0 else {
            guard !fallbackMatch.isEmpty else { return nil }
            return SearchResultSnippet(pageIndex: pageIndex, prefix: "", match: fallbackMatch, suffix: "")
        }

        let nsText = pageText as NSString
        let totalLength = nsText.length
        let firstRange = selection.range(at: 0, on: page)
        guard firstRange.location != NSNotFound,
              firstRange.location < totalLength else {
            guard !fallbackMatch.isEmpty else { return nil }
            return SearchResultSnippet(pageIndex: pageIndex, prefix: "", match: fallbackMatch, suffix: "")
        }

        // Combine multi-range matches on the same page (e.g. a phrase wrapped across two lines).
        var matchEnd = min(totalLength, firstRange.location + firstRange.length)
        let rangeCount = selection.numberOfTextRanges(on: page)
        if rangeCount > 1 {
            let lastRange = selection.range(at: rangeCount - 1, on: page)
            if lastRange.location != NSNotFound {
                matchEnd = min(totalLength, max(matchEnd, lastRange.location + lastRange.length))
            }
        }
        let matchStart = firstRange.location
        let matchRange = NSRange(location: matchStart, length: max(0, matchEnd - matchStart))

        return slice(
            pageText: nsText,
            matchRange: matchRange,
            pageIndex: pageIndex,
            leadingChars: leadingChars,
            trailingChars: trailingChars
        )
    }

    /// Pure string-slicing core, exposed for unit testing without PDFKit.
    static func slice(
        pageText: NSString,
        matchRange: NSRange,
        pageIndex: Int,
        leadingChars: Int = 28,
        trailingChars: Int = 52
    ) -> SearchResultSnippet {
        let totalLength = pageText.length
        let clampedStart = max(0, min(matchRange.location, totalLength))
        let clampedEnd = max(clampedStart, min(matchRange.location + matchRange.length, totalLength))

        var prefixStart = max(0, clampedStart - leadingChars)
        var suffixEnd = min(totalLength, clampedEnd + trailingChars)

        // Snap slightly to word boundaries when cutting mid-word in Latin text.
        if prefixStart > 0 {
            let range = pageText.rangeOfComposedCharacterSequence(at: prefixStart)
            prefixStart = range.location
        }
        if suffixEnd < totalLength {
            let range = pageText.rangeOfComposedCharacterSequence(at: suffixEnd)
            suffixEnd = range.location
        }

        let rawPrefix = pageText.substring(with: NSRange(location: prefixStart, length: clampedStart - prefixStart))
        let rawMatch = pageText.substring(with: NSRange(location: clampedStart, length: clampedEnd - clampedStart))
        let rawSuffix = pageText.substring(with: NSRange(location: clampedEnd, length: suffixEnd - clampedEnd))

        var prefix = collapseWhitespace(rawPrefix, trimLeading: true, trimTrailing: false)
        let match = collapseWhitespace(rawMatch, trimLeading: false, trimTrailing: false)
        var suffix = collapseWhitespace(rawSuffix, trimLeading: false, trimTrailing: true)

        if prefixStart > 0 && !prefix.isEmpty {
            prefix = "…" + prefix
        }
        if suffixEnd < totalLength && !suffix.isEmpty {
            suffix += "…"
        }

        return SearchResultSnippet(
            pageIndex: pageIndex,
            prefix: prefix,
            match: match,
            suffix: suffix
        )
    }

    private static func collapseWhitespace(
        _ text: String,
        trimLeading: Bool = true,
        trimTrailing: Bool = true
    ) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var lastWasSpace = false
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace {
                if !lastWasSpace {
                    result.append(" ")
                    lastWasSpace = true
                }
            } else {
                result.unicodeScalars.append(scalar)
                lastWasSpace = false
            }
        }
        if trimLeading, result.hasPrefix(" ") {
            result.removeFirst()
        }
        if trimTrailing, result.hasSuffix(" ") {
            result.removeLast()
        }
        return result
    }
}
