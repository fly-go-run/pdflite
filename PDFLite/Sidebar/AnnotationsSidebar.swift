import SwiftUI

/// Sidebar list of the current document's highlights, ordered top-to-bottom by page, with a
/// one-click Markdown export footer.
struct AnnotationsSidebar: View {
    @Bindable var session: DocumentSession
    @State private var includeTranslations = true
    @State private var copiedFeedback = false
    @State private var selection: HighlightItem.ID?
    @FocusState private var listFocused: Bool

    private var hasAnyTranslation: Bool {
        session.highlights.contains(where: \.hasTranslation)
    }

    var body: some View {
        VStack(spacing: 0) {
            if session.highlights.isEmpty {
                emptyState
            } else {
                ScrollViewReader { proxy in
                    List(session.highlights, selection: $selection) { item in
                        HighlightRow(
                            item: item,
                            session: session,
                            reviewing: session.annotationReview?.id == item.id,
                            onRead: {
                                selection = item.id
                                if session.annotationReview != nil {
                                    session.reviewHighlight(item)
                                } else {
                                    session.jumpToHighlight(item)
                                }
                            },
                            onPreview: {
                                listFocused = true
                                if session.annotationReview?.id == item.id {
                                    session.endReview()
                                } else {
                                    session.reviewHighlight(item)
                                }
                            },
                            onJump: { session.jumpToHighlight(item) },
                            onShowTranslation: { session.showHighlightTranslationInInspector(item) },
                            onTranslate: { session.translateHighlight(groupId: item.groupId) },
                            onCopy: { session.copyAnnotationText(groupId: item.groupId) },
                            onDelete: { session.deleteAnnotation(groupId: item.groupId) }
                        )
                        .tag(item.id)
                    }
                    .listStyle(.sidebar)
                    .focused($listFocused)
                    .onChange(of: listFocused) { _, focused in
                        if !focused, session.annotationReview?.bookmark == nil { session.endReview(momentaryOnly: true) }
                    }
                    .onChange(of: session.annotationReview?.id) { _, id in
                        guard let id, selection != id, session.annotationReview?.bookmark == nil else { return }
                        selection = id
                        proxy.scrollTo(id)
                    }
                    .background {
                        ReviewKeys(session: session, focused: listFocused, selection: selection)
                    }
                }

                Divider()
                exportFooter
            }
        }
        .onAppear {
            // Switching to a populated tab is intentional. Adding the first highlight
            // while this tab is empty must leave keyboard focus in the paper.
            if !session.highlights.isEmpty && !session.isSearchVisible { listFocused = true }
        }
        .onDisappear { session.endReview() }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "highlighter")
                .font(.title2)
                .foregroundStyle(.tertiary)
            Text("还没有标注")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text("选中文字后点「标记」或「高亮」，也可以按住 ⌥ 拖动收藏区域")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private var exportFooter: some View {
        HStack(spacing: 8) {
            Button {
                let effectiveInclude = hasAnyTranslation && includeTranslations
                if session.copyHighlightsMarkdown(includeTranslations: effectiveInclude) {
                    copiedFeedback = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        copiedFeedback = false
                    }
                }
            } label: {
                Label(
                    copiedFeedback ? "已复制 Markdown" : "复制为 Markdown",
                    systemImage: copiedFeedback ? "checkmark" : "doc.on.doc"
                )
                .font(.system(size: 12))
                .foregroundStyle(copiedFeedback ? Color.green : Color.primary)
            }
            .buttonStyle(.borderless)
            .help("按页码顺序复制全部标注为 Markdown")

            Spacer()

            if hasAnyTranslation {
                Toggle("附译文", isOn: $includeTranslations)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }
}

private struct HighlightRow: View {
    let item: HighlightItem
    let session: DocumentSession
    let reviewing: Bool
    let onRead: () -> Void
    let onPreview: () -> Void
    let onJump: () -> Void
    let onShowTranslation: () -> Void
    let onTranslate: () -> Void
    let onCopy: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Button(action: onRead) {
                    HStack(spacing: 5) {
                        if item.isRegion {
                            Image(systemName: "viewfinder").foregroundStyle(.secondary)
                        } else if item.isTextMark {
                            Image(systemName: "bookmark").foregroundStyle(.secondary).accessibilityLabel("文字标记")
                        } else {
                            Circle().fill(Color.yellow.opacity(0.85)).frame(width: 6, height: 6)
                        }
                        Text(item.pageLabel)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Spacer()
                        if item.hasTranslation {
                            Image(systemName: "character.bubble")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                                .help("已绑定译文")
                        }
                    }
                    .contentShape(Rectangle())
                }
                ImportanceButton(session: session, item: item)
                Button(action: onPreview) {
                    Image(systemName: reviewing ? "eye.fill" : "eye")
                        .font(.system(size: 12))
                        .foregroundStyle(reviewing ? .primary : .secondary)
                        .frame(width: 26, height: 22)
                        .contentShape(Rectangle())
                }
                .help(reviewing ? "收起预览 (Esc)" : "预览上下文（选中后按住空格）")
                .accessibilityLabel(reviewing ? "收起预览" : "预览上下文")
            }
            Button(action: item.isRegion || item.isTextMark ? onPreview : onRead) {
                VStack(alignment: .leading, spacing: 4) {
                    if item.isRegion {
                        RegionThumbnail(session: session, item: item, height: 88)
                    } else {
                        Text(item.cleanedText)
                            .font(.system(size: 12))
                            .foregroundStyle(.primary)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let translation = item.translationText, !translation.isEmpty {
                        Text(translation)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .contentShape(Rectangle())
            }
        }
        .padding(.bottom, 5)
        .buttonStyle(.plain)
        .contextMenu {
            Button(reviewing ? "收起预览" : "预览上下文", action: onPreview)
            Button("跳转到原文", action: onJump)
            if item.isRegion {
                Button("读图") { session.inspectRegion(item) }
                Button("调整范围") { session.editRegion(id: item.id) }
                Button("复制图片") { session.copyRegion(item) }
            } else {
                if item.hasTranslation {
                    Button("在面板中查看译文", action: onShowTranslation)
                } else {
                    Button(item.isTextMark ? "翻译这段文字" : "翻译此高亮", action: onTranslate)
                }
                Button("复制原文", action: onCopy)
            }
            Divider()
            Button(item.isRegion ? "移除区域收藏" : item.isTextMark ? "移除标记" : "删除高亮",
                   role: .destructive, action: onDelete)
        }
    }
}

/// AppKit's list can consume Space before a SwiftUI key handler, and the matching
/// key-up may arrive after focus has moved to the preview. Stay local to this window.
struct ReviewKeys: NSViewRepresentable {
    let session: DocumentSession
    let focused: Bool
    let selection: HighlightItem.ID?
    var edgeKey: ((NSEvent) -> Bool)? = nil
    var onResign: (() -> Void)? = nil
    var onReaderPress: (() -> Void)? = nil
    var duringVisit = false
    var releaseSpace: (() -> Bool)? = nil

    func makeNSView(context: Context) -> KeyBridge { KeyBridge() }

    func updateNSView(_ view: KeyBridge, context: Context) {
        view.state = self
    }

    final class KeyBridge: NSView {
        var state: ReviewKeys?
        private var monitor: Any?

        // The rail spans the viewport. Its keyboard monitor must never intercept PDF clicks.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(resign),
                                                   name: NSWindow.didResignKeyNotification, object: window)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .leftMouseDown]) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      let state = self.state else { return event }
                // Dismiss a pinned list without putting a click-catching layer over the document.
                if event.type == .leftMouseDown {
                    if let dismiss = state.onReaderPress, let reader = state.session.pdfView,
                       let root = window.contentView, let parent = root.superview,
                       let hit = root.hitTest(parent.convert(event.locationInWindow, from: nil)),
                       hit === reader || hit.isDescendant(of: reader) {
                        dismiss()
                    }
                    return event
                }
                return state.handle(event, in: window) ? nil : event
            }
        }

        @objc private func resign() {
            state?.onResign?()
            state?.session.endReview(momentaryOnly: true)
        }
    }

    private func handle(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard session.isVisitingRecall == duringVisit else { return false }
        if event.type == .keyUp {
            if event.keyCode == 49, releaseSpace?() == true { return true }
            guard event.keyCode == 49, session.annotationReview?.momentary == true,
                  session.annotationReview?.bookmark?.trigger != .pull else { return false }
            session.endReview(momentaryOnly: true)
            return true
        }
        guard window.attachedSheet == nil, !(window.firstResponder is NSTextView) else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers == .command { return edgeKey?(event) ?? false }
        guard modifiers.isEmpty else { return false }
        if session.regionDraft != nil {
            if event.keyCode == 53 { session.regionDraft = nil; return true }
            if event.keyCode == 36 { session.finishRegionEdit(); return true }
            return false
        }
        if let edgeKey, edgeKey(event) { return true }
        if session.annotationReview != nil {
            guard edgeKey != nil || session.isOverviewGridActive else { return false }
            switch event.keyCode {
            case 53: session.endReview()
            case 126: session.stepReview(by: -1)
            case 125: session.stepReview(by: 1)
            case 49: if !event.isARepeat { session.endReview() }
            default: return false
            }
            return true
        }
        guard focused, !event.isARepeat,
              let item = session.highlights.first(where: { $0.id == selection }) ?? session.highlights.first
        else { return false }
        if event.charactersIgnoringModifiers?.lowercased() == "s", selection == item.id {
            session.setImportant(!item.isImportant, groupID: item.id)
            return true
        }
        guard event.keyCode == 49 else { return false }
        session.reviewHighlight(item, momentary: true)
        return true
    }
}
