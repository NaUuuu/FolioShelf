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
        remoteLastModified: String? = nil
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
