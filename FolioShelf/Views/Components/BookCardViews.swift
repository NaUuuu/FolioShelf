import SwiftUI

// MARK: - Editorial Hero Card for Discover Carousel

struct HeroDiscoverCard: View {
    let book: BookSummary
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 16) {
            BookCoverView(
                coverPath: book.highResCoverUrl ?? book.coverUrl,
                title: book.title,
                author: book.authorsDisplay,
                cornerRadius: 14
            )
            .frame(width: 112)

            VStack(alignment: .leading, spacing: 8) {
                if let series = book.series, !series.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "books.vertical")
                            .font(.system(size: 10, weight: .semibold))
                        Text(series)
                            .lineLimit(1)
                        if let idx = book.seriesIndexFormatted {
                            Text(idx)
                                .fontWeight(.bold)
                        }
                    }
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(FolioTheme.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(FolioTheme.accent.opacity(0.14)))
                } else {
                    Text("精选推荐")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(FolioTheme.accent)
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
                    ForEach(book.formats.prefix(3), id: \.self) { fmt in
                        Text(fmt.uppercased())
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                Capsule().fill(colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.06))
                            )
                    }
                    Spacer()
                    Image(systemName: "chevron.right.circle.fill")
                        .font(.title3)
                        .foregroundStyle(FolioTheme.accent.opacity(0.85))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .frame(height: 196)
        .background {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .fill(FolioTheme.cardTint(for: colorScheme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .strokeBorder(FolioTheme.borderGradient(for: colorScheme), lineWidth: 1.0)
                )
                .shadow(
                    color: colorScheme == .dark ? Color.black.opacity(0.4) : Color.black.opacity(0.08),
                    radius: 18, x: 0, y: 10
                )
        }
    }
}

// MARK: - Vertical Book Cover Card (Shelves & 3-Column Grid)

struct CompactBookCard: View {
    let book: BookSummary
    var badgeText: String? = nil
    var badgeTint: Color = FolioTheme.accent
    var coverWidth: CGFloat? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .topTrailing) {
                BookCoverView(
                    coverPath: book.coverUrl,
                    title: book.title,
                    author: book.authorsDisplay,
                    cornerRadius: 11
                )

                if let fmt = book.formats.first {
                    Text(fmt.uppercased())
                        .font(.system(size: 8.5, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(
                            Capsule().fill(Color.black.opacity(0.62))
                        )
                        .padding(6)
                }
            }

            VStack(alignment: .leading, spacing: 2.5) {
                if let badgeText, !badgeText.isEmpty {
                    Text(badgeText)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(badgeTint)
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
        }
        .frame(width: coverWidth, alignment: .topLeading)
        .frame(maxWidth: coverWidth == nil ? .infinity : nil, alignment: .topLeading)
    }
}

// MARK: - Clean Horizontal Row (List View Mode)

struct BookListRow: View {
    let book: BookSummary
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 14) {
            BookCoverView(
                coverPath: book.coverUrl,
                title: book.title,
                author: book.authorsDisplay,
                cornerRadius: 9
            )
            .frame(width: 56)

            VStack(alignment: .leading, spacing: 5) {
                Text(book.title)
                    .font(.system(.subheadline, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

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

                    ForEach(book.formats.prefix(3), id: \.self) { fmt in
                        Text(fmt.uppercased())
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule().fill(colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.06))
                            )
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
