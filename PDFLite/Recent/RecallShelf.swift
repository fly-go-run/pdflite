import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// Keep the split view, its PDF and its scroll view alive at their original size.
struct ReaderRecallLayer: ViewModifier {
    let session: DocumentSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .accessibilityHidden(session.isVisitingRecall)
            .overlay {
                if let visit = session.recallVisit {
                    RecallShelf(session: session, library: visit)
                        .background(Color(nsColor: .windowBackgroundColor))
                        .transition(reduceMotion ? .identity : .opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: session.isVisitingRecall)
    }
}

struct RecallShelf: View {
    let session: DocumentSession
    @Bindable var library: RecallLibrary
    @FocusState private var searching: Bool
    @Namespace private var filterLine
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var landingID: String?
    @State private var origin: String?
    @State private var keyboardID: String?
    @State private var hoveredID: String?
    private var visiting: Bool { session.recallVisit === library }

    var body: some View {
        let sections = RecallSection.sections(library.entries, byPaper: library.byPaper,
                                              query: library.query, filter: library.filter)
        let entries = sections.flatMap(\.entries)
        let index = entries.firstIndex { $0.id == library.previewID }
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                toolbar
                Divider()
                if library.loading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if entries.isEmpty {
                    empty
                } else {
                    list(sections, byPaper: library.byPaper)
                        .onChange(of: library.filter) { proxy.scrollTo("top", anchor: .top) }
                        .onChange(of: library.query) { proxy.scrollTo("top", anchor: .top) }
                        .task {
                            guard let id = library.returnID else { return }
                            await Task.yield()
                            guard !Task.isCancelled else { return }
                            proxy.scrollTo(id, anchor: .center)
                            library.returnID = nil
                        }
                }
            }
            .accessibilityHidden(index != nil)
            .allowsHitTesting(index == nil)
            .disabled(index != nil)
            .overlayPreferenceValue(RecallBounds.self) { bounds in
                preview(entries, index: index, bounds: bounds)
            }
            .background {
                if visiting {
                    ReviewKeys(session: session, focused: false, selection: nil, edgeKey: { event in
                        handleVisitKey(event, entries: entries)
                    }, onResign: { library.releaseBorrowedPreview() }, duringVisit: true,
                    releaseSpace: { library.releaseBorrowedPreview() })
                }
            }
            .onChange(of: library.focusSearch) { _, _ in
                if index == nil { searching = true }
            }
            .onChange(of: keyboardID) { _, id in
                if let id, library.previewID == nil { proxy.scrollTo(id) }
            }
            .onChange(of: entries.map(\.id)) { _, _ in
                keyboardID = nil
                hoveredID = nil
            }
            .onChange(of: library.previewID) { old, current in
                guard current == nil, let old else { return }
                if old != origin {
                    proxy.scrollTo(old)
                    if visiting { keyboardID = old }
                }
                landingID = old
            }
            .task(id: landingID) {
                guard landingID != nil else { return }
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.42)) { landingID = nil }
            }
            .onChange(of: index) { _, value in
                if value == nil { library.previewID = nil }
            }
        }
        .task { await library.observe() }
        .onDisappear { Task { await library.files.releaseThumbnail() } }
        .alert("回顾", isPresented: Binding(get: { library.failure != nil },
                                        set: { if !$0 { library.failure = nil } })) {
            Button("好") { library.failure = nil }
        } message: { Text(library.failure ?? "") }
    }

    private func list(_ sections: [RecallSection], byPaper: Bool) -> some View {
        GeometryReader { area in
            let layout = RecallLayout(width: area.size.width, byPaper: byPaper)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 1).id("top")
                    ForEach(sections) { section in
                        Section {
                            ForEach(section.entries) { entry in
                                RecallRow(library: library, entry: entry, visiting: visiting,
                                          layout: layout, selected: keyboardID == entry.id,
                                          returning: landingID == entry.id) {
                                    searching = false
                                    keyboardID = nil
                                    origin = entry.id
                                    library.previewID = entry.id
                                }
                                .onContinuousHover { phase in
                                    guard visiting, library.previewID == nil else { return }
                                    if case .active = phase {
                                        if hoveredID != entry.id { hoveredID = entry.id }
                                    } else if hoveredID == entry.id { hoveredID = nil }
                                }
                                .anchorPreference(key: RecallBounds.self, value: .bounds) {
                                    library.previewID == entry.id ? $0 : nil
                                }
                                .id(entry.id)
                            }
                        } header: {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text(section.name).font(.headline).lineLimit(2).truncationMode(.middle)
                                Text("\(section.entries.count) 处")
                                    .font(.callout).foregroundStyle(.secondary).fixedSize()
                                Spacer(minLength: 0)
                            }
                            .padding(.top, 24).padding(.bottom, 12)
                        }
                    }
                }
                .frame(width: layout.width)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity)
            }
            // A different grouping changes both section identity and the source column width.
            .id(byPaper)
        }
    }

    private func preview(_ entries: [RecallEntry], index: Int?, bounds: Anchor<CGRect>?) -> some View {
        GeometryReader { area in
            let y = bounds.map { area[$0].midY / max(area.size.height, 1) } ?? 0.5
            let anchor = UnitPoint(x: 0.56, y: min(1, max(0, y)))
            ZStack {
                if let index {
                    RecallPreview(session: session, library: library, entries: entries, index: index)
                        .id(entries[index].id)
                        .background(Color(nsColor: .windowBackgroundColor))
                        .transition(reduceMotion ? .identity : .scale(scale: 0.96, anchor: anchor).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: index == nil ? 0.13 : 0.16), value: index != nil)
        }
    }

    private func handleVisitKey(_ event: NSEvent, entries: [RecallEntry]) -> Bool {
        guard !event.modifierFlags.contains(.command) else { return false }
        if event.keyCode == 53 {
            if !event.isARepeat {
                if library.previewID != nil { library.previewID = nil }
                else { session.endRecallVisit() }
            }
            return true
        }
        guard !entries.isEmpty else { return false }
        let index = entries.firstIndex { $0.id == (library.previewID ?? keyboardID) }
        switch event.keyCode {
        case 123, 124, 125, 126:
            hoveredID = nil
            let step = event.keyCode == 124 || event.keyCode == 125 ? 1 : -1
            let next = index.map { $0 + step } ?? (step > 0 ? 0 : entries.count - 1)
            if entries.indices.contains(next) {
                if library.previewID == nil { keyboardID = entries[next].id }
                else { library.previewID = entries[next].id }
            }
        case 36, 49:
            guard !event.isARepeat, library.previewID == nil else { return event.keyCode == 49 }
            let id = event.keyCode == 49 ? hoveredID ?? keyboardID : keyboardID
            guard let entry = entries.first(where: { $0.id == id }) else { return false }
            origin = entry.id
            if event.keyCode == 49 { library.borrow(entry) }
            else { library.previewID = entry.id }
        default: return false
        }
        return true
    }

    private var toolbar: some View {
        HStack(spacing: 14) {
            Button {
                if visiting { session.endRecallVisit() }
                else { library.isPresented = false }
            } label: {
                Label(visiting ? "回到第 \(session.currentPageIndex + 1) 页" : "书架", systemImage: "chevron.left")
                    .foregroundStyle(BookmarkInk.accent)
                    .frame(minHeight: 28)
                    .fixedSize()
            }
            .buttonStyle(.plain)
            .help(visiting ? "回到 \(session.title) (Esc)" : "回到书架")
            Divider().frame(height: 16)
            HStack(spacing: 0) {
                ForEach(BookmarkFilter.allCases, id: \.self) { filter in
                    let selected = filter == library.filter
                    Button {
                        searching = false
                        library.filter = filter
                    } label: {
                        Text(filter.rawValue).fontWeight(selected ? .semibold : .regular)
                            .foregroundStyle(selected ? Color.primary : Color.secondary)
                            .frame(width: 46, height: 46)
                            .contentShape(Rectangle())
                            .overlay(alignment: .bottom) {
                                if selected {
                                    Capsule().fill(BookmarkInk.accent).frame(width: 26, height: 2)
                                        .matchedGeometryEffect(id: "active", in: filterLine)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: library.filter)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("筛选片段")
            Spacer(minLength: 0)
            Picker("浏览方式", selection: $library.byPaper) {
                Text("最近标记").tag(false)
                Text("按论文").tag(true)
            }
            .pickerStyle(.menu).labelsHidden().buttonStyle(.borderless).fixedSize()
            .help("按标记时间或论文排列")
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索论文或原文", text: $library.query)
                    .textFieldStyle(.plain).focused($searching)
                    .onExitCommand { searching = false }
                    .onSubmit {
                        searching = false
                        if visiting {
                            keyboardID = RecallSection.sections(library.entries, byPaper: library.byPaper,
                                query: library.query, filter: library.filter).first?.entries.first?.id
                        }
                    }
                if !library.query.isEmpty {
                    Button { library.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清空搜索")
                }
            }
            .frame(minWidth: 110, maxWidth: 220)
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
            .overlay {
                if searching {
                    RoundedRectangle(cornerRadius: 7).strokeBorder(BookmarkInk.accent, lineWidth: 1.5)
                        .allowsHitTesting(false)
                }
            }
        }
        .padding(.horizontal, 18).frame(height: 46)
    }

    private var empty: some View {
        VStack(spacing: 12) {
            Image(systemName: "bookmark").font(.largeTitle).foregroundStyle(.secondary)
            if library.entries.isEmpty {
                Text("还没有收藏的片段").font(.headline)
                Text("阅读时标记一句话，或按住 ⌥ 拖动框选一张图。").foregroundStyle(.secondary)
                if visiting {
                    Button("回到阅读") { session.endRecallVisit() }
                } else {
                    Button("打开 PDF…") { session.presentOpenPanel() }
                }
            } else {
                Text("没有匹配的片段")
                Button("查看全部") { library.filter = .all; library.query = "" }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct RecallStar: View {
    let library: RecallLibrary
    let entry: RecallEntry

    var body: some View {
        let marked = entry.item.isImportant
        Button { library.toggleStar(entry) } label: {
            ImportanceGlyph(marked: marked)
                .frame(width: 26, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(marked ? "取消重点" : "标为重点")
        .help(marked ? "取消重点" : "标为重点")
        .disabled(library.writing.contains(entry.id))
    }
}

private struct RecallBounds: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        if let next = nextValue() { value = next }
    }
}

/// The left margin is for attribution. Grouped papers already have a title above the rows.
struct RecallLayout {
    let width: CGFloat
    let byPaper: Bool
    let stacked: Bool
    let margin: CGFloat
    var fragmentWidth: CGFloat { stacked ? width : width - margin - 28 - 42 }

    init(width available: CGFloat, byPaper: Bool) {
        width = min(1040, max(240, available - (available < 780 ? 48 : 88)))
        self.byPaper = byPaper
        stacked = available < 780 && !byPaper
        margin = byPaper ? 86 : min(218, width * 0.23)
    }

    static func regionHeight(width: CGFloat, rect: CGRect?) -> CGFloat {
        guard let rect, rect.width > 0, rect.height > 0 else { return 100 }
        return min(246, max(48, (width * rect.height / rect.width).rounded(.up)))
    }
}

private struct RecallRow: View {
    let library: RecallLibrary
    let entry: RecallEntry
    let visiting: Bool
    let layout: RecallLayout
    let selected: Bool
    let returning: Bool
    let open: () -> Void
    @State private var hovered = false

    var body: some View {
        let item = entry.item
        VStack(spacing: 0) {
            Divider().opacity(0.65)
            Button(action: open) {
                let columns = layout.stacked
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 11))
                    : AnyLayout(HStackLayout(alignment: .top, spacing: 28))
                columns {
                    source
                    RecallFragment(library: library, entry: entry, width: layout.fragmentWidth)
                        .frame(width: layout.fragmentWidth, alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 18)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("\(entry.source.name) · \(item.pageLabel)" + (visiting ? "\n按住空格借看，点按保持预览" : ""))
            .accessibilityLabel("预览 \(entry.source.name)，\(item.pageLabel)，\(item.displayText)")
            .overlay(alignment: .topTrailing) {
                RecallStar(library: library, entry: entry)
                    .opacity(hovered || selected || item.isImportant ? 1 : 0.55)
                    .padding(.top, 14)
            }
        }
        .background(BookmarkInk.accent.opacity(returning ? 0.12 : selected ? 0.06 : 0))
        .overlay(alignment: .leading) {
            if hovered || selected || returning {
                Capsule().fill(BookmarkInk.accent.opacity(selected || returning ? 1 : 0.52))
                    .frame(width: selected ? 3 : 2).padding(.vertical, 18).offset(x: -10)
                    .allowsHitTesting(false)
            }
        }
        .onHover { hovered = $0 }
    }

    private var source: some View {
        let lines = layout.stacked
            ? AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 10))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 5))
        return lines {
            if !layout.byPaper {
                Text(entry.source.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(hovered || selected ? BookmarkInk.accent : Color.primary)
                    .lineLimit(layout.stacked ? 1 : 3).truncationMode(.middle)
                    .lineSpacing(2)
            }
            Text(entry.item.pageLabel).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                .fixedSize()
        }
        .frame(width: layout.stacked ? layout.width - 40 : layout.margin, alignment: .leading)
        .padding(.top, 2)
    }
}

struct RecallFragment: View {
    let library: RecallLibrary
    let entry: RecallEntry
    var compact = false
    var width: CGFloat = 0
    @State private var image: NSImage?
    @State private var unavailable = false

    var body: some View {
        let item = entry.item
        let height: CGFloat? = compact ? 78 : item.isRegion
            ? RecallLayout.regionHeight(width: width, rect: item.anchorRect) : nil
        Group {
            if !item.isRegion {
                Text(item.displayText)
                    .font(.system(size: compact ? 15 : 18, design: .serif)).lineSpacing(compact ? 3 : 5)
                    .lineLimit(compact ? 3 : 5).multilineTextAlignment(.leading)
            } else if let image {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
            } else if unavailable {
                Label("查看原文件", systemImage: "doc.badge.ellipsis").foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: height)
        .task(id: ImageKey(source: entry.source, rect: item.anchorRect)) {
            guard item.isRegion else { return }
            image = nil
            unavailable = false
            let rendered = try? await library.files.thumbnail(entry, compact: compact)
            guard !Task.isCancelled else { return }
            image = rendered
            unavailable = rendered == nil
        }
    }

    private struct ImageKey: Equatable {
        let source: RecallSource
        let rect: CGRect?
    }
}

struct RecallPreview: View {
    let session: DocumentSession
    let library: RecallLibrary
    let entries: [RecallEntry]
    let index: Int
    private var entry: RecallEntry { entries[index] }
    @State private var document: PDFDocument?
    @State private var problem: RecallFileError?
    @State private var busy = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { library.previewID = nil } label: {
                    Label(library.holdingSpace ? "松开回到回顾" : library.isPresented ? "回顾" : "书架",
                          systemImage: library.holdingSpace ? "arrow.uturn.backward" : "chevron.left")
                        .foregroundStyle(BookmarkInk.accent)
                        .frame(minHeight: 28)
                        .fixedSize()
                }.buttonStyle(.plain).help(library.isPresented ? "返回回顾 (Esc)" : "返回书架 (Esc)")
                Divider().frame(height: 15).padding(.horizontal, 5)
                Text(session.requestedURL == entry.source.url.standardizedFileURL ? "本篇" : entry.source.name)
                    .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    .help(entry.source.name)
                    .accessibilityLabel(entry.source.name)
                Text(entry.item.pageLabel).font(.callout.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                Spacer(minLength: 0)
                if !library.holdingSpace { RecallStar(library: library, entry: entry) }
                Button { step(-1) } label: { Image(systemName: "chevron.up").frame(width: 22, height: 26) }
                    .disabled(index == 0).accessibilityLabel("上一处").help("上一处 (↑)")
                Text("\(index + 1) / \(entries.count)").font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary).fixedSize()
                Button { step(1) } label: { Image(systemName: "chevron.down").frame(width: 22, height: 26) }
                    .disabled(index == entries.count - 1).accessibilityLabel("下一处").help("下一处 (↓)")
                if !library.holdingSpace {
                    Divider().frame(height: 15)
                    Button {
                        DocumentOpener.openRecall(entry, from: session)
                    } label: {
                        Label("去原文", systemImage: "arrow.up.right").fixedSize()
                    }
                    .disabled((!session.canAcceptOpen && session.recallVisit !== library) ||
                              (document == nil && problem != .locked))
                }
            }
            .buttonStyle(.borderless).padding(.horizontal, 18).frame(height: 46)
            Divider()
            Group {
                if let document {
                    ReviewDocument(session: session, document: document, item: entry.item,
                                   appearance: session.pageAppearance, editable: false)
                } else if let problem {
                    VStack(spacing: 12) {
                        if !entry.item.isRegion {
                            Text(entry.item.displayText).font(.system(size: 17, design: .serif))
                                .lineLimit(6).frame(maxWidth: 500)
                        }
                        Text(problem.localizedDescription).foregroundStyle(.secondary)
                        if problem != .locked { Button("重新定位 PDF…") { locate() }.disabled(busy) }
                    }
                } else { ProgressView() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background {
            ReviewKeys(session: session, focused: false, selection: nil, edgeKey: { event in
                guard !event.modifierFlags.contains(.command) else { return false }
                switch event.keyCode {
                case 53: library.previewID = nil
                case 123, 126: step(-1)
                case 124, 125: step(1)
                default: return false
                }
                return true
            })
        }
        .task(id: entry.source) {
            let target = entry
            document = nil
            problem = nil
            do {
                let pdf = try await library.files.preview(target)
                try Task.checkCancellation()
                AnnotationService(document: pdf).restore(records: target.records)
                document = pdf
            } catch {
                guard !Task.isCancelled else { return }
                problem = error as? RecallFileError ?? .missing
            }
        }
    }

    private func step(_ delta: Int) {
        guard entries.indices.contains(index + delta) else { return }
        library.previewID = entries[index + delta].id
    }

    private func locate() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = false
        let source = entry.source
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                busy = true
                defer { busy = false }
                do { try await library.relocate(source, to: url) }
                catch { library.failure = error.localizedDescription }
            }
        }
    }
}
