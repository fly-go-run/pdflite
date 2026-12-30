import SwiftUI
import UniformTypeIdentifiers

struct EmptyDocumentView: View {
    @Bindable var session: DocumentSession
    var recentFiles = RecentFilesService.shared
    @AppStorage("ShelfShowsExcerpts") private var showsExcerpts = false
    @State private var marksByPath: [String: [RecallEntry]] = [:]
    @State private var progressByPath: [String: DocumentRepository.ReadingProgress] = [:]
    @State private var isDropTargeted = false
    /// True once an open has been running longer than `openingIndicatorDelay`. Quick opens finish
    /// before this flips, so they never flash a spinner.
    @State private var showsOpeningIndicator = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Opens that finish within this window (the common case) show no loading state at all.
    private static let openingIndicatorDelay: Duration = .milliseconds(150)

    private var shelf: some View {
        ScrollView {
            // The big empty state is for a first launch only. Once there is a shelf, it would
            // open the window with "没有打开的 PDF" above the user's own papers; the open
            // buttons move into the shelf's header instead.
            VStack(spacing: 28) {
                if recentFiles.recentFiles.isEmpty {
                    hero
                } else {
                    bookshelf
                }
            }
            .padding(.horizontal, 40)
            .padding(.vertical, 36)
            .frame(maxWidth: .infinity)
        }
    }

    var body: some View {
        Group {
            if session.recall.isPresented {
                RecallShelf(session: session, library: session.recall)
            } else {
                ScrollViewReader { proxy in
                    shelf.task {
                        guard let path = session.recall.shelfReturnPath else { return }
                        await Task.yield()
                        guard !Task.isCancelled else { return }
                        proxy.scrollTo(path, anchor: .center)
                        session.recall.shelfReturnPath = nil
                    }
                }
                .accessibilityHidden(session.recall.previewID != nil)
                .allowsHitTesting(session.recall.previewID == nil)
                .overlay { shelfPreview }
                .alert("书架", isPresented: Binding(get: { session.recall.failure != nil },
                                                set: { if !$0 { session.recall.failure = nil } })) {
                    Button("好") { session.recall.failure = nil }
                } message: { Text(session.recall.failure ?? "") }
                .task(id: showsExcerpts ? recentFiles.recentFiles.map(\.id) : []) {
                    await observeShelf()
                }
                .onDisappear { Task { await session.recall.files.releaseThumbnail() } }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            NSColorBackground(color: .windowBackgroundColor)
                .ignoresSafeArea()
        }
        .onDrop(of: [.fileURL, .url], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        Color.accentColor,
                        style: StrokeStyle(lineWidth: 2, dash: [6])
                    )
                    .overlay {
                        // The shelf has no standing drag hint; it appears here, when it applies.
                        Text("松开以打开 PDF 或链接")
                            .font(.callout)
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                    }
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            if showsOpeningIndicator, let url = session.openingURL {
                openingOverlay(fileName: url.lastPathComponent)
                    .transition(.opacity)
            }
        }
        // Restarts whenever the URL being opened changes; SwiftUI cancels the previous sleep, so
        // an open that completes (or fails) inside the delay never turns the indicator on.
        .task(id: session.openingURL) {
            guard session.openingURL != nil else {
                setOpeningIndicator(false)
                return
            }
            try? await Task.sleep(for: Self.openingIndicatorDelay)
            guard !Task.isCancelled else { return }
            setOpeningIndicator(true)
        }
        .task(id: recentFiles.recentFiles.map(\.id)) {
            await refreshReadingProgress()
        }
    }

    private func refreshReadingProgress() async {
        let urls = recentFiles.recentFiles.map(\.url)
        guard !urls.isEmpty else {
            progressByPath = [:]
            return
        }
        let fetched = (try? await session.documentRepository.readingProgress(forURLs: urls)) ?? [:]
        guard !Task.isCancelled else { return }
        progressByPath = fetched
    }

    private var previewRows: [RecallEntry] {
        guard let id = session.recall.previewID,
              let entries = marksByPath.values.first(where: { $0.contains { $0.id == id } }) else { return [] }
        return RecallSection.sections(entries, byPaper: true, query: "", filter: .all).first?.entries ?? []
    }

    @ViewBuilder private var shelfPreview: some View {
        let entries = previewRows
        if let index = entries.firstIndex(where: { $0.id == session.recall.previewID }) {
            RecallPreview(session: session, library: session.recall, entries: entries, index: index)
                .id(entries[index].id)
                .background(Color(nsColor: .windowBackgroundColor))
        }
    }

    private func observeShelf() async {
        let paths = recentFiles.recentFiles.map(\.id)
        guard showsExcerpts, !paths.isEmpty else {
            marksByPath = [:]
            session.recall.previewID = nil
            return
        }
        do {
            for try await entries in session.recall.repository.recallChanges(recentPaths: paths) {
                guard !Task.isCancelled else { return }
                marksByPath = Dictionary(grouping: entries, by: \.source.path)
                if let id = session.recall.previewID, !entries.contains(where: { $0.id == id }) {
                    session.recall.previewID = nil
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            marksByPath = [:]
            session.recall.previewID = nil
            session.recall.failure = "无法读取标注，请打开回顾重试。"
        }
    }

    /// Reduce Motion: flip the state without the fade.
    private func setOpeningIndicator(_ visible: Bool) {
        guard showsOpeningIndicator != visible else { return }
        if reduceMotion {
            showsOpeningIndicator = visible
        } else {
            withAnimation(.easeInOut(duration: 0.15)) { showsOpeningIndicator = visible }
        }
    }

    /// Dims the bookshelf and says what is loading. It also swallows clicks, so nothing behind it
    /// can start a second open while this one is in flight.
    private func openingOverlay(fileName: String) -> some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor).opacity(0.7)
            VStack(spacing: 10) {
                ProgressView()
                    .controlSize(.regular)
                Text("正在打开 \(fileName)…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 320)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 18)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在打开 \(fileName)")
    }

    private var hero: some View {
        VStack(spacing: 14) {
            Image(systemName: "doc.richtext")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)
            Text("没有打开的 PDF")
                .font(.title2)
            HStack(spacing: 12) {
                Button("打开 PDF…") {
                    session.presentOpenPanel()
                }
                .keyboardShortcut("o", modifiers: .command)
                .controlSize(.large)
                Button("从 URL 打开…") {
                    RemoteOpenPanelController.shared.show()
                }
                .controlSize(.large)
                recallButton.controlSize(.large)
            }
            Text("或将 PDF 文件 / arXiv 链接拖到此处")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.top, 12)
    }

    private var recallButton: some View {
        Button {
            session.recall.isPresented = true
        } label: {
            Label("回顾", systemImage: "bookmark")
        }
        .help("回顾所有论文的高亮与区域收藏")
    }

    private var bookshelf: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 8) {
                Text("最近阅读")
                    .font(.title3.weight(.semibold))
                recallButton
                Spacer()
                Picker("书架布局", selection: $showsExcerpts) {
                    Image(systemName: "square.grid.2x2").accessibilityLabel("封面").tag(false).help("封面")
                    Image(systemName: "list.bullet.rectangle").accessibilityLabel("最近标注").tag(true).help("最近标注")
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                .accessibilityLabel("书架布局")
                Button {
                    session.presentOpenPanel()
                } label: {
                    Label("打开…", systemImage: "folder")
                }
                .help("打开 PDF (⌘O)")
                Button {
                    RemoteOpenPanelController.shared.show()
                } label: {
                    Label("从 URL 打开…", systemImage: "link")
                }
                .help("从 URL 打开 (⇧⌘O)")
            }
            if showsExcerpts {
                HStack(spacing: 0) {
                    Text("继续阅读").frame(maxWidth: .infinity, alignment: .leading)
                    Text("借看最近一处标注").frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.callout).foregroundStyle(.secondary)
            }
            LazyVGrid(
                columns: showsExcerpts ? [GridItem(.flexible())] :
                    [GridItem(.adaptive(minimum: 130, maximum: 160), spacing: 24, alignment: .top)],
                alignment: .leading,
                spacing: showsExcerpts ? 5 : 28
            ) {
                ForEach(recentFiles.recentFiles) { recent in
                    HStack(spacing: 0) {
                        BookshelfCard(
                            recent: recent,
                            progress: progressByPath[recent.id],
                            compact: showsExcerpts,
                            isOpeningDocument: session.openingURL != nil,
                            openAction: { DocumentOpener.requestOpen(url: recent.url, preferring: session) },
                            removeAction: { recentFiles.remove(recent) }
                        )
                        if showsExcerpts {
                            shelfMark(marksByPath[recent.id]?.first)
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .overlay(alignment: .top) { if showsExcerpts { Divider() } }
                    .id(recent.id)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
    }

    @ViewBuilder private func shelfMark(_ entry: RecallEntry?) -> some View {
        if let entry {
            Button { session.recall.previewID = entry.id } label: {
                HStack(spacing: 12) {
                    RecallFragment(library: session.recall, entry: entry, compact: true)
                        .id(entry.id)
                    Label(entry.item.pageLabel, systemImage: "bookmark.fill")
                        .font(.caption).foregroundStyle(BookmarkInk.accent).fixedSize()
                }
                .padding(8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!session.canAcceptOpen)
            .help("借看最近标注，方向键切换本篇其他标注")
            .accessibilityLabel("借看 \(entry.source.name)，\(entry.item.pageLabel)，\(entry.item.displayText)")
        } else {
            Color.clear.frame(height: 1)
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty else { return false }
        // Multi-file drop: the first PDF fills this (empty) window, the rest open in their own
        // windows via DocumentOpener.
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                    guard let data,
                          let url = URL(dataRepresentation: data, relativeTo: nil),
                          url.pathExtension.lowercased() == "pdf"
                    else { return }
                    DispatchQueue.main.async {
                        DocumentOpener.requestOpen(url: url, preferring: session)
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                // A link dragged out of a browser. Dropping it is an explicit "open this", so
                // the URL panel comes up already downloading.
                provider.loadDataRepresentation(forTypeIdentifier: UTType.url.identifier) { data, _ in
                    guard let data,
                          let url = URL(dataRepresentation: data, relativeTo: nil),
                          let scheme = url.scheme?.lowercased(),
                          scheme == "http" || scheme == "https"
                    else { return }
                    DispatchQueue.main.async {
                        RemoteOpenPanelController.shared.show(
                            prefill: url.absoluteString,
                            autoStart: true
                        )
                    }
                }
            }
        }
        return true
    }
}
