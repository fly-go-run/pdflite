import SwiftUI

extension ReaderLayoutSelection {
    var displayLabel: String {
        switch self {
        case .singlePageContinuous: "单页"
        case .twoUpContinuous: "双页"
        case .multiColumn: "总览"
        }
    }

    var displayIcon: String {
        switch self {
        case .singlePageContinuous: "doc.text"
        case .twoUpContinuous: "rectangle.split.2x1"
        case .multiColumn: "square.grid.3x3"
        }
    }
}

struct ReadingThemeButton: View {
    let session: DocumentSession
    @State private var presented = false

    var body: some View {
        let theme = session.readerSettings.readingTheme
        let layout = session.layoutSelection
        Button {
            presented.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: layout.displayIcon).frame(width: 17)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(presented || theme != .original ? BookmarkInk.accent : Color.primary)
        }
        .accessibilityLabel("阅读显示")
        .accessibilityValue("\(layout.displayLabel)，\(theme.label)，页边书签\(session.readerSettings.bookmarkVisibility.label)")
        .help("阅读显示（页面布局、页边书签和阅读主题）")
        .popover(isPresented: $presented, arrowEdge: .bottom) {
            ReadingThemePanel(session: session)
        }
        .onChange(of: session.hasDocument && !session.isVisitingRecall) { _, reading in
            if !reading { presented = false }
        }
    }
}

struct ReadingThemePanel: View {
    @Bindable var session: DocumentSession

    var body: some View {
        @Bindable var settings = session.readerSettings
        let appearance = settings.pageAppearance
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Text("页面布局").fontWeight(.semibold)
                Spacer(minLength: 0)
                Picker("页面布局", selection: $session.layoutSelection) {
                    ForEach([ReaderLayoutSelection.singlePageContinuous, .twoUpContinuous, .multiColumn], id: \.self) { layout in
                        Text(layout.displayLabel).tag(layout)
                    }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                .help("切换单页连续、双页连续或多栏总览")
            }
            HStack(spacing: 10) {
                Text("页边书签").fontWeight(.semibold)
                Spacer(minLength: 0)
                Picker("页边书签", selection: $settings.bookmarkVisibility) {
                    ForEach(BookmarkVisibility.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                .help("静止时保留细痕或完全隐去。移近右侧书口展开，按 B 浏览本篇标注")
                .accessibilityHint("移近右侧书口展开，按 B 浏览本篇标注")
            }
            Divider()
            HStack {
                Text("阅读主题").fontWeight(.semibold)
                Spacer()
                if settings.themes.automatic {
                    Text(settings.isDarkAppearance ? "深色外观" : "浅色外观")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 12) {
                ForEach(ReadingTheme.allCases) { theme in
                    swatch(theme, selected: theme == appearance.theme)
                }
            }
            Divider()
            VStack(spacing: 4) {
                HStack {
                    Text("页面调暗")
                    Spacer()
                    Text("\(appearance.dim)%").monospacedDigit().foregroundStyle(.secondary)
                }
                Slider(value: Binding(
                    get: { Double(appearance.dim) },
                    set: { settings.themes.setDim(Int($0.rounded()), for: appearance.theme) }
                ), in: 0...Double(PageAppearance.dimRange.upperBound))
                .accessibilityLabel("页面调暗")
                .accessibilityValue("\(appearance.dim)%")
            }
            .disabled(appearance.theme == .original)
            Button {
                session.isPreviewingOriginal = false
            } label: {
                Label("按住看原色", systemImage: "eye")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(OriginalPreviewStyle(previewing: $session.isPreviewingOriginal))
            .accessibilityAction { settings.toggleOriginal() }
            .disabled(appearance.theme == .original)
            .opacity(appearance.theme == .original ? 0.45 : 1)
            .help(AppShortcuts.shared.helpText("切换原色与阅读主题", for: .toggleOriginal))
        }
        .padding(16)
        .frame(width: 276)
        .onDisappear { session.isPreviewingOriginal = false }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            session.isPreviewingOriginal = false
        }
    }

    private func swatch(_ theme: ReadingTheme, selected: Bool) -> some View {
        Button {
            session.readerSettings.readingTheme = theme
        } label: {
            VStack(spacing: 8) {
                Text("Aa")
                    .font(.system(size: 23, design: .serif))
                    .foregroundStyle(Color(nsColor: theme.text))
                    .frame(maxWidth: .infinity, minHeight: 45)
                    .background(Color(nsColor: theme.paper), in: RoundedRectangle(cornerRadius: 8))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.14))
                        if selected {
                            RoundedRectangle(cornerRadius: 11)
                                .stroke(BookmarkInk.accent, lineWidth: 1.5)
                                .padding(-3)
                        }
                    }
                Text(theme.label)
                    .font(.callout)
                    .fontWeight(selected ? .semibold : .regular)
                    .foregroundStyle(selected ? BookmarkInk.accent : Color.primary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(theme.label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct OriginalPreviewStyle: ButtonStyle {
    @Binding var previewing: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.vertical, 7)
            .background(.primary.opacity(configuration.isPressed ? 0.19 : 0.09),
                        in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
            .onChange(of: configuration.isPressed) { _, pressed in previewing = pressed }
    }
}
