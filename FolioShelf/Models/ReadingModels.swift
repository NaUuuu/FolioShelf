import Foundation
import SwiftUI

// MARK: - Reading Session, Content Anchors & Annotations

/// Rich multi-context text anchor captured around a reading position, bookmark, or highlight.
/// Enables accurate relocation even after an ebook is edited or has chapters added/removed on PC.
struct ReadingContentAnchor: Codable, Equatable {
    let centerExcerpt: String
    let beforeContext: String
    let afterContext: String
    let chapterTitle: String
    let approximateGlobalProgress: Double

    var hasUsableText: Bool {
        centerExcerpt.trimmingCharacters(in: .whitespacesAndNewlines).count >= 8
            || beforeContext.trimmingCharacters(in: .whitespacesAndNewlines).count >= 12
            || afterContext.trimmingCharacters(in: .whitespacesAndNewlines).count >= 12
    }
}

struct ReadingSessionRecord: Codable, Identifiable, Equatable {
    let id: UUID
    let startedAt: Date
    let durationSeconds: TimeInterval
    let startProgress: Double
    let endProgress: Double
    let pagesTurned: Int
    let hourOfDay: Int   // 0...23
    let weekday: Int     // 1...7

    init(
        id: UUID = UUID(),
        startedAt: Date,
        durationSeconds: TimeInterval,
        startProgress: Double,
        endProgress: Double,
        pagesTurned: Int
    ) {
        self.id = id
        self.startedAt = startedAt
        self.durationSeconds = max(0, durationSeconds)
        self.startProgress = min(1, max(0, startProgress))
        self.endProgress = min(1, max(0, endProgress))
        self.pagesTurned = max(0, pagesTurned)
        let cal = Calendar.current
        self.hourOfDay = cal.component(.hour, from: startedAt)
        self.weekday = cal.component(.weekday, from: startedAt)
    }
}

struct BookBookmark: Codable, Identifiable, Equatable {
    let id: UUID
    let chapterIndex: Int
    let chapterTitle: String
    let pageInChapter: Int
    let progress: Double
    let excerpt: String
    let createdAt: Date
    let anchor: ReadingContentAnchor?
    let localRatioHint: Double?

    init(
        id: UUID = UUID(),
        chapterIndex: Int,
        chapterTitle: String,
        pageInChapter: Int,
        progress: Double,
        excerpt: String,
        createdAt: Date = Date(),
        anchor: ReadingContentAnchor? = nil,
        localRatioHint: Double? = nil
    ) {
        self.id = id
        self.chapterIndex = chapterIndex
        self.chapterTitle = chapterTitle
        self.pageInChapter = pageInChapter
        self.progress = progress
        self.excerpt = excerpt
        self.createdAt = createdAt
        self.anchor = anchor
        self.localRatioHint = localRatioHint
    }
}

struct BookHighlight: Codable, Identifiable, Equatable {
    let id: UUID
    let chapterIndex: Int
    let chapterTitle: String
    let progress: Double
    let text: String
    let colorHex: String
    let note: String
    let createdAt: Date
    let anchor: ReadingContentAnchor?

    init(
        id: UUID = UUID(),
        chapterIndex: Int,
        chapterTitle: String,
        progress: Double,
        text: String,
        colorHex: String = "#F6C945",
        note: String = "",
        createdAt: Date = Date(),
        anchor: ReadingContentAnchor? = nil
    ) {
        self.id = id
        self.chapterIndex = chapterIndex
        self.chapterTitle = chapterTitle
        self.progress = progress
        self.text = text
        self.colorHex = colorHex
        self.note = note
        self.createdAt = createdAt
        self.anchor = anchor
    }
}

// MARK: - Persistent Per-Book Reading Analytics (Survives Shelf Deletion)

struct BookReadingStats: Codable, Identifiable, Equatable {
    var id: Int { bookId }
    let bookId: Int
    var title: String
    var authors: [String]
    var tags: [String]
    var seriesName: String?
    var seriesIndex: Double?
    var publisher: String?

    var totalReadingSeconds: TimeInterval = 0
    var sessionCount: Int = 0
    var totalPagesRead: Int = 0
    var sessions: [ReadingSessionRecord] = []

    var currentProgress: Double = 0
    var maxProgressReached: Double = 0
    var currentChapterIndex: Int = 0
    var currentPageInChapter: Int = 0
    var currentChapterTitle: String = ""
    var readingAnchor: ReadingContentAnchor? = nil
    var pendingRelocatedSnippet: String? = nil
    var pendingRelocatedRatio: Double? = nil

    var firstReadAt: Date?
    var lastReadAt: Date?
    var finishedAt: Date?

    /// Once a book is read to completion OR manually marked `.finished`,
    /// future reading behavior will NEVER downgrade or alter its status.
    var isPermanentlyFinished: Bool = false
    var currentStatus: ReadStatusOption = .unread
    var statusReason: String?
    var manualOverrideAt: Date?
    var lastStatusUpdatedAt: Date?

    var bookmarks: [BookBookmark] = []
    var highlights: [BookHighlight] = []

    var hasAnyReadingActivity: Bool {
        totalReadingSeconds > 0 || sessionCount > 0 || currentProgress > 0 || maxProgressReached > 0 || finishedAt != nil
    }

    var progressPercentInt: Int {
        Int((max(0, min(1, currentProgress)) * 100).rounded())
    }

    var progressPercentage: Int {
        progressPercentInt
    }

    var formattedTotalDuration: String {
        Self.formatDuration(totalReadingSeconds)
    }

    var averageSessionSeconds: TimeInterval {
        guard sessionCount > 0 else { return 0 }
        return totalReadingSeconds / Double(sessionCount)
    }

    var formattedAverageSession: String {
        Self.formatDuration(averageSessionSeconds)
    }

    var readingDaysCount: Int {
        let cal = Calendar.current
        let days = Set(sessions.map { cal.startOfDay(for: $0.startedAt) })
        if !days.isEmpty { return days.count }
        return firstReadAt != nil ? 1 : 0
    }

    var pagesPerHour: Int {
        let hours = totalReadingSeconds / 3600.0
        guard hours >= 0.02, totalPagesRead > 0 else { return 0 }
        return Int((Double(totalPagesRead) / hours).rounded())
    }

    var preferredReadingPeriod: String? {
        guard !sessions.isEmpty else { return nil }
        var buckets: [String: TimeInterval] = [:]
        for s in sessions {
            let label: String
            switch s.hourOfDay {
            case 5..<11: label = "清晨"
            case 11..<14: label = "午间"
            case 14..<18: label = "午后"
            case 18..<22: label = "晚间"
            default: label = "深夜"
            }
            buckets[label, default: 0] += max(60, s.durationSeconds)
        }
        return buckets.max(by: { $0.value < $1.value })?.key
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        if total < 60 {
            return total <= 0 ? "0 分钟" : "\(total) 秒"
        }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        if hours > 0 {
            return minutes > 0 ? "\(hours) 小时 \(minutes) 分钟" : "\(hours) 小时"
        }
        return "\(minutes) 分钟"
    }
}

// MARK: - Global Taste Profile (For Whole-Library Post-Read Recommendations)

struct GlobalTasteProfile {
    let tagWeights: [String: Double]
    let authorWeights: [String: Double]
    let seriesWeights: [String: Double]
    let publisherWeights: [String: Double]
    let finishedBookIds: Set<Int>
    let inProgressBookIds: Set<Int>
    let droppedBookIds: Set<Int>
    let topPositiveTags: [String]
    let topPositiveAuthors: [String]
}

// MARK: - Bookshelf Sorting & Cleanup Models

enum ShelfSortOption: String, CaseIterable, Identifiable {
    case smartNextToRead = "smart_next"
    case lastRead = "last_read"
    case addedNewest = "added_newest"
    case titleAZ = "title_az"
    case progressDesc = "progress_desc"
    case fileSizeDesc = "size_desc"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .smartNextToRead: return "智能推荐（最想读）"
        case .lastRead: return "最近阅读"
        case .addedNewest: return "最近加入"
        case .titleAZ: return "书名 A → Z"
        case .progressDesc: return "阅读进度"
        case .fileSizeDesc: return "占用空间"
        }
    }

    var shortTitle: String {
        switch self {
        case .smartNextToRead: return "智能最想读"
        case .lastRead: return "最近阅读"
        case .addedNewest: return "最近加入"
        case .titleAZ: return "书名排序"
        case .progressDesc: return "阅读进度"
        case .fileSizeDesc: return "占用空间"
        }
    }

    var systemImage: String {
        switch self {
        case .smartNextToRead: return "sparkles"
        case .lastRead: return "clock.arrow.circlepath"
        case .addedNewest: return "calendar.badge.plus"
        case .titleAZ: return "textformat.abc"
        case .progressDesc: return "chart.bar.fill"
        case .fileSizeDesc: return "internaldrive"
        }
    }
}

struct ShelfRankedItem: Identifiable {
    var id: UUID { record.id }
    let record: DownloadRecord
    let stats: BookReadingStats?
    let score: Double
    let reasonBadge: String
}

struct CleanupCandidateItem: Identifiable {
    var id: UUID { record.id }
    let record: DownloadRecord
    let stats: BookReadingStats?
    let cleanupScore: Double
    let reason: String
    let isRecommendedToDelete: Bool
}

// MARK: - Reader Appearance, Typography & Fonts

enum ReaderTheme: String, CaseIterable, Codable, Identifiable {
    case paper = "paper"
    case sepia = "sepia"
    case quiet = "quiet"
    case calmDark = "calm_dark"
    case oled = "oled"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .paper: return "纸白"
        case .sepia: return "暖黄"
        case .quiet: return "柔灰"
        case .calmDark: return "墨夜"
        case .oled: return "纯黑"
        }
    }

    var isDark: Bool {
        self == .calmDark || self == .oled
    }

    var backgroundHex: String {
        switch self {
        case .paper: return "#FCFAF7"
        case .sepia: return "#F5EBD6"
        case .quiet: return "#EAEAEA"
        case .calmDark: return "#1B1C20"
        case .oled: return "#000000"
        }
    }

    var textHex: String {
        switch self {
        case .paper: return "#1C1B19"
        case .sepia: return "#3A2E1E"
        case .quiet: return "#242426"
        case .calmDark: return "#D9D6CE"
        case .oled: return "#C8C6C0"
        }
    }

    var secondaryTextHex: String {
        switch self {
        case .paper: return "#757068"
        case .sepia: return "#84735C"
        case .quiet: return "#6E6E73"
        case .calmDark: return "#8E8D94"
        case .oled: return "#7C7C82"
        }
    }

    var backgroundColor: Color {
        Color(hex: backgroundHex)
    }

    var textColor: Color {
        Color(hex: textHex)
    }
}

enum PageTurnStyle: String, CaseIterable, Codable, Identifiable {
    case slide = "slide"
    case card = "card"
    case curl = "curl"
    case fade = "fade"
    case scroll = "scroll"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .slide: return "滑动"
        case .card: return "卡片"
        case .curl: return "拟真"
        case .fade: return "淡入"
        case .scroll: return "滚动"
        }
    }

    var systemImage: String {
        switch self {
        case .slide: return "rectangle.portrait.and.arrow.right"
        case .card: return "rectangle.stack.fill"
        case .curl: return "book.pages"
        case .fade: return "sparkles.rectangle.stack"
        case .scroll: return "arrow.up.and.down.text.horizontal"
        }
    }
}

enum ReaderTextAlignment: String, CaseIterable, Codable, Identifiable {
    case justified = "justify"
    case leading = "left"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .justified: return "两端对齐"
        case .leading: return "左对齐"
        }
    }
}

struct ReaderFontOption: Identifiable, Hashable {
    let id: String
    let displayName: String
    let subtitle: String
    let cssFamily: String
    let bundledFileName: String?   // Stored in Bundle.main under Fonts/ or root
    let isChinesePrimary: Bool

    var mimeFormatHint: String {
        guard let name = bundledFileName?.lowercased() else { return "truetype" }
        if name.hasSuffix(".woff2") { return "woff2" }
        if name.hasSuffix(".woff") { return "woff" }
        if name.hasSuffix(".otf") { return "opentype" }
        return "truetype"
    }

    static let catalog: [ReaderFontOption] = [
        // Bundled Open-Source Chinese Literary Fonts (Always Offline Available)
        ReaderFontOption(
            id: "KingHwaOldSong",
            displayName: "京华老宋体",
            subtitle: "复古铅印 · 经典出版风",
            cssFamily: "'KingHwaOldSong', 'Songti SC', serif",
            bundledFileName: "KingHwaOldSong.ttf",
            isChinesePrimary: true
        ),
        ReaderFontOption(
            id: "LXGWWenKai",
            displayName: "霞鹜文楷",
            subtitle: "温润雅致 · 电子书首选",
            cssFamily: "'LXGWWenKai', 'Kaiti SC', serif",
            bundledFileName: "LXGWWenKai.ttf",
            isChinesePrimary: true
        ),
        ReaderFontOption(
            id: "HuiwenMincho",
            displayName: "汇文明朝体",
            subtitle: "古籍明朝 · 典雅清隽",
            cssFamily: "'HuiwenMincho', 'Songti SC', serif",
            bundledFileName: "HuiwenMincho.ttf",
            isChinesePrimary: true
        ),
        ReaderFontOption(
            id: "SourceHanSerifSC",
            displayName: "思源宋体",
            subtitle: "现代精排 · 清晰易读",
            cssFamily: "'SourceHanSerifSC', 'Songti SC', serif",
            bundledFileName: "SourceHanSerifSC.woff",
            isChinesePrimary: true
        ),
        ReaderFontOption(
            id: "TsangerJinKai",
            displayName: "仓耳今楷",
            subtitle: "现代楷体 · 舒展流畅",
            cssFamily: "'TsangerJinKai', 'Kaiti SC', serif",
            bundledFileName: "TsangerJinKai.woff",
            isChinesePrimary: true
        ),
        ReaderFontOption(
            id: "SourceHanSansSC",
            displayName: "思源黑体",
            subtitle: "极简无衬线 · 轻快现代",
            cssFamily: "'SourceHanSansSC', 'PingFang SC', sans-serif",
            bundledFileName: "SourceHanSansSC.woff",
            isChinesePrimary: true
        ),

        // Native iOS Built-in Chinese & Japanese Fonts
        ReaderFontOption(
            id: "SongtiSC",
            displayName: "华文宋体",
            subtitle: "系统原生 · 端庄传统",
            cssFamily: "'Songti SC', 'STSong', serif",
            bundledFileName: nil,
            isChinesePrimary: true
        ),
        ReaderFontOption(
            id: "KaitiSC",
            displayName: "华文楷体",
            subtitle: "系统原生 · 书卷气韵",
            cssFamily: "'Kaiti SC', 'STKaiti', serif",
            bundledFileName: nil,
            isChinesePrimary: true
        ),
        ReaderFontOption(
            id: "STFangsong",
            displayName: "华文仿宋",
            subtitle: "系统原生 · 秀丽纤细",
            cssFamily: "'STFangsong', 'FangSong', serif",
            bundledFileName: nil,
            isChinesePrimary: true
        ),
        ReaderFontOption(
            id: "PingFangSC",
            displayName: "苹方",
            subtitle: "系统原生 · 清爽现代",
            cssFamily: "'PingFang SC', -apple-system, sans-serif",
            bundledFileName: nil,
            isChinesePrimary: true
        ),
        ReaderFontOption(
            id: "HeitiSC",
            displayName: "华文黑体",
            subtitle: "系统原生 · 醒目清晰",
            cssFamily: "'Heiti SC', 'STHeiti', sans-serif",
            bundledFileName: nil,
            isChinesePrimary: true
        ),
        ReaderFontOption(
            id: "HiraginoMincho",
            displayName: "冬青明朝",
            subtitle: "日系轻小说 · 细腻优雅",
            cssFamily: "'Hiragino Mincho ProN', 'Songti SC', serif",
            bundledFileName: nil,
            isChinesePrimary: true
        ),

        // Western / Apple Books Classic Fonts
        ReaderFontOption(
            id: "NewYork",
            displayName: "New York",
            subtitle: "Apple Books 默认衬线",
            cssFamily: "ui-serif, 'New York', 'Songti SC', serif",
            bundledFileName: nil,
            isChinesePrimary: false
        ),
        ReaderFontOption(
            id: "Georgia",
            displayName: "Georgia",
            subtitle: "经典英文阅读衬线",
            cssFamily: "Georgia, 'Songti SC', serif",
            bundledFileName: nil,
            isChinesePrimary: false
        ),
        ReaderFontOption(
            id: "Palatino",
            displayName: "Palatino",
            subtitle: "文艺复兴古典衬线",
            cssFamily: "Palatino, 'Songti SC', serif",
            bundledFileName: nil,
            isChinesePrimary: false
        ),
        ReaderFontOption(
            id: "Baskerville",
            displayName: "Baskerville",
            subtitle: "精致英伦排版衬线",
            cssFamily: "Baskerville, 'Songti SC', serif",
            bundledFileName: nil,
            isChinesePrimary: false
        )
    ]

    static func find(_ id: String) -> ReaderFontOption {
        catalog.first(where: { $0.id == id }) ?? catalog[0]
    }
}

enum ReaderHUDLayoutMode: String, CaseIterable, Codable, Identifiable {
    case classic = "classic"
    case oneHanded = "one_handed"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .classic: return "经典上下"
        case .oneHanded: return "单手底栏"
        }
    }

    var subtitle: String {
        switch self {
        case .classic: return "顶栏功能 + 底部进度"
        case .oneHanded: return "按键汇聚底部，拇指直达"
        }
    }

    var systemImage: String {
        switch self {
        case .classic: return "rectangle.split.1x2"
        case .oneHanded: return "hand.point.up.left.fill"
        }
    }
}

struct ReaderSettings: Codable, Equatable {
    var theme: ReaderTheme = .paper
    var fontId: String = "KingHwaOldSong"
    var fontSize: Double = 19.0
    var lineHeight: Double = 1.75
    var paragraphSpacing: Double = 0.72
    var horizontalMargin: Double = 22.0
    var textAlignment: ReaderTextAlignment = .justified
    var pageTurnStyle: PageTurnStyle = .slide
    var hudLayoutMode: ReaderHUDLayoutMode = .classic
    var showFooterInfo: Bool = true
    var enableFirstLineIndent: Bool = true

    private static let defaultsKey = "folioshelf.reader_settings.v1"

    enum CodingKeys: String, CodingKey {
        case theme, fontId, fontSize, lineHeight, paragraphSpacing, horizontalMargin
        case textAlignment, pageTurnStyle, hudLayoutMode, showFooterInfo, enableFirstLineIndent
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        theme = try c.decodeIfPresent(ReaderTheme.self, forKey: .theme) ?? .paper
        fontId = try c.decodeIfPresent(String.self, forKey: .fontId) ?? "KingHwaOldSong"
        fontSize = try c.decodeIfPresent(Double.self, forKey: .fontSize) ?? 19.0
        lineHeight = try c.decodeIfPresent(Double.self, forKey: .lineHeight) ?? 1.75
        paragraphSpacing = try c.decodeIfPresent(Double.self, forKey: .paragraphSpacing) ?? 0.72
        horizontalMargin = try c.decodeIfPresent(Double.self, forKey: .horizontalMargin) ?? 22.0
        textAlignment = try c.decodeIfPresent(ReaderTextAlignment.self, forKey: .textAlignment) ?? .justified
        pageTurnStyle = try c.decodeIfPresent(PageTurnStyle.self, forKey: .pageTurnStyle) ?? .slide
        hudLayoutMode = try c.decodeIfPresent(ReaderHUDLayoutMode.self, forKey: .hudLayoutMode) ?? .classic
        showFooterInfo = try c.decodeIfPresent(Bool.self, forKey: .showFooterInfo) ?? true
        enableFirstLineIndent = try c.decodeIfPresent(Bool.self, forKey: .enableFirstLineIndent) ?? true
    }

    static func load() -> ReaderSettings {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(ReaderSettings.self, from: data) else {
            return ReaderSettings()
        }
        return decoded
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

// MARK: - Color Hex Helper

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b: Double
        if cleaned.count == 6 {
            r = Double((int >> 16) & 0xFF) / 255.0
            g = Double((int >> 8) & 0xFF) / 255.0
            b = Double(int & 0xFF) / 255.0
        } else {
            r = 1; g = 1; b = 1
        }
        self.init(red: r, green: g, blue: b)
    }
}
