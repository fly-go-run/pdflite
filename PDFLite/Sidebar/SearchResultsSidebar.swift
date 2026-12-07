import PDFKit
import SwiftUI

/// Contextual sidebar view shown while search is active, displaying every match with its page
/// number and surrounding context snippet. Snippets are extracted lazily per visible row so large
/// result sets (up to 2000) add zero overhead during streaming search.
struct SearchResultsSidebar: View {
    @Bindable var session: DocumentSession

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text("搜索结果")
                .font(.system(size: 12, weight: .medium))
            if session.search.hasResults {
                Text("\(session.search.currentNumber) / \(session.search.totalResultsLabel)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            } else if session.search.isSearching {
                ProgressView()
                    .controlSize(.mini)
            }
            Spacer()
            Button {
                session.isSearchResultsSidebarHidden = true
            } label: {
                Text("返回")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("返回目录 / 缩略图 / 标注")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var content: some View {
        if session.search.results.isEmpty {
            VStack(spacing: 8) {
                if session.search.isSearching {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在搜索…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Image(systemName: "magnifyingglass")
                        .font(.title2)
                        .foregroundStyle(.tertiary)
                    Text("没有匹配的结果")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        } else {
            ScrollViewReader { proxy in
                List {
                    ForEach(0..<session.search.results.count, id: \.self) { index in
                        SearchResultRow(
                            selection: session.search.results[index],
                            document: session.document,
                            isActive: index == session.search.currentIndex,
                            onSelect: { session.search.select(at: index) }
                        )
                        .id(index)
                    }
                }
                .listStyle(.sidebar)
                .onChange(of: session.search.currentIndex) { _, newIndex in
                    withAnimation(.easeInOut(duration: 0.12)) {
                        proxy.scrollTo(newIndex)
                    }
                }
            }
        }
    }
}

private struct SearchResultRow: View {
    let selection: PDFSelection
    let document: PDFDocument?
    let isActive: Bool
    let onSelect: () -> Void

    var body: some View {
        let snippet = SearchResultSnippet.extract(from: selection, in: document)
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 3) {
                if let snippet {
                    HStack {
                        Text("第 \(snippet.pageIndex + 1) 页")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Spacer()
                    }
                    snippetText(snippet)
                        .font(.system(size: 12))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(selection.string ?? "")
                        .font(.system(size: 12))
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(
                isActive ? Color.accentColor.opacity(0.16) : Color.clear,
                in: RoundedRectangle(cornerRadius: 4)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func snippetText(_ snippet: SearchResultSnippet) -> Text {
        Text(snippet.prefix)
            .foregroundColor(.secondary)
        + Text(snippet.match)
            .foregroundColor(.primary)
            .bold()
        + Text(snippet.suffix)
            .foregroundColor(.secondary)
    }
}
