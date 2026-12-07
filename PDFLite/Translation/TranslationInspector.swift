import AppKit
import PDFKit
import SwiftUI

/// Right-side translation inspector. Minimal, editorial layout designed to keep the prose front
/// and center with generous whitespace:
/// - No redundant "翻译" header bar (the active toolbar button already identifies the panel).
/// - Single top row combining page reference on the left and icon-only actions on the right
///   (Cancel sits in the exact same slot while streaming — no separate status bar).
/// - Two-line muted source quote with a thin left bar so the reader confirms at a glance which
///   span was translated; clicking expands/collapses the full source text.
/// - 15pt Chinese body with ~1.8× line height and clean paragraph separation.
/// - Intentional quiet whitespace below (per SYSTEM_DESIGN §3.9: no history list clutter).
struct TranslationInspector: View {
    @Bindable var session: DocumentSession
    @State private var isSourceExpanded = false
    @State private var copiedCurrent = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if session.isSelectionTooLong {
                    tooLongBanner
                }

                if let translation = session.translation.current {
                    translationContent(translation)
                } else {
                    emptyState
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
        }
        .onChange(of: session.translation.current?.startedAt) { _, _ in
            isSourceExpanded = false
            copiedCurrent = false
        }
    }

    // MARK: - Active Translation

    private func translationContent(_ translation: TranslationOutput) -> some View {
        let isCurrentSelection = session.translationMatchingCurrentSelection != nil
        return VStack(alignment: .leading, spacing: 14) {
            topActionRow(translation: translation, isCurrentSelection: isCurrentSelection)
            sourceQuote(translation)

            if let error = translation.errorMessage {
                errorBody(error: error, errorKind: translation.errorKind)
            } else {
                proseBody(text: translation.partial, isStreaming: translation.isStreaming)
            }
        }
    }

    private func topActionRow(translation: TranslationOutput, isCurrentSelection: Bool) -> some View {
        HStack(spacing: 6) {
            if let pageIndex = translation.pageIndex {
                Button {
                    session.goToPage(pageIndex)
                } label: {
                    Text("第 \(pageIndex + 1) 页")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .buttonStyle(.plain)
                .help("跳转到第 \(pageIndex + 1) 页")
            } else {
                Text(isCurrentSelection ? "当前选区" : "最近翻译")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            if !translation.isStreaming && translation.fromCache && translation.errorMessage == nil {
                Circle()
                    .fill(Color.green.opacity(0.65))
                    .frame(width: 5, height: 5)
                    .help("命中本地翻译缓存")
            }

            Spacer()

            if translation.isStreaming {
                InspectorActionIcon(
                    systemName: "stop.circle",
                    helpText: "取消翻译",
                    action: { session.cancelTranslation() }
                )
            } else if !translation.partial.isEmpty && translation.errorMessage == nil {
                if isCurrentSelection && session.canHighlight {
                    InspectorActionIcon(
                        systemName: "highlighter",
                        helpText: "高亮当前选区并绑定此译文",
                        action: { session.highlightSelection() }
                    )
                }

                InspectorActionIcon(
                    systemName: copiedCurrent ? "checkmark" : "doc.on.doc",
                    tint: copiedCurrent ? .green : nil,
                    helpText: copiedCurrent ? "已复制译文" : "复制译文",
                    action: {
                        copyToPasteboard(translation.partial)
                        copiedCurrent = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                            copiedCurrent = false
                        }
                    }
                )

                if session.translation.canRetranslate {
                    InspectorActionIcon(
                        systemName: "arrow.clockwise",
                        helpText: "重新翻译（忽略缓存并更新）",
                        action: { session.retranslateCurrent() }
                    )
                }
            }
        }
    }

    private func sourceQuote(_ translation: TranslationOutput) -> some View {
        let displaySource = translation.cleanedText.isEmpty ? translation.sourceText : translation.cleanedText
        return HStack(alignment: .top, spacing: 9) {
            RoundedRectangle(cornerRadius: 1)
                .fill(Color.primary.opacity(0.14))
                .frame(width: 2)

            Text(displaySource)
                .font(.system(size: 12))
                .lineSpacing(3.5)
                .foregroundStyle(.secondary)
                .lineLimit(isSourceExpanded ? nil : 2)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.15)) {
                isSourceExpanded.toggle()
            }
        }
        .help(isSourceExpanded ? "点击收起原文" : "点击展开完整原文")
    }

    private func proseBody(text: String, isStreaming: Bool) -> some View {
        let paragraphs = text
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        return VStack(alignment: .leading, spacing: 14) {
            if paragraphs.isEmpty && isStreaming {
                StreamingCursorText(prefix: "")
            } else {
                ForEach(Array(paragraphs.enumerated()), id: \.offset) { index, paragraph in
                    if isStreaming && index == paragraphs.count - 1 {
                        StreamingCursorText(prefix: paragraph)
                    } else {
                        Text(paragraph)
                            .font(.system(size: 15))
                            .lineSpacing(8.5)
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .padding(.top, 2)
    }

    private func errorBody(error: String, errorKind: TranslationErrorKind?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(error)
                .font(.system(size: 13))
                .lineSpacing(4)
                .foregroundStyle(.red)
                .textSelection(.enabled)
            HStack(spacing: 8) {
                if errorKind == .needsConfiguration {
                    Button {
                        SettingsWindow.open(tab: .translation)
                    } label: {
                        Label("打开设置", systemImage: "gearshape")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .help("打开设置 → 翻译，填写 DeepSeek API Key")
                }
                if session.translation.canRetry {
                    Button {
                        session.retryTranslation()
                    } label: {
                        Label("重试", systemImage: "arrow.clockwise")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    private var tooLongBanner: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 12))
                .foregroundStyle(.orange)
                .padding(.top, 1)
            Text(SelectionLimits.tooLongMessage(for: "翻译"))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "character.bubble")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.quaternary)
            Text("选中正文后点击「翻译」")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
            Text("拖拽左侧边缘可调节面板宽度")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 56)
    }

    private func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }
}

/// Inline streaming cursor appended directly at the end of the last paragraph so streaming needs
/// no separate status row and causes zero layout shift when it finishes.
private struct StreamingCursorText: View {
    let prefix: String

    var body: some View {
        (Text(prefix)
            .font(.system(size: 15))
            .foregroundColor(.primary)
        + Text(prefix.isEmpty ? "▎" : " ▎")
            .font(.system(size: 14))
            .foregroundColor(.accentColor.opacity(0.75)))
            .lineSpacing(8.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct InspectorActionIcon: View {
    let systemName: String
    var tint: Color? = nil
    let helpText: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12))
                .foregroundStyle(tint ?? (isHovering ? Color.primary : Color.secondary))
                .frame(width: 24, height: 22)
                .background(
                    isHovering ? Color.primary.opacity(0.06) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(helpText)
    }
}
