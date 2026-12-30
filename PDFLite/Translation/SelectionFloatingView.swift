import SwiftUI

/// Keep the same text actions when the Inspector opens. Only the inline preview goes away.
struct SelectionFloatingView: View {
    let translation: TranslationOutput?
    let figureReference: FigureReference?
    let inspectorOpen: Bool
    let isSelectionTooLong: Bool
    let onTranslate: () -> Void
    let onMark: () -> Void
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
        .padding(3)
        .fixedSize()
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5))
    }

    private var tooLongHint: some View {
        Text(inspectorOpen ? "选区过长，请缩小范围" : "选区过长（超过约 \(SelectionLimits.maxCharacters) 字），请缩小范围")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(height: 26)
            .padding(.horizontal, 9)
            .help(SelectionLimits.tooLongMessage(for: "翻译"))
    }

    private var actions: some View {
        VStack(spacing: 3) {
            if !inspectorOpen, let translation, translation.isStreaming || translation.errorMessage != nil {
                preview(for: translation)
                    .frame(width: 272)
                    .padding(.horizontal, 9)
                    .padding(.top, 5)
                    .padding(.bottom, 3)
                Divider().opacity(0.55).frame(width: 272)
            }
            HStack(spacing: 0) {
                if let figureReference {
                    actionButton(figureReference.shortLabel,
                                 helpText: "预览 \(figureReference.canonicalLabel)（可固定对照或跳转）",
                                 action: onJumpToFigure)
                    Divider().frame(height: 14)
                }
                actionButton("翻译", helpText: "翻译", action: onTranslate)
                actionButton("标记",
                             helpText: AppShortcuts.shared.helpText("存到页边，保留正文原色", for: .markSelection),
                             action: onMark)
                actionButton("高亮", helpText: "高亮", action: onHighlight)
                actionButton("复制", helpText: "复制", action: onCopy)
                if translation?.errorMessage != nil {
                    Divider().frame(height: 14)
                    actionButton("重试", helpText: "重试翻译", action: onRetry)
                } else if translation?.isStreaming == true {
                    Divider().frame(height: 14)
                    actionButton("取消", helpText: "取消翻译", action: onCancel)
                }
            }
        }
    }

    private func actionButton(_ title: String, helpText: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13))
                .lineLimit(1)
                .padding(.horizontal, 9)
                .frame(minWidth: 45, minHeight: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(CardActionButtonStyle())
        .help(helpText)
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        configuration.label
            .foregroundStyle(Color.primary.opacity(isHovering || configuration.isPressed ? 1 : 0.88))
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.12 : (isHovering ? 0.07 : 0)))
            )
            .animation(reduceMotion ? nil : .easeOut(duration: 0.11), value: isHovering)
            .onHover { isHovering = $0 }
    }
}
