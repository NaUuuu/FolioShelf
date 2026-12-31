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
    var schemaVersion: Int = 1
    var createdAt: Date = Date()
    var appVersion: String = ""

    // Server connection & credentials (stored solely in user's own private iCloud Drive folder)
    var serverConfig: ServerConfig
    var serverPassword: String

    // Full permanent reading archive (progress, anchors, sessions, bookmarks, highlights, status, taste)
    var readingStats: [Int: BookReadingStats]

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

    // Lightweight roster of books currently on Bookshelf (re-downloaded automatically on new device!)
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

enum BackupSyncError: LocalizedError {
    case folderNotBound
    case bookmarkExpired
    case backupFileNotFound
    case invalidBackupFile

    var errorDescription: String? {
        switch self {
        case .folderNotBound: return "尚未绑定 iCloud 备份文件夹"
        case .bookmarkExpired: return "iCloud 文件夹访问权限已过期，请重新选择备份文件夹"
        case .backupFileNotFound: return "该文件夹中未找到 FolioShelf-AutoBackup.json 备份文件"
        case .invalidBackupFile: return "备份文件格式无效或已损坏"
        }
    }
}

/// Manages automatic, zero-entitlement iCloud Drive folder backup & one-tap out-of-the-box restore
/// using iOS Security-Scoped Bookmarks + NSFileCoordinator.
/// Works 100% reliably on unsigned / sideloaded IPAs regardless of signing certificate or Bundle ID!
@MainActor
final class BackupSyncManager: ObservableObject {
    static let backupFileName = "FolioShelf-AutoBackup.json"
    private static let bookmarkKey = "folioshelf.icloud_backup_folder_bookmark.v1"
    private static let folderNameKey = "folioshelf.icloud_backup_folder_name.v1"
    private static let lastBackupAtKey = "folioshelf.icloud_backup_last_at.v1"
    private static let lastBackupSizeKey = "folioshelf.icloud_backup_last_size.v1"
    private static let autoEnabledKey = "folioshelf.icloud_backup_auto_enabled.v1"

    @Published private(set) var boundFolderName: String?
    @Published private(set) var lastBackupAt: Date?
    @Published private(set) var lastBackupSizeBytes: Int64 = 0
    @Published private(set) var isBackingUp: Bool = false
    @Published private(set) var isRestoringShelf: Bool = false
    @Published private(set) var shelfRestoreProgressText: String? = nil
    @Published private(set) var lastErrorMessage: String? = nil
    @Published var isAutoBackupEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isAutoBackupEnabled, forKey: Self.autoEnabledKey)
        }
    }

    private var debouncedBackupTask: Task<Void, Never>?

    var hasBoundFolder: Bool {
        UserDefaults.standard.data(forKey: Self.bookmarkKey) != nil
    }

    var formattedLastBackupSize: String {
        guard lastBackupSizeBytes > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: lastBackupSizeBytes, countStyle: .file)
    }

    var formattedLastBackupTime: String {
        guard let date = lastBackupAt else { return "尚未备份" }
        let rel = RelativeDateTimeFormatter()
        rel.locale = Locale(identifier: "zh_CN")
        rel.unitsStyle = .short
        return rel.localizedString(for: date, relativeTo: Date())
    }

    init() {
        self.boundFolderName = UserDefaults.standard.string(forKey: Self.folderNameKey)
        let ts = UserDefaults.standard.double(forKey: Self.lastBackupAtKey)
        self.lastBackupAt = ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        self.lastBackupSizeBytes = Int64(UserDefaults.standard.integer(forKey: Self.lastBackupSizeKey))
        if UserDefaults.standard.object(forKey: Self.autoEnabledKey) == nil {
            self.isAutoBackupEnabled = true
        } else {
            self.isAutoBackupEnabled = UserDefaults.standard.bool(forKey: Self.autoEnabledKey)
        }
    }

    // MARK: - Bind / Unbind iCloud Drive Folder

    func bindBackupFolder(_ folderURL: URL, appState: AppState) async throws {
        isBackingUp = true
        lastErrorMessage = nil
        defer { isBackingUp = false }

        let accessed = folderURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { folderURL.stopAccessingSecurityScopedResource() }
        }

        // On iOS, full bookmarkData (options: []) preserves security-scoped access for iCloud Drive FileProvider folders;
        // fall back to .minimalBookmark if a provider prefers minimal bookmarks.
        let bookmark: Data
        if let full = try? folderURL.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            bookmark = full
        } else {
            bookmark = try folderURL.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        }
        UserDefaults.standard.set(bookmark, forKey: Self.bookmarkKey)
        let name = folderURL.lastPathComponent.isEmpty ? "iCloud 云盘" : folderURL.lastPathComponent
        UserDefaults.standard.set(name, forKey: Self.folderNameKey)
        boundFolderName = name
        isAutoBackupEnabled = true

        // Immediately write the initial backup directly using the currently accessed folderURL
        try await writeBackupPayload(to: folderURL, appState: appState, manageSecurityScope: false)
    }

    func unbindBackupFolder() {
        debouncedBackupTask?.cancel()
        UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
        UserDefaults.standard.removeObject(forKey: Self.folderNameKey)
        boundFolderName = nil
        lastErrorMessage = nil
    }

    // MARK: - Automatic & Manual Backup Execution

    func scheduleAutoBackup(appState: AppState, delaySeconds: Double = 2.5) {
        guard isAutoBackupEnabled, hasBoundFolder else { return }
        debouncedBackupTask?.cancel()
        debouncedBackupTask = Task { [weak self, weak appState] in
            if delaySeconds > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            }
            guard let self, let appState, !Task.isCancelled else { return }
            try? await self.performBackupNow(appState: appState)
        }
    }

    func performBackupNow(appState: AppState) async throws {
        guard let bookmarkData = UserDefaults.standard.data(forKey: Self.bookmarkKey) else {
            throw BackupSyncError.folderNotBound
        }

        var isStale = false
        guard let folderURL = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            lastErrorMessage = BackupSyncError.bookmarkExpired.localizedDescription
            throw BackupSyncError.bookmarkExpired
        }

        isBackingUp = true
        lastErrorMessage = nil
        defer { isBackingUp = false }

        try await writeBackupPayload(to: folderURL, appState: appState, manageSecurityScope: true)

        // Refresh bookmark if iOS marked it stale
        if isStale {
            let accessed = folderURL.startAccessingSecurityScopedResource()
            if let refreshed = try? folderURL.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                UserDefaults.standard.set(refreshed, forKey: Self.bookmarkKey)
            }
            if accessed { folderURL.stopAccessingSecurityScopedResource() }
        }
    }

    private func writeBackupPayload(to folderURL: URL, appState: AppState, manageSecurityScope: Bool) async throws {
        let payload = buildPayload(from: appState)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let jsonData = try encoder.encode(payload)

        // Write JSON + mirror custom fonts off the main thread using NSFileCoordinator for clean iCloud sync
        let writeError: Error? = await Task.detached(priority: .utility) {
            let accessed = manageSecurityScope ? folderURL.startAccessingSecurityScopedResource() : false
            defer {
                if accessed { folderURL.stopAccessingSecurityScopedResource() }
            }

            let targetFile = folderURL.appendingPathComponent(Self.backupFileName)
            var coordErr: NSError?
            var innerErr: Error?
            let coordinator = NSFileCoordinator(filePresenter: nil)
            coordinator.coordinate(writingItemAt: targetFile, options: [], error: &coordErr) { writeURL in
                do {
                    try jsonData.write(to: writeURL, options: .atomic)
                } catch {
                    innerErr = error
                }
            }
            if let err = innerErr ?? coordErr {
                // Direct fallback write if coordinator reported a transient provider issue
                if (try? jsonData.write(to: targetFile, options: .atomic)) == nil {
                    return err
                }
            }

            // Mirror any user-imported CustomFonts into <BackupFolder>/CustomFonts/
            Self.mirrorLocalCustomFonts(toBackupFolder: folderURL)
            return nil
        }.value

        if let writeError {
            lastErrorMessage = writeError.localizedDescription
            throw writeError
        }

        let now = Date()
        lastBackupAt = now
        lastBackupSizeBytes = Int64(jsonData.count)
        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.lastBackupAtKey)
        UserDefaults.standard.set(jsonData.count, forKey: Self.lastBackupSizeKey)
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

    // MARK: - Load & Full Out-of-the-Box Restore (Works With Folder OR Standalone JSON File)

    func inspectBackup(at pickedURL: URL) async throws -> (payload: FolioShelfBackupPayload, sourceFolder: URL?) {
        try await Task.detached(priority: .userInitiated) {
            let accessed = pickedURL.startAccessingSecurityScopedResource()
            defer {
                if accessed { pickedURL.stopAccessingSecurityScopedResource() }
            }

            let vals = try? pickedURL.resourceValues(forKeys: [.isDirectoryKey])
            let isDir = vals?.isDirectory ?? false
            let fileURL = isDir ? pickedURL.appendingPathComponent(Self.backupFileName) : pickedURL

            var coordErr: NSError?
            var loadedData: Data?
            var readErr: Error?
            let coordinator = NSFileCoordinator(filePresenter: nil)
            coordinator.coordinate(readingItemAt: fileURL, options: [], error: &coordErr) { readableURL in
                do {
                    loadedData = try Data(contentsOf: readableURL)
                } catch {
                    readErr = error
                }
            }

            guard let data = loadedData else {
                if isDir { throw BackupSyncError.backupFileNotFound }
                throw readErr ?? coordErr ?? BackupSyncError.backupFileNotFound
            }

            guard let decoded = try? JSONDecoder().decode(FolioShelfBackupPayload.self, from: data) else {
                throw BackupSyncError.invalidBackupFile
            }
            return (decoded, isDir ? pickedURL : nil)
        }.value
    }

    func restore(
        payload: FolioShelfBackupPayload,
        sourceFolder: URL?,
        appState: AppState,
        autoDownloadShelfBooks: Bool = true
    ) async -> BackupRestoreSummary {
        // 1. Restore all app & reader preferences
        payload.readerSettings.save()
        let defaults = UserDefaults.standard
        defaults.set(payload.discoverCount, forKey: "folioshelf.discover.count.v2")
        defaults.set(payload.categoryRandomPickCount, forKey: "folioshelf.category.randomPickCount")
        defaults.set(payload.bookshelfSortRaw, forKey: "folioshelf.bookshelf.sort.v2")
        defaults.set(payload.bookshelfGridMode, forKey: "folioshelf.bookshelf.grid_mode.v2")
        defaults.set(payload.libraryIsGrid, forKey: "folioshelf.library.isGrid")
        defaults.set(payload.recentLibrarySearches, forKey: "folioshelf.recent_searches.v1")
        defaults.set(payload.recentReaderSearches, forKey: "folioshelf.reader_search_history.v1")
        appState.downloadStore.maxHistoryCount = payload.maxHistoryCount

        // 2. Restore complete reading analytics, bookmarks, highlights, status & taste profile
        appState.analyticsStore.replaceAllStats(payload.readingStats)

        // 3. Restore any mirrored CustomFonts & automatically re-bind the iCloud folder for ongoing auto-backup
        var restoredFonts = 0
        if let folder = sourceFolder {
            restoredFonts = await Task.detached(priority: .userInitiated) {
                let accessed = folder.startAccessingSecurityScopedResource()
                defer {
                    if accessed { folder.stopAccessingSecurityScopedResource() }
                }
                return Self.restoreCustomFonts(fromBackupFolder: folder)
            }.value

            // Automatically re-bind the iCloud folder on the new iPhone!
            let accessed = folder.startAccessingSecurityScopedResource()
            if let bm = try? folder.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                defaults.set(bm, forKey: Self.bookmarkKey)
                let name = folder.lastPathComponent.isEmpty ? "iCloud 云盘" : folder.lastPathComponent
                defaults.set(name, forKey: Self.folderNameKey)
                boundFolderName = name
                isAutoBackupEnabled = true
            }
            if accessed { folder.stopAccessingSecurityScopedResource() }
        }

        // 4. Restore server config & password and automatically connect!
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

        // 5. Queue seamless background re-download of Bookshelf books (preserving locked flags!)
        let missingShelfBooks = payload.shelfRoster.filter { item in
            appState.downloadStore.existingRecord(bookId: item.bookId, format: item.format) == nil
        }
        if autoDownloadShelfBooks && connected && !missingShelfBooks.isEmpty {
            Task { [weak self, weak appState] in
                guard let self, let appState else { return }
                await self.restoreShelfBooksInBackground(missingShelfBooks, appState: appState)
            }
        }

        return BackupRestoreSummary(
            readingBooksRestored: payload.readingStats.count,
            bookmarksRestored: payload.totalBookmarksCount,
            highlightsRestored: payload.totalHighlightsCount,
            customFontsRestored: restoredFonts,
            shelfBooksQueuedForDownload: (autoDownloadShelfBooks && connected) ? missingShelfBooks.count : 0,
            connectedToServer: connected,
            connectionError: connErr
        )
    }

    private func restoreShelfBooksInBackground(_ items: [BackedUpShelfBook], appState: AppState) async {
        guard !items.isEmpty, appState.isAuthenticated else { return }
        isRestoringShelf = true
        defer {
            isRestoringShelf = false
            shelfRestoreProgressText = nil
        }

        // Restore locked & actively reading books first!
        let ordered = items.sorted { lhs, rhs in
            if lhs.isLocked != rhs.isLocked { return lhs.isLocked }
            return lhs.savedAt > rhs.savedAt
        }

        var succeeded = 0
        for (idx, item) in ordered.enumerated() {
            guard appState.isAuthenticated else { break }
            shelfRestoreProgressText = "正在恢复书架书籍（\(idx + 1)/\(ordered.count)）：\(item.title)"
            do {
                let detail = try await appState.api.fetchBookDetail(id: item.bookId, forceRefresh: false)
                guard let fmt = detail.formats.first(where: { $0.format.uppercased() == item.format.uppercased() })
                        ?? detail.formats.first else { continue }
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

    // MARK: - Payload Assembly & Custom Font Mirroring

    private func buildPayload(from appState: AppState) -> FolioShelfBackupPayload {
        let defaults = UserDefaults.standard
        let shortVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.6.0"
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
            schemaVersion: 1,
            createdAt: Date(),
            appVersion: shortVer,
            serverConfig: appState.config,
            serverPassword: ServerConfig.loadPassword(),
            readingStats: appState.analyticsStore.statsByBookId,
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

    nonisolated private static func mirrorLocalCustomFonts(toBackupFolder folderURL: URL) {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        let localDir = docs.appendingPathComponent("CustomFonts", isDirectory: true)
        guard let localFonts = try? fm.contentsOfDirectory(at: localDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]),
              !localFonts.isEmpty else { return }

        let destDir = folderURL.appendingPathComponent("CustomFonts", isDirectory: true)
        try? fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        for fontURL in localFonts {
            let dest = destDir.appendingPathComponent(fontURL.lastPathComponent)
            if !fm.fileExists(atPath: dest.path) {
                try? fm.copyItem(at: fontURL, to: dest)
            }
        }
    }

    nonisolated private static func restoreCustomFonts(fromBackupFolder folderURL: URL) -> Int {
        let fm = FileManager.default
        let srcDir = folderURL.appendingPathComponent("CustomFonts", isDirectory: true)
        guard let fonts = try? fm.contentsOfDirectory(at: srcDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]),
              !fonts.isEmpty else { return 0 }

        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        let localDir = docs.appendingPathComponent("CustomFonts", isDirectory: true)
        try? fm.createDirectory(at: localDir, withIntermediateDirectories: true)

        var count = 0
        for fontURL in fonts {
            let dest = localDir.appendingPathComponent(fontURL.lastPathComponent)
            if !fm.fileExists(atPath: dest.path) {
                var coordErr: NSError?
                let coordinator = NSFileCoordinator(filePresenter: nil)
                coordinator.coordinate(readingItemAt: fontURL, options: [], error: &coordErr) { readableURL in
                    if (try? fm.copyItem(at: readableURL, to: dest)) != nil {
                        count += 1
                    }
                }
            }
        }
        return count
    }
}

// MARK: - Direct UIKit Document/Folder Picker Presenter (Avoids SwiftUI nested-.sheet / .fileImporter drops)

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

    static func present(
        contentTypes: [UTType],
        onPicked: @escaping (URL) -> Void,
        onCancel: @escaping () -> Void = {}
    ) {
        let presenter = NativeDocumentPickerPresenter(onPicked: onPicked, onCancel: onCancel)
        activePresenter = presenter
        presenter.presentWhenReady(contentTypes: contentTypes, retriesRemaining: 2)
    }

    private func presentWhenReady(contentTypes: [UTType], retriesRemaining: Int) {
        guard let topVC = Self.topMostViewController() else {
            finishWithCancel()
            return
        }

        // If a SwiftUI confirmationDialog / alert is mid-dismissal, wait briefly before presenting.
        if (topVC is UIAlertController || topVC.isBeingDismissed) && retriesRemaining > 0 {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 280_000_000)
                self?.presentWhenReady(contentTypes: contentTypes, retriesRemaining: retriesRemaining - 1)
            }
            return
        }

        // Using init(forOpeningContentTypes:) without asCopy:true is Apple's recommended API for UTType.folder
        // and in-place security-scoped iCloud Drive access.
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes)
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
