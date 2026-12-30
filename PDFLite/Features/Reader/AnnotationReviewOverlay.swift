import PDFKit
import SwiftUI

/// Reveal from the tab without animating the PDFView's size or its scale factor.
private struct ReviewAperture: Shape {
    let amount: CGFloat
    let anchorY: CGFloat

    func path(in rect: CGRect) -> Path {
        let y = min(rect.height, max(0, anchorY))
        let frame = CGRect(x: rect.width * (1 - amount), y: y * (1 - amount),
                           width: rect.width * amount, height: rect.height * amount)
        return RoundedRectangle(cornerRadius: 10 * (1 - amount)).path(in: frame)
    }
}

private struct ReviewReveal: ViewModifier, Animatable {
    nonisolated var amount: CGFloat
    let anchorY: CGFloat
    nonisolated var animatableData: CGFloat {
        get { amount }
        set { amount = newValue }
    }
    func body(content: Content) -> some View {
        content.clipShape(ReviewAperture(amount: amount, anchorY: anchorY))
    }
}

/// The detail column keeps its reader mounted. Only an explicit jump changes its viewport.
struct AnnotationReviewOverlay: View {
    let session: DocumentSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let barHeight: CGFloat = 40

    private var reveal: AnyTransition {
        if reduceMotion { return .identity }
        guard let anchor = session.annotationReview?.bookmark?.anchorY else { return .opacity }
        return .modifier(active: ReviewReveal(amount: 0, anchorY: anchor),
                         identity: ReviewReveal(amount: 1, anchorY: anchor))
    }

    var body: some View {
        ZStack {
            if let index = session.reviewIndex, let document = session.document {
                let items = session.reviewItems
                let item = items[index]
                VStack(spacing: 0) {
                    if session.regionDraft != nil {
                        HStack {
                            Text("调整范围")
                            Spacer()
                            Button("取消") { session.regionDraft = nil }
                            Button("完成") { session.finishRegionEdit() }
                                .buttonStyle(.borderedProminent)
                        }
                        .disabled(session.regionWritePending)
                        .padding(.horizontal, 14)
                        .frame(height: barHeight)
                    } else if let review = session.annotationReview, review.momentary, let bookmark = review.bookmark {
                        HStack(spacing: 8) {
                            ViewThatFits(in: .horizontal) {
                                Label("松开\(session.reviewReturnTitle)", systemImage: "arrow.uturn.backward")
                                Text("松开\(session.reviewReturnTitle)")
                                Text("松开返回")
                            }
                            .foregroundStyle(BookmarkInk.accent)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            if items.count > 1 {
                                counter(index, count: items.count).fixedSize()
                            }
                            ViewThatFits(in: .horizontal) {
                                if items.count > 1 {
                                    HStack(spacing: 12) {
                                        Text(bookmark.trigger == .pull ? "上下滑动切换" : "↑ ↓ 切换")
                                        Text(item.pageLabel)
                                    }
                                }
                                Text(item.pageLabel)
                            }
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .padding(.horizontal, 16)
                        .frame(height: barHeight)
                    } else {
                        controls(item, index: index, items: items)
                            .font(.system(size: 12))
                            .lineLimit(1)
                    }
                    Divider()
                    ReviewDocument(session: session, document: document, item: item, appearance: session.pageAppearance)
                        .accessibilityLabel("标注上下文，\(item.pageLabel)")
                }
                .background(Color(nsColor: .windowBackgroundColor))
                .transition(reveal)
                .zIndex(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? nil : .timingCurve(0.28, 0.68, 0.26, 1,
                    duration: session.annotationReview == nil ? 0.19 : 0.29), value: session.annotationReview != nil)
    }

    // Equal side widths keep the arrows stationary as the actions and page labels change.
    private func controls(_ item: HighlightItem, index: Int, items: [HighlightItem]) -> some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let compact = width < 460
            let inset: CGFloat = width < 380 ? 4 : width < 800 ? 10 : 18
            HStack(spacing: 0) {
                returnButton
                    .frame(maxWidth: .infinity, alignment: .leading)

                if items.count > 1 {
                    HStack(spacing: 0) {
                        stepButton(-1).disabled(index == 0)
                        counter(index, count: items.count)
                        stepButton(1).disabled(index + 1 == items.count)
                    }
                    .fixedSize()
                }

                HStack(spacing: 2) {
                    if item.isRegion && !compact {
                        Button("读图") { session.inspectRegion(item) }
                            .fixedSize()
                            .help("查看图表并选择解读或翻译")
                        Divider().frame(height: 13).padding(.horizontal, 4)
                    }
                    jumpButton(item)
                    moreMenu(item, compact: compact)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .buttonStyle(ReviewControlStyle())
            .padding(.horizontal, inset)
            .frame(height: barHeight)
        }
        .frame(height: barHeight)
    }

    private func counter(_ index: Int, count: Int) -> some View {
        HStack(spacing: 5) {
            Text("\(count)").hidden()
                .overlay(alignment: .trailing) {
                    Text("\(index + 1)")
                        .contentTransition(reduceMotion ? .identity : .numericText(value: Double(index + 1)))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: index)
                }
                .fontWeight(.medium)
            Text("/").foregroundStyle(.tertiary)
            Text("\(count)").foregroundStyle(.secondary)
        }
        .font(.system(size: 13))
        .monospacedDigit()
        .padding(.horizontal, 3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("第 \(index + 1) 条标注，共 \(count) 条")
    }

    private var returnButton: some View {
        let bookmark = session.annotationReview?.bookmark != nil
        let title = bookmark ? session.reviewReturnTitle : "关闭预览"
        return Button { session.endReview() } label: {
            HStack(spacing: 5) {
                Image(systemName: bookmark ? "chevron.left" : "xmark")
                    .font(.system(size: 11, weight: .medium))
                ViewThatFits(in: .horizontal) {
                    Text(title)
                    Text(bookmark ? "返回" : "关闭")
                    Color.clear.frame(width: 0, height: 0)
                }
            }
        }
        .accessibilityLabel(title)
        .help("\(title) (Esc)")
    }

    private func jumpButton(_ item: HighlightItem) -> some View {
        let title = "去原文，\(item.pageLabel)"
        return Button { session.jumpToHighlight(item) } label: {
            HStack(spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    Text("原文\(item.pageLabel)")
                    Text(item.pageLabel)
                    Text("原文")
                    Color.clear.frame(width: 0, height: 0)
                }
                Image(systemName: "arrow.up.right").font(.system(size: 11, weight: .medium))
            }
            .monospacedDigit()
            .foregroundStyle(BookmarkInk.accent)
        }
        .help(title)
        .accessibilityLabel(title)
    }

    private func stepButton(_ direction: Int) -> some View {
        let previous = direction < 0
        let title = previous ? "上一条标注" : "下一条标注"
        return Button { session.stepReview(by: direction) } label: {
            Image(systemName: previous ? "chevron.up" : "chevron.down")
                .font(.system(size: 11, weight: .medium))
        }
        .help(title + (previous ? " (↑)" : " (↓)"))
        .accessibilityLabel(title)
    }

    private func moreMenu(_ item: HighlightItem, compact: Bool) -> some View {
        Menu {
            Button(item.isImportant ? "取消重点" : "标为重点") {
                session.setImportant(!item.isImportant, groupID: item.id)
            }
            if item.isRegion {
                if compact { Button("读图") { session.inspectRegion(item) } }
                Button("调整范围") { session.editRegion(id: item.id) }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 14, weight: .regular))
                .frame(width: 28, height: 28)
                .overlay(alignment: .topTrailing) {
                    if item.isImportant {
                        Circle().fill(BookmarkInk.accent).frame(width: 5, height: 5).padding(2)
                    }
                }
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .opacity(0.82)
        .modifier(ReviewHover())
        .help(item.isImportant ? "已标为重点 · 更多操作" : "更多操作")
        .accessibilityLabel(item.isImportant ? "更多操作，已标为重点" : "更多操作")
    }
}

private struct ReviewControlStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary.opacity(0.82))
            .padding(.horizontal, 6)
            .frame(minWidth: 28, minHeight: 28)
            .contentShape(Rectangle())
            .modifier(ReviewHover(pressed: configuration.isPressed))
    }
}

private struct ReviewHover: ViewModifier {
    var pressed = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: 6)
                    .fill(.primary.opacity(pressed ? 0.11 : hovering && enabled ? 0.06 : 0))
                    .animation(reduceMotion || pressed ? nil : .easeOut(duration: 0.1), value: hovering)
            }
            .opacity(enabled ? 1 : 0.32)
            .onHover { hovering = $0 }
    }
}
