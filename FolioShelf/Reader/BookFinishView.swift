import SwiftUI

/// End-of-book celebration view shown when flipping past the very last page.
/// Displays comprehensive reading analytics for the finished book AND whole-library
/// personalized recommendations (heavily weighted toward the finished book, enriched
/// with the reader's lifetime taste profile, while demoting already-read & in-progress books).
struct BookFinishView: View {
    let record: DownloadRecord
    let onReturnToBook: () -> Void
    let onCloseReader: () -> Void
    var onOpenRecommendedBook: ((Int) -> Void)? = nil

    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var analyticsStore: ReadingAnalyticsStore
    @EnvironmentObject private var downloadStore: DownloadHistoryStore
    @Environment(\.colorScheme) private var colorScheme

    @State private var detail: BookDetail?
    @State private var recommendations: [RecommendedBook] = []
    @State private var isLoadingRecs: Bool = true
    @State private var selectedRecBookId: Int?

    private var stats: BookReadingStats? {
        analyticsStore.stats(for: record.bookId)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    celebrationHero
                    readingStatsCard
                    recommendationsSection
                    bottomActions
                }
                .padding(.top, 18)
                .padding(.bottom, 44)
            }
            .scrollIndicators(.hidden)
            .background(FolioTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("返回最后一页") {
                        onReturnToBook()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成阅读") {
                        onCloseReader()
                    }
                    .fontWeight(.semibold)
                }
            }
            .navigationDestination(item: $selectedRecBookId) { bookId in
                BookDetailView(bookId: bookId)
            }
            .folioRouteDestinations()
            .task {
                await loadRecommendations()
            }
        }
    }

    // MARK: - Celebration Hero

    private var celebrationHero: some View {
        VStack(spacing: 14) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(.green)
                Text("阅毕 · 已锁定为「已读」")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.green)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.green.opacity(0.14)))

            BookCoverView(
                coverPath: detail?.coverUrl,
                title: record.title,
                author: record.authors,
                cornerRadius: 14,
                alignment: .center,
                localFallbackImage: downloadStore.localCoverImage(for: record)
            )
            .frame(width: 136, height: 204)

            VStack(spacing: 5) {
                Text(record.title)
                    .font(.system(.title3, design: .serif, weight: .bold))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                Text(record.authors)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Reading Analytics Report Card

    private var readingStatsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("本书阅读报告", systemImage: "chart.bar.doc.horizontal")
                .font(.system(.headline, design: .serif, weight: .bold))

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                metricBox(
                    icon: "clock.fill",
                    tint: .blue,
                    title: "累计阅读时长",
                    value: stats?.formattedTotalDuration ?? "刚刚完成"
                )
                metricBox(
                    icon: "book.pages.fill",
                    tint: FolioTheme.accent,
                    title: "阅读次数 / 天数",
                    value: "\(max(1, stats?.sessionCount ?? 1)) 次 · \(max(1, stats?.readingDaysCount ?? 1)) 天"
                )
                metricBox(
                    icon: "flame.fill",
                    tint: .orange,
                    title: "平均单次阅读",
                    value: stats?.formattedAverageSession ?? "—"
                )
                metricBox(
                    icon: "bookmark.fill",
                    tint: .purple,
                    title: "书签与划线",
                    value: "\(stats?.bookmarks.count ?? 0) 书签 · \(stats?.highlights.count ?? 0) 划线"
                )
            }

            if let period = stats?.preferredReadingPeriod {
                HStack(spacing: 6) {
                    Image(systemName: "moon.stars.fill")
                        .font(.caption)
                        .foregroundStyle(.indigo)
                    Text("你最常在「\(period)」阅读这本书 · 即使从书架移除，本报告也会永久保留在书库中")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 2)
            }
        }
        .liquidGlassCard(cornerRadius: 24, padding: 18)
        .padding(.horizontal, 20)
    }

    private func metricBox(icon: String, tint: Color, title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.caption2)
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.secondary.opacity(0.08))
        )
    }

    // MARK: - Whole-Library Post-Read Recommendations

    private var recommendationsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Label("接下来你可能想读", systemImage: "sparkles")
                    .font(.system(.title3, design: .serif, weight: .bold))
                Text("以本书为核心权重，结合你的整体阅读偏好推荐（已自动降低已读/在读书籍权重）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)

            if isLoadingRecs {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在结合你的全库阅读画像精选下一本书…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 36)
            } else if recommendations.isEmpty {
                Text(appState.isAuthenticated ? "暂无更多可推荐书籍" : "当前离线，联网后即可获取全库智能推荐")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(recommendations) { rec in
                            Button {
                                FolioHaptics.light()
                                selectedRecBookId = rec.book.id
                            } label: {
                                CompactBookCard(
                                    book: rec.book,
                                    badgeText: rec.reason,
                                    badgeTint: rec.reason.hasPrefix("系列下一卷") ? .green : .purple,
                                    coverWidth: 118
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 4)
                }
            }
        }
    }

    private var bottomActions: some View {
        VStack(spacing: 10) {
            Button {
                FolioHaptics.medium()
                onCloseReader()
            } label: {
                Text("返回书架")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .liquidGlassCapsule(isSelected: true)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
    }

    private func loadRecommendations() async {
        isLoadingRecs = true
        defer { isLoadingRecs = false }
        guard appState.isAuthenticated else { return }
        do {
            let fetched = try await appState.api.fetchBookDetail(id: record.bookId)
            detail = fetched
            let taste = analyticsStore.buildGlobalTasteProfile()
            recommendations = await appState.recommendationEngine.loadPostReadRecommendations(
                for: fetched,
                tasteProfile: taste
            )
        } catch {
            recommendations = []
        }
    }
}
