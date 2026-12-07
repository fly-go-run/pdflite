import SwiftUI

struct SidebarView: View {
    @Bindable var session: DocumentSession

    var body: some View {
        if session.showsSearchResultsSidebar {
            SearchResultsSidebar(session: session)
        } else {
            VStack(spacing: 0) {
                Picker("", selection: $session.sidebarTab) {
                    ForEach(SidebarTab.allCases) { tab in
                        Image(systemName: tab.systemImage)
                            .accessibilityLabel(tab.label)
                            .help(tab.label)
                            .tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(8)

                Divider()

                switch session.sidebarTab {
                case .outline:
                    OutlineSidebar(session: session)
                case .thumbnails:
                    ThumbnailSidebar(session: session)
                case .annotations:
                    AnnotationsSidebar(session: session)
                }
            }
        }
    }
}
