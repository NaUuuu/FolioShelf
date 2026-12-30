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

    init() {
        let savedMax = UserDefaults.standard.integer(forKey: Self.maxCountKey)
        self.maxHistoryCount = savedMax > 0 ? max(1, min(500, savedMax)) : 50

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        self.baseDirectory = docs.appendingPathComponent("DownloadedBooks", isDirectory: true)
        self.coversDirectory = baseDirectory.appendingPathComponent("Covers", isDirectory: true)
        self.metadataURL = baseDirectory.appendingPathComponent("history.json")

        try? FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: coversDirectory, withIntermediateDirectories: true)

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
        action: DownloadActionKind
    ) throws -> DownloadRecord {
        let normalizedFormat = format.uppercased()
        let sanitizedName = Self.sanitizeFileName(suggestedFileName, fallbackTitle: book.title, ext: format.lowercased())
        let storedFileName = "\(book.id)_\(sanitizedName)"
        let destinationURL = baseDirectory.appendingPathComponent(storedFileName)

        // Remove any previous entry for the same (bookId, format)
        if let existingIdx = records.firstIndex(where: { $0.bookId == book.id && $0.format.uppercased() == normalizedFormat }) {
            let old = records.remove(at: existingIdx)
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
            seriesIndex: book.seriesIndex
        )

        records.insert(record, at: 0)
        enforceLimit()
        persist()
        return record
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
            seriesIndex: old.seriesIndex
        )
        records.insert(updated, at: 0)
        enforceLimit()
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

    func clearAll() {
        for rec in records {
            removeFiles(for: rec)
        }
        records.removeAll()
        persist()
    }

    private func enforceLimit() {
        guard records.count > maxHistoryCount else { return }
        let overflow = records.suffix(from: maxHistoryCount)
        for rec in overflow {
            removeFiles(for: rec)
        }
        records = Array(records.prefix(maxHistoryCount))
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
