import AppKit
import SwiftUI

struct SelectionPanelAnchor {
    let bounds: NSRect
    let firstLineMidX: CGFloat
    let lastLineMidX: CGFloat
}

/// A nonactivating panel per reader window. Keep the PDF view as first responder.
@MainActor
final class SelectionPanelController {
    private var panel: NSPanel?
    private var host: NSHostingController<SelectionFloatingView>?
    private weak var parentWindow: NSWindow?

    var onTranslate: (() -> Void)?
    var onMark: (() -> Void)?
    var onHighlight: (() -> Void)?
    var onCopy: (() -> Void)?
    var onCancel: (() -> Void)?
    var onRetry: (() -> Void)?
    var onJumpToFigure: (() -> Void)?

    /// Whether the selection the card is next to is oversized. Set by `present` (the only call
    /// that follows a selection change) and reused by `update`, so a streamed token of an older
    /// translation can't flip an oversized selection's hint back into the action buttons.
    private var isSelectionTooLong = false

    private var pendingDismissal: Task<Void, Never>?

    func present(
        near anchor: SelectionPanelAnchor,
        translation: TranslationOutput?,
        figureReference: FigureReference?,
        inspectorOpen: Bool,
        selectionTooLong: Bool = false,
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

        guard let panel, let host else { return }
        let entering = !isVisible
        pendingDismissal?.cancel()
        pendingDismissal = nil
        panel.ignoresMouseEvents = false
        // Measure the actual labels, including optional figure and translation actions.
        // An oversized transparent window would swallow clicks on the surrounding PDF.
        let fitting = host.sizeThatFits(in: NSSize(width: 400, height: 150))
        let size = NSSize(width: ceil(fitting.width), height: ceil(fitting.height))
        let origin = clampedOrigin(for: size, near: anchor, viewport: viewport)
        panel.setFrame(NSRect(origin: origin, size: size), display: false)
        if entering {
            animateAppearance(above: origin.y >= anchor.bounds.maxY)
        }
        attach(panel, to: ownerWindow)
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    func update(
        translation: TranslationOutput?,
        figureReference: FigureReference?,
        inspectorOpen: Bool
    ) {
        guard isVisible else { return }
        host?.rootView = makeView(
            translation: translation,
            figureReference: figureReference,
            inspectorOpen: inspectorOpen
        )
    }

    func dismiss(animated: Bool = true) {
        guard let panel else { return }
        if animated, panel.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           let layer = host?.view.layer {
            guard pendingDismissal == nil else { return }
            panel.ignoresMouseEvents = true
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = layer.presentation()?.opacity ?? 1
            fade.toValue = 0
            fade.duration = 0.09
            fade.fillMode = .forwards
            fade.isRemovedOnCompletion = false
            layer.add(fade, forKey: "selectionFade")
            pendingDismissal = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
                self?.dismiss(animated: false)
            }
            return
        }

        pendingDismissal?.cancel()
        pendingDismissal = nil
        parentWindow?.removeChildWindow(panel)
        parentWindow = nil
        panel.orderOut(nil)
    }

    var isVisible: Bool {
        pendingDismissal == nil && panel?.isVisible == true
    }

    // Animate the surface only. Its screen anchor stays fixed through layout and streaming.
    private func animateAppearance(above: Bool) {
        guard let view = host?.view, let layer = view.layer else { return }
        layer.removeAnimation(forKey: "selectionFade")
        layer.removeAnimation(forKey: "selectionLift")
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        let lift = CABasicAnimation(keyPath: "transform.translation.y")
        lift.fromValue = above == view.isFlipped ? 3 : -3
        lift.toValue = 0
        for animation in [fade, lift] {
            animation.duration = 0.145
            animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.72, 0.3, 1)
        }
        layer.add(fade, forKey: "selectionFade")
        layer.add(lift, forKey: "selectionLift")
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
            onMark: { [weak self] in self?.onMark?() },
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
        host.sizingOptions = []
        host.view.wantsLayer = true

        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.contentViewController = host
        panel.animationBehavior = .none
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

    /// Keep the menu inside the PDF viewport, away from the window toolbar.
    private func clampedOrigin(
        for panelSize: NSSize,
        near anchor: SelectionPanelAnchor,
        viewport: NSRect?
    ) -> NSPoint {
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchor.bounds) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        var bounds = screen?.visibleFrame ?? .infinite
        if let viewport, bounds.intersects(viewport) {
            bounds = bounds.intersection(viewport)
        }
        return Self.panelOrigin(size: panelSize, anchor: anchor, bounds: bounds)
    }

    /// Pure placement math (screen coordinates, y up), split out for tests.
    nonisolated static func panelOrigin(
        size panelSize: NSSize,
        anchor: SelectionPanelAnchor,
        bounds: NSRect
    ) -> NSPoint {
        let rect = anchor.bounds
        let gap: CGFloat = 7
        let margin: CGFloat = 4
        let yAbove = rect.maxY + gap
        let yBelow = rect.minY - panelSize.height - gap
        let above = bounds.maxY - margin - yAbove
        let below = rect.minY - gap - bounds.minY - margin
        let useBelow = above < panelSize.height && below > above
        let center = useBelow ? anchor.lastLineMidX : anchor.firstLineMidX
        var origin = NSPoint(x: (center - panelSize.width / 2).rounded(), y: useBelow ? yBelow : yAbove)

        guard !bounds.isInfinite else { return origin }
        origin.x = max(bounds.minX + margin, min(origin.x, bounds.maxX - panelSize.width - margin))
        origin.y = min(max(origin.y, bounds.minY + margin), bounds.maxY - panelSize.height - margin)
        return origin
    }
}
