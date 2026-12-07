import AppKit
import XCTest

@MainActor
final class ThumbnailCacheTests: XCTestCase {
    func testConcurrentColdRequestsCoalesceAndProduceReusableDiskCovers() async throws {
        let directory = try PaperFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let covers = directory.appendingPathComponent("covers")
        try FileManager.default.createDirectory(at: covers, withIntermediateDirectories: true)
        let urls = try (0..<4).map { index in
            try PaperFixtures.makePDF(pages: [["Cover \(index)", "Memory regression fixture"]],
                                      in: directory, name: "paper-\(index)")
        }
        let cache = ThumbnailCache(directory: covers)
        let results = await withTaskGroup(of: (Int, NSImage?).self) { group in
            for index in 0..<12 {
                let url = urls[index % urls.count]
                group.addTask { (index % urls.count, await cache.thumbnail(for: url)) }
            }
            var images: [Int: [NSImage]] = [:]
            for await (index, image) in group {
                if let image { images[index, default: []].append(image) }
            }
            return images
        }
        XCTAssertEqual(results.count, 4)
        for index in 0..<4 {
            let images = try XCTUnwrap(results[index])
            XCTAssertEqual(images.count, 3)
            XCTAssertTrue(images.allSatisfy { $0 === images[0] }, "same-key work must be coalesced")
            XCTAssertGreaterThan(images[0].size.width, 0)
        }
        let files = try FileManager.default.contentsOfDirectory(at: covers, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.filter { $0.pathExtension == "png" }.count, 4)
        let reopened = ThumbnailCache(directory: covers)
        for url in urls {
            let image = await reopened.thumbnail(for: url)
            XCTAssertNotNil(image)
        }
    }
}
