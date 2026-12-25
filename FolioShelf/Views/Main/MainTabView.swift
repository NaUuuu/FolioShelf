import Combine
import SwiftUI
import UIKit

/// Lightweight event bus for triggering root-page scroll-to-top + refresh
/// without mutating MainTabView's @State or causing sibling tabs to re-render.
@MainActor
final class TabRefreshBus: ObservableObject {
    let discover = PassthroughSubject<Void, Never>()
    let library = PassthroughSubject<Void, Never>()
    let search = PassthroughSubject<Void, Never>()
    let downloads = PassthroughSubject<Void, Never>()

    func trigger(_ tab: AppTab) {
        switch tab {
        case .discover: discover.send()
        case .library: library.send()
        case .search: search.send()
        case .downloads: downloads.send()
        }
    }
}

struct MainTabView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var routeManager: NetworkRouteManager
    @EnvironmentObject private var downloadStore: DownloadHistoryStore
    @Environment(\.colorScheme) private var colorScheme

    @State private var selectedTab: AppTab
    @StateObject private var refreshBus = TabRefreshBus()

    // Independent NavigationPath per tab so switching tabs preserves state
    // and re-tapping the active tab pops to root (without refreshing) or refreshes only if already at root.
    @State private var discoverPath = NavigationPath()
    @State private var libraryPath = NavigationPath()
    @State private var searchPath = NavigationPath()
    @State private var downloadsPath = NavigationPath()

    init(initialTab: AppTab = .discover) {
        _selectedTab = State(initialValue: initialTab)
        UITabBar.appearance().isHidden = true
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            FolioTheme.canvasBackground(for: colorScheme)
                .ignoresSafeArea()

            // Native TabView keeps all 4 NavigationStacks alive in memory (no reload on switch)
            // while cleanly isolating each tab's UINavigationController so sibling tabs can never bleed through.
            TabView(selection: $selectedTab) {
                NavigationStack(path: $discoverPath) {
                    DiscoverView(refreshPublisher: refreshBus.discover)
                        .folioRouteDestinations()
                        .toolbar(.hidden, for: .tabBar)
                }
                .tag(AppTab.discover)
                .toolbar(.hidden, for: .tabBar)

                NavigationStack(path: $libraryPath) {
                    LibraryView(refreshPublisher: refreshBus.library)
                        .folioRouteDestinations()
                        .toolbar(.hidden, for: .tabBar)
                }
                .tag(AppTab.library)
                .toolbar(.hidden, for: .tabBar)

                NavigationStack(path: $searchPath) {
                    SearchView(refreshPublisher: refreshBus.search)
                        .folioRouteDestinations()
                        .toolbar(.hidden, for: .tabBar)
                }
                .tag(AppTab.search)
                .toolbar(.hidden, for: .tabBar)

                NavigationStack(path: $downloadsPath) {
                    DownloadsView(refreshPublisher: refreshBus.downloads)
                        .folioRouteDestinations()
                        .toolbar(.hidden, for: .tabBar)
                }
                .tag(AppTab.downloads)
                .toolbar(.hidden, for: .tabBar)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            FloatingGlassTabBar(
                selection: $selectedTab,
                downloadsCount: downloadStore.records.count,
                onReselect: handleTabReselect
            )
            .zIndex(100)
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
    }

    private func handleTabReselect(_ tab: AppTab) {
        switch tab {
        case .discover:
            if !discoverPath.isEmpty {
                withAnimation(.easeInOut(duration: 0.25)) {
                    discoverPath = NavigationPath()
                }
            } else {
                refreshBus.trigger(.discover)
            }
        case .library:
            if !libraryPath.isEmpty {
                withAnimation(.easeInOut(duration: 0.25)) {
                    libraryPath = NavigationPath()
                }
            } else {
                refreshBus.trigger(.library)
            }
        case .search:
            if !searchPath.isEmpty {
                withAnimation(.easeInOut(duration: 0.25)) {
                    searchPath = NavigationPath()
                }
            } else {
                refreshBus.trigger(.search)
            }
        case .downloads:
            if !downloadsPath.isEmpty {
                withAnimation(.easeInOut(duration: 0.25)) {
                    downloadsPath = NavigationPath()
                }
            } else {
                refreshBus.trigger(.downloads)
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
                    .toolbar(.hidden, for: .tabBar)
            case .collection(let query):
                BookCollectionView(query: query)
                    .toolbar(.hidden, for: .tabBar)
            case .category(let kind):
                CategoryBrowseView(kind: kind)
                    .toolbar(.hidden, for: .tabBar)
            }
        }
    }
}
