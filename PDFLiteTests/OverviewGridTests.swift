import AppKit
import PDFKit
import XCTest

@MainActor
final class OverviewGridTests: XCTestCase {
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

    private func makeSession() -> DocumentSession {
        let db = Database(url: directory.appendingPathComponent(UUID().uuidString + ".sqlite"))
        let session = DocumentSession(
            documentRepository: DocumentRepository(database: db),
            annotationRepository: AnnotationRepository(database: db),
            translationRepository: TranslationRepository(database: db),
            didOpenDocument: { _ in }
        )
        sessions.append(session)
        return session
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(predicate(), "Timed out waiting for reader state")
    }

    // MARK: - OverviewGridLayout math

    func testThresholdsHaveHysteresisAcrossWindowWidths() {
        for width in [760.0, 1280.0, 1800.0, 2560.0] as [CGFloat] {
            let enter = OverviewGridLayout.enterThresholdScale(viewportWidth: width, pageWidth: 612)
            let exit = OverviewGridLayout.exitThresholdScale(viewportWidth: width, pageWidth: 612)
            XCTAssertGreaterThan(exit, enter, "Exit threshold must exceed enter threshold (width=\(width))")
            XCTAssertGreaterThanOrEqual(enter, 0.28)
            XCTAssertLessThanOrEqual(enter, 0.72)
        }
    }

    func testColumnCountIncreasesMonotonicallyAsScaleDecreases() {
        let viewportWidth: CGFloat = 1280
        let pageWidth: CGFloat = 612
        let scales: [CGFloat] = [0.60, 0.45, 0.35, 0.26, 0.18]
        let counts = scales.map {
            OverviewGridLayout.columnCount(forScale: $0, viewportWidth: viewportWidth, pageWidth: pageWidth)
        }
        XCTAssertEqual(counts.first, 3)
        XCTAssertGreaterThan(counts.last ?? 0, counts.first ?? 0)
        for pair in zip(counts, counts.dropFirst()) {
            XCTAssertLessThanOrEqual(pair.0, pair.1)
        }
        XCTAssertLessThanOrEqual(counts.last ?? 0, OverviewGridLayout.maxColumns)
    }

    func testQuantizedPixelWidthsReuseStableBuckets() {
        XCTAssertEqual(OverviewGridLayout.quantizedRenderPixelWidth(cardPointWidth: 100, backingScale: 2), 240)
        XCTAssertEqual(OverviewGridLayout.quantizedRenderPixelWidth(cardPointWidth: 150, backingScale: 2), 360)
        XCTAssertEqual(OverviewGridLayout.quantizedRenderPixelWidth(cardPointWidth: 250, backingScale: 2), 520)
        XCTAssertEqual(OverviewGridLayout.quantizedRenderPixelWidth(cardPointWidth: 600, backingScale: 2), 960)
    }

    // MARK: - PageGridRenderer

    func testRendererProducesAndCachesImagesAndClearsCache() async throws {
        let doc = try PaperFixtures.makeDocument(
            pages: (0..<6).map { ["Page \($0 + 1)", "Overview card content"] },
            in: directory
        )
        let renderer = PageGridRenderer()
        renderer.attach(url: doc.documentURL, document: doc)

        let first = await renderer.image(forPage: 2, pixelWidth: 360)
        XCTAssertNotNil(first)
        let cached = renderer.cachedImage(pageIndex: 2, pixelWidth: 360)
        XCTAssertTrue(first === cached, "Second lookup must return the cached NSImage instance")

        renderer.clearCache()
        XCTAssertNil(renderer.cachedImage(pageIndex: 2, pixelWidth: 360))
    }

    func testRendererRespectsRotatedPageDimensions() throws {
        let url = directory.appendingPathComponent("rotated.pdf")
        var box = CGRect(x: 0, y: 0, width: 400, height: 600)
        let ctx = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        ctx.beginPDFPage([kCGPDFContextMediaBox as String: Data(bytes: &box, count: MemoryLayout<CGRect>.size)] as CFDictionary)
        ctx.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        ctx.fill(CGRect(x: 40, y: 40, width: 320, height: 520))
        ctx.endPDFPage()
        ctx.closePDF()

        let doc = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(doc.page(at: 0))
        page.rotation = 90
        let cgPage = try XCTUnwrap(page.pageRef)
        let rendered = try XCTUnwrap(PageGridRenderer.render(cgPage: cgPage, targetPixelWidth: 360))
        // A 400×600 portrait page rotated 90° must render as a 600×400 landscape image.
        XCTAssertEqual(rendered.image.size.width, 600, accuracy: 0.5)
        XCTAssertEqual(rendered.image.size.height, 400, accuracy: 0.5)
        XCTAssertGreaterThan(rendered.cost, 0)
    }

    // MARK: - DocumentSession multi-column overview lifecycle

    func testZoomOutEntersOverviewAndClickSelectsPageAndRestoresScale() async throws {
        let doc = try PaperFixtures.makeDocument(
            pages: (0..<12).map { ["Section \($0 + 1)", "Body text on page \($0 + 1)."] },
            in: directory
        )
        let url = try XCTUnwrap(doc.documentURL)
        let session = makeSession()
        session.openDocument(url: url)
        try await waitUntil { session.hasDocument }

        let view = ReaderPDFView(frame: CGRect(x: 0, y: 0, width: 1280, height: 800))
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.document = session.document
        view.displayMode = .singlePageContinuous
        view.autoScales = false
        view.scaleFactor = 1.6
        view.layoutSubtreeIfNeeded()
        session.pdfView = view
        session.restoreBridgeIfNeeded(in: view)
        view.autoScales = false
        view.scaleFactor = 1.6

        // Enter via zoom-out trigger preserving 1.6 pre-gesture scale.
        session.enterOverviewFromZoom(OverviewZoomTrigger(
            viewportWidth: 1280,
            targetScale: 0.55,
            preGestureScale: 1.6,
            preGestureAutoScales: false
        ))
        XCTAssertTrue(session.isOverviewGridActive)
        XCTAssertEqual(session.layoutSelection, .multiColumn)
        XCTAssertGreaterThanOrEqual(session.overviewColumnCount, 3)

        // Zoom out further via command-scroll -> more columns.
        let initialCols = session.overviewColumnCount
        session.adjustOverviewZoom(commandScrollDelta: -220, hoveredPageIndex: 5, viewportWidth: 1280)
        XCTAssertGreaterThan(session.overviewColumnCount, initialCols)

        // Single-click page 7 -> exits overview, jumps to page 7, restores 1.6 scale, records back history.
        session.exitOverview(selectingPage: 7, restorePreOverviewScale: true)
        XCTAssertFalse(session.isOverviewGridActive)
        XCTAssertEqual(session.currentPageIndex, 7)
        XCTAssertEqual(view.scaleFactor, 1.6, accuracy: 0.05)
        XCTAssertTrue(session.navigation.canGoBack)
        XCTAssertEqual(session.layoutSelection, .singlePageContinuous)
    }

    func testZoomInFromOverviewExitsOntoHoveredPage() async throws {
        let doc = try PaperFixtures.makeDocument(
            pages: (0..<10).map { ["Page \($0 + 1)"] },
            in: directory
        )
        let session = makeSession()
        session.openDocument(url: try XCTUnwrap(doc.documentURL))
        try await waitUntil { session.hasDocument }

        let view = ReaderPDFView(frame: CGRect(x: 0, y: 0, width: 1280, height: 800))
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.document = session.document
        view.layoutSubtreeIfNeeded()
        session.pdfView = view

        session.enterOverviewManually()
        XCTAssertTrue(session.isOverviewGridActive)

        // Wait past the 180ms entry hysteresis cooldown, then pinch-zoom strongly in while hovering page 4.
        try await Task.sleep(for: .milliseconds(210))
        session.adjustOverviewZoom(magnification: 1.2, hoveredPageIndex: 4, viewportWidth: 1280)

        XCTAssertFalse(session.isOverviewGridActive)
        XCTAssertEqual(session.currentPageIndex, 4)
    }

    func testTwoPageDocumentDoesNotAutoEnterOverviewOnZoomOut() async throws {
        let doc = try PaperFixtures.makeDocument(pages: [["Page 1"], ["Page 2"]], in: directory)
        let session = makeSession()
        session.openDocument(url: try XCTUnwrap(doc.documentURL))
        try await waitUntil { session.hasDocument }

        session.enterOverviewFromZoom(OverviewZoomTrigger(
            viewportWidth: 1280,
            targetScale: 0.35,
            preGestureScale: 1.0,
            preGestureAutoScales: false
        ))
        XCTAssertFalse(session.isOverviewGridActive, "Auto-overview requires at least 3 pages")

        // Manual toggle still works on a 2-page PDF.
        session.layoutSelection = .multiColumn
        XCTAssertTrue(session.isOverviewGridActive)
    }

    func testFigurePreviewRendersFullPageLazilyOnDemand() async throws {
        let doc = try PaperFixtures.makeDocument(pages: [
            ["See Figure 1."],
            ["Figure 1. Architecture."]
        ], in: directory)
        let session = makeSession()
        session.openDocument(url: try XCTUnwrap(doc.documentURL))
        try await waitUntil { session.hasDocument }

        let targetPage = try XCTUnwrap(session.document?.page(at: 1))
        let dest = PDFDestination(page: targetPage, at: CGPoint(x: 40, y: 760))
        let ok = session.requestFigurePreview(
            reference: FigureReference(kind: .figure, number: 1),
            destination: dest,
            anchor: NSRect(x: 200, y: 300, width: 60, height: 14)
        )
        XCTAssertTrue(ok)
        XCTAssertNil(session.figurePreview?.content.fullPageImage,
                     "Full-page image should stay unrendered until the user asks for 整页")

        session.toggleFigurePreviewFullPage()
        XCTAssertNotNil(session.figurePreview?.content.fullPageImage,
                        "Toggling 整页 must lazily render the full page image")
    }

    func testLayerZoomTransformKeepsCursorAnchorStationary() {
        // AppKit layer-backed views align `layer.bounds` and sublayer frames directly with
        // `view.bounds` (never Y-inverting by `viewBounds.height - y`). Scaling around an
        // arbitrary point on a tall multi-page document must keep that exact point invariant.
        let viewBounds = CGRect(x: 0, y: 0, width: 1000, height: 8000)
        let anchorInView = NSPoint(x: 340, y: 2650)
        let scale: CGFloat = 2.5

        for (viewFlipped, layerFlipped) in [(true, true), (true, false), (false, false)] {
            let transform = ReaderPDFView.layerZoomTransform(
                scale: scale,
                anchorInViewBounds: anchorInView,
                viewBounds: viewBounds,
                viewIsFlipped: viewFlipped,
                layerBounds: viewBounds,
                layerAnchorPoint: CGPoint(x: 0, y: 0),
                layerIsGeometryFlipped: layerFlipped
            )
            // Apply row-vector CoreAnimation transform [x, y, 0, 1] * M:
            let mappedX = anchorInView.x * transform.m11 + anchorInView.y * transform.m21 + transform.m41
            let mappedY = anchorInView.x * transform.m12 + anchorInView.y * transform.m22 + transform.m42
            XCTAssertEqual(mappedX, anchorInView.x, accuracy: 0.001)
            XCTAssertEqual(mappedY, anchorInView.y, accuracy: 0.001)

            // A point 10pt to the right should move to 10 * scale = 25pt to the right.
            let neighborX = (anchorInView.x + 10) * transform.m11 + anchorInView.y * transform.m21 + transform.m41
            XCTAssertEqual(neighborX, anchorInView.x + 10 * scale, accuracy: 0.001)
        }
    }

    func testZoomedTrackpadScrollPreservesDocumentReadingPace() {
        // At 1× and 2× zoom, vertical document travel stays identical (no 2× slowdown after zoom).
        let at1x = ReaderPDFView.documentScrollDelta(
            deltaX: 0, deltaY: -100, magnification: 1.0, scrollSpeed: 1.0, clipIsFlipped: true
        )
        let at2x = ReaderPDFView.documentScrollDelta(
            deltaX: 0, deltaY: -100, magnification: 2.0, scrollSpeed: 1.0, clipIsFlipped: true
        )
        let at4x = ReaderPDFView.documentScrollDelta(
            deltaX: 0, deltaY: -100, magnification: 4.0, scrollSpeed: 1.0, clipIsFlipped: true
        )
        XCTAssertEqual(at1x.y, 100, accuracy: 0.01)
        XCTAssertEqual(at2x.y, 100, accuracy: 0.01, "2× zoom must not cut vertical document travel in half")
        XCTAssertEqual(at4x.y, 62.5, accuracy: 0.01, "Extreme zoom caps screen boost at 2.5× for control")

        // Horizontal panning uses a gentler boost than vertical scrolling when zoomed in.
        let horiz2x = ReaderPDFView.documentScrollDelta(
            deltaX: -100, deltaY: 0, magnification: 2.0, scrollSpeed: 1.0, clipIsFlipped: true
        )
        XCTAssertGreaterThan(horiz2x.x, 50)
        XCTAssertLessThan(horiz2x.x, 100)
    }

    func testVelocityBasedScrollMultiplierKeepsSlowPreciseAndAcceleratesFastFlicks() {
        // At 1× setting, multiplier stays 1× regardless of flick speed.
        XCTAssertEqual(ReaderPDFView.effectiveScrollMultiplier(maxSpeed: 1.0, velocityPointsPerSecond: 100), 1.0, accuracy: 0.001)
        XCTAssertEqual(ReaderPDFView.effectiveScrollMultiplier(maxSpeed: 1.0, velocityPointsPerSecond: 3000), 1.0, accuracy: 0.001)

        // At 3× setting: slow careful reading stays at 1×, medium ramps smoothly, fast hits 3×.
        let slow = ReaderPDFView.effectiveScrollMultiplier(maxSpeed: 3.0, velocityPointsPerSecond: 150)
        let gentle = ReaderPDFView.effectiveScrollMultiplier(maxSpeed: 3.0, velocityPointsPerSecond: 500)
        let medium = ReaderPDFView.effectiveScrollMultiplier(maxSpeed: 3.0, velocityPointsPerSecond: 900)
        let fast = ReaderPDFView.effectiveScrollMultiplier(maxSpeed: 3.0, velocityPointsPerSecond: 1600)
        let extreme = ReaderPDFView.effectiveScrollMultiplier(maxSpeed: 3.0, velocityPointsPerSecond: 4000)

        XCTAssertEqual(slow, 1.0, accuracy: 0.001)
        XCTAssertGreaterThan(gentle, 1.0)
        XCTAssertLessThan(gentle, medium)
        XCTAssertLessThan(medium, fast)
        XCTAssertEqual(fast, 3.0, accuracy: 0.001)
        XCTAssertEqual(extreme, 3.0, accuracy: 0.001, "Multiplier must cap at configured maxSpeed")
    }

    func testScrollVelocityTrackerIsRefreshRateInvariantAndPreservesMomentumHandoff() {
        var tracker60 = ScrollVelocityTracker()
        var tracker120 = ScrollVelocityTracker()

        // Both simulate an identical 2000 pt/s flick after a slow start over the same elapsed time.
        _ = tracker60.sample(deltaX: 0, deltaY: -2, timestamp: 10.0, phase: .began, momentumPhase: [])
        _ = tracker120.sample(deltaX: 0, deltaY: -2, timestamp: 10.0, phase: .began, momentumPhase: [])

        var v60: CGFloat = 0
        for step in 1...4 {
            let t = 10.0 + Double(step) * (1.0 / 60.0)
            v60 = tracker60.sample(deltaX: 0, deltaY: -2000.0 / 60.0, timestamp: t, phase: .changed, momentumPhase: [])
        }
        var v120: CGFloat = 0
        for step in 1...8 {
            let t = 10.0 + Double(step) * (1.0 / 120.0)
            v120 = tracker120.sample(deltaX: 0, deltaY: -2000.0 / 120.0, timestamp: t, phase: .changed, momentumPhase: [])
        }

        XCTAssertGreaterThan(v60, 1500)
        XCTAssertEqual(v60, v120, accuracy: 80, "60 Hz and 120 Hz must track the same physical speed")

        // Finger-lift zero-delta `.ended` tick must not erase velocity right before momentum begins.
        let atLift = tracker120.sample(deltaX: 0, deltaY: 0, timestamp: 10.0 + 9.0 / 120.0, phase: .ended, momentumPhase: [])
        XCTAssertEqual(atLift, v120, accuracy: 0.01)

        // Momentum end resets state cleanly.
        _ = tracker120.sample(deltaX: 0, deltaY: 0, timestamp: 10.0 + 10.0 / 120.0, phase: [], momentumPhase: .ended)
        XCTAssertEqual(tracker120.smoothedVelocity, 0, accuracy: 0.001)
    }

    func testPredominantAxisDampingSuppressesVerticalFlickWobble() {
        XCTAssertEqual(ReaderPDFView.dampedHorizontalDelta(deltaX: 1.5, deltaY: -20), 0, accuracy: 0.001)
        XCTAssertEqual(ReaderPDFView.dampedHorizontalDelta(deltaX: -10, deltaY: -12), -10, accuracy: 0.001)
        XCTAssertEqual(ReaderPDFView.dampedHorizontalDelta(deltaX: -6, deltaY: -2), -6, accuracy: 0.001)
    }

    func testScrollInterceptionPassesThroughAtNative1xAndConsumesAtBoostedSpeed() throws {
        let doc = PDFDocument()
        for i in 0..<6 {
            doc.insert(PDFPage(), at: i)
        }
        let view = ReaderPDFView(frame: CGRect(x: 0, y: 0, width: 600, height: 800))
        let window = NSWindow(
            contentRect: view.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        view.document = doc
        window.contentView = view
        view.layoutSubtreeIfNeeded()

        let cgEvent = try XCTUnwrap(
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -40, wheel2: 0, wheel3: 0)
        )
        cgEvent.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        let nsEvent = try XCTUnwrap(NSEvent(cgEvent: cgEvent))

        view.cachedScrollSpeed = 1.0
        XCTAssertFalse(view.handleScrollWheelEvent(nsEvent), "Native 1× unzoomed scroll must pass through to PDFScrollView")

        let scrollView = try XCTUnwrap(view.scrollViewForObservation)
        let originBefore = scrollView.contentView.bounds.origin.y
        view.cachedScrollSpeed = 3.0
        XCTAssertTrue(view.handleScrollWheelEvent(nsEvent), "Boosted 3× precise scroll must be intercepted")
        let originAfter = scrollView.contentView.bounds.origin.y
        XCTAssertGreaterThan(originAfter - originBefore, 60, "Fast 3× scroll must advance well beyond 1× 40pt delta")
    }

    func testLiveZoomTransformStatePreservesArbitraryCursorAndPanInvariants() {
        var state = LiveZoomTransformState(baseScale: 1.0, initialAnchor: CGPoint(x: 200, y: 300))

        // Helper mapping a pre-zoom view-space point `q` to its current visual position.
        func visual(_ q: CGPoint, under s: LiveZoomTransformState) -> CGPoint {
            CGPoint(
                x: s.initialAnchor.x + s.factor * (q.x - s.initialAnchor.x) + s.pan.x,
                y: s.initialAnchor.y + s.factor * (q.y - s.initialAnchor.y) + s.pan.y
            )
        }

        // 1. Pinch 1.5× around initial anchor (200, 300) → anchor stays fixed.
        state.applyScaleStep(1.5, around: CGPoint(x: 200, y: 300), minFactor: 0.25, maxFactor: 8.0)
        XCTAssertEqual(state.factor, 1.5, accuracy: 0.0001)
        XCTAssertEqual(state.pan.x, 0, accuracy: 0.0001)
        XCTAssertEqual(state.pan.y, 0, accuracy: 0.0001)

        // 2. Simultaneous pan by (+30, -45) → initial anchor visually moves to (230, 255).
        state.applyPan(dx: 30, dy: -45)
        XCTAssertEqual(state.targetAnchorInView.x, 230, accuracy: 0.0001)
        XCTAssertEqual(state.targetAnchorInView.y, 255, accuracy: 0.0001)

        // 3. Move cursor to a NEW point C = (420, 180) and pinch 1.4× again.
        //    Whatever document point was visually under C before step 3 MUST stay at C after step 3.
        let cursor = CGPoint(x: 420, y: 180)
        let preZoomPointUnderCursor = CGPoint(
            x: state.initialAnchor.x + (cursor.x - state.initialAnchor.x - state.pan.x) / state.factor,
            y: state.initialAnchor.y + (cursor.y - state.initialAnchor.y - state.pan.y) / state.factor
        )
        state.applyScaleStep(1.4, around: cursor, minFactor: 0.25, maxFactor: 8.0)

        let afterCursor = visual(preZoomPointUnderCursor, under: state)
        XCTAssertEqual(afterCursor.x, cursor.x, accuracy: 0.001)
        XCTAssertEqual(afterCursor.y, cursor.y, accuracy: 0.001)
        XCTAssertEqual(state.factor, 2.1, accuracy: 0.0001)

        // And `targetAnchorInView` still equals `visual(initialAnchor)`.
        let anchorAfter = visual(state.initialAnchor, under: state)
        XCTAssertEqual(state.targetAnchorInView.x, anchorAfter.x, accuracy: 0.001)
        XCTAssertEqual(state.targetAnchorInView.y, anchorAfter.y, accuracy: 0.001)
    }

    func testLayerZoomTransformMapsAnchorToPannedTarget() {
        let viewBounds = CGRect(x: 0, y: 0, width: 620, height: 4000)
        let anchor = NSPoint(x: 180, y: 500)
        let target = NSPoint(x: 215, y: 440)
        let scale: CGFloat = 1.8

        let t = ReaderPDFView.layerZoomTransform(
            scale: scale,
            anchorInViewBounds: anchor,
            targetInViewBounds: target,
            viewBounds: viewBounds,
            viewIsFlipped: true,
            layerBounds: viewBounds,
            layerAnchorPoint: .zero,
            layerIsGeometryFlipped: false
        )

        let mappedX = anchor.x * t.m11 + anchor.y * t.m21 + t.m41
        let mappedY = anchor.x * t.m12 + anchor.y * t.m22 + t.m42
        XCTAssertEqual(mappedX, target.x, accuracy: 0.001)
        XCTAssertEqual(mappedY, target.y, accuracy: 0.001)

        // Neighbor +10pt right of anchor maps to target.x + 10 * scale.
        let neighborX = (anchor.x + 10) * t.m11 + anchor.y * t.m21 + t.m41
        XCTAssertEqual(neighborX, target.x + 10 * scale, accuracy: 0.001)
    }
}
