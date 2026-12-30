import AppKit
import CoreGraphics
import Foundation
import PDFKit

/// Rendered snapshot and target metadata for a floating Figure/Table preview card.
/// `fullPageImage` is rendered lazily on demand when the user switches to "整页" view,
/// halving upfront main-thread rasterization time and memory footprint on every link click.
struct FigurePreviewContent {
    let reference: FigureReference
    let pageIndex: Int
    let cropImage: NSImage
    let cropRect: CGRect
    var fullPageImage: NSImage?
    let destination: PDFDestination?
    let captionSnippet: String?
}

/// Pure link-parsing, smart crop geometry, and crisp high-DPI PDFPage region rendering for
/// Figure/Table floating previews.
enum FigurePreviewService {
    /// Pixel budget for the cropped preview image (keeps memory ~2-4 MiB even at 2× Retina).
    static let maxPreviewPixelWidth: CGFloat = 1400
    static let maxPreviewPixelHeight: CGFloat = 1400
    static let maxFullPagePixelDimension: CGFloat = 1200

    // MARK: - Link recognition

    /// Recognize a `Figure N` / `Table N` target from a PDF Link annotation's own text plus the
    /// text immediately to its left on the same line.
    ///
    /// Handles both `\cref`-style links (`linkText == "Figure 3"`) and the far more common LaTeX
    /// `Figure~\ref{fig:x}` links where the PDF link bounds only cover the bare number `"3"` (or
    /// `"S2"`, `"3a"`, `"3(b)"`) while `"Figure "` sits just to the left.
    static func parseLinkReference(linkText: String?, leadingContext: String?) -> FigureReference? {
        guard let rawLink = linkText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawLink.isEmpty else {
            return nil
        }

        // Case 1: The link text itself already contains "Figure 3" / "Fig. 3" / "Table 2".
        if let direct = FigureReference.parse(rawLink) {
            return direct
        }

        // Case 2: Bare number / panel token ("3", "3a", "3(b)", "S2") preceded by "Figure/Table".
        let nsLink = rawLink as NSString
        let linkRange = NSRange(location: 0, length: nsLink.length)
        guard let numMatch = bareTokenPattern.firstMatch(in: rawLink, range: linkRange),
              numMatch.numberOfRanges >= 3 else {
            return nil
        }
        let isSupplementary = numMatch.range(at: 1).location != NSNotFound
        guard let number = Int(nsLink.substring(with: numMatch.range(at: 2))) else {
            return nil
        }

        guard let rawLeading = leadingContext?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawLeading.isEmpty else {
            return nil
        }
        let nsLeading = rawLeading as NSString
        let leadingRange = NSRange(location: 0, length: nsLeading.length)
        guard let leadMatch = leadingKeywordPattern.firstMatch(in: rawLeading, range: leadingRange),
              leadMatch.numberOfRanges >= 3 else {
            return nil
        }

        // Reject "Supplementary Figure 3" / "Extended Data Fig. 3" without S-prefix, matching
        // FigureReference.parse's conservative rule.
        let qualifierRange = leadMatch.range(at: 1)
        if !isSupplementary, qualifierRange.location != NSNotFound {
            return nil
        }

        let keyword = nsLeading.substring(with: leadMatch.range(at: 2)).lowercased()
        let kind: FigureReference.Kind = keyword.hasPrefix("t") ? .table : .figure
        return FigureReference(kind: kind, number: number, isSupplementary: isSupplementary)
    }

    // Matches bare "3", "3a", "3(b)", "S2", "S2a" — never decimals ("3.2") or 4-digit years.
    // swiftlint:disable:next force_try
    private static let bareTokenPattern = try! NSRegularExpression(
        pattern: #"^((?-i:S))?(\d{1,3})(?:\([a-z]\)|(?-i:[a-z]))?$"#
    )

    // Matches trailing "Figure", "Fig.", "Figures 1 and", "Tables 1, 2, and", etc. at the end of
    // the leading context strip immediately to the left of a link.
    // swiftlint:disable:next force_try
    private static let leadingKeywordPattern = try! NSRegularExpression(
        pattern: #"(?i)(?:(supplement(?:ary|al)|extended\s+data)\s+)?\b(figures?|figs?\.?|tables?|tabs?\.?)(?:\s+(?:S?\d{1,3}(?:\([a-z]\)|[a-z])?\s*(?:,|and|&|–|-)\s*)*)?$"#
    )

    // MARK: - Smart crop geometry (pure, testable)

    /// Caption geometry on the target page, used to distinguish single-column vs full-width floats
    /// and to tell whether a hyperref destination landed above the figure (`hypcap`) or on the
    /// caption below it.
    struct CaptionLayout: Equatable, Sendable {
        let firstLineRect: CGRect
        let fullCaptionRect: CGRect
        let lineCount: Int
        let snippet: String
    }

    /// Compute the crop rectangle (in PDF page coordinates, Y increasing upwards) for a Figure or
    /// Table on `pageBounds`.
    static func cropRect(
        pageBounds: CGRect,
        kind: FigureReference.Kind,
        destinationPoint: CGPoint?,
        captionLayout: CaptionLayout?
    ) -> CGRect {
        let horizontal = horizontalRange(pageBounds: pageBounds, captionLayout: captionLayout)
        let vertical = verticalRange(
            pageBounds: pageBounds,
            kind: kind,
            destinationPoint: destinationPoint,
            captionLayout: captionLayout
        )

        let raw = CGRect(
            x: horizontal.lowerBound,
            y: vertical.lowerBound,
            width: max(40, horizontal.upperBound - horizontal.lowerBound),
            height: max(40, vertical.upperBound - vertical.lowerBound)
        )
        return raw.intersection(pageBounds)
    }

    private static func horizontalRange(
        pageBounds: CGRect,
        captionLayout: CaptionLayout?
    ) -> ClosedRange<CGFloat> {
        let outerInset = min(20, pageBounds.width * 0.04)
        let fullMinX = pageBounds.minX + outerInset
        let fullMaxX = pageBounds.maxX - outerInset

        guard let layout = captionLayout else {
            return fullMinX...fullMaxX
        }

        let midX = pageBounds.midX
        let capRect = layout.fullCaptionRect

        // Right-column float in a two-column paper: caption starts at or past the page center.
        if capRect.minX >= midX - 16 {
            return max(fullMinX, midX - 14)...fullMaxX
        }

        // Left-column float: caption wraps across 2+ lines and stays strictly in the left half.
        // Single-line captions stay full-width so a short centered/left-aligned caption under a
        // wide `figure*` never gets sliced in half.
        if layout.lineCount >= 2,
           capRect.maxX <= midX + 14,
           capRect.minX <= pageBounds.minX + pageBounds.width * 0.25 {
            return fullMinX...min(fullMaxX, midX + 14)
        }

        return fullMinX...fullMaxX
    }

    private static func verticalRange(
        pageBounds: CGRect,
        kind: FigureReference.Kind,
        destinationPoint: CGPoint?,
        captionLayout: CaptionLayout?
    ) -> ClosedRange<CGFloat> {
        let marginY = min(24, pageBounds.height * 0.03)
        let minY = pageBounds.minY + marginY
        let maxY = pageBounds.maxY - marginY
        let defaultSpan = pageBounds.height * 0.44

        // Validate destinationPoint: PDFKit uses kPDFDestinationUnspecifiedValue (~3.4e38) when
        // a destination omits X or Y.
        let validDestY: CGFloat? = destinationPoint.flatMap { pt in
            (pt.y.isFinite && pt.y >= pageBounds.minY - 40 && pt.y <= pageBounds.maxY + 40) ? pt.y : nil
        }

        if let layout = captionLayout {
            let capTop = layout.fullCaptionRect.maxY
            let capBottom = layout.fullCaptionRect.minY

            switch kind {
            case .figure:
                // Case A: `hypcap` placed the link destination clearly above the caption (top of
                // the figure float). We know both top and bottom bounds directly!
                if let destY = validDestY, destY > capTop + 44 {
                    let top = min(maxY, destY + 14)
                    let bottom = max(minY, capBottom - 16)
                    // Guard against degenerate huge gaps (e.g. destination at very top of page
                    // while figure is at very bottom).
                    if top - bottom <= pageBounds.height * 0.78 {
                        return bottom...top
                    }
                }
                // Case B: Standard LaTeX without `hypcap` (or selection-triggered preview):
                // figures sit ABOVE their caption.
                let bottom = max(minY, capBottom - 18)
                let top = min(maxY, capTop + defaultSpan)
                return bottom...max(bottom + 120, top)

            case .table:
                // If hyperref landed clearly above a bottom-captioned table, span between them.
                if let destY = validDestY, destY > capTop + 44 {
                    let top = min(maxY, destY + 14)
                    let bottom = max(minY, capBottom - 16)
                    if top - bottom <= pageBounds.height * 0.78 {
                        return bottom...top
                    }
                }
                // Standard academic tables place the caption ABOVE the table body.
                let top = min(maxY, capTop + 16)
                let bottom = max(minY, capBottom - defaultSpan)
                return min(bottom, top - 120)...top
            }
        }

        // Fallback when no caption line was matched on the target page: anchor around destY.
        if let destY = validDestY {
            switch kind {
            case .figure:
                // Could be top (hypcap) or bottom (caption); bias slightly upward while showing
                // enough below so either case remains legible.
                let top = min(maxY, destY + pageBounds.height * 0.32)
                let bottom = max(minY, destY - pageBounds.height * 0.22)
                return bottom...max(bottom + 120, top)
            case .table:
                let top = min(maxY, destY + 24)
                let bottom = max(minY, destY - defaultSpan)
                return min(bottom, top - 120)...top
            }
        }

        // Last resort: upper half of the page (where LaTeX `[t]` floats usually land).
        let bottom = max(minY, maxY - pageBounds.height * 0.52)
        return bottom...maxY
    }

    // MARK: - Target page inspection & rendering

    /// Build a preview for a clicked internal PDF link (`destination`) whose target page is known.
    @MainActor
    static func renderPreview(
        reference: FigureReference,
        destination: PDFDestination,
        in document: PDFDocument,
        backingScale: CGFloat = 2.0
    ) -> FigurePreviewContent? {
        guard let page = destination.page else { return nil }
        let pageIndex = document.index(for: page)
        guard pageIndex != NSNotFound else { return nil }
        return renderPreview(
            reference: reference,
            on: page,
            pageIndex: pageIndex,
            destination: destination,
            destinationPoint: destination.point,
            backingScale: backingScale
        )
    }

    /// Build a preview for a `PDFSelection` located by `FigureJumpService.locate`.
    @MainActor
    static func renderPreview(
        reference: FigureReference,
        selection: PDFSelection,
        in document: PDFDocument,
        backingScale: CGFloat = 2.0
    ) -> FigurePreviewContent? {
        guard let page = selection.pages.first else { return nil }
        let pageIndex = document.index(for: page)
        guard pageIndex != NSNotFound else { return nil }
        let bounds = selection.bounds(for: page)
        let dest = PDFDestination(page: page, at: CGPoint(x: bounds.minX, y: bounds.maxY + 40))
        return renderPreview(
            reference: reference,
            on: page,
            pageIndex: pageIndex,
            destination: dest,
            destinationPoint: CGPoint(x: bounds.minX, y: bounds.maxY),
            backingScale: backingScale
        )
    }

    @MainActor
    private static func renderPreview(
        reference: FigureReference,
        on page: PDFPage,
        pageIndex: Int,
        destination: PDFDestination?,
        destinationPoint: CGPoint?,
        backingScale: CGFloat
    ) -> FigurePreviewContent? {
        let pageBounds = page.bounds(for: .cropBox)
        guard pageBounds.width > 1, pageBounds.height > 1 else { return nil }

        let captionLayout = detectCaptionLayout(for: reference, on: page)
        let rect = cropRect(
            pageBounds: pageBounds,
            kind: reference.kind,
            destinationPoint: destinationPoint,
            captionLayout: captionLayout
        )

        guard let cropImage = renderRegion(rect, of: page, backingScale: backingScale) else {
            return nil
        }

        return FigurePreviewContent(
            reference: reference,
            pageIndex: pageIndex,
            cropImage: cropImage,
            cropRect: rect.intersection(pageBounds),
            fullPageImage: nil,
            destination: destination,
            captionSnippet: captionLayout?.snippet
        )
    }

    /// Render the full target page lazily when the user expands a figure preview to "整页".
    @MainActor
    static func renderFullPage(
        of page: PDFPage,
        backingScale: CGFloat = 2.0
    ) -> NSImage? {
        let pageBounds = page.bounds(for: .cropBox)
        guard pageBounds.width > 1, pageBounds.height > 1 else { return nil }
        return renderRegion(
            pageBounds,
            of: page,
            backingScale: backingScale,
            maxDimension: maxFullPagePixelDimension
        )
    }

    /// Locate the caption block (first line + up to 4 continuation lines) on the target page so
    /// crop geometry knows both exact vertical anchor and single- vs two-column width.
    @MainActor
    static func detectCaptionLayout(for reference: FigureReference, on page: PDFPage) -> CaptionLayout? {
        guard let text = page.string, !text.isEmpty else { return nil }
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        guard let match = reference.captionRegex.firstMatch(in: text, range: fullRange) else {
            return nil
        }

        // Expand from the matched label ("Figure 3.") through the end of the caption paragraph
        // (up to 4 lines or a blank line, capped at 360 UTF-16 chars).
        let start = match.range.location
        let firstLineEnd = lineEnd(in: nsText, from: start)
        let firstLineRange = NSRange(location: start, length: max(match.range.length, firstLineEnd - start))
        guard let firstSelection = page.selection(for: firstLineRange) else { return nil }
        let firstBounds = firstSelection.bounds(for: page)
        guard firstBounds.width > 1, firstBounds.height > 1 else { return nil }

        var captionEnd = firstLineEnd
        var lineCount = 1
        var cursor = firstLineEnd
        while lineCount < 4, cursor < nsText.length, captionEnd - start < 360 {
            // Skip single newline; stop on blank line (double newline).
            guard nsText.character(at: cursor) == 0x0A else { break }
            let nextStart = cursor + 1
            guard nextStart < nsText.length else { break }
            let nextEnd = lineEnd(in: nsText, from: nextStart)
            let lineText = nsText.substring(with: NSRange(location: nextStart, length: nextEnd - nextStart))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if lineText.isEmpty { break }

            // Stop if the next line jumped to a different column or far vertically (body text).
            let nextRange = NSRange(location: nextStart, length: nextEnd - nextStart)
            if let nextSel = page.selection(for: nextRange) {
                let nextBounds = nextSel.bounds(for: page)
                let verticalGap = firstBounds.minY - nextBounds.maxY
                if nextBounds.height > 0,
                   (abs(nextBounds.minX - firstBounds.minX) > 60 || verticalGap > firstBounds.height * 6) {
                    break
                }
            }
            captionEnd = nextEnd
            lineCount += 1
            cursor = nextEnd
        }

        let blockRange = NSRange(location: start, length: max(firstLineRange.length, captionEnd - start))
        let blockBounds = page.selection(for: blockRange)?.bounds(for: page) ?? firstBounds
        let snippet = TextCleaner.clean(nsText.substring(with: blockRange))

        return CaptionLayout(
            firstLineRect: firstBounds,
            fullCaptionRect: blockBounds.isEmpty ? firstBounds : blockBounds,
            lineCount: lineCount,
            snippet: snippet
        )
    }

    private static func lineEnd(in text: NSString, from start: Int) -> Int {
        var i = start
        while i < text.length {
            let c = text.character(at: i)
            if c == 0x0A || c == 0x0D { break }
            i += 1
        }
        return i
    }

    /// Render a region (in PDF page cropBox coordinates) to a crisp `NSImage` using
    /// `PDFPage.draw(with:to:)`
    /// (https://developer.apple.com/documentation/pdfkit/pdfpage/draw(with:to:)).
    /// The caller owns the page exclusively, either on main or in the isolated shelf renderer.
    static func renderRegion(
        _ region: CGRect,
        of page: PDFPage,
        backingScale: CGFloat = 2.0,
        maxDimension: CGFloat = maxPreviewPixelWidth
    ) -> NSImage? {
        let cropBox = page.bounds(for: .cropBox)
        let clamped = region.intersection(cropBox)
        guard clamped.width > 1, clamped.height > 1 else { return nil }

        // Render at high-DPI (at least 2× PDF points) while respecting the pixel budget.
        let targetScale = max(backingScale, 2.0)
        let display = clamped.applying(page.transform(for: .cropBox)).standardized
        let fitScale = min(maxDimension / display.width, maxDimension / display.height)
        let renderScale = min(targetScale, fitScale)
        let pixelWidth = max(1, Int((display.width * renderScale).rounded()))
        let pixelHeight = max(1, Int((display.height * renderScale).rounded()))

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: pixelWidth,
                  height: pixelHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))

        ctx.saveGState()
        ctx.scaleBy(x: CGFloat(pixelWidth) / display.width, y: CGFloat(pixelHeight) / display.height)
        // Match PDFPage.draw's crop offset and quarter-turn before clipping to the saved region.
        ctx.translateBy(x: -display.minX, y: -display.minY)
        page.draw(with: .cropBox, to: ctx)
        ctx.restoreGState()

        guard let cgImage = ctx.makeImage() else { return nil }
        return NSImage(cgImage: cgImage, size: display.size)
    }
}
