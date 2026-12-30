import AppKit
import SwiftUI

/// Floating NSPanel that displays a crisp cropped preview of a referenced `Figure N` / `Table N`.
/// Supports dragging anywhere on screen, corner resizing, toggling between cropped and full-page
/// views, and pinning so the reader can keep a diagram or table visible while scrolling through
/// surrounding sections.
@MainActor
final class FigurePreviewPanelController {
    private var panel: NSPanel?
    private var host: NSHostingController<FigurePreviewView>?
    private weak var parentWindow: NSWindow?
    private var presentedId: UUID?

    var onJump: (() -> Void)?
    var onCollect: (() -> Void)?
    var onInspect: (() -> Void)?
    var onTogglePin: (() -> Void)?
    var onToggleFullPage: (() -> Void)?
    var onClose: (() -> Void)?

    func present(_ state: FigurePreviewState, ownerWindow: NSWindow?) {
        let view = makeView(state: state)
        if panel == nil {
            buildPanel(initialView: view)
        } else if let host {
            host.rootView = view
        } else {
            let newHost = NSHostingController(rootView: view)
            panel?.contentViewController = newHost
            self.host = newHost
        }

        guard let panel else { return }
        attach(panel, to: ownerWindow)

        // Only reposition/resize when presenting a brand-new figure preview (so pinning,
        // dragging, or resizing by the user is preserved when toggling pin / full-page mode).
        if presentedId != state.id || !panel.isVisible {
            presentedId = state.id
            let image = (state.showsFullPage ? state.content.fullPageImage : nil) ?? state.content.cropImage
            let size = preferredPanelSize(for: image.size)
            let origin = clampedOrigin(for: size, near: state.anchor)
            panel.setFrame(NSRect(origin: origin, size: size), display: false)
        }

        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    func dismiss() {
        presentedId = nil
        if let panel {
            parentWindow?.removeChildWindow(panel)
            parentWindow = nil
            panel.orderOut(nil)
            // Drop the hosted SwiftUI view tree so the high-DPI figure bitmaps are released
            // immediately instead of staying retained for the lifetime of the tab.
            panel.contentViewController = nil
        }
        host = nil
    }

    var isVisible: Bool { panel?.isVisible ?? false }

    private func makeView(state: FigurePreviewState) -> FigurePreviewView {
        FigurePreviewView(
            state: state,
            onJump: { [weak self] in self?.onJump?() },
            onCollect: { [weak self] in self?.onCollect?() },
            onInspect: { [weak self] in self?.onInspect?() },
            onTogglePin: { [weak self] in self?.onTogglePin?() },
            onToggleFullPage: { [weak self] in self?.onToggleFullPage?() },
            onClose: { [weak self] in self?.onClose?() }
        )
    }

    private func buildPanel(initialView: FigurePreviewView) {
        let host = NSHostingController(rootView: initialView)

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 340),
            styleMask: [.nonactivatingPanel, .borderless, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.contentViewController = host
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.minSize = NSSize(width: 280, height: 200)
        panel.maxSize = NSSize(width: 960, height: 860)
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

    /// Size the floating preview proportionally to the cropped region so figures/tables open
    /// large enough to read comfortably without covering the entire screen.
    private func preferredPanelSize(for imageSize: NSSize) -> NSSize {
        let headerHeight: CGFloat = 38
        let padding: CGFloat = 16
        let maxContentWidth: CGFloat = 540
        let maxContentHeight: CGFloat = 420
        let minWidth: CGFloat = 320
        let minHeight: CGFloat = 210

        guard imageSize.width > 1, imageSize.height > 1 else {
            return NSSize(width: 480, height: 340)
        }
        let scale = min(maxContentWidth / imageSize.width, maxContentHeight / imageSize.height, 1.15)
        let contentW = imageSize.width * scale
        let contentH = imageSize.height * scale
        return NSSize(
            width: min(max(contentW + padding, minWidth), maxContentWidth + padding),
            height: min(max(contentH + headerHeight + padding, minHeight), maxContentHeight + headerHeight + padding)
        )
    }

    private func clampedOrigin(for panelSize: NSSize, near rect: NSRect) -> NSPoint {
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(rect) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screenFrame = screen?.visibleFrame else {
            return NSPoint(x: rect.midX - panelSize.width / 2, y: rect.minY - panelSize.height - 10)
        }
        let preferredX = rect.midX - panelSize.width / 2
        let preferredYBelow = rect.minY - panelSize.height - 10
        let preferredYAbove = rect.maxY + 10
        let y: CGFloat
        if preferredYBelow >= screenFrame.minY + 8 {
            y = preferredYBelow
        } else if preferredYAbove + panelSize.height <= screenFrame.maxY - 8 {
            y = preferredYAbove
        } else {
            // Place beside the clicked link when neither above nor below fits comfortably.
            y = screenFrame.midY - panelSize.height / 2
        }
        var origin = NSPoint(x: preferredX, y: y)
        let minX = screenFrame.minX + 8
        let maxX = screenFrame.maxX - panelSize.width - 8
        let minY = screenFrame.minY + 8
        let maxY = screenFrame.maxY - panelSize.height - 8
        origin.x = min(max(origin.x, minX), maxX)
        origin.y = min(max(origin.y, minY), maxY)
        return origin
    }
}

struct FigurePreviewView: View {
    let state: FigurePreviewState
    let onJump: () -> Void
    let onCollect: () -> Void
    let onInspect: () -> Void
    let onTogglePin: () -> Void
    let onToggleFullPage: () -> Void
    let onClose: () -> Void

    private var activeImage: NSImage {
        if state.showsFullPage, let full = state.content.fullPageImage {
            return full
        }
        return state.content.cropImage
    }

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                header(compact: false)
                header(compact: true)
            }
            Divider().opacity(0.6)
            imageArea
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    state.isPinned ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.14),
                    lineWidth: state.isPinned ? 1 : 0.5
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func header(compact: Bool) -> some View {
        HStack(spacing: 6) {
            Text(state.content.reference.canonicalLabel)
                .font(.system(size: 12, weight: .semibold))
            if !compact {
                Text("第 \(state.content.pageIndex + 1) 页")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            Spacer(minLength: 8)

            Button(action: onInspect) {
                Image(systemName: "text.viewfinder").frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help("读图（仅图表局部）")
            .accessibilityLabel("读图")
            .disabled(state.showsFullPage)

            Button(action: onCollect) {
                Image(systemName: "bookmark").frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help("收藏图表局部")
            .accessibilityLabel("收藏图表局部")
            .disabled(state.showsFullPage)

            headerButton(
                compact: compact,
                systemName: state.showsFullPage ? "rectangle.compress.vertical" : "doc",
                title: state.showsFullPage ? "局部" : "整页",
                helpText: state.showsFullPage ? "切换回图表裁切视图" : "展开查看目标整页",
                isActive: state.showsFullPage,
                action: onToggleFullPage
            )

            headerButton(
                compact: compact,
                systemName: state.isPinned ? "pin.fill" : "pin",
                title: state.isPinned ? "已固定" : "固定",
                helpText: state.isPinned ? "取消固定（滚动或点击正文后自动关闭）" : "固定在屏幕上，滚动阅读时保持对照（可拖动）",
                isActive: state.isPinned,
                action: onTogglePin
            )

            headerButton(
                compact: compact,
                systemName: "arrow.right.circle",
                title: "跳转",
                helpText: "跳转到 \(state.content.reference.canonicalLabel)（⌘[ 可返回）",
                isActive: false,
                action: onJump
            )

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("关闭预览")
            .accessibilityLabel("关闭预览")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private var imageArea: some View {
        ZStack {
            Color.white
            Image(nsImage: activeImage)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .padding(6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func headerButton(
        compact: Bool,
        systemName: String,
        title: String,
        helpText: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: systemName)
                    .font(.system(size: 11))
                if !compact {
                    Text(title).font(.system(size: 11, weight: .medium))
                }
            }
            .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                isActive ? Color.accentColor.opacity(0.12) : Color.clear,
                in: RoundedRectangle(cornerRadius: 4)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel(title)
    }
}
