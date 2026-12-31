import Foundation

/// Automatically keeps FolioShelf's disk footprint lean and prevents iOS iCloud Device Backup
/// from wasting gigabytes on re-downloadable ebook files or stale caches.
enum StorageMaintenanceManager {
    private static let lastMaintenanceKey = "folioshelf.storage.last_maintenance.v1"
    private static let maxExtractedCacheBytes: Int64 = 280 * 1024 * 1024   // 280 MB cap for unpacked EPUB caches
    private static let maxExtractedAgeSeconds: TimeInterval = 14 * 86400   // 14 days idle eviction
    private static let maxCoverCacheBytes: Int64 = 150 * 1024 * 1024       // 150 MB cap for cover disk cache
    private static let maxCoverAgeSeconds: TimeInterval = 30 * 86400       // 30 days idle eviction
    private static let maxImportTempAgeSeconds: TimeInterval = 12 * 3600   // 12 hours orphan import cleanup

    /// Marks a file or directory as excluded from iOS iCloud Device Backup (`isExcludedFromBackup = true`)
    /// so gigabytes of re-downloadable ebook binaries don't consume the user's iCloud Backup quota.
    static func markExcludedFromBackup(_ url: URL) {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }

    /// Computes total disk bytes occupied by temporary caches (unpacked EPUBs + cover cache + import staging).
    static func calculateTemporaryCachesBytes() -> Int64 {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let dirs = [
            caches.appendingPathComponent("ReaderExtractedV2", isDirectory: true),
            caches.appendingPathComponent("ReaderExtracted", isDirectory: true),
            caches.appendingPathComponent("FolioShelfCovers", isDirectory: true),
            caches.appendingPathComponent("IncomingImports", isDirectory: true)
        ]
        return dirs.reduce(0) { $0 + directorySize(at: $1) }
    }

    static func formattedBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    /// Runs silent background cache recycling:
    /// 1. Removes legacy `ReaderExtracted/` folder.
    /// 2. Deletes unpacked EPUB caches belonging to deleted shelf books or superseded book versions.
    /// 3. Enforces LRU size & age limits on remaining EPUB caches, cover cache, and orphaned import files.
    @discardableResult
    static func performMaintenance(
        activeShelfEntries: [(bookId: Int, format: String, fileURL: URL)],
        force: Bool = false,
        wipeAllCaches: Bool = false
    ) async -> Int64 {
        if !force && !wipeAllCaches {
            let last = UserDefaults.standard.double(forKey: lastMaintenanceKey)
            if last > 0 && Date().timeIntervalSince1970 - last < 6 * 3600 {
                return 0
            }
        }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastMaintenanceKey)

        return await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first!
            let now = Date()
            var reclaimed: Int64 = 0

            // 1. Always delete legacy v2.0 extraction cache directory
            let legacyExtracted = caches.appendingPathComponent("ReaderExtracted", isDirectory: true)
            if fm.fileExists(atPath: legacyExtracted.path) {
                reclaimed += directorySize(at: legacyExtracted)
                try? fm.removeItem(at: legacyExtracted)
            }

            // 2. Clean ReaderExtractedV2 (EPUB / TXT / CBZ / FB2 unpacked caches)
            let extractedRoot = caches.appendingPathComponent("ReaderExtractedV2", isDirectory: true)
            if fm.fileExists(atPath: extractedRoot.path) {
                if wipeAllCaches {
                    reclaimed += directorySize(at: extractedRoot)
                    try? fm.removeItem(at: extractedRoot)
                } else {
                    var activeFolderNames = Set<String>()
                    for entry in activeShelfEntries {
                        let attrs = try? fm.attributesOfItem(atPath: entry.fileURL.path)
                        let size = (attrs?[.size] as? Int64) ?? 0
                        let mod = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                        activeFolderNames.insert("\(entry.bookId)_\(entry.format.lowercased())_\(size)_\(Int(mod))")
                    }

                    if let dirs = try? fm.contentsOfDirectory(
                        at: extractedRoot,
                        includingPropertiesForKeys: [.contentAccessDateKey, .contentModificationDateKey],
                        options: [.skipsHiddenFiles]
                    ) {
                        var kept: [(url: URL, size: Int64, lastUsed: Date)] = []
                        for dir in dirs {
                            let sz = directorySize(at: dir)
                            let vals = try? dir.resourceValues(forKeys: [.contentAccessDateKey, .contentModificationDateKey])
                            let lastUsed = vals?.contentAccessDate ?? vals?.contentModificationDate ?? .distantPast
                            let isOrphan = !activeFolderNames.contains(dir.lastPathComponent)
                            let isTooOld = now.timeIntervalSince(lastUsed) > maxExtractedAgeSeconds

                            if isOrphan || isTooOld {
                                try? fm.removeItem(at: dir)
                                reclaimed += sz
                            } else {
                                kept.append((dir, sz, lastUsed))
                            }
                        }

                        var totalKept = kept.reduce(0) { $0 + $1.size }
                        if totalKept > maxExtractedCacheBytes {
                            let oldestFirst = kept.sorted { $0.lastUsed < $1.lastUsed }
                            for item in oldestFirst {
                                guard totalKept > maxExtractedCacheBytes else { break }
                                try? fm.removeItem(at: item.url)
                                totalKept -= item.size
                                reclaimed += item.size
                            }
                        }
                    }
                }
            }

            // 3. Clean FolioShelfCovers disk cache (LRU cap 150 MB / 30 days)
            let coversDir = caches.appendingPathComponent("FolioShelfCovers", isDirectory: true)
            if fm.fileExists(atPath: coversDir.path) {
                if wipeAllCaches {
                    reclaimed += directorySize(at: coversDir)
                    try? fm.removeItem(at: coversDir)
                    try? fm.createDirectory(at: coversDir, withIntermediateDirectories: true)
                } else if let files = try? fm.contentsOfDirectory(
                    at: coversDir,
                    includingPropertiesForKeys: [.fileSizeKey, .contentAccessDateKey, .contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                ) {
                    var kept: [(url: URL, size: Int64, lastUsed: Date)] = []
                    for file in files {
                        let vals = try? file.resourceValues(forKeys: [.fileSizeKey, .contentAccessDateKey, .contentModificationDateKey])
                        let sz = Int64(vals?.fileSize ?? 0)
                        let lastUsed = vals?.contentAccessDate ?? vals?.contentModificationDate ?? .distantPast
                        if now.timeIntervalSince(lastUsed) > maxCoverAgeSeconds {
                            try? fm.removeItem(at: file)
                            reclaimed += sz
                        } else {
                            kept.append((file, sz, lastUsed))
                        }
                    }
                    var totalCovers = kept.reduce(0) { $0 + $1.size }
                    if totalCovers > maxCoverCacheBytes {
                        for item in kept.sorted(by: { $0.lastUsed < $1.lastUsed }) {
                            guard totalCovers > maxCoverCacheBytes else { break }
                            try? fm.removeItem(at: item.url)
                            totalCovers -= item.size
                            reclaimed += item.size
                        }
                    }
                }
            }

            // 4. Sweep orphaned IncomingImports staging files older than 12 hours
            let importsDir = caches.appendingPathComponent("IncomingImports", isDirectory: true)
            if fm.fileExists(atPath: importsDir.path) {
                if wipeAllCaches {
                    reclaimed += directorySize(at: importsDir)
                    try? fm.removeItem(at: importsDir)
                } else if let items = try? fm.contentsOfDirectory(
                    at: importsDir,
                    includingPropertiesForKeys: [.contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                ) {
                    for item in items {
                        let mod = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                        if now.timeIntervalSince(mod) > maxImportTempAgeSeconds {
                            reclaimed += directorySize(at: item)
                            try? fm.removeItem(at: item)
                        }
                    }
                }
            }

            return reclaimed
        }.value
    }

    private static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               vals.isRegularFile == true {
                total += Int64(vals.fileSize ?? 0)
            }
        }
        return total
    }
}
