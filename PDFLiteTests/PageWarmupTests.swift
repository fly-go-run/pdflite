import AppKit
import PDFKit
import XCTest

@MainActor
final class PageWarmupTests: XCTestCase {
    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [CGSize] = []
        func append(_ size: CGSize) { lock.withLock { values.append(size) } }
        var sizes: [CGSize] { lock.withLock { values } }
    }

    private func document() -> PDFDocument {
        let document = PDFDocument()
        for _ in 0..<8 { document.insert(PDFPage(), at: document.pageCount) }
        return document
    }

    private func schedule(_ service: PDFPageWarmupService, page: Int = 0,
                          size: CGSize = CGSize(width: 1000, height: 1400), delay: Int = 0) {
        service.schedule(currentPageIndex: page, pageCount: 8, displayMode: .singlePageContinuous,
                         thumbnailSize: size, direction: .forward, delayMilliseconds: delay)
    }

    func testRasterBudgetBoundsBothAxesAndArea() {
        for size in [CGSize(width: 4000, height: 5600), CGSize(width: 500, height: 100_000),
                     CGSize(width: 100_000, height: 500), CGSize(width: 1000, height: 1400)] {
            let bounded = PDFPageWarmupService.boundedSize(size)
            XCTAssertLessThanOrEqual(bounded.width * bounded.height, 2_500_000)
            XCTAssertLessThanOrEqual(max(bounded.width, bounded.height), 2048)
            XCTAssertLessThanOrEqual(bounded.width, size.width)
            XCTAssertLessThanOrEqual(bounded.height, size.height)
        }
        XCTAssertEqual(PDFPageWarmupService.boundedSize(CGSize(width: 1000, height: 1400)),
                       CGSize(width: 1000, height: 1400))
        XCTAssertEqual(PDFPageWarmupService.boundedSize(CGSize(width: CGFloat.infinity, height: 10)), .zero)
        XCTAssertEqual(PDFPageWarmupService.boundedSize(CGSize(width: 10, height: CGFloat.nan)), .zero)
        XCTAssertEqual(PDFPageWarmupService.boundedSize(.zero), .zero)
    }

    func testTwoPageModeKeepsFourForwardNeighboursWithinBudget() async {
        let probe = Probe()
        let rendered = expectation(description: "four forward neighbours")
        rendered.expectedFulfillmentCount = 4
        let service = PDFPageWarmupService { _, size in probe.append(size); rendered.fulfill() }
        let doc = document()
        service.attach(document: doc)
        service.schedule(currentPageIndex: 0, pageCount: 8, displayMode: .twoUpContinuous,
                         thumbnailSize: CGSize(width: 4000, height: 5600), direction: .forward,
                         delayMilliseconds: 0)
        await fulfillment(of: [rendered], timeout: 2)
        XCTAssertEqual(probe.sizes.count, 4)
        XCTAssertTrue(probe.sizes.allSatisfy { $0.width * $0.height <= 2_500_000 })
        service.reset()
    }

    func testSinglePageDocumentDoesNotRenderNeighbours() async {
        let rendered = expectation(description: "single page has no neighbours")
        rendered.isInverted = true
        let service = PDFPageWarmupService { _, _ in rendered.fulfill() }
        let doc = PDFDocument()
        doc.insert(PDFPage(), at: 0)
        service.attach(document: doc)
        service.schedule(currentPageIndex: 0, pageCount: 1, displayMode: .singlePageContinuous,
                         thumbnailSize: CGSize(width: 4000, height: 5600), direction: .both,
                         delayMilliseconds: 0)
        await fulfillment(of: [rendered], timeout: 0.1)
        service.reset()
    }

    func testRepeatedLocationSkipsWarmNeighboursButStillWarmsNewPage() async {
        let probe = Probe()
        let first = expectation(description: "first three neighbours")
        first.expectedFulfillmentCount = 3
        let fourth = expectation(description: "only new neighbour")
        let service = PDFPageWarmupService { _, size in
            probe.append(size)
            if probe.sizes.count <= 3 { first.fulfill() } else { fourth.fulfill() }
        }
        let doc = document()
        service.attach(document: doc)
        schedule(service)
        await fulfillment(of: [first], timeout: 2)
        schedule(service)
        let drained = expectation(description: "duplicate job completed")
        let sentinel = PDFPageWarmupService { _, _ in drained.fulfill() }
        sentinel.attach(document: doc)
        schedule(sentinel, page: 6)
        await fulfillment(of: [drained], timeout: 2)
        XCTAssertEqual(probe.sizes.count, 3)
        sentinel.reset()
        // Advancing one page overlaps two already-warmed pages and adds one.
        schedule(service, page: 1, delay: 30)
        await fulfillment(of: [fourth], timeout: 2)
        XCTAssertEqual(probe.sizes.count, 4)
        service.reset()
    }

    func testHigherResolutionRewarmsButLowerResolutionReuses() async {
        let probe = Probe()
        let small = expectation(description: "small")
        small.expectedFulfillmentCount = 3
        let large = expectation(description: "large")
        large.expectedFulfillmentCount = 3
        let next = expectation(description: "new page only")
        let service = PDFPageWarmupService { _, size in
            probe.append(size)
            switch probe.sizes.count {
            case 1...3: small.fulfill()
            case 4...6: large.fulfill()
            default: next.fulfill()
            }
        }
        let doc = document()
        service.attach(document: doc)
        schedule(service, size: CGSize(width: 400, height: 560))
        await fulfillment(of: [small], timeout: 2)
        schedule(service)
        await fulfillment(of: [large], timeout: 2)
        schedule(service, page: 1, size: CGSize(width: 400, height: 560))
        await fulfillment(of: [next], timeout: 2)
        XCTAssertEqual(probe.sizes.count, 7)
        service.reset()
    }

    func testCancellationStopsAfterCurrentPage() async {
        let entered = expectation(description: "renderer entered")
        let gate = DispatchSemaphore(value: 0)
        let probe = Probe()
        let service = PDFPageWarmupService { _, size in
            probe.append(size)
            entered.fulfill()
            _ = gate.wait(timeout: .now() + 2)
        }
        let doc = document()
        service.attach(document: doc)
        schedule(service)
        await fulfillment(of: [entered], timeout: 2)
        service.cancelPending()
        gate.signal()
        // A second service uses the same serial renderer: its callback proves the cancelled
        // job has finished, without relying on a sleep or reading private implementation state.
        let drained = expectation(description: "renderer drained")
        let sentinel = PDFPageWarmupService { _, _ in drained.fulfill() }
        sentinel.attach(document: doc)
        schedule(sentinel, page: 6)
        await fulfillment(of: [drained], timeout: 2)
        XCTAssertEqual(probe.sizes.count, 1)
        service.reset()
        sentinel.reset()
    }

    func testDocumentReplacementInvalidatesWarmHistory() async {
        let first = expectation(description: "old document")
        first.expectedFulfillmentCount = 3
        let second = expectation(description: "new document")
        second.expectedFulfillmentCount = 3
        let probe = Probe()
        let service = PDFPageWarmupService { _, size in
            probe.append(size)
            if probe.sizes.count <= 3 { first.fulfill() } else { second.fulfill() }
        }
        let old = document()
        let new = document()
        service.attach(document: old)
        schedule(service)
        await fulfillment(of: [first], timeout: 2)
        service.attach(document: new)
        schedule(service)
        await fulfillment(of: [second], timeout: 2)
        XCTAssertEqual(probe.sizes.count, 6)
        service.reset()
    }

    func testPendingJobDoesNotRetainClosedDocumentOrService() async {
        let rendered = expectation(description: "cancelled work must not render")
        rendered.isInverted = true
        var service: PDFPageWarmupService? = PDFPageWarmupService { _, _ in rendered.fulfill() }
        var doc: PDFDocument? = document()
        weak let weakDoc = doc
        weak let weakService = service
        service!.attach(document: doc!)
        schedule(service!, delay: 50)
        service = nil
        doc = nil
        XCTAssertNil(weakService)
        XCTAssertNil(weakDoc)
        await fulfillment(of: [rendered], timeout: 0.15)
    }
}
