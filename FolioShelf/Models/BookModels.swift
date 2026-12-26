import Foundation
import UniformTypeIdentifiers

// MARK: - Auth & Server Info

struct CSRFResponse: Decodable {
    let csrfToken: String

    enum CodingKeys: String, CodingKey {
        case csrfToken = "csrf_token"
    }
}

struct HealthResponse: Decodable {
    let status: String
    let api: String?
}

struct UserInfo: Decodable {
    let id: Int?
    let name: String
    let instanceName: String?

    enum CodingKeys: String, CodingKey {
        case id, name
        case instanceName = "instance_name"
    }
}

// MARK: - Book List & Detail

struct BookListResponse: Decodable {
    let items: [BookSummary]
    let page: Int
    let perPage: Int
    let total: Int
    let sort: String?

    enum CodingKeys: String, CodingKey {
        case items, page, total, sort
        case perPage = "per_page"
    }
}

struct BookSummary: Codable, Identifiable, Hashable {
    let id: Int
    let title: String
    let authors: [String]
    let series: String?
    let seriesId: Int?
    let seriesIndex: Double?
    let coverUrl: String?
    let formats: [String]
    let tags: [String]
    let dateAdded: String?
    let lastModified: String?
    let read: Bool
    let inProgress: Bool
    let readStatus: String?
    let favorited: Bool?
    let personalRating: Double?

    enum CodingKeys: String, CodingKey {
        case id, title, authors, series, formats, tags, read, favorited
        case seriesId = "series_id"
        case seriesIndex = "series_index"
        case coverUrl = "cover_url"
        case dateAdded = "date_added"
        case lastModified = "last_modified"
        case inProgress = "in_progress"
        case readStatus = "read_status"
        case personalRating = "personal_rating"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "未命名书籍"
        authors = try c.decodeIfPresent([String].self, forKey: .authors) ?? []
        series = try c.decodeIfPresent(String.self, forKey: .series)
        seriesId = try c.decodeIfPresent(Int.self, forKey: .seriesId)
        seriesIndex = try c.decodeIfPresent(Double.self, forKey: .seriesIndex)
        coverUrl = try c.decodeIfPresent(String.self, forKey: .coverUrl)
        formats = try c.decodeIfPresent([String].self, forKey: .formats) ?? []
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        dateAdded = try c.decodeIfPresent(String.self, forKey: .dateAdded)
        lastModified = try c.decodeIfPresent(String.self, forKey: .lastModified)
        read = try c.decodeIfPresent(Bool.self, forKey: .read) ?? false
        inProgress = try c.decodeIfPresent(Bool.self, forKey: .inProgress) ?? false
        readStatus = try c.decodeIfPresent(String.self, forKey: .readStatus)
        favorited = try c.decodeIfPresent(Bool.self, forKey: .favorited)
        personalRating = try c.decodeIfPresent(Double.self, forKey: .personalRating)
    }

    var authorsDisplay: String {
        authors.isEmpty ? "未知作者" : authors.joined(separator: " / ")
    }

    var seriesIndexFormatted: String? {
        guard let idx = seriesIndex else { return nil }
        if idx.truncatingRemainder(dividingBy: 1) == 0 {
            return "#\(Int(idx))"
        }
        return String(format: "#%.1f", idx)
    }

    var highResCoverUrl: String? {
        guard let url = coverUrl else { return nil }
        return url.replacingOccurrences(of: "/sm", with: "/md")
    }
}

struct NamedEntity: Codable, Identifiable, Hashable {
    let id: Int
    let name: String
}

struct LanguageEntity: Codable, Identifiable, Hashable {
    let id: String
    let name: String
}

struct BookIdentifier: Codable, Hashable, Identifiable {
    var id: String { "\(type):\(val)" }
    let type: String
    let val: String
    let url: String?
    let label: String?
}

struct BookFormat: Codable, Hashable, Identifiable {
    var id: String { format.uppercased() }
    let format: String
    let sizeBytes: Int64?
    let downloadUrl: String
    let readUrl: String?
    let contentUrl: String?

    enum CodingKeys: String, CodingKey {
        case format
        case sizeBytes = "size_bytes"
        case downloadUrl = "download_url"
        case readUrl = "read_url"
        case contentUrl = "content_url"
    }

    var formattedSize: String {
        guard let bytes = sizeBytes, bytes > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

struct BookDetail: Decodable, Identifiable {
    let id: Int
    let title: String
    let authors: [NamedEntity]
    let series: NamedEntity?
    let seriesIndex: Double?
    let rating: Double?
    let personalRating: Double?
    let coverUrl: String?
    let pubdate: String?
    let dateAdded: String?
    let lastModified: String?
    let descriptionHtml: String?
    let tags: [NamedEntity]
    let languages: [LanguageEntity]
    let publishers: [NamedEntity]
    let identifiers: [BookIdentifier]
    let formats: [BookFormat]
    let read: Bool
    let favorited: Bool
    let inProgress: Bool
    let readStatus: String?

    enum CodingKeys: String, CodingKey {
        case id, title, authors, series, rating, pubdate, tags, languages, publishers, identifiers, formats, read, favorited
        case seriesIndex = "series_index"
        case personalRating = "personal_rating"
        case coverUrl = "cover_url"
        case dateAdded = "date_added"
        case lastModified = "last_modified"
        case descriptionHtml = "description_html"
        case inProgress = "in_progress"
        case readStatus = "read_status"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "未命名书籍"
        authors = try c.decodeIfPresent([NamedEntity].self, forKey: .authors) ?? []
        series = try c.decodeIfPresent(NamedEntity.self, forKey: .series)
        seriesIndex = try c.decodeIfPresent(Double.self, forKey: .seriesIndex)
        rating = try c.decodeIfPresent(Double.self, forKey: .rating)
        personalRating = try c.decodeIfPresent(Double.self, forKey: .personalRating)
        coverUrl = try c.decodeIfPresent(String.self, forKey: .coverUrl)
        pubdate = try c.decodeIfPresent(String.self, forKey: .pubdate)
        dateAdded = try c.decodeIfPresent(String.self, forKey: .dateAdded)
        lastModified = try c.decodeIfPresent(String.self, forKey: .lastModified)
        descriptionHtml = try c.decodeIfPresent(String.self, forKey: .descriptionHtml)
        tags = try c.decodeIfPresent([NamedEntity].self, forKey: .tags) ?? []
        languages = try c.decodeIfPresent([LanguageEntity].self, forKey: .languages) ?? []
        publishers = try c.decodeIfPresent([NamedEntity].self, forKey: .publishers) ?? []
        identifiers = try c.decodeIfPresent([BookIdentifier].self, forKey: .identifiers) ?? []
        formats = try c.decodeIfPresent([BookFormat].self, forKey: .formats) ?? []
        read = try c.decodeIfPresent(Bool.self, forKey: .read) ?? false
        favorited = try c.decodeIfPresent(Bool.self, forKey: .favorited) ?? false
        inProgress = try c.decodeIfPresent(Bool.self, forKey: .inProgress) ?? false
        readStatus = try c.decodeIfPresent(String.self, forKey: .readStatus)
    }

    var effectiveStars: Double? {
        let raw = personalRating ?? rating
        guard let score = raw, score > 0 else { return nil }
        return score / 2.0
    }

    var authorsDisplay: String {
        authors.isEmpty ? "未知作者" : authors.map(\.name).joined(separator: " / ")
    }

    var seriesIndexFormatted: String? {
        guard let idx = seriesIndex else { return nil }
        if idx.truncatingRemainder(dividingBy: 1) == 0 {
            return "第 \(Int(idx)) 卷"
        }
        return String(format: "第 %.1f 卷", idx)
    }

    var plainDescription: String {
        guard let html = descriptionHtml, !html.isEmpty else { return "" }
        return HTMLTextCleaner.plainText(from: html)
    }
}

// MARK: - Browse Entities

enum EntityIdentifier: Hashable, Codable {
    case int(Int)
    case string(String)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intVal = try? container.decode(Int.self) {
            self = .int(intVal)
        } else {
            self = .string(try container.decode(String.self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .int(let v): try container.encode(v)
        case .string(let v): try container.encode(v)
        }
    }

    var stringValue: String {
        switch self {
        case .int(let v): return String(v)
        case .string(let v): return v
        }
    }

    var intValue: Int? {
        if case .int(let v) = self { return v }
        return Int(stringValue)
    }
}

struct BrowseEntity: Codable, Identifiable, Hashable {
    let rawId: EntityIdentifier
    let name: String
    let count: Int
    let coverUrl: String?

    var id: String { rawId.stringValue }

    enum CodingKeys: String, CodingKey {
        case rawId = "id"
        case name, count
        case coverUrl = "cover_url"
    }
}

struct BrowseListResponse: Decodable {
    let items: [BrowseEntity]
    let total: Int?
    let unfilteredTotal: Int?
    let nextOffset: Int?

    enum CodingKeys: String, CodingKey {
        case items, total
        case unfilteredTotal = "unfiltered_total"
        case nextOffset = "next_offset"
    }
}

// MARK: - Shelves & Smart Shelves

struct ShelfItem: Codable, Identifiable, Hashable {
    let id: Int
    let name: String
    let isPublic: Bool
    let count: Int

    enum CodingKeys: String, CodingKey {
        case id, name, count
        case isPublic = "is_public"
    }
}

struct ShelfListResponse: Decodable {
    let items: [ShelfItem]
}

struct MagicShelfItem: Codable, Identifiable, Hashable {
    let id: Int
    let name: String
    let icon: String
    let isPublic: Bool
    let isSystem: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, icon
        case isPublic = "is_public"
        case isSystem = "is_system"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        icon = try c.decodeIfPresent(String.self, forKey: .icon) ?? "📚"
        isPublic = try c.decodeIfPresent(Bool.self, forKey: .isPublic) ?? false
        isSystem = try c.decodeIfPresent(Bool.self, forKey: .isSystem) ?? false
    }
}

struct MagicShelfListResponse: Decodable {
    let items: [MagicShelfItem]
}

// MARK: - Advanced Search

struct SearchOptionsResponse: Decodable {
    let tags: [NamedEntity]
    let series: [NamedEntity]
    let languages: [NamedEntity]
    let formats: [String]
}

struct AdvancedSearchPayload: Encodable {
    var title: String = ""
    var authors: String = ""
    var publisher: String = ""
    var comments: String = ""
    var publishstart: String = ""
    var publishend: String = ""
    var ratingLow: String = ""
    var ratingHigh: String = ""
    var readStatus: String = "all"
    var includeTag: [String] = []
    var excludeTag: [String] = []
    var includeSerie: [String] = []
    var includeLanguage: [String] = []
    var includeExtension: [String] = []
    var sort: String = "new"
    var page: Int = 1
    var perPage: Int = 30

    enum CodingKeys: String, CodingKey {
        case title, authors, publisher, comments, publishstart, publishend, sort, page
        case ratingLow = "rating_low"
        case ratingHigh = "rating_high"
        case readStatus = "read_status"
        case includeTag = "include_tag"
        case excludeTag = "exclude_tag"
        case includeSerie = "include_serie"
        case includeLanguage = "include_language"
        case includeExtension = "include_extension"
        case perPage = "per_page"
    }

    var isEmpty: Bool {
        title.trimmingCharacters(in: .whitespaces).isEmpty &&
        authors.trimmingCharacters(in: .whitespaces).isEmpty &&
        publisher.trimmingCharacters(in: .whitespaces).isEmpty &&
        comments.trimmingCharacters(in: .whitespaces).isEmpty &&
        publishstart.isEmpty &&
        publishend.isEmpty &&
        ratingLow.isEmpty &&
        ratingHigh.isEmpty &&
        readStatus == "all" &&
        includeTag.isEmpty &&
        excludeTag.isEmpty &&
        includeSerie.isEmpty &&
        includeLanguage.isEmpty &&
        includeExtension.isEmpty
    }
}

// MARK: - Sort, Filter & Category Enums

enum BookSortOption: String, CaseIterable, Identifiable {
    case newest = "new"
    case oldest = "old"
    case titleAZ = "abc"
    case titleZA = "zyx"
    case authorAZ = "authaz"
    case authorZA = "authza"
    case pubNewest = "pubnew"
    case pubOldest = "pubold"
    case seriesAZ = "seriesaz"
    case seriesZA = "seriesza"
    case modifiedNewest = "modifiednew"
    case ratingDesc = "ratingdesc"
    case ratingAsc = "ratingasc"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .newest: return "最新入库"
        case .oldest: return "最早入库"
        case .titleAZ: return "书名 A → Z"
        case .titleZA: return "书名 Z → A"
        case .authorAZ: return "作者 A → Z"
        case .authorZA: return "作者 Z → A"
        case .pubNewest: return "出版时间（新到旧）"
        case .pubOldest: return "出版时间（旧到新）"
        case .seriesAZ: return "系列 A → Z"
        case .seriesZA: return "系列 Z → A"
        case .modifiedNewest: return "最近更新"
        case .ratingDesc: return "评分从高到低"
        case .ratingAsc: return "评分从低到高"
        }
    }

    var systemImage: String {
        switch self {
        case .newest, .pubNewest, .modifiedNewest: return "arrow.down.circle"
        case .oldest, .pubOldest: return "arrow.up.circle"
        case .titleAZ, .authorAZ, .seriesAZ: return "textformat.abc"
        case .titleZA, .authorZA, .seriesZA: return "arrow.up.arrow.down"
        case .ratingDesc, .ratingAsc: return "star"
        }
    }
}

enum BookFilterOption: String, CaseIterable, Identifiable {
    case all = "all"
    case hot = "hot"
    case unread = "unread"
    case inProgress = "in_progress"
    case read = "read"
    case favorites = "favorites"
    case rated = "rated"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "全部"
        case .hot: return "热门"
        case .unread: return "未读"
        case .inProgress: return "在读"
        case .read: return "已读"
        case .favorites: return "收藏"
        case .rated: return "高分"
        }
    }

    var queryValue: String? {
        self == .all ? nil : rawValue
    }
}

enum BrowseCategoryKind: String, CaseIterable, Identifiable {
    case authors
    case series
    case tags
    case publishers
    case languages
    case formats
    case ratings
    case shelves
    case magicShelves

    var id: String { rawValue }

    var title: String {
        switch self {
        case .authors: return "作者"
        case .series: return "系列"
        case .tags: return "标签分类"
        case .publishers: return "出版社"
        case .languages: return "语言"
        case .formats: return "文件格式"
        case .ratings: return "星级评分"
        case .shelves: return "个人书架"
        case .magicShelves: return "智能书架"
        }
    }

    var systemImage: String {
        switch self {
        case .authors: return "person.2"
        case .series: return "books.vertical"
        case .tags: return "tag"
        case .publishers: return "building.2"
        case .languages: return "character.book.closed"
        case .formats: return "doc.richtext"
        case .ratings: return "star.leadinghalf.filled"
        case .shelves: return "tray.full"
        case .magicShelves: return "sparkles.rectangle.stack"
        }
    }

    var apiPath: String {
        switch self {
        case .authors: return "/api/v1/authors"
        case .series: return "/api/v1/series"
        case .tags: return "/api/v1/tags"
        case .publishers: return "/api/v1/publishers"
        case .languages: return "/api/v1/languages"
        case .formats: return "/api/v1/formats"
        case .ratings: return "/api/v1/ratings"
        case .shelves: return "/api/v1/shelves"
        case .magicShelves: return "/api/v1/magicshelves"
        }
    }

    var supportsServerPaging: Bool {
        switch self {
        case .authors, .series, .publishers: return true
        default: return false
        }
    }
}

// MARK: - Recommendations

struct RecommendedBook: Identifiable, Hashable {
    var id: Int { book.id }
    let book: BookSummary
    let score: Double
    let reason: String
}

// MARK: - Book Query Context

struct BookCollectionQuery: Hashable, Identifiable {
    var id: String {
        var parts: [String] = [title]
        parts.append(filter ?? "")
        parts.append(authorId.map { String($0) } ?? "")
        parts.append(seriesId.map { String($0) } ?? "")
        parts.append(tagId.map { String($0) } ?? "")
        parts.append(publisherId.map { String($0) } ?? "")
        parts.append(languageCode ?? "")
        parts.append(ratingId.map { String($0) } ?? "")
        parts.append(format ?? "")
        parts.append(shelfId.map { String($0) } ?? "")
        parts.append(magicShelfId.map { String($0) } ?? "")
        return parts.joined(separator: "|")
    }

    var title: String
    var subtitle: String? = nil
    var defaultSort: BookSortOption = .newest
    var filter: String? = nil
    var authorId: Int? = nil
    var seriesId: Int? = nil
    var tagId: Int? = nil
    var publisherId: Int? = nil
    var languageCode: String? = nil
    var ratingId: Int? = nil
    var format: String? = nil
    var shelfId: Int? = nil
    var magicShelfId: Int? = nil
}

// MARK: - Reading Status

enum ReadStatusOption: String, CaseIterable, Identifiable, Codable {
    case unread = "unread"
    case inProgress = "in_progress"
    case finished = "finished"
    case onHold = "on_hold"
    case didNotFinish = "did_not_finish"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .unread: return "未读"
        case .inProgress: return "在读"
        case .finished: return "已读"
        case .onHold: return "搁置"
        case .didNotFinish: return "弃读"
        }
    }

    var systemImage: String {
        switch self {
        case .unread: return "book.closed"
        case .inProgress: return "book.pages"
        case .finished: return "checkmark.circle.fill"
        case .onHold: return "pause.circle"
        case .didNotFinish: return "xmark.circle"
        }
    }

    static var primaryOptions: [ReadStatusOption] {
        [.unread, .inProgress, .finished]
    }

    static func resolve(readStatus: String?, read: Bool, inProgress: Bool) -> ReadStatusOption {
        if let raw = readStatus, let parsed = ReadStatusOption(rawValue: raw) {
            return parsed
        }
        if read { return .finished }
        if inProgress { return .inProgress }
        return .unread
    }
}

// MARK: - Unified Navigation Route

enum AppRoute: Hashable {
    case bookDetail(Int)
    case collection(BookCollectionQuery)
    case category(BrowseCategoryKind)
}

// MARK: - Multilingual Index Section Classifier (Pinyin / Latin / Kana / Hangul)

enum IndexSectionClassifier {
    private static let hangulInitials: [String] = [
        "ㄱ", "ㄲ", "ㄴ", "ㄷ", "ㄸ", "ㄹ", "ㅁ", "ㅂ", "ㅃ",
        "ㅅ", "ㅆ", "ㅇ", "ㅈ", "ㅉ", "ㅊ", "ㅋ", "ㅌ", "ㅍ", "ㅎ"
    ]

    private static let hangulCanonical: [String: String] = [
        "ㄲ": "ㄱ", "ㄸ": "ㄷ", "ㅃ": "ㅂ", "ㅆ": "ㅅ", "ㅉ": "ㅈ"
    ]

    private static let kanaOrder = ["あ", "か", "さ", "た", "な", "は", "ま", "や", "ら", "わ"]
    private static let hangulOrder = ["ㄱ", "ㄴ", "ㄷ", "ㄹ", "ㅁ", "ㅂ", "ㅅ", "ㅇ", "ㅈ", "ㅊ", "ㅋ", "ㅌ", "ㅍ", "ㅎ"]

    static func sectionKey(for name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "#" }

        // Find the first meaningful alphanumeric / CJK / Kana / Hangul scalar
        guard let scalar = trimmed.unicodeScalars.first(where: { isIndexableScalar($0) }) else {
            return "#"
        }
        let v = scalar.value

        // 1. ASCII / Latin letters
        if (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) {
            return String(scalar).uppercased()
        }
        if (0x00C0...0x024F).contains(v) {
            let folded = String(scalar).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).uppercased()
            if let ch = folded.first, ch >= "A" && ch <= "Z" {
                return String(ch)
            }
        }

        // 2. Japanese Hiragana & Katakana (map Katakana -> Hiragana row)
        if (0x3041...0x3096).contains(v) || (0x30A1...0x30F6).contains(v) {
            let hira = (0x30A1...0x30F6).contains(v) ? (v - 0x60) : v
            return kanaRow(forHiragana: hira)
        }

        // 3. Korean Hangul Syllables (AC00..D7A3) & Compatibility Jamo (3131..314E)
        if (0xAC00...0xD7A3).contains(v) {
            let idx = Int((v - 0xAC00) / 588)
            if idx >= 0 && idx < hangulInitials.count {
                let raw = hangulInitials[idx]
                return hangulCanonical[raw] ?? raw
            }
        }
        if (0x3131...0x314E).contains(v) {
            let ch = String(scalar)
            return hangulCanonical[ch] ?? ch
        }

        // 4. Chinese Hanzi -> Pinyin initial letter A-Z via Foundation CFStringTransform
        if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0xF900...0xFAFF).contains(v) {
            let mutable = NSMutableString(string: String(scalar)) as CFMutableString
            if CFStringTransform(mutable, nil, kCFStringTransformToLatin, false) {
                CFStringTransform(mutable, nil, kCFStringTransformStripCombiningMarks, false)
                let latin = (mutable as String).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if let first = latin.first, first >= "A" && first <= "Z" {
                    return String(first)
                }
            }
        }

        return "#"
    }

    static func sortOrderRank(for key: String) -> Int {
        if key.count == 1, let ascii = key.utf8.first, ascii >= 65 && ascii <= 90 {
            return Int(ascii - 65) // 0...25 (A-Z)
        }
        if let kIdx = kanaOrder.firstIndex(of: key) {
            return 100 + kIdx
        }
        if let hIdx = hangulOrder.firstIndex(of: key) {
            return 200 + hIdx
        }
        return 999 // #
    }

    private static func isIndexableScalar(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        if (0x30...0x39).contains(v) { return true }
        if (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) || (0x00C0...0x024F).contains(v) { return true }
        if (0x3041...0x3096).contains(v) || (0x30A1...0x30F6).contains(v) { return true }
        if (0xAC00...0xD7A3).contains(v) || (0x3131...0x314E).contains(v) { return true }
        if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0xF900...0xFAFF).contains(v) { return true }
        return false
    }

    private static func kanaRow(forHiragana v: UInt32) -> String {
        switch v {
        case 0x3041...0x304A: return "あ"
        case 0x304B...0x3054: return "か"
        case 0x3055...0x305E: return "さ"
        case 0x305F...0x3069: return "た"
        case 0x306A...0x306E: return "な"
        case 0x306F...0x307D: return "は"
        case 0x307E...0x3082: return "ま"
        case 0x3083...0x3088: return "や"
        case 0x3089...0x308D: return "ら"
        default: return "わ"
        }
    }
}

// MARK: - Upload, Format Management & Editable Metadata Models

struct UploadFileError: Decodable, Identifiable {
    var id: String { "\(filename):\(error)" }
    let filename: String
    let error: String
}

struct UploadBooksResponse: Decodable {
    let queued: [String]
    let errors: [UploadFileError]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        queued = try c.decodeIfPresent([String].self, forKey: .queued) ?? []
        errors = try c.decodeIfPresent([UploadFileError].self, forKey: .errors) ?? []
    }

    enum CodingKeys: String, CodingKey {
        case queued, errors
    }
}

struct AddFormatResponse: Decodable {
    let queued: String
}

struct CoverUpdateResponse: Decodable {
    let ok: Bool?
    let coverUrl: String?

    enum CodingKeys: String, CodingKey {
        case ok
        case coverUrl = "cover_url"
    }
}

struct TypeaheadResponse: Decodable {
    let field: String?
    let suggestions: [String]
}

struct EditableIdentifier: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var type: String
    var val: String

    enum CodingKeys: String, CodingKey {
        case type, val
    }

    init(id: UUID = UUID(), type: String, val: String) {
        self.id = id
        self.type = type
        self.val = val
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = UUID()
        self.type = try c.decodeIfPresent(String.self, forKey: .type) ?? ""
        self.val = try c.decodeIfPresent(String.self, forKey: .val) ?? ""
    }
}

struct EditableMetadata: Decodable {
    let id: Int
    let title: String
    let authors: String
    let series: String
    let seriesIndex: Double?
    let tags: String
    let publishers: String
    let languages: String
    let comments: String
    let rating: Double
    let pubdate: String
    let identifiers: [EditableIdentifier]
    let errors: [String: String]?

    enum CodingKeys: String, CodingKey {
        case id, title, authors, series, tags, publishers, languages, comments, rating, pubdate, identifiers, errors
        case seriesIndex = "series_index"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(Int.self, forKey: .id) ?? 0
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        authors = try c.decodeIfPresent(String.self, forKey: .authors) ?? ""
        series = try c.decodeIfPresent(String.self, forKey: .series) ?? ""
        seriesIndex = try c.decodeIfPresent(Double.self, forKey: .seriesIndex)
        tags = try c.decodeIfPresent(String.self, forKey: .tags) ?? ""
        publishers = try c.decodeIfPresent(String.self, forKey: .publishers) ?? ""
        languages = try c.decodeIfPresent(String.self, forKey: .languages) ?? ""
        comments = try c.decodeIfPresent(String.self, forKey: .comments) ?? ""
        rating = try c.decodeIfPresent(Double.self, forKey: .rating) ?? 0
        pubdate = try c.decodeIfPresent(String.self, forKey: .pubdate) ?? ""
        identifiers = try c.decodeIfPresent([EditableIdentifier].self, forKey: .identifiers) ?? []
        errors = try c.decodeIfPresent([String: String].self, forKey: .errors)
    }
}

struct MetadataUpdatePayload: Encodable {
    var title: String
    var authors: String
    var series: String
    var seriesIndex: String
    var tags: String
    var publishers: String
    var languages: String
    var comments: String
    var rating: Double
    var pubdate: String
    var identifiers: [EditableIdentifier]

    enum CodingKeys: String, CodingKey {
        case title, authors, series, tags, publishers, languages, comments, rating, pubdate, identifiers
        case seriesIndex = "series_index"
    }
}

struct IncomingBookFile: Identifiable, Equatable {
    let id: UUID
    let url: URL
    let fileName: String
    let fileExtension: String
    let fileSize: Int64

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    var formatBadge: String {
        fileExtension.isEmpty ? "FILE" : fileExtension.uppercased()
    }
}

enum EbookUTTypes {
    static var allowedImportTypes: [UTType] {
        var types: [UTType] = [.epub, .pdf, .plainText, .rtf]
        let extraExtensions = ["mobi", "azw", "azw3", "fb2", "cbz", "cbr", "docx", "djvu", "kfx", "kepub", "txt"]
        for ext in extraExtensions {
            if let ut = UTType(filenameExtension: ext) {
                types.append(ut)
            }
        }
        // Fallback .data / .item ensures iOS Files & iCloud Drive never gray out custom ebook extensions
        types.append(.data)
        types.append(.item)
        return types
    }
}

// MARK: - HTML Description Cleaner

enum HTMLTextCleaner {
    static func plainText(from html: String) -> String {
        var text = html
        let blockReplacements: [(String, String)] = [
            ("(?i)<br\\s*/?>", "\n"),
            ("(?i)</p>", "\n\n"),
            ("(?i)</div>", "\n"),
            ("(?i)</li>", "\n"),
            ("(?i)<li[^>]*>", "• "),
            ("<[^>]+>", "")
        ]
        for (pattern, replacement) in blockReplacements {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: replacement)
            }
        }
        let entities: [String: String] = [
            "&nbsp;": " ",
            "&amp;": "&",
            "&lt;": "<",
            "&gt;": ">",
            "&quot;": "\"",
            "&#39;": "'",
            "&apos;": "'",
            "&mdash;": "—",
            "&ndash;": "–",
            "&hellip;": "…"
        ]
        for (entity, value) in entities {
            text = text.replacingOccurrences(of: entity, with: value)
        }
        // Collapse excessive blank lines
        if let regex = try? NSRegularExpression(pattern: "\\n{3,}") {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "\n\n")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
