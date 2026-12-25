import SwiftUI

struct CategoryBrowseView: View {
    let kind: BrowseCategoryKind

    @EnvironmentObject private var appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    @State private var entities: [BrowseEntity] = []
    @State private var shelves: [ShelfItem] = []
    @State private var magicShelves: [MagicShelfItem] = []
    @State private var searchText: String = ""
    @State private var isLoading: Bool = false
    @State private var isLoadingMore: Bool = false
    @State private var nextOffset: Int? = nil
    @State private var totalCount: Int? = nil
    @State private var errorMessage: String?
    @State private var selectedCollection: BookCollectionQuery?
    @State private var searchTask: Task<Void, Never>?

    private var filteredEntities: [BrowseEntity] {
        guard !kind.supportsServerPaging else { return entities }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return entities }
        return entities.filter { $0.name.lowercased().contains(q) }
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                if kind != .shelves && kind != .magicShelves {
                    searchField
                }

                if let errorMessage, entities.isEmpty && shelves.isEmpty && magicShelves.isEmpty {
                    VStack(spacing: 12) {
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Button("重试") {
                            Task { await reload() }
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .liquidGlassCapsule(isSelected: true)
                    }
                    .frame(maxWidth: .infinity)
                    .liquidGlassCard(cornerRadius: 20, padding: 20)
                    .padding(.horizontal, 20)
                } else if isLoading && entities.isEmpty && shelves.isEmpty && magicShelves.isEmpty {
                    ProgressView("正在加载\(kind.title)…")
                        .padding(.vertical, 60)
                } else {
                    switch kind {
                    case .shelves:
                        shelvesList
                    case .magicShelves:
                        magicShelvesList
                    case .series:
                        seriesList
                    default:
                        genericEntitiesList
                    }
                }

                if isLoadingMore {
                    ProgressView()
                        .padding(.vertical, 16)
                }
            }
            .padding(.top, 10)
            .padding(.bottom, 108)
        }
        .background(FolioTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.large)
        .navigationDestination(item: $selectedCollection) { query in
            BookCollectionView(query: query)
        }
        .refreshable {
            await reload()
        }
        .task {
            if entities.isEmpty && shelves.isEmpty && magicShelves.isEmpty {
                await reload()
            }
        }
        .onChange(of: searchText) { _, newValue in
            guard kind.supportsServerPaging else { return }
            searchTask?.cancel()
            searchTask = Task {
                try? await Task.sleep(nanoseconds: 320_000_000)
                guard !Task.isCancelled else { return }
                await reload(query: newValue)
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("筛选\(kind.title)…", text: $searchText)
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

    private var seriesList: some View {
        LazyVStack(spacing: 10) {
            ForEach(filteredEntities) { entity in
                Button {
                    FolioHaptics.light()
                    selectedCollection = queryFor(entity)
                } label: {
                    HStack(spacing: 14) {
                        BookCoverView(
                            coverPath: entity.coverUrl,
                            title: entity.name,
                            author: "",
                            cornerRadius: 8
                        )
                        .frame(width: 44)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(entity.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                            Text("\(entity.count) 本书")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(12)
                    .liquidGlassCard(cornerRadius: 18, padding: 0)
                }
                .buttonStyle(.plain)
                .onAppear { loadMoreIfNeeded(entity) }
            }
        }
        .padding(.horizontal, 20)
    }

    private var genericEntitiesList: some View {
        LazyVStack(spacing: 9) {
            ForEach(filteredEntities) { entity in
                Button {
                    FolioHaptics.light()
                    selectedCollection = queryFor(entity)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: kind.systemImage)
                            .font(.subheadline)
                            .foregroundStyle(FolioTheme.accent)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(FolioTheme.accent.opacity(0.14)))

                        Text(entity.name)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        Spacer()

                        Text("\(entity.count)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.secondary.opacity(0.12)))

                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .liquidGlassCard(cornerRadius: 16, padding: 0)
                }
                .buttonStyle(.plain)
                .onAppear { loadMoreIfNeeded(entity) }
            }
        }
        .padding(.horizontal, 20)
    }

    private var shelvesList: some View {
        Group {
            if shelves.isEmpty {
                Text("暂无个人书架")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 60)
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(shelves) { shelf in
                        Button {
                            FolioHaptics.light()
                            selectedCollection = BookCollectionQuery(
                                title: shelf.name,
                                subtitle: "\(shelf.count) 本书",
                                defaultSort: .newest,
                                shelfId: shelf.id
                            )
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "tray.full.fill")
                                    .foregroundStyle(FolioTheme.accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(shelf.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(shelf.isPublic ? "公开书架 · \(shelf.count) 本" : "私有书架 · \(shelf.count) 本")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(14)
                            .liquidGlassCard(cornerRadius: 18, padding: 0)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    private var magicShelvesList: some View {
        Group {
            if magicShelves.isEmpty {
                Text("暂无智能书架")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 60)
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(magicShelves) { shelf in
                        Button {
                            FolioHaptics.light()
                            selectedCollection = BookCollectionQuery(
                                title: shelf.name,
                                subtitle: "智能书架",
                                defaultSort: .newest,
                                magicShelfId: shelf.id
                            )
                        } label: {
                            HStack(spacing: 12) {
                                Text(shelf.icon)
                                    .font(.title2)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(shelf.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(shelf.isSystem ? "系统智能规则" : "自定义智能书架")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(14)
                            .liquidGlassCard(cornerRadius: 18, padding: 0)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    private func queryFor(_ entity: BrowseEntity) -> BookCollectionQuery {
        switch kind {
        case .authors:
            return BookCollectionQuery(title: entity.name, subtitle: "作者 · \(entity.count) 本", defaultSort: .newest, authorId: entity.rawId.intValue)
        case .series:
            return BookCollectionQuery(title: entity.name, subtitle: "系列 · \(entity.count) 本", defaultSort: .seriesAZ, seriesId: entity.rawId.intValue)
        case .tags:
            return BookCollectionQuery(title: entity.name, subtitle: "标签 · \(entity.count) 本", defaultSort: .newest, tagId: entity.rawId.intValue)
        case .publishers:
            return BookCollectionQuery(title: entity.name, subtitle: "出版社 · \(entity.count) 本", defaultSort: .newest, publisherId: entity.rawId.intValue)
        case .languages:
            return BookCollectionQuery(title: entity.name, subtitle: "语言 · \(entity.count) 本", defaultSort: .newest, languageCode: entity.rawId.stringValue)
        case .formats:
            return BookCollectionQuery(title: entity.name.uppercased(), subtitle: "格式 · \(entity.count) 本", defaultSort: .newest, format: entity.rawId.stringValue)
        case .ratings:
            return BookCollectionQuery(title: entity.name, subtitle: "评分 · \(entity.count) 本", defaultSort: .newest, ratingId: entity.rawId.intValue)
        default:
            return BookCollectionQuery(title: entity.name)
        }
    }

    private func reload(query: String? = nil) async {
        isLoading = true
        errorMessage = nil
        nextOffset = nil
        defer { isLoading = false }

        do {
            switch kind {
            case .shelves:
                shelves = try await appState.api.fetchShelves()
            case .magicShelves:
                magicShelves = try await appState.api.fetchMagicShelves()
            default:
                let resp = try await appState.api.fetchBrowseEntities(
                    kind: kind,
                    query: query ?? searchText,
                    offset: 0,
                    limit: 80
                )
                entities = resp.items
                nextOffset = resp.nextOffset
                totalCount = resp.total
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadMoreIfNeeded(_ entity: BrowseEntity) {
        guard kind.supportsServerPaging,
              let offset = nextOffset,
              !isLoading, !isLoadingMore,
              let idx = entities.firstIndex(where: { $0.id == entity.id }),
              idx >= entities.count - 12 else { return }

        Task {
            isLoadingMore = true
            defer { isLoadingMore = false }
            if let resp = try? await appState.api.fetchBrowseEntities(
                kind: kind,
                query: searchText,
                offset: offset,
                limit: 80
            ) {
                let existing = Set(entities.map(\.id))
                entities.append(contentsOf: resp.items.filter { !existing.contains($0.id) })
                nextOffset = resp.nextOffset
            } else {
                nextOffset = nil
            }
        }
    }
}
