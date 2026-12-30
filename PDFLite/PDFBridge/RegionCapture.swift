import AppKit
import PDFKit

enum RegionGeometry {
    static func clipped(_ rect: CGRect, to page: CGRect) -> CGRect? {
        let result = rect.standardized.intersection(page)
        guard !result.isNull, result.width > 1, result.height > 1 else { return nil }
        return result
    }

    static func span(_ start: CGPoint, _ end: CGPoint) -> CGRect {
        CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
               width: abs(start.x - end.x), height: abs(start.y - end.y))
    }

    static func moving(_ rect: CGRect, by delta: CGPoint, inside page: CGRect) -> CGRect {
        let x = max(page.minX, min(rect.minX + delta.x, page.maxX - rect.width))
        let y = max(page.minY, min(rect.minY + delta.y, page.maxY - rect.height))
        return CGRect(origin: CGPoint(x: x, y: y), size: rect.size)
    }
}

/// ReaderPDFView's window monitor owns a drag only after it starts on a real PDF page.
/// The outline never participates in hit testing or in the document's annotations.
@MainActor
final class RegionCapture {
    weak var session: DocumentSession?
    weak var editor: RegionMarker?
    private let outline = RegionOutline()
    private var start: (page: PDFPage, point: CGPoint)?
    var dragging: Bool { start != nil }

    func cancel() {
        guard dragging else { return }
        start = nil
        outline.removeFromSuperview()
        NSCursor.arrow.set()
    }

    func begin(in view: ReaderPDFView, at point: CGPoint) {
        guard let session, session.readsNextRegion ? session.canInspectRegion : session.canCaptureRegion,
              let page = view.page(for: point, nearest: false) else { return }
        session.prepareRegionCapture()
        start = (page, view.convert(point, to: page))
        outline.frame = .zero
        view.addSubview(outline)
        NSCursor.crosshair.set()
    }

    func update(in view: ReaderPDFView, at point: CGPoint, finish: Bool) {
        guard let start, let session, let document = view.document,
              start.page.document === document, document === session.document else { cancel(); return }
        let end = view.convert(point, to: start.page)
        let box = RegionGeometry.span(start.point, end).intersection(start.page.bounds(for: .cropBox))
        let frame = box.isEmpty ? .zero : view.convert(box, from: start.page).standardized
        outline.frame = frame
        outline.needsDisplay = true
        guard finish else { return }
        cancel()
        guard min(frame.width, frame.height) >= 8, min(box.width, box.height) > 1 else {
            if session.regionArmed { session.notices.post(.transient("请拖出稍大一些的范围")) }
            return
        }
        let index = document.index(for: start.page)
        if session.readsNextRegion {
            session.inspectFigure(pageIndex: index, rect: box)
        } else {
            session.saveRegion(pageIndex: index, rect: box)
        }
    }

    func key(_ event: NSEvent, in view: ReaderPDFView) -> Bool {
        guard let session, let window = view.window, !(window.firstResponder is NSTextView) else { return false }
        let flags = event.modifierFlags.intersection([.option, .command, .control, .shift])
        if event.keyCode == 53, let reading = session.figureReading {
            if reading.enlarged { reading.enlarged = false }
            else if reading.selected != nil { reading.selected = nil }
            else { session.figureReading = nil }
            return true
        }
        if flags == .command, event.charactersIgnoringModifiers == "z", session.regionFeedback != nil {
            if !event.isARepeat { session.undoRegion() }
            return true
        }
        if event.keyCode == 53, dragging || session.regionArmed {
            cancel()
            session.regionArmed = false
            return true
        }
        guard flags.isEmpty || flags == .shift, view.isViewportInteractive,
              flags == .shift ? session.canInspectRegion : session.canCaptureRegion,
              event.charactersIgnoringModifiers?.lowercased() == "r",
              let responder = window.firstResponder as? NSView,
              responder === view || responder.isDescendant(of: view) else { return false }
        if !event.isARepeat { session.toggleRegionCapture(read: flags == .shift) }
        return true
    }
}

private final class RegionOutline: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.8, dy: 0.8), xRadius: 3, yRadius: 3)
        NSColor.controlAccentColor.withAlphaComponent(0.07).setFill()
        path.fill()
        NSColor.controlAccentColor.setStroke()
        path.lineWidth = 1.5
        path.stroke()
    }
}

/// Lives above the preview's scrolling document view. All editing math is in page space,
/// including corner identity on rotated and cropped pages.
final class RegionMarker: NSView {
    weak var review: ReviewPDFView?
    weak var session: DocumentSession?
    var item: HighlightItem?
    var previewLines: [CGRect] = []
    var editable = false {
        didSet { if !editable { cancelDrag() } }
    }
    private var drag: (start: CGPoint, original: CGRect, fixed: CGPoint?)?

    func cancelDrag() { drag = nil }

    // Use the reader's window monitor so PDFKit cannot take over an in-progress resize.
    func intercept(_ event: NSEvent) -> Bool {
        guard editable, let window, event.window === window, let session, session.regionDraft != nil,
              !session.regionWritePending, session.annotationReview?.id == item?.id else {
            cancelDrag()
            return false
        }
        switch event.type {
        case .leftMouseDown:
            cancelDrag()
            guard window.contentView?.superview?.hitTest(event.locationInWindow) === self else { return false }
            mouseDown(with: event)
            return drag != nil
        case .leftMouseDragged where drag != nil:
            mouseDragged(with: event)
            return true
        case .leftMouseUp where drag != nil:
            mouseUp(with: event)
            return true
        default:
            return false
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        editable && frame.contains(point) ? self : nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let item else { return }
        if item.isTextMark {
            BookmarkInk.tint.withAlphaComponent(0.16).setFill()
            for line in previewLines {
                NSBezierPath(roundedRect: line, xRadius: 2, yRadius: 2).fill()
            }
            return
        }
        if !item.isRegion {
            NSColor.systemOrange.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 1.5, yRadius: 1.5).fill()
            return
        }
        let rect = bounds.insetBy(dx: 6, dy: 6)
        let path = NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2)
        (editable ? NSColor.controlAccentColor : BookmarkInk.tint).setStroke()
        path.lineWidth = editable ? 1.6 : 1.25
        path.stroke()
        guard editable else { return }
        for x in [rect.minX, rect.maxX] {
            for y in [rect.minY, rect.maxY] {
                let handle = NSBezierPath(ovalIn: CGRect(x: x - 4, y: y - 4, width: 8, height: 8))
                NSColor.white.setFill()
                handle.fill()
                handle.lineWidth = 1.5
                handle.stroke()
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let review, let session, !session.regionWritePending, let rect = session.regionDraft, let item,
              let page = review.document?.page(at: item.pageIndex) else { return }
        let p = review.convert(review.convert(event.locationInWindow, from: nil), to: page)
        let x = p.x < rect.midX ? rect.minX : rect.maxX
        let y = p.y < rect.midY ? rect.minY : rect.maxY
        let fixed = hypot(p.x - x, p.y - y) * review.scaleFactor <= 10
            ? CGPoint(x: rect.minX + rect.maxX - x, y: rect.minY + rect.maxY - y) : nil
        drag = (p, rect, fixed)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let review, let session, let drag, let item, session.regionDraft != nil,
              session.annotationReview?.id == item.id, let page = review.document?.page(at: item.pageIndex) else { return }
        let p = review.convert(review.convert(event.locationInWindow, from: nil), to: page)
        let limit = page.bounds(for: .cropBox)
        if let fixed = drag.fixed {
            let rect = RegionGeometry.span(fixed, p).intersection(limit)
            if min(rect.width, rect.height) >= max(2, 8 / review.scaleFactor) { session.regionDraft = rect }
        } else {
            let delta = CGPoint(x: p.x - drag.start.x, y: p.y - drag.start.y)
            session.regionDraft = RegionGeometry.moving(drag.original, by: delta, inside: limit)
        }
    }

    override func mouseUp(with event: NSEvent) { drag = nil }
}
