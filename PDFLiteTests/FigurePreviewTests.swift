import AppKit
import PDFKit
import XCTest

/// Unit and integration tests for Figure/Table floating preview:
/// - LaTeX `\cref` and `Figure~\ref{...}` link parsing (with leading context)
/// - Smart crop geometry (hypcap vs bottom-caption figures, top-caption tables, two-column floats)
/// - Crisp region rendering with non-zero cropBox origin verification
/// - Session lifecycle: unpinned auto-dismiss, pinned persistence across scroll/page turns, jump
@MainActor
final class FigurePreviewTests: XCTestCase {
    private var directory: URL!
    private var sessions: [DocumentSession] = []

    override func setUp() async throws {
        directory = try PaperFixtures.makeTempDirectory()
    }

    override func tearDown() async throws {
        for session in sessions {
            session.closeDocument()
            DocumentOpener.unregister(session)
        }
        sessions = []
        try FileManager.default.removeItem(at: directory)
    }

    // MARK: - Link Recognition

    func testParseLinkReferenceHandlesCrefAndBareNumberLatexLinks() {
        // \cref style: keyword inside the link itself.
        XCTAssertEqual(
            FigurePreviewService.parseLinkReference(linkText: "Figure 3", leadingContext: nil),
            FigureReference(kind: .figure, number: 3)
        )
        XCTAssertEqual(
            FigurePreviewService.parseLinkReference(linkText: "Tab. 2", leadingContext: nil),
            FigureReference(kind: .table, number: 2)
        )

        // Figure~\ref style: link only covers the number, keyword sits to the left.
        XCTAssertEqual(
            FigurePreviewService.parseLinkReference(linkText: "3", leadingContext: "as shown in Figure"),
            FigureReference(kind: .figure, number: 3)
        )
        XCTAssertEqual(
            FigurePreviewService.parseLinkReference(linkText: "4a", leadingContext: "see Fig."),
            FigureReference(kind: .figure, number: 4)
        )
        XCTAssertEqual(
            FigurePreviewService.parseLinkReference(linkText: "2(b)", leadingContext: "in Figures 1 and"),
            FigureReference(kind: .figure, number: 2)
        )
        XCTAssertEqual(
            FigurePreviewService.parseLinkReference(linkText: "S3", leadingContext: "Supplementary Fig."),
            FigureReference(kind: .figure, number: 3, isSupplementary: true)
        )
        XCTAssertEqual(
            FigurePreviewService.parseLinkReference(linkText: "5", leadingContext: "reported in Table"),
            FigureReference(kind: .table, number: 5)
        )
    }

    func testParseLinkReferenceRejectsSectionsCitationsAndNonFigures() {
        XCTAssertNil(FigurePreviewService.parseLinkReference(linkText: "3", leadingContext: "see Section"))
        XCTAssertNil(FigurePreviewService.parseLinkReference(linkText: "3", leadingContext: "in Eq. ("))
        XCTAssertNil(FigurePreviewService.parseLinkReference(linkText: "[12]", leadingContext: "prior work"))
        XCTAssertNil(FigurePreviewService.parseLinkReference(linkText: "3.2", leadingContext: "Figure"))
        XCTAssertNil(FigurePreviewService.parseLinkReference(linkText: "2024", leadingContext: "Figure"))
        XCTAssertNil(FigurePreviewService.parseLinkReference(linkText: "3", leadingContext: "Supplementary Figure"))
        XCTAssertNil(FigurePreviewService.parseLinkReference(linkText: "3", leadingContext: nil))
    }

    // MARK: - Smart Crop Geometry

    func testCropRectUsesExactVerticalSpanWhenHypcapLandsAboveFigureCaption() {
        let page = CGRect(x: 0, y: 0, width: 612, height: 792)
        let caption = FigurePreviewService.CaptionLayout(
            firstLineRect: CGRect(x: 60, y: 420, width: 490, height: 14),
            fullCaptionRect: CGRect(x: 60, y: 400, width: 490, height: 34),
            lineCount: 2,
            snippet: "Figure 1. Architecture overview."
        )
        // hypcap destination sits at top of the figure float (y = 700), well above caption (y = 434).
        let crop = FigurePreviewService.cropRect(
            pageBounds: page,
            kind: .figure,
            destinationPoint: CGPoint(x: 60, y: 700),
            captionLayout: caption
        )

        XCTAssertGreaterThanOrEqual(crop.maxY, 700)
        XCTAssertLessThanOrEqual(crop.minY, 400)
        XCTAssertLessThan(crop.height, 400, "Should tightly wrap the hypcap figure instead of the whole page")
    }

    func testCropRectGoesUpForFigureWithoutHypcapAndDownForTable() {
        let page = CGRect(x: 0, y: 0, width: 612, height: 792)
        let midCaption = FigurePreviewService.CaptionLayout(
            firstLineRect: CGRect(x: 60, y: 400, width: 490, height: 14),
            fullCaptionRect: CGRect(x: 60, y: 386, width: 490, height: 28),
            lineCount: 2,
            snippet: "Figure 2 / Table 2"
        )

        let figCrop = FigurePreviewService.cropRect(
            pageBounds: page,
            kind: .figure,
            destinationPoint: CGPoint(x: 60, y: 414),
            captionLayout: midCaption
        )
        XCTAssertGreaterThan(figCrop.maxY, 650, "Figure crop must extend upward above its caption")
        XCTAssertGreaterThan(figCrop.minY, 350, "Figure crop should not waste space below its caption")

        let tabCrop = FigurePreviewService.cropRect(
            pageBounds: page,
            kind: .table,
            destinationPoint: CGPoint(x: 60, y: 414),
            captionLayout: midCaption
        )
        XCTAssertLessThan(tabCrop.minY, 150, "Table crop must extend downward below its caption")
        XCTAssertLessThan(tabCrop.maxY, 450, "Table crop should anchor near its top caption")
    }

    func testCropRectDetectsTwoColumnRightAndLeftFloatsWithoutSlicingWideFigures() {
        let page = CGRect(x: 0, y: 0, width: 600, height: 800)

        let rightColCaption = FigurePreviewService.CaptionLayout(
            firstLineRect: CGRect(x: 312, y: 450, width: 240, height: 12),
            fullCaptionRect: CGRect(x: 312, y: 434, width: 240, height: 28),
            lineCount: 2,
            snippet: "Figure 3."
        )
        let rightCrop = FigurePreviewService.cropRect(
            pageBounds: page, kind: .figure, destinationPoint: nil, captionLayout: rightColCaption
        )
        XCTAssertGreaterThanOrEqual(rightCrop.minX, 280, "Right-column float crops to the right half")

        let leftColCaption = FigurePreviewService.CaptionLayout(
            firstLineRect: CGRect(x: 48, y: 450, width: 230, height: 12),
            fullCaptionRect: CGRect(x: 48, y: 434, width: 230, height: 28),
            lineCount: 2,
            snippet: "Figure 4."
        )
        let leftCrop = FigurePreviewService.cropRect(
            pageBounds: page, kind: .figure, destinationPoint: nil, captionLayout: leftColCaption
        )
        XCTAssertLessThanOrEqual(leftCrop.maxX, 320, "Multi-line left-column float crops to the left half")

        // Single-line short caption could belong to a wide full-width `figure*` — stay full width.
        let singleLineShort = FigurePreviewService.CaptionLayout(
            firstLineRect: CGRect(x: 48, y: 450, width: 160, height: 12),
            fullCaptionRect: CGRect(x: 48, y: 450, width: 160, height: 12),
            lineCount: 1,
            snippet: "Figure 1: Overview."
        )
        let wideCrop = FigurePreviewService.cropRect(
            pageBounds: page, kind: .figure, destinationPoint: nil, captionLayout: singleLineShort
        )
        XCTAssertGreaterThan(wideCrop.width, 500, "Single-line caption must not risk slicing a wide figure*")
    }

    // MARK: - Region Rendering With Non-Zero CropBox

    func testRenderRegionDrawsContentAccuratelyWithNonZeroCropBoxOrigin() throws {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        var mediaBox = CGRect(x: 0, y: 0, width: 600, height: 800)
        var cropBox = CGRect(x: 40, y: 50, width: 520, height: 700)
        let pageInfo: [CFString: Any] = [
            kCGPDFContextMediaBox: Data(bytes: &mediaBox, count: MemoryLayout<CGRect>.size),
            kCGPDFContextCropBox: Data(bytes: &cropBox, count: MemoryLayout<CGRect>.size)
        ]
        let ctx = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &mediaBox, nil))
        ctx.beginPDFPage(pageInfo as CFDictionary)
        // Draw a dark blue rectangle inside the cropBox at page coords (120, 420, 200, 120).
        ctx.setFillColor(NSColor.systemBlue.cgColor)
        ctx.fill(CGRect(x: 120, y: 420, width: 200, height: 120))
        ctx.endPDFPage()
        ctx.closePDF()

        let doc = try XCTUnwrap(PDFDocument(data: data as Data))
        let page = try XCTUnwrap(doc.page(at: 0))

        let image = try XCTUnwrap(
            FigurePreviewService.renderRegion(CGRect(x: 100, y: 400, width: 240, height: 160), of: page)
        )
        let cgImage = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertGreaterThan(cgImage.width, 200)
        XCTAssertTrue(containsNonWhitePixel(cgImage), "Cropped render must capture the blue figure block")
        for angle in [90, 180, 270] {
            page.rotation = angle
            let rotated = try XCTUnwrap(FigurePreviewService.renderRegion(
                CGRect(x: 130, y: 430, width: 180, height: 100), of: page
            ))
            XCTAssertEqual(rotated.size.width, angle == 180 ? 180 : 100, accuracy: 0.01)
            let pixels = try XCTUnwrap(rotated.cgImage(forProposedRect: nil, context: nil, hints: nil))
            XCTAssertTrue(containsNonWhitePixel(pixels), "Crop missed the target at \(angle)°")
        }
    }

    private func containsNonWhitePixel(_ image: CGImage) -> Bool {
        let w = image.width
        let h = image.height
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &bytes,
                  width: w,
                  height: h,
                  bitsPerComponent: 8,
                  bytesPerRow: w * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return false }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        for i in stride(from: 0, to: bytes.count, by: 4) {
            if bytes[i] < 240 || bytes[i + 1] < 240 || bytes[i + 2] < 240 {
                return true
            }
        }
        return false
    }

    // MARK: - Session Lifecycle (Preview, Pin, Full-Page, Jump)

    func testFigurePreviewPinKeepsCardOpenAcrossScrollAndPageTurns() async throws {
        let doc = try PaperFixtures.makeDocument(pages: [
            ["Introduction", "As illustrated in Figure 1."],
            ["Figure 1. System overview diagram."],
            ["Experiments", "Additional prose."]
        ], in: directory)
        let url = try XCTUnwrap(doc.documentURL)

        let db = Database(url: directory.appendingPathComponent("fig.sqlite"))
        let session = DocumentSession(
            documentRepository: DocumentRepository(database: db),
            annotationRepository: AnnotationRepository(database: db),
            translationRepository: TranslationRepository(database: db),
            didOpenDocument: { _ in }
        )
        sessions.append(session)
        session.openDocument(url: url)

        let deadline = ContinuousClock.now + .seconds(5)
        while !session.hasDocument, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let loadedDoc = try XCTUnwrap(session.document)
        let targetPage = try XCTUnwrap(loadedDoc.page(at: 1))
        let dest = PDFDestination(page: targetPage, at: CGPoint(x: 40, y: 760))
        let ref = FigureReference(kind: .figure, number: 1)
        let anchor = NSRect(x: 200, y: 300, width: 60, height: 14)

        // Unpinned: scrolling dismisses it.
        XCTAssertTrue(session.requestFigurePreview(reference: ref, destination: dest, anchor: anchor))
        XCTAssertNotNil(session.figurePreview)
        XCTAssertFalse(session.figurePreview?.isPinned ?? true)
        session.handleScrollActivity()
        XCTAssertNil(session.figurePreview, "Unpinned preview must dismiss on scroll")

        // Pinned: survives scrolling and page turns, and supports toggling full-page view.
        XCTAssertTrue(session.requestFigurePreview(reference: ref, destination: dest, anchor: anchor))
        session.toggleFigurePreviewPin()
        XCTAssertTrue(session.figurePreview?.isPinned == true)
        session.toggleFigurePreviewFullPage()
        XCTAssertTrue(session.figurePreview?.showsFullPage == true)

        session.handleScrollActivity()
        session.handlePageChanged(to: 2)
        XCTAssertNotNil(session.figurePreview, "Pinned figure preview must stay visible while reading")

        // Closing document always clears even a pinned preview.
        session.closeDocument()
        XCTAssertNil(session.figurePreview)
    }

    func testPreviewCurrentFigureLocatesCaptionAndOpensFloatingPreview() async throws {
        let doc = try PaperFixtures.makeDocument(pages: [
            ["Introduction", "See Table 2 for benchmarks."],
            ["Results", "Table 2. Main benchmark comparison."]
        ], in: directory)
        let url = try XCTUnwrap(doc.documentURL)

        let db = Database(url: directory.appendingPathComponent("fig-sel.sqlite"))
        let session = DocumentSession(
            documentRepository: DocumentRepository(database: db),
            annotationRepository: AnnotationRepository(database: db),
            translationRepository: TranslationRepository(database: db),
            didOpenDocument: { _ in }
        )
        sessions.append(session)
        session.openDocument(url: url)

        let deadline = ContinuousClock.now + .seconds(5)
        while !session.hasDocument, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let page0 = try XCTUnwrap(session.document?.page(at: 0))
        session.handleSelectionChanged(SelectionSnapshot(
            pages: [PageSelection(pageIndex: 0, page: page0, lineRects: [CGRect(x: 40, y: 700, width: 60, height: 14)], text: "Table 2")],
            rawText: "Table 2"
        ))

        session.previewCurrentFigure()
        let previewDeadline = ContinuousClock.now + .seconds(5)
        while session.figurePreview == nil, ContinuousClock.now < previewDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        let preview = try XCTUnwrap(session.figurePreview)
        XCTAssertEqual(preview.content.reference, FigureReference(kind: .table, number: 2))
        XCTAssertEqual(preview.content.pageIndex, 1)
    }
}
