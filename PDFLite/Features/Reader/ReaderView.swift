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
                PDFFloatingBar(session: session)
                    .padding(.bottom, 16)
            }
            .animation(.easeOut(duration: 0.14), value: session.isOverviewGridActive)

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
            Text("此 PDF 没有文本层（可能是扫描版），无法选词、翻译和搜索")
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

/// Floating capsule at the bottom of the PDF area that hosts page navigation and zoom.
/// Lives here (not in the window toolbar) so the controls visually anchor to the document
/// column and don't shift onto the inspector when it opens.
struct PDFFloatingBar: View {
    @Bindable var session: DocumentSession
    @State private var pageInputBuffer: String = ""
    @FocusState private var pageFieldFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            if session.isOverviewGridActive {
                overviewBarContent
            } else {
                readingBarContent
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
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
            .background(Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
            .onSubmit {
                commitPageInput()
            }
            .onChange(of: pageFieldFocused) { _, focused in
                if !focused { syncPageInput() }
            }
            .onAppear { syncPageInput() }
            .onChange(of: session.currentPageIndex) { _, _ in
                syncPageInput()
            }
    }

    private func syncPageInput() {
        pageInputBuffer = "\(session.currentPageIndex + 1)"
    }

    private func commitPageInput() {
        guard let n = Int(pageInputBuffer.trimmingCharacters(in: .whitespaces)) else {
            syncPageInput()
            return
        }
        let target = max(1, min(session.pageCount, n)) - 1
        session.goToPage(target)
        syncPageInput()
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
