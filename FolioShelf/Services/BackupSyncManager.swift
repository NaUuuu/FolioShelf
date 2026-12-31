import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Complete Out-of-the-Box Backup Payload

struct BackedUpShelfBook: Codable, Equatable {
    let bookId: Int
    let title: String
    let authors: String
    let format: String
    let isLocked: Bool
    let actionKind: DownloadActionKind
    let savedAt: Date
}

struct FolioShelfBackupPayload: Codable {
    var schemaVersion: Int = 2
    var createdAt: Date = Date()
    var appVersion: String = ""

    // Server connection & credentials (stored solely in user's own private WebDAV / backup file)
    var serverConfig: ServerConfig
    var serverPassword: String

    // Full permanent reading archive (progress, anchors, sessions, bookmarks, highlights, status, taste)
    var readingStats: [Int: BookReadingStats]

    // Deferred LAN write-back queue (statuses changed while on WAN read-only or Offline)
    var pendingLANReadStatusSyncs: [Int: ReadStatusOption]? = nil

    // Reader & App Preferences
    var readerSettings: ReaderSettings
    var maxHistoryCount: Int
    var discoverCount: Int
    var categoryRandomPickCount: Int
    var bookshelfSortRaw: String
    var bookshelfGridMode: Bool
    var libraryIsGrid: Bool
    var recentLibrarySearches: [String]
    var recentReaderSearches: [String]

    // Bookshelf roster (lightweight metadata; actual ebook binaries are re-downloaded cleanly from server)
    var shelfRoster: [BackedUpShelfBook]

    var totalBookmarksCount: Int {
        readingStats.values.reduce(0) { $0 + $1.bookmarks.count }
    }

    var totalHighlightsCount: Int {
        readingStats.values.reduce(0) { $0 + $1.highlights.count }
    }
}

struct BackupRestoreSummary {
    let readingBooksRestored: Int
    let bookmarksRestored: Int
    let highlightsRestored: Int
    let customFontsRestored: Int
    let shelfBooksQueuedForDownload: Int
    let connectedToServer: Bool
    let connectionError: String?
}

// MARK: - WebDAV Cloud Backup Configuration & One-Line Recovery Code

struct WebDAVBackupConfig: Codable, Equatable {
    var endpointURLString: String = ""
    var username: String = ""
    var subfolder: String = "FolioShelf"

    static let defaultsKey = "folioshelf.webdav_backup_config.v1"
    static let passwordAccount = "webdav_backup_password"
    static let recoveryCodePrefix = "folioshelf-webdav://"

    var isConfigured: Bool {
        normalizedBaseURL != nil
    }

    var displayHostLabel: String {
        guard let url = normalizedBaseURL else { return "未配置" }
        let host = url.host ?? url.absoluteString
        let cleanSub = cleanedSubfolder
        return cleanSub.isEmpty ? host : "\(host) · \(cleanSub)"
    }

    var cleanedSubfolder: String {
        subfolder
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    var normalizedBaseURL: URL? {
        var raw = endpointURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if !raw.lowercased().hasPrefix("http://") && !raw.lowercased().hasPrefix("https://") {
            raw = "https://" + raw
        }
        while raw.hasSuffix("/") {
            raw.removeLast()
        }
        guard let url = URL(string: raw), let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    /// Full remote backup directory URL (endpoint + optional subfolder).
    var backupDirectoryURL: URL? {
        guard var base = normalizedBaseURL else { return nil }
        let sub = cleanedSubfolder
        if !sub.isEmpty {
            for comp in sub.split(separator: "/") {
                base.appendPathComponent(String(comp), isDirectory: true)
            }
        }
        return base
    }

    static func load() -> WebDAVBackupConfig {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(WebDAVBackupConfig.self, from: data) else {
            return WebDAVBackupConfig()
        }
        return decoded
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
        savePassword("")
    }

    static func loadPassword() -> String {
        KeychainHelper.load(account: passwordAccount) ?? ""
    }

    static func savePassword(_ password: String) {
        if password.isEmpty {
            KeychainHelper.delete(account: passwordAccount)
        } else {
            KeychainHelper.save(password, account: passwordAccount)
        }
    }

    // Compact one-line recovery code for instant new-phone restore
    private struct RecoveryEnvelope: Codable {
        let u: String
        let n: String
        let p: String
        let f: String
    }

    func makeRecoveryCode(password: String) -> String? {
        guard isConfigured else { return nil }
        let env = RecoveryEnvelope(
            u: endpointURLString.trimmingCharacters(in: .whitespacesAndNewlines),
            n: username.trimmingCharacters(in: .whitespacesAndNewlines),
            p: password,
            f: cleanedSubfolder
        )
        guard let data = try? JSONEncoder().encode(env) else { return nil }
        return Self.recoveryCodePrefix + data.base64EncodedString()
    }

    static func parseRecoveryCode(_ rawCode: String) -> (config: WebDAVBackupConfig, password: String)? {
        let trimmed = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix(recoveryCodePrefix) else { return nil }
        let b64 = String(trimmed.dropFirst(recoveryCodePrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = Data(base64Encoded: b64),
              let env = try? JSONDecoder().decode(RecoveryEnvelope.self, from: data) else {
            return nil
        }
        let cfg = WebDAVBackupConfig(endpointURLString: env.u, username: env.n, subfolder: env.f)
        guard cfg.isConfigured else { return nil }
        return (cfg, env.p)
    }
}

enum BackupSyncError: LocalizedError {
    case webdavNotConfigured
    case invalidURL
    case backupFileNotFound
    case invalidBackupFile
    case serverRejected(Int, String)

    var errorDescription: String? {
        switch self {
        case .webdavNotConfigured:
            return "尚未配置 WebDAV 云备份地址。"
        case .invalidURL:
            return "WebDAV 地址格式无效，请检查是否包含 http:// 或 https://。"
        case .backupFileNotFound:
            return "云端尚未找到备份文件（FolioShelf-Backup.json）。"
        case .invalidBackupFile:
            return "备份文件格式无效或已损坏，无法解析。"
        case .serverRejected(let code, let detail):
            if code == 401 || code == 403 {
                return "WebDAV 鉴权失败（HTTP \(code)），请检查用户名或密码。"
            }
            if code == 404 {
                return "未找到远端路径或备份文件（HTTP 404）。"
            }
            return "WebDAV 服务返回错误 HTTP \(code)：\(detail)"
        }
    }
}

// MARK: - WebDAV + Local Auto-Mirror Backup & Full Out-of-the-Box Restore Manager

@MainActor
final class BackupSyncManager: ObservableObject {
    nonisolated static let backupFileName = "FolioShelf-Backup.json"

    private static let autoEnabledKey = "folioshelf.backup.auto_enabled.v2"
    private static let lastBackupAtKey = "folioshelf.backup.last_at.v2"
    private static let lastBackupSizeKey = "folioshelf.backup.last_size.v2"
    private static let uploadedFontsKey = "folioshelf.backup.uploaded_fonts.v1"

    @Published var webdavConfig: WebDAVBackupConfig
    @Published var isAutoBackupEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isAutoBackupEnabled, forKey: Self.autoEnabledKey)
        }
    }
    @Published private(set) var lastBackupAt: Date?
    @Published private(set) var lastBackupSizeBytes: Int64 = 0
    @Published private(set) var isBackingUp: Bool = false
    @Published private(set) var isRestoringShelfBooks: Bool = false
    @Published private(set) var shelfRestoreProgressText: String? = nil
    @Published private(set) var lastErrorMessage: String? = nil

    private var debouncedBackupTask: Task<Void, Never>?

    private nonisolated static var davSession: URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 25
        cfg.timeoutIntervalForResource = 120
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }

    var isWebDAVConfigured: Bool {
        webdavConfig.isConfigured
    }

    var formattedLastBackupSize: String {
        guard lastBackupSizeBytes > 0 else { return "" }
        return StorageMaintenanceManager.formattedBytes(lastBackupSizeBytes)
    }

    var formattedLastBackupTime: String {
        guard let date = lastBackupAt else { return "尚未备份" }
        let rel = RelativeDateTimeFormatter()
        rel.locale = Locale(identifier: "zh_CN")
        rel.unitsStyle = .short
        return rel.localizedString(for: date, relativeTo: Date())
    }

    init() {
        self.webdavConfig = WebDAVBackupConfig.load()
        let ts = UserDefaults.standard.double(forKey: Self.lastBackupAtKey)
        self.lastBackupAt = ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        self.lastBackupSizeBytes = Int64(UserDefaults.standard.integer(forKey: Self.lastBackupSizeKey))
        if UserDefaults.standard.object(forKey: Self.autoEnabledKey) == nil {
            self.isAutoBackupEnabled = true
        } else {
            self.isAutoBackupEnabled = UserDefaults.standard.bool(forKey: Self.autoEnabledKey)
        }
    }

    // MARK: - Configure / Disconnect WebDAV

    func saveAndTestWebDAV(
        endpointURL: String,
        username: String,
        password: String,
        subfolder: String,
        appState: AppState
    ) async throws {
        let newCfg = WebDAVBackupConfig(
            endpointURLString: endpointURL.trimmingCharacters(in: .whitespacesAndNewlines),
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            subfolder: subfolder.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard newCfg.isConfigured else {
            throw BackupSyncError.invalidURL
        }

        isBackingUp = true
        lastErrorMessage = nil
        defer { isBackingUp = false }

        // Test connection and ensure backup folder exists before saving
        try await Self.ensureRemoteBackupFolders(config: newCfg, password: password)

        newCfg.save()
        WebDAVBackupConfig.savePassword(password)
        webdavConfig = newCfg
        isAutoBackupEnabled = true
        // Reset uploaded-fonts cache so fonts are mirrored to the newly bound WebDAV
        UserDefaults.standard.removeObject(forKey: Self.uploadedFontsKey)

        // Immediately push the first complete backup
        try await uploadBackupPayload(config: newCfg, password: password, appState: appState)
    }

    func disconnectWebDAV() {
        debouncedBackupTask?.cancel()
        WebDAVBackupConfig.clear()
        UserDefaults.standard.removeObject(forKey: Self.uploadedFontsKey)
        webdavConfig = WebDAVBackupConfig()
        lastErrorMessage = nil
    }

    func generateCurrentRecoveryCode() -> String? {
        guard webdavConfig.isConfigured else { return nil }
        return webdavConfig.makeRecoveryCode(password: WebDAVBackupConfig.loadPassword())
    }

    // MARK: - Automatic & Manual Backup Execution

    func scheduleAutoBackup(appState: AppState, delaySeconds: Double = 2.5) {
        debouncedBackupTask?.cancel()
        debouncedBackupTask = Task { [weak self, weak appState] in
            if delaySeconds > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            }
            guard let self, let appState, !Task.isCancelled else { return }
            // Always update local mirror snapshot; upload to WebDAV if configured & enabled
            self.writeLocalMirrorSnapshot(appState: appState)
            guard self.isAutoBackupEnabled, self.isWebDAVConfigured else { return }
            try? await self.performBackupNow(appState: appState)
        }
    }

    func performBackupNow(appState: AppState) async throws {
        writeLocalMirrorSnapshot(appState: appState)
        guard webdavConfig.isConfigured else {
            throw BackupSyncError.webdavNotConfigured
        }

        isBackingUp = true
        lastErrorMessage = nil
        defer { isBackingUp = false }

        let password = WebDAVBackupConfig.loadPassword()
        try await uploadBackupPayload(config: webdavConfig, password: password, appState: appState)
    }

    /// Always maintains a lightweight local snapshot inside Documents/FolioShelf-Backup/ (visible in Files app).
    func writeLocalMirrorSnapshot(appState: AppState) {
        let payload = buildPayload(from: appState)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(payload) else { return }
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
            let dir = docs.appendingPathComponent("FolioShelf-Backup", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let fileURL = dir.appendingPathComponent(Self.backupFileName)
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    private func uploadBackupPayload(
        config: WebDAVBackupConfig,
        password: String,
        appState: AppState
    ) async throws {
        let payload = buildPayload(from: appState)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let jsonData = try encoder.encode(payload)

        guard let dirURL = config.backupDirectoryURL else {
            throw BackupSyncError.invalidURL
        }

        do {
            try await Self.ensureRemoteBackupFolders(config: config, password: password)
            let fileURL = dirURL.appendingPathComponent(Self.backupFileName)
            try await Self.davPut(url: fileURL, data: jsonData, contentType: "application/json", username: config.username, password: password)

            // Mirror any newly imported local custom fonts into <WebDAV>/CustomFonts/
            let alreadyUploaded = Set(UserDefaults.standard.stringArray(forKey: Self.uploadedFontsKey) ?? [])
            let newlyUploaded = await Self.mirrorLocalCustomFontsToWebDAV(
                backupDirURL: dirURL,
                username: config.username,
                password: password,
                alreadyUploaded: alreadyUploaded
            )
            if !newlyUploaded.isEmpty {
                let merged = Array(alreadyUploaded.union(newlyUploaded))
                UserDefaults.standard.set(merged, forKey: Self.uploadedFontsKey)
            }

            let now = Date()
            lastBackupAt = now
            lastBackupSizeBytes = Int64(jsonData.count)
            lastErrorMessage = nil
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.lastBackupAtKey)
            UserDefaults.standard.set(jsonData.count, forKey: Self.lastBackupSizeKey)
        } catch {
            lastErrorMessage = error.localizedDescription
            throw error
        }
    }

    func exportStandaloneBackupFile(appState: AppState) throws -> URL {
        let payload = buildPayload(from: appState)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(payload)
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmm"
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioShelf-Backup-\(df.string(from: Date())).json")
        try data.write(to: outURL, options: .atomic)
        return outURL
    }

    // MARK: - Inspect & Full Restore (WebDAV OR Standalone .json File)

    func inspectWebDAVBackup(config: WebDAVBackupConfig, password: String) async throws -> FolioShelfBackupPayload {
        guard let dirURL = config.backupDirectoryURL else {
            throw BackupSyncError.invalidURL
        }
        let fileURL = dirURL.appendingPathComponent(Self.backupFileName)
        let data = try await Self.davGet(url: fileURL, username: config.username, password: password)
        guard let decoded = try? JSONDecoder().decode(FolioShelfBackupPayload.self, from: data) else {
            throw BackupSyncError.invalidBackupFile
        }
        return decoded
    }

    func inspectLocalJSONBackup(at fileURL: URL) async throws -> FolioShelfBackupPayload {
        try await Task.detached(priority: .userInitiated) {
            let accessed = fileURL.startAccessingSecurityScopedResource()
            defer {
                if accessed { fileURL.stopAccessingSecurityScopedResource() }
            }
            let data = try Data(contentsOf: fileURL)
            guard let decoded = try? JSONDecoder().decode(FolioShelfBackupPayload.self, from: data) else {
                throw BackupSyncError.invalidBackupFile
            }
            return decoded
        }.value
    }

    func restore(
        payload: FolioShelfBackupPayload,
        webdavSource: (config: WebDAVBackupConfig, password: String)?,
        appState: AppState,
        autoDownloadShelfBooks: Bool = true
    ) async -> BackupRestoreSummary {
        let defaults = UserDefaults.standard

        // 1. Restore server config & password (LAN/WAN URLs, username, password, route preference)
        payload.serverConfig.save()
        ServerConfig.savePassword(payload.serverPassword)
        appState.config = payload.serverConfig
        appState.routeManager.updateConfig(payload.serverConfig)

        // 2. Restore permanent reading archive (progress, anchors, sessions, bookmarks, highlights, taste)
        appState.analyticsStore.replaceAllStats(payload.readingStats)
        for (bookId, stat) in payload.readingStats {
            appState.readStatusOverrides[bookId] = stat.currentStatus
        }

        // 3. Restore deferred LAN read-status write-back queue
        if let pending = payload.pendingLANReadStatusSyncs {
            appState.replacePendingLANReadStatuses(pending)
        }

        // 4. Restore reader & app preferences
        payload.readerSettings.save()
        appState.downloadStore.maxHistoryCount = payload.maxHistoryCount
        defaults.set(payload.discoverCount, forKey: "folioshelf.discover.count.v2")
        defaults.set(payload.categoryRandomPickCount, forKey: "folioshelf.category.randomPickCount")
        defaults.set(payload.bookshelfSortRaw, forKey: "folioshelf.bookshelf.sort.v2")
        defaults.set(payload.bookshelfGridMode, forKey: "folioshelf.bookshelf.grid_mode.v2")
        defaults.set(payload.libraryIsGrid, forKey: "folioshelf.library.isGrid")
        defaults.set(payload.recentLibrarySearches, forKey: "folioshelf.recent_searches.v1")
        defaults.set(payload.recentReaderSearches, forKey: "folioshelf.reader_search_history.v1")

        // 5. Save WebDAV binding & restore custom fonts from WebDAV if restored via WebDAV
        var restoredFonts = 0
        if let webdavSource {
            webdavSource.config.save()
            WebDAVBackupConfig.savePassword(webdavSource.password)
            webdavConfig = webdavSource.config
            isAutoBackupEnabled = true

            if let dirURL = webdavSource.config.backupDirectoryURL {
                restoredFonts = await Self.restoreCustomFontsFromWebDAV(
                    backupDirURL: dirURL,
                    username: webdavSource.config.username,
                    password: webdavSource.password
                )
            }
        }

        // 6. Connect & authenticate to restored Calibre-Web-NextGen server
        var connected = false
        var connErr: String? = nil
        if payload.serverConfig.hasAnyServerURL {
            connErr = await appState.saveAndConnect(
                lanURL: payload.serverConfig.lanURLString,
                wanURL: payload.serverConfig.wanURLString,
                username: payload.serverConfig.username,
                password: payload.serverPassword,
                preference: payload.serverConfig.routePreference
            )
            connected = (connErr == nil)
        }

        // 7. Re-download missing Bookshelf books in background so user gets an out-of-the-box bookshelf
        var queuedCount = 0
        if autoDownloadShelfBooks && connected && !payload.shelfRoster.isEmpty {
            let missing = payload.shelfRoster.filter { item in
                appState.downloadStore.existingRecord(bookId: item.bookId, format: item.format) == nil
            }
            queuedCount = missing.count
            if !missing.isEmpty {
                Task { [weak self, weak appState] in
                    guard let self, let appState else { return }
                    await self.repopulateBookshelfInBackground(items: missing, appState: appState)
                }
            }
        }

        writeLocalMirrorSnapshot(appState: appState)

        return BackupRestoreSummary(
            readingBooksRestored: payload.readingStats.count,
            bookmarksRestored: payload.totalBookmarksCount,
            highlightsRestored: payload.totalHighlightsCount,
            customFontsRestored: restoredFonts,
            shelfBooksQueuedForDownload: queuedCount,
            connectedToServer: connected,
            connectionError: connErr
        )
    }

    private func repopulateBookshelfInBackground(items: [BackedUpShelfBook], appState: AppState) async {
        guard !isRestoringShelfBooks else { return }
        isRestoringShelfBooks = true
        defer {
            isRestoringShelfBooks = false
            shelfRestoreProgressText = nil
        }

        var succeeded = 0
        for (idx, item) in items.enumerated() {
            guard appState.isAuthenticated else { break }
            shelfRestoreProgressText = "正在从书库恢复书架书籍 (\(idx + 1)/\(items.count))：《\(item.title)》"
            do {
                let detail = try await appState.api.fetchBookDetail(id: item.bookId, forceRefresh: false)
                let normalizedFmt = item.format.uppercased()
                guard let fmt = detail.formats.first(where: { $0.format.uppercased() == normalizedFmt }) ?? detail.formats.first else {
                    continue
                }
                let fallbackName = "\(detail.title) - \(detail.authorsDisplay).\(fmt.format.lowercased())"
                let (tempURL, suggestedName) = try await appState.api.downloadBook(
                    downloadPath: fmt.downloadUrl,
                    fallbackFileName: fallbackName
                ) { _ in }

                var coverData: Data? = nil
                if let coverPath = detail.coverUrl {
                    let (_, cData) = await appState.api.loadCoverImage(relativePath: coverPath)
                    coverData = cData
                }

                let remoteSig = await appState.api.fetchRemoteFileSignature(
                    contentPath: fmt.contentUrl,
                    bookLastModified: detail.lastModified,
                    formatSizeBytes: fmt.sizeBytes
                )

                let saved = try appState.downloadStore.saveBook(
                    book: detail,
                    format: fmt.format,
                    tempFileURL: tempURL,
                    suggestedFileName: suggestedName,
                    coverData: coverData,
                    action: item.actionKind,
                    remoteFileSignature: remoteSig,
                    remoteLastModified: detail.lastModified
                )
                if item.isLocked && !saved.isLocked {
                    appState.downloadStore.toggleLock(saved)
                }
                succeeded += 1
            } catch {
                continue
            }
        }

        if succeeded > 0 {
            CopyFeedbackCenter.shared.showNotice("已自动从书库恢复 \(succeeded) 本书架书籍")
        }
    }

    // MARK: - Payload Assembly

    private func buildPayload(from appState: AppState) -> FolioShelfBackupPayload {
        let defaults = UserDefaults.standard
        let shortVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.7.0"
        let shelfRoster = appState.downloadStore.records.map { rec in
            BackedUpShelfBook(
                bookId: rec.bookId,
                title: rec.title,
                authors: rec.authors,
                format: rec.format,
                isLocked: rec.isLocked,
                actionKind: rec.actionKind,
                savedAt: rec.savedAt
            )
        }
        let savedDiscover = defaults.integer(forKey: "folioshelf.discover.count.v2")
        let savedCatPick = defaults.integer(forKey: "folioshelf.category.randomPickCount")

        return FolioShelfBackupPayload(
            schemaVersion: 2,
            createdAt: Date(),
            appVersion: shortVer,
            serverConfig: appState.config,
            serverPassword: ServerConfig.loadPassword(),
            readingStats: appState.analyticsStore.statsByBookId,
            pendingLANReadStatusSyncs: appState.pendingLANReadStatusSyncs.isEmpty ? nil : appState.pendingLANReadStatusSyncs,
            readerSettings: ReaderSettings.load(),
            maxHistoryCount: appState.downloadStore.maxHistoryCount,
            discoverCount: savedDiscover > 0 ? savedDiscover : 4,
            categoryRandomPickCount: savedCatPick > 0 ? savedCatPick : 5,
            bookshelfSortRaw: defaults.string(forKey: "folioshelf.bookshelf.sort.v2") ?? ShelfSortOption.smartNextToRead.rawValue,
            bookshelfGridMode: defaults.bool(forKey: "folioshelf.bookshelf.grid_mode.v2"),
            libraryIsGrid: defaults.object(forKey: "folioshelf.library.isGrid") == nil ? true : defaults.bool(forKey: "folioshelf.library.isGrid"),
            recentLibrarySearches: defaults.stringArray(forKey: "folioshelf.recent_searches.v1") ?? [],
            recentReaderSearches: defaults.stringArray(forKey: "folioshelf.reader_search_history.v1") ?? [],
            shelfRoster: shelfRoster
        )
    }

    // MARK: - Low-Level Standard WebDAV HTTP Operations (Works 100% on Sideloaded iOS)

    nonisolated private static func basicAuthHeader(username: String, password: String) -> String? {
        guard !username.isEmpty || !password.isEmpty else { return nil }
        let raw = "\(username):\(password)"
        guard let data = raw.data(using: .utf8) else { return nil }
        return "Basic \(data.base64EncodedString())"
    }

    nonisolated private static func davRequest(
        url: URL,
        method: String,
        username: String,
        password: String
    ) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let auth = basicAuthHeader(username: username, password: password) {
            req.setValue(auth, forHTTPHeaderField: "Authorization")
        }
        return req
    }

    nonisolated private static func ensureRemoteBackupFolders(
        config: WebDAVBackupConfig,
        password: String
    ) async throws {
        guard let baseURL = config.normalizedBaseURL else {
            throw BackupSyncError.invalidURL
        }
        // 1. Verify base endpoint credentials with PROPFIND Depth: 0
        var probe = davRequest(url: baseURL, method: "PROPFIND", username: config.username, password: password)
        probe.setValue("0", forHTTPHeaderField: "Depth")
        let (probeData, probeResp) = try await davSession.data(for: probe)
        guard let http = probeResp as? HTTPURLResponse else {
            throw BackupSyncError.serverRejected(0, "无效响应")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw BackupSyncError.serverRejected(http.statusCode, "鉴权失败")
        }
        if !(200...299).contains(http.statusCode) && http.statusCode != 207 {
            let body = String(data: probeData.prefix(120), encoding: .utf8) ?? ""
            throw BackupSyncError.serverRejected(http.statusCode, body)
        }

        // 2. Ensure nested subfolder path segments exist via MKCOL
        var cursor = baseURL
        let sub = config.cleanedSubfolder
        if !sub.isEmpty {
            for comp in sub.split(separator: "/") {
                cursor.appendPathComponent(String(comp), isDirectory: true)
                try await davMkcol(url: cursor, username: config.username, password: password)
            }
        }
    }

    nonisolated private static func davMkcol(url: URL, username: String, password: String) async throws {
        let req = davRequest(url: url, method: "MKCOL", username: username, password: password)
        let (data, resp) = try await davSession.data(for: req)
        guard let http = resp as? HTTPURLResponse else { return }
        // 200/201/204 = created; 405/301/409 = already exists on most WebDAV servers (OpenList/Nextcloud/Nutstore)
        if (200...299).contains(http.statusCode) || http.statusCode == 405 || http.statusCode == 301 || http.statusCode == 409 {
            return
        }
        let body = String(data: data.prefix(120), encoding: .utf8) ?? ""
        throw BackupSyncError.serverRejected(http.statusCode, body)
    }

    nonisolated private static func davPut(
        url: URL,
        data: Data,
        contentType: String,
        username: String,
        password: String
    ) async throws {
        var req = davRequest(url: url, method: "PUT", username: username, password: password)
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        let (respData, resp) = try await davSession.upload(for: req, from: data)
        guard let http = resp as? HTTPURLResponse else {
            throw BackupSyncError.serverRejected(0, "无响应")
        }
        if (200...299).contains(http.statusCode) {
            return
        }
        let body = String(data: respData.prefix(140), encoding: .utf8) ?? ""
        throw BackupSyncError.serverRejected(http.statusCode, body)
    }

    nonisolated private static func davGet(url: URL, username: String, password: String) async throws -> Data {
        let req = davRequest(url: url, method: "GET", username: username, password: password)
        let (data, resp) = try await davSession.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw BackupSyncError.serverRejected(0, "无响应")
        }
        if (200...299).contains(http.statusCode) {
            return data
        }
        if http.statusCode == 404 {
            throw BackupSyncError.backupFileNotFound
        }
        let body = String(data: data.prefix(140), encoding: .utf8) ?? ""
        throw BackupSyncError.serverRejected(http.statusCode, body)
    }

    nonisolated private static func mirrorLocalCustomFontsToWebDAV(
        backupDirURL: URL,
        username: String,
        password: String,
        alreadyUploaded: Set<String>
    ) async -> Set<String> {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return [] }
        let localDir = docs.appendingPathComponent("CustomFonts", isDirectory: true)
        guard let localFonts = try? fm.contentsOfDirectory(at: localDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]),
              !localFonts.isEmpty else { return [] }

        let pending = localFonts.filter { !alreadyUploaded.contains($0.lastPathComponent) }
        guard !pending.isEmpty else { return [] }

        let fontsDirURL = backupDirURL.appendingPathComponent("CustomFonts", isDirectory: true)
        try? await davMkcol(url: fontsDirURL, username: username, password: password)

        var uploaded: Set<String> = []
        for fontURL in pending {
            guard let data = try? Data(contentsOf: fontURL) else { continue }
            let dest = fontsDirURL.appendingPathComponent(fontURL.lastPathComponent)
            if (try? await davPut(url: dest, data: data, contentType: "application/octet-stream", username: username, password: password)) != nil {
                uploaded.insert(fontURL.lastPathComponent)
            }
        }
        return uploaded
    }

    nonisolated private static func restoreCustomFontsFromWebDAV(
        backupDirURL: URL,
        username: String,
        password: String
    ) async -> Int {
        let fontsDirURL = backupDirURL.appendingPathComponent("CustomFonts", isDirectory: true)
        var req = davRequest(url: fontsDirURL, method: "PROPFIND", username: username, password: password)
        req.setValue("1", forHTTPHeaderField: "Depth")

        guard let (data, resp) = try? await davSession.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode) || http.statusCode == 207,
              let xml = String(data: data, encoding: .utf8) else {
            return 0
        }

        // Extract font filenames from WebDAV <href> tags safely across namespaces
        let pattern = "<(?:[A-Za-z0-9_]+:)?href[^>]*>([^<]+)</(?:[A-Za-z0-9_]+:)?href>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return 0
        }
        let nsXML = xml as NSString
        let matches = regex.matches(in: xml, range: NSRange(location: 0, length: nsXML.length))
        let allowedExts: Set<String> = ["ttf", "otf", "woff2", "woff", "ttc"]

        var fontNames: Set<String> = []
        for m in matches {
            let rawHref = nsXML.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            let decodedHref = rawHref.removingPercentEncoding ?? rawHref
            let last = URL(fileURLWithPath: decodedHref).lastPathComponent
            let ext = URL(fileURLWithPath: last).pathExtension.lowercased()
            if !last.isEmpty && allowedExts.contains(ext) {
                fontNames.insert(last)
            }
        }

        guard !fontNames.isEmpty else { return 0 }
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return 0 }
        let localDir = docs.appendingPathComponent("CustomFonts", isDirectory: true)
        try? fm.createDirectory(at: localDir, withIntermediateDirectories: true)

        var count = 0
        for name in fontNames {
            let dest = localDir.appendingPathComponent(name)
            if fm.fileExists(atPath: dest.path) { continue }
            let remoteURL = fontsDirURL.appendingPathComponent(name)
            if let fontData = try? await davGet(url: remoteURL, username: username, password: password),
               (try? fontData.write(to: dest, options: .atomic)) != nil {
                count += 1
            }
        }
        return count
    }
}

// MARK: - Direct UIKit Single-File Document Picker (asCopy: true — 100% Reliable on Sideloaded iOS)

@MainActor
final class NativeDocumentPickerPresenter: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    private static var activePresenter: NativeDocumentPickerPresenter?

    private let onPicked: (URL) -> Void
    private let onCancel: () -> Void
    private var didFinish: Bool = false

    private init(onPicked: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
        self.onPicked = onPicked
        self.onCancel = onCancel
    }

    static func presentSingleJSONFile(
        onPicked: @escaping (URL) -> Void,
        onCancel: @escaping () -> Void = {}
    ) {
        let presenter = NativeDocumentPickerPresenter(onPicked: onPicked, onCancel: onCancel)
        activePresenter = presenter
        presenter.presentWhenReady(contentTypes: [.json], asCopy: true, retriesRemaining: 2)
    }

    private func presentWhenReady(contentTypes: [UTType], asCopy: Bool, retriesRemaining: Int) {
        guard let topVC = Self.topMostViewController() else {
            finishWithCancel()
            return
        }

        if (topVC is UIAlertController || topVC.isBeingDismissed) && retriesRemaining > 0 {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 280_000_000)
                self?.presentWhenReady(contentTypes: contentTypes, asCopy: asCopy, retriesRemaining: retriesRemaining - 1)
            }
            return
        }

        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: asCopy)
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = self
        picker.presentationController?.delegate = self
        topVC.present(picker, animated: true)
    }

    private static func topMostViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        let keyWindow = activeScene?.windows.first(where: { $0.isKeyWindow }) ?? activeScene?.windows.first
        guard var top = keyWindow?.rootViewController else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }

    private func finishWithPick(_ url: URL) {
        guard !didFinish else { return }
        didFinish = true
        let callback = onPicked
        Self.activePresenter = nil
        callback(url)
    }

    private func finishWithCancel() {
        guard !didFinish else { return }
        didFinish = true
        let callback = onCancel
        Self.activePresenter = nil
        callback()
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        if let picked = urls.first {
            finishWithPick(picked)
        } else {
            finishWithCancel()
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finishWithCancel()
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        finishWithCancel()
    }
}
