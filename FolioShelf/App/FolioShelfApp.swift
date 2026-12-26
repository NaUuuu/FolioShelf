import SwiftUI

@main
struct FolioShelfApp: App {
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            RootContainerView()
                .environmentObject(appState)
                .environmentObject(appState.routeManager)
                .environmentObject(appState.downloadStore)
                .task {
                    await appState.bootstrap()
                }
        }
    }
}

struct RootContainerView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var downloadStore: DownloadHistoryStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var allowOfflineMode: Bool = false

    var body: some View {
        ZStack {
            FolioTheme.canvasBackground(for: colorScheme)
                .ignoresSafeArea()

            if appState.isBootstrapping {
                VStack(spacing: 18) {
                    Image(systemName: "books.vertical.fill")
                        .font(.system(size: 48))
                        .foregroundStyle(FolioTheme.accent)
                        .symbolRenderingMode(.hierarchical)
                    Text("FolioShelf")
                        .font(.system(.title2, design: .serif, weight: .bold))
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在检测局域网与外网连接…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(28)
                .liquidGlassCard(cornerRadius: 28, padding: 24)
            } else if appState.isAuthenticated || allowOfflineMode {
                MainTabView(initialTab: appState.isAuthenticated ? .discover : .downloads)
            } else {
                ServerSetupView(
                    canEnterOfflineDownloads: !downloadStore.records.isEmpty,
                    onEnterOffline: {
                        allowOfflineMode = true
                    }
                )
            }

            CopyToastOverlay()
        }
        .sheet(isPresented: $appState.showSettingsSheet) {
            SettingsView()
                .environmentObject(appState)
                .environmentObject(appState.routeManager)
                .environmentObject(appState.downloadStore)
        }
        .sheet(isPresented: $appState.showImportSheet) {
            ImportBookSheet(preselectedBook: appState.importTargetBook)
                .environmentObject(appState)
        }
        .onOpenURL { url in
            appState.handleExternalOpenURL(url)
        }
        .onChange(of: appState.isAuthenticated) { _, authed in
            if authed {
                allowOfflineMode = false
            }
        }
    }
}
