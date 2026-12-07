import AppKit
import PDFKit
import QuartzCore

/// Information about a Link-annotation click that resolved to an internal PDF destination.
/// `linkText` is the glyphs that sit inside the link bounds (e.g. "[12]" or "3"). `leadingContext`
/// is the short text strip immediately to the left on the same line (e.g. "Figure " in LaTeX
/// `Figure~\ref{fig:3}`), used to recognize Figure/Table links whose bounds only cover the number.
/// `screenRect` is the link's bounds in screen coordinates, used to anchor any preview UI.
struct LinkClickContext {
    let destination: PDFDestination
    let linkText: String?
    let leadingContext: String?
    let screenRect: NSRect?
}

enum LinkClickDecision {
    /// Caller is showing a preview instead of jumping. PDFView swallows the click.
    case preview
    /// Caller has recorded the current page on the back stack; PDFKit performs the jump.
    case jumpAndRecord
    /// Caller has nothing to add; behave like an unmodified PDFView.
    case passThrough
}

/// Hover target over one of our own highlight annotations, with its screen-space bounds
/// for anchoring the lightweight translation preview panel.
struct HighlightHoverContext: Equatable {
    let groupId: String
    let screenRect: NSRect
}

/// Snapshot captured when the user zooms out past the single/two-up threshold and hands off
/// into the multi-column overview grid. Preserves the pre-gesture scale so clicking a target
/// page restores the user's comfortable reading zoom rather than the tiny transition scale.
struct OverviewZoomTrigger {
    let viewportWidth: CGFloat
    let targetScale: CGFloat
    let preGestureScale: CGFloat
    let preGestureAutoScales: Bool
}

/// PDFView subclass that adds Command + scroll-wheel zoom and a right-click context menu for
/// our highlight annotations. Everything else (touchpad pinch, regular scroll, text selection,
/// most links) goes through PDFKit unchanged.
final class ReaderPDFView: PDFView {
    /// How aggressive Cmd+scroll zoom is. 0.0025 → ~1.4x per 100 px of wheel travel.
    var commandScrollZoomSensitivity: CGFloat = 0.0025
    var commandScrollZoomMin: CGFloat = 0.25
    var commandScrollZoomMax: CGFloat = 8.0

    private struct VisibleResizeAnchor {
        let page: PDFPage
        let pagePoint: NSPoint
        let relativeViewportPoint: CGPoint
    }

    private let resizeAnchorTolerance: CGFloat = 0.5
    private var isRestoringResizeAnchor = false

    /// Right-click on an annotation owned by us -> caller provides the menu (delete, copy text...).
    var annotationContextMenuProvider: ((PDFAnnotation) -> NSMenu?)?
    /// Called when the user clicks a Link annotation that resolves to an internal destination.
    /// Caller decides whether to preview (we swallow the click), let PDFKit jump and record
    /// history, or fall through unchanged.
    var linkClickHandler: ((LinkClickContext) -> LinkClickDecision)?
    /// Called on any mouseDown that is NOT opening a reference preview. Used to dismiss
    /// transient panels (e.g. an open reference preview) on plain clicks in the document.
    var plainMouseDownHandler: (() -> Void)?
    /// Fired before PDFKit acts on direct manipulation of the viewport: wheel / trackpad scroll,
    /// pinch, keyboard, mouse. PDFKit's own layout notifications (first layout, auto-scale,
    /// resize) look exactly like user scrolling at the notification level, so "the user moved
    /// the view" can only be decided here, at the input.
    var userInteractionHandler: (() -> Void)?
    /// Fired once the frame goes from unusable (zero — SwiftUI creates the view before sizing
    /// it) to a real size, so work that needs a laid-out viewport can wait for it.
    var sizeBecameUsableHandler: (() -> Void)?
    /// Fired when the pointer moves onto or off one of our highlight annotations.
    var highlightHoverHandler: ((HighlightHoverContext?) -> Void)?
    /// Fired when pinch or ⌘+scroll zooms out below the multi-column overview threshold.
    var zoomOutIntoOverviewHandler: ((OverviewZoomTrigger) -> Void)?

    /// Optional per-page set of pages that have a highlight with a bound translation.
    /// When set (even empty), `mouseMoved` skips PDFKit annotation scanning on pages outside
    /// this set — eliminating 120 Hz `page.annotations` iteration over dense hyperref links.
    var hoverableHighlightPages: Set<Int>?

    private var hoverTrackingArea: NSTrackingArea?
    private var lastHoveredHighlightGroupId: String?
    private weak var cachedScrollView: NSScrollView?
    private var gestureStartScale: CGFloat?
    private var gestureStartAutoScales: Bool = true
    private var lastCommandZoomAt: ContinuousClock.Instant?

    // MARK: - GPU live zoom state (120 fps CoreAnimation transform during active pinch / ⌘+scroll)
    private var isLiveZoomActive = false
    private var liveZoomBaseScale: CGFloat = 1.0
    private var liveZoomFactor: CGFloat = 1.0
    private var liveZoomAnchorInView: NSPoint = .zero
    private var liveZoomAnchorPage: PDFPage?
    private var liveZoomAnchorPagePoint: NSPoint?
    private var liveZoomCommitWorkItem: DispatchWorkItem?
    /// Trackpad pinch responsiveness multiplier (> 1.0 makes a single spread/pinch feel snappy).
    var pinchZoomSensitivity: CGFloat = 1.45
    /// Cached scroll speed multiplier (synced from ReaderSettings to avoid 120 Hz Observation reads).
    var cachedScrollSpeed: CGFloat = 1.0

    /// False until the view has a real size; PDFKit can't resolve a page-point destination
    /// against a degenerate viewport.
    var hasUsableSize: Bool {
        frame.width > 1 && frame.height > 1
    }

    override var acceptsFirstResponder: Bool {
        true
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        unregisterDraggedTypes()
        // `.low` uses fast bilinear filtering for raster images (PDF text & vector graphics are
        // resolution-independent and unaffected), keeping 120 Hz trackpad scrolling & zooming smooth.
        interpolationQuality = .low
        minScaleFactor = commandScrollZoomMin
        maxScaleFactor = commandScrollZoomMax
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        unregisterDraggedTypes()
        interpolationQuality = .low
        minScaleFactor = commandScrollZoomMin
        maxScaleFactor = commandScrollZoomMax
    }

    func clearTextSelection() {
        setCurrentSelection(nil, animate: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // PDFView resolves the semantic color to concrete RGB the moment backgroundColor is
        // set — a live light/dark switch (system toggle or in-app appearance setting) leaves
        // the viewport stuck in the previous scheme. Re-assert under the new appearance.
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.backgroundColor = .windowBackgroundColor
        }
    }

    var scrollViewForObservation: NSScrollView? {
        documentScrollView
    }

    override func magnify(with event: NSEvent) {
        clearHighlightHover()
        userInteractionHandler?()

        if event.phase == .began || (!isLiveZoomActive && gestureStartScale == nil) {
            gestureStartScale = scaleFactor
            gestureStartAutoScales = autoScales
        }

        // Fast GPU-composited live pinch: scale `documentView.layer` via CATransform3D at 120 fps
        // without triggering synchronous PDFKit relayout or tile invalidation on every tick, then
        // commit `scaleFactor` cleanly once when the gesture settles.
        let cursorInView = convert(event.locationInWindow, from: nil)
        let stepFactor = exp(event.magnification * pinchZoomSensitivity)

        if stepFactor != 1.0 {
            if !isLiveZoomActive {
                beginLiveZoom(anchorInView: cursorInView)
            }
            let minFactor = commandScrollZoomMin / max(liveZoomBaseScale, 0.01)
            let maxFactor = commandScrollZoomMax / max(liveZoomBaseScale, 0.01)
            liveZoomFactor = min(max(liveZoomFactor * stepFactor, minFactor), maxFactor)
            let effectiveScale = liveZoomBaseScale * liveZoomFactor

            if event.magnification < 0, shouldEnterOverview(forScale: effectiveScale) {
                let trigger = OverviewZoomTrigger(
                    viewportWidth: bounds.width,
                    targetScale: effectiveScale,
                    preGestureScale: gestureStartScale ?? liveZoomBaseScale,
                    preGestureAutoScales: gestureStartAutoScales
                )
                cancelLiveZoomWithoutCommit()
                gestureStartScale = nil
                zoomOutIntoOverviewHandler?(trigger)
                return
            }

            if applyLiveZoomTransform(factor: liveZoomFactor, anchorInView: cursorInView) {
                // Rebase mid-gesture if zooming very far in/out so bitmap stays sharp.
                if liveZoomFactor >= 2.2 || liveZoomFactor <= 0.48 {
                    commitLiveZoomIfNeeded()
                    beginLiveZoom(anchorInView: cursorInView)
                }
            } else {
                // Headless fallback when no layer is attached.
                isLiveZoomActive = false
                applyDirectScale(effectiveScale, aroundViewPoint: cursorInView)
            }
        }

        if event.phase == .ended || event.phase == .cancelled {
            commitLiveZoomIfNeeded()
            gestureStartScale = nil
        }
    }

    override func smartMagnify(with event: NSEvent) {
        commitLiveZoomIfNeeded()
        clearHighlightHover()
        userInteractionHandler?()
        super.smartMagnify(with: event)
    }

    override func keyDown(with event: NSEvent) {
        commitLiveZoomIfNeeded()
        userInteractionHandler?()
        super.keyDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        clearHighlightHover()
        userInteractionHandler?()
        // Command + scroll → zoom around the cursor.
        if event.modifierFlags.contains(.command) {
            applyCommandScrollZoom(event)
            return
        }

        if isLiveZoomActive {
            commitLiveZoomIfNeeded()
        }

        // Trackpad scroll handling:
        // 1. When zoomed in (magnification > 1.05), NSScrollView divides `scrollingDelta` by
        //    `magnification`, making vertical reading pace feel 2×–4× slower across the page.
        //    Compensating with `documentScrollDelta` keeps reading pace consistent after zooming.
        // 2. When the user increases `scrollSpeed` (> 1.0×), apply that multiplier cleanly in
        //    the same document-coordinate formula.
        // 3. Classic notched mouse wheels (`!hasPreciseScrollingDeltas`) stay on PDFKit's native
        //    path so line/page snapping keeps working.
        let multiplier = cachedScrollSpeed
        if event.hasPreciseScrollingDeltas,
           let scrollView = documentScrollView,
           multiplier > 1.0 || scrollView.magnification > 1.05 {
            scrollClipView(event, in: scrollView, multiplier: multiplier)
            return
        }
        super.scrollWheel(with: event)
    }

    /// Scroll the internal clip view directly with zoom-compensated trackpad deltas.
    /// System momentum events keep streaming into `scrollWheel(with:)`, preserving native macOS
    /// inertial deceleration while keeping zoomed-in vertical reading pace brisk.
    private func scrollClipView(_ event: NSEvent, in scrollView: NSScrollView, multiplier: CGFloat) {
        let clip = scrollView.contentView
        let delta = Self.documentScrollDelta(
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY,
            magnification: scrollView.magnification,
            scrollSpeed: multiplier,
            clipIsFlipped: clip.isFlipped
        )
        var origin = clip.bounds.origin
        origin.x += delta.x
        origin.y += delta.y

        let constrained = clip.constrainBoundsRect(
            NSRect(origin: origin, size: clip.bounds.size)
        ).origin
        clip.scroll(to: constrained)
        scrollView.reflectScrolledClipView(clip)
    }

    /// Pure scroll-delta conversion into `NSClipView.bounds` (PDF document) coordinates.
    /// Compensates for `NSScrollView`'s `1 / magnification` slowdown when zoomed in so vertical
    /// scrolling keeps a natural page pace up to 2.5× screen travel, while horizontal panning
    /// stays controlled for inspecting figures.
    nonisolated static func documentScrollDelta(
        deltaX: CGFloat,
        deltaY: CGFloat,
        magnification: CGFloat,
        scrollSpeed: CGFloat,
        clipIsFlipped: Bool
    ) -> CGPoint {
        let mag = max(magnification, 0.25)
        let speed = max(scrollSpeed, 1.0)
        let zoomBoostY = min(max(mag, 1.0), 2.5)
        let zoomBoostX = min(sqrt(max(mag, 1.0)), 1.6)
        let ySign: CGFloat = clipIsFlipped ? -1 : 1
        return CGPoint(
            x: -(deltaX * speed * zoomBoostX) / mag,
            y: ySign * (deltaY * speed * zoomBoostY) / mag
        )
    }

    override func setFrameSize(_ newSize: NSSize) {
        if isLiveZoomActive {
            commitLiveZoomIfNeeded()
        }
        let oldSize = frame.size
        let wasUsable = hasUsableSize
        let anchor = shouldPreserveResizeAnchor(from: oldSize, to: newSize)
            ? captureVisibleResizeAnchor()
            : nil

        super.setFrameSize(newSize)
        restoreVisibleResizeAnchor(anchor)
        if !wasUsable, hasUsableSize {
            sizeBecameUsableHandler?()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        // Single view-wide tracking area (matching Skim's SKPDFView pattern) so scrolling never
        // churns per-annotation tracking areas.
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard let document, NSEvent.pressedMouseButtons == 0 else {
            clearHighlightHover()
            return
        }
        // Fast O(1) short-circuit: skip PDFKit annotation hit-testing and page.annotations
        // bridging entirely when the document (or the page under the pointer) has no highlights
        // with bound translations.
        if let hoverableHighlightPages {
            guard !hoverableHighlightPages.isEmpty else {
                clearHighlightHover()
                return
            }
            let viewPoint = convert(event.locationInWindow, from: nil)
            guard let page = page(for: viewPoint, nearest: false),
                  hoverableHighlightPages.contains(document.index(for: page)) else {
                clearHighlightHover()
                return
            }
        }
        if let (page, annotation) = ourAnnotation(at: event),
           let groupId = AnnotationService.groupId(from: annotation),
           let window {
            guard lastHoveredHighlightGroupId != groupId else { return }
            lastHoveredHighlightGroupId = groupId
            let inView = convert(annotation.bounds, from: page)
            let inWindow = convert(inView, to: nil)
            let screenRect = window.convertToScreen(inWindow)
            highlightHoverHandler?(HighlightHoverContext(groupId: groupId, screenRect: screenRect))
        } else {
            clearHighlightHover()
        }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        clearHighlightHover()
    }

    private func clearHighlightHover() {
        guard lastHoveredHighlightGroupId != nil else { return }
        lastHoveredHighlightGroupId = nil
        highlightHoverHandler?(nil)
    }

    override func mouseDown(with event: NSEvent) {
        if isLiveZoomActive {
            commitLiveZoomIfNeeded()
        }
        clearHighlightHover()
        userInteractionHandler?()
        if let context = linkClickContext(at: event) {
            switch linkClickHandler?(context) ?? .passThrough {
            case .preview:
                // Swallow the click so PDFKit doesn't jump. The caller is showing a preview.
                return
            case .jumpAndRecord, .passThrough:
                plainMouseDownHandler?()
                super.mouseDown(with: event)
                return
            }
        }
        plainMouseDownHandler?()
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        if let (_, annotation) = ourAnnotation(at: event),
           let menu = annotationContextMenuProvider?(annotation) {
            let viewPoint = convert(event.locationInWindow, from: nil)
            menu.popUp(positioning: nil, at: viewPoint, in: self)
            return
        }
        super.rightMouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        if let (_, annotation) = ourAnnotation(at: event),
           let menu = annotationContextMenuProvider?(annotation) {
            return menu
        }
        return super.menu(for: event)
    }

    /// Look up the closest annotation owned by us under the click point.
    /// Returns the page and the topmost matching annotation.
    private func ourAnnotation(at event: NSEvent) -> (PDFPage, PDFAnnotation)? {
        let viewPoint = convert(event.locationInWindow, from: nil)
        guard let page = page(for: viewPoint, nearest: true) else { return nil }
        let pagePoint = convert(viewPoint, to: page)

        if let annotation = page.annotation(at: pagePoint),
           isPDFLiteAnnotation(annotation) {
            return (page, annotation)
        }

        // PDFKit's point hit-testing is unreliable for text markup annotations with tight
        // per-line bounds. Scan nearby annotation bounds so clicks on the yellow painted area
        // still resolve to our sidecar-backed record instead of PDFKit's default menu.
        let toleranceInView: CGFloat = 10
        let offsetPoint = NSPoint(x: viewPoint.x + toleranceInView, y: viewPoint.y + toleranceInView)
        let offsetPagePoint = convert(offsetPoint, to: page)
        let toleranceX = max(abs(offsetPagePoint.x - pagePoint.x), 1)
        let toleranceY = max(abs(offsetPagePoint.y - pagePoint.y), 1)
        let searchRect = CGRect(
            x: pagePoint.x - toleranceX,
            y: pagePoint.y - toleranceY,
            width: toleranceX * 2,
            height: toleranceY * 2
        )

        for annotation in page.annotations.reversed() {
            guard isPDFLiteAnnotation(annotation) else { continue }
            if annotation.bounds.insetBy(dx: -toleranceX, dy: -toleranceY).contains(pagePoint)
                || annotation.bounds.intersects(searchRect) {
                return (page, annotation)
            }
        }

        return nil
    }

    private func isPDFLiteAnnotation(_ annotation: PDFAnnotation) -> Bool {
        AnnotationService.groupId(from: annotation) != nil
    }

    private func linkClickContext(at event: NSEvent) -> LinkClickContext? {
        let viewPoint = convert(event.locationInWindow, from: nil)
        guard let page = page(for: viewPoint, nearest: true) else { return nil }
        let pagePoint = convert(viewPoint, to: page)
        guard let annotation = page.annotation(at: pagePoint),
              annotation.type == "Link" else { return nil }

        let destination = annotation.destination ?? (annotation.action as? PDFActionGoTo)?.destination
        guard let destination else { return nil }

        // The text the user is actually clicking on (e.g. "[12]" or "3"), pulled by asking PDFKit
        // which glyphs sit inside the link annotation's bounds. May be nil for image links.
        let linkText = page.selection(for: annotation.bounds)?.string?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Short strip immediately to the left of the link on the same line so LaTeX
        // `Figure~\ref{...}` links (whose bounds only wrap the number) can still be identified.
        let pageBounds = page.bounds(for: .cropBox)
        let leadingWidth: CGFloat = 96
        let leadingX = max(pageBounds.minX, annotation.bounds.minX - leadingWidth)
        let availableWidth = max(0, annotation.bounds.minX - leadingX)
        let leadingContext: String?
        if availableWidth > 2 {
            let leadingRect = CGRect(
                x: leadingX,
                y: annotation.bounds.minY,
                width: availableWidth,
                height: annotation.bounds.height
            )
            leadingContext = page.selection(for: leadingRect)?.string?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            leadingContext = nil
        }

        let inView = convert(annotation.bounds, from: page)
        let screenRect: NSRect?
        if let window {
            let inWindow = convert(inView, to: nil)
            screenRect = window.convertToScreen(inWindow)
        } else {
            screenRect = nil
        }

        return LinkClickContext(
            destination: destination,
            linkText: linkText,
            leadingContext: leadingContext,
            screenRect: screenRect
        )
    }

    private func applyCommandScrollZoom(_ event: NSEvent) {
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY * 8
        guard delta != 0 else { return }

        // Snapshot the reading scale at the start of a zoom burst (> 500 ms idle) so crossing
        // into multi-column overview knows what comfortable scale to restore on page click.
        let now = ContinuousClock.now
        if let last = lastCommandZoomAt {
            if now - last > .milliseconds(500) {
                gestureStartScale = isLiveZoomActive ? (liveZoomBaseScale * liveZoomFactor) : scaleFactor
                gestureStartAutoScales = autoScales
            }
        } else {
            gestureStartScale = isLiveZoomActive ? (liveZoomBaseScale * liveZoomFactor) : scaleFactor
            gestureStartAutoScales = autoScales
        }
        lastCommandZoomAt = now

        let cursorView = convert(event.locationInWindow, from: nil)
        let stepFactor = exp(delta * commandScrollZoomSensitivity)

        if !isLiveZoomActive {
            beginLiveZoom(anchorInView: cursorView)
        }
        let minFactor = commandScrollZoomMin / max(liveZoomBaseScale, 0.01)
        let maxFactor = commandScrollZoomMax / max(liveZoomBaseScale, 0.01)
        liveZoomFactor = min(max(liveZoomFactor * stepFactor, minFactor), maxFactor)
        let target = liveZoomBaseScale * liveZoomFactor

        if delta < 0, shouldEnterOverview(forScale: target) {
            let trigger = OverviewZoomTrigger(
                viewportWidth: bounds.width,
                targetScale: target,
                preGestureScale: gestureStartScale ?? liveZoomBaseScale,
                preGestureAutoScales: gestureStartAutoScales
            )
            cancelLiveZoomWithoutCommit()
            gestureStartScale = nil
            lastCommandZoomAt = nil
            zoomOutIntoOverviewHandler?(trigger)
            return
        }

        if applyLiveZoomTransform(factor: liveZoomFactor, anchorInView: cursorView) {
            if liveZoomFactor >= 2.2 || liveZoomFactor <= 0.48 {
                commitLiveZoomIfNeeded()
            } else {
                scheduleLiveZoomCommit(delayMilliseconds: 90)
            }
        } else {
            isLiveZoomActive = false
            applyDirectScale(target, aroundViewPoint: cursorView)
        }
    }

    // MARK: - GPU Live Zoom Engine

    private func beginLiveZoom(anchorInView: NSPoint) {
        liveZoomCommitWorkItem?.cancel()
        liveZoomCommitWorkItem = nil
        isLiveZoomActive = true
        liveZoomBaseScale = scaleFactor
        liveZoomFactor = 1.0
        liveZoomAnchorInView = anchorInView
        liveZoomAnchorPage = page(for: anchorInView, nearest: true)
        liveZoomAnchorPagePoint = liveZoomAnchorPage.map { convert(anchorInView, to: $0) }
    }

    @discardableResult
    private func applyLiveZoomTransform(factor: CGFloat, anchorInView: NSPoint) -> Bool {
        guard let scrollView = documentScrollView,
              let docView = scrollView.documentView,
              let layer = docView.layer else {
            return false
        }
        liveZoomAnchorInView = anchorInView
        let anchorInDoc = docView.convert(anchorInView, from: self)
        let transform = Self.layerZoomTransform(
            scale: factor,
            anchorInViewBounds: anchorInDoc,
            viewBounds: docView.bounds,
            viewIsFlipped: docView.isFlipped,
            layerBounds: layer.bounds,
            layerAnchorPoint: layer.anchorPoint,
            layerIsGeometryFlipped: layer.isGeometryFlipped
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = transform
        CATransaction.commit()
        return true
    }

    private func scheduleLiveZoomCommit(delayMilliseconds: Int) {
        liveZoomCommitWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.commitLiveZoomIfNeeded()
        }
        liveZoomCommitWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMilliseconds), execute: item)
    }

    func commitLiveZoomIfNeeded() {
        liveZoomCommitWorkItem?.cancel()
        liveZoomCommitWorkItem = nil
        guard isLiveZoomActive else { return }

        let finalScale = max(commandScrollZoomMin, min(commandScrollZoomMax, liveZoomBaseScale * liveZoomFactor))
        let anchorView = liveZoomAnchorInView
        let anchorPage = liveZoomAnchorPage
        let anchorPagePoint = liveZoomAnchorPagePoint

        isLiveZoomActive = false
        liveZoomFactor = 1.0
        liveZoomAnchorPage = nil
        liveZoomAnchorPagePoint = nil

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        if let docLayer = documentScrollView?.documentView?.layer {
            docLayer.transform = CATransform3DIdentity
        }

        autoScales = false
        scaleFactor = finalScale

        if let page = anchorPage, let pagePoint = anchorPagePoint, let scrollView = documentScrollView {
            let newCursorView = convert(pagePoint, from: page)
            let clip = scrollView.contentView
            // Convert both points into `clip.bounds` coordinates so `scrollView.magnification`
            // and coordinate flipping are accounted for exactly.
            let newInClip = clip.convert(newCursorView, from: self)
            let anchorInClip = clip.convert(anchorView, from: self)
            var origin = clip.bounds.origin
            origin.x += newInClip.x - anchorInClip.x
            origin.y += newInClip.y - anchorInClip.y
            let constrained = clip.constrainBoundsRect(
                NSRect(origin: origin, size: clip.bounds.size)
            ).origin
            clip.scroll(to: constrained)
            scrollView.reflectScrolledClipView(clip)
        }
    }

    private func cancelLiveZoomWithoutCommit() {
        liveZoomCommitWorkItem?.cancel()
        liveZoomCommitWorkItem = nil
        isLiveZoomActive = false
        liveZoomFactor = 1.0
        liveZoomAnchorPage = nil
        liveZoomAnchorPagePoint = nil
        if let docLayer = documentScrollView?.documentView?.layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            docLayer.transform = CATransform3DIdentity
            CATransaction.commit()
        }
    }

    private func applyDirectScale(_ target: CGFloat, aroundViewPoint cursorView: NSPoint) {
        autoScales = false
        let pageBefore = page(for: cursorView, nearest: true)
        let pagePoint = pageBefore.map { convert(cursorView, to: $0) }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        scaleFactor = target
        if let page = pageBefore, let pagePoint, let scrollView = documentScrollView {
            let newCursorView = convert(pagePoint, from: page)
            let clip = scrollView.contentView
            let newInClip = clip.convert(newCursorView, from: self)
            let cursorInClip = clip.convert(cursorView, from: self)
            var origin = clip.bounds.origin
            origin.x += newInClip.x - cursorInClip.x
            origin.y += newInClip.y - cursorInClip.y
            let constrained = clip.constrainBoundsRect(
                NSRect(origin: origin, size: clip.bounds.size)
            ).origin
            clip.scroll(to: constrained)
            scrollView.reflectScrolledClipView(clip)
        }
    }

    /// Pure 2D scale transform around an arbitrary view-space point in a CALayer's coordinate
    /// space. Exposed as `static` so unit tests can verify exact fixed-point invariance.
    nonisolated static func layerZoomTransform(
        scale: CGFloat,
        anchorInViewBounds: NSPoint,
        viewBounds: CGRect,
        viewIsFlipped: Bool,
        layerBounds: CGRect,
        layerAnchorPoint: CGPoint,
        layerIsGeometryFlipped: Bool
    ) -> CATransform3D {
        let layerPointX = anchorInViewBounds.x
        let layerPointY = (viewIsFlipped == layerIsGeometryFlipped)
            ? anchorInViewBounds.y
            : (viewBounds.minY + viewBounds.maxY - anchorInViewBounds.y)
        let anchorX = layerBounds.origin.x + layerBounds.width * layerAnchorPoint.x
        let anchorY = layerBounds.origin.y + layerBounds.height * layerAnchorPoint.y
        let dx = layerPointX - anchorX
        let dy = layerPointY - anchorY

        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, dx, dy, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -dx, -dy, 0)
        return t
    }

    private func shouldEnterOverview(forScale candidateScale: CGFloat) -> Bool {
        guard let document,
              document.pageCount >= OverviewGridLayout.minPagesForAutoOverview,
              bounds.width > 200 else { return false }
        let pageWidth = (currentPage ?? document.page(at: 0))?.bounds(for: .cropBox).width ?? 612
        let threshold = OverviewGridLayout.enterThresholdScale(
            viewportWidth: bounds.width,
            pageWidth: pageWidth
        )
        return candidateScale <= threshold
    }

    private func shouldPreserveResizeAnchor(from oldSize: NSSize, to newSize: NSSize) -> Bool {
        guard !isRestoringResizeAnchor,
              document != nil,
              oldSize.width > 1,
              oldSize.height > 1,
              newSize.width > 1,
              newSize.height > 1 else {
            return false
        }
        return abs(oldSize.width - newSize.width) > resizeAnchorTolerance
            || abs(oldSize.height - newSize.height) > resizeAnchorTolerance
    }

    private func captureVisibleResizeAnchor() -> VisibleResizeAnchor? {
        guard document != nil,
              let scrollView = documentScrollView,
              bounds.width > 1,
              bounds.height > 1 else {
            return nil
        }

        let relativePoint = CGPoint(x: 0.5, y: 0.5)
        let viewPoint = viewportPoint(relative: relativePoint, in: scrollView)
        guard let page = page(for: viewPoint, nearest: true) else { return nil }

        return VisibleResizeAnchor(
            page: page,
            pagePoint: convert(viewPoint, to: page),
            relativeViewportPoint: relativePoint
        )
    }

    private func restoreVisibleResizeAnchor(_ anchor: VisibleResizeAnchor?) {
        guard let anchor,
              !isRestoringResizeAnchor,
              document != nil,
              let scrollView = documentScrollView else {
            return
        }

        layoutDocumentView()

        let currentViewPoint = convert(anchor.pagePoint, from: anchor.page)
        let desiredViewPoint = viewportPoint(relative: anchor.relativeViewportPoint, in: scrollView)
        guard abs(currentViewPoint.x - desiredViewPoint.x) + abs(currentViewPoint.y - desiredViewPoint.y) > resizeAnchorTolerance else {
            return
        }

        let clip = scrollView.contentView
        let currentInClip = clip.convert(currentViewPoint, from: self)
        let desiredInClip = clip.convert(desiredViewPoint, from: self)
        var origin = clip.bounds.origin
        origin.x += currentInClip.x - desiredInClip.x
        origin.y += currentInClip.y - desiredInClip.y

        let constrained = clip.constrainBoundsRect(
            NSRect(origin: origin, size: clip.bounds.size)
        )

        isRestoringResizeAnchor = true
        defer { isRestoringResizeAnchor = false }
        clip.scroll(to: constrained.origin)
        scrollView.reflectScrolledClipView(clip)
    }

    private func viewportPoint(relative point: CGPoint, in scrollView: NSScrollView) -> NSPoint {
        let viewportFrame = scrollView.contentView.frame
        let pointInScrollView = NSPoint(
            x: viewportFrame.minX + viewportFrame.width * point.x,
            y: viewportFrame.minY + viewportFrame.height * point.y
        )
        return convert(pointInScrollView, from: scrollView)
    }

    private var documentScrollView: NSScrollView? {
        if let cached = cachedScrollView, cached.superview === self {
            return cached
        }
        let found = subviews.first { $0 is NSScrollView } as? NSScrollView
        cachedScrollView = found
        return found
    }
}
