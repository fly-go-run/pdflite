import SwiftUI

/// SwiftUI content of the NSPanel that sits next to the user's text selection. Two modes:
/// - When the right-side translation Inspector is *closed*, the panel shows action buttons with
///   labels and a single-line streaming preview (so the user gets feedback without opening the
///   inspector).
/// - When the Inspector is *open*, the panel collapses to icon-only buttons and skips the
///   preview entirely — duplicating the streaming body next to the selection while it's already
///   showing in the Inspector is just visual noise (per Gemini review + §3.9).
/// An oversized selection (`SelectionLimits`) replaces the whole action row with a one-line hint:
/// translate and highlight are refused for it, and copy is dropped too because the snapshot holds
/// no text for it (⌘C in the PDF view still copies the real selection).
struct SelectionFloatingView: View {
    let translation: TranslationOutput?
    let figureReference: FigureReference?
    let inspectorOpen: Bool
    let isSelectionTooLong: Bool
    let onTranslate: () -> Void
    let onHighlight: () -> Void
    let onCopy: () -> Void
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onOpenSettings: () -> Void
    let onJumpToFigure: () -> Void

    var body: some View {
        Group {
            if isSelectionTooLong {
                tooLongHint
            } else {
                actions
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        // Opaque, like a system menu: any material over a white page mixes into flat gray, and
        // its vibrancy washes the labels out to gray as well. White in light mode, dark gray in
        // dark mode; the hairline and the panel's shadow lift it off the page.
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5))
        // Leading-aligned so the card's left edge is the panel's, which the controller puts at
        // the selection's start.
        .frame(
            minWidth: inspectorOpen ? 130 : 220,
            idealWidth: inspectorOpen ? 180 : 300,
            maxWidth: inspectorOpen ? 240 : 330,
            alignment: .leading
        )
    }

    /// One line, no buttons. The compact (Inspector open) card is only ~180pt wide, so it gets
    /// the short wording; the Inspector itself carries the full sentence with the limit.
    private var tooLongHint: some View {
        Text(inspectorOpen ? "选区过长，请缩小范围" : "选区过长（超过约 \(SelectionLimits.maxCharacters) 字），请缩小范围")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
            .help(SelectionLimits.tooLongMessage(for: "翻译"))
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 7) {
            if !inspectorOpen, let translation, shouldShowPreview(translation) {
                preview(for: translation)
                Divider().opacity(0.55)
            }
            HStack(spacing: 3) {
                if let figureReference {
                    // Figure preview always carries its label — an icon alone wouldn't say "Fig 3".
                    actionButton(
                        systemName: "eye",
                        title: "预览 \(figureReference.canonicalLabel)",
                        helpText: "悬浮预览 \(figureReference.canonicalLabel)（预览窗内可固定对照或跳转）",
                        action: onJumpToFigure,
                        forceLabel: true
                    )
                    Divider().frame(height: 14)
                }
                actionButton(systemName: "character.bubble", title: "翻译",
                             helpText: "翻译", action: onTranslate)
                actionButton(systemName: "highlighter", title: "高亮",
                             helpText: "高亮", action: onHighlight)
                actionButton(systemName: "doc.on.doc", title: "复制",
                             helpText: "复制", action: onCopy)
                if translation?.isStreaming == true {
                    Divider().frame(height: 14)
                    actionButton(systemName: "stop.circle", title: "取消",
                                 helpText: "取消翻译", action: onCancel)
                }
                if translation?.errorMessage != nil {
                    Divider().frame(height: 14)
                    actionButton(systemName: "arrow.clockwise", title: "重试",
                                 helpText: "重试翻译", action: onRetry)
                }
            }
        }
    }

    private func actionButton(
        systemName: String,
        title: String,
        helpText: String,
        action: @escaping () -> Void,
        forceLabel: Bool = false
    ) -> some View {
        let showLabel = forceLabel || !inspectorOpen
        return Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemName)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                if showLabel {
                    Text(title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, showLabel ? 7 : 5)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(CardActionButtonStyle())
        .help(helpText)
    }

    private func shouldShowPreview(_ translation: TranslationOutput) -> Bool {
        if translation.errorMessage != nil { return true }
        if translation.isStreaming { return true }
        return false
    }

    @ViewBuilder
    private func preview(for translation: TranslationOutput) -> some View {
        if translation.errorKind == .needsConfiguration, let error = translation.errorMessage {
            // Message and fix side by side on one row: the button used to be missing because
            // the multi-line message pushed everything else out of the card.
            HStack(spacing: 8) {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("打开设置", action: onOpenSettings)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("打开设置 → 翻译，填写 DeepSeek API Key")
            }
        } else if let error = translation.errorMessage {
            Text(error)
                .font(.system(size: 11))
                .foregroundStyle(.red)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Text(translation.partial.isEmpty ? "翻译中…" : translation.partial)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// Plain button with the menu-style feedback the card lacked: a faint fill on hover, a
/// stronger one while pressed.
private struct CardActionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        CardActionButtonBody(configuration: configuration)
    }
}

private struct CardActionButtonBody: View {
    let configuration: ButtonStyleConfiguration
    @State private var isHovering = false

    var body: some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.12 : (isHovering ? 0.06 : 0)))
            )
            .onHover { isHovering = $0 }
    }
}
