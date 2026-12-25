import SwiftUI

struct BookDetailView: View {
    let bookId: Int

    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var downloadStore: DownloadHistoryStore
    @Environment(\.colorScheme) private var colorScheme

    @State private var detail: BookDetail?
    @State private var coverImage: UIImage?
    @State private var coverData: Data?
    @State private var isLoading: Bool = true
    @State private var errorMessage: String?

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

    // Navigation
    @State private var nextBookId: Int?
    @State private var selectedCollection: BookCollectionQuery?

    var body: some View {
        ZStack(alignment: .bottom) {
            FolioTheme.canvasBackground(for: colorScheme)
                .ignoresSafeArea()

            if isLoading && detail == nil {
                VStack(spacing: 14) {
                    ProgressView()
                        .controlSize(.large)
                    Text("正在加载书籍详情…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else if let errorMessage, detail == nil {
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle)
                        .foregroundStyle(.orange)
                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("重试") {
                        Task { await loadDetail() }
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .liquidGlassCapsule(isSelected: true)
                }
                .liquidGlassCard(cornerRadius: 24, padding: 24)
                .padding(.horizontal, 24)
            } else if let book = detail {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        heroHeader(for: book)
                        actionButtonsSection(for: book)

                        if !book.plainDescription.isEmpty {
                            synopsisSection(text: book.plainDescription)
                        }

                        if !book.tags.isEmpty {
                            tagsSection(tags: book.tags)
                        }

                        metadataCard(for: book)

                        recommendationsSections(for: book)
                    }
                    .padding(.bottom, 120)
                }
                .scrollIndicators(.hidden)
                .ignoresSafeArea(edges: .top)
            }

            if let toastMessage {
                Text(toastMessage)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Color.black.opacity(0.82)))
                    .padding(.bottom, 96)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $nextBookId) { id in
            BookDetailView(bookId: id)
        }
        .navigationDestination(item: $selectedCollection) { query in
            BookCollectionView(query: query)
        }
        .sheet(isPresented: $showShareSheet) {
            if let url = shareItemURL {
                ShareSheet(activityItems: [url])
                    .presentationDetents([.medium, .large])
            }
        }
        .task(id: bookId) {
            await loadDetail()
        }
    }

    // MARK: - Ambient Blurred Hero Header

    private func heroHeader(for book: BookDetail) -> some View {
        ZStack(alignment: .bottom) {
            // Soft blurred cover backdrop
            GeometryReader { geo in
                if let coverImage {
                    Image(uiImage: coverImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .blur(radius: 44)
                        .opacity(colorScheme == .dark ? 0.36 : 0.28)
                        .clipped()
                }
                LinearGradient(
                    colors: [
                        Color.clear,
                        colorScheme == .dark
                            ? Color(red: 0.06, green: 0.065, blue: 0.08)
                            : Color(red: 0.98, green: 0.974, blue: 0.962)
                    ],
                    startPoint: .center,
                    endPoint: .bottom
                )
            }
            .frame(height: 410)

            VStack(spacing: 16) {
                BookCoverView(
                    coverPath: book.coverUrl,
                    title: book.title,
                    author: book.authorsDisplay,
                    cornerRadius: 16,
                    localFallbackImage: coverImage
                )
                .frame(width: 162)
                .shadow(color: Color.black.opacity(0.28), radius: 22, x: 0, y: 12)

                VStack(spacing: 8) {
                    if let series = book.series {
                        Button {
                            FolioHaptics.light()
                            selectedCollection = BookCollectionQuery(
                                title: series.name,
                                subtitle: "系列全部作品",
                                defaultSort: .seriesAZ,
                                seriesId: series.id
                            )
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "books.vertical.fill")
                                    .font(.caption2)
                                Text(series.name)
                                    .lineLimit(1)
                                if let idx = book.seriesIndexFormatted {
                                    Text("· \(idx)")
                                        .fontWeight(.bold)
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
                    }

                    Text(book.title)
                        .font(.system(.title2, design: .serif, weight: .bold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)

                    // Clickable authors
                    FlowLayout(spacing: 8) {
                        ForEach(book.authors) { author in
                            Button {
                                FolioHaptics.light()
                                selectedCollection = BookCollectionQuery(
                                    title: author.name,
                                    subtitle: "作者全部作品",
                                    defaultSort: .newest,
                                    authorId: author.id
                                )
                            } label: {
                                Text(author.name)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 24)

                    // Quick star rating + formats strip
                    HStack(spacing: 12) {
                        if let stars = book.effectiveStars {
                            HStack(spacing: 3) {
                                Image(systemName: "star.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                Text(String(format: "%.1f", stars))
                                    .font(.caption.weight(.bold))
                            }
                        }

                        if !book.formats.isEmpty {
                            HStack(spacing: 6) {
                                ForEach(book.formats) { fmt in
                                    Text(fmt.format.uppercased() + (fmt.formattedSize.isEmpty ? "" : " · \(fmt.formattedSize)"))
                                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Capsule().fill(Color.secondary.opacity(0.14)))
                                }
                            }
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .padding(.top, 96)
            .padding(.bottom, 8)
        }
    }

    // MARK: - Download & Share Liquid Glass Actions

    private func actionButtonsSection(for book: BookDetail) -> some View {
        VStack(spacing: 12) {
            if book.formats.isEmpty {
                Text("此书籍暂无可下载的电子书文件")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .liquidGlassCard(cornerRadius: 18, padding: 14)
            } else {
                HStack(spacing: 12) {
                    // Download Button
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
                                        "\(fmt.format.uppercased())\(fmt.formattedSize.isEmpty ? "" : " (\(fmt.formattedSize))")\(saved ? " · 已下载" : "")",
                                        systemImage: saved ? "checkmark.circle.fill" : "arrow.down.circle"
                                    )
                                }
                            }
                        } label: {
                            downloadButtonLabel(for: book, singleFormat: nil)
                        }
                        .disabled(activeDownloadFormat != nil)
                    }

                    // Share Button (downloads if needed, records in Download History, then opens Share Sheet)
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

                // Live Download Progress Bar
                if let activeFormat = activeDownloadFormat {
                    VStack(spacing: 6) {
                        HStack {
                            Text("正在获取 \(activeFormat.uppercased())…")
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

                // Saved status indicator if any format is in Download History
                let savedFormats = book.formats.compactMap { fmt in
                    downloadStore.existingRecord(bookId: book.id, format: fmt.format)
                }
                if !savedFormats.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                        Text("已在下载历史中保存：\(savedFormats.map(\.format).joined(separator: " / "))")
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

    private func downloadButtonLabel(for book: BookDetail, singleFormat: BookFormat?) -> some View {
        let alreadySaved = singleFormat.flatMap { downloadStore.existingRecord(bookId: book.id, format: $0.format) } != nil
        return HStack(spacing: 8) {
            Image(systemName: alreadySaved ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                .font(.body.weight(.semibold))
            Text(alreadySaved ? "重新下载" : "下载书籍")
                .font(.subheadline.weight(.semibold))
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .liquidGlassCapsule(isSelected: true)
    }

    private var shareButtonLabel: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.and.arrow.up")
                .font(.body.weight(.semibold))
            Text("分享")
                .font(.subheadline.weight(.semibold))
        }
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .liquidGlassCapsule()
    }

    // MARK: - Synopsis, Tags, Metadata

    private func synopsisSection(text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("内容简介")
                .font(.system(.headline, design: .serif, weight: .bold))

            Text(text)
                .font(.subheadline)
                .foregroundStyle(.primary.opacity(0.88))
                .lineSpacing(5)
                .lineLimit(isDescriptionExpanded ? nil : 5)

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
            Text("标签")
                .font(.system(.headline, design: .serif, weight: .bold))
                .padding(.horizontal, 20)

            FlowLayout(spacing: 8) {
                ForEach(tags) { tag in
                    Button {
                        FolioHaptics.light()
                        selectedCollection = BookCollectionQuery(
                            title: tag.name,
                            subtitle: "标签",
                            defaultSort: .newest,
                            tagId: tag.id
                        )
                    } label: {
                        Text("# \(tag.name)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .liquidGlassCapsule()
                    }
                    .buttonStyle(.plain)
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
                    metadataRow(label: "出版社", value: publisher.name, isTappable: true) {
                        selectedCollection = BookCollectionQuery(
                            title: publisher.name,
                            subtitle: "出版社",
                            defaultSort: .newest,
                            publisherId: publisher.id
                        )
                    }
                }

                if let pubdate = book.pubdate, !pubdate.isEmpty {
                    metadataRow(label: "出版日期", value: pubdate)
                }

                if let lang = book.languages.first {
                    metadataRow(label: "语言", value: lang.name, isTappable: true) {
                        selectedCollection = BookCollectionQuery(
                            title: lang.name,
                            subtitle: "语言",
                            defaultSort: .newest,
                            languageCode: lang.id
                        )
                    }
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

    private func metadataRow(label: String, value: String, isTappable: Bool = false, action: (() -> Void)? = nil) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)
            if isTappable, let action {
                Button(action: action) {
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
            } else {
                Text(value)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            Spacer()
        }
    }

    // MARK: - Bottom Recommendation Shelves (Same Series / Same Author / Algorithmic)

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

        // 1. Same Series
        if !sameSeriesBooks.isEmpty, let series = book.series {
            VStack(alignment: .leading, spacing: 12) {
                ShelfSectionHeader(
                    title: "同系列作品",
                    subtitle: series.name,
                    trailingLabel: "全部",
                    onTrailingTap: {
                        selectedCollection = BookCollectionQuery(
                            title: series.name,
                            subtitle: "系列",
                            defaultSort: .seriesAZ,
                            seriesId: series.id
                        )
                    }
                )

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(sameSeriesBooks) { item in
                            let isNext: Bool = {
                                guard let cur = book.seriesIndex, let next = item.seriesIndex else { return false }
                                return next > cur && next <= cur + 1.01
                            }()
                            Button {
                                nextBookId = item.id
                            } label: {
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

        // 2. Same Author
        if !sameAuthorBooks.isEmpty, let author = book.authors.first {
            VStack(alignment: .leading, spacing: 12) {
                ShelfSectionHeader(
                    title: "同作者更多作品",
                    subtitle: author.name,
                    trailingLabel: "全部",
                    onTrailingTap: {
                        selectedCollection = BookCollectionQuery(
                            title: author.name,
                            subtitle: "作者",
                            defaultSort: .newest,
                            authorId: author.id
                        )
                    }
                )

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(sameAuthorBooks) { item in
                            Button {
                                nextBookId = item.id
                            } label: {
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

        // 3. Algorithmic Recommendations
        if !algoRecommendations.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                ShelfSectionHeader(
                    title: "猜你喜欢",
                    subtitle: "基于标签权重、出版与主题相似度智能推荐"
                )

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(algoRecommendations) { rec in
                            Button {
                                nextBookId = rec.book.id
                            } label: {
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

    private func loadDetail() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let fetched = try await appState.api.fetchBookDetail(id: bookId)
            detail = fetched

            // Load cover and recommendations concurrently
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

            let record = try downloadStore.saveBook(
                book: book,
                format: format.format,
                tempFileURL: tempURL,
                suggestedFileName: suggestedName,
                coverData: coverData,
                action: shareAfter ? .shared : .downloaded
            )

            FolioHaptics.success()
            if shareAfter {
                shareItemURL = downloadStore.localFileURL(for: record)
                showShareSheet = true
                showToast("已保存至下载历史并准备分享")
            } else {
                showToast("下载完成，已加入下载历史")
            }
        } catch {
            FolioHaptics.error()
            showToast("操作失败：\(error.localizedDescription)")
        }
    }

    private func performShare(book: BookDetail, format: BookFormat) async {
        // Reuse locally cached file immediately if already in Download History
        if let existing = downloadStore.existingRecord(bookId: book.id, format: format.format) {
            downloadStore.markShared(existing)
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
