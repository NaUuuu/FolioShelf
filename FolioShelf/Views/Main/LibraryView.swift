import Combine
import SwiftUI

struct LibraryView: View {
    let refreshPublisher: PassthroughSubject<Void, Never>

    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var routeManager: NetworkRouteManager
    @Environment(\.colorScheme) private var colorScheme

    @State private var books: [BookSummary] = []
    @State private var totalCount: Int = 0
    @State private var currentPage: Int = 1
    @State private var isLoading: Bool = false
    @State private var isLoadingMore: Bool = false
    @State private var hasMore: Bool = true
    @State private var errorMessage: String?

    @State private var selectedFilter: BookFilterOption = .all
    @State private var selectedSort: BookSortOption = .newest
    @AppStorage("folioshelf.library.isGrid") private var isGridView: Bool = true

    private let gridColumns = [
        GridItem(.flexible(), spacing: 14, alignment: .top),
        GridItem(.flexible(), spacing: 14, alignment: .top),
        GridItem(.flexible(), spacing: 14, alignment: .top)
    ]

    var body: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    Color.clear.frame(height: 1).id("LIBRARY_TOP")
                    headerBar
                    categoryStrip
                    filterAndSortBar

                    if let errorMessage, books.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.title2)
                                .foregroundStyle(.orange)
                            Text(errorMessage)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Button("重新加载") {
                                Task { await reloadBooks(forceRefresh: true) }
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .liquidGlassCapsule(isSelected: true)
                        }
                        .frame(maxWidth: .infinity)
                        .liquidGlassCard(cornerRadius: 22, padding: 24)
                        .padding(.horizontal, 20)
                    } else if isLoading && books.isEmpty {
                        ProgressView("加载书库中…")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 70)
                    } else if books.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "books.vertical")
                                .font(.system(size: 38))
                                .foregroundStyle(.secondary)
                            Text("当前筛选下暂无书籍")
                                .font(.headline)
                            Text("尝试切换其他筛选条件或分类")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 70)
                    } else {
                        if isGridView {
                            LazyVGrid(columns: gridColumns, spacing: 18) {
                                ForEach(books) { book in
                                    NavigationLink(value: AppRoute.bookDetail(book.id)) {
                                        CompactBookCard(
                                            book: book,
                                            badgeText: book.series.map { s in
                                                s + (book.seriesIndexFormatted.map { " \($0)" } ?? "")
                                            }
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .onAppear {
                                        loadMoreIfNeeded(current: book)
                                    }
                                }
                            }
                            .padding(.horizontal, 20)
                        } else {
                            LazyVStack(spacing: 10) {
                                ForEach(books) { book in
                                    NavigationLink(value: AppRoute.bookDetail(book.id)) {
                                        BookListRow(book: book)
                                    }
                                    .buttonStyle(.plain)
                                    .onAppear {
                                        loadMoreIfNeeded(current: book)
                                    }
                                }
                            }
                            .padding(.horizontal, 20)
                        }

                        if isLoadingMore {
                            HStack {
                                Spacer()
                                ProgressView()
                                Spacer()
                            }
                            .padding(.vertical, 16)
                        }
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 108)
            }
            .scrollIndicators(.hidden)
            .background(FolioTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .refreshable {
                await reloadBooks(forceRefresh: true)
            }
            .onReceive(refreshPublisher) {
                withAnimation(.easeOut(duration: 0.25)) {
                    scrollProxy.scrollTo("LIBRARY_TOP", anchor: .top)
                }
                Task { await reloadBooks(forceRefresh: true) }
            }
            .task(id: appState.libraryRefreshToken) {
                if books.isEmpty {
                    await reloadBooks(forceRefresh: false)
                }
            }
            .onChange(of: selectedFilter) { _, _ in
                Task { await reloadBooks(forceRefresh: false) }
            }
            .onChange(of: selectedSort) { _, _ in
                Task { await reloadBooks(forceRefresh: false) }
            }
        }
    }

    private var headerBar: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text("书库")
                    .font(.system(size: 32, weight: .bold, design: .serif))
                Text(totalCount > 0 ? "共 \(totalCount) 本藏书" : "分类浏览与排序")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            RouteStatusPill(routeManager: routeManager) {
                Task {
                    await appState.switchNetworkRouteAndRefresh()
                    await reloadBooks(forceRefresh: true)
                }
            }
            if routeManager.activeRoute.isLAN {
                Button {
                    FolioHaptics.light()
                    appState.openImportSheet()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(FolioTheme.accent)
                        .frame(width: 36, height: 36)
                        .liquidGlassCapsule()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("新增书籍")
            }
            Button {
                FolioHaptics.light()
                appState.openSettings()
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.primary)
                    .frame(width: 36, height: 36)
                    .liquidGlassCapsule()
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
    }

    private var categoryStrip: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("分类浏览")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(BrowseCategoryKind.allCases) { kind in
                        NavigationLink(value: AppRoute.category(kind)) {
                            HStack(spacing: 6) {
                                Image(systemName: kind.systemImage)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(FolioTheme.accent)
                                Text(kind.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .padding(.horizontal, 13)
                            .padding(.vertical, 9)
                            .liquidGlassCapsule()
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 4)
            }
        }
    }

    private var filterAndSortBar: some View {
        VStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(BookFilterOption.allCases) { option in
                        let selected = selectedFilter == option
                        Button {
                            FolioHaptics.light()
                            selectedFilter = option
                        } label: {
                            Text(option.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(selected ? .white : .primary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 7)
                                .liquidGlassCapsule(isSelected: selected)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 3)
            }

            HStack(spacing: 10) {
                Menu {
                    ForEach(BookSortOption.allCases) { option in
                        Button {
                            FolioHaptics.light()
                            selectedSort = option
                        } label: {
                            HStack {
                                Text(option.title)
                                if selectedSort == option {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(FolioTheme.accent)
                        Text(selectedSort.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .liquidGlassCapsule()
                }
                .disabled(selectedFilter == .hot)

                Spacer()

                Button {
                    FolioHaptics.light()
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        isGridView.toggle()
                    }
                } label: {
                    Image(systemName: isGridView ? "list.bullet" : "square.grid.3x3")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 34, height: 32)
                        .liquidGlassCapsule()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isGridView ? "切换列表视图" : "切换网格视图")
            }
            .padding(.horizontal, 20)
        }
    }

    private func reloadBooks(forceRefresh: Bool) async {
        isLoading = true
        errorMessage = nil
        currentPage = 1
        hasMore = true
        defer { isLoading = false }

        do {
            let resp = try await appState.api.fetchBooks(
                page: 1,
                perPage: 30,
                sort: selectedSort,
                filter: selectedFilter.queryValue,
                forceRefresh: forceRefresh
            )
            books = resp.items
            totalCount = resp.total
            hasMore = books.count < resp.total && !resp.items.isEmpty
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadMoreIfNeeded(current book: BookSummary) {
        guard hasMore, !isLoading, !isLoadingMore else { return }
        guard let idx = books.firstIndex(where: { $0.id == book.id }),
              idx >= books.count - 6 else { return }

        Task {
            isLoadingMore = true
            defer { isLoadingMore = false }
            let nextPage = currentPage + 1
            if let resp = try? await appState.api.fetchBooks(
                page: nextPage,
                perPage: 30,
                sort: selectedSort,
                filter: selectedFilter.queryValue
            ) {
                let existing = Set(books.map(\.id))
                let fresh = resp.items.filter { !existing.contains($0.id) }
                books.append(contentsOf: fresh)
                currentPage = nextPage
                totalCount = resp.total
                hasMore = books.count < resp.total && !fresh.isEmpty
            } else {
                hasMore = false
            }
        }
    }
}
