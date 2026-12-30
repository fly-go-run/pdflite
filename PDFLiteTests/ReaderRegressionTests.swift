import AppKit
import GRDB
import PDFKit
import SwiftUI
import XCTest

@MainActor
final class ReaderRegressionTests: XCTestCase {
    private var directory: URL!
    private var sessions: [DocumentSession] = []

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for session in sessions {
            session.closeDocument()
            DocumentOpener.unregister(session)
        }
        sessions = []
        DocumentOpener.spawnWindow = nil
        try FileManager.default.removeItem(at: directory)
    }

    private func session(database: Database? = nil,
                         settings: ReaderSettings = .shared,
                         didFindMissingFile: @escaping (URL) -> Void = { _ in }) -> DocumentSession {
        let database = database ?? Database(url: directory.appendingPathComponent(UUID().uuidString + ".sqlite"))
        let session = DocumentSession(documentRepository: DocumentRepository(database: database),
                                      annotationRepository: AnnotationRepository(database: database),
                                      translationRepository: TranslationRepository(database: database),
                                      readerSettings: settings,
                                      didOpenDocument: { _ in },
                                      didFindMissingFile: didFindMissingFile)
        sessions.append(session)
        return session
    }

    private func pdf(_ name: String = "test", pages: Int = 3) throws -> URL {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        var box = CGRect(x: 0, y: 0, width: 600, height: 900)
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
        for index in 0..<pages {
            context.beginPDFPage(nil)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            for row in 0..<12 {
                ("Anchor page \(index) line \(row)" as NSString).draw(
                    at: CGPoint(x: 60, y: 800 - row * 40),
                    withAttributes: [.font: NSFont.systemFont(ofSize: 16)]
                )
            }
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
        context.closePDF()
        let url = directory.appendingPathComponent(name + ".pdf")
        try (data as Data).write(to: url)
        return url
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(predicate(), "Timed out waiting for the reader state")
    }

    private func attachView(to session: DocumentSession) throws -> (ReaderPDFView, NSWindow) {
        let view = ReaderPDFView(frame: CGRect(x: 0, y: 0, width: 600, height: 500))
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.document = try XCTUnwrap(session.document)
        view.displayMode = .singlePageContinuous
        view.autoScales = false
        view.scaleFactor = 1.5
        view.layoutSubtreeIfNeeded()
        session.pdfView = view
        session.restoreBridgeIfNeeded(in: view)
        return (view, window)
    }

    func testMultipleOpensReserveSessionsAndDeduplicatePendingURLs() throws {
        let urls = try (0..<3).map { try pdf("file\($0)") }
        let first = session()
        DocumentOpener.register(first)
        var windowRequests = 0
        DocumentOpener.spawnWindow = { windowRequests += 1 }

        for url in urls { DocumentOpener.requestOpen(url: url, preferring: first) }
        DocumentOpener.requestOpen(url: urls[0])
        DocumentOpener.requestOpen(url: urls[1])
        XCTAssertEqual(first.openingURL, urls[0])
        XCTAssertFalse(first.canAcceptOpen)
        XCTAssertEqual(windowRequests, 2)

        let second = session()
        DocumentOpener.register(second)
        let third = session()
        DocumentOpener.register(third)
        XCTAssertEqual(second.openingURL, urls[1])
        XCTAssertEqual(third.openingURL, urls[2])
        XCTAssertEqual(windowRequests, 2, "Registering requested windows must not spawn extra empty tabs")
    }

    func testFailedOpenReleasesReservationAndCloseCancelsLoad() async throws {
        let broken = directory.appendingPathComponent("broken.pdf")
        try Data("not a PDF".utf8).write(to: broken)
        let reader = session()
        reader.openDocument(url: broken)
        XCTAssertEqual(reader.openingURL, broken)
        try await waitUntil { reader.loadError != nil }
        XCTAssertTrue(reader.canAcceptOpen)

        reader.openDocument(url: try pdf())
        reader.closeDocument()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(reader.canAcceptOpen)
        XCTAssertFalse(reader.hasDocument)
    }

    func testClosingOrReplacingDocumentBumpsSelectionRevision() async throws {
        // The floating selection panel refreshes only on selectionRevision; clearing the
        // selection without bumping it left the card floating over the bookshelf.
        let reader = session()
        reader.openDocument(url: try pdf("first"))
        try await waitUntil { reader.hasDocument }

        func select() throws {
            let page = try XCTUnwrap(reader.document?.page(at: 0))
            reader.handleSelectionChanged(SelectionSnapshot(pages: [PageSelection(
                pageIndex: 0, page: page, lineRects: [CGRect(x: 60, y: 760, width: 100, height: 20)], text: "Anchor"
            )], rawText: "Anchor"))
        }

        try select()
        var revision = reader.selectionRevision
        let second = try pdf("second")
        reader.openDocument(url: second)
        try await waitUntil { reader.fileURL == second.standardizedFileURL }
        XCTAssertFalse(reader.hasSelection)
        XCTAssertGreaterThan(reader.selectionRevision, revision)

        try select()
        revision = reader.selectionRevision
        reader.closeDocument()
        XCTAssertFalse(reader.hasSelection)
        XCTAssertGreaterThan(reader.selectionRevision, revision)
    }

    func testMissingFileOpenIsReportedForRecentsCleanup() {
        var reported: [URL] = []
        let reader = session(didFindMissingFile: { reported.append($0) })
        let missing = directory.appendingPathComponent("gone.pdf")
        reader.openDocument(url: missing)
        XCTAssertNotNil(reader.loadError)
        XCTAssertEqual(reported, [missing])
        XCTAssertTrue(reader.canAcceptOpen)
    }

    func testRecentFilesRemoveByURLMatchesStandardizedPath() throws {
        let suite = "RecentFilesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recents = RecentFilesService(defaults: defaults)
        let kept = try pdf("kept")
        let gone = try pdf("gone")
        recents.add(kept)
        recents.add(gone)

        recents.remove(url: directory.appendingPathComponent("sub/../gone.pdf"))
        XCTAssertEqual(recents.recentFiles.map(\.url), [kept.standardizedFileURL])
        // Reloaded from storage, not just in memory.
        XCTAssertEqual(RecentFilesService(defaults: defaults).recentFiles.map(\.url), [kept.standardizedFileURL])
    }

    func testEphemeralDatabaseIsVisibleAndDoesNotEnableHighlights() async throws {
        // Opening a directory as a SQLite file must fail without touching the real database.
        let database = Database(url: directory)
        XCTAssertFalse(database.isPersistent)
        let reader = session(database: database)
        reader.openDocument(url: try pdf())
        try await waitUntil { reader.annotationsReady }
        XCTAssertNotNil(reader.persistenceNotice)
        let page = try XCTUnwrap(reader.document?.page(at: 0))
        reader.handleSelectionChanged(SelectionSnapshot(pages: [PageSelection(
            pageIndex: 0, page: page, lineRects: [CGRect(x: 60, y: 760, width: 100, height: 20)], text: "Anchor"
        )], rawText: "Anchor"))
        XCTAssertFalse(reader.canHighlight)
        reader.highlightSelection()
        XCTAssertTrue(page.annotations.isEmpty)
    }

    func testReadingLocationMigrationPreservesExistingRecords() async throws {
        let url = directory.appendingPathComponent("migration.sqlite")
        let database = Database(url: url)
        let repository = DocumentRepository(database: database)
        let row = try await repository.upsert(fileHash: "same-content", fileURL: directory.appendingPathComponent("book.pdf"), title: "Book", pageCount: 8)
        let id = try XCTUnwrap(row.id)
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE documents SET last_page = 4, last_zoom = 1.75 WHERE id = ?", arguments: [id])
            try db.execute(sql: "ALTER TABLE documents DROP COLUMN last_scroll_x")
            try db.execute(sql: "ALTER TABLE documents DROP COLUMN last_auto_scales")
            try db.execute(sql: "ALTER TABLE annotations DROP COLUMN is_important")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier IN ('v7_reading_location','v8_annotation_importance')")
        }
        let migrated = Database(url: url)
        XCTAssertTrue(migrated.isPersistent)
        let migratedRepository = DocumentRepository(database: migrated)
        let stored = try await migratedRepository.find(byHash: "same-content")
        let old = try XCTUnwrap(stored)
        XCTAssertEqual(old.id, id)
        XCTAssertEqual(old.lastPage, 4)
        XCTAssertNil(ReadingLocation(record: old).point)
        XCTAssertFalse(ReadingLocation(record: old).autoScales)

        let location = ReadingLocation(pageIndex: 6, point: CGPoint(x: 30, y: 480), scale: 1.6, autoScales: true, displayMode: 3)
        try await migratedRepository.updateReadingState(documentId: id, location: location)
        let updated = try await migratedRepository.find(byHash: "same-content")
        XCTAssertEqual(ReadingLocation(record: try XCTUnwrap(updated)), location)
    }

    func testHistoryKeepsDifferentPositionsOnSamePageAndClearsForwardBranch() {
        let history = NavigationHistoryService()
        let top = ReadingLocation(pageIndex: 1, point: CGPoint(x: 0, y: 800))
        let middle = ReadingLocation(pageIndex: 1, point: CGPoint(x: 0, y: 400))
        let next = ReadingLocation(pageIndex: 2)
        history.recordJump(from: top)
        history.recordJump(from: middle)
        XCTAssertEqual(history.goBack(saving: next), middle)
        XCTAssertTrue(history.canGoForward)
        history.recordJump(from: top) // duplicate back entry must still discard the old branch
        XCTAssertFalse(history.canGoForward)
        XCTAssertEqual(history.goBack(saving: middle), top)
    }

    func testPageControlsYieldToDirectInputAndExclusiveReadingModes() async throws {
        let reader = session()
        XCTAssertFalse(reader.canEnterPage)
        reader.openDocument(url: try pdf())
        try await waitUntil { reader.annotationsReady }
        let (view, window) = try attachView(to: reader)
        defer { window.close() }
        XCTAssertTrue(reader.canEnterPage)
        reader.pageControlsVisible = true
        reader.nextPage()
        XCTAssertTrue(reader.pageControlsVisible, "Keep the buttons available for repeated clicks")
        reader.handleScrollActivity()
        XCTAssertTrue(reader.pageControlsVisible, "A layout or zoom change is not a wheel gesture")
        let location = try XCTUnwrap(ReadingLocation.capture(in: view))
        reader.noteUserNavigation(fromViewport: true)
        XCTAssertFalse(reader.pageControlsVisible)
        try assertUnmoved(view, from: location)
        reader.regionArmed = true
        XCTAssertFalse(reader.canEnterPage)
        reader.regionArmed = false
        reader.enterOverviewManually()
        XCTAssertTrue(reader.isOverviewGridActive)
        XCTAssertFalse(reader.canEnterPage)
    }

    func testFirstWheelDeltaOverPageControlsReachesDocument() async throws {
        let reader = session()
        reader.openDocument(url: try pdf())
        try await waitUntil { reader.annotationsReady }
        let (view, window) = try attachView(to: reader)
        defer { window.close() }
        let host = NSView(frame: view.frame)
        window.contentView = host
        host.addSubview(view)
        let bar = NSView(frame: NSRect(x: 160, y: 12, width: 280, height: 30))
        host.addSubview(bar)
        host.layoutSubtreeIfNeeded()
        view.floatingBar = bar
        view.userInteractionHandler = { reader.noteUserNavigation(fromViewport: true) }
        let clip = try XCTUnwrap(view.scrollViewForObservation?.contentView)
        for units in [CGScrollEventUnit.pixel, .line] {
            let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: 1,
                                              wheel1: units == .pixel ? -40 : -2, wheel2: 0, wheel3: 0))
            let event = try XCTUnwrap(NSEvent(cgEvent: wheel))
            reader.pageControlsVisible = true
            let start = clip.bounds.origin
            XCTAssertFalse(view.handleBarScroll(event, at: NSPoint(x: 50, y: 27)), "Bar frame \(bar.convert(bar.bounds, to: nil))")
            XCTAssertTrue(reader.pageControlsVisible)
            XCTAssertTrue(view.handleBarScroll(event, at: NSPoint(x: 300, y: 27)))
            XCTAssertFalse(reader.pageControlsVisible)
            XCTAssertNotEqual(clip.bounds.origin, start)
        }
    }

    func testViewportRoundTripAndSearchReturnsToOriginOnce() async throws {
        let reader = session()
        reader.openDocument(url: try pdf())
        try await waitUntil { reader.annotationsReady }
        let (view, window) = try attachView(to: reader)
        defer { window.close() }
        let coordinator = PDFKitRepresentable.Coordinator(session: reader)
        coordinator.attach(view: view)
        NotificationCenter.default.addObserver(coordinator,
            selector: #selector(PDFKitRepresentable.Coordinator.selectionChanged(_:)),
            name: .PDFViewSelectionChanged, object: view)
        defer {
            coordinator.cancelPendingSelectionSnapshot()
            coordinator.detachScrollObserver()
            NotificationCenter.default.removeObserver(coordinator)
        }
        let initial = ReadingLocation(pageIndex: 0, point: CGPoint(x: 30, y: 540), scale: 1.5, autoScales: false)
        initial.restore(in: view)
        let origin = try XCTUnwrap(ReadingLocation.capture(in: view))
        ReadingLocation(pageIndex: 2).restore(in: view)
        origin.restore(in: view)
        let restored = try XCTUnwrap(ReadingLocation.capture(in: view))
        XCTAssertEqual(restored.point!.y, origin.point!.y, accuracy: 2)
        XCTAssertEqual(restored.point!.x, origin.point!.x, accuracy: 2)
        XCTAssertEqual(restored.scale!, origin.scale!, accuracy: 0.01)

        reader.toggleSearch(open: true)
        reader.search.query = "Anchor"
        reader.search.search(in: try XCTUnwrap(reader.document))
        try await waitUntil { !reader.search.isSearching && reader.search.totalResults == 36 }
        for _ in 0..<25 { reader.search.next() }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(reader.hasSelection, "Programmatic search results must not trigger selection actions")
        reader.goBack()
        let returned = try XCTUnwrap(ReadingLocation.capture(in: view))
        XCTAssertEqual(returned.point!.y, origin.point!.y, accuracy: 2)
        XCTAssertEqual(returned.pageIndex, origin.pageIndex)
        XCTAssertFalse(reader.navigation.canGoBack)

        let page = try XCTUnwrap(reader.document?.page(at: 0))
        view.setCurrentSelection(page.selection(for: NSRange(location: 0, length: 6)), animate: false)
        try await waitUntil { reader.hasSelection }
        XCTAssertTrue(reader.hasSelection, "A user selection must remain available while search is open")
    }

    func testFlushAndReopenRestoreViewportAndFitIntent() async throws {
        let database = Database(url: directory.appendingPathComponent("reading.sqlite"))
        let url = try pdf()
        let reader = session(database: database)
        reader.openDocument(url: url)
        try await waitUntil { reader.annotationsReady }
        let (view, window) = try attachView(to: reader)
        defer { window.close() }
        ReadingLocation(pageIndex: 1, point: CGPoint(x: 25, y: 520), scale: 1.7,
                        autoScales: false).restore(in: view)
        reader.handleScrollActivity()
        let expected = try XCTUnwrap(ReadingLocation.capture(in: view))
        DocumentOpener.register(reader)
        DocumentOpener.flushAllReadingStates()
        let repository = DocumentRepository(database: database)
        let saved = try await repository.find(byURL: url)
        XCTAssertEqual(ReadingLocation(record: try XCTUnwrap(saved)), expected)
        reader.closeDocument()

        let reopened = session(database: database)
        reopened.openDocument(url: url)
        try await waitUntil { reopened.annotationsReady }
        let (reopenedView, reopenedWindow) = try attachView(to: reopened)
        defer { reopenedWindow.close() }
        let restored = try XCTUnwrap(ReadingLocation.capture(in: reopenedView))
        XCTAssertEqual(restored.pageIndex, expected.pageIndex)
        XCTAssertEqual(restored.point!.y, expected.point!.y, accuracy: 2)
        XCTAssertEqual(restored.scale!, expected.scale!, accuracy: 0.01)
        reopened.fitWidth()
        reopened.flushReadingState()
        let fitted = try await repository.find(byURL: url)
        XCTAssertEqual(fitted?.lastAutoScales, true)
    }

    func testSelectionSnapshotExtractsEachPagesOwnText() throws {
        let document = try XCTUnwrap(PDFDocument(url: pdf()))
        let first = try XCTUnwrap(document.page(at: 0))
        let second = try XCTUnwrap(document.page(at: 1))
        let selection = try XCTUnwrap(first.selection(for: NSRange(location: 0, length: 20)))
        selection.add(try XCTUnwrap(second.selection(for: NSRange(location: 0, length: 40))))
        let view = PDFView()
        view.document = document
        view.setCurrentSelection(selection, animate: false)
        let snapshot = try XCTUnwrap(SelectionService.snapshot(from: view))
        XCTAssertEqual(snapshot.pages.count, 2)
        XCTAssertTrue(snapshot.pages[0].text.contains("page 0"))
        XCTAssertFalse(snapshot.pages[0].text.contains("page 1"))
        XCTAssertTrue(snapshot.pages[1].text.contains("page 1"))
        XCTAssertFalse(snapshot.pages[1].text.contains("page 0"))
        XCTAssertGreaterThan(snapshot.pages[1].text.count, snapshot.pages[0].text.count)
    }

    func testMovedFileRestoresHashLocationBeforeBridgeHasDocument() async throws {
        let database = Database(url: directory.appendingPathComponent("moved.sqlite"))
        let url = try pdf("moved")
        let repository = DocumentRepository(database: database)
        let record = try await repository.upsert(fileHash: FileHash.sha256(of: url),
            fileURL: directory.appendingPathComponent("old-name.pdf"), title: "Original", pageCount: 3)
        let expected = ReadingLocation(pageIndex: 1, point: CGPoint(x: 25, y: 520),
                                       scale: 1.7, autoScales: false)
        try await repository.updateReadingState(documentId: XCTUnwrap(record.id), location: expected)
        let reader = session(database: database)
        let unattachedView = ReaderPDFView()
        reader.pdfView = unattachedView
        reader.openDocument(url: url)
        try await waitUntil { reader.annotationsReady }
        let (view, window) = try attachView(to: reader)
        defer { window.close() }
        let restored = try XCTUnwrap(ReadingLocation.capture(in: view))
        XCTAssertEqual(restored.pageIndex, expected.pageIndex)
        XCTAssertEqual(restored.point!.y, expected.point!.y, accuracy: 2)
        XCTAssertEqual(restored.scale!, expected.scale!, accuracy: 0.01)
    }

    func testRegionCollectionSurvivesReopenWithoutPaintingOriginalOrCreatingTranslation() async throws {
        let database = Database(url: directory.appendingPathComponent("region.sqlite"))
        let reader = session(database: database)
        let file = try pdf()
        let original = try Data(contentsOf: file)
        reader.openDocument(url: file)
        try await waitUntil { reader.annotationsReady }
        let rect = CGRect(x: 57, y: 737, width: 205, height: 86)
        reader.toggleRegionCapture()
        XCTAssertTrue(reader.regionArmed)
        reader.saveRegion(pageIndex: 1, rect: rect)
        try await waitUntil { reader.highlights.count == 1 }
        XCTAssertFalse(reader.regionArmed)
        let item = try XCTUnwrap(reader.highlights.first)
        XCTAssertTrue(item.isRegion)
        XCTAssertEqual(reader.lastBookmarkSave?.id, item.id)
        XCTAssertNotNil(reader.regionImage(item, limit: 360))
        reader.setImportant(true, groupID: item.id)
        try await waitUntil { reader.highlights[0].isImportant }
        reader.closeDocument()
        let other = session(database: database)
        other.openDocument(url: file)
        try await waitUntil { other.annotationsReady }
        let restored = try XCTUnwrap(other.highlights.first)
        XCTAssertTrue(restored.isRegion && restored.isImportant)
        XCTAssertNil(reader.lastBookmarkSave)
        XCTAssertNil(other.lastBookmarkSave)
        XCTAssertEqual(restored.anchorRect, rect)
        XCTAssertFalse(restored.hasTranslation)
        XCTAssertEqual(restored.id, item.id)
        XCTAssertTrue(try XCTUnwrap(other.document?.page(at: 1)).annotations.isEmpty)
        other.editRegion(id: item.id)
        let changed = rect.offsetBy(dx: 25, dy: -100)
        other.regionDraft = changed
        other.finishRegionEdit()
        try await waitUntil { other.highlights.first?.anchorRect == changed }
        XCTAssertEqual(other.regionFeedback?.previous, rect)
        other.undoRegion()
        try await waitUntil { other.highlights.first?.anchorRect == rect }
        XCTAssertTrue(other.highlights[0].isImportant)
        other.endReview()
        other.saveRegion(pageIndex: 2, rect: changed)
        try await waitUntil { other.highlights.count == 2 }
        other.undoRegion()
        try await waitUntil { other.highlights.count == 1 }
        XCTAssertNil(other.lastBookmarkSave)
        let databaseRows = try await AnnotationRepository(database: database).list(forDocumentId: try XCTUnwrap(other.documentId))
        XCTAssertEqual(databaseRows.map(\.annotationType), ["region"])
        XCTAssertEqual(databaseRows.first?.groupId, item.id)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testReverseRegionDragClampsToStartPageAndIgnoresTinyOrCancelledGestures() async throws {
        let reader = session()
        reader.openDocument(url: try pdf())
        try await waitUntil { reader.annotationsReady }
        let (view, window) = try attachView(to: reader)
        defer { window.close() }
        let page = try XCTUnwrap(reader.document?.page(at: 0))
        let capture = view.regionCapture
        capture.session = reader
        let start = view.convert(CGPoint(x: 150, y: 735), from: page)
        capture.begin(in: view, at: start)
        capture.update(in: view, at: CGPoint(x: start.x + 2, y: start.y + 2), finish: true)
        XCTAssertFalse(reader.regionWritePending)
        capture.begin(in: view, at: start)
        capture.cancel()
        capture.update(in: view, at: .zero, finish: true)
        XCTAssertFalse(reader.regionWritePending)
        capture.begin(in: view, at: start)
        capture.update(in: view, at: view.convert(CGPoint(x: -50, y: -55), from: page), finish: true)
        try await waitUntil { reader.highlights.count == 1 }
        let result = try XCTUnwrap(reader.highlights.first?.anchorRect)
        XCTAssertEqual(result.minX, 0, accuracy: 0.1)
        XCTAssertEqual(result.minY, 0, accuracy: 0.1)
        XCTAssertEqual(result.width, 150, accuracy: 0.1)
        XCTAssertEqual(result.height, 735, accuracy: 0.1)
        XCTAssertEqual(reader.highlights.first?.pageIndex, 0)
    }

    func testRegionEditorResizesAndMovesWithinPageWithoutChangingOriginal() async throws {
        let reader = session()
        reader.openDocument(url: try pdf())
        try await waitUntil { reader.annotationsReady }
        let (view, window) = try attachView(to: reader)
        defer { window.close() }
        let original = CGRect(x: 100, y: 505, width: 160, height: 90)
        reader.saveRegion(pageIndex: 1, rect: original)
        try await waitUntil { reader.highlights.count == 1 }
        let item = try XCTUnwrap(reader.highlights.first)
        let document = try XCTUnwrap(reader.document)
        let page = try XCTUnwrap(document.page(at: item.pageIndex))
        let review = ReviewPDFView(frame: view.bounds)
        view.addSubview(review)
        reader.editRegion(id: item.id)
        review.show(item, in: document, appearance: reader.pageAppearance)
        review.edit(reader.regionDraft, session: reader)
        review.layoutSubtreeIfNeeded()
        let marker = try XCTUnwrap(view.regionCapture.editor)
        func send(_ type: NSEvent.EventType, _ point: CGPoint) throws {
            let location = review.convert(review.convert(point, from: page), to: nil)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            XCTAssertTrue(marker.intercept(event))
        }
        try send(.leftMouseDown, CGPoint(x: original.maxX, y: original.minY))
        try send(.leftMouseDragged, CGPoint(x: 310, y: 475))
        try send(.leftMouseUp, CGPoint(x: 310, y: 475))
        let resized = try XCTUnwrap(reader.regionDraft)
        XCTAssertEqual(resized.width, 210, accuracy: 0.1)
        XCTAssertEqual(resized.height, 120, accuracy: 0.1)
        review.edit(resized, session: reader)
        try send(.leftMouseDown, CGPoint(x: resized.midX, y: resized.midY))
        try send(.leftMouseDragged, CGPoint(x: -60, y: 940))
        try send(.leftMouseUp, CGPoint(x: -60, y: 940))
        let moved = try XCTUnwrap(reader.regionDraft)
        XCTAssertEqual(moved.size, resized.size)
        XCTAssertEqual(moved.minX, 0, accuracy: 0.1)
        XCTAssertEqual(moved.maxY, 900, accuracy: 0.1)
        reader.endReview()
        XCTAssertNil(reader.regionDraft)
        XCTAssertEqual(reader.highlights.first?.anchorRect, original)
    }

    func testRegionWriteFailureLeavesOriginalIntact() async throws {
        let database = Database(url: directory.appendingPathComponent("denied.sqlite"))
        let reader = session(database: database)
        reader.openDocument(url: try pdf())
        try await waitUntil { reader.annotationsReady }
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER deny_region BEFORE INSERT ON annotations BEGIN SELECT RAISE(ABORT, 'test'); END")
        }
        reader.saveRegion(pageIndex: 0, rect: CGRect(x: 20, y: 600, width: 70, height: 50))
        try await waitUntil { reader.persistenceNotice != nil }
        XCTAssertTrue(reader.highlights.isEmpty)
        XCTAssertNil(reader.regionFeedback)
        XCTAssertTrue(reader.canCaptureRegion)
    }

    func testRecentMarksAreScopedToNewestDocumentAtPath() async throws {
        let db = Database(url: directory.appendingPathComponent("recent-marks.sqlite"))
        let docs = DocumentRepository(database: db)
        let repo = AnnotationRepository(database: db)
        let url = directory.appendingPathComponent("same.pdf")
        let doc = try await docs.upsert(fileHash: "old", fileURL: url, title: "Test_Paper", pageCount: 2)
        let id = try XCTUnwrap(doc.id)
        let now = Date()
        let rows = [0, 1].map { page in
            AnnotationRecord(id: "page-\(page)", groupId: "one", documentId: id,
                             pageIndex: page, annotationType: "highlight", boundsJSON: "[]",
                             selectedText: "text", createdAt: now, updatedAt: now)
        }
        try await repo.insertAll(rows)
        func entries(_ paths: [String]?) async throws -> [RecallEntry] {
            var iterator = repo.recallChanges(recentPaths: paths).makeAsyncIterator()
            return try await iterator.next() ?? []
        }
        let initial = try await entries([url.path])
        XCTAssertEqual(initial.map(\.source.name), ["Test Paper"])
        XCTAssertEqual(initial.first?.item.endPageIndex, 1)
        _ = try await docs.upsert(fileHash: "replacement", fileURL: url, title: "New", pageCount: 3)
        let replaced = try await entries([url.path])
        let global = try await entries(nil)
        XCTAssertTrue(replaced.isEmpty)
        XCTAssertEqual(global.count, 1)
    }

    func testRecallLayoutProtectsExcerptsAndScalesRegionRows() {
        let wide = RecallLayout(width: 1160, byPaper: false)
        let narrow = RecallLayout(width: 720, byPaper: false)
        let grouped = RecallLayout(width: 720, byPaper: true)
        XCTAssertFalse(wide.stacked)
        XCTAssertTrue(narrow.stacked)
        XCTAssertEqual(narrow.fragmentWidth, narrow.width)
        XCTAssertFalse(grouped.stacked)
        XCTAssertGreaterThan(grouped.fragmentWidth, 500)
        XCTAssertGreaterThan(wide.fragmentWidth, 700)
        let chart = CGRect(x: 65, y: 1156, width: 1410, height: 418)
        let formula = CGRect(x: 394, y: 558, width: 1070, height: 115)
        let figureHeight = RecallLayout.regionHeight(width: wide.fragmentWidth, rect: chart)
        let equationHeight = RecallLayout.regionHeight(width: wide.fragmentWidth, rect: formula)
        XCTAssertGreaterThan(figureHeight, 2 * equationHeight)
        XCTAssertEqual(figureHeight, wide.fragmentWidth * chart.height / chart.width, accuracy: 1)
        XCTAssertLessThan(RecallLayout.regionHeight(width: wide.fragmentWidth,
            rect: CGRect(x: 0, y: 0, width: 100, height: 800)), 250)
        XCTAssertGreaterThan(RecallLayout.regionHeight(width: 500, rect: .zero), 0)
    }

    private func assertUnmoved(_ view: PDFView, from before: ReadingLocation) throws {
        let after = try XCTUnwrap(ReadingLocation.capture(in: view))
        XCTAssertEqual(after.pageIndex, before.pageIndex)
        XCTAssertEqual(after.scale, before.scale)
        XCTAssertEqual(after.autoScales, before.autoScales)
        XCTAssertEqual(after.displayMode, before.displayMode)
        // Converting the clip rect back to PDF points may round on a later layout pass.
        let start = try XCTUnwrap(before.point)
        let end = try XCTUnwrap(after.point)
        XCTAssertEqual(end.x, start.x, accuracy: 0.0001)
        XCTAssertEqual(end.y, start.y, accuracy: 0.0001)
    }

    func testRecallVisitLeavesPageFocusHistoryAndShelfIntact() async throws {
        let reader = session()
        XCTAssertFalse(reader.canVisitRecall)
        reader.openDocument(url: try pdf("reading", pages: 20))
        try await waitUntil { reader.annotationsReady }
        let (view, window) = try attachView(to: reader)
        defer { window.close() }
        reader.hostWindow = window
        reader.goToPage(19)
        let before = try XCTUnwrap(ReadingLocation.capture(in: view))
        XCTAssertEqual(before.pageIndex, 19)
        let history = reader.navigation.canGoBack
        reader.recall.query = "saved on shelf"
        reader.regionArmed = true
        reader.toggleRecallVisit()
        XCTAssertFalse(reader.isVisitingRecall)
        reader.regionArmed = false
        XCTAssertTrue(window.makeFirstResponder(view))
        reader.toggleRecallVisit()
        let visit = try XCTUnwrap(reader.recallVisit)
        XCTAssertFalse(reader.canCaptureRegion)
        visit.query = "temporary"
        reader.endRecallVisit()
        XCTAssertTrue(window.firstResponder === view)
        XCTAssertEqual(reader.recall.query, "saved on shelf")
        try assertUnmoved(view, from: before)
        XCTAssertEqual(reader.navigation.canGoBack, history)
        XCTAssertFalse(reader.navigation.canGoForward)
        reader.goBack()
        XCTAssertEqual(ReadingLocation.capture(in: view)?.pageIndex, 0)
        XCTAssertFalse(reader.navigation.canGoBack)
    }

    func testRecallVisitRoutesNewExistingBusyAndSameDocument() async throws {
        let db = Database(url: directory.appendingPathComponent("visit.sqlite"))
        let reader = session(database: db)
        let target = session(database: db)
        let url = try pdf("target")
        let record = try await DocumentRepository(database: db).upsert(
            fileHash: FileHash.sha256(of: url), fileURL: url, title: "B", pageCount: 3)
        let row = AnnotationRecord(id: "picture", groupId: "picture", documentId: try XCTUnwrap(record.id),
            pageIndex: 2, annotationType: "region",
            boundsJSON: try AnnotationRectCoder.encode([CGRect(x: 60, y: 700, width: 200, height: 100)]),
            selectedText: nil, createdAt: Date(), updatedAt: Date())
        try await AnnotationRepository(database: db).insertAll([row])
        reader.openDocument(url: try pdf("source", pages: 20))
        try await waitUntil { reader.annotationsReady }
        let (view, window) = try attachView(to: reader)
        defer { window.close() }
        reader.hostWindow = window
        reader.goToPage(19)
        let before = try XCTUnwrap(ReadingLocation.capture(in: view))
        DocumentOpener.register(reader)
        var requests = 0
        DocumentOpener.spawnWindow = { requests += 1 }
        reader.toggleRecallVisit()
        let visit = try XCTUnwrap(reader.recallVisit)
        let observe = Task { await visit.observe() }
        defer { observe.cancel() }
        try await waitUntil { visit.entries.count == 1 }
        let entry = try XCTUnwrap(visit.entries.first)
        visit.borrow(entry)
        XCTAssertTrue(visit.releaseBorrowedPreview())
        XCTAssertNil(visit.previewID)
        visit.previewID = entry.id
        XCTAssertFalse(visit.releaseBorrowedPreview())
        XCTAssertEqual(requests, 0)
        DocumentOpener.openRecall(entry, from: reader)
        XCTAssertEqual(requests, 1)
        XCTAssertFalse(reader.isVisitingRecall)
        DocumentOpener.register(target)
        try await waitUntil { target.annotationsReady }
        let (_, other) = try attachView(to: target)
        defer { other.close() }
        target.hostWindow = other
        try await waitUntil { target.selectedHighlightID == "picture" }
        XCTAssertTrue(target.returnsToReader)
        target.returnToShelf()
        XCTAssertTrue(target.hasDocument)
        XCTAssertFalse(target.returnsToReader)
        reader.toggleRecallVisit()
        target.regionArmed = true
        DocumentOpener.openRecall(entry, from: reader)
        XCTAssertNotNil(reader.recallVisit?.failure)
        target.regionArmed = false
        DocumentOpener.openRecall(entry, from: reader)
        XCTAssertTrue(target.returnsToReader)
        XCTAssertFalse(reader.isVisitingRecall)
        target.toggleRecallVisit()
        DocumentOpener.openRecall(entry, from: target)
        XCTAssertFalse(target.isVisitingRecall)
        XCTAssertEqual(requests, 1)
        try assertUnmoved(view, from: before)
        reader.closeDocument()
        XCTAssertFalse(target.returnsToReader)
    }

    func testRecallReturnsToOriginWindowWithoutClosingReader() async throws {
        let db = Database(url: directory.appendingPathComponent("origin.sqlite"))
        let source = session(database: db)
        let target = session(database: db)
        let url = try pdf("open-target")
        let hash = try FileHash.sha256(of: url)
        let record = try await DocumentRepository(database: db).upsert(fileHash: hash, fileURL: url,
                                                                      title: "Test", pageCount: 3)
        let docID = try XCTUnwrap(record.id)
        let ref = RecallSource(id: docID, hash: hash, path: url.path, title: "Test")
        let bounds = try AnnotationRectCoder.encode([CGRect(x: 60, y: 700, width: 200, height: 20)])
        let row = AnnotationRecord(id: "a", groupId: "a", documentId: docID, pageIndex: 2,
                                   annotationType: "highlight", boundsJSON: bounds, selectedText: "test",
                                   createdAt: Date(), updatedAt: Date())
        try await AnnotationRepository(database: db).insertAll([row])
        target.openDocument(url: url)
        try await waitUntil { target.annotationsReady }
        let (_, originalWindow) = try attachView(to: target)
        let shelfWindow = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        shelfWindow.isReleasedWhenClosed = false
        defer { shelfWindow.close(); originalWindow.close() }
        source.hostWindow = shelfWindow
        source.recall.isPresented = true
        source.recall.query = "keep this"
        target.hostWindow = originalWindow
        DocumentOpener.register(target)
        let entry = try XCTUnwrap(RecallEntry.collect(sources: [ref], records: [row]).first)
        source.recall.previewID = entry.id
        DocumentOpener.openRecall(entry, from: source)
        XCTAssertTrue(target.recallOrigin === source)
        XCTAssertTrue(target.returnsToRecall)
        XCTAssertEqual(target.selectedHighlightID, "a")
        XCTAssertNil(source.recall.previewID)
        target.returnToShelf()
        XCTAssertNil(target.recallOrigin)
        XCTAssertTrue(target.hasDocument)
        XCTAssertEqual(source.recall.query, "keep this")
        XCTAssertFalse(source.hasDocument)
        DocumentOpener.unregister(target)
        source.openDocument(url: try pdf("in-flight"))
        source.recall.previewID = entry.id
        DocumentOpener.openRecall(entry, from: source)
        XCTAssertNotNil(source.recall.failure)
        XCTAssertEqual(source.recall.previewID, entry.id)
    }

    func testRecallAcrossPapersAndVerifiedRelocation() async throws {
        let db = Database(url: directory.appendingPathComponent("recall.sqlite"))
        let repository = AnnotationRepository(database: db)
        let shelf = session(database: db)
        let file = try pdf("one")
        let second = try pdf("two", pages: 4)
        let docs = DocumentRepository(database: db)
        let first = try await docs.upsert(fileHash: FileHash.sha256(of: file), fileURL: file,
                                          title: "First", pageCount: 3)
        let other = try await docs.upsert(fileHash: FileHash.sha256(of: second), fileURL: second,
                                          title: "Other", pageCount: 4)
        let bounds = try AnnotationRectCoder.encode([CGRect(x: 60, y: 700, width: 200, height: 60)])
        let now = Date()
        let rows = try [0, 1, 2, 3].map { index in
            AnnotationRecord(id: "\(index)", groupId: index < 2 ? "across" : "r\(index)",
                documentId: try XCTUnwrap(index == 3 ? other.id : first.id), pageIndex: index,
                annotationType: index < 2 ? "highlight" : "region", boundsJSON: bounds,
                selectedText: index < 2 ? "sentence \(index)" : nil,
                createdAt: now.addingTimeInterval(Double(index)), updatedAt: now)
        }
        try await repository.insertAll(rows)
        let model = shelf.recall
        let observe = Task { await model.observe() }
        defer { observe.cancel() }
        try await waitUntil { model.entries.count == 3 }
        XCTAssertEqual(model.entries.map(\.item.id), ["r3", "r2", "across"])
        let grouped = RecallSection.sections(model.entries, byPaper: true, query: "", filter: .all)
        XCTAssertEqual(grouped.map(\.name), ["Other", "First"])
        XCTAssertEqual(grouped.last?.entries.map(\.item.id), ["across", "r2"])
        let hits = RecallSection.sections(model.entries, byPaper: false, query: "FIRST sentence", filter: .text)
        XCTAssertEqual(hits.first?.entries.first?.item.endPageIndex, 1)
        let entry = model.entries[1]
        let saved = try await docs.find(byURL: file)
        let thumbnail = try await model.files.thumbnail(entry)
        XCTAssertGreaterThan(thumbnail.size.width, 0)
        let preview = try await model.files.preview(entry)
        XCTAssertEqual(preview.pageCount, 3)
        XCTAssertNil(shelf.document)
        let afterPreview = try await docs.find(byURL: file)
        XCTAssertEqual(afterPreview, saved)
        model.toggleStar(entry)
        try await waitUntil { model.entries.first(where: { $0.id == entry.id })?.item.isImportant == true }
        let moved = directory.appendingPathComponent("moved.pdf")
        try FileManager.default.moveItem(at: file, to: moved)
        do { _ = try await model.files.preview(entry); XCTFail("Missing file must not render") }
        catch RecallFileError.missing {}
        do { try await model.relocate(entry.source, to: second); XCTFail("Wrong PDF accepted") }
        catch RecallFileError.changed {}
        try await model.relocate(entry.source, to: moved)
        try await waitUntil { model.entries.contains { $0.source.path == moved.path } }
        let restored = try XCTUnwrap(model.entries.first { $0.id == entry.id })
        XCTAssertTrue(restored.item.isImportant)
        model.isPresented = true
        model.previewID = restored.id
        DocumentOpener.openRecall(restored, from: shelf)
        try await waitUntil { shelf.annotationsReady }
        XCTAssertEqual(model.returnID, restored.id)
        XCTAssertNil(model.previewID)
        let (view, window) = try attachView(to: shelf)
        defer { window.close() }
        XCTAssertEqual(shelf.selectedHighlightID, "r2")
        XCTAssertTrue(view.currentPage === shelf.document?.page(at: 2))
        XCTAssertTrue(shelf.navigation.canGoBack)
    }

    func testFirstRegionAndLastRemovalKeepFitWidthViewport() async throws {
        let reader = session()
        reader.openDocument(url: try pdf())
        try await waitUntil { reader.annotationsReady }
        let host = NSHostingView(rootView: ReaderView(session: reader).frame(width: 544, height: 610))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 544, height: 610),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try await waitUntil { (reader.pdfView?.bounds.width ?? 0) > 0 }
        let view = try XCTUnwrap(reader.pdfView)
        view.autoScales = true
        view.go(to: try XCTUnwrap(reader.document?.page(at: 1)))
        host.layoutSubtreeIfNeeded()
        let width = view.bounds.width
        let location = try XCTUnwrap(ReadingLocation.capture(in: view))
        XCTAssertGreaterThanOrEqual(width, 510)
        func assertUnchanged() throws {
            let current = try XCTUnwrap(ReadingLocation.capture(in: view))
            XCTAssertEqual(view.bounds.width, width)
            XCTAssertEqual(current.pageIndex, location.pageIndex)
            XCTAssertEqual(current.autoScales, location.autoScales)
            XCTAssertEqual(current.scale, location.scale)
            let before = try XCTUnwrap(location.point)
            let after = try XCTUnwrap(current.point)
            XCTAssertEqual(before.x, after.x, accuracy: 0.001)
            XCTAssertEqual(before.y, after.y, accuracy: 0.001)
        }
        reader.saveRegion(pageIndex: 1, rect: CGRect(x: 60, y: 650, width: 100, height: 100))
        try await waitUntil { reader.highlights.count == 1 }
        host.layoutSubtreeIfNeeded()
        try assertUnchanged()
        reader.undoRegion()
        try await waitUntil { reader.highlights.isEmpty }
        host.layoutSubtreeIfNeeded()
        try assertUnchanged()
    }

    func testFilteredReviewStaysInScopeThroughEditingAndUnstarring() async throws {
        let database = Database(url: directory.appendingPathComponent("filtered.sqlite"))
        let reader = session(database: database)
        let url = try pdf()
        let document = try await DocumentRepository(database: database).upsert(
            fileHash: FileHash.sha256(of: url), fileURL: url, title: "Mixed", pageCount: 3)
        let id = try XCTUnwrap(document.id)
        let records = try ["region", "highlight", "region"].enumerated().map { index, type in
            AnnotationRecord(id: String(index), groupId: String(index), documentId: id, pageIndex: index,
                             annotationType: type, boundsJSON: try AnnotationRectCoder.encode([
                                CGRect(x: 60, y: 500, width: 180, height: 40)
                             ]), selectedText: type == "highlight" ? "text" : nil,
                             createdAt: Date(), updatedAt: Date(), isImportant: index != 1)
        }
        try await AnnotationRepository(database: database).insertAll(records)
        reader.openDocument(url: url)
        try await waitUntil { reader.annotationsReady }
        let first = try XCTUnwrap(reader.highlights.first)
        XCTAssertEqual(BookmarkFilter.text.rows(in: reader.highlights).map(\.id), ["1"])
        reader.reviewHighlight(first, filter: .regions)
        XCTAssertEqual(reader.reviewItems.map(\.id), ["0", "2"])
        reader.editRegion(id: first.id)
        reader.finishRegionEdit()
        reader.stepReview(by: 1)
        XCTAssertEqual(reader.annotationReview?.id, "2")
        XCTAssertEqual(reader.reviewIndex, 1)
        reader.reviewHighlight(first, filter: .important)
        reader.setImportant(false, groupID: first.id)
        try await waitUntil { reader.highlights.first?.isImportant == false }
        XCTAssertEqual(reader.annotationReview?.id, "0")
        XCTAssertEqual(BookmarkFilter.important.rows(in: reader.highlights).map(\.id), ["2"])
        reader.stepReview(by: 1)
        XCTAssertEqual(reader.reviewItems.map(\.id), ["2"])
        XCTAssertEqual(reader.reviewIndex, 0)
        reader.endReview()
        reader.reviewHighlight(first)
        XCTAssertEqual(reader.reviewItems.count, 3)
        XCTAssertFalse(reader.navigation.canGoBack)
    }

    func testBookmarkPresenceOnlyDiffersAtRestAndDuringApproach() {
        func presence(_ mode: BookmarkVisibility, _ x: CGFloat? = nil,
                      engaged: Bool = false, reduced: Bool = false) -> BookmarkPresence {
            BookmarkPresence(mode, x: x, engaged: engaged, reduced: reduced)
        }
        XCTAssertEqual(presence(.trace).traceOpacity, 0.24)
        XCTAssertEqual(presence(.hidden).traceOpacity, 0)
        for mode in BookmarkVisibility.allCases {
            XCTAssertEqual(presence(mode).amount, 0)
            XCTAssertEqual(presence(mode, -24), presence(mode))
            XCTAssertEqual(presence(mode, -12).amount, 0.5)
            XCTAssertEqual(presence(mode, -1, reduced: true), presence(mode))
            XCTAssertEqual(presence(mode, 0, reduced: true).amount, 1)
            XCTAssertEqual(presence(mode, engaged: true), presence(mode, 0))
            XCTAssertEqual(presence(mode, 0), presence(.hidden, 32))
            XCTAssertEqual(presence(mode, 0).traceOpacity, 0)
        }
    }

    func testClippedPageOnlyWakesFromItsEdgeAndKeepsTheTipReachable() {
        XCTAssertFalse(BookmarkPresence.canWake(distance: 19, clipped: true, awake: false))
        XCTAssertTrue(BookmarkPresence.canWake(distance: 12, clipped: true, awake: false))
        XCTAssertFalse(BookmarkPresence.canWake(distance: 13, clipped: true, awake: false))
        XCTAssertTrue(BookmarkPresence.canWake(distance: 42, clipped: true, awake: true))
        XCTAssertFalse(BookmarkPresence.canWake(distance: 43, clipped: true, awake: true))
        XCTAssertTrue(BookmarkPresence.canWake(distance: 19, clipped: false, awake: false))
    }

    func testClippedPageReturnsToVisiblePaperWithoutWakingOtherGroups() {
        var awake = false
        func move(_ distance: CGFloat, returning: Bool = false) -> Bool {
            awake = BookmarkPresence.canWake(distance: distance, clipped: true, awake: awake,
                                             returningToPaper: returning)
            return awake
        }
        XCTAssertTrue(move(6))
        XCTAssertTrue(move(38))
        XCTAssertFalse(move(65))
        XCTAssertFalse(move(36))
        XCTAssertTrue(move(36, returning: true))
        XCTAssertTrue(move(20, returning: true))
        XCTAssertFalse(move(43, returning: true))
        XCTAssertFalse(move(20))
    }

    func testOnlyVisiblePaperTakesTheFullTarget() {
        let idle = BookmarkPresence(.trace, x: nil, engaged: false, reduced: false)
        let hidden = BookmarkPresence(.hidden, x: nil, engaged: false, reduced: true)
        let shown = BookmarkPresence(.hidden, x: nil, engaged: true, reduced: true)
        XCTAssertEqual(idle.hitSize(paper: false, width: 60, height: 38), CGSize(width: 8, height: 10))
        XCTAssertEqual(hidden.hitSize(paper: false, width: 42, height: 38), .zero)
        XCTAssertEqual(shown.hitSize(paper: false, width: 42, height: 38), .zero)
        XCTAssertEqual(shown.hitSize(paper: true, width: 42, height: 38), CGSize(width: 42, height: 38))
    }

    func testBookmarkFanStaysInsideRestingOverlay() {
        func fan(_ distance: CGFloat?, count: Int = 30, settled: Bool = false) -> BookmarkFan {
            BookmarkFan(distance: distance, settled: settled, count: count, marked: false, current: false)
        }
        XCTAssertEqual(fan(nil), fan(117))
        XCTAssertEqual(fan(9), fan(0))
        XCTAssertEqual(fan(44), fan(-44))
        XCTAssertEqual(fan(nil, settled: true), fan(0))
        XCTAssertEqual(fan(0, count: 1).layers, 1)
        XCTAssertEqual(fan(0).layers, 3)
        for distance in 0...118 {
            let f = fan(CGFloat(distance))
            XCTAssertLessThan(f.length(0), BookmarkPresence.width(margin: 0, clipped: true))
            XCTAssertGreaterThan(f.length(0), f.length(1))
            XCTAssertGreaterThan(f.length(1), f.length(2))
            XCTAssertGreaterThanOrEqual(f.length(0), fan(CGFloat(distance + 1)).length(0))
        }
    }

    func testBookmarkDensityAndDirectionalPull() throws {
        let pages = [1,1,4,4,8,8,8,8,8,8,8,8,12,12,13,17,17,21,21,21,25,29,29,33,33,37,37,37]
        let records = pages.enumerated().map { i, page in
            AnnotationRecord(id: "\(i)", groupId: "\(i)", documentId: 1, pageIndex: page,
                             annotationType: "highlight", boundsJSON: "[]", createdAt: Date(), updatedAt: Date())
        }
        let items = HighlightItem.buildList(from: records)
        let groups = BookmarkGroup.layout(items, pages: 40, height: 510)
        XCTAssertEqual(groups.flatMap(\.items), items)
        XCTAssertEqual(groups.count, 9)
        XCTAssertTrue(zip(groups, groups.dropFirst()).allSatisfy { $1.y - $0.y >= 44 })
        XCTAssertEqual(groups.first?.pageRange, "2–5")
        for (upper, lower) in zip(groups, groups.dropFirst()) {
            let midpoint = (upper.anchorY + lower.anchorY) / 2
            XCTAssertLessThanOrEqual(upper.hitBand.upperBound, lower.hitBand.lowerBound)
            if lower.anchorY - upper.anchorY <= 48 {
                XCTAssertEqual(upper.hitBand.upperBound, midpoint, accuracy: 0.001)
                XCTAssertEqual(lower.hitBand.lowerBound, midpoint, accuracy: 0.001)
            } else {
                XCTAssertFalse(upper.hitBand.contains(midpoint) || lower.hitBand.contains(midpoint))
            }
        }
        XCTAssertEqual(BookmarkGroup.layout(items, pages: 40, height: 40).count, 1)
        XCTAssertTrue(BookmarkGroup.layout([], pages: 0, height: 0).isEmpty)
        let group = try XCTUnwrap(groups.first { $0.items.first?.pageIndex == 8 })
        XCTAssertEqual(group.items.count, 8)
        XCTAssertEqual(group.pageRange, "9")
        XCTAssertTrue(group.contains(page: 8))
        XCTAssertFalse(group.contains(page: 9))
        XCTAssertNil(group.target(activeID: nil))
        XCTAssertNil(group.target(activeID: "0"))
        var item = try XCTUnwrap(group.target(activeID: "6"))
        XCTAssertEqual(item.id, "6")
        var pull = BookmarkPull(groupID: group.id, target: item, dx: -35)
        XCTAssertFalse(pull.ready)
        pull.dx = 30
        XCTAssertTrue(pull.ready)
        pull.dx = 4
        XCTAssertFalse(pull.ready)
        item.isImportant = true
        var merged = group
        merged.items[0].isImportant = true
        XCTAssertEqual(merged.pullTarget(activeID: nil, dx: -12)?.id, merged.items[0].id)
        XCTAssertNil(merged.pullTarget(activeID: nil, dx: 12))
        merged.items[1].isImportant = true
        XCTAssertNil(merged.pullTarget(activeID: nil, dx: -12))
        XCTAssertTrue(BookmarkPull(groupID: group.id, target: item, dx: -25).ready)
        XCTAssertFalse(BookmarkPull(groupID: group.id, target: item, dx: 25).ready)
    }

    func testPaperTabApproachAndDiagonalTravel() {
        XCTAssertEqual(BookmarkPresence.width(margin: 80, clipped: false), 60)
        XCTAssertEqual(BookmarkPresence.width(margin: 12, clipped: false), 48)
        let start = CGPoint(x: 32, y: 100)
        let span: ClosedRange<CGFloat> = 20...270
        XCTAssertTrue(BookmarkPresence.headsToList(from: start, to: CGPoint(x: 16, y: 150), span: span))
        XCTAssertTrue(BookmarkPresence.headsToList(from: start, to: CGPoint(x: 4, y: 40), span: span))
        XCTAssertFalse(BookmarkPresence.headsToList(from: start, to: CGPoint(x: 32, y: 150), span: span))
        XCTAssertFalse(BookmarkPresence.headsToList(from: start, to: CGPoint(x: 28, y: 55), span: span))
        // Cross the gap into the list and briefly reverse over the next group.
        for point in [CGPoint(x: 12, y: 140), CGPoint(x: -2, y: 150),
                      CGPoint(x: 5, y: 152), CGPoint(x: -12, y: 170)] {
            XCTAssertTrue(BookmarkPresence.headsToList(from: start, to: point, span: span))
        }
        XCTAssertFalse(BookmarkPresence.headsToList(from: start, to: CGPoint(x: -8, y: 284), span: span))
    }

    func testPaperTabToleratesClickJitterButLatchesAnActualPull() {
        var pull = BookmarkPull(groupID: "tap", target: nil, dx: 0)
        _ = pull.move(x: 5, y: 5)
        XCTAssertFalse(pull.moved)
        _ = pull.move(x: 8, y: 0)
        _ = pull.move(x: 1, y: 0)
        XCTAssertTrue(pull.moved)
        XCTAssertFalse(pull.ready)
    }

    func testRibbonFollowsInwardPullBeyondHitArea() {
        for resting: CGFloat in [40, 46, 58] {
            var pull = BookmarkPull(groupID: "drag", target: nil, dx: 0)
            var previous = resting
            for distance in [4, 13, 14, 30, 45, 53, 54] {
                pull.dx = CGFloat(distance)
                let length = pull.paperWidth(resting: resting)
                XCTAssertGreaterThan(length, previous)
                XCTAssertLessThanOrEqual(length, resting + CGFloat(distance))
                previous = length
            }
            XCTAssertGreaterThan(previous, resting + 30)
            XCTAssertLessThan(previous, resting + BookmarkPull.previewDistance)
            pull.dx = -BookmarkPull.threshold
            XCTAssertLessThan(pull.paperWidth(resting: resting), resting)
        }
    }

    func testBookmarkPullLatchesUntilReleaseAndRejectsVerticalSlips() {
        var pull = BookmarkPull(groupID: "test", target: nil, dx: 0)
        XCTAssertEqual(pull.move(x: 2, y: 3), .none)
        XCTAssertFalse(pull.moved)
        XCTAssertEqual(pull.move(x: 53, y: 0), .none)
        XCTAssertEqual(pull.move(x: 54, y: 4), .preview)
        XCTAssertEqual(pull.move(x: 15, y: 55), .none)
        XCTAssertEqual(pull.move(x: 15, y: 56), .step(1))
        XCTAssertEqual(pull.move(x: -30, y: 4), .step(-1))
        XCTAssertTrue(pull.borrowing)
        XCTAssertFalse(pull.ready)
        var slip = BookmarkPull(groupID: "test", target: nil, dx: 0)
        XCTAssertEqual(slip.move(x: 12, y: 38), .cancel)
    }

    func testTextMarkPreservesPaperAcrossReopenReviewAndRecall() async throws {
        let suite = UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = ReaderSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        settings.autoTranslateOnHighlight = true
        let db = Database(url: directory.appendingPathComponent("text-marks.sqlite"))
        let repo = AnnotationRepository(database: db)
        let reader = session(database: db, settings: settings)
        let file = try pdf()
        reader.openDocument(url: file)
        try await waitUntil { reader.annotationsReady }
        let id = try XCTUnwrap(reader.documentId)
        let pages = try [0, 1].map { i in
            PageSelection(pageIndex: i, page: try XCTUnwrap(reader.document?.page(at: i)),
                          lineRects: [CGRect(x: 65, y: 800, width: 100, height: 15)], text: "Page \(i)")
        }
        let snapshot = SelectionSnapshot(pages: pages, rawText: "Page 0\n\nPage 1")
        reader.handleSelectionChanged(snapshot)
        reader.markSelection()
        let mark = try XCTUnwrap(reader.highlights.first)
        XCTAssertTrue(mark.isTextMark)
        XCTAssertFalse(reader.hasSelection)
        XCTAssertNil(reader.translation.current)
        XCTAssertTrue(pages.allSatisfy { $0.page.annotations.isEmpty })
        reader.setImportant(true, groupID: mark.id)
        try await waitUntil { reader.highlights.first?.isImportant == true }
        reader.handleSelectionChanged(snapshot)
        reader.markSelection()
        XCTAssertEqual(reader.highlights.map(\.id), [mark.id])
        let rows = try await repo.list(forDocumentId: id)
        XCTAssertEqual(rows.map(\.annotationType), ["mark", "mark"])
        XCTAssertTrue(rows.allSatisfy { $0.color == nil && $0.isImportant })
        reader.closeDocument()

        let reopened = session(database: db, settings: settings)
        reopened.openDocument(url: file)
        try await waitUntil { reopened.annotationsReady }
        let (view, window) = try attachView(to: reopened)
        defer { window.close() }
        let item = try XCTUnwrap(BookmarkFilter.text.rows(in: reopened.highlights).first)
        XCTAssertTrue(item.isTextMark && item.isImportant)
        XCTAssertEqual(item.markLines?[0], pages[0].lineRects)
        XCTAssertEqual(item.markLines?[1], pages[1].lineRects)
        XCTAssertEqual(item.anchorRect, pages[0].lineRects[0])
        XCTAssertEqual(item.endPageIndex, 1)
        XCTAssertEqual(item.selectedText, snapshot.rawText)
        let start = try XCTUnwrap(ReadingLocation.capture(in: view))
        reopened.reviewHighlight(item)
        XCTAssertEqual(reopened.annotationReview?.id, mark.id)
        let preview = ReviewPDFView(frame: view.bounds)
        preview.displayMode = .singlePageContinuous
        preview.autoScales = false
        view.addSubview(preview)
        let document = try XCTUnwrap(reopened.document)
        preview.show(item, in: document, appearance: .original)
        preview.layoutSubtreeIfNeeded()
        let marker = try XCTUnwrap(preview.subviews.compactMap { $0 as? RegionMarker }.first)
        let rect = preview.convert(try XCTUnwrap(item.anchorRect), from: try XCTUnwrap(document.page(at: 0)))
        XCTAssertEqual(marker.previewLines.first, marker.convert(rect.standardized, from: preview))
        XCTAssertNil(marker.hitTest(.zero))
        preview.removeFromSuperview()
        reopened.endReview()
        try assertUnmoved(view, from: start)
        for page in 0...1 {
            XCTAssertTrue(try XCTUnwrap(reopened.document?.page(at: page)).annotations.isEmpty)
        }
        var recall = repo.recallChanges().makeAsyncIterator()
        let entries = try await recall.next()
        XCTAssertEqual(entries?.map(\.item.id), [mark.id])
        XCTAssertTrue(HighlightMarkdownExporter.export(title: "Paper", items: [item],
                                                      includeTranslations: false).contains("Page 1"))
        reopened.deleteAnnotation(groupId: mark.id)
        try await waitUntil { reopened.highlights.isEmpty }
        let remaining = try await repo.list(forDocumentId: id)
        XCTAssertTrue(remaining.isEmpty)
    }

    func testMarkFailureAndImmediateRemovalLeaveExistingHighlightIntact() async throws {
        let db = Database(url: directory.appendingPathComponent("mark-write.sqlite"))
        let reader = session(database: db)
        reader.openDocument(url: try pdf())
        try await waitUntil { reader.annotationsReady }
        let page = try XCTUnwrap(reader.document?.page(at: 0))
        let selection = PageSelection(pageIndex: 0, page: page,
                                      lineRects: [CGRect(x: 50, y: 720, width: 108, height: 16)], text: "Original")
        let snapshot = SelectionSnapshot(pages: [selection], rawText: selection.text)
        reader.handleSelectionChanged(snapshot)
        reader.highlightSelection()
        let original = try XCTUnwrap(reader.highlights.first)
        try await waitUntil { reader.lastBookmarkSave?.id == original.id }
        reader.handleSelectionChanged(snapshot)
        reader.markSelection()
        let mark = try XCTUnwrap(reader.highlights.first(where: \.isTextMark))
        reader.deleteAnnotation(groupId: mark.id)
        try await waitUntil { reader.highlights.count == 1 }
        try await db.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER deny_mark BEFORE INSERT ON annotations WHEN NEW.annotation_type = 'mark' BEGIN SELECT RAISE(ABORT, 'failed'); END")
        }
        reader.handleSelectionChanged(snapshot)
        reader.markSelection()
        try await waitUntil { reader.persistenceNotice?.message.contains("无法保存标记") == true }
        XCTAssertEqual(reader.highlights.map(\.id), [original.id])
        XCTAssertEqual(page.annotations.count, 1)
        let rows = try await AnnotationRepository(database: db).list(forDocumentId: try XCTUnwrap(reader.documentId))
        XCTAssertEqual(rows.map(\.annotationType), ["highlight"])
    }

    func testImportanceImmediatelyAfterCreationReopenUndoAndWriteFailure() async throws {
        let database = Database(url: directory.appendingPathComponent("bookmarks.sqlite"))
        let reader = session(database: database)
        let file = try pdf()
        reader.openDocument(url: file)
        try await waitUntil { reader.annotationsReady }
        let pages = try [0, 1].map { i in
            PageSelection(pageIndex: i, page: try XCTUnwrap(reader.document?.page(at: i)),
                          lineRects: [CGRect(x: 65, y: 800, width: 100, height: 15)], text: "Page \(i)")
        }
        reader.handleSelectionChanged(SelectionSnapshot(pages: pages, rawText: "Page 0\nPage 1"))
        reader.highlightSelection()
        let group = try XCTUnwrap(reader.activeHighlightID)
        reader.setImportant(true, groupID: group)
        try await waitUntil { reader.highlights.first?.isImportant == true }
        let repository = AnnotationRepository(database: database)
        let id = try XCTUnwrap(reader.documentId)
        let stored = try await repository.list(forDocumentId: id)
        XCTAssertEqual(stored.map(\.isImportant), [true, true])
        reader.closeDocument()
        let reopened = session(database: database)
        reopened.openDocument(url: file)
        try await waitUntil { reopened.annotationsReady }
        XCTAssertEqual(reopened.highlights.map(\.isImportant), [true])
        reopened.setImportant(false, groupID: group)
        try await waitUntil { reopened.importanceChange?.isImportant == false }
        reopened.undoImportance()
        try await waitUntil { reopened.highlights.first?.isImportant == true }
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER deny_star BEFORE UPDATE OF is_important ON annotations BEGIN SELECT RAISE(ABORT, 'failed'); END")
        }
        reopened.setImportant(false, groupID: group)
        try await waitUntil { reopened.persistenceNotice != nil }
        XCTAssertEqual(reopened.highlights.map(\.isImportant), [true])
        let after = try await repository.list(forDocumentId: id)
        XCTAssertEqual(after.map(\.isImportant), [true, true])
        XCTAssertEqual(after.map(\.selectedText), stored.map(\.selectedText))
    }

    func testAnnotationReviewKeepsReaderPositionAndHistoryUntilExplicitJump() async throws {
        let database = Database(url: directory.appendingPathComponent("review.sqlite"))
        let reader = session(database: database)
        let url = try pdf(pages: 20)
        let docID = try await DocumentRepository(database: database).upsert(
            fileHash: FileHash.sha256(of: url), fileURL: url, title: "Review", pageCount: 20)
        let id = try XCTUnwrap(docID.id)
        let records = try [(8, 600, "a"), (8, 280, "b"), (9, 30, "c"), (10, 790, "c")].map { page, y, group in
            AnnotationRecord(id: UUID().uuidString, groupId: group, documentId: id,
                             pageIndex: page, annotationType: "highlight",
                             boundsJSON: try AnnotationRectCoder.encode([CGRect(x: 70, y: CGFloat(y), width: 100, height: 16)]),
                             selectedText: group, createdAt: Date(), updatedAt: Date())
        }
        let repository = AnnotationRepository(database: database)
        try await repository.insertAll(records)
        reader.openDocument(url: url)
        try await waitUntil { reader.annotationsReady }
        let (view, window) = try attachView(to: reader)
        defer { window.close() }
        let doc = try XCTUnwrap(reader.document)
        view.go(to: try XCTUnwrap(doc.page(at: 19)))
        let origin = try XCTUnwrap(ReadingLocation.capture(in: view))
        XCTAssertEqual(origin.pageIndex, 19)
        reader.handlePageChanged(to: origin.pageIndex)
        XCTAssertEqual(reader.highlights.count, 3)
        let members = Set(reader.highlights.prefix(2).map(\.id))
        let context = DocumentSession.BookmarkContext(trigger: .pull, anchorY: 148, members: members)
        reader.reviewHighlight(reader.highlights[2])
        let pinned = reader.annotationReview
        XCTAssertEqual(reader.reviewReturnTitle, "回到第 20 页")
        reader.reviewHighlight(reader.highlights[0], bookmark: context)
        XCTAssertEqual(reader.reviewReturnTitle, "回到预览")
        XCTAssertEqual(reader.reviewItems.count, 2)
        reader.stepReview(by: 1)
        reader.stepReview(by: 1)
        XCTAssertEqual(reader.reviewIndex, 1)
        reader.releaseBookmark(.space)
        XCTAssertEqual(reader.annotationReview?.bookmark, context)
        reader.releaseBookmark(.pull)
        XCTAssertEqual(reader.annotationReview, pinned)
        XCTAssertEqual(reader.reviewReturnTitle, "回到第 20 页")
        reader.endReview()
        reader.reviewHighlight(reader.highlights[0], bookmark: context)
        XCTAssertEqual(reader.reviewReturnTitle, "回到第 20 页")
        reader.endReview(momentaryOnly: true)
        XCTAssertNil(reader.annotationReview)
        XCTAssertEqual(ReadingLocation.capture(in: view), origin)
        XCTAssertFalse(reader.navigation.canGoBack)
        let preview = ReviewPDFView(frame: view.bounds)
        preview.displayMode = .singlePageContinuous
        preview.autoScales = false
        let previewWindow = NSWindow(contentRect: preview.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        previewWindow.isReleasedWhenClosed = false
        previewWindow.contentView = preview
        defer { previewWindow.close() }
        reader.reviewHighlight(try XCTUnwrap(reader.highlights.first), momentary: true)
        reader.stepReview(by: -1)
        for index in 0..<3 {
            XCTAssertEqual(reader.reviewIndex, index)
            let item = reader.highlights[try XCTUnwrap(reader.reviewIndex)]
            preview.show(item, in: doc, appearance: .original)
            preview.layoutSubtreeIfNeeded()
            let page = try XCTUnwrap(doc.page(at: item.pageIndex))
            let rect = preview.convert(try XCTUnwrap(item.anchorRect), from: page)
            XCTAssertTrue(preview.bounds.contains(rect), "Offscreen focus at \(rect)")
            let pageFrame = preview.convert(page.bounds(for: .cropBox), from: page)
            let clip = try XCTUnwrap(preview.documentView?.enclosingScrollView?.contentView)
            let visible = preview.convert(clip.bounds, from: clip)
            XCTAssertLessThanOrEqual(pageFrame.minY, visible.minY + 1)
            XCTAssertGreaterThanOrEqual(pageFrame.maxY, visible.maxY - 1)
            reader.stepReview(by: 1)
        }
        XCTAssertEqual(reader.reviewIndex, 2)
        XCTAssertEqual(reader.highlights.last?.endPageIndex, 10)
        reader.endReview(momentaryOnly: true)
        XCTAssertNil(reader.annotationReview)
        let target = try XCTUnwrap(reader.highlights.first)
        reader.reviewHighlight(target)
        reader.endReview(momentaryOnly: true)
        XCTAssertEqual(reader.reviewIndex, 0)
        XCTAssertEqual(ReadingLocation.capture(in: view), origin)
        XCTAssertFalse(reader.navigation.canGoBack)
        reader.jumpToHighlight(target)
        XCTAssertNil(reader.annotationReview)
        XCTAssertTrue(reader.navigation.canGoBack)
        XCTAssertEqual(reader.navigation.goBack(saving: nil), origin)
        reader.reviewHighlight(target)
        reader.toggleSearch(open: true)
        XCTAssertNil(reader.annotationReview)
        reader.toggleSearch(open: false)
        reader.isSidebarVisible = true
        reader.sidebarTab = .annotations
        reader.reviewHighlight(target, momentary: true)
        reader.sidebarTab = .outline
        XCTAssertNil(reader.annotationReview)
        reader.sidebarTab = .annotations
        reader.reviewHighlight(target)
        reader.deleteAnnotation(groupId: target.id)
        try await waitUntil { reader.annotationReview == nil }
        reader.reviewHighlight(try XCTUnwrap(reader.highlights.last))
        reader.closeDocument()
        XCTAssertNil(reader.annotationReview)
    }

    func testCitationMatcherDoesNotInterceptSectionTitles() {
        for text in ["1.2 系统设计", "见第 3 章", "Figure 3", "1234", "[12", "12]", "12.3"] {
            XCTAssertNil(PDFKitRepresentable.Coordinator.referenceNumber(in: text), text)
        }
        for text in ["12", "[12]", "[12, 13]", "12–15", " [12] "] {
            XCTAssertEqual(PDFKitRepresentable.Coordinator.referenceNumber(in: text), 12, text)
        }
    }

    func testOutlineUsesPagePointAndKeepsParentForIdenticalDestinations() {
        let entries = [
            FlatOutlineEntry(id: "chapter", pageIndex: 0, ancestorIDs: [], point: CGPoint(x: 0, y: 800)),
            FlatOutlineEntry(id: "first", pageIndex: 0, ancestorIDs: ["chapter"], point: CGPoint(x: 0, y: 800)),
            FlatOutlineEntry(id: "second", pageIndex: 0, ancestorIDs: ["chapter"], point: CGPoint(x: 0, y: 400))
        ]
        XCTAssertEqual(FlatOutlineEntry.active(in: entries, at: ReadingLocation(pageIndex: 0, point: CGPoint(x: 0, y: 650)))?.id, "chapter")
        XCTAssertEqual(FlatOutlineEntry.active(in: entries, at: ReadingLocation(pageIndex: 0, point: CGPoint(x: 0, y: 300)))?.id, "second")
    }

    func testCrossPageHighlightsUseExactPageTextAndFailedDeleteKeepsDisplay() async throws {
        let database = Database(url: directory.appendingPathComponent("annotations.sqlite"))
        let reader = session(database: database)
        reader.openDocument(url: try pdf())
        try await waitUntil { reader.annotationsReady }
        let doc = try XCTUnwrap(reader.document)
        let page0 = try XCTUnwrap(doc.page(at: 0))
        let page1 = try XCTUnwrap(doc.page(at: 1))
        let pages = [PageSelection(pageIndex: 0, page: page0, lineRects: [CGRect(x: 60, y: 760, width: 100, height: 20)], text: "Short"),
                     PageSelection(pageIndex: 1, page: page1, lineRects: [CGRect(x: 60, y: 760, width: 300, height: 20)], text: "A much longer second page selection")]
        let records = try XCTUnwrap(reader.annotationService).createHighlight(
            snapshot: SelectionSnapshot(pages: pages, rawText: "Short\n\nA much longer second page selection"),
            documentId: try XCTUnwrap(reader.documentId))
        XCTAssertEqual(records.map(\.selectedText), pages.map { Optional($0.text) })
        let repository = AnnotationRepository(database: database)
        try await repository.insertAll(records)
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER deny_delete BEFORE DELETE ON annotations BEGIN SELECT RAISE(ABORT, 'test failure'); END")
        }
        reader.deleteAnnotation(groupId: records[0].groupId)
        try await waitUntil { reader.persistenceNotice != nil }
        XCTAssertEqual(page0.annotations.count, 1)
        XCTAssertEqual(page1.annotations.count, 1)
        let stored = try await repository.list(forDocumentId: try XCTUnwrap(reader.documentId))
        XCTAssertEqual(stored.count, 2)
    }
}
