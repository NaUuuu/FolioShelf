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

    // Server connection & credentials (stored solely in user's own private backup)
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

struct DualBackupExecutionSummary {
    let cloudSucceeded: Bool
    let lanSucceeded: Bool
    let lanSkippedForWAN: Bool
    let cloudError: String?
    let lanError: String?
    let payloadBytes: Int64
}

struct AvailableBackupOffer: Identifiable {
    let id = UUID()
    let sourceLabel: String
    let endpointBaseURL: URL
    let username: String
    let password: String
    let payload: FolioShelfBackupPayload
}

enum BackupSyncError: LocalizedError {
    case noServerConfigured
    case backupNotFound
    case invalidBackupFile
    case serverRejected(Int, String)

    var errorDescription: String? {
        switch self {
        case .noServerConfigured:
            return "请先配置并连接书库服务器。"
        case .backupNotFound:
            return "云端（123盘）和本地电脑尚未发现历史备份。"
        case .invalidBackupFile:
            return "备份文件格式无效或已损坏，无法解析。"
        case .serverRejected(let code, let detail):
            if code == 401 || code == 403 {
                return "备份鉴权失败（HTTP \(code)），请确认账号密码正确。"
            }
            if code == 404 {
                return "尚未找到云端备份记录。"
            }
            return "备份服务返回错误（HTTP \(code)）：\(detail)"
        }
    }
}

// MARK: - Zero-Config Unified Dual Backup Manager (Auto-Derived From Calibre Server Config!)

@MainActor
final class BackupSyncManager: ObservableObject {
    nonisolated static let backupFileName = "FolioShelf-Backup.json"
    nonisolated static let defaultLANBackupPort = 22021

    private static let autoEnabledKey = "folioshelf.backup.auto_enabled.v3"
    private static let lastCloudAtKey = "folioshelf.backup.last_cloud_at.v3"
    private static let lastLANAtKey = "folioshelf.backup.last_lan_at.v3"
    private static let lastBackupSizeKey = "folioshelf.backup.last_size.v3"
    private static let uploadedCloudFontsKey = "folioshelf.backup.cloud_fonts.v3"
    private static let uploadedLANFontsKey = "folioshelf.backup.lan_fonts.v3"

    @Published var isAutoBackupEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isAutoBackupEnabled, forKey: Self.autoEnabledKey)
        }
    }
    @Published private(set) var lastCloudBackupAt: Date?
    @Published private(set) var lastLANBackupAt: Date?
    @Published private(set) var lastBackupSizeBytes: Int64 = 0
    @Published private(set) var isBackingUp: Bool = false
    @Published private(set) var isRestoringShelfBooks: Bool = false
    @Published private(set) var shelfRestoreProgressText: String? = nil
    @Published private(set) var lastCloudError: String? = nil
    @Published private(set) var lastLANError: String? = nil

    private var debouncedBackupTask: Task<Void, Never>?

    private nonisolated static var syncSession: URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 90
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }

    var formattedLastBackupSize: String {
        guard lastBackupSizeBytes > 0 else { return "" }
        return StorageMaintenanceManager.formattedBytes(lastBackupSizeBytes)
    }

    func formattedRelativeTime(_ date: Date?) -> String {
        guard let date else { return "尚未同步" }
        let rel = RelativeDateTimeFormatter()
        rel.locale = Locale(identifier: "zh_CN")
        rel.unitsStyle = .short
        return rel.localizedString(for: date, relativeTo: Date())
    }

    init() {
        let cloudTs = UserDefaults.standard.double(forKey: Self.lastCloudAtKey)
        self.lastCloudBackupAt = cloudTs > 0 ? Date(timeIntervalSince1970: cloudTs) : nil
        let lanTs = UserDefaults.standard.double(forKey: Self.lastLANAtKey)
        self.lastLANBackupAt = lanTs > 0 ? Date(timeIntervalSince1970: lanTs) : nil
        self.lastBackupSizeBytes = Int64(UserDefaults.standard.integer(forKey: Self.lastBackupSizeKey))
        if UserDefaults.standard.object(forKey: Self.autoEnabledKey) == nil {
            self.isAutoBackupEnabled = true
        } else {
            self.isAutoBackupEnabled = UserDefaults.standard.bool(forKey: Self.autoEnabledKey)
        }
    }

    // MARK: - Zero-Config Auto-Derived Endpoints

    /// Cloud (123pan) backup endpoint derived directly from the configured WAN Calibre URL.
    nonisolated static func cloudBackupBaseURL(for config: ServerConfig) -> URL? {
        guard let wan = config.normalizedWANURL else { return nil }
        return wan.appendingPathComponent("_folioshelf_backup", isDirectory: true)
    }

    /// Local PC backup endpoint derived directly from the configured LAN Calibre host on port 22021.
    nonisolated static func lanPCBackupBaseURL(for config: ServerConfig) -> URL? {
        guard let lan = config.normalizedLANURL, let host = lan.host, !host.isEmpty else { return nil }
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = host
        comps.port = defaultLANBackupPort
        comps.path = "/_folioshelf_backup"
        return comps.url
    }

    // MARK: - Route-Aware Automatic & Manual Dual Backup

    func scheduleAutoBackup(appState: AppState, delaySeconds: Double = 2.5) {
        debouncedBackupTask?.cancel()
        debouncedBackupTask = Task { [weak self, weak appState] in
            if delaySeconds > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            }
            guard let self, let appState, !Task.isCancelled else { return }
            self.writeLocalMirrorSnapshot(appState: appState)
            guard self.isAutoBackupEnabled, appState.config.hasAnyServerURL else { return }
            _ = try? await self.performDualBackupNow(appState: appState)
        }
    }

    /// Zero-config route-aware dual backup:
    /// - LAN mode: automatically backs up in parallel to BOTH Local PC (LAN:22021) AND Cloud (WAN server).
    /// - WAN mode: automatically backs up ONLY to Cloud (WAN server) and skips Local PC cleanly.
    func performDualBackupNow(appState: AppState) async throws -> DualBackupExecutionSummary {
        writeLocalMirrorSnapshot(appState: appState)
        guard appState.config.hasAnyServerURL else {
            throw BackupSyncError.noServerConfigured
        }

        isBackingUp = true
        defer { isBackingUp = false }

        let jsonData = try encodePayload(from: appState)
        let config = appState.config
        let username = config.username
        let password = ServerConfig.loadPassword()
        let isLAN = appState.routeManager.activeRoute.isLAN

        let cloudBase = Self.cloudBackupBaseURL(for: config)
        let lanBase = Self.lanPCBackupBaseURL(for: config)

        let uploadedCloudFonts = Set(UserDefaults.standard.stringArray(forKey: Self.uploadedCloudFontsKey) ?? [])
        let uploadedLANFonts = Set(UserDefaults.standard.stringArray(forKey: Self.uploadedLANFontsKey) ?? [])

        async let cloudResult: (Bool, String?, Set<String>) = {
            guard let base = cloudBase else { return (false, nil, []) }
            do {
                try await Self.putBackupJSON(baseURL: base, data: jsonData, username: username, password: password)
                let newFonts = await Self.mirrorLocalFonts(baseURL: base, username: username, password: password, alreadyUploaded: uploadedCloudFonts)
                return (true, nil, newFonts)
            } catch {
                return (false, error.localizedDescription, [])
            }
        }()

        async let lanResult: (Bool, Bool, String?, Set<String>) = {
            guard let base = lanBase else { return (false, false, nil, []) }
            guard isLAN else {
                // WAN / Offline mode: strictly skip Local PC backup
                return (false, true, nil, [])
            }
            do {
                try await Self.putBackupJSON(baseURL: base, data: jsonData, username: username, password: password)
                let newFonts = await Self.mirrorLocalFonts(baseURL: base, username: username, password: password, alreadyUploaded: uploadedLANFonts)
                return (true, false, nil, newFonts)
            } catch {
                return (false, false, error.localizedDescription, [])
            }
        }()

        let (cOk, cErr, cFonts) = await cloudResult
        let (lOk, lSkip, lErr, lFonts) = await lanResult

        let now = Date()
        if cOk || lOk {
            lastBackupSizeBytes = Int64(jsonData.count)
            UserDefaults.standard.set(jsonData.count, forKey: Self.lastBackupSizeKey)
        }
        if cOk {
            lastCloudBackupAt = now
            lastCloudError = nil
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.lastCloudAtKey)
            if !cFonts.isEmpty {
                UserDefaults.standard.set(Array(uploadedCloudFonts.union(cFonts)), forKey: Self.uploadedCloudFontsKey)
            }
        } else {
            lastCloudError = cErr
        }

        if lOk {
            lastLANBackupAt = now
            lastLANError = nil
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.lastLANAtKey)
            if !lFonts.isEmpty {
                UserDefaults.standard.set(Array(uploadedLANFonts.union(lFonts)), forKey: Self.uploadedLANFontsKey)
            }
        } else {
            lastLANError = lSkip ? nil : lErr
        }

        if !cOk && !lOk {
            if let firstErr = cErr ?? lErr {
                throw BackupSyncError.serverRejected(0, firstErr)
            }
            throw BackupSyncError.noServerConfigured
        }

        return DualBackupExecutionSummary(
            cloudSucceeded: cOk,
            lanSucceeded: lOk,
            lanSkippedForWAN: lSkip,
            cloudError: cErr,
            lanError: lErr,
            payloadBytes: Int64(jsonData.count)
        )
    }

    // MARK: - Zero-Code Auto-Discovery Restore (Checks Both 123pan Cloud & Local PC, Picks Newest!)

    func discoverLatestServerBackup(
        config: ServerConfig,
        password: String,
        preferLAN: Bool
    ) async -> AvailableBackupOffer? {
        let username = config.username
        let cloudBase = Self.cloudBackupBaseURL(for: config)
        let lanBase = preferLAN ? Self.lanPCBackupBaseURL(for: config) : nil

        async let cloudOffer: AvailableBackupOffer? = {
            guard let base = cloudBase else { return nil }
            guard let data = try? await Self.getBackupJSON(baseURL: base, username: username, password: password),
                  let payload = try? JSONDecoder().decode(FolioShelfBackupPayload.self, from: data),
                  Self.isMeaningfulBackup(payload) else {
                return nil
            }
            return AvailableBackupOffer(
                sourceLabel: "云端 123 盘",
                endpointBaseURL: base,
                username: username,
                password: password,
                payload: payload
            )
        }()

        async let lanOffer: AvailableBackupOffer? = {
            guard let base = lanBase else { return nil }
            guard let data = try? await Self.getBackupJSON(baseURL: base, username: username, password: password),
                  let payload = try? JSONDecoder().decode(FolioShelfBackupPayload.self, from: data),
                  Self.isMeaningfulBackup(payload) else {
                return nil
            }
            return AvailableBackupOffer(
                sourceLabel: "本地电脑",
                endpointBaseURL: base,
                username: username,
                password: password,
                payload: payload
            )
        }()

        let offers = [await cloudOffer, await lanOffer].compactMap { $0 }
        return offers.max(by: { $0.payload.createdAt < $1.payload.createdAt })
    }

    /// Also supports discovering backup directly from whatever single URL the user just typed on a new phone.
    func discoverBackupFromAnyAddress(
        lanURLString: String,
        wanURLString: String,
        username: String,
        password: String
    ) async -> AvailableBackupOffer? {
        let tempCfg = ServerConfig(
            lanURLString: lanURLString,
            wanURLString: wanURLString,
            username: username,
            routePreference: .auto
        )
        // Check WAN server, LAN PC backup port, and LAN server directly (in case user entered WAN URL into LAN field)
        if let found = await discoverLatestServerBackup(config: tempCfg, password: password, preferLAN: true) {
            return found
        }
        if let lanAsDirect = tempCfg.normalizedLANURL?.appendingPathComponent("_folioshelf_backup", isDirectory: true),
           let data = try? await Self.getBackupJSON(baseURL: lanAsDirect, username: username, password: password),
           let payload = try? JSONDecoder().decode(FolioShelfBackupPayload.self, from: data),
           Self.isMeaningfulBackup(payload) {
            return AvailableBackupOffer(
                sourceLabel: "云端 123 盘",
                endpointBaseURL: lanAsDirect,
                username: username,
                password: password,
                payload: payload
            )
        }
        return nil
    }

    nonisolated private static func isMeaningfulBackup(_ payload: FolioShelfBackupPayload) -> Bool {
        !payload.readingStats.isEmpty || !payload.shelfRoster.isEmpty || payload.serverConfig.hasAnyServerURL
    }

    // MARK: - Local Mirror & Offline .json File Export / Import

    func writeLocalMirrorSnapshot(appState: AppState) {
        guard let data = try? encodePayload(from: appState) else { return }
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
            let dir = docs.appendingPathComponent("FolioShelf-Backup", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let fileURL = dir.appendingPathComponent(Self.backupFileName)
            try? data.write(to: fileURL, options: .atomic)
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

    // MARK: - Full Out-of-the-Box Restore

    func restore(
        payload: FolioShelfBackupPayload,
        remoteFontSource: (baseURL: URL, username: String, password: String)?,
        appState: AppState,
        autoDownloadShelfBooks: Bool = true
    ) async -> BackupRestoreSummary {
        let defaults = UserDefaults.standard

        // 1. Restore complete server config (merges any missing LAN/WAN URL from backup!) & password
        var mergedConfig = payload.serverConfig
        if mergedConfig.lanURLString.isEmpty && !appState.config.lanURLString.isEmpty {
            mergedConfig.lanURLString = appState.config.lanURLString
        }
        if mergedConfig.wanURLString.isEmpty && !appState.config.wanURLString.isEmpty {
            mergedConfig.wanURLString = appState.config.wanURLString
        }
        let effectivePassword = payload.serverPassword.isEmpty ? ServerConfig.loadPassword() : payload.serverPassword

        mergedConfig.save()
        ServerConfig.savePassword(effectivePassword)
        appState.config = mergedConfig
        appState.routeManager.updateConfig(mergedConfig)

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

        // 5. Restore custom fonts from backup server if available
        var restoredFonts = 0
        if let src = remoteFontSource {
            restoredFonts = await Self.restoreFontsFromServer(
                baseURL: src.baseURL,
                username: src.username,
                password: src.password
            )
        }

        // 6. Connect & authenticate with restored complete LAN/WAN config
        var connected = appState.isAuthenticated
        var connErr: String? = nil
        if mergedConfig.hasAnyServerURL {
            connErr = await appState.saveAndConnect(
                lanURL: mergedConfig.lanURLString,
                wanURL: mergedConfig.wanURLString,
                username: mergedConfig.username,
                password: effectivePassword,
                preference: mergedConfig.routePreference,
                suppressAutoRestoreCheck: true
            )
            connected = (connErr == nil)
        }

        // 7. Re-download missing Bookshelf books in background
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

    // MARK: - Payload Encoding

    private func encodePayload(from appState: AppState) throws -> Data {
        let payload = buildPayload(from: appState)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(payload)
    }

    private func buildPayload(from appState: AppState) -> FolioShelfBackupPayload {
        let defaults = UserDefaults.standard
        let shortVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.9.0"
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

    // MARK: - Unified HTTP /_folioshelf_backup/* Transport

    nonisolated private static func authHeader(username: String, password: String) -> String? {
        guard !username.isEmpty || !password.isEmpty else { return nil }
        guard let data = "\(username):\(password)".data(using: .utf8) else { return nil }
        return "Basic \(data.base64EncodedString())"
    }

    nonisolated private static func putBackupJSON(
        baseURL: URL,
        data: Data,
        username: String,
        password: String
    ) async throws {
        let url = baseURL.appendingPathComponent("latest")
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        if let auth = authHeader(username: username, password: password) {
            req.setValue(auth, forHTTPHeaderField: "Authorization")
        }
        let (respData, resp) = try await syncSession.upload(for: req, from: data)
        guard let http = resp as? HTTPURLResponse else {
            throw BackupSyncError.serverRejected(0, "无响应")
        }
        guard (200...299).contains(http.statusCode) else {
            let msg = String(data: respData.prefix(140), encoding: .utf8) ?? ""
            throw BackupSyncError.serverRejected(http.statusCode, msg)
        }
    }

    nonisolated private static func getBackupJSON(
        baseURL: URL,
        username: String,
        password: String
    ) async throws -> Data {
        let url = baseURL.appendingPathComponent("latest")
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        if let auth = authHeader(username: username, password: password) {
            req.setValue(auth, forHTTPHeaderField: "Authorization")
        }
        let (data, resp) = try await syncSession.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw BackupSyncError.serverRejected(0, "无响应")
        }
        if (200...299).contains(http.statusCode) {
            return data
        }
        if http.statusCode == 404 {
            throw BackupSyncError.backupNotFound
        }
        let msg = String(data: data.prefix(140), encoding: .utf8) ?? ""
        throw BackupSyncError.serverRejected(http.statusCode, msg)
    }

    private struct FontListResp: Decodable {
        let fonts: [String]
    }

    nonisolated private static func mirrorLocalFonts(
        baseURL: URL,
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

        var uploaded: Set<String> = []
        for fontURL in pending {
            guard let data = try? Data(contentsOf: fontURL) else { continue }
            let dest = baseURL
                .appendingPathComponent("fonts", isDirectory: true)
                .appendingPathComponent(fontURL.lastPathComponent)
            var req = URLRequest(url: dest)
            req.httpMethod = "PUT"
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            if let auth = authHeader(username: username, password: password) {
                req.setValue(auth, forHTTPHeaderField: "Authorization")
            }
            if let (_, resp) = try? await syncSession.upload(for: req, from: data),
               let http = resp as? HTTPURLResponse,
               (200...299).contains(http.statusCode) {
                uploaded.insert(fontURL.lastPathComponent)
            }
        }
        return uploaded
    }

    nonisolated private static func restoreFontsFromServer(
        baseURL: URL,
        username: String,
        password: String
    ) async -> Int {
        let listURL = baseURL.appendingPathComponent("fonts")
        var req = URLRequest(url: listURL)
        req.httpMethod = "GET"
        if let auth = authHeader(username: username, password: password) {
            req.setValue(auth, forHTTPHeaderField: "Authorization")
        }
        guard let (data, resp) = try? await syncSession.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let decoded = try? JSONDecoder().decode(FontListResp.self, from: data),
              !decoded.fonts.isEmpty else {
            return 0
        }

        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return 0 }
        let localDir = docs.appendingPathComponent("CustomFonts", isDirectory: true)
        try? fm.createDirectory(at: localDir, withIntermediateDirectories: true)

        var count = 0
        for name in decoded.fonts {
            let dest = localDir.appendingPathComponent(name)
            if fm.fileExists(atPath: dest.path) { continue }
            let fontURL = baseURL.appendingPathComponent("fonts", isDirectory: true).appendingPathComponent(name)
            var freq = URLRequest(url: fontURL)
            freq.httpMethod = "GET"
            if let auth = authHeader(username: username, password: password) {
                freq.setValue(auth, forHTTPHeaderField: "Authorization")
            }
            if let (fdata, fresp) = try? await syncSession.data(for: freq),
               let fhttp = fresp as? HTTPURLResponse,
               (200...299).contains(fhttp.statusCode),
               (try? fdata.write(to: dest, options: .atomic)) != nil {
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
