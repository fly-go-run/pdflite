import AppKit
import CoreImage
import PDFKit
import SwiftUI
import XCTest

@MainActor
final class ReadingThemeTests: XCTestCase {
    private let suite = "PDFLiteThemeTests-" + UUID().uuidString

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    func testBookmarkVisibilityPersistsIndependentlyOfTheme() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = ReaderSettings(defaults: defaults)
        XCTAssertEqual(settings.bookmarkVisibility, .trace)
        settings.bookmarkVisibility = .hidden
        settings.readingTheme = .warm
        let restored = ReaderSettings(defaults: defaults)
        XCTAssertEqual(restored.bookmarkVisibility, .hidden)
        restored.bookmarkVisibility = .trace
        XCTAssertEqual(ReaderSettings(defaults: defaults).bookmarkVisibility, .trace)
        defaults.set("unknown", forKey: "pdflite.bookmarkVisibility")
        XCTAssertEqual(ReaderSettings(defaults: defaults).bookmarkVisibility, .trace)
    }

    func testPreferenceSlotsAndIndependentDimmingSurviveRelaunch() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = ReaderSettings(defaults: defaults)
        settings.isDarkAppearance = true
        XCTAssertEqual(settings.pageAppearance, .original)
        settings.readingTheme = .warm
        settings.themes.setDim(16, for: .warm)
        settings.themes.automatic = true
        XCTAssertEqual(settings.readingTheme, .mist)
        settings.readingTheme = .ink
        settings.themes.setDim(45, for: .ink)
        settings.isDarkAppearance = false
        XCTAssertEqual(settings.pageAppearance, .original)
        settings.themes.setDim(30, for: .original)
        settings.readingTheme = .mist
        settings.themes.setDim(-1, for: .mist)
        let restored = ReaderSettings(defaults: defaults)
        XCTAssertEqual(restored.pageAppearance, PageAppearance(theme: .mist))
        restored.isDarkAppearance = true
        XCTAssertEqual(restored.pageAppearance.dim, 35)
        restored.toggleOriginal()
        XCTAssertEqual(restored.pageAppearance, .original)
        restored.toggleOriginal()
        XCTAssertEqual(restored.pageAppearance, PageAppearance(theme: .ink, dim: 35))
        restored.themes.automatic = false
        XCTAssertEqual(restored.pageAppearance, PageAppearance(theme: .warm, dim: 16))
    }

    func testActualFiltersMatchPaperAndInkAndPreserveColorFamilies() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = CIContext(options: [.useSoftwareRenderer: true])
        func render(_ input: NSColor, _ theme: ReadingTheme, _ dim: Int = 0) throws -> [Int] {
            var image = CIImage(color: CIColor(cgColor: input.cgColor))
            for filter in PageColorFilter.filters(for: PageAppearance(theme: theme, dim: dim)) {
                filter.setValue(image, forKey: kCIInputImageKey)
                image = try XCTUnwrap(filter.outputImage)
            }
            var bytes = [UInt8](repeating: 0, count: 4)
            context.render(image, toBitmap: &bytes, rowBytes: 4,
                           bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                           format: .RGBA8, colorSpace: space)
            return bytes.map(Int.init)
        }
        for theme in ReadingTheme.allCases {
            for (source, expected) in [(NSColor.white, theme.paper), (.black, theme.text)] {
                let pixel = try render(source, theme)
                let components = [expected.redComponent, expected.greenComponent, expected.blueComponent]
                for channel in 0..<3 {
                    XCTAssertEqual(Double(pixel[channel]), components[channel] * 255, accuracy: 2, theme.label)
                }
            }
            XCTAssertEqual(try render(.clear, theme)[3], 0)
        }
        let red = try render(NSColor(srgbRed: 0.7, green: 0.1, blue: 0.2, alpha: 1), .ink)
        XCTAssertGreaterThan(red[0], max(red[1], red[2]) + 40)
        let yellow = try render(.yellow, .ink)
        XCTAssertGreaterThan(min(yellow[0], yellow[1]), yellow[2] + 70)
        XCTAssertLessThan(try render(.black, .ink, 30)[0], try render(.black, .ink)[0])
        XCTAssertLessThan(try render(.white, .mist, 20)[0], try render(.white, .mist)[0])
        XCTAssertTrue(PageColorFilter.filters(for: .original).isEmpty)
    }

    func testLiveReaderPreviewAndLayoutPreserveDocumentAndSelection() async throws {
        let directory = try PaperFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try PaperFixtures.makePDF(pages: [["Testing one"], ["Testing two"]], in: directory)
        let originalData = try Data(contentsOf: url)
        let database = Database(url: directory.appendingPathComponent("test.sqlite"))
        let settings = ReaderSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let session = DocumentSession(documentRepository: DocumentRepository(database: database),
                                      annotationRepository: AnnotationRepository(database: database),
                                      translationRepository: TranslationRepository(database: database),
                                      readerSettings: settings, didOpenDocument: { _ in })
        let host = NSHostingView(rootView: PDFKitRepresentable(session: session))
        host.frame = CGRect(x: 0, y: 0, width: 600, height: 500)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
            session.closeDocument()
            DocumentOpener.unregister(session)
        }
        func waitFor(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(4)
            while !condition(), ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
            XCTAssertTrue(condition())
        }
        session.openDocument(url: url)
        try await waitFor { session.pdfView?.document?.pageCount == 2 }
        let view = try XCTUnwrap(session.pdfView)
        let document = try XCTUnwrap(view.document)
        let selected = try XCTUnwrap(document.findString("Testing", withOptions: []).first)
        view.setCurrentSelection(selected, animate: false)
        settings.readingTheme = .ink
        try await waitFor { view.scrollViewForObservation?.contentFilters.count == 1 }
        XCTAssertTrue(view.documentView?.contentFilters.isEmpty == true, "Preserve PDFKit zoom resolution")
        XCTAssertEqual(view.scrollViewForObservation?.appearance?.name, .aqua)
        XCTAssertEqual(view.currentSelection?.string, "Testing")
        session.isPreviewingOriginal = true
        try await waitFor { view.scrollViewForObservation?.contentFilters.isEmpty == true }
        XCTAssertEqual(settings.readingTheme, .ink)
        session.isPreviewingOriginal = false
        settings.themes.setDim(15, for: .ink)
        session.layoutSelection = .twoUpContinuous
        try await waitFor { view.displayMode == .twoUpContinuous && view.scrollViewForObservation?.contentFilters.count == 2 }
        settings.readingTheme = .original
        try await waitFor { view.scrollViewForObservation?.contentFilters.isEmpty == true }
        XCTAssertNil(view.scrollViewForObservation?.appearance)
        XCTAssertTrue(view.document === document)
        XCTAssertEqual(try Data(contentsOf: url), originalData)
    }
}
