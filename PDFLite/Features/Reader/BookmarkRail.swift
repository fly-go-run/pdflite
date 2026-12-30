import SwiftUI

/// Only the rendered ribbon moves. The hit area stays anchored to the page index.
struct BookmarkGroup: Identifiable {
    let y: CGFloat
    var items: [HighlightItem]
    var id: String { items[0].id }

    func target(activeID: String?) -> HighlightItem? {
        items.count == 1 ? items.first : items.first { $0.id == activeID }
    }

    /// A lone exposed ribbon is unambiguous even after leaving its preview.
    func pullTarget(activeID: String?, dx: CGFloat) -> HighlightItem? {
        if let active = target(activeID: activeID) { return active }
        guard dx < 0 else { return nil }
        let marked = items.filter(\.isImportant)
        return marked.count == 1 ? marked.first : nil
    }

    func previewTarget(activeID: String?) -> HighlightItem {
        target(activeID: activeID) ?? items.first(where: \.isImportant) ?? items[0]
    }

    var anchorY: CGFloat { y + 40 }
    private(set) var hitBand: Range<CGFloat> = 0..<0

    var pageRange: String {
        let start = items[0].pageIndex + 1
        let end = (items.map(\.endPageIndex).max() ?? items[0].pageIndex) + 1
        return start == end ? "\(start)" : "\(start)–\(end)"
    }

    func contains(page: Int) -> Bool {
        items.contains { $0.pageIndex <= page && page <= $0.endPageIndex }
    }

    static func layout(_ ordered: [HighlightItem], pages: Int, height: CGFloat) -> [Self] {
        var groups: [Self] = []
        let travel = max(0, height - 44)
        for item in ordered {
            let fraction = min(1, max(0, CGFloat(item.pageIndex) / CGFloat(max(1, pages - 1))))
            let y = min(22, height / 2) + fraction * travel
            if let lastY = groups.last?.y, y - lastY < 44 {
                groups[groups.count - 1].items.append(item)
            } else {
                groups.append(Self(y: y, items: [item]))
            }
        }
        // Share very small gaps at the midpoint. Larger gaps remain selectable paper.
        let half = BookmarkPresence.height / 2
        for i in groups.indices {
            let y = groups[i].anchorY
            var top = y - half
            if i > 0, y - groups[i - 1].anchorY <= BookmarkPresence.height + 10 {
                top = (groups[i - 1].anchorY + y) / 2
                groups[i - 1].hitBand = groups[i - 1].hitBand.lowerBound..<top
            }
            groups[i].hitBand = top..<(y + half)
        }
        return groups
    }
}

struct BookmarkPull {
    static let threshold: CGFloat = 14
    static let previewDistance: CGFloat = 54
    static let stepDistance: CGFloat = 52
    enum Action: Equatable { case none, cancel, preview, step(Int) }
    let groupID: String
    var target: HighlightItem?
    var dx: CGFloat
    var moved = false
    var trackY: CGFloat?
    var borrowing: Bool { trackY != nil }

    // Positive travel means pulling into the page. Ease the tip as borrowing approaches.
    func paperWidth(resting start: CGFloat) -> CGFloat {
        if dx < 0 { return max(28, start + dx) }
        let progress = min(1, dx / Self.previewDistance)
        return start + Self.previewDistance * progress * (1 - 0.35 * progress)
    }

    // Borrowing is latched until release, even if the pointer crosses the
    // importance threshold again while moving back towards the edge.
    mutating func move(x: CGFloat, y: CGFloat) -> Action {
        if let trackY {
            let distance = y - trackY
            guard abs(distance) >= Self.stepDistance else { return .none }
            self.trackY = y
            return .step(distance > 0 ? 1 : -1)
        }
        guard moved || hypot(x, y) >= BookmarkPresence.tolerance else { return .none }
        moved = true
        dx = x
        if abs(y) > max(24, abs(x) * 1.3) { return .cancel }
        if x >= Self.previewDistance {
            trackY = y
            return .preview
        }
        return .none
    }

    var ready: Bool {
        guard !borrowing, dx < Self.previewDistance, let target else { return false }
        return (target.isImportant ? -dx : dx) >= Self.threshold
    }
}

enum BookmarkInk {
    static let tint = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.62, green: 0.79, blue: 0.86, alpha: 1)
            : NSColor(srgbRed: 0.23, green: 0.38, blue: 0.47, alpha: 1)
    }
    static let accent = Color(nsColor: tint)
}

struct ImportanceButton: View {
    let session: DocumentSession
    let item: HighlightItem

    var body: some View {
        let title = item.isImportant ? "取消重点" : "标为重点"
        Button {
            session.setImportant(!item.isImportant, groupID: item.id)
        } label: {
            ImportanceGlyph(marked: item.isImportant)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }
}

struct ImportanceGlyph: View {
    let marked: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Capsule().frame(width: 15, height: marked ? 2.5 : 1.5)
                .overlay(alignment: .trailing) {
                    if marked { Capsule().frame(width: 2, height: 5) }
                }
            Capsule().frame(width: 11, height: 1.5)
            Capsule().frame(width: 7, height: 1.5)
        }
        .foregroundStyle(marked ? Color.primary : Color.secondary)
        .accessibilityValue(marked ? "已标为重点" : "未标为重点")
    }
}

/// The approach zone is passive. Only the last part of the approach can start a dwell.
struct BookmarkPresence: Equatable {
    static let approach: CGFloat = 24
    static let height: CGFloat = 38
    static let tolerance: CGFloat = 8
    static let dwell: Duration = .milliseconds(320)
    static let panelGap: CGFloat = 3

    static func width(margin: CGFloat, clipped: Bool) -> CGFloat {
        clipped ? 42 : margin < 50 ? 48 : 60
    }
    let amount: CGFloat
    let traceOpacity: Double

    /// On cropped pages require an intentional approach to the last 12 pt. Once awake,
    /// keep the entire tab reachable as the pointer moves toward its inner tip.
    static func canWake(distance: CGFloat, clipped: Bool, awake: Bool, returningToPaper: Bool = false) -> Bool {
        !clipped || distance <= (awake || returningToPaper ? width(margin: 0, clipped: true) : 12)
    }

    // A dormant trace should never take the full paper-sized rectangle away from text.
    func hitSize(paper: Bool, width: CGFloat, height: CGFloat) -> CGSize {
        if paper && amount == 1 { return CGSize(width: width, height: height) }
        if traceOpacity > 0 { return CGSize(width: 8, height: 10) }
        return .zero
    }

    /// The tip is where the list opened. Its two right corners form a safe path
    /// across other tabs, including when the list is clamped to the window.
    static func headsToList(from tip: CGPoint, to point: CGPoint, span: ClosedRange<CGFloat>) -> Bool {
        if point.x < 0 {
            return point.x >= -approach && point.y >= span.lowerBound - panelGap &&
                point.y <= span.upperBound + panelGap
        }
        guard tip.x >= 0, point.x < tip.x else { return false }
        let t = min(1, (tip.x - point.x) / (tip.x + panelGap))
        let top = tip.y + (span.lowerBound - tip.y) * t
        let bottom = tip.y + (span.upperBound - tip.y) * t
        return point.y >= top - 6 && point.y <= bottom + 6
    }

    init(_ mode: BookmarkVisibility, x: CGFloat?, engaged: Bool, reduced: Bool) {
        let t = min(1, max(0, 1 + (x ?? -Self.approach) / Self.approach))
        if engaged || t == 1 {
            amount = 1
        } else {
            amount = reduced ? 0 : t * t * (3 - 2 * t)
        }
        traceOpacity = mode == .trace ? 0.24 * (1 - Double(amount)) : 0
    }
}

/// Distance is measured along the page, never from a moving tip.
struct BookmarkFan: Equatable {
    let reach: CGFloat
    let layers: Int
    let marked: Bool
    let current: Bool

    init(distance: CGFloat?, settled: Bool, count: Int, marked: Bool, current: Bool) {
        let t = min(1, max(0, (abs(distance ?? 117) - 9) / 108))
        reach = settled ? 1 : (1 + cos(.pi * t)) / 2
        layers = min(3, max(1, count))
        self.marked = marked
        self.current = current
    }

    func length(_ layer: Int) -> CGFloat {
        if layer == 2 { return 6 + 5 * reach }
        if layer == 1 { return 8 + 10 * reach }
        let base: CGFloat = (marked ? 17 : 10) + (current ? 4 : 0)
        return base + ((marked ? 27 : 25) - base) * reach
    }
}

private struct BookmarkPaper: View {
    let label: String
    let fan: BookmarkFan
    let width: CGFloat
    let compact: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        let paper = dark ? Color(red: 0.22, green: 0.31, blue: 0.31)
                         : Color(red: 0.88, green: 0.92, blue: 0.91)
        let ink = dark ? Color(red: 0.72, green: 0.83, blue: 0.82)
                       : Color(red: 0.21, green: 0.37, blue: 0.38)
        let shape = UnevenRoundedRectangle(topLeadingRadius: 8, bottomLeadingRadius: 8)
        VStack(spacing: 3) {
            Text(label).font(.system(size: compact ? 11 : 13, weight: .semibold))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.55)
            VStack(alignment: .trailing, spacing: 1) {
                Capsule().frame(width: min(28, width - 8), height: fan.marked ? 3 : 1.5).opacity(0.8)
                if fan.layers > 1 { Capsule().frame(width: 20, height: 1.5).opacity(0.52) }
            }
        }
        .foregroundStyle(ink)
        .padding(.horizontal, 3)
        .frame(width: width, height: 30)
        .background {
            shape.fill(paper)
                .overlay(shape.strokeBorder(.white.opacity(0.2), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.12), radius: 1, y: 1)
                .shadow(color: .black.opacity(0.07), radius: 4, y: 2)
        }
    }
}

private struct BookmarkLeaves: View {
    let fan: BookmarkFan
    let presence: BookmarkPresence
    let label: String?
    let width: CGFloat
    let drag: BookmarkPull?
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        // The same edge can cross white paper and a dark canvas, independent of app theme.
        let ink = Color(white: 0.46).opacity(fan.marked ? 1 : fan.current ? 0.89 : 0.60 + 0.26 * fan.reach)
        VStack(alignment: .trailing, spacing: 2) {
            ForEach(0..<fan.layers, id: \.self) { layer in
                let length = fan.length(layer)
                UnevenRoundedRectangle(topLeadingRadius: 1, bottomLeadingRadius: 1)
                    .fill(ink.opacity(layer == 0 ? 1 : layer == 1 ? 0.64 : 0.48))
                    .frame(width: length, height: layer == 0 ? (fan.marked ? 3 : 2) : layer == 1 ? 1.5 : 1)
                    .animation(reduced || drag != nil ? nil :
                        .spring(duration: 0.19 + Double(layer) * 0.055, bounce: 0.035), value: fan)
            }
        }
        .fixedSize()
        .scaleEffect(x: 0.25 + 0.75 * presence.amount, y: 1, anchor: .trailing)
        .opacity(label == nil ? presence.amount : 0)
        .frame(width: width, height: BookmarkPresence.height, alignment: .trailing)
        .overlay(alignment: .trailing) {
            UnevenRoundedRectangle(topLeadingRadius: 0.75, bottomLeadingRadius: 0.75)
                .fill(Color(white: 0.48).opacity(2 * presence.traceOpacity))
                .frame(width: 5, height: 1.5)
        }
        .animation(reduced || drag != nil ? nil : .easeOut(duration: 0.17), value: presence)
        .overlay(alignment: .trailing) {
            if let label {
                BookmarkPaper(label: label, fan: fan,
                              width: drag?.paperWidth(resting: width - 2) ?? width - 2, compact: width < 48)
                    .animation(reduced || drag != nil ? nil : .timingCurve(0.2, 0.74, 0.17, 1, duration: 0.19),
                               value: drag?.dx)
                    .transition(.scale(scale: 0.25, anchor: .trailing).combined(with: .opacity))
            }
        }
        .animation(.timingCurve(0.2, 0.74, 0.17, 1, duration: label == nil ? 0.14 : 0.21), value: label)
        .transaction { if drag != nil || reduced { $0.animation = nil } }
    }
}

/// Passive proximity tracking, including gaps between controls. Coordinates
/// start at the top left. Never take a click or focus from the document.
struct ReaderPointerTracking: NSViewRepresentable {
    let update: (CGPoint?) -> Void

    func makeNSView(context: Context) -> EdgeSensor {
        let sensor = EdgeSensor()
        // inVisibleRect follows resizing, even when attached before the window is key.
        sensor.addTrackingArea(NSTrackingArea(rect: .zero,
            options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited, .mouseMoved],
            owner: sensor, userInfo: nil))
        return sensor
    }
    func updateNSView(_ sensor: EdgeSensor, context: Context) { sensor.update = update }

    final class EdgeSensor: NSView {
        var update: ((CGPoint?) -> Void)?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
        override func mouseMoved(with event: NSEvent) {
            guard NSEvent.pressedMouseButtons == 0 else { update?(nil); return }
            update?(convert(event.locationInWindow, from: nil))
        }
        override func mouseExited(with event: NSEvent) { update?(nil) }
    }
}

private extension NSScrollView {
    // Ask the actual scroll view, since overlay scrollers retain a frame even when hidden.
    func hitsScroller(atWindowPoint point: CGPoint) -> Bool {
        guard let parent = superview, let hit = hitTest(parent.convert(point, from: nil)) else { return false }
        return [verticalScroller, horizontalScroller].compactMap { $0 }.contains { hit.isDescendant(of: $0) }
    }
}

/// Track from mouse-down, including a stationary press and drags outside the
/// window. Never make the transparent hit target the PDF's first responder.
private struct RibbonInput: NSViewRepresentable {
    enum Phase { case down, drag, up(inside: Bool) }
    let scroll: NSScrollView?
    let handle: (Phase, CGSize) -> Void

    func makeNSView(context: Context) -> HitArea { HitArea() }
    func updateNSView(_ view: HitArea, context: Context) {
        view.scroll = scroll
        view.handle = handle
    }

    final class HitArea: NSView {
        weak var scroll: NSScrollView?
        var handle: ((Phase, CGSize) -> Void)?
        private var start: CGPoint?
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard window?.isKeyWindow == true, let hit = super.hitTest(point), let parent = superview else { return nil }
            switch NSApp.currentEvent?.type {
            case .scrollWheel, .magnify, .rightMouseDown: return nil
            default: break
            }
            if scroll?.hitsScroller(atWindowPoint: parent.convert(point, to: nil)) == true { return nil }
            return hit
        }

        override func mouseDown(with event: NSEvent) {
            start = event.locationInWindow
            handle?(.down, .zero)
        }

        private func delta(_ event: NSEvent, from point: CGPoint) -> CGSize {
            CGSize(width: point.x - event.locationInWindow.x, height: point.y - event.locationInWindow.y)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start else { return }
            NSCursor.closedHand.set()
            handle?(.drag, delta(event, from: start))
        }

        override func mouseUp(with event: NSEvent) {
            guard let start else { return }
            self.start = nil
            window?.invalidateCursorRects(for: self)
            let point = convert(event.locationInWindow, from: nil)
            handle?(.up(inside: bounds.contains(point)), delta(event, from: start))
        }
    }
}

struct BookmarkRail: View {
    let session: DocumentSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @FocusState private var focusedIndex: BookmarkFilter?
    @State private var savedID: String?
    @State private var pull: BookmarkPull?
    @State private var hovered: String?
    @State private var pointer: CGPoint?
    @State private var restOrigin: CGPoint?
    @State private var listOrigin: CGPoint?
    @State private var pendingSwitch: (id: String, point: CGPoint)?
    @State private var panel: Panel?
    @State private var pinned = false
    @State private var insideList = false
    @State private var hoveredRow: String?
    @State private var keyboardRow: String?
    @State private var hoverTask: Task<Void, Never>?
    @State private var holdTask: Task<Void, Never>?
    @State private var toast: DocumentSession.ImportanceChange?

    private enum Panel: Hashable {
        case group(String)
        case index(BookmarkFilter)

        var filter: BookmarkFilter? {
            if case .index(let value) = self { return value }
            return nil
        }
    }

    private func rows(for panel: Panel, groups: [BookmarkGroup]) -> [HighlightItem] {
        switch panel {
        case .group(let id): groups.first { $0.id == id }?.items ?? []
        case .index(let filter): filter.rows(in: session.highlights)
        }
    }

    private var ink: Color { .primary.opacity(0.72) }
    private var capturing: Bool { session.regionDraft != nil || session.regionArmed }
    private var suspended: Bool {
        capturing || session.isViewportScrolling || session.isViewportZooming || session.isVisitingRecall
    }
    // When the page extends beyond the viewport, a trace could sit on a glyph or figure.
    private var clipped: Bool {
        guard let document = session.pdfView?.documentView else { return false }
        return document.bounds.width > document.visibleRect.width + 1
    }
    private var presence: BookmarkPresence {
        if suspended && pull == nil {
            return BookmarkPresence(.hidden, x: nil, engaged: false, reduced: true)
        }
        let engaged = panel != nil || pull != nil || session.annotationReview?.bookmark != nil ||
            focusedIndex != nil || voiceOver
        return BookmarkPresence(clipped ? .hidden : session.readerSettings.bookmarkVisibility,
                                x: pointer?.x, engaged: engaged, reduced: reduceMotion)
    }
    private var surface: Color { Color(nsColor: .controlBackgroundColor) }
    private var accent: Color { BookmarkInk.accent }
    private var borrowing: Bool {
        session.annotationReview?.momentary == true && session.annotationReview?.bookmark != nil
    }
    private var important: [HighlightItem] { BookmarkFilter.important.rows(in: session.highlights) }
    private var activeID: String? { session.activeHighlightID }

    private func showsControl(_ control: BookmarkFilter, height: CGFloat) -> Bool {
        guard clipped else { return true }
        if voiceOver || focusedIndex == control || panel?.filter == control { return true }
        guard let pointer, pointer.x >= 0, panel == nil, pull == nil else { return false }
        return control == .all ? pointer.y < 40 : pointer.y > height - 40
    }

    private func edgeButton(_ control: BookmarkFilter, count: Int, display: BookmarkPresence,
                            size: CGSize) -> some View {
        let index = control == .all
        let visible = (!index || session.annotationReview == nil) && showsControl(control, height: size.height)
        let opened = index ? panel?.filter != nil : panel == .index(control)
        return Button {
            if opened { closeList() }
            else { open(.index(control), fixed: true) }
        } label: {
            Group {
                if index {
                    Image(systemName: opened ? "bookmark.fill" : "bookmark")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(ink)
                } else {
                    ImportanceGlyph(marked: true)
                }
            }
            .frame(width: 26, height: 26)
            .background(.regularMaterial, in: Circle())
            .opacity(visible ? display.amount : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: visible ? display.amount : 0)
            .frame(width: 32, height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(visible && display.amount == 1)
        .accessibilityHidden(index && session.annotationReview != nil)
        .focused($focusedIndex, equals: control)
        .offset(y: index ? 0 : size.height - 40)
        .help(index ? "浏览本篇标注 (B)" : "查看全部重点（\(count) 处）")
        .accessibilityLabel(index ? "浏览本篇 \(count) 处标注" : "查看 \(count) 处重点")
        .frame(width: size.width, alignment: .trailing)
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let height = max(0, size.height - 80)
            let groups = BookmarkGroup.layout(session.highlights, pages: session.pageCount, height: height)
            let selected = activeID
            let favorites = important
            let scroll = session.pdfView?.scrollViewForObservation
            let inset = scroll?.scrollerStyle == .legacy ? scroll?.verticalScroller?.frame.width ?? 0 : 0
            let margin = (size.width - inset - (scroll?.documentView?.bounds.width ?? size.width) * session.scaleFactor) / 2
            let reach = BookmarkPresence.width(margin: margin, clipped: clipped)
            let x = size.width - reach - inset
            let display = presence
            let railSize = CGSize(width: reach, height: size.height)
            ZStack(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    edgeButton(.all, count: session.highlights.count, display: display, size: railSize)
                    if !favorites.isEmpty {
                        edgeButton(.important, count: favorites.count, display: display, size: railSize)
                    }
                    ForEach(groups) { group in
                        tab(group, selected: selected, display: display, reach: reach)
                            .position(x: reach / 2, y: group.anchorY)
                    }
                }
                .frame(width: reach, height: size.height, alignment: .topLeading)
                .allowsHitTesting(!suspended || pull != nil)
                .overlay(alignment: .trailing) {
                    ReaderPointerTracking { point in
                        let onScroller = NSApp.currentEvent.map { scroll?.hitsScroller(atWindowPoint: $0.locationInWindow) == true } ?? false
                        track(onScroller ? nil : point.map { CGPoint(x: $0.x - BookmarkPresence.approach, y: $0.y) },
                              groups: groups, reach: reach, height: size.height)
                    }
                        .frame(width: reach + BookmarkPresence.approach)
                }
                .offset(x: x)

                if let panel, !borrowing {
                    panelView(panel, groups: groups, x: x, size: size)
                }
                if let pull, pull.moved, !pull.borrowing, let group = groups.first(where: { $0.id == pull.groupID }) {
                    pullHint(pull, group: group)
                        .frame(width: min(246, max(90, x - 48)), alignment: .trailing)
                        .offset(x: x - min(246, max(90, x - 48)) - 42, y: min(size.height - 62, group.y + 13))
                        .allowsHitTesting(false)
                }
                if let toast {
                    HStack(spacing: 12) {
                        Text(toast.isImportant ? "已标为重点" : "已取消重点")
                        Button("撤销") { session.undoImportance() }.buttonStyle(.link).help("撤销 (⌘Z)")
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(surface, in: Capsule())
                    .shadow(color: .black.opacity(0.14), radius: 5, y: 2)
                    .position(x: size.width / 2, y: max(30, size.height - 90))
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background {
                readerEvents(groups: groups)
            }
            .onChange(of: groups.map(\.id)) { _, _ in cancelInteraction() }
        }
        .onChange(of: session.regionArmed) { _, armed in if armed { cancelInteraction() } }
        .onChange(of: suspended) { _, paused in
            guard paused, pull == nil else { return }
            resetHover()
            if !pinned { closeList() }
        }
        .task(id: session.lastBookmarkSave?.until) {
            guard let save = session.lastBookmarkSave, save.until > .now else { savedID = nil; return }
            savedID = save.id
            do { try await Task.sleep(until: save.until, clock: .continuous) } catch { return }
            savedID = nil
        }
        .onChange(of: session.isVisitingRecall) { _, visiting in if visiting { cancelInteraction() } }
        .onChange(of: session.regionDraft != nil) { _, editing in if editing { cancelInteraction() } }
        .onChange(of: session.importanceChange) { _, change in toast = change }
        .task(id: toast?.id) {
            guard toast != nil else { return }
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            toast = nil
        }
        .onDisappear { cancelInteraction() }
    }

    private func readerEvents(groups: [BookmarkGroup]) -> ReviewKeys {
        var events = ReviewKeys(session: session, focused: false, selection: nil,
                                edgeKey: { handleKey($0, groups: groups) }, onResign: cancelInteraction)
        if panel != nil { events.onReaderPress = { closeList() } }
        return events
    }

    @ViewBuilder
    private func panelView(_ panel: Panel, groups: [BookmarkGroup], x: CGFloat, size: CGSize) -> some View {
        let group = groups.first { .group($0.id) == panel }
        let items = rows(for: panel, groups: groups)
        if group != nil || panel.filter != nil {
            let span = listSpan(items, group: group, filter: panel.filter, height: size.height)
            let width = min(316, max(110, x - 12), group != nil ? max(232, size.width * 0.44) : 316)
            bookmarkList(items, filter: panel.filter, source: group)
                .id(panel)
                .frame(width: width, height: span.upperBound - span.lowerBound)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .background {
                    RoundedRectangle(cornerRadius: 12).fill(surface)
                        .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
                }
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.10)))
                .transition(reduceMotion ? .identity : .offset(x: 6).combined(with: .opacity))
                .onHover { inside in
                    insideList = inside
                    if inside {
                        hoverTask?.cancel()
                        pendingSwitch = nil
                        hovered = nil
                    } else { scheduleClose() }
                }
                .offset(x: x - width - BookmarkPresence.panelGap, y: span.lowerBound)
        }
    }

    private func pageTitle(_ items: [HighlightItem]) -> String {
        guard let first = items.first, let last = items.last else { return "" }
        return first.pageIndex == last.pageIndex ? first.pageLabel : "第 \(first.pageIndex + 1)–\(last.endPageIndex + 1) 页"
    }

    private func tab(_ group: BookmarkGroup, selected: String?, display: BookmarkPresence, reach: CGFloat) -> some View {
        let target = group.target(activeID: selected)
        let active = target != nil && target?.id == selected
        let drag = pull?.groupID == group.id && pull?.moved == true && !borrowing ? pull : nil
        let count = group.items.filter(\.isImportant).count
        let marked = count > 0
        // Undoing one item must not erase the cue for a second important item.
        let important = drag?.ready == true ? (drag?.dx ?? 0) > 0 || count > 1 : marked
        let focused = pull?.groupID == group.id || (pull == nil && (panel == .group(group.id) ||
            (hovered == group.id && !insideList && (!pinned || !clipped))))
        let distance = reduceMotion || pull != nil ? nil : pointer.map { $0.y - group.anchorY }
        let fan = BookmarkFan(distance: distance, settled: !reduceMotion && (active || focused),
                              count: group.items.count, marked: important,
                              current: group.contains(page: session.currentPageIndex) || active)
        let label = focused && display.amount == 1 ? group.pageRange : nil
        let title = pageTitle(group.items)
        let saved = !suspended && savedID != nil && group.items.contains { $0.id == savedID }
        let quiet = clipped && !focused
        let visibility = quiet ? BookmarkPresence(.hidden, x: nil, engaged: false, reduced: true)
            : saved ? BookmarkPresence(.hidden, x: nil, engaged: true, reduced: reduceMotion) : display
        let hit = visibility.hitSize(paper: label != nil, width: reach,
                                     height: group.hitBand.upperBound - group.hitBand.lowerBound)

        return BookmarkLeaves(fan: fan, presence: visibility, label: label, width: reach, drag: drag)
        .allowsHitTesting(false)
        .overlay(alignment: .trailing) {
            RibbonInput(scroll: session.pdfView?.scrollViewForObservation) { phase, delta in
                handlePointer(phase, delta, group: group)
            }
                .frame(width: hit.width, height: hit.height)
                .offset(y: label == nil ? 0 : (group.hitBand.lowerBound + group.hitBand.upperBound) / 2 - group.anchorY)
                .allowsHitTesting(hit != .zero)
                .transaction { $0.animation = nil }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title)，\(group.items.count) 处标注，\(count) 处重点")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open(.group(group.id), fixed: true) }
        .accessibilityHint("按住或向左拉远预览，上下滑动切换，松开收回")
        .help("长按或向左拉远预览，松开收回。向左短拉标重点，向右推回取消重点")
    }

    private func preview(_ item: HighlightItem, from group: BookmarkGroup?,
                         trigger: DocumentSession.BookmarkContext.Trigger, filter: BookmarkFilter = .all) {
        let context = DocumentSession.BookmarkContext(
            trigger: trigger, anchorY: group?.anchorY ?? 20,
            members: group.map { Set($0.items.map(\.id)) }
        )
        session.reviewHighlight(item, filter: filter, bookmark: context)
    }

    private func beginBorrow(_ group: BookmarkGroup) {
        holdTask?.cancel()
        hoverTask?.cancel()
        let item = group.previewTarget(activeID: keyboardRow ?? activeID)
        closeList()
        toast = nil
        preview(item, from: group, trigger: .pull)
    }

    private func handlePointer(_ phase: RibbonInput.Phase, _ delta: CGSize, group: BookmarkGroup) {
        guard !session.regionArmed, session.regionDraft == nil else { cancelInteraction(); return }
        hoverTask?.cancel()
        if case .down = phase {
            resetHover()
            holdTask?.cancel()
            pull = BookmarkPull(groupID: group.id, target: nil, dx: 0)
            holdTask = Task { @MainActor in
                do { try await Task.sleep(for: .milliseconds(430)) } catch { return }
                guard pull?.groupID == group.id, pull?.moved == false else { return }
                pull?.trackY = 0
                beginBorrow(group)
            }
            return
        }
        guard var drag = pull, drag.groupID == group.id else { return }
        let action = drag.move(x: delta.width, y: delta.height)
        if action == .cancel { cancelInteraction(); return }
        if drag.moved { holdTask?.cancel() }
        if drag.moved && !drag.borrowing {
            if panel != nil { closeList() }
            drag.target = group.pullTarget(activeID: activeID, dx: drag.dx)
        }
        if case .up(let inside) = phase {
            holdTask?.cancel()
            pull = nil
            // A stationary press does not generate another mouseEntered on
            // release. Keep the tab available without restarting its dwell.
            if inside {
                pointer = CGPoint(x: 16, y: group.anchorY)
                hovered = group.id
            }
            if drag.borrowing {
                session.releaseBookmark(.pull)
            } else if drag.moved {
                guard abs(drag.dx) >= BookmarkPull.threshold else { return }
                if let item = drag.target {
                    if drag.ready { session.setImportant(!item.isImportant, groupID: item.id) }
                } else {
                    open(.group(group.id), fixed: true)
                }
            } else if !inside {
                return
            } else if pinned && panel == .group(group.id) {
                closeList()
            } else {
                open(.group(group.id), fixed: true)
            }
            return
        }
        pull = drag
        if action == .preview { beginBorrow(group) }
        if case .step(let delta) = action, session.annotationReview?.bookmark?.trigger == .pull {
            session.stepReview(by: delta)
        }
    }

    private func pullHint(_ drag: BookmarkPull, group: BookmarkGroup) -> some View {
        let text: String = {
            if abs(drag.dx) < BookmarkPull.threshold { return "松开取消" }
            if drag.dx < 0 {
                if drag.ready { return "松开取消重点" }
                return drag.target == nil ? "松开选择标注" : "松开取消"
            }
            if drag.ready { return "松开标重点 · 拉远预览" }
            return drag.target == nil ? "松开选择标注 · 拉远预览" : "继续拉出预览"
        }()
        return Text(pageTitle(group.items) + "　" + text)
            .lineLimit(1)
            .font(.callout)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(surface)
            .overlay(alignment: .bottomTrailing) {
                if drag.dx > 0 {
                    GeometryReader { proxy in
                        let progress = min(1, drag.dx / BookmarkPull.previewDistance)
                        accent.frame(width: proxy.size.width * progress, height: 2)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .frame(height: 2)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .shadow(color: .black.opacity(0.14), radius: 5)
    }

    private func listSpan(_ items: [HighlightItem], group: BookmarkGroup?, filter: BookmarkFilter?,
                          height: CGFloat) -> ClosedRange<CGFloat> {
        let bottom: CGFloat = group == nil ? 8 : 76
        let limit = group == nil ? height : min(448, height * 0.56)
        let h = max(48, min(height - bottom - 8, limit, panelHeight(items, filter: filter)))
        let top = max(8, min(height - h - bottom, (group?.anchorY ?? 40) - h / 2))
        return top...(top + h)
    }

    private func panelHeight(_ items: [HighlightItem], filter: BookmarkFilter?) -> CGFloat {
        let rows = items.reduce(CGFloat.zero) { $0 + ($1.isRegion ? 117 : 52) }
        return filter == nil ? 84 + rows : 86 + max(84, rows)
    }

    private func bookmarkList(_ items: [HighlightItem], filter: BookmarkFilter?, source: BookmarkGroup?) -> some View {
        let showPages = filter != nil || items.first?.pageIndex != items.last?.pageIndex
        let selected = keyboardRow ?? activeID
        return VStack(spacing: 0) {
            HStack {
                Text(source.map { "第 \($0.pageRange) 页" } ?? "本篇标注").fontWeight(.medium)
                Text("\(items.count) 处").foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button { closeList() } label: {
                    Image(systemName: "xmark").frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("收起")
            }
            .lineLimit(1)
            .padding(.horizontal, 12).frame(height: 42)
            if let filter {
                Picker("筛选标注", selection: Binding(get: { filter }, set: { open(.index($0), fixed: true) })) {
                    ForEach(BookmarkFilter.allCases, id: \.self) { option in
                        Text(option.rawValue).tag(option)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .padding(.horizontal, 12)
                .frame(height: 34, alignment: .top)
                .help("左右方向键切换分类")
            } else {
                Divider()
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(items) { item in
                            HStack(spacing: 6) {
                                Button {
                                    closeList()
                                    preview(item, from: source, trigger: .click, filter: filter ?? .all)
                                } label: {
                                    HStack(spacing: 8) {
                                        if showPages {
                                            Text("\(item.pageIndex + 1)").monospacedDigit()
                                                .font(.caption).frame(minWidth: 18, alignment: .trailing)
                                                .foregroundStyle(.secondary)
                                        }
                                        if item.isRegion {
                                            RegionThumbnail(session: session, item: item, height: 106, alignment: .center)
                                        } else {
                                            Text(item.cleanedText).lineLimit(2).multilineTextAlignment(.leading)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                    }
                                    .frame(height: item.isRegion ? 116 : 51)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help("预览上下文")
                                .contextMenu {
                                    if item.isTextMark {
                                        Button("移除标记", role: .destructive) {
                                            session.deleteAnnotation(groupId: item.id)
                                        }
                                    }
                                }
                                ImportanceButton(session: session, item: item)
                                    .opacity(item.isImportant || hoveredRow == item.id || selected == item.id ? 1 : 0)
                            }
                            .font(.callout)
                            .padding(.horizontal, 8)
                            .background(item.id == selected ? ink.opacity(0.12) :
                                        hoveredRow == item.id ? Color.primary.opacity(0.06) : .clear,
                                        in: RoundedRectangle(cornerRadius: 7))
                            .onHover { entered in
                                if entered { hoveredRow = item.id }
                                else if hoveredRow == item.id { hoveredRow = nil }
                            }
                            .id(item.id)
                        }
                    }
                    .padding(5)
                }
                .overlay {
                    if let filter, items.isEmpty {
                        Text("还没有\(filter.rawValue)标注").foregroundStyle(.secondary)
                    }
                }
                .onAppear {
                    if let selected, items.contains(where: { $0.id == selected }) {
                        proxy.scrollTo(selected, anchor: .center)
                    }
                }
                .onChange(of: keyboardRow) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
            if filter == nil {
                Divider()
                Text("按住空格借看")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(height: 30)
            }
        }
    }

    private func track(_ location: CGPoint?, groups: [BookmarkGroup], reach: CGFloat, height: CGFloat) {
        guard !suspended, pull == nil else { return }
        let candidate = location.flatMap { point in
            point.x >= 0 ? groups.first { $0.hitBand.contains(point.y) }?.id : nil
        }
        let returning = candidate.map { panel == .group($0) } ?? false
        let point = location.flatMap { p in
            BookmarkPresence.canWake(distance: reach - p.x, clipped: clipped, awake: pointer != nil,
                                     returningToPaper: returning) ? p : nil
        }
        pointer = point
        let id = point == nil ? nil : candidate
        if !pinned, !borrowing, !returning, let location, let origin = listOrigin,
           let group = groups.first(where: { panel == .group($0.id) }),
           BookmarkPresence.headsToList(from: origin, to: location,
               span: listSpan(group.items, group: group, filter: nil, height: height)) {
            // Keep the original paper through the gap, including a small reversal.
            // Jitter over a neighbour must not restart its dwell indefinitely.
            if let pendingSwitch, id == pendingSwitch.id,
               hypot(location.x - pendingSwitch.point.x, location.y - pendingSwitch.point.y) <= BookmarkPresence.tolerance {
                return
            }
            hoverTask?.cancel()
            pendingSwitch = nil
            hovered = insideList ? nil : group.id
            guard let id, !insideList else { return }
            pendingSwitch = (id, location)
            hoverTask = Task {
                do { try await Task.sleep(for: .milliseconds(240)) } catch { return }
                guard !insideList, pendingSwitch?.id == id, pull == nil else { return }
                pendingSwitch = nil
                settle(pointer, id: id, delay: BookmarkPresence.dwell - .milliseconds(240))
            }
            return
        }
        pendingSwitch = nil
        settle(point, id: id)
    }

    private func settle(_ point: CGPoint?, id: String?, delay: Duration = BookmarkPresence.dwell) {
        let changed = id != hovered
        hovered = id
        guard let point, let id else {
            restOrigin = nil
            // Preserve the approach origin until the list actually closes.
            if changed { scheduleClose() }
            return
        }
        guard !pinned, !borrowing else { return }
        if panel == .group(id) {
            hoverTask?.cancel()
            listOrigin = point
            return
        }
        if panel != nil { closeList() }
        // Count small movements from the original landing, not the previous event.
        if !changed, let origin = restOrigin,
           hypot(point.x - origin.x, point.y - origin.y) <= BookmarkPresence.tolerance { return }
        restOrigin = point
        hoverTask?.cancel()
        hoverTask = Task {
            do { try await Task.sleep(for: delay) } catch { return }
            guard hovered == id, !pinned, !borrowing, !suspended, !session.hasSelection, pull == nil else { return }
            open(.group(id), fixed: false)
        }
    }

    private func scheduleClose() {
        guard !pinned, !insideList, hovered == nil, !borrowing else { return }
        hoverTask?.cancel()
        hoverTask = Task {
            do { try await Task.sleep(for: .milliseconds(320)) } catch { return }
            guard !insideList, !pinned, hovered == nil, !borrowing else { return }
            closeList()
        }
    }

    private func open(_ value: Panel, fixed: Bool) {
        hoverTask?.cancel()
        pendingSwitch = nil
        listOrigin = fixed ? nil : pointer
        keyboardRow = nil
        hoveredRow = nil
        if let filter = value.filter {
            let items = filter.rows(in: session.highlights)
            let selected = activeID
            keyboardRow = items.first { $0.id == selected }?.id ?? items.first?.id
        }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { panel = value }
        pinned = fixed
        toast = nil
    }

    private func closeList() {
        hoverTask?.cancel()
        pendingSwitch = nil
        listOrigin = nil
        keyboardRow = nil
        hoveredRow = nil
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) { panel = nil }
        pinned = false
        insideList = false
    }

    private func resetHover() {
        hoverTask?.cancel()
        pendingSwitch = nil
        pointer = nil
        restOrigin = nil
        listOrigin = nil
        hovered = nil
    }

    private func cancelInteraction() {
        holdTask?.cancel()
        resetHover()
        session.releaseBookmark(.pull)
        session.releaseBookmark(.space)
        pull = nil
        closeList()
    }

    private func handleKey(_ event: NSEvent, groups: [BookmarkGroup]) -> Bool {
        if event.keyCode == 53, borrowing || pull != nil {
            cancelInteraction()
            return true
        }
        if pull != nil { return true }
        if borrowing {
            if event.keyCode == 125 || event.keyCode == 126 {
                session.stepReview(by: event.keyCode == 125 ? 1 : -1)
            }
            return !event.modifierFlags.contains(.command)
        }
        if event.modifierFlags.contains(.command) {
            guard event.charactersIgnoringModifiers == "z", toast != nil, pull == nil else { return false }
            if !event.isARepeat { session.undoImportance() }
            return true
        }
        if event.keyCode == 53, panel != nil {
            cancelInteraction()
            return true
        }
        if event.keyCode == 49, !event.isARepeat, !session.regionArmed {
            let group = groups.first { panel == .group($0.id) }
            if let group {
                let item = group.previewTarget(activeID: hoveredRow ?? keyboardRow ?? activeID)
                hoverTask?.cancel()
                preview(item, from: group, trigger: .space)
                return true
            }
            if let filter = panel?.filter, let row = hoveredRow ?? keyboardRow,
               let item = session.highlights.first(where: { $0.id == row }) {
                preview(item, from: nil, trigger: .space, filter: filter)
                return true
            }
        }
        if event.charactersIgnoringModifiers?.lowercased() == "b", !session.regionArmed,
           session.annotationReview != nil || session.hostWindow?.firstResponder === session.pdfView || pinned {
            if !event.isARepeat {
                if panel?.filter != nil { closeList() }
                else { open(.index(.all), fixed: true) }
            }
            return true
        }
        if let panel, pinned {
            if let filter = panel.filter, event.keyCode == 123 || event.keyCode == 124 {
                let options = BookmarkFilter.allCases
                let index = options.firstIndex(of: filter) ?? 0
                let next = index + (event.keyCode == 123 ? -1 : 1)
                if options.indices.contains(next) { open(.index(options[next]), fixed: true) }
                return true
            }
            let rows = rows(for: panel, groups: groups)
            let index = rows.firstIndex { $0.id == (keyboardRow ?? activeID) }
            guard !rows.isEmpty else { return [125, 126, 36].contains(event.keyCode) }
            switch event.keyCode {
            case 125, 126:
                let delta = event.keyCode == 125 ? 1 : -1
                let next = index.map { $0 + delta } ?? (delta > 0 ? 0 : rows.count - 1)
                keyboardRow = rows[min(rows.count - 1, max(0, next))].id
                return true
            case 36 where index != nil:
                if let index {
                    closeList()
                    let source = groups.first { panel == .group($0.id) }
                    preview(rows[index], from: source, trigger: .click, filter: panel.filter ?? .all)
                }
                return true
            default:
                if let index, event.charactersIgnoringModifiers?.lowercased() == "s" {
                    let item = rows[index]
                    if !event.isARepeat { session.setImportant(!item.isImportant, groupID: item.id) }
                    return true
                }
                return false
            }
        }
        guard panel == nil, event.charactersIgnoringModifiers?.lowercased() == "s",
              session.annotationReview != nil || session.hostWindow?.firstResponder === session.pdfView,
              let activeID, let item = session.highlights.first(where: { $0.id == activeID }) else { return false }
        if !event.isARepeat { session.setImportant(!item.isImportant, groupID: activeID) }
        return true
    }
}
