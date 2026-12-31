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
        .alert(
            "发现已有云端备份",
            isPresented: Binding(
                get: { appState.pendingAutoRestoreOffer != nil },
                set: { if !$0 { appState.pendingAutoRestoreOffer = nil } }
            ),
            presenting: appState.pendingAutoRestoreOffer
        ) { offer in
            Button("作为全新设备使用", role: .cancel) {
                appState.pendingAutoRestoreOffer = nil
            }
            Button("一键恢复全部数据") {
                appState.pendingAutoRestoreOffer = nil
                Task {
                    let summary = await appState.backupManager.restore(
                        payload: offer.payload,
                        remoteFontSource: (offer.endpointBaseURL, offer.username, offer.password),
                        appState: appState,
                        autoDownloadShelfBooks: true
                    )
                    FolioHaptics.success()
                    let extra = summary.shelfBooksQueuedForDownload > 0 ? "，后台正在恢复 \(summary.shelfBooksQueuedForDownload) 本书架书籍" : ""
                    CopyFeedbackCenter.shared.showNotice("已恢复 \(summary.readingBooksRestored) 本阅读档案与全部设置\(extra)")
                }
            }
        } message: { offer in
            let df = DateFormatter()
            let _ = { df.dateFormat = "yyyy-MM-dd HH:mm" }()
            let timeStr = df.string(from: offer.payload.createdAt)
            Text("来源：\(offer.sourceLabel) · 时间：\(timeStr)\n包含：\(offer.payload.readingStats.count) 本阅读档案 · \(offer.payload.totalBookmarksCount) 书签 · \(offer.payload.totalHighlightsCount) 划线 · \(offer.payload.shelfRoster.count) 本书架书籍\n\n点击恢复将自动补全双线路地址、阅读进度、书签划线、自定义字体并在后台下回书架书籍。")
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
