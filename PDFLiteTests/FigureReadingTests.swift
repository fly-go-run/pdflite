import AppKit
import PDFKit
import SwiftUI
import XCTest

@MainActor
final class FigureReadingTests: XCTestCase {
    private var directory: URL!
    private var configURL: URL { directory.appendingPathComponent("config.json") }
    private var endpoint: URL!
    private var config: TranslationConfig {
        TranslationConfig(apiKey: "stub", endpoint: endpoint, model: "deepseek-flash")
    }

    override func setUp() async throws {
        directory = try PaperFixtures.makeTempDirectory()
        endpoint = StubURLProtocol.register(.init(chunks: [
            SSE.delta("平均误差为 "), SSE.delta("4.2%。\n@"), SSE.delta("@4.2%|100|200|400|350"), SSE.done
        ]))
        try ConfigLoader.save(config, to: configURL)
    }

    override func tearDown() async throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func reading() throws -> FigureReading {
        let doc = try PaperFixtures.makeDocument(pages: [["Mean error 4.2%","private page content"]], in: directory)
        let region = CGRect(x: 35, y: 858, width: 100, height: 15)
        let image = try XCTUnwrap(FigurePreviewService.renderRegion(region, of: try XCTUnwrap(doc.page(at: 0))))
        return FigureReading(pageIndex: 0, rect: region,
                             image: try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil)),
                             configURL: configURL, network: StubURLProtocol.makeSession())
    }

    func testOnlyOneInlineCropAndNoSurroundingText() throws {
        let client = DeepSeekClient(config: config)
        let data = try XCTUnwrap(NSBitmapImageRep(cgImage: reading().image).representation(using: .png, properties: [:]))
        let request = try client.makeRequest(messages: FigureTask.explain.messages, imagePNG: data)
        let body = try XCTUnwrap(request.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 2)
        let content = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
        XCTAssertEqual(content.compactMap { $0["type"] as? String }, ["text","image_url"])
        let part = try XCTUnwrap(content[1]["image_url"] as? [String: String])
        XCTAssertEqual(part["url"], "data:image/png;base64," + data.base64EncodedString())
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("private page content"))
        let ordinary = try client.makeRequest(messages: PromptBuilder.messages(sourceText: "hello"))
        XCTAssertFalse(String(decoding: try XCTUnwrap(ordinary.httpBody), as: UTF8.self).contains("image_url"))
    }

    func testAnchorsRequireValidBoundsAndMatchingProse() {
        let answer = FigureAnswer("""
        4.2% 和 6.3%
        @@missing|1|2|3|4
        @@4.2%|0|10|1001|22
        @@4.2%|2|0|2|60
        @@4.2%|-1|0|3|10
        @@6.3%|4|a|3|5
        @@6.3%|100|150|200|300
        @@6.3%|200|150|250|300
        """, finished: true)
        XCTAssertEqual(answer.text, "4.2% 和 6.3%")
        XCTAssertEqual(answer.anchors.map(\.phrase), ["6.3%"])
        XCTAssertEqual(answer.anchors.first?.rect.minY, 0.15)
        XCTAssertEqual(FigureAnswer("原文\n@", finished: false).text, "原文")
        XCTAssertEqual(FigureAnswer("原文\n@@原文|1|2|3|4", finished: false).anchors.count, 0)
    }

    func testPreviewIsLocalAndExplicitSendStreams() async throws {
        let state = try reading()
        XCTAssertTrue(StubURLProtocol.requests(for: endpoint).isEmpty)
        state.send(.explain)
        state.send(.translate)
        try await pollUntil { !state.streaming }
        XCTAssertNil(state.error)
        XCTAssertEqual(state.answer.text, "平均误差为 4.2%。")
        XCTAssertEqual(state.answer.anchors.map(\.phrase), ["4.2%"])
        XCTAssertEqual(StubURLProtocol.requests(for: endpoint).count, 1)
        state.send(.translate)
        XCTAssertTrue(state.answer.text.isEmpty)
        try await pollUntil { !state.streaming }
        XCTAssertEqual(state.mode, .translate)
        XCTAssertEqual(StubURLProtocol.requests(for: endpoint).count, 2)
    }

    func testStopAndRetryRejectsTruncatedAndEchoedResponses() async throws {
        let state = try reading()
        StubURLProtocol.update(endpoint, to: .init(chunks: [SSE.delta("部分")], ending: .hang))
        state.send(.translate)
        try await pollUntil { state.answer.text == "部分" }
        state.stop()
        try await pollUntil { StubURLProtocol.wasStopped(self.endpoint) }
        XCTAssertTrue(StubURLProtocol.wasStopped(endpoint))
        StubURLProtocol.update(endpoint, to: .init(chunks: [SSE.delta("一半\n@@一半|1|2|3|4")]))
        state.send(.explain)
        try await pollUntil { !state.streaming }
        XCTAssertNotNil(state.error)
        XCTAssertTrue(state.answer.anchors.isEmpty)
        StubURLProtocol.update(endpoint, to: .init(status: 400, chunks: [Data(#"{"error":{"message":"payload-echo"}}"#.utf8)]))
        state.send(.explain)
        try await pollUntil { !state.streaming }
        XCTAssertFalse(try XCTUnwrap(state.error).contains("payload-echo"))
    }

    func testChangingServiceNeedsFreshAction() throws {
        let state = try reading()
        endpoint = StubURLProtocol.register(.init())
        try ConfigLoader.save(config, to: configURL)
        state.send(.translate)
        XCTAssertNotNil(state.error)
        XCTAssertFalse(state.streaming)
        XCTAssertTrue(StubURLProtocol.requests(for: endpoint).isEmpty)
    }

    func testShiftRDragIsLocalAndKeepsReadingPositionOnDismiss() async throws {
        let database = Database(url: directory.appendingPathComponent("test.sqlite"))
        let reader = DocumentSession(documentRepository: DocumentRepository(database: database),
                                     annotationRepository: AnnotationRepository(database: database),
                                     translationRepository: TranslationRepository(database: database),
                                     didOpenDocument: { _ in })
        reader.translation = TranslationService(session: StubURLProtocol.makeSession(),
            repository: TranslationRepository(database: database), configURL: configURL)
        let url = try PaperFixtures.makePDF(pages: [["Figure 5. Model predictions",
            "Single requests 4.2%     Batches 6.3%"], ["Other page"]], in: directory)
        let bytes = try Data(contentsOf: url)
        reader.openDocument(url: url)
        try await pollUntil { reader.annotationsReady }
        let size = CGSize(width: 780, height: 610)
        let host = NSHostingView(rootView: ReaderView(session: reader).frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { reader.closeDocument(); window.close() }
        host.layoutSubtreeIfNeeded()
        try await pollUntil { (reader.pdfView?.bounds.width ?? 0) > 0 }
        let view = try XCTUnwrap(reader.pdfView)
        let page = try XCTUnwrap(reader.document?.page(at: 0))
        let capture = view.regionCapture
        window.makeFirstResponder(view)
        func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws -> Bool {
            let e = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            return capture.key(e, in: view)
        }
        let before = try XCTUnwrap(ReadingLocation.capture(in: view))
        XCTAssertTrue(try key(15, "R", .shift))
        XCTAssertTrue(reader.readsNextRegion && reader.regionArmed)
        capture.begin(in: view, at: view.convert(CGPoint(x: 270, y: 878), from: page))
        capture.update(in: view, at: view.convert(CGPoint(x: 32, y: 834), from: page), finish: true)
        let panel = try XCTUnwrap(reader.figureReading)
        XCTAssertEqual(panel.rect.width, 238, accuracy: 0.01)
        XCTAssertEqual(panel.rect.height, 44, accuracy: 0.01)
        XCTAssertFalse(reader.regionArmed || reader.readsNextRegion)
        XCTAssertTrue(reader.highlights.isEmpty)
        XCTAssertTrue(StubURLProtocol.requests(for: endpoint).isEmpty)
        let preview = FigureReading(pageIndex: 0, rect: panel.rect, image: panel.image,
                                    configURL: configURL, network: StubURLProtocol.makeSession())
        reader.figureReading = preview
        preview.send(.explain)
        try await pollUntil { !preview.streaming }
        XCTAssertEqual(preview.answer.anchors.count, 1)
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(window.firstResponder === view)
        XCTAssertEqual(view.bounds.width, size.width, accuracy: 0.01)
        XCTAssertTrue(try key(53, "\u{1b}"))
        XCTAssertNil(reader.figureReading)
        host.layoutSubtreeIfNeeded()
        let after = try XCTUnwrap(ReadingLocation.capture(in: view))
        XCTAssertEqual(after.scale, before.scale)
        let start = try XCTUnwrap(before.point), end = try XCTUnwrap(after.point)
        XCTAssertEqual(end.x, start.x, accuracy: 0.001)
        XCTAssertEqual(end.y, start.y, accuracy: 0.001)
        XCTAssertEqual(after.pageIndex, before.pageIndex)
        XCTAssertTrue(try key(15, "r"))
        XCTAssertFalse(reader.readsNextRegion)
        XCTAssertTrue(try key(53, "\u{1b}"))
        XCTAssertFalse(reader.regionArmed)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }
}
