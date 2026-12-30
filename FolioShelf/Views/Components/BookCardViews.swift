import SwiftUI

// MARK: - Editorial Hero Card for Discover Carousel

struct HeroDiscoverCard: View {
    let book: BookSummary
    @EnvironmentObject private var appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    private var visibleFormats: [String] {
        Array(book.formats.prefix(2))
    }

    private var extraFormatsCount: Int {
        max(0, book.formats.count - 2)
    }

    var body: some View {
        let status = appState.effectiveReadStatus(for: book)
        HStack(spacing: 14) {
            BookCoverView(
                coverPath: book.highResCoverUrl ?? book.coverUrl,
                title: book.title,
                author: book.authorsDisplay,
                cornerRadius: 12,
                alignment: .center
            )
            .frame(width: 108, height: 162)

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    if let series = book.series, !series.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "books.vertical")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(series)
                                .lineLimit(1)
                            if let idx = book.seriesIndexFormatted {
                                Text(idx)
                                    .fontWeight(.bold)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(FolioTheme.accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(Capsule().fill(FolioTheme.accent.opacity(0.13)))
                    } else {
                        Text("精选推荐")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(FolioTheme.accent)
                    }

                    ReadStatusBadge(status: status)
                }

                Text(book.title)
                    .font(.system(.headline, design: .serif, weight: .bold))
                    .foregroundStyle(.primary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)

                Text(book.authorsDisplay)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                HStack(spacing: 6) {
                    ForEach(visibleFormats, id: \.self) { fmt in
                        FormatBadgePill(text: fmt.uppercased())
                    }
                    if extraFormatsCount > 0 {
                        FormatBadgePill(text: "+\(extraFormatsCount)")
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right.circle.fill")
                        .font(.title3)
                        .foregroundStyle(FolioTheme.accent.opacity(0.85))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(15)
        .frame(height: 194)
        .liquidGlassCard(cornerRadius: 24, padding: 0)
        .bookCopyContextMenu(book)
    }
}

// MARK: - Vertical Book Cover Card (Shelves & 3-Column Grid)

struct CompactBookCard: View {
    let book: BookSummary
    var badgeText: String? = nil
    var badgeTint: Color = FolioTheme.accent
    var coverWidth: CGFloat? = nil

    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var analyticsStore: ReadingAnalyticsStore

    var body: some View {
        let status = appState.effectiveReadStatus(for: book)
        let stats = analyticsStore.stats(for: book.id)
        let progress = stats?.currentProgress ?? 0
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .topTrailing) {
                BookCoverView(
                    coverPath: book.coverUrl,
                    title: book.title,
                    author: book.authorsDisplay,
                    cornerRadius: 10,
                    alignment: .bottom
                )

                if status != .unread {
                    let color = FolioTheme.statusColor(for: status)
                    Image(systemName: status.systemImage)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(4.5)
                        .background(Circle().fill(color.opacity(0.92)))
                        .padding(5)
                }

                if progress > 0.01 && progress < 0.995 {
                    VStack {
                        Spacer()
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Color.black.opacity(0.35))
                                Capsule()
                                    .fill(FolioTheme.accent)
                                    .frame(width: max(4, geo.size.width * CGFloat(progress)))
                            }
                        }
                        .frame(height: 3.5)
                        .padding(.horizontal, 6)
                        .padding(.bottom, 5)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 2.5) {
                if let badgeText, !badgeText.isEmpty {
                    Text(badgeText)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(badgeTint)
                        .lineLimit(1)
                } else if let st = stats, st.hasAnyReadingActivity {
                    Text(st.currentStatus == .finished ? "已读 · \(st.formattedTotalDuration)" : "已读 \(st.progressPercentage)%")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(st.currentStatus == .finished ? .green : FolioTheme.accent)
                        .lineLimit(1)
                }

                Text(book.title)
                    .font(.system(.caption, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                Text(book.authorsDisplay)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: coverWidth, alignment: .topLeading)
        .frame(maxWidth: coverWidth == nil ? .infinity : nil, alignment: .topLeading)
        .bookCopyContextMenu(book)
    }
}

// MARK: - Clean Horizontal Row (List View Mode)

struct BookListRow: View {
    let book: BookSummary
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var analyticsStore: ReadingAnalyticsStore

    var body: some View {
        let status = appState.effectiveReadStatus(for: book)
        let stats = analyticsStore.stats(for: book.id)
        HStack(spacing: 14) {
            BookCoverView(
                coverPath: book.coverUrl,
                title: book.title,
                author: book.authorsDisplay,
                cornerRadius: 8,
                alignment: .center
            )
            .frame(width: 56, height: 84)

            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .top, spacing: 6) {
                    Text(book.title)
                        .font(.system(.subheadline, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 4)
                    ReadStatusBadge(status: status)
                }

                Text(book.authorsDisplay)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    if let series = book.series, !series.isEmpty {
                        Text(series + (book.seriesIndexFormatted.map { " \($0)" } ?? ""))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(FolioTheme.accent)
                            .lineLimit(1)
                    }

                    ForEach(book.formats.prefix(2), id: \.self) { fmt in
                        FormatBadgePill(text: fmt.uppercased())
                    }
                    if book.formats.count > 2 {
                        FormatBadgePill(text: "+\(book.formats.count - 2)")
                    }
                }

                if let st = stats, st.hasAnyReadingActivity {
                    HStack(spacing: 6) {
                        ProgressView(value: st.currentProgress)
                            .tint(st.currentStatus == .finished ? .green : FolioTheme.accent)
                            .frame(maxWidth: 90)
                        Text("\(st.progressPercentage)% · \(st.formattedTotalDuration)")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(12)
        .liquidGlassCard(cornerRadius: 18, padding: 0)
        .bookCopyContextMenu(book)
    }
}

// MARK: - Section Header (Apple Books Editorial Style)

struct ShelfSectionHeader: View {
    let title: String
    var subtitle: String? = nil
    var trailingLabel: String? = nil
    var trailingIcon: String? = nil
    var onTrailingTap: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(.title3, design: .serif, weight: .bold))
                    .foregroundStyle(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if let trailingLabel, let onTrailingTap {
                Button(action: onTrailingTap) {
                    HStack(spacing: 4) {
                        if let trailingIcon {
                            Image(systemName: trailingIcon)
                                .font(.caption.weight(.semibold))
                        }
                        Text(trailingLabel)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(FolioTheme.accent)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .liquidGlassCapsule()
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 20)
    }
}
