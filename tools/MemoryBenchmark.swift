// Standalone Release benchmark; compile with PDFPageWarmupService.swift,
// ThumbnailCache.swift and AppPaths.swift. All PDFs/cache files are temporary.
// Usage: MemoryBenchmark generate <directory> | covers <directory> | reader <directory> <width>
import AppKit
import Darwin
import PDFKit

private func footprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : 0
}

private final class Meter: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: UInt64 = 0
    private let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "memory-meter"))
    init() {
        timer.setEventHandler { [weak self] in
            let value = footprint()
            self?.lock.withLock { self?.peak = max(self?.peak ?? 0, value) }
        }
        timer.schedule(deadline: .now(), repeating: .milliseconds(10))
        timer.resume()
    }
    deinit { timer.cancel() }
    var peakMiB: Double { lock.withLock { Double(peak) / 1_048_576 } }
}

@main
enum MemoryBenchmark {
    @MainActor
    static func main() async throws {
        let args = CommandLine.arguments
        let mode = args[1]
        let directory = URL(fileURLWithPath: args[2], isDirectory: true)
        if mode == "generate" {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try generate(directory: directory)
            return
        }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let meter = Meter()
        let start = CFAbsoluteTimeGetCurrent()
        var latencies: [Double] = []
        if mode == "covers" {
            let cacheDir = directory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: cacheDir) }
            let cache = ThumbnailCache(directory: cacheDir)
            let images = await withTaskGroup(of: NSImage?.self) { group in
                for index in 0..<10 {
                    group.addTask { await cache.thumbnail(for: directory.appendingPathComponent("cover-\(index).pdf")) }
                }
                var result: [NSImage] = []
                for await image in group { if let image { result.append(image) } }
                return result
            }
            precondition(images.count == 10)
            print("covers_ready_seconds=\(CFAbsoluteTimeGetCurrent() - start)")
            try await Task.sleep(for: .seconds(1))
            withExtendedLifetime(images) {}
        } else {
            let doc = PDFDocument(url: directory.appendingPathComponent("paper.pdf"))!
            let view = PDFView(frame: NSRect(x: 0, y: 0, width: 1000, height: 850))
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "PDFLite memory benchmark (temporary fixture)"
            window.contentView = view
            view.displayMode = .singlePageContinuous
            view.document = doc
            view.autoScales = false
            view.scaleFactor = 2
            window.orderBack(nil)
            let warmup = PDFPageWarmupService()
            warmup.attach(document: doc)
            let width = Double(args[3])!
            let size = CGSize(width: width, height: width * 1.4)
            try await Task.sleep(for: .milliseconds(500))
            // Page navigation followed by continuous movement within each page, in both directions.
            let scrollView = view.documentView?.enclosingScrollView
            precondition(scrollView != nil, "PDFView must have a live scroll view")
            for (navigationIndex, pageIndex) in (Array(0..<16) + Array((0..<16).reversed())).enumerated() {
                let begin = CFAbsoluteTimeGetCurrent()
                view.go(to: doc.page(at: pageIndex)!)
                view.layoutSubtreeIfNeeded()
                view.displayIfNeeded()
                latencies.append((CFAbsoluteTimeGetCurrent() - begin) * 1000)
                if width > 0 {
                    warmup.schedule(currentPageIndex: pageIndex, pageCount: doc.pageCount,
                                    displayMode: .singlePageContinuous, thumbnailSize: size,
                                    direction: .both, delayMilliseconds: 0)
                }
                for _ in 0..<10 {
                    let tick = CFAbsoluteTimeGetCurrent()
                    let clip = scrollView!.contentView
                    var origin = clip.bounds.origin
                    origin.y += navigationIndex < 16 ? 35 : -35
                    clip.scroll(to: clip.constrainBoundsRect(CGRect(origin: origin, size: clip.bounds.size)).origin)
                    scrollView!.reflectScrolledClipView(clip)
                    view.displayIfNeeded()
                    try await Task.sleep(for: .milliseconds(16))
                    latencies.append(max(0, (CFAbsoluteTimeGetCurrent() - tick) * 1000 - 16))
                }
            }
            warmup.reset()
            try await Task.sleep(for: .seconds(1))
            window.contentView = nil
            view.document = nil
            window.close()
        }
        let sorted = latencies.sorted()
        let p95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        let maxLatency = sorted.last ?? 0
        print("mode=\(mode) peak_footprint_mib=\(meter.peakMiB) end_footprint_mib=\(Double(footprint()) / 1_048_576) main_p95_ms=\(p95) main_max_ms=\(maxLatency) over_50ms=\(latencies.filter { $0 > 50 }.count) seconds=\(CFAbsoluteTimeGetCurrent() - start)")
    }

    @MainActor
    private static func generate(directory: URL) throws {
        // Dense text/vector pages plus high-resolution images exercise both papers and scans.
        for file in -1..<10 {
            let url = directory.appendingPathComponent(file == -1 ? "paper.pdf" : "cover-\(file).pdf")
            var box = CGRect(x: 0, y: 0, width: 600, height: 840)
            let context = CGContext(url as CFURL, mediaBox: &box, nil)!
            for page in 0..<(file == -1 ? 24 : 1) {
                autoreleasepool {
                    context.beginPDFPage(nil)
                    let bitmap = CGContext(data: nil, width: 2400, height: 3200, bitsPerComponent: 8,
                                           bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                           bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
                    for row in 0..<320 {
                        bitmap.setFillColor(CGColor(red: CGFloat((row + page + file + 10) % 255) / 255,
                                                    green: CGFloat(row % 71) / 71, blue: 0.6, alpha: 1))
                        bitmap.fill(CGRect(x: 0, y: row * 10, width: 2400, height: 10))
                    }
                    context.draw(bitmap.makeImage()!, in: CGRect(x: 40, y: 40, width: 520, height: 350))
                    for index in 0..<1600 {
                        context.setStrokeColor(CGColor(gray: CGFloat(index % 100) / 100, alpha: 1))
                        context.strokeEllipse(in: CGRect(x: (index * 37) % 560, y: 400 + (index * 17) % 300, width: 20, height: 12))
                    }
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                    for row in 0..<8 {
                        ("Paper \(page), line \(row): memory performance measurement and rendering." as NSString)
                            .draw(at: CGPoint(x: 30, y: 820 - row * 13), withAttributes: [.font: NSFont.systemFont(ofSize: 11)])
                    }
                    NSGraphicsContext.restoreGraphicsState()
                    context.endPDFPage()
                }
            }
            context.closePDF()
        }
    }
}
