import AppKit
import CoreGraphics
import Foundation
import PDFKit

/// Asynchronous, memory-bounded page renderer dedicated to the multi-column overview grid.
///
/// Opens its own read-only `CGPDFDocument` handle off the main thread so rendering overview cards
/// never contends with `PDFView`'s internal locks or pollutes the live `PDFDocument`'s caches.
/// Falls back to `PDFPage.draw` only when the PDF has no disk URL or is password-protected
/// (where `PDFDocument` already holds the unlocked state).
final class PageGridRenderer: @unchecked Sendable {
    private let cache = NSCache<NSString, NSImage>()
    private let queue: OperationQueue
    private let stateLock = NSLock()
    private var generation = UUID()
    private var fileURL: URL?
    private weak var fallbackDocument: PDFDocument?
    private var cachedCGDocument: CGPDFDocument?
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    /// Hard ceiling for cached overview card bitmaps (64 MiB).
    static let defaultMemoryLimitBytes = 64 * 1024 * 1024

    init(memoryLimitBytes: Int = PageGridRenderer.defaultMemoryLimitBytes) {
        cache.totalCostLimit = memoryLimitBytes
        cache.countLimit = 240

        let opQueue = OperationQueue()
        opQueue.name = "com.pdflite.page-grid-renderer"
        opQueue.qualityOfService = .userInitiated
        opQueue.maxConcurrentOperationCount = 3
        self.queue = opQueue

        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            self?.clearCache()
        }
        source.resume()
        memoryPressureSource = source
    }

    deinit {
        queue.cancelAllOperations()
        memoryPressureSource?.cancel()
    }

    /// Bind the renderer to the currently open document. Clears any previous document's cache
    /// and cancels in-flight operations.
    func attach(url: URL?, document: PDFDocument?) {
        queue.cancelAllOperations()
        cache.removeAllObjects()
        stateLock.withLock {
            generation = UUID()
            fileURL = url
            fallbackDocument = document
            cachedCGDocument = nil
        }
    }

    /// Release all cached bitmaps and cancel pending renders (called when exiting overview mode,
    /// closing a document, or under macOS memory pressure).
    func clearCache() {
        queue.cancelAllOperations()
        cache.removeAllObjects()
        stateLock.withLock {
            cachedCGDocument = nil
        }
    }

    /// Synchronous cache lookup so SwiftUI cards returning to the viewport hit memory without
    /// flashing a placeholder frame.
    func cachedImage(pageIndex: Int, pixelWidth: Int) -> NSImage? {
        let gen = stateLock.withLock { generation }
        return cache.object(forKey: cacheKey(generation: gen, pageIndex: pageIndex, pixelWidth: pixelWidth))
    }

    /// Render (or return cached) overview image for `pageIndex` at `pixelWidth`.
    /// Respects Swift concurrency task cancellation so pages scrolled past quickly are dropped
    /// before rasterization begins.
    func image(forPage index: Int, pixelWidth: Int) async -> NSImage? {
        guard index >= 0, pixelWidth > 0 else { return nil }
        let snapshot = stateLock.withLock { (generation, fileURL, fallbackDocument) }
        let key = cacheKey(generation: snapshot.0, pageIndex: index, pixelWidth: pixelWidth)
        if let hit = cache.object(forKey: key) {
            return hit
        }

        let op = RenderOperation { [weak self] isCancelled in
            guard let self, !isCancelled() else { return nil }
            let stillCurrent = self.stateLock.withLock { self.generation == snapshot.0 }
            guard stillCurrent else { return nil }

            let rendered: (image: NSImage, cost: Int)? = autoreleasepool {
                if let cgDoc = self.resolveCGDocument(for: snapshot.0, url: snapshot.1),
                   let cgPage = cgDoc.page(at: index + 1) {
                    return Self.render(cgPage: cgPage, targetPixelWidth: pixelWidth)
                }
                if let fallback = snapshot.2,
                   index < fallback.pageCount,
                   let pdfPage = fallback.page(at: index) {
                    return Self.render(pdfPage: pdfPage, targetPixelWidth: pixelWidth)
                }
                return nil
            }

            guard let rendered, !isCancelled() else { return nil }
            let commitAllowed = self.stateLock.withLock { self.generation == snapshot.0 }
            if commitAllowed {
                self.cache.setObject(rendered.image, forKey: key, cost: rendered.cost)
            }
            return rendered.image
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                op.completionBlock = { [weak op] in
                    continuation.resume(returning: op?.result)
                }
                queue.addOperation(op)
            }
        } onCancel: {
            op.cancel()
        }
    }

    /// Pure rendering helper exposed for unit testing (verifies rotation & cropBox origin).
    static func render(cgPage: CGPDFPage, targetPixelWidth: Int) -> (image: NSImage, cost: Int)? {
        let cropBox = cgPage.getBoxRect(.cropBox)
        guard cropBox.width > 1, cropBox.height > 1 else { return nil }

        let rotation = ((cgPage.rotationAngle % 360) + 360) % 360
        let isQuarterTurn = rotation == 90 || rotation == 270
        let displaySize = isQuarterTurn
            ? CGSize(width: cropBox.height, height: cropBox.width)
            : cropBox.size

        let pixelWidth = max(1, targetPixelWidth)
        let scale = CGFloat(pixelWidth) / displaySize.width
        let pixelHeight = max(1, Int((displaySize.height * scale).rounded()))

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: pixelWidth,
                  height: pixelHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))

        ctx.saveGState()
        ctx.scaleBy(x: CGFloat(pixelWidth) / displaySize.width,
                    y: CGFloat(pixelHeight) / displaySize.height)
        let drawingTransform = cgPage.getDrawingTransform(
            .cropBox,
            rect: CGRect(origin: .zero, size: displaySize),
            rotate: 0,
            preserveAspectRatio: true
        )
        ctx.concatenate(drawingTransform)
        ctx.drawPDFPage(cgPage)
        ctx.restoreGState()

        guard let cgImage = ctx.makeImage() else { return nil }
        let image = NSImage(cgImage: cgImage, size: displaySize)
        return (image, pixelWidth * pixelHeight * 4)
    }

    private static func render(pdfPage: PDFPage, targetPixelWidth: Int) -> (image: NSImage, cost: Int)? {
        if let cgPage = pdfPage.pageRef {
            return render(cgPage: cgPage, targetPixelWidth: targetPixelWidth)
        }
        let cropBox = pdfPage.bounds(for: .cropBox)
        guard cropBox.width > 1, cropBox.height > 1 else { return nil }
        let pixelWidth = max(1, targetPixelWidth)
        let scale = CGFloat(pixelWidth) / cropBox.width
        let pixelHeight = max(1, Int((cropBox.height * scale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: pixelWidth,
                  height: pixelHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        ctx.saveGState()
        ctx.scaleBy(x: CGFloat(pixelWidth) / cropBox.width, y: CGFloat(pixelHeight) / cropBox.height)
        ctx.translateBy(x: -cropBox.origin.x, y: -cropBox.origin.y)
        pdfPage.draw(with: .cropBox, to: ctx)
        ctx.restoreGState()
        guard let cgImage = ctx.makeImage() else { return nil }
        let image = NSImage(cgImage: cgImage, size: cropBox.size)
        return (image, pixelWidth * pixelHeight * 4)
    }

    private func resolveCGDocument(for expectedGeneration: UUID, url: URL?) -> CGPDFDocument? {
        if let existing = stateLock.withLock({ generation == expectedGeneration ? cachedCGDocument : nil }) {
            return existing
        }
        guard let url, let opened = CGPDFDocument(url as CFURL), opened.isUnlocked else {
            return nil
        }
        stateLock.withLock {
            if generation == expectedGeneration {
                cachedCGDocument = opened
            }
        }
        return opened
    }

    private func cacheKey(generation: UUID, pageIndex: Int, pixelWidth: Int) -> NSString {
        "\(generation.uuidString):\(pageIndex):\(pixelWidth)" as NSString
    }

    private final class RenderOperation: Operation, @unchecked Sendable {
        private let work: (@escaping () -> Bool) -> NSImage?
        private(set) var result: NSImage?

        init(work: @escaping (@escaping () -> Bool) -> NSImage?) {
            self.work = work
            super.init()
        }

        override func main() {
            if isCancelled { return }
            result = work { [weak self] in self?.isCancelled ?? true }
        }
    }
}
