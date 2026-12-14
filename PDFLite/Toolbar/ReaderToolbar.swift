import PDFKit
import SwiftUI

/// Reader toolbar items, attached via `.toolbar { ReaderToolbar(...) }` so they live in the
/// macOS title bar (single-row with `.windowToolbarStyle(.unified)`). Page navigation and
/// zoom live in `PDFFloatingBar` at the bottom of the document column instead — keeping
/// them in `.primaryAction` made them straddle the detail/inspector boundary when the
/// translation inspector was open.
struct ReaderToolbar: ToolbarContent {
    @Bindable var session: DocumentSession
    private let shortcuts = AppShortcuts.shared

    var body: some ToolbarContent {
        // Left side: home + back/forward. Sidebar toggle is provided automatically by
        // NavigationSplitView at the leading edge of the toolbar.
        ToolbarItemGroup(placement: .navigation) {
            Button {
                session.closeDocument()
            } label: {
                Image(systemName: "house")
            }
            .disabled(!session.hasDocument)
            .accessibilityLabel("回到书架")
            .help("回到书架 (⇧⌘H)")

            Button {
                session.goBack()
            } label: {
                Image(systemName: "chevron.backward")
            }
            .disabled(!session.navigation.canGoBack)
            .help(shortcuts.helpText("后退", for: .goBack))

            Button {
                session.goForward()
            } label: {
                Image(systemName: "chevron.forward")
            }
            .disabled(!session.navigation.canGoForward)
            .help(shortcuts.helpText("前进", for: .goForward))
        }
        .hiddenOnBookshelf(!session.hasDocument)

        // Right side: display mode + highlight + search + translation inspector toggle.
        // Items stay mounted permanently (disabled instead of removed) so the toolbar layout
        // never jumps when a selection appears; on the bookshelf the whole group is hidden.
        ToolbarItemGroup(placement: .primaryAction) {
            Picker("", selection: $session.layoutSelection) {
                Image(systemName: "doc.text").accessibilityLabel("单页连续").tag(ReaderLayoutSelection.singlePageContinuous)
                Image(systemName: "rectangle.split.2x1").accessibilityLabel("双页连续").tag(ReaderLayoutSelection.twoUpContinuous)
                Image(systemName: "square.grid.3x3").accessibilityLabel("多栏总览").tag(ReaderLayoutSelection.multiColumn)
            }
            .pickerStyle(.segmented)
            .frame(width: 118)
            .disabled(!session.hasDocument)
            .help("显示模式（缩小页面也可自动进入多栏总览）")

            ReadingThemeButton(session: session)
                .disabled(!session.hasDocument)

            Button {
                session.highlightSelection()
            } label: {
                Image(systemName: "highlighter")
                    .foregroundStyle(session.canHighlight ? .yellow : .secondary)
            }
            .disabled(!session.canHighlight)
            .help(shortcuts.helpText(session.highlightHelp, for: .highlightSelection))

            Button {
                session.toggleSearch()
            } label: {
                Image(systemName: "magnifyingglass")
            }
            .disabled(!session.hasDocument)
            .accessibilityLabel("搜索")
            .help("搜索 (⌘F)")

            Button {
                session.isTranslationInspectorVisible.toggle()
            } label: {
                Image(systemName: "character.bubble")
                    .foregroundStyle(session.isTranslationInspectorVisible ? Color.accentColor : .primary)
            }
            .disabled(!session.hasDocument)
            .accessibilityLabel("翻译面板")
            .help(shortcuts.helpText("翻译面板", for: .toggleInspector))
        }
        .hiddenOnBookshelf(!session.hasDocument)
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
