import AppKit
import PDFKit
import SwiftUI

/// Lightweight non-observable hover tracker so moving the pointer across overview cards never
/// invalidates `PageGridOverlayView.body` or sibling cards.
@MainActor
private final class OverviewHoverTracker {
    var pageIndex: Int?
}

/// High-performance multi-column overview grid shown when the user zooms out past the single/two-up
/// threshold or explicitly selects "多栏总览". Clicking any page immediately opens it in the reader
/// at the user's comfortable reading zoom; pinching or ⌘+scrolling back in transitions smoothly
/// onto the hovered page.
struct PageGridOverlayView: View {
    @Bindable var session: DocumentSession
    @State private var hoverTracker = OverviewHoverTracker()
    @State private var viewportWidth: CGFloat = 1200

    private var columns: [GridItem] {
        Array(
            repeating: GridItem(.flexible(), spacing: OverviewGridLayout.columnSpacing, alignment: .top),
            count: max(OverviewGridLayout.minColumns, session.overviewColumnCount)
        )
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(320, geo.size.width)
            let cardWidth = OverviewGridLayout.cardWidth(
                forColumns: session.overviewColumnCount,
                viewportWidth: width
            )
            let backingScale = session.pdfView?.window?.backingScaleFactor
                ?? NSScreen.main?.backingScaleFactor
                ?? 2.0
            let renderPixelWidth = OverviewGridLayout.quantizedRenderPixelWidth(
                cardPointWidth: cardWidth,
                backingScale: backingScale
            )
            let highlightedPages = session.highlightedPageIndexSet
            let searchMatchPages = session.searchMatchCountsByPage

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: columns, spacing: OverviewGridLayout.verticalSpacing) {
                        ForEach(0..<session.pageCount, id: \.self) { index in
                            PageGridCard(
                                appearance: session.pageAppearance,
                                pageIndex: index,
                                aspectRatio: session.pageAspectRatio(at: index),
                                renderPixelWidth: renderPixelWidth,
                                renderer: session.pageGridRenderer,
                                isCurrentPage: index == session.currentPageIndex,
                                hasHighlight: highlightedPages.contains(index),
                                searchMatchCount: searchMatchPages[index] ?? 0,
                                onSelect: {
                                    session.exitOverview(selectingPage: index, restorePreOverviewScale: true)
                                },
                                onHoverChanged: { hovering in
                                    if hovering {
                                        hoverTracker.pageIndex = index
                                    } else if hoverTracker.pageIndex == index {
                                        hoverTracker.pageIndex = nil
                                    }
                                }
                            )
                            .id(index)
                        }
                    }
                    .padding(.horizontal, OverviewGridLayout.horizontalPadding)
                    .padding(.top, 20)
                    .padding(.bottom, 76) // clear PDFFloatingBar
                }
                .background(Color(nsColor: .windowBackgroundColor))
                .onAppear {
                    viewportWidth = width
                    session.updateOverviewViewportWidth(width)
                    proxy.scrollTo(session.currentPageIndex, anchor: .center)
                }
                .onChange(of: width) { _, newWidth in
                    viewportWidth = newWidth
                    session.updateOverviewViewportWidth(newWidth)
                }
            }
            .background {
                if session.annotationReview == nil {
                    OverviewGestureMonitor(
                        hostWindow: session.hostWindow ?? session.pdfView?.window,
                        onMagnify: { magnification in
                            session.adjustOverviewZoom(
                                magnification: magnification,
                                hoveredPageIndex: hoverTracker.pageIndex,
                                viewportWidth: viewportWidth
                            )
                        },
                        onCommandScroll: { delta in
                            session.adjustOverviewZoom(
                                commandScrollDelta: delta,
                                hoveredPageIndex: hoverTracker.pageIndex,
                                viewportWidth: viewportWidth
                            )
                        },
                        onEscape: {
                            session.exitOverview(selectingPage: nil, restorePreOverviewScale: true)
                        }
                    )
                }
            }
        }
    }
}

/// Reuse the original bitmap for every theme. Only the image layer is filtered, never
/// the selection border, page number or annotation badges.
private struct ThemedPageImage: NSViewRepresentable {
    let image: NSImage
    let appearance: PageAppearance

    func makeCoordinator() -> PageColorFilter { PageColorFilter() }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSImageView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        return view
    }

    func updateNSView(_ view: NSImageView, context: Context) {
        if view.image !== image { view.image = image }
        context.coordinator.update(appearance, on: view)
    }
}

private struct PageGridCard: View {
    let appearance: PageAppearance
    let pageIndex: Int
    let aspectRatio: CGFloat
    let renderPixelWidth: Int
    let renderer: PageGridRenderer
    let isCurrentPage: Bool
    let hasHighlight: Bool
    let searchMatchCount: Int
    let onSelect: () -> Void
    let onHoverChanged: (Bool) -> Void

    @State private var image: NSImage?
    @State private var isHovered = false

    private var taskKey: String {
        "\(pageIndex)-\(renderPixelWidth)"
    }

    var body: some View {
        Button(action: onSelect) {
            VStack(spacing: 6) {
                Color(nsColor: appearance.theme.paper)
                .overlay(Color.black.opacity(Double(appearance.dim) / 100))
                .overlay {
                    if let displayed = image ?? renderer.cachedImage(pageIndex: pageIndex, pixelWidth: renderPixelWidth) {
                        if appearance.theme == .original {
                            Image(nsImage: displayed)
                                .resizable()
                                .interpolation(.medium)
                                .aspectRatio(contentMode: .fit)
                        } else {
                            ThemedPageImage(image: displayed, appearance: appearance)
                                .allowsHitTesting(false)
                        }
                    }
                }
                .aspectRatio(aspectRatio, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                            borderColor,
                            lineWidth: isCurrentPage ? 2.5 : (isHovered ? 1.5 : 0.5)
                        )
                )
                .overlay(alignment: .topTrailing) {
                    badges
                }
                .shadow(color: Color.black.opacity(0.10), radius: 2, y: 1)

                Text("\(pageIndex + 1)")
                    .font(.system(size: 11, weight: isCurrentPage ? .semibold : .regular))
                    .foregroundStyle(isCurrentPage ? Color.accentColor : Color.secondary)
                    .monospacedDigit()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
            onHoverChanged(hovering)
        }
        .accessibilityLabel("第 \(pageIndex + 1) 页")
        .task(id: taskKey) {
            if let hit = renderer.cachedImage(pageIndex: pageIndex, pixelWidth: renderPixelWidth) {
                image = hit
                return
            }
            let rendered = await renderer.image(forPage: pageIndex, pixelWidth: renderPixelWidth)
            guard !Task.isCancelled else { return }
            image = rendered
        }
    }

    private var borderColor: Color {
        if isCurrentPage { return Color.accentColor }
        if isHovered { return Color.accentColor.opacity(0.6) }
        return Color.primary.opacity(0.12)
    }

    @ViewBuilder
    private var badges: some View {
        if hasHighlight || searchMatchCount > 0 {
            HStack(spacing: 4) {
                if searchMatchCount > 0 {
                    Text("\(searchMatchCount)")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.orange, in: Capsule())
                }
                if hasHighlight {
                    Circle()
                        .fill(Color.yellow)
                        .frame(width: 8, height: 8)
                        .overlay(Circle().strokeBorder(Color.black.opacity(0.2), lineWidth: 0.5))
                }
            }
            .padding(6)
        }
    }
}

/// Captures trackpad pinch (`magnify`), mouse `⌘ + scrollWheel`, and `Esc` while the overview grid
/// is active so zooming in/out smoothly adjusts column count and transitions back into `PDFView`.
private struct OverviewGestureMonitor: NSViewRepresentable {
    weak var hostWindow: NSWindow?
    let onMagnify: (CGFloat) -> Void
    let onCommandScroll: (CGFloat) -> Void
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.install(
            hostWindow: hostWindow,
            onMagnify: onMagnify,
            onCommandScroll: onCommandScroll,
            onEscape: onEscape
        )
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.update(
            hostWindow: hostWindow ?? nsView.window,
            onMagnify: onMagnify,
            onCommandScroll: onCommandScroll,
            onEscape: onEscape
        )
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.remove()
    }

    @MainActor
    final class Coordinator {
        private nonisolated(unsafe) var monitor: Any?
        private weak var hostWindow: NSWindow?
        private var onMagnify: ((CGFloat) -> Void)?
        private var onCommandScroll: ((CGFloat) -> Void)?
        private var onEscape: (() -> Void)?

        func install(
            hostWindow: NSWindow?,
            onMagnify: @escaping (CGFloat) -> Void,
            onCommandScroll: @escaping (CGFloat) -> Void,
            onEscape: @escaping () -> Void
        ) {
            update(hostWindow: hostWindow, onMagnify: onMagnify, onCommandScroll: onCommandScroll, onEscape: onEscape)
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.magnify, .scrollWheel, .keyDown]) { [weak self] event in
                self?.handle(event) ?? event
            }
        }

        func update(
            hostWindow: NSWindow?,
            onMagnify: @escaping (CGFloat) -> Void,
            onCommandScroll: @escaping (CGFloat) -> Void,
            onEscape: @escaping () -> Void
        ) {
            self.hostWindow = hostWindow
            self.onMagnify = onMagnify
            self.onCommandScroll = onCommandScroll
            self.onEscape = onEscape
        }

        func remove() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        deinit {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            if let hostWindow, event.window !== hostWindow {
                return event
            }
            switch event.type {
            case .magnify:
                let mag = event.magnification
                if mag != 0 {
                    onMagnify?(mag)
                }
                return nil
            case .scrollWheel:
                guard event.modifierFlags.contains(.command) else { return event }
                let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY * 6
                if delta != 0 {
                    onCommandScroll?(delta)
                }
                return nil
            case .keyDown:
                // Esc exits overview (unless the user is typing inside a text field, e.g. SearchBar).
                if event.keyCode == 53, !(event.window?.firstResponder is NSTextView) {
                    onEscape?()
                    return nil
                }
                return event
            default:
                return event
            }
        }
    }
}
