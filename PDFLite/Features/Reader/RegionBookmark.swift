import PDFKit
import SwiftUI

struct RegionThumbnail: View {
    let session: DocumentSession
    let item: HighlightItem
    let height: CGFloat
    var alignment: Alignment = .leading
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                Label(item.displayText, systemImage: "viewfinder")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: height, alignment: alignment)
        .accessibilityLabel("\(item.pageLabel)，\(item.displayText)")
        .task(id: item.anchorRect) {
            await Task.yield()
            guard !Task.isCancelled else { return }
            image = session.regionImage(item, limit: 480)
        }
    }
}

extension DocumentSession {
    func regionImage(_ item: HighlightItem, limit: CGFloat) -> NSImage? {
        guard item.isRegion, let page = document?.page(at: item.pageIndex), let rect = item.anchorRect else { return nil }
        return FigurePreviewService.renderRegion(rect, of: page, maxDimension: limit)
    }

    func copyRegion(_ item: HighlightItem) {
        guard let image = regionImage(item, limit: 2400) else {
            notices.post(.transient("无法生成区域图片"))
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
    }
}

struct RegionFeedback: View {
    let session: DocumentSession
    var body: some View {
        Group {
            if session.regionArmed {
                HStack(spacing: 12) {
                    Label(session.readsNextRegion ? "框选后预览图片" : "拖动框选，松手收藏", systemImage: "rectangle.dashed")
                    Button(session.readsNextRegion ? "改为收藏" : "改为读图") {
                        session.toggleRegionCapture(read: !session.readsNextRegion)
                    }
                    .disabled(session.readsNextRegion && !session.canCaptureRegion)
                    Button("取消") { session.toggleRegionCapture(read: session.readsNextRegion) }
                }
            } else if let feedback = session.regionFeedback {
                HStack(spacing: 12) {
                    Label(feedback.previous == nil ? "已收藏区域" : "已调整范围", systemImage: "checkmark")
                    Button("读图") {
                        if let item = session.highlights.first(where: { $0.id == feedback.groupID }) {
                            session.inspectRegion(item)
                        }
                    }
                    Button("调整") { session.editRegion(id: feedback.groupID) }
                    Button("撤销") { session.undoRegion() }.help("撤销 (⌘Z)")
                }
                .task(id: feedback.id) {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    if session.regionFeedback?.id == feedback.id { session.regionFeedback = nil }
                }
            }
        }
        .font(.callout)
        .buttonStyle(.link)
        .padding(.horizontal, 15)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
        .overlay(Capsule().strokeBorder(.primary.opacity(0.10), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.12), radius: 4, y: 1)
    }
}
