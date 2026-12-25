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
    @Published var readStatusOverrides: [Int: ReadStatusOption] = [:]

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

    func signOut() async {
        await api.logout()
        api.clearResponseCache()
        readStatusOverrides.removeAll()
        ServerConfig.savePassword("")
        currentUser = nil
        isAuthenticated = false
    }
}
