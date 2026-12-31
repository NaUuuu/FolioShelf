import Foundation
import UIKit

@MainActor
final class DownloadHistoryStore: ObservableObject {
    @Published private(set) var records: [DownloadRecord] = []
    @Published var maxHistoryCount: Int {
        didSet {
            let clamped = max(1, min(500, maxHistoryCount))
            if clamped != maxHistoryCount {
                maxHistoryCount = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: Self.maxCountKey)
            enforceLimit()
        }
    }

    private static let maxCountKey = "folioshelf.download_history_max_count.v1"
    private let baseDirectory: URL
    private let coversDirectory: URL
    private let metadataURL: URL

    /// Injected by AppState so quota eviction uses the smart cleanup algorithm
    /// (evicting least-likely-to-read books first instead of oldest download time).
    var evictionPriorityProvider: (([DownloadRecord]) -> [UUID])?

    /// Hooked by AppState to trigger debounced iCloud backup when shelf roster/locks/limits change.
    var onDataMutated: (() -> Void)?

    init() {
        let savedMax = UserDefaults.standard.integer(forKey: Self.maxCountKey)
        self.maxHistoryCount = savedMax > 0 ? max(1, min(500, savedMax)) : 50

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        self.baseDirectory = docs.appendingPathComponent("DownloadedBooks", isDirectory: true)
        self.coversDirectory = baseDirectory.appendingPathComponent("Covers", isDirectory: true)
        self.metadataURL = baseDirectory.appendingPathComponent("history.json")

        try? FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: coversDirectory, withIntermediateDirectories: true)

        // Exclude re-downloadable local ebook files from iOS iCloud Device Backup so they don't bloat iCloud storage
        StorageMaintenanceManager.markExcludedFromBackup(baseDirectory)

        load()
        enforceLimit()
    }

    var totalDiskUsageBytes: Int64 {
        records.reduce(0) { $0 + $1.fileSize }
    }

    var formattedTotalDiskUsage: String {
        ByteCountFormatter.string(fromByteCount: totalDiskUsageBytes, countStyle: .file)
    }

    func existingRecord(bookId: Int, format: String) -> DownloadRecord? {
        let normalized = format.uppercased()
        guard let record = records.first(where: { $0.bookId == bookId && $0.format.uppercased() == normalized }) else {
            return nil
        }
        if FileManager.default.fileExists(atPath: localFileURL(for: record).path) {
            return record
        }
        return nil
    }

    func preferredReadableRecord(bookId: Int) -> DownloadRecord? {
        let preferredOrder = ["EPUB", "KEPUB", "TXT", "PDF", "FB2", "CBZ", "HTML", "RTF"]
        let matching = records.filter {
            $0.bookId == bookId && FileManager.default.fileExists(atPath: localFileURL(for: $0).path)
        }
        for fmt in preferredOrder {
            if let hit = matching.first(where: { $0.format.uppercased() == fmt }) {
                return hit
            }
        }
        return matching.first
    }

    func localFileURL(for record: DownloadRecord) -> URL {
        baseDirectory.appendingPathComponent(record.fileName)
    }

    func localCoverImage(for record: DownloadRecord) -> UIImage? {
        guard let coverName = record.coverFileName else { return nil }
        let url = coversDirectory.appendingPathComponent(coverName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    /// Saves a downloaded or shared ebook file into Download History, enforcing maxHistoryCount.
    @discardableResult
    func saveBook(
        book: BookDetail,
        format: String,
        tempFileURL: URL,
        suggestedFileName: String,
        coverData: Data?,
        action: DownloadActionKind,
        remoteFileSignature: String? = nil,
        remoteLastModified: String? = nil
    ) throws -> DownloadRecord {
        let normalizedFormat = format.uppercased()
        let sanitizedName = Self.sanitizeFileName(suggestedFileName, fallbackTitle: book.title, ext: format.lowercased())
        let storedFileName = "\(book.id)_\(sanitizedName)"
        let destinationURL = baseDirectory.appendingPathComponent(storedFileName)

        // Remove any previous entry for the same (bookId, format), preserving its lock state if already locked
        var preservedLock = false
        if let existingIdx = records.firstIndex(where: { $0.bookId == book.id && $0.format.uppercased() == normalizedFormat }) {
            let old = records.remove(at: existingIdx)
            preservedLock = old.isLocked
            if old.fileName != storedFileName {
                try? FileManager.default.removeItem(at: localFileURL(for: old))
            }
            if let oldCover = old.coverFileName {
                try? FileManager.default.removeItem(at: coversDirectory.appendingPathComponent(oldCover))
            }
        }

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try? FileManager.default.removeItem(at: destinationURL)
        }
        try FileManager.default.moveItem(at: tempFileURL, to: destinationURL)

        let attrs = try? FileManager.default.attributesOfItem(atPath: destinationURL.path)
        let fileSize = (attrs?[.size] as? Int64) ?? 0

        var coverFileName: String? = nil
        if let coverData, !coverData.isEmpty {
            let name = "cover_\(book.id)_\(UUID().uuidString.prefix(8)).img"
            let coverURL = coversDirectory.appendingPathComponent(name)
            if (try? coverData.write(to: coverURL, options: .atomic)) != nil {
                coverFileName = name
            }
        }

        let record = DownloadRecord(
            id: UUID(),
            bookId: book.id,
            title: book.title,
            authors: book.authorsDisplay,
            format: normalizedFormat,
            fileName: storedFileName,
            fileSize: fileSize,
            coverFileName: coverFileName,
            savedAt: Date(),
            actionKind: action,
            seriesName: book.series?.name,
            seriesIndex: book.seriesIndex,
            remoteFileSignature: remoteFileSignature,
            remoteLastModified: remoteLastModified ?? book.lastModified,
            isLocked: preservedLock
        )

        records.insert(record, at: 0)
        enforceLimit(protecting: record.id)
        persist()
        return record
    }

    /// Atomically replaces the local file of an existing bookshelf record after detecting a PC-side edit,
    /// keeping the record's UUID, savedAt timestamp, actionKind, and lock state intact.
    @discardableResult
    func replaceRecordFile(
        existingRecordId: UUID,
        book: BookDetail,
        format: String,
        tempFileURL: URL,
        suggestedFileName: String,
        coverData: Data?,
        remoteFileSignature: String?,
        remoteLastModified: String?
    ) throws -> DownloadRecord {
        guard let idx = records.firstIndex(where: { $0.id == existingRecordId }) else {
            return try saveBook(
                book: book,
                format: format,
                tempFileURL: tempFileURL,
                suggestedFileName: suggestedFileName,
                coverData: coverData,
                action: .read,
                remoteFileSignature: remoteFileSignature,
                remoteLastModified: remoteLastModified
            )
        }
        let old = records[idx]
        let normalizedFormat = format.uppercased()
        let sanitizedName = Self.sanitizeFileName(suggestedFileName, fallbackTitle: book.title, ext: format.lowercased())
        let storedFileName = "\(book.id)_\(sanitizedName)"
        let destinationURL = baseDirectory.appendingPathComponent(storedFileName)

        if old.fileName != storedFileName {
            try? FileManager.default.removeItem(at: localFileURL(for: old))
        }
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try? FileManager.default.removeItem(at: destinationURL)
        }
        try FileManager.default.moveItem(at: tempFileURL, to: destinationURL)

        let attrs = try? FileManager.default.attributesOfItem(atPath: destinationURL.path)
        let fileSize = (attrs?[.size] as? Int64) ?? 0

        var coverFileName = old.coverFileName
        if let coverData, !coverData.isEmpty {
            if let oldCover = old.coverFileName {
                try? FileManager.default.removeItem(at: coversDirectory.appendingPathComponent(oldCover))
            }
            let name = "cover_\(book.id)_\(UUID().uuidString.prefix(8)).img"
            let coverURL = coversDirectory.appendingPathComponent(name)
            if (try? coverData.write(to: coverURL, options: .atomic)) != nil {
                coverFileName = name
            }
        }

        let updated = DownloadRecord(
            id: old.id,
            bookId: book.id,
            title: book.title,
            authors: book.authorsDisplay,
            format: normalizedFormat,
            fileName: storedFileName,
            fileSize: fileSize,
            coverFileName: coverFileName,
            savedAt: old.savedAt,
            actionKind: old.actionKind,
            seriesName: book.series?.name,
            seriesIndex: book.seriesIndex,
            remoteFileSignature: remoteFileSignature,
            remoteLastModified: remoteLastModified ?? book.lastModified,
            isLocked: old.isLocked
        )
        records[idx] = updated
        persist()
        return updated
    }

    /// Baselines remote signature on legacy shelf records that were saved before auto-sync existed.
    func updateRemoteSignature(recordId: UUID, signature: String?, lastModified: String?) {
        guard let idx = records.firstIndex(where: { $0.id == recordId }) else { return }
        let old = records[idx]
        let updated = DownloadRecord(
            id: old.id,
            bookId: old.bookId,
            title: old.title,
            authors: old.authors,
            format: old.format,
            fileName: old.fileName,
            fileSize: old.fileSize,
            coverFileName: old.coverFileName,
            savedAt: old.savedAt,
            actionKind: old.actionKind,
            seriesName: old.seriesName,
            seriesIndex: old.seriesIndex,
            remoteFileSignature: signature,
            remoteLastModified: lastModified ?? old.remoteLastModified,
            isLocked: old.isLocked
        )
        records[idx] = updated
        persist()
    }

    /// Toggles the "Lock on Bookshelf" pin so a book is never evicted by quota or smart cleanup.
    func toggleLock(_ record: DownloadRecord) {
        guard let idx = records.firstIndex(where: { $0.id == record.id }) else { return }
        let old = records[idx]
        let updated = DownloadRecord(
            id: old.id,
            bookId: old.bookId,
            title: old.title,
            authors: old.authors,
            format: old.format,
            fileName: old.fileName,
            fileSize: old.fileSize,
            coverFileName: old.coverFileName,
            savedAt: old.savedAt,
            actionKind: old.actionKind,
            seriesName: old.seriesName,
            seriesIndex: old.seriesIndex,
            remoteFileSignature: old.remoteFileSignature,
            remoteLastModified: old.remoteLastModified,
            isLocked: !old.isLocked
        )
        records[idx] = updated
        persist()
    }

    /// Touches an existing record when re-shared from book detail or history, moving it to the top.
    func markShared(_ record: DownloadRecord) {
        guard let idx = records.firstIndex(where: { $0.id == record.id }) else { return }
        let old = records.remove(at: idx)
        let updated = DownloadRecord(
            id: old.id,
            bookId: old.bookId,
            title: old.title,
            authors: old.authors,
            format: old.format,
            fileName: old.fileName,
            fileSize: old.fileSize,
            coverFileName: old.coverFileName,
            savedAt: Date(),
            actionKind: .shared,
            seriesName: old.seriesName,
            seriesIndex: old.seriesIndex,
            remoteFileSignature: old.remoteFileSignature,
            remoteLastModified: old.remoteLastModified,
            isLocked: old.isLocked
        )
        records.insert(updated, at: 0)
        enforceLimit(protecting: updated.id)
        persist()
    }

    func delete(_ record: DownloadRecord) {
        records.removeAll { $0.id == record.id }
        removeFiles(for: record)
        persist()
    }

    func deleteRecords(withIds ids: Set<UUID>) {
        let toRemove = records.filter { ids.contains($0.id) }
        for rec in toRemove {
            removeFiles(for: rec)
        }
        records.removeAll { ids.contains($0.id) }
        persist()
    }

    func delete(at offsets: IndexSet) {
        let toRemove = offsets.map { records[$0] }
        for rec in toRemove {
            removeFiles(for: rec)
        }
        records.remove(atOffsets: offsets)
        persist()
    }

    func clearAll(keepLocked: Bool = true) {
        let toRemove = keepLocked ? records.filter { !$0.isLocked } : records
        for rec in toRemove {
            removeFiles(for: rec)
        }
        if keepLocked {
            records.removeAll { !$0.isLocked }
        } else {
            records.removeAll()
        }
        persist()
    }

    private func enforceLimit(protecting protectedId: UUID? = nil) {
        guard records.count > maxHistoryCount else { return }
        let overflowCount = records.count - maxHistoryCount
        guard overflowCount > 0 else { return }

        // Locked books are NEVER evicted automatically by quota limits
        let lockedIds = Set(records.filter(\.isLocked).map(\.id))

        var idsToEvict = Set<UUID>()
        if let rankedIds = evictionPriorityProvider?(records), !rankedIds.isEmpty {
            for candidateId in rankedIds {
                if candidateId == protectedId || lockedIds.contains(candidateId) { continue }
                idsToEvict.insert(candidateId)
                if idsToEvict.count >= overflowCount { break }
            }
        }

        // Fallback if provider wasn't attached yet (e.g. during early init before AppState wires it)
        if idsToEvict.count < overflowCount {
            for rec in records.reversed() {
                if rec.id == protectedId || lockedIds.contains(rec.id) || idsToEvict.contains(rec.id) { continue }
                idsToEvict.insert(rec.id)
                if idsToEvict.count >= overflowCount { break }
            }
        }

        guard !idsToEvict.isEmpty else { return }
        let toRemove = records.filter { idsToEvict.contains($0.id) }
        for rec in toRemove {
            removeFiles(for: rec)
        }
        records.removeAll { idsToEvict.contains($0.id) }
        persist()
    }

    private func removeFiles(for record: DownloadRecord) {
        try? FileManager.default.removeItem(at: localFileURL(for: record))
        if let cover = record.coverFileName {
            try? FileManager.default.removeItem(at: coversDirectory.appendingPathComponent(cover))
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: metadataURL),
              let decoded = try? JSONDecoder().decode([DownloadRecord].self, from: data) else {
            records = []
            return
        }
        // Keep only records whose downloaded file still exists on disk
        records = decoded.filter { FileManager.default.fileExists(atPath: localFileURL(for: $0).path) }
            .sorted { $0.savedAt > $1.savedAt }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(records) {
            try? data.write(to: metadataURL, options: .atomic)
        }
        onDataMutated?()
    }

    private static func sanitizeFileName(_ raw: String, fallbackTitle: String, ext: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        var cleaned = raw.components(separatedBy: forbidden).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty {
            cleaned = fallbackTitle.components(separatedBy: forbidden).joined(separator: "_")
        }
        if cleaned.isEmpty {
            cleaned = "ebook"
        }
        let lowerExt = ext.lowercased()
        if !cleaned.lowercased().hasSuffix(".\(lowerExt)") {
            cleaned += ".\(lowerExt)"
        }
        if cleaned.count > 120 {
            let stem = String(cleaned.prefix(110))
            cleaned = "\(stem).\(lowerExt)"
        }
        return cleaned
    }
}
