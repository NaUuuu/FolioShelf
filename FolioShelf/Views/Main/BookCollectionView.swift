import SwiftUI

struct BookCollectionView: View {
    let query: BookCollectionQuery

    @EnvironmentObject private var appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    @State private var books: [BookSummary] = []
    @State private var totalCount: Int = 0
    @State private var currentPage: Int = 1
    @State private var hasMore: Bool = true
    @State private var isLoading: Bool = false
    @State private var isLoadingMore: Bool = false
    @State private var errorMessage: String?

    @State private var selectedSort: BookSortOption
    @AppStorage("folioshelf.library.isGrid") private var isGridView: Bool = true

    private let gridColumns = [
        GridItem(.flexible(), spacing: 14, alignment: .top),
        GridItem(.flexible(), spacing: 14, alignment: .top),
        GridItem(.flexible(), spacing: 14, alignment: .top)
    ]

    init(query: BookCollectionQuery) {
        self.query = query
        _selectedSort = State(initialValue: query.defaultSort)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                controlBar

                if let errorMessage, books.isEmpty {
                    VStack(spacing: 12) {
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Button("重试") {
                            Task { await reload(forceRefresh: true) }
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .liquidGlassCapsule(isSelected: true)
                    }
                    .frame(maxWidth: .infinity)
                    .liquidGlassCard(cornerRadius: 20, padding: 24)
                    .padding(.horizontal, 20)
                } else if isLoading && books.isEmpty {
                    ProgressView("加载书籍中…")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 70)
                } else if books.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "book.closed")
                            .font(.system(size: 36))
                            .foregroundStyle(.secondary)
                        Text("暂无书籍")
                            .font(.headline)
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
                                        badgeText: query.seriesId != nil
                                            ? book.seriesIndexFormatted
                                            : book.series.map { s in
                                                s + (book.seriesIndexFormatted.map { " \($0)" } ?? "")
                                            }
                                    )
                                }
                                .buttonStyle(.plain)
                                .onAppear { loadMoreIfNeeded(book) }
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
                                .onAppear { loadMoreIfNeeded(book) }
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
            .padding(.top, 8)
            .padding(.bottom, 108)
        }
        .background(FolioTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
        .navigationTitle(query.title)
        .navigationBarTitleDisplayMode(.large)
        .refreshable {
            await reload(forceRefresh: true)
        }
        .task {
            if books.isEmpty {
                await reload(forceRefresh: false)
            }
        }
        .onChange(of: selectedSort) { _, _ in
            Task { await reload(forceRefresh: false) }
        }
    }

    private var controlBar: some View {
        HStack(spacing: 10) {
            if query.filter != "hot" {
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
            }

            if totalCount > 0 {
                Text("\(totalCount) 本")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }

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
        }
        .padding(.horizontal, 20)
    }

    private func fetchPage(_ page: Int, forceRefresh: Bool) async throws -> BookListResponse {
        if let shelfId = query.shelfId {
            return try await appState.api.fetchShelfBooks(shelfId: shelfId, page: page, perPage: 30, sort: selectedSort.rawValue, forceRefresh: forceRefresh)
        }
        if let magicId = query.magicShelfId {
            return try await appState.api.fetchMagicShelfBooks(shelfId: magicId, page: page, perPage: 30, sort: selectedSort, forceRefresh: forceRefresh)
        }
        return try await appState.api.fetchBooks(
            page: page,
            perPage: 30,
            sort: selectedSort,
            filter: query.filter,
            authorId: query.authorId,
            seriesId: query.seriesId,
            tagId: query.tagId,
            publisherId: query.publisherId,
            languageCode: query.languageCode,
            ratingId: query.ratingId,
            format: query.format,
            forceRefresh: forceRefresh
        )
    }

    private func reload(forceRefresh: Bool) async {
        isLoading = true
        errorMessage = nil
        currentPage = 1
        hasMore = true
        defer { isLoading = false }

        do {
            let resp = try await fetchPage(1, forceRefresh: forceRefresh)
            books = resp.items
            totalCount = resp.total
            hasMore = books.count < resp.total && !resp.items.isEmpty
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadMoreIfNeeded(_ book: BookSummary) {
        guard hasMore, !isLoading, !isLoadingMore else { return }
        guard let idx = books.firstIndex(where: { $0.id == book.id }),
              idx >= books.count - 6 else { return }

        Task {
            isLoadingMore = true
            defer { isLoadingMore = false }
            let nextPage = currentPage + 1
            if let resp = try? await fetchPage(nextPage, forceRefresh: false) {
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
