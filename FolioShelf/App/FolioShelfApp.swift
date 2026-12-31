import SwiftUI
import UIKit

final class FolioAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ app: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        guard url.isFileURL else { return false }
        Task { @MainActor in
            AppState.shared?.handleExternalOpenURL(url)
        }
        return true
    }
}

@main
struct FolioShelfApp: App {
    @UIApplicationDelegateAdaptor(FolioAppDelegate.self) private var appDelegate
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            RootContainerView()
                .environmentObject(appState)
                .environmentObject(appState.routeManager)
                .environmentObject(appState.downloadStore)
                .environmentObject(appState.analyticsStore)
                .environmentObject(appState.backupManager)
                .onOpenURL { url in
                    appState.handleExternalOpenURL(url)
                }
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
    @Environment(\.scenePhase) private var scenePhase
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
        // Single unified modal sheet presenter prevents SwiftUI's stacked-.sheet drop bug on iOS.
        .sheet(item: $appState.activeModalSheet) { sheet in
            switch sheet {
            case .settings:
                SettingsView()
                    .environmentObject(appState)
                    .environmentObject(appState.routeManager)
                    .environmentObject(appState.downloadStore)
                    .environmentObject(appState.analyticsStore)
                    .environmentObject(appState.backupManager)
            case .importBook:
                ImportBookSheet(preselectedBook: appState.importTargetBook)
                    .environmentObject(appState)
            }
        }
        .fullScreenCover(item: $appState.activeReaderRecord) { record in
            BookReaderView(record: record)
                .environmentObject(appState)
                .environmentObject(appState.analyticsStore)
                .environmentObject(appState.downloadStore)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                appState.routeManager.refreshOnForegroundIfNeeded()
                appState.analyticsStore.evaluatePassiveStatusTransitions()
                appState.scanDocumentsInbox()
                appState.presentPendingImportIfReady()
                Task {
                    _ = await appState.flushPendingLANWritesIfPossible()
                    _ = await appState.syncBookshelfUpdatesIfNeeded(force: false)
                    _ = await appState.runAutomaticStorageMaintenance(force: false)
                }
            } else if phase == .background || phase == .inactive {
                appState.backupManager.scheduleAutoBackup(appState: appState, delaySeconds: 0)
            }
        }
        .onChange(of: appState.isAuthenticated) { _, authed in
            if authed {
                allowOfflineMode = false
                appState.presentPendingImportIfReady()
            }
        }
    }
}
