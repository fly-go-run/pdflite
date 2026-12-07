import SwiftUI

/// Sidebar list of the current document's highlights, ordered top-to-bottom by page, with a
/// one-click Markdown export footer.
struct AnnotationsSidebar: View {
    @Bindable var session: DocumentSession
    @State private var includeTranslations = true
    @State private var copiedFeedback = false

    private var hasAnyTranslation: Bool {
        session.highlights.contains(where: \.hasTranslation)
    }

    var body: some View {
        VStack(spacing: 0) {
            if session.highlights.isEmpty {
                emptyState
            } else {
                List {
                    ForEach(session.highlights) { item in
                        HighlightRow(
                            item: item,
                            onJump: { session.jumpToHighlight(item) },
                            onShowTranslation: { session.showHighlightTranslationInInspector(item) },
                            onTranslate: { session.translateHighlight(groupId: item.groupId) },
                            onCopy: { session.copyAnnotationText(groupId: item.groupId) },
                            onDelete: { session.deleteAnnotation(groupId: item.groupId) }
                        )
                    }
                }
                .listStyle(.sidebar)

                Divider()
                exportFooter
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "highlighter")
                .font(.title2)
                .foregroundStyle(.tertiary)
            Text("还没有高亮标注")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text("选中正文后点击浮卡上的「高亮」即可保存")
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
            .help("按页码顺序复制全部高亮为 Markdown")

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
    let onJump: () -> Void
    let onShowTranslation: () -> Void
    let onTranslate: () -> Void
    let onCopy: () -> Void
    let onDelete: () -> Void

    var body: some View {
        Button(action: onJump) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color.yellow.opacity(0.85))
                        .frame(width: 6, height: 6)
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

                Text(item.cleanedText)
                    .font(.system(size: 12))
                    .foregroundStyle(.primary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if let translation = item.translationText, !translation.isEmpty {
                    Text(translation)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("跳转到原文", action: onJump)
            if item.hasTranslation {
                Button("在面板中查看译文", action: onShowTranslation)
            } else {
                Button("翻译此高亮", action: onTranslate)
            }
            Button("复制原文", action: onCopy)
            Divider()
            Button("删除高亮", role: .destructive, action: onDelete)
        }
    }
}
