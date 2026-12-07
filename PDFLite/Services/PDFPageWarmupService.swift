import AppKit
import Foundation
import PDFKit

enum PDFPageWarmupDirection: Sendable {
    case backward
    case forward
    case both
}

/// Best-effort resource warmup, not a second full-resolution page renderer. PDFKit does not
/// promise that PDFView will reuse a thumbnail bitmap. Keep nearby font/image work warm while
/// bounding disposable raster work; PDFView still controls the displayed page's resolution.
@MainActor
final class PDFPageWarmupService {
    // One low-priority renderer across windows avoids overlapping large temporary bitmaps.
    private static let queue = DispatchQueue(label: "com.pdflite.pdf-page-warmup", qos: .background)
    private weak var document: PDFDocument?
    private var generation = UUID()
    private let worker: Worker
    private var pending: Pending?

    init(render: @escaping @Sendable (PDFPage, CGSize) -> Void = { page, size in
        _ = page.thumbnail(of: size, for: .cropBox)
    }) {
        worker = Worker(render: render)
    }

    deinit { pending?.cancel() }

    func attach(document: PDFDocument) {
        reset()
        self.document = document
    }

    func reset() {
        cancelPending()
        document = nil
        generation = UUID()
    }

    func cancelPending() {
        pending?.cancel()
        pending = nil
    }

    /// Bound both axes AND area, including unusually tall/wide pages. This is only a warmup
    /// bitmap; it does not change PDFView's scale, tiling, or visible rendering quality.
    nonisolated static func boundedSize(_ size: CGSize) -> CGSize {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            return .zero
        }
        let edgeScale = min(1, 2048 / max(size.width, size.height))
        let width = size.width * edgeScale
        let height = size.height * edgeScale
        let areaScale = min(1, sqrt(2_500_000 / (width * height)))
        return CGSize(width: max(1, floor(width * areaScale)), height: max(1, floor(height * areaScale)))
    }

    func schedule(currentPageIndex: Int,
                  pageCount: Int,
                  displayMode: PDFDisplayMode,
                  thumbnailSize: CGSize,
                  direction: PDFPageWarmupDirection,
                  delayMilliseconds: Int) {
        cancelPending()
        guard pageCount > 1, let document else { return }
        let size = Self.boundedSize(thumbnailSize)
        guard size != .zero else { return }
        let indices = warmupIndices(around: currentPageIndex, pageCount: pageCount,
                                    radius: warmupRadius(displayMode: displayMode, direction: direction),
                                    direction: direction)
        guard !indices.isEmpty else { return }
        let cancellation = Cancellation()
        let reference = DocumentReference(document)
        let generation = generation
        let worker = worker
        // Never capture the work item in its own closure. The cancellation token also lets an
        // already-running job stop between pages when a new location/document supersedes it.
        let item = DispatchWorkItem { @Sendable in
            guard !cancellation.isCancelled, let document = reference.document else { return }
            worker.warm(document: document, generation: generation, indices: indices,
                        size: size, cancellation: cancellation)
        }
        pending = Pending(item: item, cancellation: cancellation)
        Self.queue.asyncAfter(deadline: .now() + .milliseconds(max(0, delayMilliseconds)), execute: item)
    }

    // Immutable handles; DispatchWorkItem.cancel() and the locked token are thread-safe.
    private struct Pending: @unchecked Sendable {
        let item: DispatchWorkItem
        let cancellation: Cancellation
        func cancel() { cancellation.cancel(); item.cancel() }
    }

    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.withLock { cancelled } }
        func cancel() { lock.withLock { cancelled = true } }
    }

    /// The weak reference is assigned once on the main actor. Queued jobs must not keep a
    /// closed document alive; an executing job holds it only until its current page completes.
    private final class DocumentReference: @unchecked Sendable {
        weak var document: PDFDocument?
        init(_ document: PDFDocument) { self.document = document }
    }

    /// Mutable state is confined to `queue`. Only page numbers/sizes are kept, never bitmaps or
    /// PDFPages. A small rolling window avoids re-rendering the same neighbours after every
    /// scroll-idle/page-change notification, without keeping the entire document warm forever.
    private final class Worker: @unchecked Sendable {
        private var generation: UUID?
        private var recent: [(index: Int, size: CGSize)] = []
        private let render: @Sendable (PDFPage, CGSize) -> Void
        init(render: @escaping @Sendable (PDFPage, CGSize) -> Void) { self.render = render }

        func warm(document: PDFDocument, generation: UUID, indices: [Int], size: CGSize,
                  cancellation: Cancellation) {
            if self.generation != generation {
                recent.removeAll(keepingCapacity: true)
                self.generation = generation
            }
            for index in indices {
                guard !cancellation.isCancelled else { return }
                if let cached = recent.firstIndex(where: {
                    $0.index == index && $0.size.width >= size.width && $0.size.height >= size.height
                }) {
                    recent.append(recent.remove(at: cached))
                    continue
                }
                autoreleasepool {
                    guard index >= 0, index < document.pageCount,
                          let page = document.page(at: index) else { return }
                    render(page, size)
                    recent.removeAll { $0.index == index }
                    recent.append((index, size))
                    if recent.count > 12 { recent.removeFirst() }
                }
            }
        }
    }

    private func warmupRadius(displayMode: PDFDisplayMode,
                              direction: PDFPageWarmupDirection) -> Int {
        let isTwoUp = displayMode == .twoUp || displayMode == .twoUpContinuous
        switch (isTwoUp, direction) {
        case (true, .both): return 2
        case (true, _): return 4
        case (false, .both): return 2
        case (false, _): return 3
        }
    }

    private func warmupIndices(around index: Int, pageCount: Int, radius: Int,
                               direction: PDFPageWarmupDirection) -> [Int] {
        var result: [Int] = []
        for distance in 1...radius {
            switch direction {
            case .forward:
                if index + distance < pageCount { result.append(index + distance) }
            case .backward:
                if index - distance >= 0 { result.append(index - distance) }
            case .both:
                if index + distance < pageCount { result.append(index + distance) }
                if index - distance >= 0 { result.append(index - distance) }
            }
        }
        return result
    }
}
