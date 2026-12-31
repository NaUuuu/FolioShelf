import Foundation
import SwiftUI

enum ActiveModalSheet: String, Identifiable {
    case settings
    case importBook

    var id: String { rawValue }
}

@MainActor
final class AppState: ObservableObject {
    static weak var shared: AppState?

    @Published var config: ServerConfig
    @Published var currentUser: UserInfo?
    @Published var isAuthenticated: Bool = false
    @Published var isBootstrapping: Bool = true
    @Published var authErrorMessage: String?
    @Published var activeModalSheet: ActiveModalSheet?
    @Published var libraryRefreshToken: UUID = UUID()
    @Published var bookMutationVersion: Int = 0
    @Published var readStatusOverrides: [Int: ReadStatusOption] = [:]

    /// Deferred Calibre write-back queue: reading status changes made while on WAN (read-only)
    /// or Offline are stored locally and automatically synced once connected to the LAN primary server.
    @Published var pendingLANReadStatusSyncs: [Int: ReadStatusOption] = [:]
    private static let pendingLANSyncKey = "folioshelf.pending_lan_read_status.v1"

    /// True ONLY when authenticated against the primary LAN server (WAN backend is strictly read-only).
    var canWriteToServer: Bool {
        isAuthenticated && routeManager.activeRoute.isLAN
    }

    var isWANReadOnly: Bool {
        routeManager.activeRoute.isWAN
    }

    // Global import/share-in staging state
    @Published var pendingImportFiles: [IncomingBookFile] = []
    @Published var importTargetBook: BookDetail? = nil
    private var hasPendingExternalImportPrompt: Bool = false
    private var recentlyHandledExternalURLs: [String: Date] = [:]

    // Active full-screen Reader presentation
    @Published var activeReaderRecord: DownloadRecord? = nil

    // Automatic Bookshelf Update Sync state
    @Published var isSyncingBookshelf: Bool = false
    @Published var lastSyncedBookTitles: [String] = []
    private var lastBookshelfSyncAt: Date? = nil
    private var syncingBookIds: Set<Int> = []

    // Zero-config new-device auto-restore offer (shown automatically on fresh install right after login!)
    @Published var pendingAutoRestoreOffer: AvailableBackupOffer? = nil
    private var didCheckFreshInstallBackup: Bool = false

    let routeManager: NetworkRouteManager
    let api: CalibreAPIClient
    let recommendationEngine: RecommendationEngine
    let downloadStore: DownloadHistoryStore
    let analyticsStore: ReadingAnalyticsStore
    let backupManager: BackupSyncManager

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
        self.analyticsStore = ReadingAnalyticsStore()
        self.backupManager = BackupSyncManager()

        // Restore persisted pending LAN read-status write-back queue
        if let raw = UserDefaults.standard.dictionary(forKey: Self.pendingLANSyncKey) as? [String: String] {
            var restored: [Int: ReadStatusOption] = [:]
            for (k, v) in raw {
                if let bid = Int(k), let st = ReadStatusOption(rawValue: v) {
                    restored[bid] = st
                }
            }
            self.pendingLANReadStatusSyncs = restored
            for (bid, st) in restored {
                self.readStatusOverrides[bid] = st
            }
        }

        rm.onRouteChanged = { [weak self] newRoute in
            guard let self else { return }
            self.api.invalidateAuthState()
            if newRoute.isLAN {
                Task { [weak self] in
                    await self?.flushPendingLANWritesIfPossible()
                }
            }
        }

        self.analyticsStore.onStatusSyncNeeded = { [weak self] bookId, newStatus in
            guard let self else { return }
            self.readStatusOverrides[bookId] = newStatus
            Task { [weak self] in
                guard let self else { return }
                await self.syncOrQueueReadStatus(bookId: bookId, status: newStatus)
            }
        }

        self.analyticsStore.onDataMutated = { [weak self] in
            guard let self else { return }
            self.backupManager.scheduleAutoBackup(appState: self, delaySeconds: 3.0)
        }

        self.downloadStore.onDataMutated = { [weak self] in
            guard let self else { return }
            self.backupManager.scheduleAutoBackup(appState: self, delaySeconds: 2.5)
        }

        self.downloadStore.evictionPriorityProvider = { [weak self] records in
            guard let self else { return records.reversed().map(\.id) }
            // Automatic quota eviction ranks purely by least-likely-to-read (ignores file size)
            return self.analyticsStore.rankCleanupCandidates(records, considerFileSize: false).map { $0.record.id }
        }

        AppState.shared = self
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
        defer {
            isBootstrapping = false
            analyticsStore.evaluatePassiveStatusTransitions()
            scanDocumentsInbox()
            presentPendingImportIfReady()
            Task { [weak self] in
                guard let self else { return }
                _ = await self.runAutomaticStorageMaintenance(force: false)
            }
        }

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
            if routeManager.activeRoute.isLAN {
                Task { [weak self] in
                    await self?.flushPendingLANWritesIfPossible()
                }
            }
        } catch {
            isAuthenticated = false
            authErrorMessage = error.localizedDescription
        }
    }

    func saveAndConnect(
        lanURL: String,
        wanURL: String,
        username: String,
        password: String,
        preference: RoutePreference,
        suppressAutoRestoreCheck: Bool = false
    ) async -> String? {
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
            presentPendingImportIfReady()
            if routeManager.activeRoute.isLAN {
                Task { [weak self] in
                    await self?.flushPendingLANWritesIfPossible()
                }
            }
            if !suppressAutoRestoreCheck {
                await checkForFreshInstallCloudRestoreIfNeeded()
            }
            // Only schedule auto-backup if we are NOT prompting to overwrite empty state from an existing cloud backup
            if pendingAutoRestoreOffer == nil && (!analyticsStore.statsByBookId.isEmpty || !downloadStore.records.isEmpty) {
                backupManager.scheduleAutoBackup(appState: self, delaySeconds: 2.0)
            }
            return nil
        } catch {
            isAuthenticated = false
            return error.localizedDescription
        }
    }

    /// On a fresh install (no local reading records or bookshelf books), automatically checks
    /// the connected server (123pan / local PC) for an existing backup and offers 1-tap restore!
    func checkForFreshInstallCloudRestoreIfNeeded() async {
        guard !didCheckFreshInstallBackup else { return }
        guard analyticsStore.statsByBookId.isEmpty && downloadStore.records.isEmpty else {
            didCheckFreshInstallBackup = true
            return
        }
        didCheckFreshInstallBackup = true
        let password = ServerConfig.loadPassword()
        if let offer = await backupManager.discoverBackupFromAnyAddress(
            lanURLString: config.lanURLString,
            wanURLString: config.wanURLString,
            username: config.username,
            password: password
        ) {
            pendingAutoRestoreOffer = offer
        }
    }

    func effectiveReadStatus(for book: BookSummary) -> ReadStatusOption {
        let serverStatus = ReadStatusOption.resolve(readStatus: book.readStatus, read: book.read, inProgress: book.inProgress)
        if let override = readStatusOverrides[book.id] {
            return override
        }
        return analyticsStore.effectiveStatus(for: book.id, serverFallback: serverStatus)
    }

    func updateReadStatus(
        bookId: Int,
        status: ReadStatusOption,
        isManual: Bool = true,
        title: String = "",
        authors: [String] = [],
        tags: [String] = []
    ) async throws {
        if isManual {
            analyticsStore.applyManualStatus(bookId: bookId, status: status, title: title, authors: authors, tags: tags)
        }
        readStatusOverrides[bookId] = status
        if canWriteToServer {
            do {
                try await api.setBookReadStatus(bookId: bookId, status: status)
                removePendingLANReadStatus(bookId: bookId)
            } catch {
                // Keep locally & queue for LAN retry so user never loses state transitions
                enqueuePendingLANReadStatus(bookId: bookId, status: status)
                throw error
            }
        } else {
            // WAN (read-only) or Offline: defer Calibre write-back until connected to LAN
            enqueuePendingLANReadStatus(bookId: bookId, status: status)
        }
    }

    func syncOrQueueReadStatus(bookId: Int, status: ReadStatusOption) async {
        if canWriteToServer {
            do {
                try await api.setBookReadStatus(bookId: bookId, status: status)
                removePendingLANReadStatus(bookId: bookId)
            } catch {
                enqueuePendingLANReadStatus(bookId: bookId, status: status)
            }
        } else {
            enqueuePendingLANReadStatus(bookId: bookId, status: status)
        }
    }

    func enqueuePendingLANReadStatus(bookId: Int, status: ReadStatusOption) {
        pendingLANReadStatusSyncs[bookId] = status
        persistPendingLANReadStatus()
        backupManager.scheduleAutoBackup(appState: self, delaySeconds: 3.0)
    }

    func removePendingLANReadStatus(bookId: Int) {
        guard pendingLANReadStatusSyncs.removeValue(forKey: bookId) != nil else { return }
        persistPendingLANReadStatus()
    }

    func replacePendingLANReadStatuses(_ restored: [Int: ReadStatusOption]) {
        pendingLANReadStatusSyncs = restored
        for (bid, st) in restored {
            readStatusOverrides[bid] = st
        }
        persistPendingLANReadStatus()
    }

    private func persistPendingLANReadStatus() {
        var encoded: [String: String] = [:]
        for (k, v) in pendingLANReadStatusSyncs {
            encoded[String(k)] = v.rawValue
        }
        UserDefaults.standard.set(encoded, forKey: Self.pendingLANSyncKey)
    }

    /// Flushes all deferred reading-status changes to the primary LAN Calibre server.
    @discardableResult
    func flushPendingLANWritesIfPossible() async -> Int {
        guard routeManager.activeRoute.isLAN, !pendingLANReadStatusSyncs.isEmpty else { return 0 }
        // Ensure logged in against LAN server if route just flipped from WAN -> LAN
        if !isAuthenticated {
            let password = ServerConfig.loadPassword()
            if let user = try? await api.login(username: config.username, password: password) {
                currentUser = user
                isAuthenticated = true
            } else {
                return 0
            }
        }

        let snapshot = pendingLANReadStatusSyncs
        var syncedCount = 0
        for (bookId, status) in snapshot {
            guard routeManager.activeRoute.isLAN else { break }
            do {
                try await api.setBookReadStatus(bookId: bookId, status: status)
                // Only clear if status wasn't superseded while request was in flight
                if pendingLANReadStatusSyncs[bookId] == status {
                    pendingLANReadStatusSyncs.removeValue(forKey: bookId)
                }
                syncedCount += 1
            } catch {
                // Leave in queue for next LAN opportunity
                continue
            }
        }
        if syncedCount > 0 {
            persistPendingLANReadStatus()
            backupManager.scheduleAutoBackup(appState: self, delaySeconds: 2.0)
            CopyFeedbackCenter.shared.showNotice("已将 \(syncedCount) 条阅读状态同步回局域网书库")
        }
        return syncedCount
    }

    @discardableResult
    func runAutomaticStorageMaintenance(force: Bool = false, wipeAllCaches: Bool = false) async -> Int64 {
        let activeEntries = downloadStore.records.map { rec in
            (bookId: rec.bookId, format: rec.format, fileURL: downloadStore.localFileURL(for: rec))
        }
        return await StorageMaintenanceManager.performMaintenance(
            activeShelfEntries: activeEntries,
            force: force,
            wipeAllCaches: wipeAllCaches
        )
    }

    func openReader(for record: DownloadRecord) {
        if let current = activeReaderRecord, current.id != record.id {
            activeReaderRecord = nil
            Task {
                try? await Task.sleep(nanoseconds: 180_000_000)
                activeReaderRecord = record
            }
        } else {
            activeReaderRecord = record
        }
    }

    // MARK: - Automatic Bookshelf Update Sync & Multi-Anchor Relocation

    /// Checks a single local shelf book against the server; if the file was modified on PC,
    /// downloads the updated file, atomically replaces it on the Bookshelf, and relocates
    /// the reading position, bookmarks, and highlights using ContentAnchorRelocator.
    func syncSingleBookshelfRecordIfUpdated(
        _ record: DownloadRecord
    ) async -> (updatedRecord: DownloadRecord, relocated: RelocatedBookPositions)? {
        guard isAuthenticated, !syncingBookIds.contains(record.bookId) else { return nil }
        syncingBookIds.insert(record.bookId)
        defer { syncingBookIds.remove(record.bookId) }

        do {
            let detail = try await api.fetchBookDetail(id: record.bookId, forceRefresh: true)
            let normalizedFmt = record.format.uppercased()
            guard let matchedFormat = detail.formats.first(where: { $0.format.uppercased() == normalizedFmt }) else {
                return nil
            }

            let remoteSig = await api.fetchRemoteFileSignature(
                contentPath: matchedFormat.contentUrl,
                bookLastModified: detail.lastModified,
                formatSizeBytes: matchedFormat.sizeBytes
            )

            // Determine whether the remote file actually changed
            let needsUpdate: Bool
            if let existingSig = record.remoteFileSignature, !existingSig.isEmpty {
                needsUpdate = (remoteSig != nil && remoteSig != existingSig)
            } else {
                // Legacy record saved before auto-sync existed: compare byte size first;
                // if size changed meaningfully (>512B), sync now; otherwise record baseline signature.
                if let serverSize = matchedFormat.sizeBytes, abs(serverSize - record.fileSize) > 512 {
                    needsUpdate = true
                } else {
                    downloadStore.updateRemoteSignature(
                        recordId: record.id,
                        signature: remoteSig,
                        lastModified: detail.lastModified
                    )
                    needsUpdate = false
                }
            }

            guard needsUpdate else { return nil }

            // Download updated ebook file (prefer content_url for exact file, fallback to download_url)
            let dlPath = matchedFormat.downloadUrl
            let fallbackName = "\(detail.title) - \(detail.authorsDisplay).\(matchedFormat.format.lowercased())"
            let (tempURL, suggestedName) = try await api.downloadBook(
                downloadPath: dlPath,
                fallbackFileName: fallbackName
            ) { _ in }

            // Refresh cover image too if available
            var freshCoverData: Data? = nil
            if let coverPath = detail.coverUrl {
                let (_, cData) = await api.loadCoverImage(relativePath: coverPath)
                freshCoverData = cData
            }

            let updatedRecord = try downloadStore.replaceRecordFile(
                existingRecordId: record.id,
                book: detail,
                format: matchedFormat.format,
                tempFileURL: tempURL,
                suggestedFileName: suggestedName,
                coverData: freshCoverData,
                remoteFileSignature: remoteSig,
                remoteLastModified: detail.lastModified
            )

            // Parse updated ebook & relocate reading position + bookmarks + highlights off the main thread
            let updatedFileURL = downloadStore.localFileURL(for: updatedRecord)
            let existingStats = analyticsStore.stats(for: record.bookId)

            var relocatedPositions = RelocatedBookPositions(
                readingPosition: nil,
                updatedBookmarks: existingStats?.bookmarks ?? [],
                updatedHighlights: existingStats?.highlights ?? []
            )

            if let stats = existingStats, EbookParser.isFormatNativelyReadable(updatedRecord.format) {
                if let parsed = try? await Task.detached(priority: .userInitiated, operation: {
                    try EbookParser.parse(
                        bookId: updatedRecord.bookId,
                        fallbackTitle: updatedRecord.title,
                        fallbackAuthor: updatedRecord.authors,
                        format: updatedRecord.format,
                        fileURL: updatedFileURL
                    )
                }).value {
                    let relocated = await Task.detached(priority: .userInitiated) {
                        ContentAnchorRelocator.relocateAll(stats: stats, in: parsed)
                    }.value
                    analyticsStore.applyRelocatedPositions(bookId: updatedRecord.bookId, relocated: relocated)
                    relocatedPositions = relocated
                }
            }

            return (updatedRecord, relocatedPositions)
        } catch {
            return nil
        }
    }

    /// Scans all books currently on the local Bookshelf and auto-updates any book modified on PC.
    @discardableResult
    func syncBookshelfUpdatesIfNeeded(force: Bool = false) async -> [String] {
        guard isAuthenticated, !downloadStore.records.isEmpty else { return [] }
        if !force, let last = lastBookshelfSyncAt, Date().timeIntervalSince(last) < 120 {
            return []
        }
        guard !isSyncingBookshelf else { return [] }

        isSyncingBookshelf = true
        lastBookshelfSyncAt = Date()
        defer { isSyncingBookshelf = false }

        let snapshot = downloadStore.records
        var updatedTitles: [String] = []

        for rec in snapshot {
            if let result = await syncSingleBookshelfRecordIfUpdated(rec) {
                updatedTitles.append(result.updatedRecord.title)
            }
        }

        if !updatedTitles.isEmpty {
            lastSyncedBookTitles = updatedTitles
            let summary = updatedTitles.count == 1
                ? "《\(updatedTitles[0])》已自动更新并同步阅读位置与书签"
                : "已自动更新书架中 \(updatedTitles.count) 本书并同步阅读位置"
            CopyFeedbackCenter.shared.showNotice(summary)
        }
        return updatedTitles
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
                if routeManager.activeRoute.isLAN {
                    _ = await flushPendingLANWritesIfPossible()
                }
            }
        }
    }

    func notifyCatalogMutated() {
        api.clearResponseCache()
        bookMutationVersion += 1
        libraryRefreshToken = UUID()
    }

    func openSettings() {
        activeModalSheet = .settings
    }

    func openImportSheet(targetBook: BookDetail? = nil) {
        guard canWriteToServer else {
            CopyFeedbackCenter.shared.showNotice("当前为外网只读模式，请在连接局域网后上传或编辑书籍")
            return
        }
        importTargetBook = targetBook
        hasPendingExternalImportPrompt = false
        activeModalSheet = .importBook
    }

    /// Stages a file URL received from iOS Files / iCloud Drive / "Share / Open In" from another app.
    /// Uses NSFileCoordinator so iCloud & FileProvider files materialize safely before copying.
    @discardableResult
    nonisolated static func stageFileToCache(from url: URL) -> IncomingBookFile? {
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

        var copySucceeded = false
        var coordError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordError) { readableURL in
            if FileManager.default.fileExists(atPath: stagedURL.path) {
                try? FileManager.default.removeItem(at: stagedURL)
            }
            if (try? FileManager.default.copyItem(at: readableURL, to: stagedURL)) != nil {
                copySucceeded = true
            } else if let raw = try? Data(contentsOf: readableURL),
                      (try? raw.write(to: stagedURL, options: .atomic)) != nil {
                copySucceeded = true
            }
        }

        // Fallback if NSFileCoordinator reported an error on a plain local Inbox file
        if !copySucceeded {
            if FileManager.default.fileExists(atPath: stagedURL.path) {
                try? FileManager.default.removeItem(at: stagedURL)
            }
            if (try? FileManager.default.copyItem(at: url, to: stagedURL)) != nil {
                copySucceeded = true
            } else if let raw = try? Data(contentsOf: url),
                      (try? raw.write(to: stagedURL, options: .atomic)) != nil {
                copySucceeded = true
            }
        }

        guard copySucceeded else {
            try? FileManager.default.removeItem(at: inboxDir)
            return nil
        }

        // If iOS placed a copy in our Documents/Inbox, remove the Inbox copy now that it's safely staged
        if url.path.contains("/Documents/Inbox/") {
            try? FileManager.default.removeItem(at: url)
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: stagedURL.path)
        let size = (attrs?[.size] as? Int64) ?? 0
        return IncomingBookFile(
            id: UUID(),
            url: stagedURL,
            fileName: originalName,
            fileExtension: stagedURL.pathExtension.lowercased(),
            fileSize: size
        )
    }

    @discardableResult
    func stageIncomingFile(from url: URL) -> IncomingBookFile? {
        Self.stageFileToCache(from: url)
    }

    /// Receives a shared/opened file URL from another app via `.onOpenURL` or `UIApplicationDelegate`.
    func handleExternalOpenURL(_ url: URL) {
        guard url.isFileURL else { return }
        let key = url.standardizedFileURL.path
        let now = Date()
        recentlyHandledExternalURLs = recentlyHandledExternalURLs.filter { now.timeIntervalSince($0.value) < 4.0 }
        if recentlyHandledExternalURLs[key] != nil {
            return
        }
        recentlyHandledExternalURLs[key] = now

        Task {
            let staged = await Task.detached(priority: .userInitiated) {
                AppState.stageFileToCache(from: url)
            }.value

            guard let staged else {
                CopyFeedbackCenter.shared.showNotice("无法读取分享的文件：\(url.lastPathComponent)")
                return
            }

            enqueueStagedExternalFile(staged)
        }
    }

    /// Scans `Documents/Inbox/` for any files copied in by iOS "Copy to FolioShelf / Open In".
    func scanDocumentsInbox() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let inboxURL = docs.appendingPathComponent("Inbox", isDirectory: true)
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: inboxURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ), !contents.isEmpty else {
            return
        }

        Task {
            var newlyStaged: [IncomingBookFile] = []
            for fileURL in contents {
                if let staged = await Task.detached(priority: .userInitiated, operation: {
                    AppState.stageFileToCache(from: fileURL)
                }).value {
                    newlyStaged.append(staged)
                }
            }
            for item in newlyStaged {
                enqueueStagedExternalFile(item)
            }
        }
    }

    private func enqueueStagedExternalFile(_ staged: IncomingBookFile) {
        if !pendingImportFiles.contains(where: { $0.fileName == staged.fileName && $0.fileSize == staged.fileSize }) {
            pendingImportFiles.append(staged)
        }
        importTargetBook = nil
        hasPendingExternalImportPrompt = true
        presentPendingImportIfReady()
    }

    /// Presents the Import Book sheet once startup finishes and the window hierarchy is ready.
    func presentPendingImportIfReady() {
        guard hasPendingExternalImportPrompt, !pendingImportFiles.isEmpty else { return }
        guard !isBootstrapping else { return }

        if !isAuthenticated {
            CopyFeedbackCenter.shared.showNotice("已接收 \(pendingImportFiles.count) 个文件，请先连接服务器")
            return
        }

        if !routeManager.activeRoute.isLAN {
            hasPendingExternalImportPrompt = false
            CopyFeedbackCenter.shared.showNotice("当前为外网只读模式，请回到局域网后再上传书籍")
            clearStagedImportFiles()
            return
        }

        hasPendingExternalImportPrompt = false
        Task {
            // Brief yield ensures UIKit's root window is fully attached on cold launch before presenting a sheet.
            try? await Task.sleep(nanoseconds: 180_000_000)
            if activeModalSheet != .importBook {
                activeModalSheet = .importBook
            }
        }
    }

    func clearStagedImportFiles() {
        for file in pendingImportFiles {
            try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent())
        }
        pendingImportFiles.removeAll()
        importTargetBook = nil
        hasPendingExternalImportPrompt = false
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
