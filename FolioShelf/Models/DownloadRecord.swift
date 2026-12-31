import Foundation

enum DownloadActionKind: String, Codable {
    case downloaded
    case shared
    case read

    var label: String {
        switch self {
        case .downloaded: return "已下载"
        case .shared: return "已分享"
        case .read: return "阅读中"
        }
    }

    var systemImage: String {
        switch self {
        case .downloaded: return "arrow.down.circle.fill"
        case .shared: return "square.and.arrow.up.circle.fill"
        case .read: return "book.fill"
        }
    }
}

struct DownloadRecord: Codable, Identifiable, Equatable {
    let id: UUID
    let bookId: Int
    let title: String
    let authors: String
    let format: String
    let fileName: String
    let fileSize: Int64
    let coverFileName: String?
    let savedAt: Date
    let actionKind: DownloadActionKind
    let seriesName: String?
    let seriesIndex: Double?
    let remoteFileSignature: String?
    let remoteLastModified: String?
    let isLocked: Bool

    enum CodingKeys: String, CodingKey {
        case id, bookId, title, authors, format, fileName, fileSize, coverFileName
        case savedAt, actionKind, seriesName, seriesIndex
        case remoteFileSignature, remoteLastModified, isLocked
    }

    init(
        id: UUID,
        bookId: Int,
        title: String,
        authors: String,
        format: String,
        fileName: String,
        fileSize: Int64,
        coverFileName: String?,
        savedAt: Date,
        actionKind: DownloadActionKind,
        seriesName: String?,
        seriesIndex: Double?,
        remoteFileSignature: String? = nil,
        remoteLastModified: String? = nil,
        isLocked: Bool = false
    ) {
        self.id = id
        self.bookId = bookId
        self.title = title
        self.authors = authors
        self.format = format
        self.fileName = fileName
        self.fileSize = fileSize
        self.coverFileName = coverFileName
        self.savedAt = savedAt
        self.actionKind = actionKind
        self.seriesName = seriesName
        self.seriesIndex = seriesIndex
        self.remoteFileSignature = remoteFileSignature
        self.remoteLastModified = remoteLastModified
        self.isLocked = isLocked
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        bookId = try c.decode(Int.self, forKey: .bookId)
        title = try c.decode(String.self, forKey: .title)
        authors = try c.decode(String.self, forKey: .authors)
        format = try c.decode(String.self, forKey: .format)
        fileName = try c.decode(String.self, forKey: .fileName)
        fileSize = try c.decode(Int64.self, forKey: .fileSize)
        coverFileName = try c.decodeIfPresent(String.self, forKey: .coverFileName)
        savedAt = try c.decode(Date.self, forKey: .savedAt)
        actionKind = try c.decode(DownloadActionKind.self, forKey: .actionKind)
        seriesName = try c.decodeIfPresent(String.self, forKey: .seriesName)
        seriesIndex = try c.decodeIfPresent(Double.self, forKey: .seriesIndex)
        remoteFileSignature = try c.decodeIfPresent(String.self, forKey: .remoteFileSignature)
        remoteLastModified = try c.decodeIfPresent(String.self, forKey: .remoteLastModified)
        isLocked = try c.decodeIfPresent(Bool.self, forKey: .isLocked) ?? false
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    var formattedDate: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.unitsStyle = .short
        return formatter.localizedString(for: savedAt, relativeTo: Date())
    }
}
