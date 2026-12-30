import PDFKit
import SwiftUI

struct FigureReadingPanel: View {
    let session: DocumentSession
    let reading: FigureReading
    @State private var leading = false

    var body: some View {
        GeometryReader { area in
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Text("第 \(reading.pageIndex + 1) 页").foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    if !saved && session.canCaptureRegion {
                        Button {
                            session.saveRegion(pageIndex: reading.pageIndex, rect: reading.rect)
                        } label: { Label("收藏", systemImage: "bookmark") }
                    } else if saved {
                        Image(systemName: "bookmark.fill").accessibilityLabel("已收藏")
                    }
                    Button { leading.toggle() } label: {
                        Image(systemName: leading ? "arrow.right.to.line" : "arrow.left.to.line")
                    }.help("移到另一侧")
                    Button { session.figureReading = nil } label: {
                        Image(systemName: "xmark").frame(width: 20, height: 20)
                    }.help("关闭读图 (Esc)").accessibilityLabel("关闭读图")
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 15)
                .frame(height: 40)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 13) {
                        Button { reading.enlarged = true } label: {
                            preview.frame(maxWidth: .infinity, maxHeight: min(260, area.size.height * 0.35))
                        }
                        .buttonStyle(.plain)
                        .help("放大查看框内原图")
                        .accessibilityLabel("放大查看框内原图")
                        controls
                        if let message = reading.error {
                            Text(message).foregroundStyle(.secondary)
                            Button("打开翻译设置") { SettingsWindow.open(tab: .translation) }
                                .buttonStyle(.link)
                        }
                        if !reading.answer.text.isEmpty {
                            Divider()
                            HStack {
                                Text("模型\(reading.mode?.rawValue ?? "回答")").foregroundStyle(.secondary)
                                Spacer()
                                Button("复制") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(reading.answer.text, forType: .string)
                                }.buttonStyle(.link)
                            }
                            Text(linkedAnswer)
                                .font(.system(size: 15))
                                .lineSpacing(6)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .environment(\.openURL, OpenURLAction { url in
                                    if url.scheme == "figure", let id = Int(url.lastPathComponent),
                                       reading.answer.anchors.indices.contains(id) {
                                        reading.selected = reading.selected == id ? nil : id
                                    }
                                    return .handled
                                })
                            if !reading.answer.anchors.isEmpty {
                                Text("点蓝字核对图中位置。模型定位可能有偏差。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(16)
                }
            }
            .frame(width: min(370, max(0, area.size.width - 24)))
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 13))
            .clipShape(RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(.primary.opacity(0.13)))
            .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: leading ? .topLeading : .topTrailing)
            .overlay {
                if reading.enlarged {
                    ZStack(alignment: .topTrailing) {
                        Color.black.opacity(0.64)
                        preview.padding(36).frame(maxWidth: .infinity, maxHeight: .infinity)
                        Button("关闭") { reading.enlarged = false }.padding(10)
                    }
                    .onTapGesture { reading.enlarged = false }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: ConfigLoader.configChangedNotification)) { _ in
            reading.refreshDestination()
        }
    }

    private var saved: Bool {
        session.highlights.contains { $0.isRegion && $0.pageIndex == reading.pageIndex && $0.anchorRect == reading.rect }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let destination = reading.destination {
                Text("只发送上图至 \(destination)")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("请在翻译设置中配置支持图片的 HTTPS 服务。")
                    .foregroundStyle(.secondary)
                if reading.error == nil {
                    Button("打开翻译设置") { SettingsWindow.open(tab: .translation) }.buttonStyle(.link)
                }
            }
            if reading.streaming {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("正在\(reading.mode?.rawValue ?? "读图")…")
                    Spacer()
                    Button("停止") { reading.stop() }
                }
            } else {
                HStack {
                    ForEach(FigureTask.allCases, id: \.self) { action in
                        Button("发送并\(action.rawValue)") {
                            reading.send(action)
                        }
                        .disabled(reading.destination == nil)
                    }
                }
            }
        }
    }

    private var preview: some View {
        Image(decorative: reading.image, scale: 1)
            .resizable().interpolation(.high).scaledToFit()
            .overlay {
                FigureLocator(rect: reading.selectedRect)
            }
    }

    private var linkedAnswer: AttributedString {
        var text = AttributedString(reading.answer.text)
        for (index, anchor) in reading.answer.anchors.enumerated() {
            guard let range = text.range(of: anchor.phrase) else { continue }
            text[range].link = URL(string: "figure://point/\(index)")
        }
        return text
    }
}

private struct FigureLocator: View {
    let rect: CGRect?
    var body: some View {
        if let r = rect {
            GeometryReader { geo in
                RoundedRectangle(cornerRadius: 3)
                    .fill(.orange.opacity(0.15))
                    .strokeBorder(.orange, lineWidth: 2)
                    .frame(width: geo.size.width * r.width, height: geo.size.height * r.height)
                    .position(x: geo.size.width * r.midX, y: geo.size.height * r.midY)
            }.allowsHitTesting(false)
        }
    }
}

/// The rendered crop and PDFView's converted rectangle both use display
/// orientation. Never add a PDFAnnotation for an estimated model location.
struct FigureReadingOutline: View {
    let session: DocumentSession
    let reading: FigureReading

    var body: some View {
        GeometryReader { _ in
            if !session.isViewportScrolling, !session.isViewportZooming,
               session.annotationReview == nil, let view = session.pdfView,
               let page = session.document?.page(at: reading.pageIndex) {
                let _ = session.scaleFactor
                let _ = session.currentPageIndex
                let area = view.convert(reading.rect, from: page).standardized
                if area.intersects(view.bounds) {
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(.blue.opacity(0.7), lineWidth: 1.5)
                        .overlay { FigureLocator(rect: reading.selectedRect) }
                        .frame(width: area.width, height: area.height)
                        .position(x: area.midX - view.bounds.minX,
                                  y: view.isFlipped ? area.midY - view.bounds.minY : view.bounds.maxY - area.midY)
                }
            }
        }
        .clipped()
        .allowsHitTesting(false)
    }
}
