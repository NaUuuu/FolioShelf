import SwiftUI

struct BookDetailView: View {
    let bookId: Int

    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var downloadStore: DownloadHistoryStore
    @EnvironmentObject private var analyticsStore: ReadingAnalyticsStore
    @Environment(\.colorScheme) private var colorScheme

    @State private var detail: BookDetail?
    @State private var coverImage: UIImage?
    @State private var coverData: Data?
    @State private var isLoading: Bool = true
    @State private var errorMessage: String?

    @State private var currentReadStatus: ReadStatusOption = .unread
    @State private var isUpdatingReadStatus: Bool = false
    @State private var isDescriptionExpanded: Bool = false

    // Recommendations
    @State private var sameSeriesBooks: [BookSummary] = []
    @State private var sameAuthorBooks: [BookSummary] = []
    @State private var algoRecommendations: [RecommendedBook] = []
    @State private var isLoadingRecs: Bool = false

    // Download & Share state
    @State private var activeDownloadFormat: String?
    @State private var downloadProgress: Double = 0
    @State private var toastMessage: String?
    @State private var shareItemURL: URL?
    @State private var showShareSheet: Bool = false

    // Edit Metadata & Add/Replace Format sheets
    @State private var showMetadataEditor: Bool = false
    @State private var showAddFormatSheet: Bool = false

    var body: some View {
        ZStack(alignment: .top) {
            FolioTheme.canvasBackground(for: colorScheme)
                .ignoresSafeArea()

            // Full-bleed ambient blurred cover backdrop covering ALL the way behind the notch & status bar
            if let coverImage {
                GeometryReader { geo in
                    Image(uiImage: coverImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: 470)
                        .blur(radius: 48)
                        .saturation(1.18)
                        .opacity(colorScheme == .dark ? 0.42 : 0.32)
                        .clipped()
                        .mask(
                            LinearGradient(
                                stops: [
                                    .init(color: .black, location: 0.0),
                                    .init(color: .black.opacity(0.92), location: 0.55),
                                    .init(color: .clear, location: 1.0)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                }
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)
            }

            if isLoading && detail == nil {
                VStack(spacing: 14) {
                    Spacer()
                    ProgressView()
                        .controlSize(.large)
                    Text("正在加载书籍详情…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            } else if let errorMessage, detail == nil {
                VStack(spacing: 14) {
                    Spacer()
                    VStack(spacing: 14) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.largeTitle)
                            .foregroundStyle(.orange)
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("重试") {
                            Task { await loadDetail(forceRefresh: true) }
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .liquidGlassCapsule(isSelected: true)
                    }
                    .liquidGlassCard(cornerRadius: 24, padding: 24)
                    .padding(.horizontal, 24)
                    Spacer()
                }
            } else if let book = detail {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        heroContent(for: book)
                        actionButtonsSection(for: book)
                        readingStatusSection(for: book)

                        if let stats = analyticsStore.stats(for: book.id), stats.hasAnyReadingActivity {
                            readingTelemetryCard(stats: stats)
                        }

                        if !book.plainDescription.isEmpty {
                            synopsisSection(text: book.plainDescription)
                        }

                        if !book.tags.isEmpty {
                            tagsSection(tags: book.tags)
                        }

                        metadataCard(for: book)

                        recommendationsSections(for: book)
                    }
                    .padding(.top, 10)
                    .padding(.bottom, 120)
                }
                .scrollIndicators(.hidden)
            }

            if let toastMessage {
                VStack {
                    Spacer()
                    Text(toastMessage)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(Color.black.opacity(0.82)))
                        .padding(.bottom, 96)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            if detail != nil && appState.canWriteToServer {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        FolioHaptics.light()
                        showAddFormatSheet = true
                    } label: {
                        Image(systemName: "doc.badge.plus")
                            .font(.subheadline.weight(.semibold))
                    }
                    .accessibilityLabel("添加或替换格式")

                    Button {
                        FolioHaptics.light()
                        showMetadataEditor = true
                    } label: {
                        Image(systemName: "square.and.pencil")
                            .font(.subheadline.weight(.semibold))
                    }
                    .accessibilityLabel("编辑元数据")
                }
            }
        }
        .sheet(isPresented: $showShareSheet) {
            if let url = shareItemURL {
                ShareSheet(activityItems: [url])
                    .presentationDetents([.medium, .large])
            }
        }
        .sheet(isPresented: $showMetadataEditor) {
            BookMetadataEditorView(bookId: bookId) {
                Task { await loadDetail(forceRefresh: true) }
            }
            .environmentObject(appState)
        }
        .sheet(isPresented: $showAddFormatSheet) {
            if let detail {
                ImportBookSheet(preselectedBook: detail) {
                    Task { await loadDetail(forceRefresh: true) }
                }
                .environmentObject(appState)
            }
        }
        .onChange(of: appState.bookMutationVersion) { _, _ in
            Task { await loadDetail(forceRefresh: true) }
        }
        .onChange(of: analyticsStore.statsByBookId[bookId]?.currentStatus) { _, updated in
            if let updated {
                currentReadStatus = updated
            }
        }
        .task(id: bookId) {
            await loadDetail(forceRefresh: false)
        }
    }

    // MARK: - Hero Cover & Title

    private func heroContent(for book: BookDetail) -> some View {
        VStack(spacing: 16) {
            BookCoverView(
                coverPath: book.coverUrl,
                title: book.title,
                author: book.authorsDisplay,
                cornerRadius: 14,
                alignment: .center,
                localFallbackImage: coverImage
            )
            .frame(width: 172, height: 258)

            VStack(spacing: 8) {
                if let series = book.series {
                    NavigationLink(
                        value: AppRoute.collection(
                            BookCollectionQuery(
                                title: series.name,
                                subtitle: "系列全部作品",
                                defaultSort: .seriesAZ,
                                seriesId: series.id
                            )
                        )
                    ) {
                        HStack(spacing: 5) {
                            Image(systemName: "books.vertical.fill")
                                .font(.caption2)
                            Text(series.name)
                                .lineLimit(1)
                            if let idx = book.seriesIndexFormatted {
                                Text("· \(idx)")
                                    .fontWeight(.bold)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .bold))
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(FolioTheme.accent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .liquidGlassCapsule()
                    }
                    .buttonStyle(.plain)
                    .copyableText(
                        series.name,
                        label: "系列名",
                        extraActions: book.seriesIndexFormatted.map { idx in
                            [(title: "复制系列与卷号", value: "\(series.name) \(idx)", toastLabel: "系列与卷号")]
                        } ?? []
                    )
                }

                Text(book.title)
                    .font(.system(.title2, design: .serif, weight: .bold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .copyableText(
                        book.title,
                        label: "书名",
                        extraActions: book.authors.isEmpty ? [] : [
                            (title: "复制「书名 - 作者」", value: "\(book.title) - \(book.authorsDisplay)", toastLabel: "书名与作者")
                        ]
                    )

                // Clickable authors
                FlowLayout(spacing: 8) {
                    ForEach(book.authors) { author in
                        NavigationLink(
                            value: AppRoute.collection(
                                BookCollectionQuery(
                                    title: author.name,
                                    subtitle: "作者全部作品",
                                    defaultSort: .newest,
                                    authorId: author.id
                                )
                            )
                        ) {
                            Text(author.name)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .copyableText(author.name, label: "作者")
                    }
                }
                .padding(.horizontal, 24)

                // Rating + Non-wrapping Format Pills
                FlowLayout(spacing: 6) {
                    if let stars = book.effectiveStars {
                        HStack(spacing: 3) {
                            Image(systemName: "star.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                            Text(String(format: "%.1f", stars))
                                .font(.caption.weight(.bold))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.orange.opacity(0.14)))
                    }

                    ForEach(book.formats) { fmt in
                        FormatBadgePill(
                            text: fmt.format.uppercased() + (fmt.formattedSize.isEmpty ? "" : " · \(fmt.formattedSize)")
                        )
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Read, Download & Share Liquid Glass Actions

    private func preferredReadableFormat(for book: BookDetail) -> BookFormat? {
        let order = ["EPUB", "KEPUB", "TXT", "PDF", "FB2", "CBZ", "HTML", "RTF"]
        for fmt in order {
            if let match = book.formats.first(where: { $0.format.uppercased() == fmt }) {
                return match
            }
        }
        return book.formats.first
    }

    private func actionButtonsSection(for book: BookDetail) -> some View {
        let localReadable = downloadStore.preferredReadableRecord(bookId: book.id)
        let stats = analyticsStore.stats(for: book.id)
        let progressPct = stats?.progressPercentage ?? 0
        let readButtonTitle: String = {
            if currentReadStatus == .finished {
                return localReadable != nil ? "重温本书" : "下载并重温本书"
            }
            if progressPct > 0 {
                return localReadable != nil ? "继续阅读（\(progressPct)%）" : "下载并继续阅读（\(progressPct)%）"
            }
            return localReadable != nil ? "开始阅读" : "下载并阅读"
        }()

        return VStack(spacing: 12) {
            if book.formats.isEmpty {
                Text("此书籍暂无可阅读或下载的电子书文件")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .liquidGlassCard(cornerRadius: 18, padding: 14)
            } else {
                // Primary Apple Books-style Read CTA (auto-downloads onto Bookshelf if needed)
                Button {
                    FolioHaptics.medium()
                    Task { await performReadNow(book: book) }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: progressPct > 0 ? "book.pages.fill" : "book.fill")
                            .font(.body.weight(.semibold))
                        Text(readButtonTitle)
                            .font(.headline.weight(.bold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 15)
                    .liquidGlassCapsule(isSelected: true)
                }
                .buttonStyle(.plain)
                .disabled(activeDownloadFormat != nil)

                HStack(spacing: 12) {
                    if book.formats.count == 1, let single = book.formats.first {
                        Button {
                            FolioHaptics.medium()
                            Task { await performDownload(book: book, format: single, shareAfter: false) }
                        } label: {
                            downloadButtonLabel(for: book, singleFormat: single)
                        }
                        .buttonStyle(.plain)
                        .disabled(activeDownloadFormat != nil)
                    } else {
                        Menu {
                            ForEach(book.formats) { fmt in
                                Button {
                                    FolioHaptics.medium()
                                    Task { await performDownload(book: book, format: fmt, shareAfter: false) }
                                } label: {
                                    let saved = downloadStore.existingRecord(bookId: book.id, format: fmt.format) != nil
                                    Label(
                                        "\(fmt.format.uppercased())\(fmt.formattedSize.isEmpty ? "" : " (\(fmt.formattedSize))")\(saved ? " · 已在书架" : "")",
                                        systemImage: saved ? "checkmark.circle.fill" : "arrow.down.circle"
                                    )
                                }
                            }
                        } label: {
                            downloadButtonLabel(for: book, singleFormat: nil)
                        }
                        .disabled(activeDownloadFormat != nil)
                    }

                    if book.formats.count == 1, let single = book.formats.first {
                        Button {
                            FolioHaptics.medium()
                            Task { await performShare(book: book, format: single) }
                        } label: {
                            shareButtonLabel
                        }
                        .buttonStyle(.plain)
                        .disabled(activeDownloadFormat != nil)
                    } else {
                        Menu {
                            ForEach(book.formats) { fmt in
                                Button {
                                    FolioHaptics.medium()
                                    Task { await performShare(book: book, format: fmt) }
                                } label: {
                                    let saved = downloadStore.existingRecord(bookId: book.id, format: fmt.format) != nil
                                    Label(
                                        "分享 \(fmt.format.uppercased())\(fmt.formattedSize.isEmpty ? "" : " (\(fmt.formattedSize))")\(saved ? " · 本地秒发" : "")",
                                        systemImage: "square.and.arrow.up"
                                    )
                                }
                            }
                        } label: {
                            shareButtonLabel
                        }
                        .disabled(activeDownloadFormat != nil)
                    }
                }

                if let activeFormat = activeDownloadFormat {
                    VStack(spacing: 6) {
                        HStack {
                            Text("正在下载 \(activeFormat.uppercased()) 到书架…")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(Int(downloadProgress * 100))%")
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(FolioTheme.accent)
                        }
                        ProgressView(value: downloadProgress)
                            .tint(FolioTheme.accent)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .liquidGlassCard(cornerRadius: 16, padding: 0)
                    .transition(.opacity)
                }

                let savedFormats = book.formats.compactMap { fmt in
                    downloadStore.existingRecord(bookId: book.id, format: fmt.format)
                }
                if !savedFormats.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                        Text("已在本地书架中保存：\(savedFormats.map(\.format).joined(separator: " / "))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 6)
                }
            }
        }
        .padding(.horizontal, 20)
    }

    // MARK: - Reading Status Selector (Unread / In Progress / Finished + Dynamic Telemetry)

    private func readingStatusSection(for book: BookDetail) -> some View {
        let stats = analyticsStore.stats(for: book.id)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("阅读状态")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if isUpdatingReadStatus {
                    ProgressView().controlSize(.mini)
                } else if currentReadStatus == .onHold || currentReadStatus == .didNotFinish {
                    ReadStatusBadge(status: currentReadStatus)
                } else if stats?.isPermanentlyFinished == true {
                    Label("已读锁定", systemImage: "lock.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.green)
                }
            }

            HStack(spacing: 8) {
                ForEach(ReadStatusOption.primaryOptions) { option in
                    let isSelected = currentReadStatus == option
                    let tint = option == .unread ? FolioTheme.accent : FolioTheme.statusColor(for: option)
                    Button {
                        FolioHaptics.selection()
                        Task { await changeReadStatus(to: option) }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: option.systemImage)
                                .font(.caption.weight(.semibold))
                            Text(option.title)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(isSelected ? .white : .primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .liquidGlassCapsule(isSelected: isSelected, tint: tint)
                    }
                    .buttonStyle(.plain)
                    .disabled(isUpdatingReadStatus)
                }

                Menu {
                    Button {
                        Task { await changeReadStatus(to: .onHold) }
                    } label: {
                        Label("搁置", systemImage: ReadStatusOption.onHold.systemImage)
                    }
                    Button {
                        Task { await changeReadStatus(to: .didNotFinish) }
                    } label: {
                        Label("弃读", systemImage: ReadStatusOption.didNotFinish.systemImage)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 36)
                        .liquidGlassCapsule(
                            isSelected: currentReadStatus == .onHold || currentReadStatus == .didNotFinish,
                            tint: .orange
                        )
                }
                .disabled(isUpdatingReadStatus)
            }

            if let reason = stats?.statusReason, !reason.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles")
                        .font(.caption2)
                        .foregroundStyle(FolioTheme.accent)
                    Text(reason)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 2)
            }
        }
        .liquidGlassCard(cornerRadius: 20, padding: 14)
        .padding(.horizontal, 20)
    }

    // MARK: - Permanent Reading Archive Card (Visible Even After Removal From Local Bookshelf)

    private func readingTelemetryCard(stats: BookReadingStats) -> some View {
        let onShelf = downloadStore.preferredReadableRecord(bookId: stats.bookId) != nil
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("我的阅读档案", systemImage: "chart.bar.doc.horizontal")
                    .font(.system(.headline, design: .serif, weight: .bold))
                Spacer()
                if !onShelf {
                    Text("已移出书架 · 记录保留")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.secondary.opacity(0.12)))
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("阅读进度")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(stats.progressPercentage)%")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(stats.currentStatus == .finished ? .green : FolioTheme.accent)
                }
                ProgressView(value: stats.currentProgress)
                    .tint(stats.currentStatus == .finished ? .green : FolioTheme.accent)
                if !stats.currentChapterTitle.isEmpty {
                    Text("当前章节：\(stats.currentChapterTitle)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            HStack(spacing: 10) {
                telemetryMiniStat(title: "累计时长", value: stats.formattedTotalDuration)
                telemetryMiniStat(title: "阅读次数", value: "\(max(1, stats.sessionCount)) 次 · \(max(1, stats.readingDaysCount)) 天")
                telemetryMiniStat(title: "书签 / 划线", value: "\(stats.bookmarks.count) / \(stats.highlights.count)")
            }

            if let lastRead = stats.lastReadAt {
                let rel = RelativeDateTimeFormatter()
                let _ = { rel.locale = Locale(identifier: "zh_CN"); rel.unitsStyle = .short }()
                HStack(spacing: 6) {
                    Image(systemName: "clock")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("最近阅读：\(rel.localizedString(for: lastRead, relativeTo: Date()))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if let period = stats.preferredReadingPeriod {
                        Text("· 偏好\(period)阅读")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .liquidGlassCard(cornerRadius: 22, padding: 16)
        .padding(.horizontal, 20)
    }

    private func telemetryMiniStat(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.weight(.bold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(9)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.secondary.opacity(0.08))
        )
    }

    private func downloadButtonLabel(for book: BookDetail, singleFormat: BookFormat?) -> some View {
        let alreadySaved = singleFormat.flatMap { downloadStore.existingRecord(bookId: book.id, format: $0.format) } != nil
        return HStack(spacing: 7) {
            Image(systemName: alreadySaved ? "checkmark.circle.fill" : "arrow.down.circle")
                .font(.subheadline.weight(.semibold))
            Text(alreadySaved ? "重新下载" : "下载到书架")
                .font(.subheadline.weight(.semibold))
        }
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .liquidGlassCapsule()
    }

    private var shareButtonLabel: some View {
        HStack(spacing: 7) {
            Image(systemName: "square.and.arrow.up")
                .font(.subheadline.weight(.semibold))
            Text("分享")
                .font(.subheadline.weight(.semibold))
        }
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .liquidGlassCapsule()
    }

    // MARK: - Synopsis, Tags, Metadata

    private func synopsisSection(text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("内容简介")
                    .font(.system(.headline, design: .serif, weight: .bold))
                Spacer()
                Button {
                    CopyFeedbackCenter.shared.copy(text, label: "全部简介")
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(6)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("复制全部简介")
            }
            .contentShape(Rectangle())
            .copyableText(text, label: "全部简介")

            Text(text)
                .font(.subheadline)
                .foregroundStyle(.primary.opacity(0.88))
                .lineSpacing(5)
                .lineLimit(isDescriptionExpanded ? nil : 5)
                .textSelection(.enabled)

            if text.count > 140 {
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                        isDescriptionExpanded.toggle()
                    }
                } label: {
                    Text(isDescriptionExpanded ? "收起简介" : "展开全部")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(FolioTheme.accent)
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .liquidGlassCard(cornerRadius: 22, padding: 18)
        .padding(.horizontal, 20)
    }

    private func tagsSection(tags: [NamedEntity]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("标签")
                    .font(.system(.headline, design: .serif, weight: .bold))
                Spacer()
            }
            .padding(.horizontal, 20)
            .copyableText(tags.map(\.name).joined(separator: ", "), label: "全部标签")

            FlowLayout(spacing: 8) {
                ForEach(tags) { tag in
                    NavigationLink(
                        value: AppRoute.collection(
                            BookCollectionQuery(
                                title: tag.name,
                                subtitle: "标签",
                                defaultSort: .newest,
                                tagId: tag.id
                            )
                        )
                    ) {
                        Text("# \(tag.name)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .liquidGlassCapsule()
                    }
                    .buttonStyle(.plain)
                    .copyableText(
                        tag.name,
                        label: "标签",
                        extraActions: tags.count > 1 ? [
                            (title: "复制全部标签", value: tags.map(\.name).joined(separator: ", "), toastLabel: "全部标签")
                        ] : []
                    )
                }
            }
            .padding(.horizontal, 20)
        }
    }

    private func metadataCard(for book: BookDetail) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("出版信息")
                .font(.system(.headline, design: .serif, weight: .bold))

            VStack(spacing: 10) {
                if let publisher = book.publishers.first {
                    metadataNavRow(
                        label: "出版社",
                        value: publisher.name,
                        route: .collection(
                            BookCollectionQuery(
                                title: publisher.name,
                                subtitle: "出版社",
                                defaultSort: .newest,
                                publisherId: publisher.id
                            )
                        )
                    )
                }

                if let pubdate = book.pubdate, !pubdate.isEmpty {
                    metadataRow(label: "出版日期", value: pubdate)
                }

                if let lang = book.languages.first {
                    metadataNavRow(
                        label: "语言",
                        value: lang.name,
                        route: .collection(
                            BookCollectionQuery(
                                title: lang.name,
                                subtitle: "语言",
                                defaultSort: .newest,
                                languageCode: lang.id
                            )
                        )
                    )
                }

                if let added = book.dateAdded, added.count >= 10 {
                    metadataRow(label: "入库时间", value: String(added.prefix(10)))
                }

                if !book.identifiers.isEmpty {
                    ForEach(book.identifiers.prefix(3)) { ident in
                        metadataRow(label: (ident.label ?? ident.type).uppercased(), value: ident.val)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .liquidGlassCard(cornerRadius: 22, padding: 18)
        .padding(.horizontal, 20)
    }

    private func metadataRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)
            Text(value)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer()
        }
        .contentShape(Rectangle())
        .copyableText(value, label: label)
    }

    private func metadataNavRow(label: String, value: String, route: AppRoute) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)
            NavigationLink(value: route) {
                HStack(spacing: 4) {
                    Text(value)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(FolioTheme.accent)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(FolioTheme.accent.opacity(0.75))
                }
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .contentShape(Rectangle())
        .copyableText(value, label: label)
    }

    // MARK: - Bottom Recommendation Shelves

    @ViewBuilder
    private func recommendationsSections(for book: BookDetail) -> some View {
        if isLoadingRecs && sameSeriesBooks.isEmpty && sameAuthorBooks.isEmpty && algoRecommendations.isEmpty {
            HStack(spacing: 10) {
                ProgressView()
                Text("正在分析相关与推荐书籍…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        }

        if !sameSeriesBooks.isEmpty, let series = book.series {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("同系列作品")
                            .font(.system(.title3, design: .serif, weight: .bold))
                        Text(series.name)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    NavigationLink(
                        value: AppRoute.collection(
                            BookCollectionQuery(
                                title: series.name,
                                subtitle: "系列",
                                defaultSort: .seriesAZ,
                                seriesId: series.id
                            )
                        )
                    ) {
                        Text("全部")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(FolioTheme.accent)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .liquidGlassCapsule()
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 20)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(sameSeriesBooks) { item in
                            let isNext: Bool = {
                                guard let cur = book.seriesIndex, let next = item.seriesIndex else { return false }
                                return next > cur && next <= cur + 1.01
                            }()
                            NavigationLink(value: AppRoute.bookDetail(item.id)) {
                                CompactBookCard(
                                    book: item,
                                    badgeText: isNext ? "下一卷 \(item.seriesIndexFormatted ?? "")" : item.seriesIndexFormatted,
                                    badgeTint: isNext ? .green : FolioTheme.accent,
                                    coverWidth: 112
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

        if !sameAuthorBooks.isEmpty, let author = book.authors.first {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("同作者更多作品")
                            .font(.system(.title3, design: .serif, weight: .bold))
                        Text(author.name)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    NavigationLink(
                        value: AppRoute.collection(
                            BookCollectionQuery(
                                title: author.name,
                                subtitle: "作者",
                                defaultSort: .newest,
                                authorId: author.id
                            )
                        )
                    ) {
                        Text("全部")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(FolioTheme.accent)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .liquidGlassCapsule()
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 20)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(sameAuthorBooks) { item in
                            NavigationLink(value: AppRoute.bookDetail(item.id)) {
                                CompactBookCard(
                                    book: item,
                                    badgeText: item.series.map { s in
                                        s + (item.seriesIndexFormatted.map { " \($0)" } ?? "")
                                    },
                                    coverWidth: 112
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

        if !algoRecommendations.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                ShelfSectionHeader(
                    title: "猜你喜欢",
                    subtitle: "基于标签权重、出版与主题相似度智能推荐"
                )

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(algoRecommendations) { rec in
                            NavigationLink(value: AppRoute.bookDetail(rec.book.id)) {
                                CompactBookCard(
                                    book: rec.book,
                                    badgeText: rec.reason,
                                    badgeTint: .purple,
                                    coverWidth: 116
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

    // MARK: - Data & Actions

    private func loadDetail(forceRefresh: Bool) async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let fetched = try await appState.api.fetchBookDetail(id: bookId, forceRefresh: forceRefresh)
            detail = fetched

            let serverStatus = ReadStatusOption.resolve(
                readStatus: fetched.readStatus,
                read: fetched.read,
                inProgress: fetched.inProgress
            )
            analyticsStore.upsertBookMetadata(
                bookId: fetched.id,
                title: fetched.title,
                authors: fetched.authors.map(\.name),
                tags: fetched.tags.map(\.name),
                seriesName: fetched.series?.name,
                seriesIndex: fetched.seriesIndex,
                publisher: fetched.publishers.first?.name,
                serverStatus: serverStatus
            )
            if let override = appState.readStatusOverrides[bookId] {
                currentReadStatus = override
            } else {
                currentReadStatus = analyticsStore.effectiveStatus(for: bookId, serverFallback: serverStatus)
            }

            async let coverTask: (UIImage?, Data?) = {
                guard let path = fetched.coverUrl else { return (nil, nil) }
                return await appState.api.loadCoverImage(relativePath: path)
            }()

            isLoadingRecs = true
            async let recsTask = appState.recommendationEngine.loadRecommendations(for: fetched)

            let (img, data) = await coverTask
            coverImage = img
            coverData = data

            let recs = await recsTask
            sameSeriesBooks = recs.sameSeries
            sameAuthorBooks = recs.sameAuthor
            algoRecommendations = recs.algorithmic
            isLoadingRecs = false
        } catch {
            errorMessage = error.localizedDescription
            isLoadingRecs = false
        }
    }

    private func changeReadStatus(to newStatus: ReadStatusOption) async {
        guard newStatus != currentReadStatus else { return }
        let previous = currentReadStatus
        currentReadStatus = newStatus
        isUpdatingReadStatus = true
        defer { isUpdatingReadStatus = false }

        do {
            try await appState.updateReadStatus(
                bookId: bookId,
                status: newStatus,
                isManual: true,
                title: detail?.title ?? "",
                authors: detail?.authors.map(\.name) ?? [],
                tags: detail?.tags.map(\.name) ?? []
            )
            FolioHaptics.success()
            if appState.canWriteToServer {
                showToast(newStatus == .finished ? "已设为「已读」（已永久锁定）" : "已设为「\(newStatus.title)」")
            } else {
                showToast("已设为「\(newStatus.title)」（外网只读，连入局域网后自动写回）")
            }
        } catch {
            currentReadStatus = previous
            FolioHaptics.error()
            showToast("状态同步失败：\(error.localizedDescription)")
        }
    }

    private func performReadNow(book: BookDetail) async {
        analyticsStore.upsertBookMetadata(
            bookId: book.id,
            title: book.title,
            authors: book.authors.map(\.name),
            tags: book.tags.map(\.name),
            seriesName: book.series?.name,
            seriesIndex: book.seriesIndex,
            publisher: book.publishers.first?.name,
            serverStatus: currentReadStatus
        )

        if let local = downloadStore.preferredReadableRecord(bookId: book.id) {
            appState.openReader(for: local)
            return
        }

        guard let format = preferredReadableFormat(for: book) else {
            showToast("暂无可阅读的电子书格式")
            return
        }

        activeDownloadFormat = format.format
        downloadProgress = 0.05
        defer {
            activeDownloadFormat = nil
            downloadProgress = 0
        }

        let fallbackName = "\(book.title) - \(book.authorsDisplay).\(format.format.lowercased())"
        do {
            let (tempURL, suggestedName) = try await appState.api.downloadBook(
                downloadPath: format.downloadUrl,
                fallbackFileName: fallbackName
            ) { progress in
                downloadProgress = max(0.05, progress)
            }

            let remoteSig = await appState.api.fetchRemoteFileSignature(
                contentPath: format.contentUrl,
                bookLastModified: book.lastModified,
                formatSizeBytes: format.sizeBytes
            )

            let record = try downloadStore.saveBook(
                book: book,
                format: format.format,
                tempFileURL: tempURL,
                suggestedFileName: suggestedName,
                coverData: coverData,
                action: .read,
                remoteFileSignature: remoteSig,
                remoteLastModified: book.lastModified
            )

            FolioHaptics.success()
            appState.openReader(for: record)
        } catch {
            FolioHaptics.error()
            showToast("下载阅读文件失败：\(error.localizedDescription)")
        }
    }

    private func performDownload(book: BookDetail, format: BookFormat, shareAfter: Bool) async {
        activeDownloadFormat = format.format
        downloadProgress = 0.05
        defer {
            activeDownloadFormat = nil
            downloadProgress = 0
        }

        let fallbackName = "\(book.title) - \(book.authorsDisplay).\(format.format.lowercased())"
        do {
            let (tempURL, suggestedName) = try await appState.api.downloadBook(
                downloadPath: format.downloadUrl,
                fallbackFileName: fallbackName
            ) { progress in
                downloadProgress = max(0.05, progress)
            }

            let remoteSig = await appState.api.fetchRemoteFileSignature(
                contentPath: format.contentUrl,
                bookLastModified: book.lastModified,
                formatSizeBytes: format.sizeBytes
            )

            let record = try downloadStore.saveBook(
                book: book,
                format: format.format,
                tempFileURL: tempURL,
                suggestedFileName: suggestedName,
                coverData: coverData,
                action: shareAfter ? .shared : .downloaded,
                remoteFileSignature: remoteSig,
                remoteLastModified: book.lastModified
            )

            let wasUnread = (currentReadStatus == .unread)
            analyticsStore.recordDownloadOrShareAction(
                bookId: book.id,
                title: book.title,
                authors: book.authors.map(\.name),
                tags: book.tags.map(\.name),
                serverStatus: currentReadStatus
            )
            if wasUnread {
                currentReadStatus = .inProgress
            }

            FolioHaptics.success()
            if shareAfter {
                shareItemURL = downloadStore.localFileURL(for: record)
                showShareSheet = true
                showToast(wasUnread ? "已收入书架，自动标记为「在读」" : "已收入书架并准备分享")
            } else {
                showToast(wasUnread ? "已收入书架，自动标记为「在读」" : "已保存至本地书架")
            }
        } catch {
            FolioHaptics.error()
            showToast("操作失败：\(error.localizedDescription)")
        }
    }

    private func performShare(book: BookDetail, format: BookFormat) async {
        if let existing = downloadStore.existingRecord(bookId: book.id, format: format.format) {
            downloadStore.markShared(existing)
            let wasUnread = (currentReadStatus == .unread)
            analyticsStore.recordDownloadOrShareAction(
                bookId: book.id,
                title: book.title,
                authors: book.authors.map(\.name),
                tags: book.tags.map(\.name),
                serverStatus: currentReadStatus
            )
            if wasUnread {
                currentReadStatus = .inProgress
                showToast("已自动标记为「在读」")
            }
            shareItemURL = downloadStore.localFileURL(for: existing)
            showShareSheet = true
            return
        }
        await performDownload(book: book, format: format, shareAfter: true)
    }

    private func showToast(_ text: String) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
            toastMessage = text
        }
        Task {
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            withAnimation(.easeOut) {
                if toastMessage == text { toastMessage = nil }
            }
        }
    }
}
