import SwiftUI

private struct CategoryIndexSection: Identifiable {
    let key: String
    let items: [BrowseEntity]
    var id: String { key }
}

private struct IndexedBrowseItem {
    let entity: BrowseEntity
    let key: String
    let lowerName: String
}

// MARK: - Isolated 120fps Vertical Index Scrubbing Bar
// Keeping activeScrubKey local to this view prevents dragging from triggering
// any body re-evaluation of the 600+ row List in CategoryBrowseView.

private struct CategoryIndexScrubBar: View {
    let keys: [String]
    let onSelectKey: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var activeKey: String?
    @State private var isDragging: Bool = false

    var body: some View {
        ZStack {
            // Centered floating magnifier bubble while scrubbing
            if isDragging, let activeKey {
                Text(activeKey)
                    .font(.system(size: 38, weight: .bold, design: .rounded))
                    .foregroundStyle(FolioTheme.accent)
                    .frame(width: 78, height: 78)
                    .background(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .fill(.ultraThinMaterial)
                            .overlay(
                                RoundedRectangle(cornerRadius: 22, style: .continuous)
                                    .strokeBorder(FolioTheme.borderGradient(for: colorScheme), lineWidth: 0.8)
                            )
                            .shadow(color: Color.black.opacity(0.14), radius: 14, x: 0, y: 6)
                    )
                    .allowsHitTesting(false)
            }

            // Right-edge vertical index pill
            HStack {
                Spacer()
                GeometryReader { geo in
                    let availableHeight = max(120, geo.size.height - 16)
                    let count = max(1, keys.count)
                    let rowHeight = max(11, min(19, availableHeight / CGFloat(count)))
                    let totalBarHeight = rowHeight * CGFloat(count) + 12

                    VStack(spacing: 0) {
                        ForEach(keys, id: \.self) { key in
                            let isCurrent = activeKey == key
                            Text(key)
                                .font(.system(size: count > 28 ? 9 : 10.5, weight: isCurrent ? .heavy : .semibold, design: .rounded))
                                .foregroundStyle(isCurrent ? FolioTheme.accent : .secondary)
                                .frame(width: 22, height: rowHeight)
                                .scaleEffect(isCurrent ? 1.25 : 1.0)
                        }
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 2)
                    .background(
                        Capsule(style: .continuous)
                            .fill(colorScheme == .dark ? Color.black.opacity(0.45) : Color.white.opacity(0.82))
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(FolioTheme.borderGradient(for: colorScheme), lineWidth: 0.6)
                            )
                    )
                    .frame(height: totalBarHeight)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                isDragging = true
                                let barTop = (geo.size.height - totalBarHeight) / 2.0 + 6.0
                                let contentH = max(1, rowHeight * CGFloat(count))
                                let relativeY = value.location.y - barTop
                                let ratio = min(max(0, relativeY / contentH), 0.9999)
                                let idx = Int(ratio * CGFloat(count))
                                guard idx >= 0 && idx < keys.count else { return }
                                let key = keys[idx]
                                if activeKey != key {
                                    activeKey = key
                                    FolioHaptics.selection()
                                    onSelectKey(key)
                                }
                            }
                            .onEnded { _ in
                                isDragging = false
                                activeKey = nil
                            }
                    )
                }
                .frame(width: 30)
                .padding(.vertical, 72)
                .padding(.trailing, 3)
            }
        }
    }
}

// MARK: - Category Browse View

struct CategoryBrowseView: View {
    let kind: BrowseCategoryKind

    @EnvironmentObject private var appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    @AppStorage("folioshelf.category.randomPickCount") private var randomPickCount: Int = 5

    @State private var entities: [BrowseEntity] = []
    @State private var indexedItems: [IndexedBrowseItem] = []
    @State private var cachedSections: [CategoryIndexSection] = []
    @State private var cachedKeys: [String] = []
    @State private var filteredFlatEntities: [BrowseEntity] = []

    @State private var shelves: [ShelfItem] = []
    @State private var magicShelves: [MagicShelfItem] = []
    @State private var searchText: String = ""
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?

    // Multi-item random pick state
    @State private var randomPickedEntities: [BrowseEntity] = []
    @State private var randomPickedShelves: [ShelfItem] = []
    @State private var randomPickedMagicShelves: [MagicShelfItem] = []
    @State private var showRandomCountSheet: Bool = false

    private var supportsSectionIndex: Bool {
        switch kind {
        case .authors, .series, .tags, .publishers, .languages:
            return true
        case .formats, .ratings, .shelves, .magicShelves:
            return false
        }
    }

    private var hasAnyItems: Bool {
        switch kind {
        case .shelves: return !shelves.isEmpty
        case .magicShelves: return !magicShelves.isEmpty
        default: return !filteredFlatEntities.isEmpty
        }
    }

    private var shouldShowIndexBar: Bool {
        supportsSectionIndex && cachedKeys.count > 2
    }

    private var effectivePickCount: Int {
        max(1, min(50, randomPickCount))
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
            ZStack {
                FolioTheme.canvasBackground(for: colorScheme)
                    .ignoresSafeArea()

                // Native UICollectionView-backed List ensures 120fps recycling AND 100% accurate scrollTo jumps!
                List {
                    // Header Controls Row (Search + Random Pick)
                    Section {
                        if kind != .shelves && kind != .magicShelves {
                            searchAndRandomBar
                                .plainFolioRow()
                        } else if hasAnyItems {
                            randomOnlyBar
                                .plainFolioRow()
                        }
                    }

                    // Multi-item Random Pick Spotlight Section (each item is its own List row for crisp independent taps)
                    if !randomPickedEntities.isEmpty || !randomPickedShelves.isEmpty || !randomPickedMagicShelves.isEmpty {
                        randomSpotlightSection
                    }

                    // Main Content
                    if let errorMessage, !hasAnyItems {
                        Section {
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
                            .plainFolioRow()
                        }
                    } else if isLoading && !hasAnyItems {
                        Section {
                            HStack {
                                Spacer()
                                ProgressView("正在加载\(kind.title)…")
                                    .padding(.vertical, 60)
                                Spacer()
                            }
                            .plainFolioRow()
                        }
                    } else {
                        switch kind {
                        case .shelves:
                            shelvesListSection
                        case .magicShelves:
                            magicShelvesListSection
                        default:
                            if supportsSectionIndex && cachedSections.count > 1 {
                                ForEach(cachedSections) { section in
                                    Section {
                                        // Dedicated row anchor guarantees ScrollViewReader.scrollTo hits the exact section top.
                                        HStack(spacing: 8) {
                                            Text(section.key)
                                                .font(.system(.subheadline, design: .rounded, weight: .bold))
                                                .foregroundStyle(FolioTheme.accent)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 3.5)
                                                .background(Capsule().fill(FolioTheme.accent.opacity(0.14)))
                                            Text("\(section.items.count) 项")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                            Spacer()
                                        }
                                        .padding(.horizontal, 20)
                                        .padding(.top, 10)
                                        .padding(.bottom, 4)
                                        .plainFolioRow()
                                        .id("SEC_\(section.key)")

                                        ForEach(section.items) { entity in
                                            entityRowView(entity)
                                                .padding(.horizontal, 20)
                                                .padding(.trailing, shouldShowIndexBar ? 22 : 0)
                                                .padding(.vertical, 4)
                                                .plainFolioRow()
                                        }
                                    }
                                }
                            } else {
                                Section {
                                    ForEach(filteredFlatEntities) { entity in
                                        entityRowView(entity)
                                            .padding(.horizontal, 20)
                                            .padding(.vertical, 4)
                                            .plainFolioRow()
                                    }
                                }
                            }
                        }
                    }

                    // Bottom safe clearance for FloatingGlassTabBar
                    Section {
                        Color.clear
                            .frame(height: 96)
                            .plainFolioRow()
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .scrollIndicators(.hidden)
                .environment(\.defaultMinListRowHeight, 10)
                .refreshable {
                    await reload(forceRefresh: true)
                }

                // Isolated multilingual vertical index scrubbing bar (zero parent re-renders while dragging!)
                if shouldShowIndexBar {
                    CategoryIndexScrubBar(keys: cachedKeys) { key in
                        scrollProxy.scrollTo("SEC_\(key)", anchor: .top)
                    }
                }
            }
            .navigationTitle(kind.title)
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                if hasAnyItems {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button {
                            showRandomCountSheet = true
                        } label: {
                            Text("\(effectivePickCount)项")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityLabel("设置随机抽取数量")

                        Button {
                            pickRandomItems()
                            withAnimation(.easeOut(duration: 0.25)) {
                                scrollProxy.scrollTo("RANDOM_PICK_CARD", anchor: .top)
                            }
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
            .sheet(isPresented: $showRandomCountSheet) {
                CountPickerSheet(
                    title: "随机抽取数量",
                    subtitle: "设置每次在分类中随机抽取的条目数量",
                    unit: "项",
                    range: 1...50,
                    presets: [1, 3, 5, 10, 15, 20],
                    count: $randomPickCount
                ) {
                    if !randomPickedEntities.isEmpty || !randomPickedShelves.isEmpty || !randomPickedMagicShelves.isEmpty {
                        pickRandomItems()
                    }
                }
                .presentationDetents([.height(340)])
            }
            .task {
                if entities.isEmpty && shelves.isEmpty && magicShelves.isEmpty {
                    await reload(forceRefresh: false)
                }
            }
            .onChange(of: searchText) { _, _ in
                rebuildFilteredSections()
            }
        }
    }

    // MARK: - Lightweight High-FPS Row Views

    @ViewBuilder
    private func entityRowView(_ entity: BrowseEntity) -> some View {
        let rowBg = colorScheme == .dark ? Color.white.opacity(0.075) : Color.white.opacity(0.84)
        let rowBorder = colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.06)

        ZStack {
            NavigationLink(value: AppRoute.collection(queryFor(entity))) {
                EmptyView()
            }
            .opacity(0)

            if kind == .series {
                HStack(spacing: 12) {
                    BookCoverView(
                        coverPath: entity.coverUrl,
                        title: entity.name,
                        author: "",
                        cornerRadius: 7,
                        showSpineEffect: false,
                        alignment: .center
                    )
                    .frame(width: 40, height: 60)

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
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .fill(rowBg)
                        .overlay(
                            RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .strokeBorder(rowBorder, lineWidth: 0.6)
                        )
                )
            } else {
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
                .padding(.vertical, 10.5)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(rowBg)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(rowBorder, lineWidth: 0.6)
                        )
                )
            }
        }
        .copyableText(entity.name, label: kind.title)
    }

    // MARK: - Search & Random Pick Controls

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
                    .buttonStyle(.borderless)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .liquidGlassCapsule()

            if hasAnyItems {
                Button {
                    pickRandomItems()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "dice.fill")
                            .font(.caption.weight(.semibold))
                        Text("抽\(effectivePickCount)项")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 10)
                    .liquidGlassCapsule(isSelected: true)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 6)
    }

    private var randomOnlyBar: some View {
        HStack {
            Text("共 \(kind == .shelves ? shelves.count : magicShelves.count) 个书架")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                showRandomCountSheet = true
            } label: {
                Text("抽取 \(effectivePickCount) 项 ▾")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .liquidGlassCapsule()
            }
            .buttonStyle(.borderless)

            Button {
                pickRandomItems()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "dice.fill")
                        .font(.caption.weight(.semibold))
                    Text("随机抽取")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .liquidGlassCapsule(isSelected: true)
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 6)
    }

    // MARK: - Multi-Item Random Pick Spotlight Section

    private var randomSpotlightSection: some View {
        let cardBg = colorScheme == .dark ? Color.white.opacity(0.085) : Color.white.opacity(0.90)
        let cardBorder = FolioTheme.accent.opacity(colorScheme == .dark ? 0.35 : 0.25)

        return Section {
            HStack(spacing: 8) {
                Label("随机抽中（\(randomPickedTotalCount) 项）", systemImage: "sparkles")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(FolioTheme.accent)
                Spacer()
                Button {
                    showRandomCountSheet = true
                } label: {
                    Text("数量: \(effectivePickCount)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .liquidGlassCapsule()
                }
                .buttonStyle(.borderless)

                Button {
                    pickRandomItems()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "dice.fill")
                            .font(.caption2)
                        Text("换一批")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(FolioTheme.accent)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .liquidGlassCapsule()
                }
                .buttonStyle(.borderless)

                Button {
                    withAnimation(.easeOut(duration: 0.2)) {
                        clearRandomPicks()
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 4)
            .plainFolioRow()
            .id("RANDOM_PICK_CARD")

            if !randomPickedEntities.isEmpty {
                ForEach(randomPickedEntities) { picked in
                    ZStack {
                        NavigationLink(value: AppRoute.collection(queryFor(picked))) {
                            EmptyView()
                        }
                        .opacity(0)

                        HStack(spacing: 10) {
                            if kind == .series {
                                BookCoverView(
                                    coverPath: picked.coverUrl,
                                    title: picked.name,
                                    author: "",
                                    cornerRadius: 6,
                                    showSpineEffect: false,
                                    alignment: .center
                                )
                                .frame(width: 34, height: 50)
                            } else {
                                Image(systemName: "sparkles")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(FolioTheme.accent)
                                    .frame(width: 26, height: 26)
                                    .background(Circle().fill(FolioTheme.accent.opacity(0.14)))
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(picked.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text("\(picked.count) 本书")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(cardBg)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(cardBorder, lineWidth: 0.8)
                                )
                        )
                    }
                    .padding(.horizontal, 20)
                    .padding(.trailing, shouldShowIndexBar ? 22 : 0)
                    .padding(.vertical, 3)
                    .copyableText(picked.name, label: kind.title)
                    .plainFolioRow()
                }
            } else if !randomPickedShelves.isEmpty {
                ForEach(randomPickedShelves) { shelf in
                    ZStack {
                        NavigationLink(
                            value: AppRoute.collection(
                                BookCollectionQuery(title: shelf.name, subtitle: "\(shelf.count) 本书", defaultSort: .newest, shelfId: shelf.id)
                            )
                        ) {
                            EmptyView()
                        }
                        .opacity(0)

                        HStack {
                            Image(systemName: "tray.full.fill").foregroundStyle(FolioTheme.accent)
                            Text(shelf.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                            Spacer()
                            Text("\(shelf.count) 本").font(.caption2).foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                        }
                        .padding(12)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(cardBg)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(cardBorder, lineWidth: 0.8)
                                )
                        )
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 3)
                    .plainFolioRow()
                }
            } else if !randomPickedMagicShelves.isEmpty {
                ForEach(randomPickedMagicShelves) { shelf in
                    ZStack {
                        NavigationLink(
                            value: AppRoute.collection(
                                BookCollectionQuery(title: shelf.name, subtitle: "智能书架", defaultSort: .newest, magicShelfId: shelf.id)
                            )
                        ) {
                            EmptyView()
                        }
                        .opacity(0)

                        HStack {
                            Text(shelf.icon)
                            Text(shelf.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                        }
                        .padding(12)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(cardBg)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(cardBorder, lineWidth: 0.8)
                                )
                        )
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 3)
                    .plainFolioRow()
                }
            }
        }
    }

    private var randomPickedTotalCount: Int {
        if !randomPickedEntities.isEmpty { return randomPickedEntities.count }
        if !randomPickedShelves.isEmpty { return randomPickedShelves.count }
        return randomPickedMagicShelves.count
    }

    // MARK: - Shelves Sections

    private var shelvesListSection: some View {
        Section {
            if shelves.isEmpty {
                HStack {
                    Spacer()
                    Text("暂无个人书架").font(.subheadline).foregroundStyle(.secondary).padding(.vertical, 60)
                    Spacer()
                }
                .plainFolioRow()
            } else {
                ForEach(shelves) { shelf in
                    ZStack {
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
                            EmptyView()
                        }
                        .opacity(0)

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
                        .liquidGlassCard(cornerRadius: 16, padding: 0)
                    }
                    .copyableText(shelf.name, label: "书架名")
                    .padding(.horizontal, 20)
                    .padding(.vertical, 4)
                    .plainFolioRow()
                }
            }
        }
    }

    private var magicShelvesListSection: some View {
        Section {
            if magicShelves.isEmpty {
                HStack {
                    Spacer()
                    Text("暂无智能书架").font(.subheadline).foregroundStyle(.secondary).padding(.vertical, 60)
                    Spacer()
                }
                .plainFolioRow()
            } else {
                ForEach(magicShelves) { shelf in
                    ZStack {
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
                            EmptyView()
                        }
                        .opacity(0)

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
                        .liquidGlassCard(cornerRadius: 16, padding: 0)
                    }
                    .copyableText(shelf.name, label: "智能书架")
                    .padding(.horizontal, 20)
                    .padding(.vertical, 4)
                    .plainFolioRow()
                }
            }
        }
    }

    // MARK: - Random & Precomputed Indexing

    private func clearRandomPicks() {
        randomPickedEntities = []
        randomPickedShelves = []
        randomPickedMagicShelves = []
    }

    private func pickRandomItems() {
        FolioHaptics.medium()
        let count = effectivePickCount
        withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
            switch kind {
            case .shelves:
                randomPickedShelves = Array(shelves.shuffled().prefix(count))
            case .magicShelves:
                randomPickedMagicShelves = Array(magicShelves.shuffled().prefix(count))
            default:
                let pool = filteredFlatEntities
                randomPickedEntities = Array(pool.shuffled().prefix(count))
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
                let fetched = try await appState.api.fetchAllBrowseEntities(kind: kind, forceRefresh: forceRefresh)
                entities = fetched
                let shouldIndex = supportsSectionIndex
                // Precompute Pinyin/Kana/Hangul index keys ONCE off the main thread!
                let precomputed: [IndexedBrowseItem] = await Task.detached(priority: .userInitiated) {
                    fetched.map { item in
                        IndexedBrowseItem(
                            entity: item,
                            key: shouldIndex ? IndexSectionClassifier.sectionKey(for: item.name) : "#",
                            lowerName: item.name.lowercased()
                        )
                    }
                }.value
                indexedItems = precomputed
                rebuildFilteredSections()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func rebuildFilteredSections() {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matching = q.isEmpty ? indexedItems : indexedItems.filter { $0.lowerName.contains(q) }
        filteredFlatEntities = matching.map(\.entity)

        guard supportsSectionIndex else {
            cachedSections = []
            cachedKeys = []
            return
        }

        var buckets: [String: [BrowseEntity]] = [:]
        buckets.reserveCapacity(36)
        for item in matching {
            buckets[item.key, default: []].append(item.entity)
        }
        let sortedKeys = buckets.keys.sorted { lhs, rhs in
            let r1 = IndexSectionClassifier.sortOrderRank(for: lhs)
            let r2 = IndexSectionClassifier.sortOrderRank(for: rhs)
            if r1 != r2 { return r1 < r2 }
            return lhs < rhs
        }
        cachedKeys = sortedKeys
        cachedSections = sortedKeys.map { key in
            CategoryIndexSection(key: key, items: buckets[key] ?? [])
        }
    }
}

private extension View {
    func plainFolioRow() -> some View {
        self
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }
}

// MARK: - Reusable Count Picker Sheet (Category Random & Discover Count)

struct CountPickerSheet: View {
    let title: String
    let subtitle: String
    let unit: String
    let range: ClosedRange<Int>
    let presets: [Int]
    @Binding var count: Int
    var onApplied: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 22) {
                VStack(spacing: 6) {
                    Text("\(count) \(unit)")
                        .font(.system(size: 40, weight: .bold, design: .rounded))
                        .foregroundStyle(FolioTheme.accent)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                }
                .padding(.top, 8)

                Stepper("自定义数量：\(count) \(unit)", value: $count, in: range, step: 1)
                    .padding(.horizontal, 20)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 74), spacing: 10)], spacing: 10) {
                    ForEach(presets, id: \.self) { value in
                        let selected = count == value
                        Button {
                            FolioHaptics.light()
                            count = value
                        } label: {
                            Text("\(value) \(unit)")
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
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        onApplied?()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }
}
