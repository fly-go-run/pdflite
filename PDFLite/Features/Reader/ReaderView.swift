import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// Detail-column content for a loaded document. Lives inside the persistent
/// `NavigationSplitView` owned by `ReaderWindowView`, so the window's toolbar /
/// sidebar configuration doesn't churn when toggling between empty and loaded states.
struct ReaderView: View {
    @Bindable var session: DocumentSession
    @State private var readerSettings = ReaderSettings.shared
    @State private var isDropTargeted = false

    var body: some View {
        HStack(spacing: 0) {
            ZStack(alignment: .top) {
                PDFKitRepresentable(session: session)
                    .overlay {
                        if let reading = session.figureReading {
                            FigureReadingOutline(session: session, reading: reading)
                        }
                    }
                    .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                        handleDrop(providers: providers)
                    }
                    .overlay {
                        if isDropTargeted {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(
                                    Color.accentColor,
                                    style: StrokeStyle(lineWidth: 2, dash: [6])
                                )
                                .padding(12)
                                .allowsHitTesting(false)
                        }
                    }

                if session.isOverviewGridActive {
                    PageGridOverlayView(session: session)
                        .transition(.opacity)
                }

                VStack(spacing: 8) {
                    if let notice = session.persistenceNotice {
                        noticeBanner(notice)
                    }
                    if session.isSearchVisible {
                        SearchBar(session: session)
                    }
                    if session.isLikelyScanned && !session.scannedHintDismissed {
                        scannedHintBanner
                    }
                }
                .padding(.top, 12)
            }
            .overlay(alignment: .bottom) {
                if session.canEnterPage || session.isOverviewGridActive {
                    PDFFloatingBar(session: session)
                        .id(session.document.map(ObjectIdentifier.init))
                }
            }
            .animation(.easeOut(duration: 0.14), value: session.isOverviewGridActive)
            .overlay { AnnotationReviewOverlay(session: session) }
            .overlay(alignment: .bottom) {
                if session.regionArmed || session.regionFeedback != nil {
                    RegionFeedback(session: session).padding(.bottom, 16)
                }
            }
            .overlay(alignment: .top) {
                if session.annotationReview != nil, let notice = session.persistenceNotice {
                    noticeBanner(notice).padding(.top, 48)
                }
            }
            // Bookmarks share the viewport without participating in PDFKit's fit-width layout.
            .overlay {
                if !session.highlights.isEmpty && !session.isOverviewGridActive {
                    BookmarkRail(session: session)
                        .id(session.documentId)
                }
            }

            if session.isTranslationInspectorVisible {
                InspectorResizeDivider(width: $readerSettings.inspectorWidth)
                TranslationInspector(session: session)
                    .frame(width: readerSettings.inspectorWidth)
                    .background {
                        NSColorBackground(color: .windowBackgroundColor)
                            .ignoresSafeArea(edges: .bottom)
                    }
            }
        }
        .overlay {
            if let reading = session.figureReading {
                FigureReadingPanel(session: session, reading: reading)
                    .id(ObjectIdentifier(reading))
            }
        }
    }

    /// Dropping PDFs onto an open document never replaces it — every file routes through
    /// DocumentOpener (focus if already open, otherwise a new window).
    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty else { return false }
        for provider in providers {
            provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                guard let data,
                      let url = URL(dataRepresentation: data, relativeTo: nil),
                      url.pathExtension.lowercased() == "pdf"
                else { return }
                DispatchQueue.main.async {
                    DocumentOpener.requestOpen(url: url)
                }
            }
        }
        return true
    }

    /// Notice banner with a ✕. Transient notices clear themselves (see `NoticeBoard`); the ✕ is
    /// for dismissing early, and the only way to hide a persistent notice.
    private func noticeBanner(_ notice: SessionNotice) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Label(notice.message, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            BannerCloseButton { session.notices.dismiss() }
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 12)
    }

    private var scannedHintBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
            Text("此 PDF 没有文本层，无法选词和搜索。按 ⇧R 可框选读图。")
                .font(.system(size: 12))
            BannerCloseButton { session.scannedHintDismissed = true }
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 3)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.orange.opacity(0.3)))
        .shadow(radius: 4, y: 2)
    }
}

/// The ✕ of a dismissible banner over the reader (notice banner, scanned-PDF hint). The glyph is
/// small but the click target is a 24pt square, and the button has a spoken label — one component
/// so the banners can't drift apart again.
private struct BannerCloseButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .medium))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help("关闭提示")
        .accessibilityLabel("关闭提示")
    }
}

/// The reference view covers just the visible capsule, not the larger approach area.
private struct BarBounds: NSViewRepresentable {
    let session: DocumentSession
    final class Surface: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    func makeNSView(context: Context) -> NSView { Surface() }
    func updateNSView(_ view: NSView, context: Context) { session.pdfView?.floatingBar = view }
}

/// The passive sensor stays in the PDF column. Only the last 18 pt reveal
/// controls, but the whole 64 pt strip lets the pointer travel back to them.
struct PDFFloatingBar: View {
    @Bindable var session: DocumentSession
    @State private var pageInputBuffer: String = ""
    @FocusState private var pageFieldFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.controlActiveState) private var activeState
    @State private var withdrawal: Task<Void, Never>?
    @State private var glance: Task<Void, Never>?

    private var expanded: Bool {
        session.isOverviewGridActive || voiceOver || pageFieldFocused ||
            session.pageEntryRequested || session.pageControlsVisible
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if !session.isOverviewGridActive && !voiceOver {
                ReaderPointerTracking(update: track)
                    .frame(maxWidth: 336).frame(height: 64)
            }
            if expanded {
                controls
                    .background { if !session.isOverviewGridActive { BarBounds(session: session) } }
                    .padding(.bottom, session.isOverviewGridActive ? 16 : 12)
                    .transition(reduced ? .opacity : .offset(y: 5).combined(with: .opacity))
            } else if glance != nil {
                Text("\(session.currentPageIndex + 1) / \(session.pageCount)")
                    .font(.system(size: 11, weight: .medium)).monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Color(nsColor: .controlBackgroundColor).opacity(0.94), in: Capsule())
                    .padding(.bottom, 12)
                    .allowsHitTesting(false).accessibilityHidden(true)
                    .transition(.opacity)
            }
        }
        .animation(reduced ? nil : .easeOut(duration: 0.16), value: expanded)
        .animation(reduced ? nil : .easeOut(duration: 0.12), value: glance != nil)
        .onChange(of: expanded) { _, shown in
            if shown { clearGlance() }
        }
        .onChange(of: session.currentPageIndex) { _, _ in
            guard !expanded, !session.hasSelection, NSEvent.pressedMouseButtons == 0 else { return }
            glance?.cancel()
            glance = Task {
                do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
                glance = nil
            }
        }
        .onChange(of: session.hasSelection) { _, selected in
            if selected { reset() }
        }
        .onChange(of: activeState) { _, state in
            if state == .inactive { reset() }
        }
        .onChange(of: session.isOverviewGridActive) { _, _ in reset() }
        .onDisappear { reset() }
    }

    private func track(_ point: CGPoint?) {
        guard let point else {
            guard session.pageControlsVisible, withdrawal == nil else { return }
            withdrawal = Task {
                do { try await Task.sleep(for: .milliseconds(230)) } catch { return }
                session.pageControlsVisible = false
                withdrawal = nil
            }
            return
        }
        if withdrawal != nil {
            withdrawal?.cancel()
            withdrawal = nil
        }
        guard !session.pageControlsVisible, !session.isViewportScrolling,
              point.y >= 64 - 18 || pageFieldFocused || session.pageEntryRequested else { return }
        session.pageControlsVisible = true
    }

    private func clearGlance() {
        glance?.cancel()
        glance = nil
    }

    private func reset() {
        clearGlance()
        withdrawal?.cancel()
        withdrawal = nil
        session.pageControlsVisible = false
        session.pageEntryRequested = false
        pageFieldFocused = false
    }

    private var controls: some View {
        HStack(spacing: 8) {
            if session.isOverviewGridActive {
                overviewBarContent
            } else {
                readingBarContent
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        // Avoid live `.ultraThinMaterial` backdrop blur directly over the scrolling PDFView:
        // a crisp translucent surface eliminates 120 Hz WindowServer Gaussian blur re-sampling.
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.94), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.14), radius: 4, y: 1)
    }

    @ViewBuilder
    private var overviewBarContent: some View {
        Image(systemName: "square.grid.3x3")
            .foregroundStyle(.secondary)
            .font(.system(size: 12))

        Text("第 \(session.currentPageIndex + 1) / \(session.pageCount) 页")
            .foregroundStyle(.secondary)
            .monospacedDigit()

        Divider().frame(height: 14)

        Button {
            session.stepOverviewColumns(by: 1)
        } label: {
            Image(systemName: "minus.magnifyingglass")
        }
        .buttonStyle(.borderless)
        .disabled(session.overviewColumnCount >= OverviewGridLayout.maxColumns)
        .help("更多列（继续缩小）")

        Text("\(session.overviewColumnCount) 栏")
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .frame(minWidth: 34, alignment: .center)

        Button {
            session.stepOverviewColumns(by: -1)
        } label: {
            Image(systemName: "plus.magnifyingglass")
        }
        .buttonStyle(.borderless)
        .help("更少列（放大返回阅读）")

        Divider().frame(height: 14)

        Button("返回阅读") {
            session.exitOverview(selectingPage: nil, restorePreOverviewScale: true)
        }
        .buttonStyle(.borderless)
        .help("退出多栏总览 (Esc)")
    }

    @ViewBuilder
    private var readingBarContent: some View {
        Button {
            session.previousPage()
        } label: {
            Image(systemName: "chevron.left")
        }
        .buttonStyle(.borderless)
        .disabled(!session.canGoPrevious)
        .help("上一页")

        pageInputField

        Text("/ \(session.pageCount)")
            .foregroundStyle(.secondary)
            .monospacedDigit()

        Button {
            session.nextPage()
        } label: {
            Image(systemName: "chevron.right")
        }
        .buttonStyle(.borderless)
        .disabled(!session.canGoNext)
        .help("下一页")

        Divider().frame(height: 14)

        Button {
            session.zoomOut()
        } label: {
            Image(systemName: "minus.magnifyingglass")
        }
        .buttonStyle(.borderless)
        .help("缩小")

        Text(zoomPercent)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .frame(minWidth: 44, alignment: .trailing)

        Button {
            session.zoomIn()
        } label: {
            Image(systemName: "plus.magnifyingglass")
        }
        .buttonStyle(.borderless)
        .help("放大")

        Button("适宽") {
            session.fitWidth()
        }
        .buttonStyle(.borderless)
        .help("适合宽度")
    }

    private var zoomPercent: String {
        "\(session.displayedZoomPercent)%"
    }

    private var pageInputField: some View {
        TextField("", text: $pageInputBuffer)
            .textFieldStyle(.plain)
            .frame(width: 32)
            .multilineTextAlignment(.center)
            .monospacedDigit()
            .focused($pageFieldFocused)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(Color.secondary.opacity(pageFieldFocused ? 0.15 : 0.07), in: RoundedRectangle(cornerRadius: 4))
            .accessibilityLabel("前往页码")
            .onSubmit { finishPageInput(commit: true) }
            .onExitCommand { finishPageInput(commit: false) }
            .onChange(of: session.pageEntryRequested, initial: true) { _, requested in
                if requested { pageFieldFocused = true }
            }
            .onChange(of: pageFieldFocused) { _, focused in
                if !focused {
                    session.pageEntryRequested = false
                    syncPageInput()
                }
            }
            .onAppear { syncPageInput() }
            .onChange(of: session.currentPageIndex) { _, _ in
                if !pageFieldFocused { syncPageInput() }
            }
    }

    private func syncPageInput() {
        pageInputBuffer = "\(session.currentPageIndex + 1)"
    }

    private func finishPageInput(commit: Bool) {
        if commit, let n = Int(pageInputBuffer.trimmingCharacters(in: .whitespaces)) {
            session.goToPage(max(1, min(session.pageCount, n)) - 1)
        }
        syncPageInput()
        session.pageControlsVisible = false
        session.pageEntryRequested = false
        // Transfer focus once. Writing false to FocusState as well would
        // enqueue a second makeFirstResponder(nil) after the transfer.
        DispatchQueue.main.async { [weak session] in
            guard let session, session.canEnterPage, !session.pageEntryRequested,
                  let pdf = session.pdfView else { return }
            pdf.window?.makeFirstResponder(pdf)
        }
    }
}

/// 1pt hairline separator with an invisible 7pt drag target to resize the right-side translation
/// inspector smoothly (`ReaderSettings.inspectorWidthRange`).
private struct InspectorResizeDivider: View {
    @Binding var width: Double
    @State private var dragStartWidth: Double?
    @State private var isHovering = false

    var body: some View {
        ZStack {
            Rectangle()
                .fill(isHovering || dragStartWidth != nil
                      ? Color.accentColor.opacity(0.45)
                      : Color(nsColor: .separatorColor))
                .frame(width: 1)
        }
        .frame(width: 7)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovering = hovering
            if hovering {
                NSCursor.resizeLeftRight.push()
            } else {
                NSCursor.pop()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    if dragStartWidth == nil {
                        dragStartWidth = width
                    }
                    let base = dragStartWidth ?? width
                    // Dragging left (negative translation.width) widens the right-side inspector.
                    let candidate = base - Double(value.translation.width)
                    let clamped = min(
                        max(candidate, ReaderSettings.inspectorWidthRange.lowerBound),
                        ReaderSettings.inspectorWidthRange.upperBound
                    )
                    if abs(clamped - width) >= 0.5 {
                        width = clamped
                    }
                }
                .onEnded { _ in
                    dragStartWidth = nil
                }
        )
    }
}
