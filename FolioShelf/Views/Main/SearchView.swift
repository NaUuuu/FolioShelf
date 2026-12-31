import Combine
import SwiftUI

struct SearchView: View {
    let refreshPublisher: PassthroughSubject<Void, Never>

    @EnvironmentObject private var appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    @State private var query: String = ""
    @State private var results: [BookSummary] = []
    @State private var totalCount: Int = 0
    @State private var currentPage: Int = 1
    @State private var hasMore: Bool = false
    @State private var isSearching: Bool = false
    @State private var isLoadingMore: Bool = false
    @State private var errorMessage: String?

    @State private var selectedSort: BookSortOption = .newest
    @AppStorage("folioshelf.library.isGrid") private var isGridView: Bool = true
    @State private var recentQueries: [String] = []
    @State private var debounceTask: Task<Void, Never>?
    @State private var historyCommitTask: Task<Void, Never>?
    @State private var lastAutoSavedTermInSession: String? = nil
    @State private var lastSearchedQuery: String = ""
    @FocusState private var isSearchFocused: Bool

    // Advanced Search
    @State private var showAdvancedSheet: Bool = false
    @State private var activeAdvancedPayload: AdvancedSearchPayload?

    private static let recentKey = "folioshelf.recent_searches.v1"

    private let gridColumns = [
        GridItem(.flexible(), spacing: 14, alignment: .top),
        GridItem(.flexible(), spacing: 14, alignment: .top),
        GridItem(.flexible(), spacing: 14, alignment: .top)
    ]

    private let categoryColumns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    private var hasActiveSearch: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || activeAdvancedPayload != nil
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    Color.clear.frame(height: 1).id("SEARCH_TOP")
                    headerBar
                    searchInputBar

                    if let adv = activeAdvancedPayload, !adv.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "line.3.horizontal.decrease.circle.fill")
                                .foregroundStyle(FolioTheme.accent)
                            Text("已启用高级筛选")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            Button("清除") {
                                activeAdvancedPayload = nil
                                results = []
                                totalCount = 0
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(FolioTheme.accent)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .liquidGlassCard(cornerRadius: 16, padding: 0)
                        .padding(.horizontal, 20)
                    }

                    if !hasActiveSearch {
                        emptyQueryBrowseView
                    } else {
                        searchResultsView
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 108)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .background(FolioTheme.canvasBackground(for: colorScheme).ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $showAdvancedSheet) {
                AdvancedSearchSheet(initialPayload: activeAdvancedPayload ?? AdvancedSearchPayload()) { payload in
                    activeAdvancedPayload = payload.isEmpty ? nil : payload
                    if !payload.isEmpty {
                        query = ""
                        Task { await executeSearch(page: 1, forceRefresh: true) }
                    }
                }
                .environmentObject(appState)
            }
            .onAppear {
                loadRecentQueries()
            }
            .onDisappear {
                // Reliable hook when pushing BookDetailView via NavigationLink
                commitSettledQueryToHistoryIfEligible(requireResults: true)
            }
            .onReceive(refreshPublisher) {
                withAnimation(.easeOut(duration: 0.25)) {
                    scrollProxy.scrollTo("SEARCH_TOP", anchor: .top)
                }
                if hasActiveSearch {
                    Task { await executeSearch(page: 1, forceRefresh: true) }
                }
            }
            .onChange(of: isSearchFocused) { wasFocused, nowFocused in
                if wasFocused && !nowFocused {
                    // Keyboard dismissed while viewing results -> commit valid settled query
                    commitSettledQueryToHistoryIfEligible(requireResults: true)
                }
            }
            .onChange(of: query) { _, newValue in
                debounceTask?.cancel()
                historyCommitTask?.cancel()
                // Ignore uncommitted iOS Pinyin IME composition strings (marked with U+2006 six-per-em space)
                if newValue.contains("\u{2006}") {
                    return
                }
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    lastAutoSavedTermInSession = nil
                    lastSearchedQuery = ""
                    if activeAdvancedPayload == nil {
                        results = []
                        totalCount = 0
                        errorMessage = nil
                    }
                    return
                }
                activeAdvancedPayload = nil
                debounceTask = Task {
                    try? await Task.sleep(nanoseconds: 420_000_000)
                    guard !Task.isCancelled else { return }
                    await executeSearch(page: 1, forceRefresh: false, recordToHistory: false)
                }
            }
            .onChange(of: selectedSort) { _, _ in
                if hasActiveSearch {
                    Task { await executeSearch(page: 1, forceRefresh: false) }
                }
            }
        }
    }

    private var headerBar: some View {
        HStack {
            Text("搜索")
                .font(.system(size: 32, weight: .bold, design: .serif))
            Spacer()
            Button {
                FolioHaptics.light()
                showAdvancedSheet = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption.weight(.semibold))
                    Text("高级筛选")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .foregroundStyle(activeAdvancedPayload != nil ? .white : FolioTheme.accent)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .liquidGlassCapsule(isSelected: activeAdvancedPayload != nil)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
    }

    private var searchInputBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("书名、作者、系列、标签…", text: $query)
                .focused($isSearchFocused)
                .submitLabel(.search)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onSubmit {
                    historyCommitTask?.cancel()
                    let cleaned = sanitizeQuery(query)
                    if !cleaned.isEmpty {
                        query = cleaned
                        saveRecentQuery(cleaned)
                        Task { await executeSearch(page: 1, forceRefresh: false, recordToHistory: true) }
                    }
                }
            if !query.isEmpty {
                Button {
                    commitSettledQueryToHistoryIfEligible(requireResults: true)
                    historyCommitTask?.cancel()
                    lastAutoSavedTermInSession = nil
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .liquidGlassCapsule()
        .padding(.horizontal, 20)
    }

    private var emptyQueryBrowseView: some View {
        VStack(alignment: .leading, spacing: 22) {
            if !recentQueries.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("最近搜索")
                            .font(.system(.headline, design: .serif, weight: .bold))
                        Spacer()
                        Button("清除") {
                            recentQueries = []
                            lastAutoSavedTermInSession = nil
                            UserDefaults.standard.removeObject(forKey: Self.recentKey)
                            appState.backupManager.scheduleAutoBackup(appState: appState)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 20)

                    FlowLayout(spacing: 8) {
                        ForEach(recentQueries, id: \.self) { term in
                            HStack(spacing: 4) {
                                Button {
                                    FolioHaptics.light()
                                    lastAutoSavedTermInSession = nil
                                    query = term
                                    isSearchFocused = false
                                    saveRecentQuery(term)
                                    Task { await executeSearch(page: 1, forceRefresh: false, recordToHistory: true) }
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "clock.arrow.circlepath")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                        Text(term)
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(.primary)
                                    }
                                }
                                .buttonStyle(.plain)

                                Button {
                                    FolioHaptics.light()
                                    withAnimation(.easeOut(duration: 0.2)) {
                                        deleteRecentQuery(term)
                                    }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.tertiary)
                                        .padding(3)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("删除搜索记录 \(term)")
                            }
                            .padding(.leading, 12)
                            .padding(.trailing, 8)
                            .padding(.vertical, 6.5)
                            .liquidGlassCapsule()
                            .copyableText(term, label: "搜索词")
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }

            VStack(alignment: .leading, spacing: 12) {
                Text("按分类探索")
                    .font(.system(.headline, design: .serif, weight: .bold))
                    .padding(.horizontal, 20)

                LazyVGrid(columns: categoryColumns, spacing: 12) {
                    ForEach(BrowseCategoryKind.allCases) { kind in
                        NavigationLink(value: AppRoute.category(kind)) {
                            HStack(spacing: 10) {
                                Image(systemName: kind.systemImage)
                                    .font(.title3)
                                    .foregroundStyle(FolioTheme.accent)
                                    .frame(width: 34, height: 34)
                                    .background(Circle().fill(FolioTheme.accent.opacity(0.13)))
                                Text(kind.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Spacer()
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

    private var searchResultsView: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(totalCount > 0 ? "找到 \(totalCount) 本相关书籍" : "搜索结果")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Menu {
                    ForEach(BookSortOption.allCases) { option in
                        Button {
                            selectedSort = option
                        } label: {
                            HStack {
                                Text(option.title)
                                if selectedSort == option { Image(systemName: "checkmark") }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.caption2)
                        Text(selectedSort.title)
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .liquidGlassCapsule()
                }

                Button {
                    isGridView.toggle()
                } label: {
                    Image(systemName: isGridView ? "list.bullet" : "square.grid.3x3")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 32, height: 30)
                        .liquidGlassCapsule()
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)

            if let errorMessage, results.isEmpty {
                Text(errorMessage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
            } else if isSearching && results.isEmpty {
                ProgressView("搜索中…")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 60)
            } else if results.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary)
                    Text("没有找到匹配的书籍")
                        .font(.headline)
                    Text("试试更换关键词或放宽高级筛选条件")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 60)
            } else {
                if isGridView {
                    LazyVGrid(columns: gridColumns, spacing: 18) {
                        ForEach(results) { book in
                            NavigationLink(value: AppRoute.bookDetail(book.id)) {
                                CompactBookCard(book: book)
                            }
                            .buttonStyle(.plain)
                            .onAppear { loadMoreIfNeeded(book) }
                        }
                    }
                    .padding(.horizontal, 20)
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(results) { book in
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
                    HStack { Spacer(); ProgressView(); Spacer() }
                        .padding(.vertical, 12)
                }
            }
        }
    }

    private func executeSearch(page: Int, forceRefresh: Bool, recordToHistory: Bool = false) async {
        if page == 1 {
            isSearching = true
            errorMessage = nil
        } else {
            isLoadingMore = true
        }
        defer {
            isSearching = false
            isLoadingMore = false
        }

        do {
            let resp: BookListResponse
            var searchedTerm: String? = nil
            if var adv = activeAdvancedPayload, !adv.isEmpty {
                adv.sort = selectedSort.rawValue
                adv.page = page
                adv.perPage = 30
                resp = try await appState.api.advancedSearch(adv)
            } else {
                let trimmed = sanitizeQuery(query)
                guard !trimmed.isEmpty else { return }
                searchedTerm = trimmed
                if page == 1 && recordToHistory {
                    saveRecentQuery(trimmed)
                }
                resp = try await appState.api.fetchBooks(
                    page: page,
                    perPage: 30,
                    sort: selectedSort,
                    search: trimmed,
                    forceRefresh: forceRefresh
                )
            }

            if page == 1 {
                results = resp.items
                if let searchedTerm {
                    lastSearchedQuery = searchedTerm
                }
            } else {
                let existing = Set(results.map(\.id))
                results.append(contentsOf: resp.items.filter { !existing.contains($0.id) })
            }
            currentPage = page
            totalCount = resp.total
            hasMore = results.count < resp.total && !resp.items.isEmpty

            // Schedule settled auto-commit (1.5s dwell) ONLY when results > 0 and no uncommitted Pinyin composition
            if page == 1, !recordToHistory, let searchedTerm, resp.total > 0, !query.contains("\u{2006}") {
                historyCommitTask?.cancel()
                historyCommitTask = Task {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    guard !Task.isCancelled else { return }
                    guard !query.contains("\u{2006}"), sanitizeQuery(query) == searchedTerm, totalCount > 0 else { return }
                    saveRecentQuery(searchedTerm)
                }
            }
        } catch {
            if page == 1 {
                errorMessage = error.localizedDescription
            }
            hasMore = false
        }
    }

    private func loadMoreIfNeeded(_ book: BookSummary) {
        guard hasMore, !isSearching, !isLoadingMore,
              let idx = results.firstIndex(where: { $0.id == book.id }),
              idx >= results.count - 6 else { return }
        Task { await executeSearch(page: currentPage + 1, forceRefresh: false) }
    }

    private func sanitizeQuery(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\u{2006}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func commitSettledQueryToHistoryIfEligible(requireResults: Bool) {
        guard !query.contains("\u{2006}") else { return }
        let cleaned = sanitizeQuery(query)
        guard !cleaned.isEmpty else { return }
        if requireResults {
            // Only auto-commit if this exact query actually produced results (filters out unfinished Pinyin letters)
            guard totalCount > 0, lastSearchedQuery == cleaned else { return }
        }
        saveRecentQuery(cleaned)
    }

    private func loadRecentQueries() {
        let raw = UserDefaults.standard.stringArray(forKey: Self.recentKey) ?? []
        recentQueries = raw.filter { !$0.contains("\u{2006}") && !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private func saveRecentQuery(_ term: String) {
        let cleaned = sanitizeQuery(term)
        guard !cleaned.isEmpty else { return }
        let lower = cleaned.lowercased()
        var list = recentQueries.filter { $0.lowercased() != lower }

        // In-place session coalescing: extending "哈利" -> "哈利波特" (or backspacing a typo) replaces the prior partial term
        if let prev = lastAutoSavedTermInSession {
            let prevLower = prev.lowercased()
            if prevLower != lower && (lower.hasPrefix(prevLower) || prevLower.hasPrefix(lower)) {
                list.removeAll { $0.lowercased() == prevLower }
            }
        }

        list.insert(cleaned, at: 0)
        let updated = Array(list.prefix(12))
        lastAutoSavedTermInSession = cleaned
        guard updated != recentQueries else { return }
        recentQueries = updated
        UserDefaults.standard.set(recentQueries, forKey: Self.recentKey)
        appState.backupManager.scheduleAutoBackup(appState: appState)
    }

    private func deleteRecentQuery(_ term: String) {
        recentQueries.removeAll { $0 == term }
        if lastAutoSavedTermInSession == term {
            lastAutoSavedTermInSession = nil
        }
        UserDefaults.standard.set(recentQueries, forKey: Self.recentKey)
        appState.backupManager.scheduleAutoBackup(appState: appState)
    }
}

// MARK: - Advanced Search Sheet

struct AdvancedSearchSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var payload: AdvancedSearchPayload
    @State private var options: SearchOptionsResponse?
    @State private var selectedTagIds: Set<String>
    @State private var selectedFormat: String
    @State private var selectedLanguageId: String
    let onApply: (AdvancedSearchPayload) -> Void

    init(initialPayload: AdvancedSearchPayload, onApply: @escaping (AdvancedSearchPayload) -> Void) {
        _payload = State(initialValue: initialPayload)
        _selectedTagIds = State(initialValue: Set(initialPayload.includeTag))
        _selectedFormat = State(initialValue: initialPayload.includeExtension.first ?? "")
        _selectedLanguageId = State(initialValue: initialPayload.includeLanguage.first ?? "")
        self.onApply = onApply
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("文本条件") {
                    TextField("书名关键词", text: $payload.title)
                    TextField("作者名", text: $payload.authors)
                    TextField("出版社", text: $payload.publisher)
                    TextField("简介关键词", text: $payload.comments)
                }

                Section("阅读状态与评分") {
                    Picker("阅读状态", selection: $payload.readStatus) {
                        Text("不限").tag("all")
                        Text("未读").tag("unread")
                        Text("在读").tag("in_progress")
                        Text("已读").tag("read")
                    }

                    HStack {
                        Text("最低星级")
                        Spacer()
                        Picker("", selection: $payload.ratingLow) {
                            Text("不限").tag("")
                            ForEach(1...5, id: \.self) { star in
                                Text("\(star) ★").tag(String(star))
                            }
                        }
                        .labelsHidden()
                    }
                }

                if let options {
                    if !options.formats.isEmpty {
                        Section("文件格式") {
                            Picker("格式", selection: $selectedFormat) {
                                Text("不限").tag("")
                                ForEach(options.formats, id: \.self) { fmt in
                                    Text(fmt.uppercased()).tag(fmt)
                                }
                            }
                        }
                    }

                    if !options.languages.isEmpty {
                        Section("语言") {
                            Picker("语言", selection: $selectedLanguageId) {
                                Text("不限").tag("")
                                ForEach(options.languages) { lang in
                                    Text(lang.name).tag(String(lang.id))
                                }
                            }
                        }
                    }

                    if !options.tags.isEmpty {
                        Section("包含标签（已选 \(selectedTagIds.count) 项）") {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(options.tags.prefix(60)) { tag in
                                        let key = String(tag.id)
                                        let isOn = selectedTagIds.contains(key)
                                        Button {
                                            if isOn { selectedTagIds.remove(key) } else { selectedTagIds.insert(key) }
                                        } label: {
                                            Text(tag.name)
                                                .font(.caption.weight(.medium))
                                                .foregroundStyle(isOn ? .white : .primary)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 6)
                                                .background(Capsule().fill(isOn ? FolioTheme.accent : Color.secondary.opacity(0.15)))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                }
            }
            .navigationTitle("高级筛选")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("重置") {
                        payload = AdvancedSearchPayload()
                        selectedTagIds = []
                        selectedFormat = ""
                        selectedLanguageId = ""
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("应用") {
                        var final = payload
                        final.includeTag = Array(selectedTagIds)
                        final.includeExtension = selectedFormat.isEmpty ? [] : [selectedFormat]
                        final.includeLanguage = selectedLanguageId.isEmpty ? [] : [selectedLanguageId]
                        onApply(final)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .task {
                options = try? await appState.api.fetchSearchOptions()
            }
        }
    }
}
