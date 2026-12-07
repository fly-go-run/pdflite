import AppKit
import SwiftUI

/// Lightweight floating NSPanel that shows a hovered highlight's bound translation next to the
/// highlighted span. Mirrors `ReferencePreviewPanelController` and reports pointer enter/exit so
/// the reader can move the cursor onto the card to read, select, or copy a longer translation.
@MainActor
final class HighlightPreviewPanelController {
    private var panel: NSPanel?
    private var host: NSHostingController<HighlightPreviewView>?
    private weak var parentWindow: NSWindow?

    var onCopy: (() -> Void)?
    var onOpenInInspector: (() -> Void)?
    var onClose: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?

    func present(near screenRect: NSRect, item: HighlightItem, ownerWindow: NSWindow?) {
        let view = makeView(item: item)
        if panel == nil {
            buildPanel(initialView: view)
        } else {
            host?.rootView = view
        }

        guard let panel, let host else { return }
        attach(panel, to: ownerWindow)
        host.view.layoutSubtreeIfNeeded()
        let fitting = host.sizeThatFits(in: NSSize(width: 360, height: 240))
        let size = NSSize(
            width: min(max(fitting.width, 260), 380),
            height: min(max(fitting.height, 96), 240)
        )
        let origin = clampedOrigin(for: size, near: screenRect)
        panel.setFrame(NSRect(origin: origin, size: size), display: false)
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    func dismiss() {
        if let panel {
            parentWindow?.removeChildWindow(panel)
            parentWindow = nil
        }
        panel?.orderOut(nil)
    }

    var isVisible: Bool { panel?.isVisible ?? false }

    private func makeView(item: HighlightItem) -> HighlightPreviewView {
        HighlightPreviewView(
            item: item,
            onCopy: { [weak self] in self?.onCopy?() },
            onOpenInInspector: { [weak self] in self?.onOpenInInspector?() },
            onClose: { [weak self] in self?.onClose?() },
            onHoverChanged: { [weak self] inside in self?.onHoverChanged?(inside) }
        )
    }

    private func buildPanel(initialView: HighlightPreviewView) {
        let host = NSHostingController(rootView: initialView)

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 160),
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

    private func clampedOrigin(for panelSize: NSSize, near rect: NSRect) -> NSPoint {
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(rect) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screenFrame = screen?.visibleFrame else {
            return NSPoint(x: rect.midX - panelSize.width / 2, y: rect.minY - panelSize.height - 6)
        }
        let preferredX = rect.midX - panelSize.width / 2
        let preferredYBelow = rect.minY - panelSize.height - 6
        let yIfBelow = preferredYBelow >= screenFrame.minY ? preferredYBelow : rect.maxY + 6
        var origin = NSPoint(x: preferredX, y: yIfBelow)
        let minX = screenFrame.minX + 4
        let maxX = screenFrame.maxX - panelSize.width - 4
        let minY = screenFrame.minY + 4
        let maxY = screenFrame.maxY - panelSize.height - 4
        origin.x = min(max(origin.x, minX), maxX)
        origin.y = min(max(origin.y, minY), maxY)
        return origin
    }
}

struct HighlightPreviewView: View {
    let item: HighlightItem
    let onCopy: () -> Void
    let onOpenInInspector: () -> Void
    let onClose: () -> Void
    let onHoverChanged: (Bool) -> Void

    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "character.bubble")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text("高亮译文")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(item.pageLabel)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if let translation = item.translationText {
                ScrollView {
                    Text(translation)
                        .font(.system(size: 13))
                        .lineSpacing(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 150)
            }

            HStack(spacing: 6) {
                Button {
                    onCopy()
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        copied = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11))
                        Text(copied ? "已复制" : "复制译文")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button(action: onOpenInInspector) {
                    HStack(spacing: 4) {
                        Image(systemName: "sidebar.right")
                            .font(.system(size: 11))
                        Text("在面板中查看")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer()
            }
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.18)))
        .frame(minWidth: 260, idealWidth: 340, maxWidth: 380)
        .onHover { inside in
            onHoverChanged(inside)
        }
    }
}
