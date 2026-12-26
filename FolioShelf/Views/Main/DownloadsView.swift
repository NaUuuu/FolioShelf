import Combine
import SwiftUI

struct DownloadsView: View {
    let refreshPublisher: PassthroughSubject<Void, Never>

    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var downloadStore: DownloadHistoryStore
    @Environment(\.colorScheme) private var colorScheme

    @State private var searchText: String = ""
    @State private var shareURL: URL?
    @State private var showShareSheet: Bool = false
    @State private var showClearConfirm: Bool = false
    @State private var showLimitSheet: Bool = false

    private var filteredRecords: [DownloadRecord] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return downloadStore.records }
        return downloadStore.records.filter {
            $0.title.lowercased().contains(q) ||
            $0.authors.lowercased().contains(q) ||
            $0.format.lowercased().contains(q)
        }
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    Color.clear.frame(height: 1).id("DOWNLOADS_TOP")
                    headerBar
                    storageSummaryCard

                    if !downloadStore.records.isEmpty {
                        searchBar
                    }

                    if downloadStore.records.isEmpty {
                        emptyStateCard
                    } else if filteredRecords.isEmpty {
                        Text("没有找到匹配的下载记录")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 50)
                    } else {
                        LazyVStack(spacing: 12) {
                            ForEach(filteredRecords) { record in
                                downloadRecordRow(record)
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 108)
            }
            .scrollIndicators(.hidden)
            .background(FolioTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .onReceive(refreshPublisher) {
                withAnimation(.easeOut(duration: 0.25)) {
                    scrollProxy.scrollTo("DOWNLOADS_TOP", anchor: .top)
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
                    .presentationDetents([.height(340)])
            }
            .alert("清空下载历史", isPresented: $showClearConfirm) {
                Button("取消", role: .cancel) {}
                Button("全部删除", role: .destructive) {
                    FolioHaptics.medium()
                    withAnimation {
                        downloadStore.clearAll()
                    }
                }
            } message: {
                Text("将删除所有本地保存的电子书文件及历史记录，此操作不可撤销。")
            }
        }
    }

    private var headerBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("下载历史")
                    .font(.system(size: 32, weight: .bold, design: .serif))
                Text("下载与分享的书籍均自动保存在本地")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !downloadStore.records.isEmpty {
                Button {
                    showClearConfirm = true
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.red)
                        .frame(width: 36, height: 36)
                        .liquidGlassCapsule()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空全部")
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
    }

    private var storageSummaryCard: some View {
        VStack(spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("本地保存配额")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text("\(downloadStore.records.count)")
                            .font(.system(.title2, design: .rounded, weight: .bold))
                        Text("/ \(downloadStore.maxHistoryCount) 本")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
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
                Text("超出数量上限时，自动清理最早保存的书籍")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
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

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("筛选下载记录…", text: $searchText)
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
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .liquidGlassCapsule()
        .padding(.horizontal, 20)
    }

    private func downloadRecordRow(_ record: DownloadRecord) -> some View {
        HStack(spacing: 14) {
            Group {
                if appState.isAuthenticated {
                    NavigationLink(value: AppRoute.bookDetail(record.bookId)) {
                        recordInfoContent(record)
                    }
                    .buttonStyle(.plain)
                } else {
                    recordInfoContent(record)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(spacing: 8) {
                Button {
                    FolioHaptics.medium()
                    downloadStore.markShared(record)
                    shareURL = downloadStore.localFileURL(for: record)
                    showShareSheet = true
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(FolioTheme.accent)
                        .frame(width: 36, height: 36)
                        .liquidGlassCapsule()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("分享 \(record.title)")

                Button {
                    FolioHaptics.medium()
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                        downloadStore.delete(record)
                    }
                } label: {
                    Image(systemName: "trash")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red.opacity(0.85))
                        .frame(width: 36, height: 32)
                        .liquidGlassCapsule()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("删除 \(record.title)")
            }
        }
        .padding(14)
        .liquidGlassCard(cornerRadius: 20, padding: 0)
        .contextMenu {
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

            Button {
                downloadStore.markShared(record)
                shareURL = downloadStore.localFileURL(for: record)
                showShareSheet = true
            } label: {
                Label("分享电子书", systemImage: "square.and.arrow.up")
            }

            Button(role: .destructive) {
                withAnimation {
                    downloadStore.delete(record)
                }
            } label: {
                Label("从历史与本地删除", systemImage: "trash")
            }
        }
    }

    private func recordInfoContent(_ record: DownloadRecord) -> some View {
        HStack(spacing: 14) {
            BookCoverView(
                coverPath: nil,
                title: record.title,
                author: record.authors,
                cornerRadius: 8,
                alignment: .center,
                localFallbackImage: downloadStore.localCoverImage(for: record)
            )
            .frame(width: 56, height: 84)

            VStack(alignment: .leading, spacing: 5) {
                Text(record.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                Text(record.authors)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    FormatBadgePill(text: record.format.uppercased())

                    Text(record.formattedSize)
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    Text("·")
                        .foregroundStyle(.tertiary)

                    Label(record.actionKind.label, systemImage: record.actionKind.systemImage)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Text(record.formattedDate)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var emptyStateCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "arrow.down.doc")
                .font(.system(size: 42))
                .foregroundStyle(FolioTheme.accent.opacity(0.8))
            Text("还没有下载记录")
                .font(.headline)
            Text("在任意书籍详情页点击「下载」或「分享」，书籍都会自动保存在这里，方便随时离线分享与管理。")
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

// MARK: - Max History Count Sheet

struct HistoryLimitSheet: View {
    @EnvironmentObject private var downloadStore: DownloadHistoryStore
    @Environment(\.dismiss) private var dismiss

    private let presets = [10, 20, 30, 50, 100, 200]

    var body: some View {
        NavigationStack {
            VStack(spacing: 22) {
                VStack(spacing: 6) {
                    Text("\(downloadStore.maxHistoryCount) 本")
                        .font(.system(size: 40, weight: .bold, design: .rounded))
                        .foregroundStyle(FolioTheme.accent)
                    Text("超过此数量时，将自动删除最早保存的书籍与本地文件")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 8)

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
            .navigationTitle("保存书籍数量上限")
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
