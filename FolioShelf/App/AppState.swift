import Foundation
import SwiftUI

@MainActor
final class AppState: ObservableObject {
    @Published var config: ServerConfig
    @Published var currentUser: UserInfo?
    @Published var isAuthenticated: Bool = false
    @Published var isBootstrapping: Bool = true
    @Published var authErrorMessage: String?
    @Published var showSettingsSheet: Bool = false
    @Published var libraryRefreshToken: UUID = UUID()
    @Published var bookMutationVersion: Int = 0
    @Published var readStatusOverrides: [Int: ReadStatusOption] = [:]

    // Global import/share-in staging state
    @Published var pendingImportFiles: [IncomingBookFile] = []
    @Published var importTargetBook: BookDetail? = nil
    @Published var showImportSheet: Bool = false

    let routeManager: NetworkRouteManager
    let api: CalibreAPIClient
    let recommendationEngine: RecommendationEngine
    let downloadStore: DownloadHistoryStore

    init() {
        let loaded = ServerConfig.load()
        self.config = loaded

        let rm = NetworkRouteManager()
        rm.updateConfig(loaded)
        self.routeManager = rm

        let client = CalibreAPIClient(routeManager: rm) {
            let current = ServerConfig.load()
            return (current.username, ServerConfig.loadPassword())
        }
        self.api = client
        self.recommendationEngine = RecommendationEngine(api: client)
        self.downloadStore = DownloadHistoryStore()

        rm.onRouteChanged = { [weak self] _ in
            guard let self else { return }
            self.api.invalidateAuthState()
        }
    }

    var libraryDisplayName: String {
        if let name = currentUser?.instanceName, !name.isEmpty {
            return name
        }
        return "FolioShelf"
    }

    func bootstrap() async {
        isBootstrapping = true
        authErrorMessage = nil
        defer { isBootstrapping = false }

        guard config.hasAnyServerURL else {
            isAuthenticated = false
            return
        }

        routeManager.updateConfig(config)
        let route = await routeManager.resolveRoute(force: true)
        guard route.isConnected else {
            isAuthenticated = false
            authErrorMessage = routeManager.lastDiagnosticMessage ?? "暂时无法连接到服务器，请检查网络或服务器地址"
            return
        }

        do {
            let password = ServerConfig.loadPassword()
            let user = try await api.login(username: config.username, password: password)
            currentUser = user
            isAuthenticated = true
        } catch {
            isAuthenticated = false
            authErrorMessage = error.localizedDescription
        }
    }

    func saveAndConnect(lanURL: String, wanURL: String, username: String, password: String, preference: RoutePreference) async -> String? {
        let newConfig = ServerConfig(
            lanURLString: lanURL.trimmingCharacters(in: .whitespacesAndNewlines),
            wanURLString: wanURL.trimmingCharacters(in: .whitespacesAndNewlines),
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            routePreference: preference
        )
        newConfig.save()
        ServerConfig.savePassword(password)

        config = newConfig
        routeManager.updateConfig(newConfig)
        api.invalidateAuthState()
        api.clearResponseCache()

        guard newConfig.hasAnyServerURL else {
            isAuthenticated = false
            return "请至少填写局域网或外网地址之一"
        }

        let route = await routeManager.resolveRoute(force: true)
        guard route.isConnected else {
            isAuthenticated = false
            return routeManager.lastDiagnosticMessage ?? "无法连接到已配置的服务器，请确认地址与端口是否正确"
        }

        do {
            let user = try await api.login(username: newConfig.username, password: password)
            currentUser = user
            isAuthenticated = true
            authErrorMessage = nil
            libraryRefreshToken = UUID()
            return nil
        } catch {
            isAuthenticated = false
            return error.localizedDescription
        }
    }

    func effectiveReadStatus(for book: BookSummary) -> ReadStatusOption {
        if let override = readStatusOverrides[book.id] {
            return override
        }
        return ReadStatusOption.resolve(readStatus: book.readStatus, read: book.read, inProgress: book.inProgress)
    }

    func updateReadStatus(bookId: Int, status: ReadStatusOption) async throws {
        try await api.setBookReadStatus(bookId: bookId, status: status)
        readStatusOverrides[bookId] = status
    }

    func switchNetworkRouteAndRefresh() async {
        api.invalidateAuthState()
        api.clearResponseCache()
        _ = await routeManager.resolveRoute(force: true)
        if routeManager.activeRoute.isConnected {
            let password = ServerConfig.loadPassword()
            if let user = try? await api.login(username: config.username, password: password) {
                currentUser = user
                isAuthenticated = true
                libraryRefreshToken = UUID()
            }
        }
    }

    func notifyCatalogMutated() {
        api.clearResponseCache()
        bookMutationVersion += 1
        libraryRefreshToken = UUID()
    }

    func openImportSheet(targetBook: BookDetail? = nil) {
        importTargetBook = targetBook
        showImportSheet = true
    }

    /// Stages a file URL received from iOS Files / iCloud Drive / "Share / Open In" from another app.
    @discardableResult
    func stageIncomingFile(from url: URL) -> IncomingBookFile? {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }

        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let inboxDir = caches
            .appendingPathComponent("IncomingImports", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: inboxDir, withIntermediateDirectories: true)

        let originalName = url.lastPathComponent.isEmpty ? "ebook" : url.lastPathComponent
        let stagedURL = inboxDir.appendingPathComponent(originalName)

        do {
            if FileManager.default.fileExists(atPath: stagedURL.path) {
                try FileManager.default.removeItem(at: stagedURL)
            }
            try FileManager.default.copyItem(at: url, to: stagedURL)
            let attrs = try? FileManager.default.attributesOfItem(atPath: stagedURL.path)
            let size = (attrs?[.size] as? Int64) ?? 0
            return IncomingBookFile(
                id: UUID(),
                url: stagedURL,
                fileName: originalName,
                fileExtension: stagedURL.pathExtension.lowercased(),
                fileSize: size
            )
        } catch {
            return nil
        }
    }

    func handleExternalOpenURL(_ url: URL) {
        guard url.isFileURL else { return }
        guard let staged = stageIncomingFile(from: url) else { return }
        if !pendingImportFiles.contains(where: { $0.fileName == staged.fileName && $0.fileSize == staged.fileSize }) {
            pendingImportFiles.append(staged)
        }
        importTargetBook = nil
        showImportSheet = true
    }

    func clearStagedImportFiles() {
        for file in pendingImportFiles {
            try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent())
        }
        pendingImportFiles.removeAll()
        importTargetBook = nil
    }

    func signOut() async {
        await api.logout()
        api.clearResponseCache()
        readStatusOverrides.removeAll()
        ServerConfig.savePassword("")
        currentUser = nil
        isAuthenticated = false
    }
}
