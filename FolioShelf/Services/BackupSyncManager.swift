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

struct DualBackupExecutionSummary {
    let cloudSucceeded: Bool
    let lanSucceeded: Bool
    let lanSkippedForWAN: Bool
    let cloudError: String?
    let lanError: String?
    let payloadBytes: Int64
}

// MARK: - Dual WebDAV Backup Slots (Cloud 123pan + LAN Local PC)

enum WebDAVBackupSlot: String, CaseIterable, Identifiable {
    case cloud
    case lanPC

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cloud: return "云端备份（123盘 · 局域网与外网通用）"
        case .lanPC: return "本地电脑备份（仅局域网模式双写）"
        }
    }

    var shortTitle: String {
        switch self {
        case .cloud: return "云端（123盘）"
        case .lanPC: return "本地电脑（局域网）"
        }
    }

    var defaultsKey: String {
        switch self {
        case .cloud: return "folioshelf.webdav_backup_config.v1"
        case .lanPC: return "folioshelf.webdav_lan_backup_config.v1"
        }
    }

    var passwordAccount: String {
        switch self {
        case .cloud: return "webdav_backup_password"
        case .lanPC: return "lan_webdav_backup_password"
        }
    }

    var uploadedFontsKey: String {
        switch self {
        case .cloud: return "folioshelf.backup.uploaded_fonts.v1"
        case .lanPC: return "folioshelf.backup.lan_uploaded_fonts.v1"
        }
    }
}

struct WebDAVBackupConfig: Codable, Equatable {
    var endpointURLString: String = ""
    var username: String = ""
    var subfolder: String = "FolioShelf"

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
            raw = "http://" + raw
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

    static func load(slot: WebDAVBackupSlot = .cloud) -> WebDAVBackupConfig {
        guard let data = UserDefaults.standard.data(forKey: slot.defaultsKey),
              let decoded = try? JSONDecoder().decode(WebDAVBackupConfig.self, from: data) else {
            return WebDAVBackupConfig()
        }
        return decoded
    }

    func save(slot: WebDAVBackupSlot = .cloud) {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: slot.defaultsKey)
        }
    }

    static func clear(slot: WebDAVBackupSlot) {
        UserDefaults.standard.removeObject(forKey: slot.defaultsKey)
        savePassword("", slot: slot)
    }

    static func loadPassword(slot: WebDAVBackupSlot = .cloud) -> String {
        KeychainHelper.load(account: slot.passwordAccount) ?? ""
    }

    static func savePassword(_ password: String, slot: WebDAVBackupSlot = .cloud) {
        if password.isEmpty {
            KeychainHelper.delete(account: slot.passwordAccount)
        } else {
            KeychainHelper.save(password, account: slot.passwordAccount)
        }
    }

    // Backwards-compatible one-line recovery code carrying Cloud and optional LAN PC WebDAV configs
    private struct RecoveryEnvelope: Codable {
        let u: String
        let n: String
        let p: String
        let f: String
        var lu: String? = nil
        var ln: String? = nil
        var lp: String? = nil
        var lf: String? = nil
    }

    static func makeRecoveryCode(
        cloudConfig: WebDAVBackupConfig,
        cloudPassword: String,
        lanConfig: WebDAVBackupConfig?,
        lanPassword: String?
    ) -> String? {
        let primary = cloudConfig.isConfigured ? cloudConfig : (lanConfig ?? WebDAVBackupConfig())
        let primaryPass = cloudConfig.isConfigured ? cloudPassword : (lanPassword ?? "")
        guard primary.isConfigured else { return nil }

        var env = RecoveryEnvelope(
            u: primary.endpointURLString.trimmingCharacters(in: .whitespacesAndNewlines),
            n: primary.username.trimmingCharacters(in: .whitespacesAndNewlines),
            p: primaryPass,
            f: primary.cleanedSubfolder
        )
        if cloudConfig.isConfigured, let lan = lanConfig, lan.isConfigured {
            env.lu = lan.endpointURLString.trimmingCharacters(in: .whitespacesAndNewlines)
            env.ln = lan.username.trimmingCharacters(in: .whitespacesAndNewlines)
            env.lp = lanPassword ?? ""
            env.lf = lan.cleanedSubfolder
        }
        guard let data = try? JSONEncoder().encode(env) else { return nil }
        return Self.recoveryCodePrefix + data.base64EncodedString()
    }

    struct ParsedRecoveryCode {
        let cloudConfig: WebDAVBackupConfig
        let cloudPassword: String
        let lanConfig: WebDAVBackupConfig?
        let lanPassword: String?
    }

    static func parseRecoveryCode(_ rawCode: String) -> ParsedRecoveryCode? {
        let trimmed = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix(recoveryCodePrefix) else { return nil }
        let b64 = String(trimmed.dropFirst(recoveryCodePrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = Data(base64Encoded: b64),
              let env = try? JSONDecoder().decode(RecoveryEnvelope.self, from: data) else {
            return nil
        }
        let cloudCfg = WebDAVBackupConfig(endpointURLString: env.u, username: env.n, subfolder: env.f)
        guard cloudCfg.isConfigured else { return nil }

        var lanCfg: WebDAVBackupConfig? = nil
        var lanPwd: String? = nil
        if let lu = env.lu, !lu.isEmpty {
            let candidate = WebDAVBackupConfig(
                endpointURLString: lu,
                username: env.ln ?? "",
                subfolder: env.lf ?? "FolioShelf"
            )
            if candidate.isConfigured {
                lanCfg = candidate
                lanPwd = env.lp ?? ""
            }
        }
        return ParsedRecoveryCode(
            cloudConfig: cloudCfg,
            cloudPassword: env.p,
            lanConfig: lanCfg,
            lanPassword: lanPwd
        )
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
            return "尚未配置 WebDAV 备份地址。"
        case .invalidURL:
            return "WebDAV 地址格式无效，请检查是否包含 http:// 或 https://。"
        case .backupFileNotFound:
            return "远端尚未找到备份文件（FolioShelf-Backup.json）。"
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

// MARK: - Dual WebDAV (Cloud 123pan + LAN Local PC) + Local Mirror Backup Manager

@MainActor
final class BackupSyncManager: ObservableObject {
    nonisolated static let backupFileName = "FolioShelf-Backup.json"

    private static let autoEnabledKey = "folioshelf.backup.auto_enabled.v2"
    private static let lastCloudAtKey = "folioshelf.backup.last_at.v2"
    private static let lastLANAtKey = "folioshelf.backup.last_lan_at.v1"
    private static let lastBackupSizeKey = "folioshelf.backup.last_size.v2"

    @Published var cloudWebDAVConfig: WebDAVBackupConfig
    @Published var lanWebDAVConfig: WebDAVBackupConfig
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

    private nonisolated static var davSession: URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 120
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }

    var hasAnyWebDAVConfigured: Bool {
        cloudWebDAVConfig.isConfigured || lanWebDAVConfig.isConfigured
    }

    var formattedLastBackupSize: String {
        guard lastBackupSizeBytes > 0 else { return "" }
        return StorageMaintenanceManager.formattedBytes(lastBackupSizeBytes)
    }

    func formattedRelativeTime(_ date: Date?) -> String {
        guard let date else { return "尚未备份" }
        let rel = RelativeDateTimeFormatter()
        rel.locale = Locale(identifier: "zh_CN")
        rel.unitsStyle = .short
        return rel.localizedString(for: date, relativeTo: Date())
    }

    func config(for slot: WebDAVBackupSlot) -> WebDAVBackupConfig {
        slot == .cloud ? cloudWebDAVConfig : lanWebDAVConfig
    }

    init() {
        self.cloudWebDAVConfig = WebDAVBackupConfig.load(slot: .cloud)
        self.lanWebDAVConfig = WebDAVBackupConfig.load(slot: .lanPC)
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

    // MARK: - Configure / Disconnect WebDAV Slot

    func saveAndTestWebDAV(
        slot: WebDAVBackupSlot,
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
        if slot == .cloud { lastCloudError = nil } else { lastLANError = nil }
        defer { isBackingUp = false }

        try await Self.ensureRemoteBackupFolders(config: newCfg, password: password)

        newCfg.save(slot: slot)
        WebDAVBackupConfig.savePassword(password, slot: slot)
        if slot == .cloud {
            cloudWebDAVConfig = newCfg
        } else {
            lanWebDAVConfig = newCfg
        }
        isAutoBackupEnabled = true
        UserDefaults.standard.removeObject(forKey: slot.uploadedFontsKey)

        // Immediately write initial backup to this target
        let jsonData = try encodePayload(from: appState)
        try await uploadToSlot(slot: slot, config: newCfg, password: password, jsonData: jsonData)
    }

    func disconnectWebDAV(slot: WebDAVBackupSlot) {
        WebDAVBackupConfig.clear(slot: slot)
        UserDefaults.standard.removeObject(forKey: slot.uploadedFontsKey)
        if slot == .cloud {
            cloudWebDAVConfig = WebDAVBackupConfig()
            lastCloudError = nil
        } else {
            lanWebDAVConfig = WebDAVBackupConfig()
            lastLANError = nil
        }
    }

    func generateCurrentRecoveryCode() -> String? {
        WebDAVBackupConfig.makeRecoveryCode(
            cloudConfig: cloudWebDAVConfig,
            cloudPassword: WebDAVBackupConfig.loadPassword(slot: .cloud),
            lanConfig: lanWebDAVConfig.isConfigured ? lanWebDAVConfig : nil,
            lanPassword: lanWebDAVConfig.isConfigured ? WebDAVBackupConfig.loadPassword(slot: .lanPC) : nil
        )
    }

    // MARK: - Route-Aware Automatic & Manual Dual Backup Execution

    func scheduleAutoBackup(appState: AppState, delaySeconds: Double = 2.5) {
        debouncedBackupTask?.cancel()
        debouncedBackupTask = Task { [weak self, weak appState] in
            if delaySeconds > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            }
            guard let self, let appState, !Task.isCancelled else { return }
            self.writeLocalMirrorSnapshot(appState: appState)
            guard self.isAutoBackupEnabled, self.hasAnyWebDAVConfigured else { return }
            _ = try? await self.performDualBackupNow(appState: appState)
        }
    }

    /// Route-aware dual backup:
    /// - LAN mode: backs up to BOTH Cloud (123pan) AND Local PC in parallel.
    /// - WAN mode: backs up ONLY to Cloud (123pan) and cleanly skips Local PC without errors or timeouts.
    func performDualBackupNow(appState: AppState) async throws -> DualBackupExecutionSummary {
        writeLocalMirrorSnapshot(appState: appState)
        guard hasAnyWebDAVConfigured else {
            throw BackupSyncError.webdavNotConfigured
        }

        isBackingUp = true
        defer { isBackingUp = false }

        let jsonData = try encodePayload(from: appState)
        let isLAN = appState.routeManager.activeRoute.isLAN
        let cloudCfg = cloudWebDAVConfig
        let lanCfg = lanWebDAVConfig
        let cloudPwd = WebDAVBackupConfig.loadPassword(slot: .cloud)
        let lanPwd = WebDAVBackupConfig.loadPassword(slot: .lanPC)

        var cloudOk = false
        var cloudErr: String? = nil
        var lanOk = false
        var lanErr: String? = nil
        var lanSkipped = false

        // Run Cloud + LAN PC backups concurrently when in LAN mode
        async let cloudTask: (Bool, String?) = {
            guard cloudCfg.isConfigured else { return (false, nil) }
            do {
                try await self.uploadToSlot(
                    slot: .cloud,
                    config: cloudCfg,
                    password: cloudPwd,
                    jsonData: jsonData
                )
                return (true, nil)
            } catch {
                return (false, error.localizedDescription)
            }
        }()

        async let lanTask: (Bool, Bool, String?) = {
            guard lanCfg.isConfigured else { return (false, false, nil) }
            guard isLAN else {
                // WAN / Offline mode: strictly skip Local PC backup
                return (false, true, nil)
            }
            do {
                try await self.uploadToSlot(
                    slot: .lanPC,
                    config: lanCfg,
                    password: lanPwd,
                    jsonData: jsonData
                )
                return (true, false, nil)
            } catch {
                return (false, false, error.localizedDescription)
            }
        }()

        let (cOk, cErr) = await cloudTask
        let (lOk, lSkip, lErr) = await lanTask
        cloudOk = cOk
        cloudErr = cErr
        lanOk = lOk
        lanSkipped = lSkip
        lanErr = lErr

        lastCloudError = cloudErr
        lastLANError = lanSkipped ? nil : lanErr

        if !cloudOk && !lanOk {
            if let firstErr = cloudErr ?? lanErr {
                throw BackupSyncError.serverRejected(0, firstErr)
            }
            if lanSkipped && !cloudWebDAVConfig.isConfigured {
                throw BackupSyncError.serverRejected(0, "当前为外网模式，未配置云端 123 盘备份，本地电脑备份已跳过")
            }
        }

        return DualBackupExecutionSummary(
            cloudSucceeded: cloudOk,
            lanSucceeded: lanOk,
            lanSkippedForWAN: lanSkipped,
            cloudError: cloudErr,
            lanError: lanErr,
            payloadBytes: Int64(jsonData.count)
        )
    }

    private func encodePayload(from appState: AppState) throws -> Data {
        let payload = buildPayload(from: appState)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(payload)
    }

    private func uploadToSlot(
        slot: WebDAVBackupSlot,
        config: WebDAVBackupConfig,
        password: String,
        jsonData: Data
    ) async throws {
        guard let dirURL = config.backupDirectoryURL else {
            throw BackupSyncError.invalidURL
        }
        try await Self.ensureRemoteBackupFolders(config: config, password: password)
        let fileURL = dirURL.appendingPathComponent(Self.backupFileName)
        try await Self.davPut(url: fileURL, data: jsonData, contentType: "application/json", username: config.username, password: password)

        let alreadyUploaded = Set(UserDefaults.standard.stringArray(forKey: slot.uploadedFontsKey) ?? [])
        let newlyUploaded = await Self.mirrorLocalCustomFontsToWebDAV(
            backupDirURL: dirURL,
            username: config.username,
            password: password,
            alreadyUploaded: alreadyUploaded
        )
        if !newlyUploaded.isEmpty {
            let merged = Array(alreadyUploaded.union(newlyUploaded))
            UserDefaults.standard.set(merged, forKey: slot.uploadedFontsKey)
        }

        let now = Date()
        lastBackupSizeBytes = Int64(jsonData.count)
        UserDefaults.standard.set(jsonData.count, forKey: Self.lastBackupSizeKey)
        if slot == .cloud {
            lastCloudBackupAt = now
            lastCloudError = nil
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.lastCloudAtKey)
        } else {
            lastLANBackupAt = now
            lastLANError = nil
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.lastLANAtKey)
        }
    }

    /// Always maintains a lightweight local snapshot inside Documents/FolioShelf-Backup/ (visible in Files app).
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

    struct WebDAVRestoreSource {
        let primarySlot: WebDAVBackupSlot
        let primaryConfig: WebDAVBackupConfig
        let primaryPassword: String
        let pairedLANConfig: WebDAVBackupConfig?
        let pairedLANPassword: String?
    }

    func restore(
        payload: FolioShelfBackupPayload,
        webdavSource: WebDAVRestoreSource?,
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

        // 5. Save WebDAV binding(s) & restore custom fonts from WebDAV
        var restoredFonts = 0
        if let src = webdavSource {
            src.primaryConfig.save(slot: src.primarySlot)
            WebDAVBackupConfig.savePassword(src.primaryPassword, slot: src.primarySlot)
            if src.primarySlot == .cloud {
                cloudWebDAVConfig = src.primaryConfig
            } else {
                lanWebDAVConfig = src.primaryConfig
            }
            if let pairedLAN = src.pairedLANConfig, pairedLAN.isConfigured {
                pairedLAN.save(slot: .lanPC)
                WebDAVBackupConfig.savePassword(src.pairedLANPassword ?? "", slot: .lanPC)
                lanWebDAVConfig = pairedLAN
            }
            isAutoBackupEnabled = true

            if let dirURL = src.primaryConfig.backupDirectoryURL {
                restoredFonts = await Self.restoreCustomFontsFromWebDAV(
                    backupDirURL: dirURL,
                    username: src.primaryConfig.username,
                    password: src.primaryPassword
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

    // MARK: - Payload Assembly

    private func buildPayload(from appState: AppState) -> FolioShelfBackupPayload {
        let defaults = UserDefaults.standard
        let shortVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.8.0"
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

    // MARK: - Low-Level Standard WebDAV HTTP Operations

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
