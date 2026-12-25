import SwiftUI

struct MainTabView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var routeManager: NetworkRouteManager
    @EnvironmentObject private var downloadStore: DownloadHistoryStore
    @Environment(\.colorScheme) private var colorScheme

    @State private var selectedTab: AppTab

    init(initialTab: AppTab = .discover) {
        _selectedTab = State(initialValue: initialTab)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            FolioTheme.canvasBackground(for: colorScheme)
                .ignoresSafeArea()

            Group {
                switch selectedTab {
                case .discover:
                    NavigationStack {
                        DiscoverView()
                    }
                case .library:
                    NavigationStack {
                        LibraryView()
                    }
                case .search:
                    NavigationStack {
                        SearchView()
                    }
                case .downloads:
                    NavigationStack {
                        DownloadsView()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            FloatingGlassTabBar(
                selection: $selectedTab,
                downloadsCount: downloadStore.records.count
            )
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
    }
}
