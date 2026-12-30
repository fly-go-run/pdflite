import AppKit
import SwiftUI

struct BookshelfCard: View {
    let recent: RecentFile
    var progress: DocumentRepository.ReadingProgress? = nil
    var compact = false
    /// The window is already opening a file. Clicking another card meanwhile would route the
    /// second open into a new window, so the card is inert until the first open settles.
    var isOpeningDocument: Bool = false
    let openAction: () -> Void
    let removeAction: () -> Void

    @State private var thumbnail: NSImage?
    @State private var isHovering = false

    private var hasTimestamp: Bool {
        recent.lastOpenedAt > Date(timeIntervalSince1970: 0)
    }

    private var progressPercent: Int? {
        progress?.fraction.map { Int(($0 * 100).rounded()) }
    }

    /// "3 分钟前 · 30%": the bar on the cover says roughly where, this says how far.
    private var metaLine: Text {
        let percent = progressPercent.map { Text("\($0)%") }
        guard hasTimestamp else { return percent ?? Text("") }
        let time = Text(recent.lastOpenedAt, format: .relative(presentation: .named))
        guard let percent else { return time }
        return time + Text(" · ") + percent
    }

    var body: some View {
        // A real Button (not onTapGesture) so the card is keyboard-focusable (Tab + Space/Return)
        // and reads as a proper element to VoiceOver.
        Button(action: openAction) {
            if compact {
                HStack(spacing: 16) {
                    cover
                    VStack(alignment: .leading, spacing: 8) {
                        Text(recent.shelfTitle).font(.body.weight(.medium))
                            .lineLimit(2).multilineTextAlignment(.leading)
                        HStack(spacing: 10) {
                            if let progress, progress.fraction != nil {
                                Text("读到第 \(progress.lastPage + 1) 页").fixedSize()
                            }
                            if hasTimestamp { Text(recent.lastOpenedAt, format: .relative(presentation: .named)) }
                        }
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .padding(.vertical, 12).padding(.trailing, 18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            } else {
                card
            }
        }
        .buttonStyle(.plain)
        .disabled(isOpeningDocument)
        .accessibilityLabel("打开 \(recent.shelfTitle)")
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.15)) {
                isHovering = hovering
            }
        }
        .contextMenu {
            Button("打开", action: openAction)
                .disabled(isOpeningDocument)
            Button("在 Finder 中显示") {
                NSWorkspace.shared.activateFileViewerSelecting([recent.url])
            }
            Divider()
            Button("从最近移除", role: .destructive, action: removeAction)
        }
        .task(id: recent.id) {
            let image = await ThumbnailCache.shared.thumbnail(for: recent.url)
            withAnimation(.easeIn(duration: 0.2)) {
                thumbnail = image
            }
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 6) {
            cover
            // Two lines, cut at the end: a paper title is read from its start, and a
            // middle cut used to keep the arXiv id while dropping the title.
            Text(recent.shelfTitle)
                .font(.system(size: 12))
                .lineLimit(2)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(.primary)
            if hasTimestamp || progressPercent != nil {
                metaLine
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .frame(width: 130, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var cover: some View {
        ZStack {
            if let thumbnail {
                Image(nsImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            } else {
                Rectangle()
                    .fill(Color(nsColor: .controlBackgroundColor))
                Image(systemName: "doc.richtext")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(width: compact ? 54 : 130, height: compact ? 70 : 170)
        .overlay(alignment: .bottom) {
            if let fraction = progress?.fraction {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Rectangle()
                            .fill(Color.primary.opacity(0.12))
                        Rectangle()
                            .fill(Color.accentColor.opacity(0.85))
                            .frame(width: max(4, geo.size.width * fraction))
                    }
                }
                .frame(height: 3)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .shadow(
            color: Color.black.opacity(isHovering ? 0.18 : 0.08),
            radius: isHovering ? 8 : 3,
            y: isHovering ? 4 : 2
        )
        .offset(y: isHovering ? -2 : 0)
    }
}
