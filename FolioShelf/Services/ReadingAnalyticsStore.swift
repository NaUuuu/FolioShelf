import Foundation
import SwiftUI

/// Permanently stores per-book reading analytics, sessions, bookmarks, highlights,
/// dynamic reading-status state machine, smart "Next to Read" bookshelf ranking,
/// and intelligent storage cleanup recommendations.
///
/// NOTE: Stored under `Documents/ReadingAnalytics/` — completely independent from
/// `Documents/DownloadedBooks/` so deleting a book from the Bookshelf NEVER deletes
/// its historical reading data or stats visible in the Library.
@MainActor
final class ReadingAnalyticsStore: ObservableObject {
    @Published private(set) var statsByBookId: [Int: BookReadingStats] = [:]

    /// Hooked by AppState to sync automatic/manual status transitions back to Calibre-Web-NextGen.
    var onStatusSyncNeeded: ((Int, ReadStatusOption) -> Void)?

    /// Hooked by AppState to trigger debounced automatic iCloud Drive backups on meaningful changes.
    var onDataMutated: (() -> Void)?

    private let storageURL: URL
    private let persistQueue = DispatchQueue(label: "com.nauuuu.folioshelf.analytics.persist", qos: .utility)
    private var pendingPersistTask: Task<Void, Never>?

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("ReadingAnalytics", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.storageURL = dir.appendingPathComponent("analytics.json")
        load()
    }

    // MARK: - Queries

    func stats(for bookId: Int) -> BookReadingStats? {
        statsByBookId[bookId]
    }

    func effectiveStatus(for bookId: Int, serverFallback: ReadStatusOption) -> ReadStatusOption {
        if let local = statsByBookId[bookId] {
            if local.isPermanentlyFinished {
                return .finished
            }
            if local.hasAnyReadingActivity || local.manualOverrideAt != nil {
                return local.currentStatus
            }
        }
        return serverFallback
    }

    // MARK: - Metadata Seeding

    func upsertBookMetadata(
        bookId: Int,
        title: String,
        authors: [String],
        tags: [String] = [],
        seriesName: String? = nil,
        seriesIndex: Double? = nil,
        publisher: String? = nil,
        serverStatus: ReadStatusOption? = nil
    ) {
        var entry = statsByBookId[bookId] ?? BookReadingStats(
            bookId: bookId,
            title: title,
            authors: authors,
            tags: tags,
            seriesName: seriesName,
            seriesIndex: seriesIndex,
            publisher: publisher
        )
        if !title.isEmpty { entry.title = title }
        if !authors.isEmpty { entry.authors = authors }
        if !tags.isEmpty { entry.tags = tags }
        if let seriesName, !seriesName.isEmpty { entry.seriesName = seriesName }
        if let seriesIndex { entry.seriesIndex = seriesIndex }
        if let publisher, !publisher.isEmpty { entry.publisher = publisher }

        if let serverStatus {
            if serverStatus == .finished && !entry.isPermanentlyFinished && entry.manualOverrideAt == nil {
                entry.isPermanentlyFinished = true
                entry.currentStatus = .finished
            } else if !entry.hasAnyReadingActivity && entry.manualOverrideAt == nil && !entry.isPermanentlyFinished {
                entry.currentStatus = serverStatus
            }
        }

        statsByBookId[bookId] = entry
        persist()
    }

    // MARK: - Manual Status Override

    /// Applies a manual reading status set by the user.
    /// - Setting `.finished` locks `isPermanentlyFinished = true` so subsequent reading never alters it.
    /// - Setting any non-finished status unlocks `isPermanentlyFinished = false` so real reading behavior
    ///   will continue dynamically adjusting it going forward (with a 24h passive-decay grace window).
    func applyManualStatus(
        bookId: Int,
        status: ReadStatusOption,
        title: String = "",
        authors: [String] = [],
        tags: [String] = []
    ) {
        var entry = statsByBookId[bookId] ?? BookReadingStats(
            bookId: bookId,
            title: title,
            authors: authors,
            tags: tags
        )
        let now = Date()
        entry.currentStatus = status
        entry.manualOverrideAt = now
        entry.lastStatusUpdatedAt = now

        if status == .finished {
            entry.isPermanentlyFinished = true
            if entry.finishedAt == nil { entry.finishedAt = now }
            entry.statusReason = "已手动标记为已读（已锁定）"
        } else {
            entry.isPermanentlyFinished = false
            entry.statusReason = "手动设为「\(status.title)」，后续仍会随阅读行为动态调整"
        }

        statsByBookId[bookId] = entry
        persist()
    }

    // MARK: - Active Reading Behavior Tracking

    /// Called when a book is downloaded or shared: transitions `.unread` -> `.inProgress`, never touches `.finished`.
    func recordDownloadOrShareAction(bookId: Int, title: String, authors: [String], tags: [String], serverStatus: ReadStatusOption) {
        upsertBookMetadata(bookId: bookId, title: title, authors: authors, tags: tags, serverStatus: serverStatus)
        guard var entry = statsByBookId[bookId] else { return }
        guard !entry.isPermanentlyFinished, entry.currentStatus == .unread else { return }

        entry.currentStatus = .inProgress
        entry.lastStatusUpdatedAt = Date()
        entry.statusReason = "下载/分享后自动进入「在读」"
        statsByBookId[bookId] = entry
        persist()
        onStatusSyncNeeded?(bookId, .inProgress)
    }

    /// Updates live reading position and accumulates active session time, dynamically adjusting status.
    func recordReadingProgress(
        bookId: Int,
        chapterIndex: Int,
        pageInChapter: Int,
        chapterTitle: String,
        progress: Double,
        deltaSeconds: TimeInterval,
        pagesTurnedDelta: Int,
        anchor: ReadingContentAnchor? = nil
    ) {
        guard var entry = statsByBookId[bookId] else { return }
        let now = Date()
        let clampedProgress = min(1.0, max(0.0, progress))

        entry.currentChapterIndex = max(0, chapterIndex)
        entry.currentPageInChapter = max(0, pageInChapter)
        if !chapterTitle.isEmpty { entry.currentChapterTitle = chapterTitle }
        entry.currentProgress = clampedProgress
        entry.maxProgressReached = max(entry.maxProgressReached, clampedProgress)
        if let anchor, anchor.hasUsableText {
            entry.readingAnchor = anchor
        }
        if deltaSeconds > 0 {
            entry.totalReadingSeconds += deltaSeconds
        }
        if pagesTurnedDelta > 0 {
            entry.totalPagesRead += pagesTurnedDelta
        }
        if entry.firstReadAt == nil {
            entry.firstReadAt = now
        }
        entry.lastReadAt = now

        var statusChangedTo: ReadStatusOption? = nil

        // Dynamic active-reading rule:
        // Once permanently finished, NEVER downgrade or alter status.
        if !entry.isPermanentlyFinished {
            let meaningfulEngagement = entry.totalReadingSeconds >= 25 || entry.totalPagesRead >= 2 || clampedProgress >= 0.01
            if meaningfulEngagement && (entry.currentStatus == .unread || entry.currentStatus == .onHold || entry.currentStatus == .didNotFinish) {
                let previous = entry.currentStatus
                entry.currentStatus = .inProgress
                entry.lastStatusUpdatedAt = now
                entry.statusReason = previous == .unread
                    ? "开始阅读后自动标记为「在读」"
                    : "重新恢复阅读，已自动回到「在读」"
                statusChangedTo = .inProgress
            }
        }

        statsByBookId[bookId] = entry
        persist(immediate: false)

        if let newStatus = statusChangedTo {
            onStatusSyncNeeded?(bookId, newStatus)
        }
    }

    /// Commits a finished reading session (when leaving reader or app going to background).
    func commitReadingSession(
        bookId: Int,
        startedAt: Date,
        durationSeconds: TimeInterval,
        startProgress: Double,
        endProgress: Double,
        pagesTurned: Int
    ) {
        guard durationSeconds >= 5 || pagesTurned > 0 else { return }
        guard var entry = statsByBookId[bookId] else { return }

        let session = ReadingSessionRecord(
            startedAt: startedAt,
            durationSeconds: durationSeconds,
            startProgress: startProgress,
            endProgress: endProgress,
            pagesTurned: pagesTurned
        )
        entry.sessions.append(session)
        if entry.sessions.count > 200 {
            entry.sessions = Array(entry.sessions.suffix(200))
        }
        entry.sessionCount += 1
        entry.lastReadAt = Date()
        if entry.firstReadAt == nil { entry.firstReadAt = startedAt }

        statsByBookId[bookId] = entry
        persist()
    }

    /// Called when the user flips past the very last page of the book.
    /// Permanently marks the book as `.finished` so future re-reads never downgrade its status.
    func markBookCompletedByReading(bookId: Int) {
        guard var entry = statsByBookId[bookId] else { return }
        let now = Date()
        entry.currentProgress = 1.0
        entry.maxProgressReached = 1.0
        entry.lastReadAt = now
        if entry.firstReadAt == nil { entry.firstReadAt = now }

        let needsSync = entry.currentStatus != .finished || !entry.isPermanentlyFinished
        entry.isPermanentlyFinished = true
        entry.currentStatus = .finished
        if entry.finishedAt == nil { entry.finishedAt = now }
        entry.lastStatusUpdatedAt = now
        entry.statusReason = "已读完全书，永久锁定为「已读」"

        statsByBookId[bookId] = entry
        persist()

        if needsSync {
            onStatusSyncNeeded?(bookId, .finished)
        }
    }

    // MARK: - Passive Inactivity & Humanized Status Decay (搁置 / 弃读)

    /// Evaluates all non-finished books for humanized automatic transitions into `on_hold` (搁置)
    /// and `did_not_finish` (弃读) based on recency, progress depth, session frequency, and engagement.
    func evaluatePassiveStatusTransitions() {
        let now = Date()
        var syncedChanges: [(Int, ReadStatusOption)] = []
        var mutated = false

        for (bookId, var entry) in statsByBookId {
            // Rule 1: Once finished, NEVER change status automatically.
            if entry.isPermanentlyFinished || entry.currentStatus == .finished {
                continue
            }
            // Rule 2: Respect a 24-hour grace window right after a manual status adjustment.
            if let manualAt = entry.manualOverrideAt, now.timeIntervalSince(manualAt) < 24 * 3600 {
                continue
            }
            // Rule 3: Only decay books that have started (inProgress / onHold).
            guard entry.currentStatus == .inProgress || entry.currentStatus == .onHold else {
                continue
            }

            let referenceDate = entry.lastReadAt ?? entry.lastStatusUpdatedAt ?? entry.firstReadAt
            guard let ref = referenceDate else { continue }
            let daysIdle = now.timeIntervalSince(ref) / 86400.0
            let progress = entry.maxProgressReached
            let totalMinutes = entry.totalReadingSeconds / 60.0
            let isDeeplyInvested = progress >= 0.45 || totalMinutes >= 90 || entry.sessionCount >= 5
            let isEarlyBounce = progress < 0.15 && totalMinutes < 20 && entry.sessionCount <= 2

            var nextStatus: ReadStatusOption? = nil
            var nextReason: String? = nil

            if isEarlyBounce {
                // Tried briefly and didn't hook the reader: gentle on_hold at 7 days, did_not_finish at 14 days
                if daysIdle >= 14 && entry.currentStatus != .didNotFinish {
                    nextStatus = .didNotFinish
                    nextReason = "试读后已 \(Int(daysIdle)) 天未继续，自动标记为「弃读」"
                } else if daysIdle >= 7 && entry.currentStatus == .inProgress {
                    nextStatus = .onHold
                    nextReason = "已连续 \(Int(daysIdle)) 天未继续阅读，自动标记为「搁置」"
                }
            } else if isDeeplyInvested {
                // Deeply invested reader gets generous grace periods before pausing or dropping
                if daysIdle >= 60 && entry.currentStatus != .didNotFinish {
                    nextStatus = .didNotFinish
                    nextReason = "已超过 \(Int(daysIdle)) 天未继续阅读，自动标记为「弃读」"
                } else if daysIdle >= 14 && entry.currentStatus == .inProgress {
                    nextStatus = .onHold
                    nextReason = "已暂停阅读 \(Int(daysIdle)) 天，自动标记为「搁置」"
                }
            } else {
                // Standard mid-book curve: on_hold after 10 days, did_not_finish after 35 days
                if daysIdle >= 35 && entry.currentStatus != .didNotFinish {
                    nextStatus = .didNotFinish
                    nextReason = "已连续 \(Int(daysIdle)) 天未继续阅读，自动标记为「弃读」"
                } else if daysIdle >= 10 && entry.currentStatus == .inProgress {
                    nextStatus = .onHold
                    nextReason = "已连续 \(Int(daysIdle)) 天未阅读，自动标记为「搁置」"
                }
            }

            if let target = nextStatus, target != entry.currentStatus {
                entry.currentStatus = target
                entry.statusReason = nextReason
                entry.lastStatusUpdatedAt = now
                statsByBookId[bookId] = entry
                syncedChanges.append((bookId, target))
                mutated = true
            }
        }

        if mutated {
            persist()
            for (bookId, status) in syncedChanges {
                onStatusSyncNeeded?(bookId, status)
            }
        }
    }

    // MARK: - Bookmarks, Highlights & Updated-Book Position Relocation

    func addBookmark(
        bookId: Int,
        chapterIndex: Int,
        chapterTitle: String,
        pageInChapter: Int,
        progress: Double,
        excerpt: String,
        anchor: ReadingContentAnchor? = nil,
        localRatioHint: Double? = nil
    ) {
        guard var entry = statsByBookId[bookId] else { return }
        let bm = BookBookmark(
            chapterIndex: chapterIndex,
            chapterTitle: chapterTitle,
            pageInChapter: pageInChapter,
            progress: progress,
            excerpt: excerpt,
            anchor: anchor,
            localRatioHint: localRatioHint
        )
        entry.bookmarks.insert(bm, at: 0)
        statsByBookId[bookId] = entry
        persist()
    }

    func removeBookmark(bookId: Int, bookmarkId: UUID) {
        guard var entry = statsByBookId[bookId] else { return }
        entry.bookmarks.removeAll { $0.id == bookmarkId }
        statsByBookId[bookId] = entry
        persist()
    }

    func addHighlight(
        bookId: Int,
        chapterIndex: Int,
        chapterTitle: String,
        progress: Double,
        text: String,
        colorHex: String = "#F6C945",
        note: String = "",
        anchor: ReadingContentAnchor? = nil
    ) {
        guard var entry = statsByBookId[bookId] else { return }
        let hl = BookHighlight(
            chapterIndex: chapterIndex,
            chapterTitle: chapterTitle,
            progress: progress,
            text: text,
            colorHex: colorHex,
            note: note,
            anchor: anchor
        )
        entry.highlights.insert(hl, at: 0)
        statsByBookId[bookId] = entry
        persist()
    }

    func removeHighlight(bookId: Int, highlightId: UUID) {
        guard var entry = statsByBookId[bookId] else { return }
        entry.highlights.removeAll { $0.id == highlightId }
        statsByBookId[bookId] = entry
        persist()
    }

    /// Applies relocated reading position, bookmarks, and highlights after an ebook file on PC was modified & synced.
    func applyRelocatedPositions(bookId: Int, relocated: RelocatedBookPositions) {
        guard var entry = statsByBookId[bookId] else { return }
        if let main = relocated.readingPosition {
            entry.currentChapterIndex = main.chapterIndex
            if !main.chapterTitle.isEmpty {
                entry.currentChapterTitle = main.chapterTitle
            }
            entry.currentProgress = main.globalProgress
            if let pdfPage = main.pdfPageIndex {
                entry.currentPageInChapter = pdfPage
            }
            entry.pendingRelocatedSnippet = main.matchedSnippet.isEmpty ? nil : main.matchedSnippet
            entry.pendingRelocatedRatio = main.localRatio
        }
        entry.bookmarks = relocated.updatedBookmarks
        entry.highlights = relocated.updatedHighlights
        statsByBookId[bookId] = entry
        persist()
    }

    func consumePendingRelocation(bookId: Int) {
        guard var entry = statsByBookId[bookId] else { return }
        guard entry.pendingRelocatedSnippet != nil || entry.pendingRelocatedRatio != nil else { return }
        entry.pendingRelocatedSnippet = nil
        entry.pendingRelocatedRatio = nil
        statsByBookId[bookId] = entry
        persist()
    }

    // MARK: - Humanized "最想读的书" (Next-to-Read) Ranking Algorithm

    /// Ranks bookshelf records by how likely the user wants to open and read each book RIGHT NOW.
    /// Integrates 8 humanized signals:
    /// 1. Recency momentum (exponential decay)
    /// 2. 14-day reading frequency & consistency
    /// 3. Session immersion depth (duration & investment)
    /// 4. Time-of-day circadian habit match (current hour vs historical reading hours)
    /// 5. Zeigarnik completion pull (15%–92% boost, finishing-soon pull, fresh-added curiosity)
    /// 6. Global taste affinity (matching user's favorite tags/authors across the library)
    /// 7. Series predecessor propagation (boosts sequels when prior volume is finished/actively read; penalizes sequels of dropped/paused series)
    /// 8. Modest reading investment weight (total reading time + bookmarks/highlights)
    func rankBookshelf(_ records: [DownloadRecord], sort: ShelfSortOption) -> [ShelfRankedItem] {
        let now = Date()
        let currentHour = Calendar.current.component(.hour, from: now)
        let tasteProfile = buildGlobalTasteProfile()
        let seriesSnapshots = buildSeriesVolumeSnapshots(records: records)

        let ranked: [ShelfRankedItem] = records.map { rec in
            let st = statsByBookId[rec.bookId]
            let (score, badge) = computeNextToReadScore(
                record: rec,
                stats: st,
                now: now,
                currentHour: currentHour,
                taste: tasteProfile,
                seriesSnapshots: seriesSnapshots
            )
            return ShelfRankedItem(record: rec, stats: st, score: score, reasonBadge: badge)
        }

        switch sort {
        case .smartNextToRead:
            return ranked.sorted { lhs, rhs in
                if abs(lhs.score - rhs.score) > 0.01 { return lhs.score > rhs.score }
                return lhs.record.savedAt > rhs.record.savedAt
            }
        case .lastRead:
            return ranked.sorted { lhs, rhs in
                let lDate = lhs.stats?.lastReadAt ?? Date.distantPast
                let rDate = rhs.stats?.lastReadAt ?? Date.distantPast
                if lDate != rDate { return lDate > rDate }
                return lhs.record.savedAt > rhs.record.savedAt
            }
        case .addedNewest:
            return ranked.sorted { $0.record.savedAt > $1.record.savedAt }
        case .titleAZ:
            return ranked.sorted { $0.record.title.localizedCompare($1.record.title) == .orderedAscending }
        case .progressDesc:
            return ranked.sorted { lhs, rhs in
                let lp = lhs.stats?.currentProgress ?? 0
                let rp = rhs.stats?.currentProgress ?? 0
                if abs(lp - rp) > 0.001 { return lp > rp }
                return lhs.record.savedAt > rhs.record.savedAt
            }
        case .fileSizeDesc:
            return ranked.sorted { $0.record.fileSize > $1.record.fileSize }
        }
    }

    private struct SeriesVolumeInfo {
        let bookId: Int
        let seriesIndex: Double
        let status: ReadStatusOption
        let isFinished: Bool
        let progress: Double
        let lastReadAt: Date?
        let finishedAt: Date?
        let recentSessionCount: Int
    }

    private func buildSeriesVolumeSnapshots(records: [DownloadRecord]) -> [String: [SeriesVolumeInfo]] {
        let cutoff14d = Date().addingTimeInterval(-14 * 86400)
        var bySeries: [String: [Int: SeriesVolumeInfo]] = [:]

        // 1. Include all lifetime stats (so even if Vol. 1 was removed from shelf after finishing, we remember it!)
        for (_, st) in statsByBookId {
            guard let rawSeries = st.seriesName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawSeries.isEmpty,
                  let idx = st.seriesIndex else { continue }
            let key = rawSeries.lowercased()
            let recentCount = st.sessions.filter { $0.startedAt >= cutoff14d }.count
            bySeries[key, default: [:]][st.bookId] = SeriesVolumeInfo(
                bookId: st.bookId,
                seriesIndex: idx,
                status: st.currentStatus,
                isFinished: st.currentStatus == .finished || st.isPermanentlyFinished,
                progress: st.currentProgress,
                lastReadAt: st.lastReadAt,
                finishedAt: st.finishedAt,
                recentSessionCount: recentCount
            )
        }

        // 2. Include any shelf books whose series metadata hasn't been written into statsByBookId yet
        for rec in records {
            guard let rawSeries = rec.seriesName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawSeries.isEmpty,
                  let idx = rec.seriesIndex else { continue }
            let key = rawSeries.lowercased()
            if bySeries[key]?[rec.bookId] == nil {
                let st = statsByBookId[rec.bookId]
                let recentCount = st?.sessions.filter { $0.startedAt >= cutoff14d }.count ?? 0
                bySeries[key, default: [:]][rec.bookId] = SeriesVolumeInfo(
                    bookId: rec.bookId,
                    seriesIndex: idx,
                    status: st?.currentStatus ?? .unread,
                    isFinished: st?.currentStatus == .finished || st?.isPermanentlyFinished == true,
                    progress: st?.currentProgress ?? 0,
                    lastReadAt: st?.lastReadAt,
                    finishedAt: st?.finishedAt,
                    recentSessionCount: recentCount
                )
            }
        }

        return bySeries.mapValues { dict in
            dict.values.sorted { $0.seriesIndex < $1.seriesIndex }
        }
    }

    /// Computes a bounded, modest investment score (0 ... 10 pts) from lifetime reading time + bookmarks/highlights.
    private func computeInvestmentProtection(stats: BookReadingStats?) -> Double {
        guard let st = stats else { return 0 }
        let hours = max(0, st.totalReadingSeconds / 3600.0)
        let annotations = st.bookmarks.count + st.highlights.count
        let timePts = min(4.5, log(1.0 + hours) * 2.2)
        let annoPts = min(5.5, log(1.0 + Double(annotations)) * 2.0)
        return min(10.0, timePts + annoPts)
    }

    /// Propagates series momentum from the nearest preceding volume(s) to queued sequel volumes:
    /// - Prior volume finished -> strong boost (strongest for immediate next volume, attenuating for later volumes)
    /// - Prior volume actively/frequently read -> proportional warm-up boost
    /// - Prior volume paused (onHold) -> gentle penalty
    /// - Prior volume dropped (didNotFinish) -> strong downward penalty so sequels drop in priority & become cleanup candidates
    private func computeSeriesContinuationDelta(
        record: DownloadRecord,
        stats: BookReadingStats?,
        now: Date,
        seriesSnapshots: [String: [SeriesVolumeInfo]]
    ) -> (delta: Double, reason: String?) {
        let rawSeries = (record.seriesName ?? stats?.seriesName)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !rawSeries.isEmpty, let myIndex = record.seriesIndex ?? stats?.seriesIndex else {
            return (0, nil)
        }
        guard let volumes = seriesSnapshots[rawSeries.lowercased()], volumes.count >= 2 else {
            return (0, nil)
        }

        // Find the nearest preceding volume(s) that have meaningful status/activity
        let predecessors = volumes.filter { $0.bookId != record.bookId && $0.seriesIndex < myIndex }
        guard !predecessors.isEmpty else { return (0, nil) }

        // Prefer the immediately preceding volume; if it's completely unread, check the latest engaged earlier volume
        let nearestEngaged = predecessors.reversed().first { $0.status != .unread || $0.isFinished || $0.progress > 0.01 }
        guard let prev = nearestEngaged else { return (0, nil) }

        let gap = max(1.0, myIndex - prev.seriesIndex)
        let gapDecay = exp(-(gap - 1.0) * 0.65) // gap 1 -> 1.0, gap 2 -> 0.52, gap 3 -> 0.27

        if prev.status == .didNotFinish {
            // Dropped an earlier volume -> strongly demote sequels (even several volumes ahead!)
            let penalty = -18.0 * max(0.55, gapDecay)
            return (penalty, "前作已弃读")
        }

        if prev.isFinished {
            let refDate = prev.finishedAt ?? prev.lastReadAt
            let daysSince = refDate.map { max(0, now.timeIntervalSince($0) / 86400.0) } ?? 10.0
            let recencyFactor = 0.48 + 0.52 * exp(-daysSince / 14.0)
            let boost = 24.0 * recencyFactor * gapDecay
            return (boost, gap <= 1.1 ? "系列下一卷 · 接续前作" : "同系列续卷")
        }

        if prev.status == .inProgress {
            // Active reading on prior volume warms up its sequels proportionally to prior volume's momentum & progress
            let hoursSince = prev.lastReadAt.map { max(0, now.timeIntervalSince($0) / 3600.0) } ?? 96.0
            let recency = exp(-hoursSince / 96.0)
            let freqFactor = min(1.0, log(1.0 + Double(prev.recentSessionCount)) / log(6.0))
            let progressFactor = 0.35 + 0.65 * min(1.0, max(0, prev.progress))
            let momentum = max(0.25, 0.45 * recency + 0.25 * freqFactor + 0.30 * progressFactor)
            let boost = 16.0 * momentum * gapDecay
            if boost >= 5.5 {
                return (boost, gap <= 1.1 ? "前作热读中 · 下一卷" : "前作热读中 · 续卷")
            }
            return (boost, nil)
        }

        if prev.status == .onHold {
            let penalty = -6.5 * max(0.45, gapDecay)
            return (penalty, nil)
        }

        return (0, nil)
    }

    private func computeNextToReadScore(
        record: DownloadRecord,
        stats: BookReadingStats?,
        now: Date,
        currentHour: Int,
        taste: GlobalTasteProfile,
        seriesSnapshots: [String: [SeriesVolumeInfo]]
    ) -> (Double, String) {
        let status = stats?.currentStatus ?? .unread
        let progress = stats?.currentProgress ?? 0

        // Finished books stay politely below active/unread reads unless specifically re-opened very recently
        if status == .finished || stats?.isPermanentlyFinished == true {
            let recency = stats?.lastReadAt.map { exp(-max(0, now.timeIntervalSince($0)) / (3600 * 48)) * 12 } ?? 0
            let invest = computeInvestmentProtection(stats: stats) * 0.35
            return (10.0 + recency + invest, "已读完")
        }

        // Dropped books rank lowest unless freshly re-engaged
        if status == .didNotFinish {
            return (4.0, "已弃读")
        }

        var score: Double = 25.0
        var topReason: String = "待阅读"

        // 1. Recency Momentum (0...34 pts)
        if let lastRead = stats?.lastReadAt {
            let hoursSince = max(0, now.timeIntervalSince(lastRead) / 3600.0)
            let recencyScore = 34.0 * exp(-hoursSince / 72.0)
            score += recencyScore
            if hoursSince < 24 {
                topReason = "正在热读"
            } else if hoursSince < 72 {
                topReason = "近期常读"
            }
        } else {
            // Freshly added unread book curiosity boost (decays over 5 days)
            let hoursSinceAdded = max(0, now.timeIntervalSince(record.savedAt) / 3600.0)
            let freshBoost = 22.0 * exp(-hoursSinceAdded / 120.0)
            score += freshBoost
            if hoursSinceAdded < 48 {
                topReason = "新加入书架"
            }
        }

        // 2. Reading Frequency in last 14 days (0...16 pts)
        if let sessions = stats?.sessions, !sessions.isEmpty {
            let recentCutoff = now.addingTimeInterval(-14 * 86400)
            let recentSessions = sessions.filter { $0.startedAt >= recentCutoff }
            let freqScore = min(16.0, log(1.0 + Double(recentSessions.count)) * 7.5)
            score += freqScore

            // 3. Session Depth & Immersion (0...12 pts)
            let avgMinutes = (stats?.averageSessionSeconds ?? 0) / 60.0
            let depthScore = min(12.0, log(1.0 + avgMinutes) * 3.8)
            score += depthScore

            // 4. Circadian Time-of-Day Habit Match (0...10 pts)
            var circadianMatch: Double = 0
            var weightSum: Double = 0
            for s in sessions.suffix(30) {
                let diff = min(abs(s.hourOfDay - currentHour), 24 - abs(s.hourOfDay - currentHour))
                let similarity = cos(Double(diff) / 12.0 * .pi) // +1 at exact hour, -1 at 12h away
                let w = max(60.0, s.durationSeconds)
                circadianMatch += max(0, similarity) * w
                weightSum += w
            }
            if weightSum > 0 {
                let ratio = circadianMatch / weightSum
                let circadianBonus = ratio * 10.0
                score += circadianBonus
                if ratio >= 0.72 && sessions.count >= 2 && topReason == "近期常读" {
                    topReason = "\(stats?.preferredReadingPeriod ?? "此时段")常读"
                }
            }
        }

        // 5. Zeigarnik Completion Pull (0...16 pts)
        if progress >= 0.70 && progress < 0.99 {
            score += 16.0
            topReason = "即将读完 · 剩 \(100 - Int((progress * 100).rounded()))%"
        } else if progress >= 0.20 && progress < 0.70 {
            score += 10.0
            if topReason == "待阅读" {
                topReason = "已读 \(Int((progress * 100).rounded()))%"
            }
        } else if progress > 0.01 {
            score += 5.0
        }

        // 6. Global Taste Affinity (-6...+12 pts)
        if let st = stats {
            var tasteBonus: Double = 0
            for tag in st.tags {
                tasteBonus += taste.tagWeights[tag.lowercased()] ?? 0
            }
            for author in st.authors {
                tasteBonus += (taste.authorWeights[author.lowercased()] ?? 0) * 1.4
            }
            let normalizedTaste = min(12.0, max(-6.0, tasteBonus * 2.2))
            score += normalizedTaste
            if normalizedTaste >= 5.0 && progress < 0.02 {
                topReason = "符合你的阅读偏好"
            }
        }

        // 7. Series Predecessor Weight Propagation (-18 ... +24 pts)
        // Applies especially to pre-downloaded waiting sequels (low/no personal reading yet)
        if progress < 0.15 {
            let (seriesDelta, seriesReason) = computeSeriesContinuationDelta(
                record: record,
                stats: stats,
                now: now,
                seriesSnapshots: seriesSnapshots
            )
            score += seriesDelta
            if let seriesReason, (seriesDelta >= 7.0 || seriesDelta <= -10.0) {
                topReason = seriesReason
            }
        }

        // 8. Modest Reading Investment Bonus (0 ... +5 pts) from total time & bookmarks/highlights
        let investBonus = computeInvestmentProtection(stats: stats) * 0.5
        score += investBonus

        // Gentle dampening for on-hold books so active reads stay on top
        if status == .onHold {
            score *= 0.65
            topReason = "搁置待续"
        }

        return (max(1.0, score), topReason)
    }

    // MARK: - Smart Storage Cleanup Advisor & Auto-Eviction Engine

    /// Ranks shelf books by deletion suitability (highest = best to delete).
    /// - `considerFileSize == true` (manual "智能清理"): rewards reclaiming big files.
    /// - `considerFileSize == false` (automatic quota eviction): purely evicts least-likely-to-read books,
    ///   never penalizing large unread illustrated books.
    /// - Locked books (`record.isLocked == true`) are strictly protected at the bottom and never recommended/evicted.
    func rankCleanupCandidates(_ records: [DownloadRecord], considerFileSize: Bool = true) -> [CleanupCandidateItem] {
        let now = Date()
        let seriesSnapshots = buildSeriesVolumeSnapshots(records: records)
        let nextToReadMap = Dictionary(
            uniqueKeysWithValues: rankBookshelf(records, sort: .smartNextToRead).map { ($0.record.id, $0.score) }
        )

        return records.map { rec in
            let st = statsByBookId[rec.bookId]
            if rec.isLocked {
                return CleanupCandidateItem(
                    record: rec,
                    stats: st,
                    cleanupScore: -999.0,
                    reason: "已锁定 · 永不自动清理",
                    isRecommendedToDelete: false
                )
            }

            let status = st?.currentStatus ?? .unread
            let nextScore = nextToReadMap[rec.id] ?? 25.0
            let sizeMB = Double(rec.fileSize) / (1024.0 * 1024.0)
            let sizeBonus = considerFileSize ? min(22.0, log(1.0 + sizeMB) * 6.0) : 0.0

            var score: Double = sizeBonus + max(0, (60.0 - nextScore) * 0.48)
            var reasons: [String] = []

            if status == .finished || st?.isPermanentlyFinished == true {
                score += 48.0
                reasons.append("已读完（数据永久保留）")
            } else if status == .didNotFinish {
                score += 44.0
                reasons.append("已弃读")
            } else if status == .onHold {
                score += 22.0
                reasons.append("已搁置")
            }

            // Series propagation in cleanup: sequels of a dropped series become higher cleanup priority;
            // immediate sequels of an actively-read/just-finished volume get protected!
            if (st?.currentProgress ?? 0) < 0.15 && status != .finished {
                let (seriesDelta, seriesReason) = computeSeriesContinuationDelta(
                    record: rec,
                    stats: st,
                    now: now,
                    seriesSnapshots: seriesSnapshots
                )
                if seriesDelta <= -10.0 {
                    score += min(24.0, abs(seriesDelta) * 1.1)
                    if let sr = seriesReason { reasons.append(sr) }
                } else if seriesDelta >= 10.0 {
                    score -= min(18.0, seriesDelta * 0.7)
                    reasons.append("系列下一卷 · 建议保留")
                }
            }

            if let lastRead = st?.lastReadAt {
                let daysIdle = now.timeIntervalSince(lastRead) / 86400.0
                if daysIdle >= 30 {
                    score += min(24.0, (daysIdle - 20.0) * 0.5)
                    reasons.append("\(Int(daysIdle)) 天未读")
                } else if daysIdle < 7 && status == .inProgress {
                    // Strongly protect actively read books
                    score -= 45.0
                    reasons.append("近期在读 · 建议保留")
                }
            } else {
                let daysSaved = now.timeIntervalSince(rec.savedAt) / 86400.0
                if daysSaved >= 21 {
                    score += 18.0
                    reasons.append("加入 \(Int(daysSaved)) 天未翻阅")
                } else if daysSaved < 5 {
                    score -= 18.0
                    reasons.append("新加入 · 建议保留")
                }
            }

            // Modest protection (up to -10 pts) for books with high reading time / bookmarks / highlights
            let investProtection = computeInvestmentProtection(stats: st)
            if investProtection > 0.5 {
                score -= investProtection
                if investProtection >= 6.0 && (status == .finished || status == .onHold) {
                    reasons.append("含多处书签/划线")
                }
            }

            if considerFileSize && sizeMB >= 15 {
                reasons.append(String(format: "占 %.1f MB", sizeMB))
            }

            let reasonText = reasons.isEmpty ? "低优先级缓存" : reasons.prefix(2).joined(separator: " · ")
            let recommended = score >= (considerFileSize ? 45.0 : 38.0)
            return CleanupCandidateItem(
                record: rec,
                stats: st,
                cleanupScore: score,
                reason: reasonText,
                isRecommendedToDelete: recommended
            )
        }
        .sorted { lhs, rhs in
            if abs(lhs.cleanupScore - rhs.cleanupScore) > 0.01 { return lhs.cleanupScore > rhs.cleanupScore }
            return considerFileSize ? (lhs.record.fileSize > rhs.record.fileSize) : (lhs.record.savedAt < rhs.record.savedAt)
        }
    }

    // MARK: - Whole-Library Taste Profile Builder

    func buildGlobalTasteProfile() -> GlobalTasteProfile {
        var tagWeights: [String: Double] = [:]
        var authorWeights: [String: Double] = [:]
        var seriesWeights: [String: Double] = [:]
        var publisherWeights: [String: Double] = [:]
        var finishedIds = Set<Int>()
        var inProgressIds = Set<Int>()
        var droppedIds = Set<Int>()

        for (_, st) in statsByBookId {
            switch st.currentStatus {
            case .finished:
                finishedIds.insert(st.bookId)
            case .inProgress:
                inProgressIds.insert(st.bookId)
            case .didNotFinish:
                droppedIds.insert(st.bookId)
            default:
                break
            }
            if st.isPermanentlyFinished {
                finishedIds.insert(st.bookId)
            }

            let hours = st.totalReadingSeconds / 3600.0
            let engagement = log(1.0 + hours * 2.0 + Double(st.sessionCount) * 0.4)
            let sentimentMultiplier: Double
            switch st.currentStatus {
            case .finished:
                sentimentMultiplier = 1.6 + engagement
            case .inProgress:
                sentimentMultiplier = 0.8 + engagement * 0.8
            case .onHold:
                sentimentMultiplier = 0.25
            case .didNotFinish:
                sentimentMultiplier = -0.75
            case .unread:
                sentimentMultiplier = 0.0
            }

            guard abs(sentimentMultiplier) > 0.01 else { continue }

            for tag in st.tags {
                tagWeights[tag.lowercased(), default: 0] += sentimentMultiplier
            }
            for author in st.authors {
                authorWeights[author.lowercased(), default: 0] += sentimentMultiplier * 1.2
            }
            if let s = st.seriesName, !s.isEmpty {
                seriesWeights[s.lowercased(), default: 0] += sentimentMultiplier * 1.3
            }
            if let p = st.publisher, !p.isEmpty {
                publisherWeights[p.lowercased(), default: 0] += sentimentMultiplier * 0.5
            }
        }

        let topTags = tagWeights
            .filter { $0.value > 0.4 }
            .sorted { $0.value > $1.value }
            .prefix(5)
            .map(\.key)

        let topAuthors = authorWeights
            .filter { $0.value > 0.6 }
            .sorted { $0.value > $1.value }
            .prefix(3)
            .map(\.key)

        return GlobalTasteProfile(
            tagWeights: tagWeights,
            authorWeights: authorWeights,
            seriesWeights: seriesWeights,
            publisherWeights: publisherWeights,
            finishedBookIds: finishedIds,
            inProgressBookIds: inProgressIds,
            droppedBookIds: droppedIds,
            topPositiveTags: Array(topTags),
            topPositiveAuthors: Array(topAuthors)
        )
    }

    // MARK: - Persistence

    private func load() {
        guard let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode([Int: BookReadingStats].self, from: data) else {
            statsByBookId = [:]
            return
        }
        statsByBookId = decoded
    }

    /// Replaces the entire reading archive when restoring from an iCloud backup on a new device.
    func replaceAllStats(_ newStats: [Int: BookReadingStats]) {
        statsByBookId = newStats
        persist(immediate: true)
    }

    private func persist(immediate: Bool = true) {
        pendingPersistTask?.cancel()
        pendingPersistTask = nil

        let url = storageURL
        if immediate {
            let snapshot = statsByBookId
            persistQueue.async {
                if let data = try? JSONEncoder().encode(snapshot) {
                    try? data.write(to: url, options: .atomic)
                }
            }
            onDataMutated?()
        } else {
            // Coalesce frequent page-turn saves off the main thread so animations stay locked at 120fps
            pendingPersistTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 900_000_000)
                guard let self, !Task.isCancelled else { return }
                let snapshot = self.statsByBookId
                self.persistQueue.async {
                    if let data = try? JSONEncoder().encode(snapshot) {
                        try? data.write(to: url, options: .atomic)
                    }
                }
                self.onDataMutated?()
            }
        }
    }
}
