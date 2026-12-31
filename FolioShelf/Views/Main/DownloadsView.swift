import Combine
import SwiftUI

struct DownloadsView: View {
    let refreshPublisher: PassthroughSubject<Void, Never>

    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var downloadStore: DownloadHistoryStore
    @EnvironmentObject private var analyticsStore: ReadingAnalyticsStore
    @Environment(\.colorScheme) private var colorScheme

    @AppStorage("folioshelf.bookshelf.sort.v2") private var selectedSortRaw: String = ShelfSortOption.smartNextToRead.rawValue
    @AppStorage("folioshelf.bookshelf.grid_mode.v2") private var isGridView: Bool = false
    @State private var searchText: String = ""
    @State private var shareURL: URL?
    @State private var showShareSheet: Bool = false
    @State private var showClearConfirm: Bool = false
    @State private var showLimitSheet: Bool = false
    @State private var showCleanupSheet: Bool = false

    private var selectedSort: ShelfSortOption {
        ShelfSortOption(rawValue: selectedSortRaw) ?? .smartNextToRead
    }

    private var rankedItems: [ShelfRankedItem] {
        let allRanked = analyticsStore.rankBookshelf(downloadStore.records, sort: selectedSort)
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return allRanked }
        return allRanked.filter { item in
            item.record.title.lowercased().contains(q) ||
            item.record.authors.lowercased().contains(q) ||
            item.record.format.lowercased().contains(q) ||
            (item.record.seriesName?.lowercased().contains(q) ?? false)
        }
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    Color.clear.frame(height: 1).id("BOOKSHELF_TOP")
                    headerBar
                    storageSummaryCard

                    if !downloadStore.records.isEmpty {
                        sortAndSearchBar
                    }

                    if downloadStore.records.isEmpty {
                        emptyStateCard
                    } else if rankedItems.isEmpty {
                        Text("书架中没有找到匹配的书籍")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 50)
                    } else if isGridView {
                        LazyVGrid(
                            columns: [
                                GridItem(.flexible(), spacing: 14, alignment: .top),
                                GridItem(.flexible(), spacing: 14, alignment: .top),
                                GridItem(.flexible(), spacing: 14, alignment: .top)
                            ],
                            spacing: 20
                        ) {
                            ForEach(rankedItems) { item in
                                shelfBookGridCard(item)
                            }
                        }
                        .padding(.horizontal, 20)
                    } else {
                        LazyVStack(spacing: 12) {
                            ForEach(rankedItems) { item in
                                shelfBookRow(item)
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 108)
            }
            .scrollIndicators(.hidden)
            .refreshable {
                analyticsStore.evaluatePassiveStatusTransitions()
                _ = await appState.syncBookshelfUpdatesIfNeeded(force: true)
            }
            .task {
                _ = await appState.syncBookshelfUpdatesIfNeeded(force: false)
            }
            .background(FolioTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .onReceive(refreshPublisher) {
                analyticsStore.evaluatePassiveStatusTransitions()
                withAnimation(.easeOut(duration: 0.25)) {
                    scrollProxy.scrollTo("BOOKSHELF_TOP", anchor: .top)
                }
                Task {
                    _ = await appState.syncBookshelfUpdatesIfNeeded(force: true)
                }
            }
            .sheet(isPresented: $showShareSheet) {
                if let shareURL {
                    ShareSheet(activityItems: [shareURL])
                        .presentationDetents([.medium, .large])
                }
            }
            .sheet(isPresented: $showLimitSheet) {
                HistoryLimitSheet()
                    .environmentObject(downloadStore)
                    .presentationDetents([.height(385)])
                    .presentationDragIndicator(.visible)
            }
            .sheet(isPresented: $showCleanupSheet) {
                StorageCleanupSheet()
                    .environmentObject(downloadStore)
                    .environmentObject(analyticsStore)
                    .presentationDetents([.large])
            }
            .alert("清空未锁定的书架文件", isPresented: $showClearConfirm) {
                Button("取消", role: .cancel) {}
                Button("清空未锁定书籍", role: .destructive) {
                    FolioHaptics.medium()
                    withAnimation {
                        downloadStore.clearAll(keepLocked: true)
                    }
                }
            } message: {
                Text("将删除书架上所有未锁定的本地电子书文件以释放空间（已锁定的书籍会保留），且所有阅读进度、时长与阅读记录都会永久保留在书库中。")
            }
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text("书架")
                    .font(.system(size: 32, weight: .bold, design: .serif))
                Text("阅读、下载与分享的书籍均自动收入本地书架")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !downloadStore.records.isEmpty {
                HStack(spacing: 8) {
                    Button {
                        FolioHaptics.light()
                        showCleanupSheet = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "wand.and.stars")
                                .font(.caption.weight(.semibold))
                            Text("智能清理")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(FolioTheme.accent)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .liquidGlassCapsule()
                    }
                    .buttonStyle(.plain)

                    Button {
                        showClearConfirm = true
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.red)
                            .frame(width: 34, height: 34)
                            .liquidGlassCapsule()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空书架")
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
    }

    // MARK: - Storage & Quota Summary

    private var storageSummaryCard: some View {
        VStack(spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("书架本地配额")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text("\(downloadStore.records.count)")
                            .font(.system(.title2, design: .rounded, weight: .bold))
                        Text("/ \(downloadStore.maxHistoryCount) 本")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                        let lockedCount = downloadStore.records.filter(\.isLocked).count
                        if lockedCount > 0 {
                            Label("\(lockedCount) 本锁定", systemImage: "lock.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.orange.opacity(0.14)))
                        }
                    }
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 3) {
                    Text("已占用空间")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(downloadStore.formattedTotalDiskUsage)
                        .font(.subheadline.weight(.bold).monospacedDigit())
                }
            }

            ProgressView(
                value: Double(min(downloadStore.records.count, downloadStore.maxHistoryCount)),
                total: Double(max(1, downloadStore.maxHistoryCount))
            )
            .tint(FolioTheme.accent)

            HStack {
                if appState.isSyncingBookshelf {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text("正在检查电脑端书籍更新…")
                            .font(.caption2)
                            .foregroundStyle(FolioTheme.accent)
                    }
                } else {
                    Text("电脑端修改书籍自动同步 · 删除不丢阅读数据")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    FolioHaptics.light()
                    showLimitSheet = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.caption2.weight(.semibold))
                        Text("设置上限")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(FolioTheme.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .liquidGlassCapsule()
                }
                .buttonStyle(.plain)
            }
        }
        .liquidGlassCard(cornerRadius: 22, padding: 16)
        .padding(.horizontal, 20)
    }

    // MARK: - Smart Sort Picker & Search Bar

    private var sortAndSearchBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Menu {
                    ForEach(ShelfSortOption.allCases) { option in
                        Button {
                            FolioHaptics.selection()
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                                selectedSortRaw = option.rawValue
                            }
                        } label: {
                            HStack {
                                Label(option.title, systemImage: option.systemImage)
                                if selectedSort == option {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: selectedSort.systemImage)
                            .font(.caption.weight(.semibold))
                        Text(selectedSort.shortTitle)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9, weight: .bold))
                    }
                    .foregroundStyle(selectedSort == .smartNextToRead ? .white : .primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .liquidGlassCapsule(isSelected: selectedSort == .smartNextToRead)
                }

                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("筛选书架…", text: $searchText)
                        .font(.subheadline)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .liquidGlassCapsule()

                Button {
                    FolioHaptics.selection()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                        isGridView.toggle()
                    }
                } label: {
                    Image(systemName: isGridView ? "list.bullet" : "square.grid.2x2")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 36, height: 36)
                        .liquidGlassCapsule()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isGridView ? "切换为列表视图" : "切换为封面平铺视图")
            }

            if selectedSort == .smartNextToRead {
                HStack(spacing: 5) {
                    Image(systemName: "brain.head.profile")
                        .font(.caption2)
                        .foregroundStyle(FolioTheme.accent)
                    Text("结合阅读频率、作息时段、单次时长、完读趋势与个人偏好智能排序")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 4)
            }
        }
        .padding(.horizontal, 20)
    }

    // MARK: - Shelf Book Cover Grid Card (3-Column Apple Books Style)

    private func shelfBookGridCard(_ item: ShelfRankedItem) -> some View {
        let record = item.record
        let stats = item.stats
        let status = stats?.currentStatus ?? .unread
        let progress = stats?.currentProgress ?? 0

        return Button {
            FolioHaptics.medium()
            appState.openReader(for: record)
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                ZStack(alignment: .topTrailing) {
                    BookCoverView(
                        coverPath: nil,
                        title: record.title,
                        author: record.authors,
                        cornerRadius: 10,
                        alignment: .bottom,
                        localFallbackImage: downloadStore.localCoverImage(for: record)
                    )

                    if record.isLocked {
                        VStack {
                            HStack {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(4.5)
                                    .background(Circle().fill(Color.orange.opacity(0.92)))
                                    .padding(5)
                                Spacer()
                            }
                            Spacer()
                        }
                    }

                    if status != .unread {
                        let color = FolioTheme.statusColor(for: status)
                        Image(systemName: status.systemImage)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(4.5)
                            .background(Circle().fill(color.opacity(0.92)))
                            .padding(5)
                    }

                    if progress > 0.01 {
                        VStack {
                            Spacer()
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule()
                                        .fill(Color.black.opacity(0.38))
                                    Capsule()
                                        .fill(status == .finished ? Color.green : FolioTheme.accent)
                                        .frame(width: max(4, geo.size.width * CGFloat(min(1, progress))))
                                }
                            }
                            .frame(height: 3.5)
                            .padding(.horizontal, 6)
                            .padding(.bottom, 5)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 2.5) {
                    if selectedSort == .smartNextToRead, !item.reasonBadge.isEmpty {
                        Text(item.reasonBadge)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(smartBadgeColor(for: status, reason: item.reasonBadge))
                            .lineLimit(1)
                    } else if let stats, stats.hasAnyReadingActivity {
                        Text(status == .finished ? "已读完" : "已读 \(stats.progressPercentage)%")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(status == .finished ? .green : FolioTheme.accent)
                            .lineLimit(1)
                    }

                    Text(record.title)
                        .font(.system(.caption, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    Text(record.authors)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            shelfContextMenuItems(record: record, progress: progress)
        }
    }

    @ViewBuilder
    private func shelfContextMenuItems(record: DownloadRecord, progress: Double) -> some View {
        Button {
            appState.openReader(for: record)
        } label: {
            Label(progress > 0.01 ? "继续阅读" : "开始阅读", systemImage: "book.fill")
        }

        if appState.isAuthenticated {
            NavigationLink(value: AppRoute.bookDetail(record.bookId)) {
                Label("查看书籍详情", systemImage: "info.circle")
            }
        }

        Button {
            FolioHaptics.selection()
            downloadStore.toggleLock(record)
            CopyFeedbackCenter.shared.showNotice(record.isLocked ? "已取消锁定《\(record.title)》" : "已锁定《\(record.title)》，将永不自动清理")
        } label: {
            Label(
                record.isLocked ? "取消锁定" : "锁定不清理",
                systemImage: record.isLocked ? "lock.open" : "lock.fill"
            )
        }

        Button {
            downloadStore.markShared(record)
            shareURL = downloadStore.localFileURL(for: record)
            showShareSheet = true
        } label: {
            Label("分享电子书", systemImage: "square.and.arrow.up")
        }

        Divider()

        Button {
            CopyFeedbackCenter.shared.copy(record.title, label: "书名")
        } label: {
            Label("复制书名", systemImage: "book")
        }

        Button {
            CopyFeedbackCenter.shared.copy(record.authors, label: "作者")
        } label: {
            Label("复制作者", systemImage: "person")
        }

        Button {
            CopyFeedbackCenter.shared.copy(record.fileName, label: "文件名")
        } label: {
            Label("复制文件名", systemImage: "doc.on.doc")
        }

        Divider()

        Button(role: .destructive) {
            withAnimation {
                downloadStore.delete(record)
            }
        } label: {
            Label("移出书架（保留阅读记录）", systemImage: "trash")
        }
    }

    // MARK: - Shelf Book Row

    private func shelfBookRow(_ item: ShelfRankedItem) -> some View {
        let record = item.record
        let stats = item.stats
        let status = stats?.currentStatus ?? .unread
        let progress = stats?.currentProgress ?? 0

        return HStack(spacing: 14) {
            // Tapping the main book card opens the built-in Reader immediately
            Button {
                FolioHaptics.medium()
                appState.openReader(for: record)
            } label: {
                HStack(spacing: 14) {
                    BookCoverView(
                        coverPath: nil,
                        title: record.title,
                        author: record.authors,
                        cornerRadius: 9,
                        alignment: .center,
                        localFallbackImage: downloadStore.localCoverImage(for: record)
                    )
                    .frame(width: 62, height: 93)

                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .top, spacing: 6) {
                            Text(record.title)
                                .font(.system(.subheadline, design: .serif, weight: .bold))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 4)
                            if record.isLocked {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.orange)
                                    .padding(4)
                                    .background(Circle().fill(Color.orange.opacity(0.14)))
                            }
                            ReadStatusBadge(status: status)
                        }

                        Text(record.authors)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        HStack(spacing: 6) {
                            if selectedSort == .smartNextToRead, !item.reasonBadge.isEmpty {
                                Text(item.reasonBadge)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(smartBadgeColor(for: status, reason: item.reasonBadge))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(
                                        Capsule().fill(smartBadgeColor(for: status, reason: item.reasonBadge).opacity(0.14))
                                    )
                                    .lineLimit(1)
                            }

                            FormatBadgePill(text: record.format.uppercased())

                            Text(record.formattedSize)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        // Live Reading Progress Bar + Duration
                        if let stats, stats.hasAnyReadingActivity {
                            VStack(alignment: .leading, spacing: 3) {
                                ProgressView(value: progress)
                                    .tint(status == .finished ? .green : FolioTheme.accent)
                                HStack(spacing: 6) {
                                    Text(status == .finished ? "已读完 · \(stats.formattedTotalDuration)" : "已读 \(stats.progressPercentage)% · \(stats.formattedTotalDuration)")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    if !stats.currentChapterTitle.isEmpty, status != .finished {
                                        Text("· \(stats.currentChapterTitle)")
                                            .font(.system(size: 10))
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                            .padding(.top, 1)
                        } else {
                            HStack(spacing: 5) {
                                Label(record.actionKind.label, systemImage: record.actionKind.systemImage)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                Text("·")
                                    .foregroundStyle(.tertiary)
                                Text(record.formattedDate)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .buttonStyle(.plain)

            // Compact trailing action stack
            VStack(spacing: 8) {
                Button {
                    FolioHaptics.medium()
                    appState.openReader(for: record)
                } label: {
                    Image(systemName: "book.pages.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 34)
                        .liquidGlassCapsule(isSelected: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("阅读 \(record.title)")

                Menu {
                    Button {
                        appState.openReader(for: record)
                    } label: {
                        Label(progress > 0.01 ? "继续阅读" : "开始阅读", systemImage: "book.fill")
                    }

                    Button {
                        FolioHaptics.selection()
                        downloadStore.toggleLock(record)
                        CopyFeedbackCenter.shared.showNotice(record.isLocked ? "已取消锁定《\(record.title)》" : "已锁定《\(record.title)》，将永不自动清理")
                    } label: {
                        Label(record.isLocked ? "取消锁定" : "锁定不清理", systemImage: record.isLocked ? "lock.open" : "lock.fill")
                    }

                    Button {
                        FolioHaptics.light()
                        downloadStore.markShared(record)
                        shareURL = downloadStore.localFileURL(for: record)
                        showShareSheet = true
                    } label: {
                        Label("分享电子书", systemImage: "square.and.arrow.up")
                    }

                    Divider()

                    Button {
                        CopyFeedbackCenter.shared.copy(record.title, label: "书名")
                    } label: {
                        Label("复制书名", systemImage: "doc.on.doc")
                    }

                    Button(role: .destructive) {
                        FolioHaptics.medium()
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                            downloadStore.delete(record)
                        }
                    } label: {
                        Label("移出书架（保留阅读记录）", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 30)
                        .liquidGlassCapsule()
                }
            }
        }
        .padding(14)
        .liquidGlassCard(cornerRadius: 20, padding: 0)
        .contextMenu {
            shelfContextMenuItems(record: record, progress: progress)
        }
    }

    private func smartBadgeColor(for status: ReadStatusOption, reason: String) -> Color {
        if status == .finished { return .green }
        if status == .didNotFinish || reason.contains("弃读") { return .gray }
        if status == .onHold { return .orange }
        if reason.contains("下一卷") || reason.contains("接续") { return .purple }
        if reason.contains("热读") || reason.contains("即将读完") { return FolioTheme.accent }
        return .blue
    }

    private var emptyStateCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "books.vertical")
                .font(.system(size: 42))
                .foregroundStyle(FolioTheme.accent.opacity(0.8))
            Text("书架还是空的")
                .font(.headline)
            Text("在任意书籍详情页点击「开始阅读」「下载」或「分享」，书籍都会自动下载并保存在这里，随时离线沉浸阅读。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .liquidGlassCard(cornerRadius: 24, padding: 28)
        .padding(.horizontal, 20)
        .padding(.top, 16)
    }
}

// MARK: - Smart Storage Cleanup Advisor Sheet

struct StorageCleanupSheet: View {
    @EnvironmentObject private var downloadStore: DownloadHistoryStore
    @EnvironmentObject private var analyticsStore: ReadingAnalyticsStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var selectedIds: Set<UUID> = []
    @State private var showConfirmDelete: Bool = false

    private var candidates: [CleanupCandidateItem] {
        // Manual cleanup considers file size so users can reclaim the most iPhone storage efficiently
        analyticsStore.rankCleanupCandidates(downloadStore.records, considerFileSize: true)
    }

    private var recommendedCandidates: [CleanupCandidateItem] {
        candidates.filter(\.isRecommendedToDelete)
    }

    private var selectedBytes: Int64 {
        candidates
            .filter { selectedIds.contains($0.record.id) }
            .reduce(0) { $0 + $1.record.fileSize }
    }

    private var formattedSelectedBytes: String {
        ByteCountFormatter.string(fromByteCount: selectedBytes, countStyle: .file)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Summary Banner
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("智能存储清理建议")
                                .font(.headline)
                            Text("优先推荐清理已读完、弃读、长期未翻阅或体积较大的书籍，保护近期热读书籍")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }

                    HStack(spacing: 10) {
                        Button {
                            FolioHaptics.selection()
                            selectedIds = Set(recommendedCandidates.map { $0.record.id })
                        } label: {
                            Label("一键选中建议项（\(recommendedCandidates.count) 本）", systemImage: "checkmark.circle.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .liquidGlassCapsule(isSelected: true)
                        }
                        .buttonStyle(.plain)
                        .disabled(recommendedCandidates.isEmpty)

                        if !selectedIds.isEmpty {
                            Button {
                                FolioHaptics.light()
                                selectedIds.removeAll()
                            } label: {
                                Text("取消全选")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .liquidGlassCapsule()
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    HStack(spacing: 5) {
                        Image(systemName: "shield.checkmark.fill")
                            .font(.caption2)
                            .foregroundStyle(.green)
                        Text("清理仅删除本地电子书文件，你的阅读时长、进度与书签记录会永久保留")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(16)
                .liquidGlassCard(cornerRadius: 20, padding: 0)
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 10)

                if candidates.isEmpty {
                    Spacer()
                    Text("书架目前没有任何本地文件")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                } else {
                    List {
                        ForEach(candidates) { item in
                            let isLocked = item.record.isLocked
                            let isSelected = !isLocked && selectedIds.contains(item.record.id)
                            Button {
                                FolioHaptics.selection()
                                if isLocked {
                                    CopyFeedbackCenter.shared.showNotice("《\(item.record.title)》已锁定，如需清理请先在书架取消锁定")
                                    return
                                }
                                if isSelected {
                                    selectedIds.remove(item.record.id)
                                } else {
                                    selectedIds.insert(item.record.id)
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    if isLocked {
                                        Image(systemName: "lock.fill")
                                            .font(.body)
                                            .foregroundStyle(.orange)
                                            .frame(width: 24)
                                    } else {
                                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                            .font(.title3)
                                            .foregroundStyle(isSelected ? .red : .secondary)
                                    }

                                    BookCoverView(
                                        coverPath: nil,
                                        title: item.record.title,
                                        author: item.record.authors,
                                        cornerRadius: 6,
                                        alignment: .center,
                                        localFallbackImage: downloadStore.localCoverImage(for: item.record)
                                    )
                                    .frame(width: 40, height: 60)

                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(item.record.title)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Spacer()
                                            Text(item.record.formattedSize)
                                                .font(.caption.weight(.bold).monospacedDigit())
                                                .foregroundStyle(.primary)
                                        }

                                        HStack(spacing: 6) {
                                            let badgeTitle = isLocked ? "已锁定" : (item.isRecommendedToDelete ? "建议清理" : "建议保留")
                                            let badgeColor: Color = isLocked ? .orange : (item.isRecommendedToDelete ? .orange : .green)
                                            Text(badgeTitle)
                                                .font(.system(size: 10, weight: .bold))
                                                .foregroundStyle(badgeColor)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(
                                                    Capsule().fill(badgeColor.opacity(0.14))
                                                )

                                            Text(item.reason)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                                .opacity(isLocked ? 0.72 : 1.0)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .listStyle(.plain)
                }

                // Bottom Delete Action Bar
                VStack(spacing: 0) {
                    Divider()
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("已选 \(selectedIds.count) 本书")
                                .font(.subheadline.weight(.semibold))
                            Text("预计可释放 \(formattedSelectedBytes)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            FolioHaptics.medium()
                            showConfirmDelete = true
                        } label: {
                            Text("清理所选书籍")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 11)
                                .background(Capsule().fill(selectedIds.isEmpty ? Color.gray.opacity(0.4) : Color.red))
                        }
                        .buttonStyle(.plain)
                        .disabled(selectedIds.isEmpty)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .background(.ultraThinMaterial)
                }
            }
            .background(FolioTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
            .navigationTitle("智能清理书架")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .onAppear {
                selectedIds = Set(recommendedCandidates.map { $0.record.id })
            }
            .alert("确认清理 \(selectedIds.count) 本书？", isPresented: $showConfirmDelete) {
                Button("取消", role: .cancel) {}
                Button("释放 \(formattedSelectedBytes)", role: .destructive) {
                    FolioHaptics.success()
                    downloadStore.deleteRecords(withIds: selectedIds)
                    selectedIds.removeAll()
                    if downloadStore.records.isEmpty {
                        dismiss()
                    }
                }
            } message: {
                Text("将删除所选书籍的本地缓存文件，阅读时长、进度与状态记录将继续永久保存在书库中。")
            }
        }
    }
}

// MARK: - Max History Count Sheet

struct HistoryLimitSheet: View {
    @EnvironmentObject private var downloadStore: DownloadHistoryStore
    @Environment(\.dismiss) private var dismiss

    private let presets = [10, 20, 30, 50, 100, 200]

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                VStack(spacing: 8) {
                    Text("\(downloadStore.maxHistoryCount) 本")
                        .font(.system(size: 40, weight: .bold, design: .rounded))
                        .foregroundStyle(FolioTheme.accent)
                    Text("超出上限时，按智能算法优先移除最不想读的未锁定书籍，阅读进度与记录会永久保留。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 28)
                }
                .padding(.top, 10)

                Stepper(
                    "自定义上限：\(downloadStore.maxHistoryCount) 本",
                    value: $downloadStore.maxHistoryCount,
                    in: 1...500,
                    step: 5
                )
                .padding(.horizontal, 20)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 74), spacing: 10)], spacing: 10) {
                    ForEach(presets, id: \.self) { count in
                        let selected = downloadStore.maxHistoryCount == count
                        Button {
                            FolioHaptics.light()
                            downloadStore.maxHistoryCount = count
                        } label: {
                            Text("\(count) 本")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(selected ? .white : .primary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .liquidGlassCapsule(isSelected: selected)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)

                Spacer()
            }
            .navigationTitle("书架保存数量上限")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
    }
}
