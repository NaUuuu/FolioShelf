import Combine
import SwiftUI

struct DiscoverView: View {
    let refreshPublisher: PassthroughSubject<Void, Never>

    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var routeManager: NetworkRouteManager
    @Environment(\.colorScheme) private var colorScheme

    @AppStorage("folioshelf.discover.count.v2") private var discoverCount: Int = 4

    @State private var discoverBooks: [BookSummary] = []
    @State private var recentBooks: [BookSummary] = []
    @State private var hotBooks: [BookSummary] = []
    @State private var ratedBooks: [BookSummary] = []
    @State private var pubNewBooks: [BookSummary] = []
    @State private var magicShelves: [MagicShelfItem] = []
    @State private var userShelves: [ShelfItem] = []

    @State private var isLoading: Bool = false
    @State private var isShuffling: Bool = false
    @State private var showDiscoverCountSheet: Bool = false
    @State private var errorMessage: String?

    private var effectiveDiscoverCount: Int {
        max(1, min(60, discoverCount))
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 26) {
                    Color.clear.frame(height: 1).id("DISCOVER_TOP")
                    headerBar

                    if let errorMessage, discoverBooks.isEmpty && recentBooks.isEmpty {
                        errorCard(message: errorMessage)
                    } else if isLoading && discoverBooks.isEmpty && recentBooks.isEmpty {
                        loadingPlaceholder
                    } else {
                        if !discoverBooks.isEmpty {
                            discoverHeroSection
                        }

                        if !magicShelves.isEmpty || !userShelves.isEmpty {
                            shelvesSection
                        }

                        if !recentBooks.isEmpty {
                            horizontalBookShelf(
                                title: "最新入库",
                                subtitle: "刚刚加入书库的新书",
                                books: recentBooks,
                                collection: BookCollectionQuery(
                                    title: "最新入库",
                                    defaultSort: .newest
                                )
                            )
                        }

                        if !hotBooks.isEmpty {
                            horizontalBookShelf(
                                title: "热门阅读",
                                subtitle: "下载与关注度最高的书籍",
                                books: hotBooks,
                                collection: BookCollectionQuery(
                                    title: "热门阅读",
                                    defaultSort: .newest,
                                    filter: "hot"
                                )
                            )
                        }

                        if !ratedBooks.isEmpty {
                            horizontalBookShelf(
                                title: "高分佳作",
                                subtitle: "值得收藏的高评分书籍",
                                books: ratedBooks,
                                collection: BookCollectionQuery(
                                    title: "高分佳作",
                                    defaultSort: .ratingDesc
                                )
                            )
                        }

                        if !pubNewBooks.isEmpty {
                            horizontalBookShelf(
                                title: "近期出版",
                                subtitle: "按出版日期由新到旧",
                                books: pubNewBooks,
                                collection: BookCollectionQuery(
                                    title: "近期出版",
                                    defaultSort: .pubNewest
                                )
                            )
                        }
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 108)
            }
            .scrollIndicators(.hidden)
            .background(FolioTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)
            .refreshable {
                await loadAll(forceRefresh: true)
            }
            .onReceive(refreshPublisher) {
                withAnimation(.easeOut(duration: 0.25)) {
                    scrollProxy.scrollTo("DISCOVER_TOP", anchor: .top)
                }
                Task { await loadAll(forceRefresh: true) }
            }
            .onChange(of: discoverCount) { _, _ in
                Task { await shuffleDiscover() }
            }
            .sheet(isPresented: $showDiscoverCountSheet) {
                CountPickerSheet(
                    title: "灵感漫游数量",
                    subtitle: "设置每次「灵感漫游」随机挑选的书籍数量",
                    unit: "本",
                    range: 1...60,
                    presets: [2, 4, 6, 8, 12, 20],
                    count: $discoverCount
                )
                .presentationDetents([.height(340)])
            }
            .task(id: appState.libraryRefreshToken) {
                await loadAll(forceRefresh: false)
            }
        }
    }

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("发现")
                    .font(.system(size: 32, weight: .bold, design: .serif))
                    .foregroundStyle(.primary)
                Text(appState.libraryDisplayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            RouteStatusPill(routeManager: routeManager) {
                Task {
                    await appState.switchNetworkRouteAndRefresh()
                    await loadAll(forceRefresh: true)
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
            .accessibilityLabel("设置")
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
    }

    private var discoverHeroSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("灵感漫游")
                        .font(.system(.title3, design: .serif, weight: .bold))
                        .foregroundStyle(.primary)
                    Text("每次随机精选 \(effectiveDiscoverCount) 本未读好书与系列下一卷")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    FolioHaptics.light()
                    showDiscoverCountSheet = true
                } label: {
                    HStack(spacing: 3) {
                        Text("\(effectiveDiscoverCount)本")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .bold))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .liquidGlassCapsule()
                }
                .buttonStyle(.plain)

                Button {
                    FolioHaptics.medium()
                    Task { await shuffleDiscover() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "shuffle")
                            .font(.caption.weight(.semibold))
                        Text(isShuffling ? "刷新中" : "换一批")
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
            .padding(.horizontal, 20)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(discoverBooks) { book in
                        NavigationLink(value: AppRoute.bookDetail(book.id)) {
                            HeroDiscoverCard(book: book)
                                .frame(width: 322)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 4)
            }
        }
    }

    private var shelvesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            ShelfSectionHeader(title: "书架精选", subtitle: "智能书架与个人合集")

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(magicShelves) { shelf in
                        NavigationLink(
                            value: AppRoute.collection(
                                BookCollectionQuery(
                                    title: shelf.name,
                                    subtitle: "智能书架",
                                    defaultSort: .newest,
                                    magicShelfId: shelf.id
                                )
                            )
                        ) {
                            HStack(spacing: 7) {
                                Text(shelf.icon)
                                    .font(.body)
                                Text(shelf.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .liquidGlassCapsule()
                        }
                        .buttonStyle(.plain)
                        .copyableText(shelf.name, label: "书架名")
                    }

                    ForEach(userShelves) { shelf in
                        NavigationLink(
                            value: AppRoute.collection(
                                BookCollectionQuery(
                                    title: shelf.name,
                                    subtitle: "\(shelf.count) 本书",
                                    defaultSort: .newest,
                                    shelfId: shelf.id
                                )
                            )
                        ) {
                            HStack(spacing: 7) {
                                Image(systemName: "tray.full.fill")
                                    .font(.caption)
                                    .foregroundStyle(FolioTheme.accent)
                                Text(shelf.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                Text("\(shelf.count)")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .liquidGlassCapsule()
                        }
                        .buttonStyle(.plain)
                        .copyableText(shelf.name, label: "书架名")
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 4)
            }
        }
    }

    private func horizontalBookShelf(
        title: String,
        subtitle: String,
        books: [BookSummary],
        collection: BookCollectionQuery
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(.title3, design: .serif, weight: .bold))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                NavigationLink(value: AppRoute.collection(collection)) {
                    Text("查看全部")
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
                    ForEach(books) { book in
                        NavigationLink(value: AppRoute.bookDetail(book.id)) {
                            CompactBookCard(
                                book: book,
                                badgeText: book.series.map { s in
                                    s + (book.seriesIndexFormatted.map { " \($0)" } ?? "")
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

    private var loadingPlaceholder: some View {
        VStack(spacing: 16) {
            ProgressView()
                .controlSize(.large)
            Text("正在加载书库精选…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 80)
    }

    private func errorCard(message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 36))
                .foregroundStyle(.orange)
            Text("无法加载发现内容")
                .font(.headline)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 12) {
                Button("重试连接") {
                    Task {
                        await appState.switchNetworkRouteAndRefresh()
                        await loadAll(forceRefresh: true)
                    }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .liquidGlassCapsule(isSelected: true)

                Button("服务器设置") {
                    appState.openSettings()
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .liquidGlassCapsule()
            }
        }
        .frame(maxWidth: .infinity)
        .liquidGlassCard(cornerRadius: 24, padding: 24)
        .padding(.horizontal, 20)
        .padding(.top, 24)
    }

    private func loadAll(forceRefresh: Bool) async {
        if isLoading && !forceRefresh { return }
        if !forceRefresh && !recentBooks.isEmpty { return }

        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        async let discTask = try? appState.api.fetchBooks(page: 1, perPage: effectiveDiscoverCount, filter: "discover", forceRefresh: forceRefresh)
        async let recentTask = try? appState.api.fetchBooks(page: 1, perPage: 15, sort: .newest, forceRefresh: forceRefresh)
        async let hotTask = try? appState.api.fetchBooks(page: 1, perPage: 15, filter: "hot", forceRefresh: forceRefresh)
        async let ratedTask = try? appState.api.fetchBooks(page: 1, perPage: 15, sort: .ratingDesc, forceRefresh: forceRefresh)
        async let pubTask = try? appState.api.fetchBooks(page: 1, perPage: 15, sort: .pubNewest, forceRefresh: forceRefresh)
        async let magicTask = try? appState.api.fetchMagicShelves(forceRefresh: forceRefresh)
        async let shelvesTask = try? appState.api.fetchShelves(forceRefresh: forceRefresh)

        let (disc, recent, hot, rated, pub, magic, shelves) = await (
            discTask, recentTask, hotTask, ratedTask, pubTask, magicTask, shelvesTask
        )

        if recent == nil && disc == nil {
            errorMessage = routeManager.lastDiagnosticMessage ?? "服务器暂时不可达，请检查局域网或外网设置"
            return
        }

        discoverBooks = disc?.items ?? []
        recentBooks = recent?.items ?? []
        hotBooks = hot?.items ?? []
        ratedBooks = (rated?.items ?? []).filter { ($0.personalRating ?? 0) > 0 || !($0.tags.isEmpty) }.prefix(15).map { $0 }
        pubNewBooks = pub?.items ?? []
        magicShelves = magic ?? []
        userShelves = shelves ?? []
    }

    private func shuffleDiscover() async {
        guard !isShuffling else { return }
        isShuffling = true
        defer { isShuffling = false }
        if let resp = try? await appState.api.fetchBooks(page: 1, perPage: effectiveDiscoverCount, filter: "discover", forceRefresh: true) {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.82)) {
                discoverBooks = resp.items
            }
        }
    }
}
