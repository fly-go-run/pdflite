import PDFKit
import SwiftUI

/// Shares PDF pages and existing runtime highlights, never the reader's delegate,
/// location observer, selection or navigation history.
struct ReviewDocument: NSViewRepresentable {
    let session: DocumentSession
    let document: PDFDocument
    let item: HighlightItem
    let appearance: PageAppearance
    var editable = true

    func makeNSView(context: Context) -> ReviewPDFView {
        let view = ReviewPDFView()
        view.clipsToBounds = true
        view.displayMode = .singlePageContinuous
        view.displayBox = .cropBox
        view.displayDirection = .vertical
        view.autoScales = false
        view.pageBreakMargins = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        view.backgroundColor = .windowBackgroundColor
        return view
    }

    func updateNSView(_ view: ReviewPDFView, context: Context) {
        view.show(item, in: document, appearance: appearance)
        if editable { view.edit(session.regionDraft, session: session) }
    }
}

final class ReviewPDFView: PDFView {
    private let filter = PageColorFilter()
    private var target: HighlightItem?
    private var positionedSize: CGSize = .zero
    private let marker = RegionMarker()
    private var draft: CGRect?

    func edit(_ rect: CGRect?, session: DocumentSession) {
        marker.session = session
        session.pdfView?.regionCapture.editor = rect == nil ? nil : marker
        if draft != rect {
            draft = rect
            positionMarker()
        }
    }

    func show(_ item: HighlightItem, in source: PDFDocument, appearance: PageAppearance) {
        if document !== source || target?.id != item.id || target?.anchorRect != item.anchorRect {
            // Preserve the surrounding paragraph while scrubbing nearby marks.
            // A new page, off-screen target or resize still needs the full landing pass.
            let visible = document === source && positionedSize == bounds.size &&
                target?.pageIndex == item.pageIndex && target?.id != item.id &&
                isInViewport(item, in: source)
            if document !== source { document = source }
            target = item
            if visible {
                positionMarker()
            } else {
                positionedSize = .zero
                needsLayout = true
            }
        }
        let scroll = documentView?.enclosingScrollView
        let ink = appearance.theme == .ink
        scroll?.appearance = ink ? NSAppearance(named: .aqua) : nil
        backgroundColor = ink ? NSColor(white: 0.92, alpha: 1) : .windowBackgroundColor
        filter.update(appearance, on: scroll ?? self)
    }

    private func isInViewport(_ item: HighlightItem, in source: PDFDocument) -> Bool {
        guard let page = source.page(at: item.pageIndex), let rect = item.anchorRect,
              let clip = documentView?.enclosingScrollView?.contentView else { return false }
        let viewport = convert(clip.bounds, from: clip).insetBy(dx: 6, dy: 24)
        return viewport.contains(convert(rect, from: page).standardized)
    }

    // Keep scrolling native, but don't activate links or edit shared PDF forms in a peek.
    override func hitTest(_ point: NSPoint) -> NSView? {
        if marker.editable, let parent = marker.superview, let superview,
           marker.frame.contains(parent.convert(point, from: superview)) { return marker }
        let hit = super.hitTest(point)
        if let documentView, let hit, hit.isDescendant(of: documentView) {
            return documentView.enclosingScrollView
        }
        return hit
    }

    override func layout() {
        super.layout()
        guard bounds.width > 1, bounds.height > 1, positionedSize != bounds.size,
              let target, let page = document?.page(at: target.pageIndex),
              let content = documentView, let scroll = content.enclosingScrollView else { return }
        positionedSize = bounds.size
        let box = page.bounds(for: displayBox)
        let width = page.rotation.isMultiple(of: 180) ? box.width : box.height
        guard width > 0 else { return }
        scaleFactor = max(0.1, (scroll.contentSize.width - 2) / width)

        // Ask PDFKit to materialize the target page before fine-tuning the scroll position.
        go(to: page)
        let rect = target.anchorRect ?? CGRect(x: box.midX, y: box.maxY, width: 1, height: 1)
        let line = content.convert(convert(rect, from: page), from: self)
        let clip = scroll.contentView
        var viewport = clip.bounds
        viewport.origin.x = line.midX - viewport.width / 2
        viewport.origin.y = line.midY - viewport.height * (content.isFlipped ? 0.4 : 0.6)
        // Prefer context on this page over a fragment of the previous or following one.
        // This only affects the initial landing. Scrolling remains continuous.
        let pageFrame = content.convert(convert(box, from: page), from: self).standardized
        if pageFrame.height >= viewport.height {
            viewport.origin.y = min(max(viewport.minY, pageFrame.minY), pageFrame.maxY - viewport.height)
        } else {
            viewport.origin.y = pageFrame.midY - viewport.height / 2
        }
        clip.scroll(to: clip.constrainBoundsRect(viewport).origin)
        scroll.reflectScrolledClipView(clip)

        NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: clip)
        clip.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(previewScrolled),
                                               name: NSView.boundsDidChangeNotification, object: clip)
        positionMarker()
    }

    @objc private func previewScrolled() {
        positionMarker()
    }

    private func positionMarker() {
        guard scaleFactor > 0, let target, let page = document?.page(at: target.pageIndex) else { return }
        guard let rect = draft ?? target.anchorRect else { marker.removeFromSuperview(); return }
        let line = convert(rect, from: page).standardized
        // Attach before converting preview line rects into marker coordinates.
        if marker.superview !== self { addSubview(marker) }
        marker.item = target
        marker.review = self
        marker.editable = target.isRegion && draft != nil
        if let pages = target.markLines, let document {
            // Preview only. Never add annotations to the shared document.
            marker.frame = bounds
            // PDFKit's visiblePages may still describe the preceding viewport
            // during the initial layout. Use the mark's bounded page span.
            marker.previewLines = pages.flatMap { index, rects -> [CGRect] in
                guard index >= 0, index < document.pageCount, let source = document.page(at: index),
                      convert(source.bounds(for: displayBox), from: source).standardized.intersects(bounds) else { return [] }
                return rects.compactMap { rect in
                    let local = convert(rect, from: source).standardized
                    return local.intersects(bounds) ? marker.convert(local, from: self) : nil
                }
            }
        } else {
            marker.previewLines = []
            marker.frame = target.isRegion ? line.insetBy(dx: -6, dy: -6)
                : CGRect(x: max(0, line.minX - 11), y: line.minY - 1, width: 3, height: line.height + 2)
        }
        marker.needsDisplay = true
    }
}
