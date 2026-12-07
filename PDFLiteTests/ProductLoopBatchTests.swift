import AppKit
import PDFKit
import XCTest

/// Regression and unit tests for the Product Loop batch:
/// - Annotations sidebar model, reading-order sort, translation binding/fallback, Markdown export
/// - Highlight hover translation preview lifecycle
/// - Contextual search result snippet extraction and direct match selection
/// - Smart floating-card copy (`TextCleaner`)
/// - Encrypted PDF password unlock flow
/// - Bookshelf reading progress & 30-item recents cap
@MainActor
final class ProductLoopBatchTests: XCTestCase {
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
        try FileManager.default.removeItem(at: directory)
    }

    private func makeDatabase() -> Database {
        Database(url: directory.appendingPathComponent(UUID().uuidString + ".sqlite"))
    }

    private func makeSession(database: Database) -> DocumentSession {
        let session = DocumentSession(
            documentRepository: DocumentRepository(database: database),
            annotationRepository: AnnotationRepository(database: database),
            translationRepository: TranslationRepository(database: database),
            didOpenDocument: { _ in }
        )
        sessions.append(session)
        return session
    }

    private func makePDF(name: String = "paper", pages: [String] = ["Alpha page one", "Beta page two"]) throws -> URL {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        var box = CGRect(x: 0, y: 0, width: 600, height: 800)
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
        for text in pages {
            context.beginPDFPage(nil)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            (text as NSString).draw(
                at: CGPoint(x: 60, y: 700),
                withAttributes: [.font: NSFont.systemFont(ofSize: 16)]
            )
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
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(predicate(), "Timed out waiting for condition")
    }

    // MARK: - HighlightItem & Markdown Export

    func testHighlightBuildListGroupsMultiPageOrdersTopDownAndResolvesTranslations() throws {
        let now = Date()
        let upperRects = try AnnotationRectCoder.encode([CGRect(x: 50, y: 650, width: 200, height: 14)])
        let lowerRects = try AnnotationRectCoder.encode([CGRect(x: 50, y: 200, width: 200, height: 14)])

        let rLower = AnnotationRecord(
            id: "a1", groupId: "g-lower", documentId: 1, pageIndex: 0,
            annotationType: "highlight", boundsJSON: lowerRects, color: "#FFFF0059",
            selectedText: "trans-\nformer model", noteContent: nil, translationId: nil,
            createdAt: now, updatedAt: now
        )
        let rUpper = AnnotationRecord(
            id: "a2", groupId: "g-upper", documentId: 1, pageIndex: 0,
            annotationType: "highlight", boundsJSON: upperRects, color: "#FFFF0059",
            selectedText: "Attention is all you need", noteContent: nil, translationId: 42,
            createdAt: now.addingTimeInterval(5), updatedAt: now.addingTimeInterval(5)
        )
        let rSpanPage1 = AnnotationRecord(
            id: "a3", groupId: "g-span", documentId: 1, pageIndex: 1,
            annotationType: "highlight", boundsJSON: upperRects, color: "#FFFF0059",
            selectedText: "First half", noteContent: nil, translationId: nil,
            createdAt: now.addingTimeInterval(10), updatedAt: now.addingTimeInterval(10)
        )
        let rSpanPage2 = AnnotationRecord(
            id: "a4", groupId: "g-span", documentId: 1, pageIndex: 2,
            annotationType: "highlight", boundsJSON: lowerRects, color: "#FFFF0059",
            selectedText: "Second half", noteContent: nil, translationId: nil,
            createdAt: now.addingTimeInterval(10), updatedAt: now.addingTimeInterval(10)
        )

        let explicitTranslation = TranslationRecord(
            id: 42, documentId: 1, pageIndex: 0, textHash: "h1",
            sourceText: "Attention is all you need", targetText: "注意力就是你所需要的全部",
            provider: "deepseek", model: "deepseek-chat", createdAt: now
        )
        let fallbackTranslation = TranslationRecord(
            id: 99, documentId: 1, pageIndex: 0, textHash: "h2",
            sourceText: "transformer model", targetText: "Transformer 模型",
            provider: "deepseek", model: "deepseek-chat", createdAt: now
        )

        let items = HighlightItem.buildList(
            from: [rLower, rUpper, rSpanPage1, rSpanPage2],
            translationsById: [42: explicitTranslation],
            translationsBySourceText: ["transformer model": fallbackTranslation]
        )

        XCTAssertEqual(items.map(\.groupId), ["g-upper", "g-lower", "g-span"])
        XCTAssertEqual(items[0].translationText, "注意力就是你所需要的全部")
        XCTAssertEqual(items[1].cleanedText, "transformer model")
        XCTAssertEqual(items[1].translationText, "Transformer 模型", "Fallback by cleaned source_text must resolve")
        XCTAssertEqual(items[2].pageLabel, "第 2–3 页")
        XCTAssertEqual(items[2].cleanedText, "First half\n\nSecond half")
    }

    func testMarkdownExporterFormatsPagesQuotesAndOptionalTranslations() {
        let now = Date()
        let items = [
            HighlightItem(
                groupId: "g1", pageIndex: 2, endPageIndex: 2,
                anchorRect: CGRect(x: 0, y: 500, width: 100, height: 12),
                selectedText: "Line one\n\nLine two", cleanedText: "Line one\n\nLine two",
                colorHex: nil, translationId: 1, translationText: "第一行，第二行", createdAt: now
            ),
            HighlightItem(
                groupId: "g2", pageIndex: 0, endPageIndex: 0,
                anchorRect: CGRect(x: 0, y: 600, width: 100, height: 12),
                selectedText: "Abstract claim", cleanedText: "Abstract claim",
                colorHex: nil, translationId: nil, translationText: nil, createdAt: now
            )
        ]

        let withTranslations = HighlightMarkdownExporter.export(
            title: "FlashAttention",
            items: items,
            includeTranslations: true
        )
        XCTAssertEqual(
            withTranslations,
            """
            # FlashAttention

            ## 第 1 页

            > Abstract claim

            ## 第 3 页

            > Line one
            >
            > Line two

            **译文**：第一行，第二行
            """
        )

        let withoutTranslations = HighlightMarkdownExporter.export(
            title: "FlashAttention",
            items: items,
            includeTranslations: false
        )
        XCTAssertFalse(withoutTranslations.contains("**译文**"))
        XCTAssertEqual(HighlightMarkdownExporter.export(title: "Empty", items: [], includeTranslations: true), "")
    }

    // MARK: - Smart Floating Copy

    func testCleanedCopyTextJoinsHyphenatedWordsAndVisualLineWraps() throws {
        let url = try makePDF(pages: ["Hello world"])
        let doc = try XCTUnwrap(PDFDocument(url: url))
        let page = try XCTUnwrap(doc.page(at: 0))
        let snapshot = SelectionSnapshot(
            pages: [PageSelection(pageIndex: 0, page: page, lineRects: [CGRect(x: 0, y: 0, width: 10, height: 10)], text: "")],
            rawText: "We propose a trans-\nformer archi-\ntecture.\n\nSecond line\ncontinues here."
        )

        XCTAssertEqual(
            DocumentSession.cleanedCopyText(for: snapshot),
            "We propose a transformer architecture.\n\nSecond line continues here."
        )
    }

    // MARK: - Encrypted PDF Unlock

    func testEncryptedPDFPromptsForPasswordAndUnlocksIntoReader() async throws {
        let plainURL = try makePDF(name: "plain", pages: ["Secret theorem 1", "Secret proof 2"])
        let plainDoc = try XCTUnwrap(PDFDocument(url: plainURL))
        let lockedURL = directory.appendingPathComponent("locked.pdf")
        let wrote = plainDoc.write(to: lockedURL, withOptions: [
            .userPasswordOption: "open-sesame",
            .ownerPasswordOption: "owner-secret"
        ])
        XCTAssertTrue(wrote)

        let db = makeDatabase()
        let session = makeSession(database: db)
        session.openDocument(url: lockedURL)

        try await waitUntil { session.lockedDocumentPrompt != nil }
        XCTAssertNil(session.loadError)
        XCTAssertFalse(session.hasDocument)
        XCTAssertFalse(session.canAcceptOpen, "Locked prompt must hold window reservation")

        XCTAssertFalse(session.unlockLockedDocument(password: "wrong"))
        XCTAssertEqual(session.lockedDocumentPrompt?.errorMessage, "密码不正确，请重试")

        XCTAssertTrue(session.unlockLockedDocument(password: "open-sesame"))
        XCTAssertNil(session.lockedDocumentPrompt)

        try await waitUntil { session.hasDocument && session.annotationsReady }
        XCTAssertEqual(session.pageCount, 2)
        XCTAssertFalse(session.isLikelyScanned)
    }

    func testCancellingLockedPromptReleasesSession() async throws {
        let plainURL = try makePDF(name: "plain2", pages: ["Locked content"])
        let plainDoc = try XCTUnwrap(PDFDocument(url: plainURL))
        let lockedURL = directory.appendingPathComponent("locked-cancel.pdf")
        XCTAssertTrue(plainDoc.write(to: lockedURL, withOptions: [
            .userPasswordOption: "pw",
            .ownerPasswordOption: "owner"
        ]))

        let session = makeSession(database: makeDatabase())
        session.openDocument(url: lockedURL)
        try await waitUntil { session.lockedDocumentPrompt != nil }

        session.cancelLockedDocument()
        XCTAssertNil(session.lockedDocumentPrompt)
        XCTAssertTrue(session.canAcceptOpen)
    }

    // MARK: - Bookshelf Progress & 30-Item Recents Cap

    func testBookshelfReadingProgressLookupAndFraction() async throws {
        let db = makeDatabase()
        let repo = DocumentRepository(database: db)
        let urlA = directory.appendingPathComponent("a.pdf").standardizedFileURL
        let urlB = directory.appendingPathComponent("b.pdf").standardizedFileURL
        let urlC = directory.appendingPathComponent("c.pdf").standardizedFileURL

        let docA = try await repo.upsert(fileHash: "ha", fileURL: urlA, title: "A", pageCount: 10)
        try await repo.updateReadingState(documentId: try XCTUnwrap(docA.id), location: ReadingLocation(pageIndex: 4))

        _ = try await repo.upsert(fileHash: "hb", fileURL: urlB, title: "B", pageCount: 10) // still page 0
        _ = try await repo.upsert(fileHash: "hc", fileURL: urlC, title: "C", pageCount: 1)  // single page

        let progress = try await repo.readingProgress(forURLs: [urlA, urlB, urlC])
        XCTAssertEqual(progress[urlA.path]?.fraction ?? -1, 0.5, accuracy: 0.0001)
        XCTAssertNil(progress[urlB.path]?.fraction, "Page 1 stays visually quiet on the bookshelf")
        XCTAssertNil(progress[urlC.path]?.fraction, "Single-page docs do not show a progress bar")
    }

    func testRecentFilesServiceKeepsUpToThirtyItems() throws {
        let suiteName = "com.pdflite.tests.recents.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let service = RecentFilesService(defaults: defaults)
        for index in 0..<35 {
            service.add(directory.appendingPathComponent("paper-\(index).pdf"))
        }
        XCTAssertEqual(service.recentFiles.count, 30)
        XCTAssertEqual(service.recentFiles.first?.url.lastPathComponent, "paper-34.pdf")
        XCTAssertEqual(service.recentFiles.last?.url.lastPathComponent, "paper-5.pdf")
    }

    // MARK: - Search Result Snippets & Direct Selection

    func testSearchResultSnippetSlicesContextAndCollapsesWhitespace() {
        let pageText = "Introduction\nWe introduce FlashAttention, an IO-aware\nexact attention algorithm for long sequences." as NSString
        let range = pageText.range(of: "FlashAttention")

        let snippet = SearchResultSnippet.slice(
            pageText: pageText,
            matchRange: range,
            pageIndex: 2,
            leadingChars: 14,
            trailingChars: 24
        )
        XCTAssertEqual(snippet.pageIndex, 2)
        XCTAssertEqual(snippet.match, "FlashAttention")
        XCTAssertTrue(snippet.prefix.hasPrefix("…"))
        XCTAssertTrue(snippet.prefix.contains("introduce "))
        XCTAssertTrue(snippet.suffix.hasSuffix("…"))
        XCTAssertFalse(snippet.suffix.contains("\n"))
    }

    func testSearchServiceSelectNavigatesToRequestedIndex() async throws {
        let url = try makePDF(pages: ["Token alpha here", "Token beta here", "Token gamma here"])
        let doc = try XCTUnwrap(PDFDocument(url: url))

        let search = SearchService()
        var navigatedTexts: [String] = []
        search.onNavigate = { selection in
            navigatedTexts.append(selection.string ?? "")
        }

        search.query = "Token"
        search.search(in: doc)
        try await waitUntil { !search.isSearching && search.results.count == 3 }

        search.select(at: 2)
        XCTAssertEqual(search.currentIndex, 2)
        XCTAssertEqual(navigatedTexts.last, "Token")
        // Out-of-bounds select is a safe no-op.
        search.select(at: 99)
        XCTAssertEqual(search.currentIndex, 2)
    }

    // MARK: - Highlight Hover Preview Lifecycle

    func testHighlightHoverResolvesFallbackTranslationAndDismissesOnScroll() async throws {
        let url = try makePDF(pages: ["Attention mechanism improves translation quality."])
        let db = makeDatabase()
        let docRepo = DocumentRepository(database: db)
        let annotRepo = AnnotationRepository(database: db)
        let transRepo = TranslationRepository(database: db)

        let hash = try FileHash.sha256(of: url)
        let docRecord = try await docRepo.upsert(fileHash: hash, fileURL: url, title: "paper", pageCount: 1)
        let docId = try XCTUnwrap(docRecord.id)

        // Seed a highlight WITHOUT translation_id and a separate translation row with matching cleaned text.
        let now = Date()
        let rectJSON = try AnnotationRectCoder.encode([CGRect(x: 60, y: 700, width: 180, height: 16)])
        let record = AnnotationRecord(
            id: "a-hover", groupId: "g-hover", documentId: docId, pageIndex: 0,
            annotationType: "highlight", boundsJSON: rectJSON, color: "#FFFF0059",
            selectedText: "Attention\nmechanism", noteContent: nil, translationId: nil,
            createdAt: now, updatedAt: now
        )
        try await annotRepo.insertAll([record])
        _ = try await transRepo.insert(TranslationRecord(
            id: nil, documentId: docId, pageIndex: 0, textHash: "hash-hover",
            sourceText: "Attention mechanism", targetText: "注意力机制",
            provider: "deepseek", model: "deepseek-chat", createdAt: now
        ))

        let session = makeSession(database: db)
        session.openDocument(url: url)
        try await waitUntil { session.annotationsReady && session.highlights.count == 1 }

        XCTAssertEqual(session.highlights.first?.translationText, "注意力机制")

        // Hover triggers preview after dwell debounce.
        let anchor = NSRect(x: 100, y: 200, width: 120, height: 18)
        session.handleHighlightHover(HighlightHoverContext(groupId: "g-hover", screenRect: anchor))
        XCTAssertNil(session.highlightPreview, "Hover must dwell briefly before showing")
        try await waitUntil { session.highlightPreview?.item.groupId == "g-hover" }
        XCTAssertEqual(session.highlightPreview?.item.translationText, "注意力机制")

        // Scrolling immediately dismisses the preview.
        session.handleScrollActivity()
        XCTAssertNil(session.highlightPreview)

        // Deleting the annotation removes it from the live sidebar list too.
        session.deleteAnnotation(groupId: "g-hover")
        try await waitUntil { session.highlights.isEmpty }
    }
}
