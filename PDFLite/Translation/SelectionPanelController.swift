import AppKit
import SwiftUI

/// Owns the lifecycle of the NSPanel that floats next to the user's selection. One controller
/// per ReaderWindow. The controller does not subscribe to anything itself — the SwiftUI layer
/// calls `present(near:)`, `update(...)`, and `dismiss()` in response to session state changes.
@MainActor
final class SelectionPanelController {
    private var panel: NSPanel?
    private var host: NSHostingController<SelectionFloatingView>?
    private weak var parentWindow: NSWindow?

    var onTranslate: (() -> Void)?
    var onHighlight: (() -> Void)?
    var onCopy: (() -> Void)?
    var onCancel: (() -> Void)?
    var onRetry: (() -> Void)?
    var onJumpToFigure: (() -> Void)?

    /// Whether the selection the card is next to is oversized. Set by `present` (the only call
    /// that follows a selection change) and reused by `update`, so a streamed token of an older
    /// translation can't flip an oversized selection's hint back into the action buttons.
    private var isSelectionTooLong = false

    /// Show or move the panel so it sits just above `screenRect` (the screen-space bounds of the
    /// current selection), its leading edge at `startX` (where the selection begins), kept inside
    /// `viewport` (the PDF view's screen frame). Translation state, if any, is rendered in the preview area;
    /// `figureReference` is non-nil when the selection looks like "Figure 3" / "Table 2" and
    /// adds a jump button to the action row. `selectionTooLong` swaps the action row for a
    /// one-line hint.
    func present(
        near screenRect: NSRect,
        translation: TranslationOutput?,
        figureReference: FigureReference?,
        inspectorOpen: Bool,
        selectionTooLong: Bool = false,
        startX: CGFloat? = nil,
        viewport: NSRect? = nil,
        ownerWindow: NSWindow?
    ) {
        isSelectionTooLong = selectionTooLong
        let view = makeView(
            translation: translation,
            figureReference: figureReference,
            inspectorOpen: inspectorOpen
        )
        if panel == nil {
            buildPanel(initialView: view)
        } else {
            host?.rootView = view
        }

        guard let panel else { return }
        attach(panel, to: ownerWindow)
        let size = panelSize(
            translation: translation,
            figureReference: figureReference,
            inspectorOpen: inspectorOpen,
            selectionTooLong: selectionTooLong
        )
        let origin = clampedOrigin(for: size, near: screenRect, startX: startX, viewport: viewport)
        panel.setFrame(NSRect(origin: origin, size: size), display: false)
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    func update(
        translation: TranslationOutput?,
        figureReference: FigureReference?,
        inspectorOpen: Bool
    ) {
        guard panel?.isVisible == true else { return }
        host?.rootView = makeView(
            translation: translation,
            figureReference: figureReference,
            inspectorOpen: inspectorOpen
        )
    }

    func dismiss() {
        if let panel {
            parentWindow?.removeChildWindow(panel)
            parentWindow = nil
        }
        panel?.orderOut(nil)
    }

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    // MARK: - Build

    private func makeView(
        translation: TranslationOutput?,
        figureReference: FigureReference?,
        inspectorOpen: Bool
    ) -> SelectionFloatingView {
        SelectionFloatingView(
            translation: translation,
            figureReference: figureReference,
            inspectorOpen: inspectorOpen,
            isSelectionTooLong: isSelectionTooLong,
            onTranslate: { [weak self] in self?.onTranslate?() },
            onHighlight: { [weak self] in self?.onHighlight?() },
            onCopy: { [weak self] in self?.onCopy?() },
            onCancel: { [weak self] in self?.onCancel?() },
            onRetry: { [weak self] in self?.onRetry?() },
            // Static entry point, so no per-window wiring: Settings is app-wide.
            onOpenSettings: { SettingsWindow.open(tab: .translation) },
            onJumpToFigure: { [weak self] in self?.onJumpToFigure?() }
        )
    }

    private func buildPanel(initialView: SelectionFloatingView) {
        let host = NSHostingController(rootView: initialView)

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 44),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.contentViewController = host
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true

        self.host = host
        self.panel = panel
    }

    private func attach(_ panel: NSPanel, to ownerWindow: NSWindow?) {
        guard parentWindow !== ownerWindow else { return }
        parentWindow?.removeChildWindow(panel)
        parentWindow = nil

        guard let ownerWindow else { return }
        ownerWindow.addChildWindow(panel, ordered: .above)
        parentWindow = ownerWindow
    }

    private func panelSize(
        translation: TranslationOutput?,
        figureReference: FigureReference?,
        inspectorOpen: Bool,
        selectionTooLong: Bool
    ) -> NSSize {
        // A single hint line: same footprint as the plain action row.
        if selectionTooLong {
            return NSSize(width: inspectorOpen ? 180 : 300, height: 44)
        }

        // Inspector-open compact mode: icon-only buttons, no preview row. Stay narrow so the
        // panel doesn't shadow the user's reading area.
        if inspectorOpen {
            let width: CGFloat = figureReference != nil ? 240 : 180
            return NSSize(width: width, height: 44)
        }

        let hasPreview = translation.map { output in
            output.errorMessage != nil
                || output.isStreaming
        } ?? false

        let width: CGFloat
        if figureReference != nil {
            width = 350
        } else if translation?.isStreaming == true {
            width = 330
        } else {
            width = 300
        }

        // A missing-key error is one line plus the settings button, so it needs no more room than
        // the streaming preview; other errors may wrap to three lines.
        if translation?.errorMessage != nil, translation?.errorKind != .needsConfiguration {
            return NSSize(width: width, height: 100)
        }
        return NSSize(width: width, height: hasPreview ? 72 : 44)
    }

    /// Place the panel above the selection, leading edge at where the selection starts: the text
    /// below a selection is what the reader reads next, the text above has already been read.
    /// Flip below the selection only when there's no room above, then clamp inside the PDF view
    /// (so the card never covers the toolbar) and the screen the rect belongs to.
    private func clampedOrigin(
        for panelSize: NSSize,
        near rect: NSRect,
        startX: CGFloat?,
        viewport: NSRect?
    ) -> NSPoint {
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(rect) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        var bounds = screen?.visibleFrame ?? .infinite
        if let viewport, bounds.intersects(viewport) {
            bounds = bounds.intersection(viewport)
        }
        return Self.panelOrigin(size: panelSize, selection: rect, startX: startX, bounds: bounds)
    }

    /// Pure placement math (screen coordinates, y up), split out for tests.
    nonisolated static func panelOrigin(
        size panelSize: NSSize,
        selection rect: NSRect,
        startX: CGFloat?,
        bounds: NSRect
    ) -> NSPoint {
        let gap: CGFloat = 6
        let margin: CGFloat = 4
        let yAbove = rect.maxY + gap
        let yBelow = rect.minY - panelSize.height - gap
        let fitsAbove = yAbove + panelSize.height <= bounds.maxY - margin
        var origin = NSPoint(x: startX ?? rect.minX, y: fitsAbove ? yAbove : yBelow)

        guard !bounds.isInfinite else { return origin }
        origin.x = min(max(origin.x, bounds.minX + margin), bounds.maxX - panelSize.width - margin)
        origin.y = min(max(origin.y, bounds.minY + margin), bounds.maxY - panelSize.height - margin)
        return origin
    }
}
