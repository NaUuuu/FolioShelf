import SwiftUI

struct MainTabView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var routeManager: NetworkRouteManager
    @EnvironmentObject private var downloadStore: DownloadHistoryStore
    @Environment(\.colorScheme) private var colorScheme

    @State private var selectedTab: AppTab

    // Independent NavigationPath per tab so switching tabs preserves state
    // and re-tapping the active tab pops to root (without refreshing) or refreshes only if already at root.
    @State private var discoverPath = NavigationPath()
    @State private var libraryPath = NavigationPath()
    @State private var searchPath = NavigationPath()
    @State private var downloadsPath = NavigationPath()

    @State private var discoverRefreshTrigger: Int = 0
    @State private var libraryRefreshTrigger: Int = 0
    @State private var searchRefreshTrigger: Int = 0
    @State private var downloadsRefreshTrigger: Int = 0

    init(initialTab: AppTab = .discover) {
        _selectedTab = State(initialValue: initialTab)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            FolioTheme.canvasBackground(for: colorScheme)
                .ignoresSafeArea()

            // Keep all 4 tabs alive in memory so switching tabs NEVER reloads or loses scroll position.
            ZStack {
                tabContainer(for: .discover) {
                    NavigationStack(path: $discoverPath) {
                        DiscoverView(rootRefreshTrigger: discoverRefreshTrigger)
                            .folioRouteDestinations()
                    }
                }

                tabContainer(for: .library) {
                    NavigationStack(path: $libraryPath) {
                        LibraryView(rootRefreshTrigger: libraryRefreshTrigger)
                            .folioRouteDestinations()
                    }
                }

                tabContainer(for: .search) {
                    NavigationStack(path: $searchPath) {
                        SearchView(rootRefreshTrigger: searchRefreshTrigger)
                            .folioRouteDestinations()
                    }
                }

                tabContainer(for: .downloads) {
                    NavigationStack(path: $downloadsPath) {
                        DownloadsView(rootRefreshTrigger: downloadsRefreshTrigger)
                            .folioRouteDestinations()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            FloatingGlassTabBar(
                selection: $selectedTab,
                downloadsCount: downloadStore.records.count,
                onReselect: handleTabReselect
            )
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
    }

    @ViewBuilder
    private func tabContainer<Content: View>(for tab: AppTab, @ViewBuilder content: () -> Content) -> some View {
        let isActive = selectedTab == tab
        content()
            .opacity(isActive ? 1 : 0)
            .allowsHitTesting(isActive)
            .accessibilityHidden(!isActive)
            .zIndex(isActive ? 1 : 0)
    }

    private func handleTabReselect(_ tab: AppTab) {
        switch tab {
        case .discover:
            if !discoverPath.isEmpty {
                withAnimation(.easeInOut(duration: 0.25)) {
                    discoverPath = NavigationPath()
                }
            } else {
                discoverRefreshTrigger += 1
            }
        case .library:
            if !libraryPath.isEmpty {
                withAnimation(.easeInOut(duration: 0.25)) {
                    libraryPath = NavigationPath()
                }
            } else {
                libraryRefreshTrigger += 1
            }
        case .search:
            if !searchPath.isEmpty {
                withAnimation(.easeInOut(duration: 0.25)) {
                    searchPath = NavigationPath()
                }
            } else {
                searchRefreshTrigger += 1
            }
        case .downloads:
            if !downloadsPath.isEmpty {
                withAnimation(.easeInOut(duration: 0.25)) {
                    downloadsPath = NavigationPath()
                }
            } else {
                downloadsRefreshTrigger += 1
            }
        }
    }
}

extension View {
    func folioRouteDestinations() -> some View {
        self.navigationDestination(for: AppRoute.self) { route in
            switch route {
            case .bookDetail(let id):
                BookDetailView(bookId: id)
            case .collection(let query):
                BookCollectionView(query: query)
            case .category(let kind):
                CategoryBrowseView(kind: kind)
            }
        }
    }
}
