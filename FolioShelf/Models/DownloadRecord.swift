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
