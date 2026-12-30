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

/// Tracks smoothed trackpad scroll speed in screen points/second across 60 Hz and 120 Hz
/// displays, so velocity-based scroll acceleration feels consistent regardless of refresh rate.
struct ScrollVelocityTracker {
    static let minDeltaTime: TimeInterval = 0.004
    static let maxDeltaTime: TimeInterval = 0.050
    static let nominalInitialDeltaTime: TimeInterval = 1.0 / 60.0
    static let idleResetGap: TimeInterval = 0.120
    /// Faster attack than release: flicks accelerate immediately, momentum glides smoothly down.
    static let attackTimeConstant: TimeInterval = 0.022
    static let releaseTimeConstant: TimeInterval = 0.055

    private(set) var smoothedVelocity: CGFloat = 0
    private var lastTimestamp: TimeInterval?

    mutating func reset() {
        smoothedVelocity = 0
        lastTimestamp = nil
    }

    /// Feeds one trackpad scroll event and returns the smoothed velocity in screen points/second.
    mutating func sample(
        deltaX: CGFloat,
        deltaY: CGFloat,
        timestamp: TimeInterval,
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase
    ) -> CGFloat {
        if phase == .mayBegin || phase == .began {
            reset()
        }

        let distance = hypot(deltaX, deltaY)
        let dt: TimeInterval
        if let last = lastTimestamp {
            let rawDt = timestamp - last
            if rawDt <= 0 || rawDt > Self.idleResetGap {
                if rawDt > Self.idleResetGap {
                    smoothedVelocity = 0
                }
                dt = Self.nominalInitialDeltaTime
            } else {
                dt = min(max(rawDt, Self.minDeltaTime), Self.maxDeltaTime)
            }
        } else {
            dt = Self.nominalInitialDeltaTime
        }
        lastTimestamp = timestamp

        // Zero-delta phase transition ticks (`.began`/`.ended`/momentum handoff) must not pull
        // the tracked velocity down to zero mid-flick.
        if distance > 0 {
            let instantVelocity = distance / CGFloat(dt)
            if smoothedVelocity == 0 {
                smoothedVelocity = instantVelocity
            } else {
                let tau = instantVelocity > smoothedVelocity
                    ? Self.attackTimeConstant
                    : Self.releaseTimeConstant
                let alpha = CGFloat(1.0 - exp(-dt / tau))
                smoothedVelocity += alpha * (instantVelocity - smoothedVelocity)
            }
        }

        let result = smoothedVelocity
        if momentumPhase == .ended || momentumPhase == .cancelled || phase == .cancelled {
            reset()
        }
        return result
    }
}

/// Pure 2D affine state for GPU-composited live zoom + simultaneous pan in `ReaderPDFView`
/// coordinates: `visual(q) = initialAnchor + factor * (q - initialAnchor) + pan`.
/// Keeps arbitrary cursor re-anchoring across consecutive pinches and simultaneous panning
/// mathematically jump-free when finally committed back to PDFKit's `scaleFactor`.
struct LiveZoomTransformState: Equatable {
    var baseScale: CGFloat
    var factor: CGFloat = 1.0
    var initialAnchor: CGPoint
    var pan: CGPoint = .zero

    /// Visual location of `initialAnchor` in view coordinates after scaling and panning.
    var targetAnchorInView: CGPoint {
        CGPoint(x: initialAnchor.x + pan.x, y: initialAnchor.y + pan.y)
    }

    var effectiveScale: CGFloat {
        baseScale * factor
    }

    /// Scales around an arbitrary view-space cursor `cursor` by `stepFactor`, clamping `factor`
    /// to `[minFactor, maxFactor]` while keeping the point under `cursor` fixed on screen.
    mutating func applyScaleStep(
        _ stepFactor: CGFloat,
        around cursor: CGPoint,
        minFactor: CGFloat,
        maxFactor: CGFloat
    ) {
        let clampedNewFactor = min(max(factor * stepFactor, minFactor), maxFactor)
        guard factor > 0 else { return }
        let actualStep = clampedNewFactor / factor
        guard actualStep != 1.0 else { return }
        pan = CGPoint(
            x: actualStep * pan.x + (1 - actualStep) * (cursor.x - initialAnchor.x),
            y: actualStep * pan.y + (1 - actualStep) * (cursor.y - initialAnchor.y)
        )
        factor = clampedNewFactor
    }

    /// Translates the live-zoomed layer in view coordinates (`+x` right, `+y` matches view Y axis).
    mutating func applyPan(dx: CGFloat, dy: CGFloat) {
        pan.x += dx
        pan.y += dy
    }

    /// Safe GPU pan radius (in view points) before committing back to PDFKit so newly exposed
    /// areas outside already-rasterized tiles don't flash blank margins.
    func maxSafeGpuPanDistance() -> CGFloat {
        if factor > 1.05 {
            return min(220, max(100, (factor - 1.0) * 280))
        }
        return 72
    }
}

/// PDFView subclass that intercepts trackpad scroll/magnify before PDFKit's internal
/// `PDFScrollView` consumes them, adding velocity-based trackpad acceleration, zoomed-in scroll
/// compensation, 120 fps GPU live zoom, Command+scroll zoom, and highlight context menus.
final class ReaderPDFView: PDFView {
    let regionCapture = RegionCapture()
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
    weak var floatingBar: NSView?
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
    var liveZoomChanged: ((Bool) -> Void)?
    private var isLiveZoomActive = false {
        didSet {
            if oldValue != isLiveZoomActive { liveZoomChanged?(isLiveZoomActive) }
        }
    }
    private var isPinchGestureActive = false
    private var liveZoomState = LiveZoomTransformState(baseScale: 1.0, initialAnchor: .zero)
    private var liveZoomAnchorPage: PDFPage?
    private var liveZoomAnchorPagePoint: NSPoint?
    private var liveZoomCommitWorkItem: DispatchWorkItem?
    /// Deferred commit delay after pinch / ⌘+scroll settles so consecutive pinches or quick
    /// zoom→pan adjustments stay 100% on the 120 fps GPU layer without synchronous PDFKit relayout.
    private let liveZoomCommitDelayMilliseconds: Int = 150
    /// Extreme single-burst live-zoom bounds before rebasing tiles mid-gesture.
    private let liveZoomMidGestureRebaseMax: CGFloat = 2.8
    private let liveZoomMidGestureRebaseMin: CGFloat = 0.36
    /// Trackpad pinch responsiveness multiplier (> 1.0 makes a single spread/pinch feel snappy).
    var pinchZoomSensitivity: CGFloat = 1.45
    /// Cached scroll speed multiplier (synced from ReaderSettings to avoid 120 Hz Observation reads).
    var cachedScrollSpeed: CGFloat = 1.0
    /// False while an overlay (e.g. multi-column overview grid) owns scroll & pinch events.
    var isViewportInteractive: Bool = true {
        didSet {
            if !isViewportInteractive {
                if regionCapture.dragging { regionCapture.cancel() }
                isPinchGestureActive = false
                if isLiveZoomActive {
                    commitLiveZoomIfNeeded()
                }
                isHandlingCustomScrollGesture = false
                scrollVelocityTracker.reset()
            }
        }
    }

    /// Window-scoped monitor that intercepts `.scrollWheel` and `.magnify` before PDFKit's
    /// internal `PDFScrollView` (and its `NSMagnificationGestureRecognizer`) swallows them.
    /// Written on the main thread only; `nonisolated(unsafe)` so `deinit` can remove it cleanly.
    private nonisolated(unsafe) var viewportEventMonitor: Any?
    private var scrollVelocityTracker = ScrollVelocityTracker()
    private var isHandlingCustomScrollGesture = false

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

    deinit {
        removeViewportEventMonitor()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        removeViewportEventMonitor()
        guard window != nil else {
            isPinchGestureActive = false
            if isLiveZoomActive {
                commitLiveZoomIfNeeded()
            }
            isHandlingCustomScrollGesture = false
            scrollVelocityTracker.reset()
            return
        }
        NotificationCenter.default.addObserver(self, selector: #selector(cancelCaptureOnResign),
                                               name: NSWindow.didResignKeyNotification, object: window)
        viewportEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.scrollWheel, .magnify, .leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]
        ) { [weak self] event in
            guard let self else { return event }
            return self.interceptViewportEvent(event)
        }
    }

    @objc private func cancelCaptureOnResign() {
        regionCapture.editor?.cancelDrag()
        if regionCapture.dragging { regionCapture.cancel() }
        regionCapture.session?.regionArmed = false
    }

    private nonisolated func removeViewportEventMonitor() {
        if let viewportEventMonitor {
            NSEvent.removeMonitor(viewportEventMonitor)
        }
        viewportEventMonitor = nil
    }

    /// Intercepts scroll and pinch events targeted at this PDF viewport before `PDFScrollView`
    /// consumes them in the responder chain (`PDFDocumentView -> NSClipView -> PDFScrollView`).
    private func interceptViewportEvent(_ event: NSEvent) -> NSEvent? {
        guard regionCapture.session?.isVisitingRecall != true else { return event }
        guard let window, event.window === window, window.attachedSheet == nil else { return event }
        if event.type == .keyDown {
            return regionCapture.key(event, in: self) ? nil : event
        }
        if regionCapture.editor?.intercept(event) == true { return nil }
        if event.type == .leftMouseDragged || event.type == .leftMouseUp {
            guard regionCapture.dragging else { return event }
            regionCapture.update(in: self, at: convert(event.locationInWindow, from: nil), finish: event.type == .leftMouseUp)
            return nil
        }
        if regionCapture.dragging && (event.type == .scrollWheel || event.type == .magnify) { return nil }
        if event.type == .leftMouseDown && regionCapture.session?.regionArmed != true &&
            event.modifierFlags.intersection([.option, .command, .control, .shift]) != .option { return event }
        guard isViewportInteractive,
              !isHiddenOrHasHiddenAncestor,
              document != nil else {
            return event
        }

        // Always finish an in-flight live pinch gesture even if the pointer drifts slightly.
        if event.type == .magnify, isPinchGestureActive {
            handleMagnifyEvent(event)
            return nil
        }

        if event.type == .scrollWheel, handleBarScroll(event, at: event.locationInWindow) {
            return nil
        }

        guard let hit = window.contentView?.superview?.hitTest(event.locationInWindow),
              hit.isDescendant(of: self) else {
            return event
        }

        switch event.type {
        case .leftMouseDown:
            guard let source = regionCapture.session,
                  source.readsNextRegion ? source.canInspectRegion : source.canCaptureRegion else { return event }
            if isLiveZoomActive { commitLiveZoomIfNeeded() }
            userInteractionHandler?()
            clearHighlightHover()
            regionCapture.begin(in: self, at: convert(event.locationInWindow, from: nil))
            return nil
        case .magnify:
            handleMagnifyEvent(event)
            return nil
        case .scrollWheel:
            return handleScrollWheelEvent(event) ? nil : event
        default:
            return event
        }
    }

    /// A wheel gesture can start over the floating controls. Keep its first
    /// delta, including the native NSScrollView path for notched wheels.
    func handleBarScroll(_ event: NSEvent, at pointInWindow: NSPoint) -> Bool {
        guard let bar = floatingBar, let window, bar.window === window,
              !bar.isHiddenOrHasHiddenAncestor, bar.convert(bar.bounds, to: nil).contains(pointInWindow),
              event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0,
              let scroll = documentScrollView else { return false }
        if !handleScrollWheelEvent(event) { scroll.scrollWheel(with: event) }
        return true
    }

    private let pageColorFilter = PageColorFilter()
    private var usesInkBackground = false

    func applyPageAppearance(_ appearance: PageAppearance) {
        // PDFKit magnifies inside the clip view. Filtering documentView or its clip view
        // rasterizes before magnification, visibly softening text at fractional zoom.
        let scroll = documentScrollView
        let ink = appearance.theme == .ink
        if ink != usesInkBackground {
            usesInkBackground = ink
            refreshPageBackground()
        }
        pageColorFilter.update(appearance, on: scroll ?? self)
    }

    func clearTextSelection() {
        setCurrentSelection(nil, animate: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshPageBackground()
    }

    private func refreshPageBackground() {
        // The night filter also sees the scroll track and page gaps. Give them a light
        // input so the resulting track is dark and its thumb remains visible.
        documentScrollView?.appearance = usesInkBackground ? NSAppearance(named: .aqua) : nil
        // PDFView resolves the semantic color to concrete RGB the moment backgroundColor is
        // set — a live light/dark switch (system toggle or in-app appearance setting) leaves
        // the viewport stuck in the previous scheme. Re-assert under the new appearance.
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.backgroundColor = usesInkBackground ? NSColor(white: 0.92, alpha: 1) : .windowBackgroundColor
        }
    }

    var scrollViewForObservation: NSScrollView? {
        documentScrollView
    }

    override func magnify(with event: NSEvent) {
        handleMagnifyEvent(event)
    }

    private func handleMagnifyEvent(_ event: NSEvent) {
        clearHighlightHover()
        userInteractionHandler?()

        // Any active pinch immediately supersedes a prior scroll gesture/momentum.
        isHandlingCustomScrollGesture = false
        scrollVelocityTracker.reset()

        if event.phase == .began || (!isLiveZoomActive && gestureStartScale == nil) {
            gestureStartScale = isLiveZoomActive ? liveZoomState.effectiveScale : scaleFactor
            gestureStartAutoScales = autoScales
        }

        if event.phase == .began || event.phase == .changed {
            isPinchGestureActive = true
            liveZoomCommitWorkItem?.cancel()
            liveZoomCommitWorkItem = nil
        }

        // Fast GPU-composited live pinch: scale & pan `documentView.layer` via CATransform3D at
        // 120 fps without synchronous PDFKit relayout on every tick, then defer committing
        // `scaleFactor` until the pinch/pan burst settles.
        let cursorInView = convert(event.locationInWindow, from: nil)
        let stepFactor = exp(event.magnification * pinchZoomSensitivity)

        if stepFactor != 1.0 {
            if !isLiveZoomActive {
                beginLiveZoom(anchorInView: cursorInView)
            }
            let minFactor = commandScrollZoomMin / max(liveZoomState.baseScale, 0.01)
            let maxFactor = commandScrollZoomMax / max(liveZoomState.baseScale, 0.01)
            liveZoomState.applyScaleStep(
                stepFactor,
                around: cursorInView,
                minFactor: minFactor,
                maxFactor: maxFactor
            )
            let effectiveScale = liveZoomState.effectiveScale

            if event.magnification < 0, shouldEnterOverview(forScale: effectiveScale) {
                let trigger = OverviewZoomTrigger(
                    viewportWidth: bounds.width,
                    targetScale: effectiveScale,
                    preGestureScale: gestureStartScale ?? liveZoomState.baseScale,
                    preGestureAutoScales: gestureStartAutoScales
                )
                isPinchGestureActive = false
                cancelLiveZoomWithoutCommit()
                gestureStartScale = nil
                zoomOutIntoOverviewHandler?(trigger)
                return
            }

            if applyCurrentLiveZoomTransform() {
                // Only rebase mid-gesture on very large single-burst zooms so normal 1×→2.5×
                // diagram zooms stay completely hitch-free until fingers settle.
                if liveZoomState.factor >= liveZoomMidGestureRebaseMax
                    || liveZoomState.factor <= liveZoomMidGestureRebaseMin {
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
            isPinchGestureActive = false
            gestureStartScale = nil
            if isLiveZoomActive {
                // Defer the synchronous PDFKit `scaleFactor` commit briefly so a consecutive
                // pinch or immediate fine pan stays on the 120 fps GPU layer without stalling.
                scheduleLiveZoomCommit(delayMilliseconds: liveZoomCommitDelayMilliseconds)
            }
        }
    }

    override func smartMagnify(with event: NSEvent) {
        isPinchGestureActive = false
        commitLiveZoomIfNeeded()
        clearHighlightHover()
        userInteractionHandler?()
        super.smartMagnify(with: event)
    }

    override func keyDown(with event: NSEvent) {
        isPinchGestureActive = false
        commitLiveZoomIfNeeded()
        userInteractionHandler?()
        super.keyDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        if !handleScrollWheelEvent(event) {
            super.scrollWheel(with: event)
        }
    }

    /// Handles scroll-wheel and trackpad scroll events. Returns `true` when this view consumed
    /// the event (so the local event monitor drops it before `PDFScrollView` sees it), or `false`
    /// to let `PDFScrollView` run its native path untouched.
    @discardableResult
    func handleScrollWheelEvent(_ event: NSEvent) -> Bool {
        clearHighlightHover()
        userInteractionHandler?()

        // Command + scroll → zoom around the cursor.
        if event.modifierFlags.contains(.command) {
            isHandlingCustomScrollGesture = false
            scrollVelocityTracker.reset()
            applyCommandScrollZoom(event)
            return true
        }

        let hasDelta = event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0
        var preSampledVelocity: CGFloat?

        if isLiveZoomActive {
            // 1. Never abort/commit live zoom on zero-delta transition events (`.mayBegin`,
            //    `.began`, `.ended`, `.cancelled`) that macOS emits constantly around pinches.
            if !hasDelta {
                return true
            }

            // 2. While two fingers are actively pinching: swallow stale momentum ticks from a
            //    prior flick, and fold simultaneous two-finger pan directly into the GPU layer.
            if isPinchGestureActive {
                if event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty {
                    let panDx = event.scrollingDeltaX
                    let panDy = (isFlipped ? 1 : -1) * event.scrollingDeltaY
                    liveZoomState.applyPan(dx: panDx, dy: panDy)
                    _ = applyCurrentLiveZoomTransform()
                }
                return true
            }

            // 3. During the brief post-pinch deferred-commit window: absorb small adjustments
            //    into 120 fps GPU pan (just like Safari); only commit once when the user launches
            //    a fast flick or pans past the safe already-rasterized margin.
            if event.hasPreciseScrollingDeltas {
                let velocity = scrollVelocityTracker.sample(
                    deltaX: event.scrollingDeltaX,
                    deltaY: event.scrollingDeltaY,
                    timestamp: event.timestamp,
                    phase: event.phase,
                    momentumPhase: event.momentumPhase
                )
                preSampledVelocity = velocity

                let dampedX = Self.dampedHorizontalDelta(
                    deltaX: event.scrollingDeltaX,
                    deltaY: event.scrollingDeltaY
                )
                let panDx = dampedX
                let panDy = (isFlipped ? 1 : -1) * event.scrollingDeltaY
                let nextPanX = liveZoomState.pan.x + panDx
                let nextPanY = liveZoomState.pan.y + panDy
                let safeMargin = liveZoomState.maxSafeGpuPanDistance()

                if velocity < 750 && hypot(nextPanX, nextPanY) <= safeMargin {
                    liveZoomState.applyPan(dx: panDx, dy: panDy)
                    if applyCurrentLiveZoomTransform() {
                        scheduleLiveZoomCommit(delayMilliseconds: liveZoomCommitDelayMilliseconds)
                        return true
                    }
                }
            }

            // Fast flick or pan beyond safe GPU tile margin → commit exact visual position once
            // and immediately continue scrolling in the same frame so zero input is lost.
            commitLiveZoomIfNeeded()
        }

        // Trackpad scroll handling:
        // 1. When zoomed in (magnification > 1.05), NSScrollView divides `scrollingDelta` by
        //    `magnification`, making vertical reading pace feel 2×–4× slower across the page.
        //    Compensating with `documentScrollDelta` keeps reading pace consistent after zooming.
        // 2. When the user increases `scrollSpeed` (> 1.0×), apply a velocity-based acceleration
        //    curve: slow reading stays near 1× for precision, fast flicks smoothly ramp up to the
        //    configured ceiling.
        // 3. Classic notched mouse wheels (`!hasPreciseScrollingDeltas`) stay on PDFKit's native
        //    path so line/page snapping keeps working.
        guard event.hasPreciseScrollingDeltas,
              let scrollView = documentScrollView else {
            isHandlingCustomScrollGesture = false
            scrollVelocityTracker.reset()
            return false
        }

        let maxSpeed = cachedScrollSpeed
        let wantsCustomScroll = maxSpeed > 1.0 || scrollView.magnification > 1.05

        // Keep an entire trackpad gesture (including `.began`/`.ended`/momentum tail) on a single
        // path so `PDFScrollView` never receives half a live-scroll lifecycle.
        let isGestureStart = event.phase == .mayBegin || event.phase == .began
        let isPhaseLess = event.phase.isEmpty && event.momentumPhase.isEmpty
        let isGestureEnd = event.momentumPhase == .ended
            || event.momentumPhase == .cancelled
            || event.phase == .cancelled

        if isGestureStart || isPhaseLess {
            isHandlingCustomScrollGesture = wantsCustomScroll
        } else if !isHandlingCustomScrollGesture && wantsCustomScroll {
            // Also pick up seamlessly if we just handed off from GPU live-zoom mid-scroll.
            if !event.momentumPhase.isEmpty || preSampledVelocity != nil {
                isHandlingCustomScrollGesture = true
            }
        }

        guard isHandlingCustomScrollGesture else {
            scrollVelocityTracker.reset()
            return false
        }

        let velocity = preSampledVelocity ?? scrollVelocityTracker.sample(
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY,
            timestamp: event.timestamp,
            phase: event.phase,
            momentumPhase: event.momentumPhase
        )
        let effectiveSpeed = Self.effectiveScrollMultiplier(
            maxSpeed: maxSpeed,
            velocityPointsPerSecond: velocity
        )

        if hasDelta {
            scrollClipView(event, in: scrollView, multiplier: effectiveSpeed)
        }

        if isGestureEnd || isPhaseLess {
            isHandlingCustomScrollGesture = false
        }
        return true
    }

    /// Scroll the internal clip view directly with zoom-compensated, velocity-scaled trackpad
    /// deltas. System momentum events keep streaming through the monitor, preserving native macOS
    /// inertial deceleration while keeping zoomed-in reading pace brisk and fast flicks snappy.
    private func scrollClipView(_ event: NSEvent, in scrollView: NSScrollView, multiplier: CGFloat) {
        let clip = scrollView.contentView
        let dampedX = Self.dampedHorizontalDelta(
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY
        )
        let delta = Self.documentScrollDelta(
            deltaX: dampedX,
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

    /// Velocity-based trackpad acceleration curve.
    /// Slow reading (≤ 180 pt/s) stays at 1.0× for precision; fast flicks (≥ 1250 pt/s) smoothly
    /// ramp up to `maxSpeed` via a C¹ smoothstep curve so fast swipes cover multiple pages while
    /// momentum settles gently back to 1.0× as it slows down.
    nonisolated static func effectiveScrollMultiplier(
        maxSpeed: CGFloat,
        velocityPointsPerSecond: CGFloat
    ) -> CGFloat {
        let ceiling = max(maxSpeed, 1.0)
        guard ceiling > 1.0 else { return 1.0 }
        let slowThreshold: CGFloat = 180
        let fastThreshold: CGFloat = 1250
        let t = min(max((velocityPointsPerSecond - slowThreshold) / (fastThreshold - slowThreshold), 0), 1)
        let smooth = t * t * (3 - 2 * t)
        return 1.0 + (ceiling - 1.0) * smooth
    }

    /// Suppresses tiny accidental horizontal drift during a dominant vertical scroll so bypassing
    /// `NSScrollView` does not introduce sideways wobble when flicking vertically while zoomed in.
    nonisolated static func dampedHorizontalDelta(deltaX: CGFloat, deltaY: CGFloat) -> CGFloat {
        let absX = abs(deltaX)
        let absY = abs(deltaY)
        if absY > absX * 2.5 && absX < 4.0 {
            return 0
        }
        return deltaX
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
        if regionCapture.session?.regionArmed == true || event.modifierFlags.intersection([.option, .control, .command, .shift]) == .option {
            NSCursor.crosshair.set()
            clearHighlightHover()
            return
        }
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
                gestureStartScale = isLiveZoomActive ? liveZoomState.effectiveScale : scaleFactor
                gestureStartAutoScales = autoScales
            }
        } else {
            gestureStartScale = isLiveZoomActive ? liveZoomState.effectiveScale : scaleFactor
            gestureStartAutoScales = autoScales
        }
        lastCommandZoomAt = now

        let cursorView = convert(event.locationInWindow, from: nil)
        let stepFactor = exp(delta * commandScrollZoomSensitivity)

        if !isLiveZoomActive {
            beginLiveZoom(anchorInView: cursorView)
        }
        let minFactor = commandScrollZoomMin / max(liveZoomState.baseScale, 0.01)
        let maxFactor = commandScrollZoomMax / max(liveZoomState.baseScale, 0.01)
        liveZoomState.applyScaleStep(
            stepFactor,
            around: cursorView,
            minFactor: minFactor,
            maxFactor: maxFactor
        )
        let target = liveZoomState.effectiveScale

        if delta < 0, shouldEnterOverview(forScale: target) {
            let trigger = OverviewZoomTrigger(
                viewportWidth: bounds.width,
                targetScale: target,
                preGestureScale: gestureStartScale ?? liveZoomState.baseScale,
                preGestureAutoScales: gestureStartAutoScales
            )
            cancelLiveZoomWithoutCommit()
            gestureStartScale = nil
            lastCommandZoomAt = nil
            zoomOutIntoOverviewHandler?(trigger)
            return
        }

        if applyCurrentLiveZoomTransform() {
            if liveZoomState.factor >= liveZoomMidGestureRebaseMax
                || liveZoomState.factor <= liveZoomMidGestureRebaseMin {
                commitLiveZoomIfNeeded()
            } else {
                scheduleLiveZoomCommit(delayMilliseconds: liveZoomCommitDelayMilliseconds)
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
        liveZoomState = LiveZoomTransformState(baseScale: scaleFactor, initialAnchor: anchorInView)
        liveZoomAnchorPage = page(for: anchorInView, nearest: true)
        liveZoomAnchorPagePoint = liveZoomAnchorPage.map { convert(anchorInView, to: $0) }
    }

    @discardableResult
    private func applyCurrentLiveZoomTransform() -> Bool {
        guard let scrollView = documentScrollView,
              let docView = scrollView.documentView,
              let layer = docView.layer else {
            return false
        }
        let anchorInDoc = docView.convert(liveZoomState.initialAnchor, from: self)
        let targetInDoc = docView.convert(liveZoomState.targetAnchorInView, from: self)
        let transform = Self.layerZoomTransform(
            scale: liveZoomState.factor,
            anchorInViewBounds: anchorInDoc,
            targetInViewBounds: targetInDoc,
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

        let state = liveZoomState
        let finalScale = max(commandScrollZoomMin, min(commandScrollZoomMax, state.effectiveScale))
        let targetAnchorView = state.targetAnchorInView
        let anchorPage = liveZoomAnchorPage
        let anchorPagePoint = liveZoomAnchorPagePoint

        isLiveZoomActive = false
        liveZoomState = LiveZoomTransformState(baseScale: finalScale, initialAnchor: .zero)
        liveZoomAnchorPage = nil
        liveZoomAnchorPagePoint = nil

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        if let docLayer = documentScrollView?.documentView?.layer {
            docLayer.transform = CATransform3DIdentity
        }

        // Skip full PDFKit document relayout if the user zoomed back to the exact starting scale.
        if abs(state.factor - 1.0) >= 0.002 {
            autoScales = false
            scaleFactor = finalScale
        }

        if let page = anchorPage, let pagePoint = anchorPagePoint, let scrollView = documentScrollView {
            let newCursorView = convert(pagePoint, from: page)
            let clip = scrollView.contentView
            // Convert both points into `clip.bounds` coordinates so `scrollView.magnification`
            // and coordinate flipping are accounted for exactly.
            let newInClip = clip.convert(newCursorView, from: self)
            let targetInClip = clip.convert(targetAnchorView, from: self)
            var origin = clip.bounds.origin
            origin.x += newInClip.x - targetInClip.x
            origin.y += newInClip.y - targetInClip.y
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
        isPinchGestureActive = false
        liveZoomState = LiveZoomTransformState(baseScale: scaleFactor, initialAnchor: .zero)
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

    /// Pure 2D scale + optional pan transform in a layer-backed `NSView`'s coordinate space:
    /// maps `anchorInViewBounds` to `targetInViewBounds` (defaults to fixed-point scaling when
    /// nil) while scaling around it by `scale`. AppKit layer-backed views align `layer.bounds`
    /// and sublayer frames directly with `view.bounds` regardless of `view.isFlipped` vs
    /// `layer.isGeometryFlipped` (flipping is handled above the backing layer), so coordinates
    /// must NOT be Y-inverted by `viewBounds.maxY - y`.
    nonisolated static func layerZoomTransform(
        scale: CGFloat,
        anchorInViewBounds: NSPoint,
        targetInViewBounds: NSPoint? = nil,
        viewBounds: CGRect,
        viewIsFlipped: Bool,
        layerBounds: CGRect,
        layerAnchorPoint: CGPoint,
        layerIsGeometryFlipped: Bool
    ) -> CATransform3D {
        let target = targetInViewBounds ?? anchorInViewBounds
        let anchorX = layerBounds.origin.x + layerBounds.width * layerAnchorPoint.x
        let anchorY = layerBounds.origin.y + layerBounds.height * layerAnchorPoint.y
        let srcDx = anchorInViewBounds.x - anchorX
        let srcDy = anchorInViewBounds.y - anchorY
        let dstDx = target.x - anchorX
        let dstDy = target.y - anchorY

        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, dstDx, dstDy, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -srcDx, -srcDy, 0)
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
