import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

struct AppCommands: Commands {
    let focusedSession: DocumentSession?
    @Bindable var recentFiles: RecentFilesService
    @Bindable var shortcuts: AppShortcuts

    // Each group's items live in a small View. Observation reads inside `Commands.body` don't
    // re-render the menu (see the `shortcuts.revision` note in PDFLiteApp), so enabled states
    // and titles read there went stale — e.g. 放大 / 回到书架 stayed greyed after a document
    // loaded into the already-focused window. A View body gets normal Observation tracking.
    var body: some Commands {
        // `after: .newItem` keeps the system-provided New Window (⌘N) so a second document can
        // always be opened side by side.
        CommandGroup(after: .newItem) {
            FileMenuItems(session: focusedSession, recentFiles: recentFiles)
        }

        CommandGroup(replacing: .printItem) {
            PrintMenuItem(session: focusedSession)
        }

        CommandGroup(after: .pasteboard) {
            FindMenuItems(session: focusedSession)
        }

        // Injected into the system View menu (labeled 显示 under zh-Hans) instead of a
        // CommandMenu, which would create a second menu with the same name.
        CommandGroup(after: .sidebar) {
            ViewMenuItems(session: focusedSession, shortcuts: shortcuts)
        }

        CommandMenu("工具") {
            ToolsMenuItems(session: focusedSession, shortcuts: shortcuts)
        }

        // ⌘1–⌘8 jump straight to the Nth tab (Safari/Chrome muscle memory), inserted above
        // the system's window list in the 窗口 menu. ⌘9/⌘0 are taken by 适合宽度/实际大小
        // (Preview-aligned), so the jump list stops at 8; AppKit's built-in next/previous
        // tab commands remain alongside.
        CommandGroup(before: .windowList) {
            ForEach(1...8, id: \.self) { index in
                Button("标签页 \(index)") { Self.selectTab(at: index) }
                    .keyboardShortcut(KeyEquivalent(Character("\(index)")), modifiers: .command)
            }
            Divider()
        }

        CommandMenu("前往") {
            GoMenuItems(session: focusedSession, shortcuts: shortcuts)
        }
    }

    /// Select the Nth tab (1-based, tab-bar order) of the frontmost window's tab group.
    /// Out-of-range indices and untabbed windows are silent no-ops — the menu items are
    /// static, so they can't track the live tab count for disabling. Routing through
    /// makeKeyAndOrderFront (rather than tabGroup.selectedWindow) fires the existing
    /// didBecomeKey bridge, which restores session focus and reader keyboard state.
    @MainActor
    private static func selectTab(at index: Int) {
        let host = NSApp.keyWindow ?? NSApp.mainWindow
        guard let windows = host?.tabGroup?.windows, index <= windows.count else { return }
        windows[index - 1].makeKeyAndOrderFront(nil)
    }
}

private struct FileMenuItems: View {
    let session: DocumentSession?
    let recentFiles: RecentFilesService

    var body: some View {
        // Reader windows have tabbingMode = .preferred, so a spawned window lands as a new
        // tab in the current tab group — the platform-standard ⌘T behavior.
        Button("新建标签页") {
            DocumentOpener.spawnWindow?()
        }
        .keyboardShortcut("t", modifiers: .command)

        // Cmd+O is platform-standard; we keep it hard-coded so the customizable list isn't
        // crowded with defaults users won't change anyway. Routing goes through
        // DocumentOpener so an occupied window is never silently replaced.
        Button("打开…") {
            DocumentOpener.presentOpenPanel(preferring: session)
        }
        .keyboardShortcut("o", modifiers: .command)

        Button("从 URL 打开…") {
            RemoteOpenPanelController.shared.show()
        }
        .keyboardShortcut("o", modifiers: [.command, .shift])

        Menu("最近打开") {
            ForEach(recentFiles.recentFiles) { recent in
                Button(recent.displayName) {
                    DocumentOpener.requestOpen(url: recent.url)
                }
            }
            if !recentFiles.recentFiles.isEmpty {
                Divider()
                Button("清除菜单") {
                    recentFiles.clear()
                }
            }
        }
        .disabled(recentFiles.recentFiles.isEmpty)

        Divider()

        Button("在 Finder 中显示") {
            if let url = session?.fileURL {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
        .keyboardShortcut("r", modifiers: [.command, .shift])
        .disabled(session?.fileURL == nil)
    }
}

private struct PrintMenuItem: View {
    let session: DocumentSession?

    var body: some View {
        Button("打印…") {
            session?.printDocument()
        }
        .keyboardShortcut("p", modifiers: .command)
        .disabled(session?.hasDocument != true || session?.isVisitingRecall == true)
    }
}

private struct FindMenuItems: View {
    let session: DocumentSession?

    var body: some View {
        let session = self.session?.isVisitingRecall == true ? nil : self.session
        Divider()
        Button("查找…") {
            if let visit = self.session?.recallVisit { visit.focusSearch.toggle() }
            else { session?.toggleSearch(open: true) }
        }
        .keyboardShortcut("f", modifiers: .command)
        .disabled(self.session?.hasDocument != true || self.session?.recallVisit?.previewID != nil)

        Button("查找下一个") {
            session?.search.next()
        }
        .keyboardShortcut("g", modifiers: .command)
        .disabled(session?.search.hasResults != true)

        Button("查找上一个") {
            session?.search.previous()
        }
        .keyboardShortcut("g", modifiers: [.command, .shift])
        .disabled(session?.search.hasResults != true)
    }
}

private struct ViewMenuItems: View {
    let session: DocumentSession?
    let shortcuts: AppShortcuts

    var body: some View {
        // Read during body (not in the Binding's `get`) so the checkmark follows the toolbar picker.
        let session = self.session?.isVisitingRecall == true ? nil : self.session
        let layout = session?.layoutSelection ?? .singlePageContinuous

        Divider()

        Button("放大") { session?.zoomIn() }
            .keyboardShortcut(shortcuts.value(for: .zoomIn))
            .disabled(session?.hasDocument != true)

        Button("缩小") { session?.zoomOut() }
            .keyboardShortcut(shortcuts.value(for: .zoomOut))
            .disabled(session?.hasDocument != true)

        Button("实际大小") { session?.actualSize() }
            .keyboardShortcut(shortcuts.value(for: .actualSize))
            .disabled(session?.hasDocument != true)

        Button("适合宽度") { session?.fitWidth() }
            .keyboardShortcut(shortcuts.value(for: .fitWidth))
            .disabled(session?.hasDocument != true)

        Divider()

        Picker("页面布局", selection: Binding(
            get: { layout },
            set: { session?.layoutSelection = $0 }
        )) {
            Text("单页连续").tag(ReaderLayoutSelection.singlePageContinuous)
            Text("双页连续").tag(ReaderLayoutSelection.twoUpContinuous)
            Text("多栏总览").tag(ReaderLayoutSelection.multiColumn)
        }
        .pickerStyle(.inline)
        .disabled(session?.hasDocument != true)

        Menu("阅读主题") {
            let theme = session?.readerSettings.readingTheme ?? .original
            Picker("页面配色", selection: Binding(
                get: { theme },
                set: { session?.readerSettings.readingTheme = $0 }
            )) {
                ForEach(ReadingTheme.allCases) { option in
                    Text(option.label).tag(option)
                }
            }
            .pickerStyle(.inline)
            Divider()
            Button("切换原色与阅读主题") { session?.readerSettings.toggleOriginal() }
                .keyboardShortcut(shortcuts.value(for: .toggleOriginal))
        }
        .disabled(session?.hasDocument != true)

        Divider()

        Button(session?.isSidebarVisible == true ? "隐藏侧栏" : "显示侧栏") {
            session?.isSidebarVisible.toggle()
        }
        .keyboardShortcut(shortcuts.value(for: .toggleSidebar))
        .disabled(session?.hasDocument != true)
    }
}

private struct ToolsMenuItems: View {
    let session: DocumentSession?
    let shortcuts: AppShortcuts

    var body: some View {
        let session = self.session?.isVisitingRecall == true ? nil : self.session
        Button("翻译选区") {
            session?.translateCurrentSelection()
        }
        .keyboardShortcut(shortcuts.value(for: .translateSelection))
        .disabled(session?.hasSelection != true)

        Button("框选读图 (⇧R)") { session?.toggleRegionCapture(read: true) }
            .disabled(session?.canInspectRegion != true)

        Button("标记选区") {
            session?.markSelection()
        }
        .keyboardShortcut(shortcuts.value(for: .markSelection))
        .disabled(session?.canHighlight != true)

        Button("高亮选区") {
            session?.highlightSelection()
        }
        .keyboardShortcut(shortcuts.value(for: .highlightSelection))
        .disabled(session?.canHighlight != true)

        Divider()

        Button(session?.isTranslationInspectorVisible == true
               ? "隐藏翻译面板"
               : "显示翻译面板") {
            session?.isTranslationInspectorVisible.toggle()
        }
        .keyboardShortcut(shortcuts.value(for: .toggleInspector))
        .disabled(session?.hasDocument != true)
    }
}

private struct GoMenuItems: View {
    let session: DocumentSession?
    let shortcuts: AppShortcuts

    var body: some View {
        let session = self.session?.isVisitingRecall == true ? nil : self.session
        Button(self.session?.isVisitingRecall == true ? "回到阅读" : "跨篇回顾") {
            self.session?.toggleRecallVisit()
        }
        .keyboardShortcut("b", modifiers: [.command, .shift])
        .disabled(self.session?.canVisitRecall != true && self.session?.isVisitingRecall != true)
        Divider()
        Button("下一页") { session?.nextPage() }
            .keyboardShortcut(shortcuts.value(for: .nextPage))
            .disabled(session?.canGoNext != true)

        Button("上一页") { session?.previousPage() }
            .keyboardShortcut(shortcuts.value(for: .previousPage))
            .disabled(session?.canGoPrevious != true)

        Button("前往页码…") { session?.pageEntryRequested = true }
            .keyboardShortcut(shortcuts.value(for: .enterPage))
            .disabled(session?.canEnterPage != true)

        Divider()

        Button("第一页") { session?.goToFirstPage() }
            .keyboardShortcut(shortcuts.value(for: .firstPage))
            .disabled(session?.hasDocument != true)

        Button("最后一页") { session?.goToLastPage() }
            .keyboardShortcut(shortcuts.value(for: .lastPage))
            .disabled(session?.hasDocument != true)

        Divider()

        Button("后退") { session?.goBack() }
            .keyboardShortcut(shortcuts.value(for: .goBack))
            .disabled(session?.navigation.canGoBack != true)

        Button("前进") { session?.goForward() }
            .keyboardShortcut(shortcuts.value(for: .goForward))
            .disabled(session?.navigation.canGoForward != true)

        Divider()

        // The toolbar house button is this action's only other entry point, and the
        // toolbar is hidden in fullscreen — a menu item must exist so 回到书架 stays
        // reachable there. ⇧⌘H mirrors Safari's Home.
        Button(session?.shelfActionTitle ?? "回到书架") { session?.returnToShelf() }
            .keyboardShortcut("h", modifiers: [.command, .shift])
            .disabled(session?.hasDocument != true)
    }
}

private struct DocumentSessionFocusedKey: FocusedValueKey {
    typealias Value = DocumentSession
}

extension FocusedValues {
    var documentSession: DocumentSession? {
        get { self[DocumentSessionFocusedKey.self] }
        set { self[DocumentSessionFocusedKey.self] = newValue }
    }
}
