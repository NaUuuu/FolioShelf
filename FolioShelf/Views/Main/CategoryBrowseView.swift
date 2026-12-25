import SwiftUI

private struct CategoryIndexSection: Identifiable {
    let key: String
    let items: [BrowseEntity]
    var id: String { key }
}

struct CategoryBrowseView: View {
    let kind: BrowseCategoryKind

    @EnvironmentObject private var appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    @State private var entities: [BrowseEntity] = []
    @State private var shelves: [ShelfItem] = []
    @State private var magicShelves: [MagicShelfItem] = []
    @State private var searchText: String = ""
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?

    // Random pick state
    @State private var randomPickedEntity: BrowseEntity?
    @State private var randomPickedShelf: ShelfItem?
    @State private var randomPickedMagicShelf: MagicShelfItem?

    // Scrubbing index bar state
    @State private var activeScrubKey: String?

    private var filteredEntities: [BrowseEntity] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return entities }
        return entities.filter { $0.name.lowercased().contains(q) }
    }

    private var supportsSectionIndex: Bool {
        switch kind {
        case .authors, .series, .tags, .publishers, .languages:
            return true
        case .formats, .ratings, .shelves, .magicShelves:
            return false
        }
    }

    private var groupedSections: [CategoryIndexSection] {
        guard supportsSectionIndex else { return [] }
        var buckets: [String: [BrowseEntity]] = [:]
        for item in filteredEntities {
            let key = IndexSectionClassifier.sectionKey(for: item.name)
            buckets[key, default: []].append(item)
        }
        let sortedKeys = buckets.keys.sorted { lhs, rhs in
            let r1 = IndexSectionClassifier.sortOrderRank(for: lhs)
            let r2 = IndexSectionClassifier.sortOrderRank(for: rhs)
            if r1 != r2 { return r1 < r2 }
            return lhs < rhs
        }
        return sortedKeys.map { key in
            CategoryIndexSection(key: key, items: buckets[key] ?? [])
        }
    }

    private var hasAnyItems: Bool {
        switch kind {
        case .shelves: return !shelves.isEmpty
        case .magicShelves: return !magicShelves.isEmpty
        default: return !filteredEntities.isEmpty
        }
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
            ZStack(alignment: .trailing) {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        if kind != .shelves && kind != .magicShelves {
                            searchAndRandomBar
                        } else if hasAnyItems {
                            randomOnlyBar
                        }

                        randomSpotlightCard

                        if let errorMessage, !hasAnyItems {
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
                            .liquidGlassCard(cornerRadius: 20, padding: 20)
                            .padding(.horizontal, 20)
                        } else if isLoading && !hasAnyItems {
                            ProgressView("正在加载\(kind.title)…")
                                .padding(.vertical, 60)
                        } else {
                            switch kind {
                            case .shelves:
                                shelvesList
                            case .magicShelves:
                                magicShelvesList
                            default:
                                if supportsSectionIndex && groupedSections.count > 1 {
                                    indexedEntitiesList
                                } else if kind == .series {
                                    flatSeriesList(filteredEntities)
                                } else {
                                    flatGenericList(filteredEntities)
                                }
                            }
                        }
                    }
                    .padding(.top, 8)
                    .padding(.trailing, shouldShowIndexBar ? 26 : 0)
                    .padding(.bottom, 108)
                }
                .scrollIndicators(.hidden)

                // Multilingual vertical index scrubbing bar (Pinyin / English / Kana / Hangul / #)
                if shouldShowIndexBar {
                    indexScrubBar(scrollProxy: scrollProxy)
                }

                // Floating center glass magnifier bubble while dragging the index bar
                if let activeScrubKey {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Text(activeScrubKey)
                                .font(.system(size: 38, weight: .bold, design: .rounded))
                                .foregroundStyle(FolioTheme.accent)
                                .frame(width: 78, height: 78)
                                .liquidGlassCard(cornerRadius: 22, padding: 0)
                            Spacer()
                        }
                        Spacer()
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .scale(scale: 0.88)))
                }
            }
            .background(FolioTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
            .navigationTitle(kind.title)
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                if hasAnyItems {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            pickRandomItem()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "dice.fill")
                                    .font(.caption.weight(.semibold))
                                Text("随机")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(FolioTheme.accent)
                        }
                    }
                }
            }
            .refreshable {
                await reload(forceRefresh: true)
            }
            .task {
                if entities.isEmpty && shelves.isEmpty && magicShelves.isEmpty {
                    await reload(forceRefresh: false)
                }
            }
        }
    }

    private var shouldShowIndexBar: Bool {
        supportsSectionIndex && groupedSections.count > 2
    }

    // MARK: - Search + Random Pick Bar

    private var searchAndRandomBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("筛选\(kind.title)（共 \(entities.count) 项）…", text: $searchText)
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

            if hasAnyItems {
                Button {
                    pickRandomItem()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "dice.fill")
                            .font(.caption.weight(.semibold))
                        Text("随机")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 10)
                    .liquidGlassCapsule(isSelected: true)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 20)
    }

    private var randomOnlyBar: some View {
        HStack {
            Text("共 \(kind == .shelves ? shelves.count : magicShelves.count) 个书架")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                pickRandomItem()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "dice.fill")
                        .font(.caption.weight(.semibold))
                    Text("随机抽一个")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .liquidGlassCapsule(isSelected: true)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
    }

    // MARK: - Random Pick Spotlight Card

    @ViewBuilder
    private var randomSpotlightCard: some View {
        if let picked = randomPickedEntity {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("随机抽中", systemImage: "sparkles")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(FolioTheme.accent)
                    Spacer()
                    Button {
                        withAnimation(.easeOut(duration: 0.2)) {
                            randomPickedEntity = nil
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 12) {
                    if kind == .series {
                        BookCoverView(
                            coverPath: picked.coverUrl,
                            title: picked.name,
                            author: "",
                            cornerRadius: 8,
                            alignment: .center
                        )
                        .frame(width: 44, height: 66)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(picked.name)
                            .font(.system(.headline, design: .serif, weight: .bold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        Text("\(kind.title) · 共 \(picked.count) 本书")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                HStack(spacing: 10) {
                    NavigationLink(value: AppRoute.collection(queryFor(picked))) {
                        HStack(spacing: 5) {
                            Image(systemName: "book.pages.fill")
                            Text("立即查看")
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .liquidGlassCapsule(isSelected: true)
                    }
                    .buttonStyle(.plain)

                    Button {
                        pickRandomItem()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "dice.fill")
                            Text("再抽一个")
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .liquidGlassCapsule()
                    }
                    .buttonStyle(.plain)
                }
            }
            .liquidGlassCard(cornerRadius: 20, padding: 14)
            .padding(.horizontal, 20)
            .transition(.move(edge: .top).combined(with: .opacity))
        } else if let shelf = randomPickedShelf {
            randomShelfBanner(
                title: shelf.name,
                subtitle: "\(shelf.count) 本书",
                route: .collection(BookCollectionQuery(title: shelf.name, subtitle: "\(shelf.count) 本书", defaultSort: .newest, shelfId: shelf.id))
            )
        } else if let magic = randomPickedMagicShelf {
            randomShelfBanner(
                title: "\(magic.icon) \(magic.name)",
                subtitle: "智能书架",
                route: .collection(BookCollectionQuery(title: magic.name, subtitle: "智能书架", defaultSort: .newest, magicShelfId: magic.id))
            )
        }
    }

    private func randomShelfBanner(title: String, subtitle: String, route: AppRoute) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("随机抽中", systemImage: "sparkles")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(FolioTheme.accent)
                Spacer()
                Button {
                    withAnimation {
                        randomPickedShelf = nil
                        randomPickedMagicShelf = nil
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            Text(title)
                .font(.system(.headline, design: .serif, weight: .bold))
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                NavigationLink(value: route) {
                    Text("立即查看")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .liquidGlassCapsule(isSelected: true)
                }
                .buttonStyle(.plain)
                Button {
                    pickRandomItem()
                } label: {
                    Text("再抽一个")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .liquidGlassCapsule()
                }
                .buttonStyle(.plain)
            }
        }
        .liquidGlassCard(cornerRadius: 20, padding: 14)
        .padding(.horizontal, 20)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    // MARK: - Indexed Entities List

    private var indexedEntitiesList: some View {
        LazyVStack(alignment: .leading, spacing: 14) {
            ForEach(groupedSections) { section in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(section.key)
                            .font(.system(.subheadline, design: .rounded, weight: .bold))
                            .foregroundStyle(FolioTheme.accent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(FolioTheme.accent.opacity(0.13)))
                        Text("\(section.items.count) 项")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 20)
                    .id("SECTION_\(section.key)")

                    if kind == .series {
                        flatSeriesList(section.items)
                    } else {
                        flatGenericList(section.items)
                    }
                }
            }
        }
    }

    private func flatSeriesList(_ list: [BrowseEntity]) -> some View {
        LazyVStack(spacing: 9) {
            ForEach(list) { entity in
                NavigationLink(value: AppRoute.collection(queryFor(entity))) {
                    HStack(spacing: 12) {
                        BookCoverView(
                            coverPath: entity.coverUrl,
                            title: entity.name,
                            author: "",
                            cornerRadius: 7,
                            alignment: .center
                        )
                        .frame(width: 42, height: 63)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(entity.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Text("\(entity.count) 本书")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(11)
                    .liquidGlassCard(cornerRadius: 16, padding: 0)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 20)
    }

    private func flatGenericList(_ list: [BrowseEntity]) -> some View {
        LazyVStack(spacing: 8) {
            ForEach(list) { entity in
                NavigationLink(value: AppRoute.collection(queryFor(entity))) {
                    HStack(spacing: 12) {
                        Image(systemName: kind.systemImage)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(FolioTheme.accent)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(FolioTheme.accent.opacity(0.13)))

                        Text(entity.name)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        Spacer()

                        Text("\(entity.count)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(Capsule().fill(Color.secondary.opacity(0.11)))

                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 13)
                    .padding(.vertical, 11)
                    .liquidGlassCard(cornerRadius: 15, padding: 0)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 20)
    }

    // MARK: - Vertical Multilingual Scrubbing Bar

    private func indexScrubBar(scrollProxy: ScrollViewProxy) -> some View {
        let keys = groupedSections.map(\.key)
        return GeometryReader { geo in
            let height = geo.size.height
            let itemCount = max(1, keys.count)
            VStack(spacing: 0) {
                ForEach(keys, id: \.self) { key in
                    Text(key)
                        .font(.system(size: keys.count > 26 ? 9.5 : 10.5, weight: activeScrubKey == key ? .heavy : .semibold, design: .rounded))
                        .foregroundStyle(activeScrubKey == key ? FolioTheme.accent : .secondary)
                        .frame(width: 22, height: max(12, min(20, height / CGFloat(itemCount))))
                        .scaleEffect(activeScrubKey == key ? 1.25 : 1.0)
                }
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 2)
            .background(
                Capsule(style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(FolioTheme.borderGradient(for: colorScheme), lineWidth: 0.5)
                    )
            )
            .frame(maxHeight: .infinity, alignment: .center)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let totalH = CGFloat(keys.count) * max(12, min(20, height / CGFloat(itemCount)))
                        let topOffset = max(0, (height - totalH) / 2.0)
                        let relativeY = value.location.y - topOffset
                        let ratio = min(max(0, relativeY / max(1, totalH)), 0.999)
                        let idx = Int(ratio * CGFloat(keys.count))
                        guard idx >= 0 && idx < keys.count else { return }
                        let key = keys[idx]
                        if activeScrubKey != key {
                            activeScrubKey = key
                            FolioHaptics.selection()
                            scrollProxy.scrollTo("SECTION_\(key)", anchor: .top)
                        }
                    }
                    .onEnded { _ in
                        withAnimation(.easeOut(duration: 0.2)) {
                            activeScrubKey = nil
                        }
                    }
            )
        }
        .frame(width: 28)
        .padding(.vertical, 76)
        .padding(.trailing, 3)
    }

    // MARK: - Shelves Lists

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

    // MARK: - Helpers

    private func pickRandomItem() {
        FolioHaptics.medium()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
            switch kind {
            case .shelves:
                randomPickedShelf = shelves.randomElement()
            case .magicShelves:
                randomPickedMagicShelf = magicShelves.randomElement()
            default:
                let pool = filteredEntities
                if pool.count > 1, let prev = randomPickedEntity {
                    randomPickedEntity = pool.filter { $0.id != prev.id }.randomElement() ?? pool.randomElement()
                } else {
                    randomPickedEntity = pool.randomElement()
                }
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

    private func reload(forceRefresh: Bool) async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            switch kind {
            case .shelves:
                shelves = try await appState.api.fetchShelves(forceRefresh: forceRefresh)
            case .magicShelves:
                magicShelves = try await appState.api.fetchMagicShelves(forceRefresh: forceRefresh)
            default:
                entities = try await appState.api.fetchAllBrowseEntities(kind: kind, forceRefresh: forceRefresh)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
