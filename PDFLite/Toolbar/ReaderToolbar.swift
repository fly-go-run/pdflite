import PDFKit
import SwiftUI

/// Reader toolbar items, attached via `.toolbar { ReaderToolbar(...) }` so they live in the
/// macOS title bar (single-row with `.windowToolbarStyle(.unifiedCompact)`). Page navigation and
/// zoom live in `PDFFloatingBar` at the bottom of the document column instead — keeping
/// them in `.primaryAction` made them straddle the detail/inspector boundary when the
/// translation inspector was open.
struct ReaderToolbar: ToolbarContent {
    @Bindable var session: DocumentSession
    private let shortcuts = AppShortcuts.shared

    var body: some ToolbarContent {
        let reading = session.hasDocument && !session.isVisitingRecall
        // Left side: home + back/forward. Sidebar toggle is provided automatically by
        // NavigationSplitView at the leading edge of the toolbar.
        ToolbarItemGroup(placement: .navigation) {
            Button {
                session.returnToShelf()
            } label: {
                Image(systemName: session.returnsToReader ? "arrow.uturn.backward" : session.returnsToRecall ? "bookmark" : "house")
            }
            .disabled(!reading)
            .accessibilityLabel(session.shelfActionTitle)
            .help("\(session.shelfActionTitle) (⇧⌘H)")

            Button {
                session.goBack()
            } label: {
                Image(systemName: "chevron.backward")
            }
            .disabled(!session.navigation.canGoBack || session.isVisitingRecall)
            .accessibilityLabel("后退")
            .help(shortcuts.helpText("后退", for: .goBack))

            Button {
                session.goForward()
            } label: {
                Image(systemName: "chevron.forward")
            }
            .disabled(!session.navigation.canGoForward || session.isVisitingRecall)
            .accessibilityLabel("前进")
            .help(shortcuts.helpText("前进", for: .goForward))
        }
        .hiddenOnBookshelf(!reading)

        ToolbarItem(placement: .navigation) {
            Button { session.toggleRecallVisit() } label: {
                Image(systemName: session.isVisitingRecall ? "books.vertical.fill" : "books.vertical")
                    .foregroundStyle(session.isVisitingRecall ? BookmarkInk.accent : Color.primary)
            }
            .disabled(!session.canVisitRecall && !session.isVisitingRecall)
            .accessibilityLabel(session.isVisitingRecall ? "回到阅读" : "跨篇回顾")
            .help(session.isVisitingRecall ? "回到阅读 (⇧⌘B)" : "跨篇回顾 (⇧⌘B)")
        }
        .hiddenOnBookshelf(!session.hasDocument)

        // Right side: display mode + highlight + search + translation inspector toggle.
        // Items stay mounted permanently (disabled instead of removed) so the toolbar layout
        // never jumps when a selection appears; on the bookshelf the whole group is hidden.
        ToolbarItemGroup(placement: .primaryAction) {
            ReadingThemeButton(session: session)
                .disabled(!reading)

            Button {
                session.highlightSelection()
            } label: {
                Image(systemName: "highlighter")
                    .foregroundStyle(session.canHighlight ? .yellow : .secondary)
            }
            .disabled(!session.canHighlight || !reading)
            .accessibilityLabel("高亮选区")
            .help(shortcuts.helpText(session.highlightHelp, for: .highlightSelection))

            Button {
                session.toggleRegionCapture(read: session.readsNextRegion)
            } label: {
                Image(systemName: "rectangle.dashed")
                    .foregroundStyle(session.regionArmed ? BookmarkInk.accent : .primary)
            }
            .disabled(!session.canCaptureRegion || !reading)
            .accessibilityLabel(session.regionArmed ? "取消框选" : "框选收藏")
            .help(session.regionArmed ? "取消框选 (Esc)" : "框选收藏 (R 或 ⌥ 拖动) · 框选读图 (⇧R)")
            .contextMenu {
                Button("框选读图 (⇧R)") { session.toggleRegionCapture(read: true) }
                Button("框选收藏 (R)") { session.toggleRegionCapture() }
            }

            Button {
                session.toggleSearch()
            } label: {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(session.isSearchVisible ? BookmarkInk.accent : .primary)
            }
            .disabled(!reading)
            .accessibilityLabel(session.isSearchVisible ? "关闭搜索" : "搜索")
            .help(session.isSearchVisible ? "关闭搜索" : "搜索 (⌘F)")

            Button {
                session.isTranslationInspectorVisible.toggle()
            } label: {
                Image(systemName: "character.bubble")
                    .foregroundStyle(session.isTranslationInspectorVisible ? BookmarkInk.accent : .primary)
            }
            .disabled(!reading)
            .accessibilityLabel("翻译面板")
            .help(shortcuts.helpText("翻译面板", for: .toggleInspector))
        }
        .hiddenOnBookshelf(!reading)
    }
}

private extension ToolbarContent {
    /// Hide (not remove) reader-only items on the bookshelf, where they could only sit there
    /// disabled. Removing them with `if` is what ReaderWindowView warns against: the window's
    /// NSToolbar is built empty and macOS doesn't reliably add the items back. A hidden item
    /// stays in the toolbar (NSToolbarItem.isHidden, macOS 15+); on 14 it shows disabled as before.
    @ToolbarContentBuilder
    func hiddenOnBookshelf(_ hidden: Bool) -> some ToolbarContent {
        if #available(macOS 15.0, *) {
            self.hidden(hidden)
        } else {
            self
        }
    }
}
