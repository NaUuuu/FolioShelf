import PDFKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Supporting Models for Reader Search & Scrub Return

private struct ScrubReturnAnchor: Equatable {
    let chapterIndex: Int
    let pageInChapter: Int
    let globalProgress: Double
    let isPDF: Bool
    var remainingPageTurns: Int
}

private struct ReaderSearchMatch: Identifiable, Equatable {
    let id = UUID()
    let chapterIndex: Int
    let chapterTitle: String
    let snippet: String
    let localRatio: Double
    let occurrenceIndexInChapter: Int
}

private enum ReaderSearchHistory {
    private static let key = "folioshelf.reader_search_history.v1"
    private static let maxCount = 20

    static func load() -> [String] {
        UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    static func save(_ items: [String]) {
        UserDefaults.standard.set(Array(items.prefix(maxCount)), forKey: key)
    }

    @discardableResult
    static func add(_ query: String, to current: [String]) -> [String] {
        guard !query.contains("\u{2006}") else { return current }
        let trimmed = query.replacingOccurrences(of: "\u{2006}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return current }
        var next = current.filter { $0.caseInsensitiveCompare(trimmed) != .orderedSame }
        next.insert(trimmed, at: 0)
        if next.count > maxCount {
            next = Array(next.prefix(maxCount))
        }
        save(next)
        return next
    }
}

/// Full-screen Apple Books-inspired Ebook Reader supporting:
/// - EPUB / TXT / PDF / CBZ / FB2 / HTML
/// - 16 curated Chinese & Western fonts (led by 京华老宋体, 霞鹜文楷, 汇文明朝体, 思源宋体, 仓耳今楷, 思源黑体) + custom font import
/// - 5 Apple Books themes, 4 smooth page-turn animations (Slide / 3D Curl / Fade / Vertical Scroll)
/// - Visual bookmark toggle + page ribbon marker
/// - Illustration markers in TOC titles AND along the progress scrubber with live pop-up illustration thumbnails + dwell text excerpt preview + post-jump return pill
/// - Persistent in-book search mode with snippet & in-page keyword highlighting and manageable search history
/// - Live reading telemetry, dynamic status syncing, and End-of-Book Celebration & Recommendations
struct BookReaderView: View {
    let record: DownloadRecord

    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var analyticsStore: ReadingAnalyticsStore
    @EnvironmentObject private var downloadStore: DownloadHistoryStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var parsedBook: ParsedBook?
    @State private var parseError: String?
    @State private var isLoadingBook: Bool = true
    @State private var activeRecord: DownloadRecord?
    @State private var readerBookVersion: UUID = UUID()

    @State private var settings: ReaderSettings = .load()
    @StateObject private var bridge = ReaderBridgeController()

    // HUD & Sheets
    @State private var showHUD: Bool = false
    @State private var showAppearanceSheet: Bool = false
    @State private var appearanceDetent: PresentationDetent = .height(350)
    @State private var showTOCSheet: Bool = false
    @State private var showSearchSheet: Bool = false
    @State private var showFinishSheet: Bool = false
    @State private var lightboxImage: UIImage?
    @State private var readerToast: String?

    // Persistent In-Book Search Session
    @State private var searchQuery: String = ""
    @State private var searchMatches: [ReaderSearchMatch] = []
    @State private var activeSearchMatchIndex: Int? = nil
    @State private var isSearchModeActive: Bool = false
    @State private var isSearchingInBook: Bool = false
    @State private var searchHistory: [String] = ReaderSearchHistory.load()

    // Reading Progress & Telemetry
    @State private var globalProgress: Double = 0
    @State private var currentChapterTitle: String = ""
    @State private var pdfCurrentPage: Int = 0
    @State private var pdfTotalPages: Int = 1
    @State private var pdfJumpTarget: Int? = nil
    @State private var lastObservedChapterIndex: Int = -1
    @State private var lastObservedPageIndex: Int = -1

    // Interactive Scrubber, Illustration Thumbnail Popup, Dwell Excerpt Preview & Post-Jump Return Pill
    @State private var isScrubbing: Bool = false
    @State private var scrubProgress: Double = 0
    @State private var hoveredIllustration: BookIllustration? = nil
    @State private var hoveredIllusImage: UIImage? = nil
    @State private var scrubDwellExcerpt: String? = nil
    @State private var isScrubExcerptPinned: Bool = false
    @State private var scrubDwellTask: Task<Void, Never>? = nil
    @State private var chapterPlainTextCache: [Int: String] = [:]
    @State private var preScrubAnchor: ScrubReturnAnchor? = nil
    @State private var scrubReturnAnchor: ScrubReturnAnchor? = nil
    @State private var ignoreNextPageTurnForReturn: Bool = false

    // Session timing
    @State private var sessionStartedAt: Date = Date()
    @State private var sessionStartProgress: Double = 0
    @State private var lastHeartbeatAt: Date = Date()
    @State private var sessionPagesTurned: Int = 0
    @State private var sessionSecondsAccumulated: TimeInterval = 0
    @State private var heartbeatTask: Task<Void, Never>?

    private static let bookmarkRibbonColor = Color(red: 0.88, green: 0.22, blue: 0.24)

    // MARK: - Current Page Bookmark Detection

    private var currentPageBookmark: BookBookmark? {
        guard let bookmarks = analyticsStore.stats(for: record.bookId)?.bookmarks, !bookmarks.isEmpty else {
            return nil
        }
        let isPDF = parsedBook?.isPDF == true
        let curChapter = isPDF ? 0 : bridge.currentChapterIndex
        let curPage = isPDF ? pdfCurrentPage : bridge.currentPage

        if let exact = bookmarks.first(where: { $0.chapterIndex == curChapter && $0.pageInChapter == curPage }) {
            return exact
        }
        if !isPDF {
            return bookmarks.first(where: { $0.chapterIndex == curChapter && abs($0.progress - globalProgress) <= 0.008 })
        }
        return nil
    }

    private var isCurrentPageBookmarked: Bool {
        currentPageBookmark != nil
    }

    var body: some View {
        ZStack {
            settings.theme.backgroundColor
                .ignoresSafeArea()

            if isLoadingBook {
                VStack(spacing: 14) {
                    ProgressView().controlSize(.large)
                    Text("正在排版《\(record.title)》…")
                        .font(.subheadline)
                        .foregroundStyle(settings.theme.textColor.opacity(0.75))
                }
            } else if let parseError {
                VStack(spacing: 16) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 40))
                        .foregroundStyle(.orange)
                    Text(parseError)
                        .font(.subheadline)
                        .foregroundStyle(settings.theme.textColor)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Button("返回书架") {
                        dismiss()
                    }
                    .font(.headline)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
                    .liquidGlassCapsule(isSelected: true)
                }
            } else if let book = parsedBook {
                if book.isPDF, let pdfURL = book.pdfURL {
                    PDFBookReaderView(
                        url: pdfURL,
                        initialPageIndex: analyticsStore.stats(for: record.bookId)?.currentPageInChapter ?? 0,
                        theme: settings.theme,
                        pageTurnStyle: settings.pageTurnStyle,
                        targetPageIndex: $pdfJumpTarget,
                        onPageChanged: { page, total in
                            let prev = pdfCurrentPage
                            pdfCurrentPage = page
                            pdfTotalPages = max(1, total)
                            let prog = total > 1 ? Double(page) / Double(total - 1) : 1.0
                            globalProgress = prog
                            currentChapterTitle = "第 \(page + 1) 页 / 共 \(total) 页"
                            if page != prev {
                                sessionPagesTurned += 1
                                handleUserPageTurnCountdown(chapterIndex: 0, pageIndex: page)
                            }
                            recordLiveTick(chapterIndex: 0, pageInChapter: page, chapterTitle: currentChapterTitle, progress: prog, pageDelta: page != prev ? 1 : 0)
                        },
                        onToggleHUD: {
                            withAnimation(.easeInOut(duration: 0.22)) { showHUD.toggle() }
                        },
                        onReachedEnd: {
                            triggerBookFinished()
                        }
                    )
                    .id(readerBookVersion)
                    .ignoresSafeArea()
                } else {
                    ReaderWebView(
                        parsedBook: book,
                        initialSettings: settings,
                        controller: bridge
                    )
                    .id(readerBookVersion)
                    .ignoresSafeArea()
                }

                // Subtle Apple Books Reading Footer & Header (visible when HUD is hidden)
                if !showHUD && settings.showFooterInfo {
                    ambientReadingChrome
                }

                // Apple Books Page-Level Bookmark Ribbon Marker (always visible on bookmarked pages when HUD is hidden)
                if isCurrentPageBookmarked && !showHUD {
                    pageBookmarkRibbonOverlay
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .zIndex(25)
                }

                // Post-Scrub Return Pill (remains visible for several page turns after a progress-bar jump)
                if let anchor = scrubReturnAnchor, !isScrubbing {
                    scrubReturnPillOverlay(anchor: anchor)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .zIndex(35)
                }

                // Persistent In-Book Search Session Bar (stays active until user explicitly taps "关闭")
                if isSearchModeActive && !showSearchSheet {
                    activeSearchModeBar
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .zIndex(40)
                }

                // Interactive Apple Books HUD (Top Bar + Bottom Scrubber with Illustration Markers)
                if showHUD {
                    readerHUDOverlay(book: book)
                        .transition(.opacity)
                        .zIndex(50)
                }
            }

            if let readerToast {
                VStack {
                    Text(readerToast)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(Color.black.opacity(0.78)))
                        .padding(.top, 56)
                    Spacer()
                }
                .allowsHitTesting(false)
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(80)
            }

            // Pinch-to-Zoom Illustration Lightbox
            if let lightboxImage {
                IllustrationLightboxView(image: lightboxImage) {
                    withAnimation(.easeOut(duration: 0.2)) {
                        self.lightboxImage = nil
                    }
                }
                .transition(.opacity)
                .zIndex(90)
            }
        }
        .statusBarHidden(!showHUD)
        .preferredColorScheme(settings.theme.isDark ? .dark : .light)
        .sheet(isPresented: $showAppearanceSheet) {
            ReaderAppearanceSheet(
                settings: $settings,
                onLiveChange: {
                    bridge.applySettings(settings, customFontFamily: customFontCSSIfNeeded(settings.fontId))
                },
                onCommitSave: {
                    settings.save()
                    appState.backupManager.scheduleAutoBackup(appState: appState, delaySeconds: 2.0)
                }
            )
            .presentationDetents([.height(350), .medium, .large], selection: $appearanceDetent)
            .presentationBackgroundInteraction(.enabled(upThrough: .medium))
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showTOCSheet) {
            if let book = parsedBook {
                ReaderTOCSheet(
                    book: book,
                    currentChapterIndex: bridge.currentChapterIndex,
                    stats: analyticsStore.stats(for: record.bookId),
                    onSelectChapter: { idx in
                        showTOCSheet = false
                        showHUD = false
                        bridge.loadChapter(idx, jump: .page(0))
                    },
                    onSelectIllustration: { illus in
                        showTOCSheet = false
                        showHUD = false
                        jumpToIllustration(illus)
                    },
                    onSelectBookmark: { bm in
                        showTOCSheet = false
                        showHUD = false
                        if book.isPDF {
                            pdfJumpTarget = bm.pageInChapter
                        } else if let ratioHint = bm.localRatioHint {
                            let snippet = bm.anchor?.centerExcerpt.isEmpty == false ? (bm.anchor?.centerExcerpt ?? bm.excerpt) : bm.excerpt
                            bridge.loadChapter(bm.chapterIndex, jump: .textAnchor(snippet: snippet, fallbackRatio: ratioHint))
                        } else {
                            bridge.loadChapter(bm.chapterIndex, jump: .page(bm.pageInChapter))
                        }
                    },
                    onDeleteBookmark: { bmId in
                        analyticsStore.removeBookmark(bookId: record.bookId, bookmarkId: bmId)
                    },
                    onDeleteHighlight: { hlId in
                        analyticsStore.removeHighlight(bookId: record.bookId, highlightId: hlId)
                    }
                )
                .presentationDetents([.medium, .large])
            }
        }
        .sheet(isPresented: $showSearchSheet) {
            if let book = parsedBook {
                ReaderSearchSheet(
                    book: book,
                    query: $searchQuery,
                    matches: $searchMatches,
                    activeMatchIndex: $activeSearchMatchIndex,
                    isSearching: $isSearchingInBook,
                    history: $searchHistory,
                    onRunSearch: { q in
                        runBookSearch(query: q, in: book)
                    },
                    onSelectMatch: { idx in
                        selectSearchMatch(at: idx)
                    },
                    onDeleteHistoryItem: { item in
                        searchHistory.removeAll { $0 == item }
                        ReaderSearchHistory.save(searchHistory)
                    },
                    onClearHistory: {
                        searchHistory.removeAll()
                        ReaderSearchHistory.save([])
                    },
                    onCloseSearchMode: {
                        exitSearchMode()
                    }
                )
                .presentationDetents([.medium, .large])
            }
        }
        .fullScreenCover(isPresented: $showFinishSheet) {
            BookFinishView(
                record: record,
                onReturnToBook: {
                    showFinishSheet = false
                },
                onCloseReader: {
                    showFinishSheet = false
                    commitAndDismiss()
                }
            )
            .environmentObject(appState)
            .environmentObject(analyticsStore)
            .environmentObject(downloadStore)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                flushSessionHeartbeat(commitSession: true)
            } else {
                lastHeartbeatAt = Date()
                sessionStartedAt = Date()
                sessionStartProgress = globalProgress
                sessionPagesTurned = 0
                sessionSecondsAccumulated = 0
            }
        }
        .onDisappear {
            scrubDwellTask?.cancel()
            heartbeatTask?.cancel()
            flushSessionHeartbeat(commitSession: true)
        }
        .task {
            await openAndParseBook()
        }
    }

    // MARK: - Ambient Minimal Header/Footer (HUD Hidden)

    private var ambientReadingChrome: some View {
        VStack {
            HStack {
                Text(currentChapterTitle.isEmpty ? record.title : currentChapterTitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(settings.theme.textColor.opacity(0.42))
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 22)
            .padding(.trailing, isCurrentPageBookmarked ? 26 : 0)
            .padding(.top, 12)

            Spacer()

            HStack {
                if parsedBook?.isPDF == true {
                    Text("第 \(pdfCurrentPage + 1) / \(pdfTotalPages) 页")
                } else {
                    Text("本章 \(bridge.currentPage + 1) / \(bridge.totalPagesInChapter)")
                }
                Spacer()
                Text("\(Int((globalProgress * 100).rounded()))%")
            }
            .font(.system(size: 11, weight: .medium, design: .rounded).monospacedDigit())
            .foregroundStyle(settings.theme.textColor.opacity(0.45))
            .padding(.horizontal, 22)
            .padding(.bottom, 10)
        }
        .allowsHitTesting(false)
    }

    // MARK: - Page-Level Bookmark Ribbon Marker

    private var pageBookmarkRibbonOverlay: some View {
        VStack {
            HStack {
                Spacer()
                Image(systemName: "bookmark.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(Self.bookmarkRibbonColor)
                    .shadow(color: Self.bookmarkRibbonColor.opacity(0.32), radius: 4, x: 0, y: 2)
                    .padding(.trailing, 18)
                    .padding(.top, 6)
            }
            Spacer()
        }
        .allowsHitTesting(false)
    }

    // MARK: - Post-Scrub Floating Return Pill

    private func scrubReturnPillOverlay(anchor: ScrubReturnAnchor) -> some View {
        let bottomOffset: CGFloat = {
            if showHUD {
                return settings.hudLayoutMode == .oneHanded ? 188 : 118
            }
            if isSearchModeActive && !showSearchSheet { return 86 }
            return 34
        }()
        return VStack {
            Spacer()
            HStack {
                HStack(spacing: 6) {
                    Button {
                        FolioHaptics.medium()
                        returnToPreScrubPosition(anchor)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.caption.weight(.bold))
                            Text("返回拖动前（\(Int((anchor.globalProgress * 100).rounded()))%）")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)

                    Button {
                        FolioHaptics.light()
                        withAnimation(.easeOut(duration: 0.2)) {
                            scrubReturnAnchor = nil
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.secondary)
                            .padding(4)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("隐藏返回按钮")
                }
                .padding(.leading, 13)
                .padding(.trailing, 9)
                .padding(.vertical, 8)
                .liquidGlassCapsule()
                .shadow(color: Color.black.opacity(0.14), radius: 10, x: 0, y: 4)

                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.bottom, bottomOffset)
        }
    }

    // MARK: - Persistent In-Book Search Session Bar

    private var activeSearchModeBar: some View {
        let total = searchMatches.count
        let currentDisplay = (activeSearchMatchIndex ?? 0) + 1
        return VStack {
            Spacer()
            HStack(spacing: 10) {
                Button {
                    FolioHaptics.light()
                    showSearchSheet = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.backward")
                            .font(.caption.weight(.bold))
                        Text("搜索")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(FolioTheme.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(FolioTheme.accent.opacity(0.14)))
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 1) {
                    Text("「\(searchQuery)」")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if total > 0 {
                        Text("第 \(currentDisplay) / \(total) 处匹配")
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 4)

                if total > 1 {
                    HStack(spacing: 4) {
                        Button {
                            FolioHaptics.selection()
                            stepSearchMatch(delta: -1)
                        } label: {
                            Image(systemName: "chevron.up")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.primary)
                                .frame(width: 30, height: 30)
                                .background(Circle().fill(Color.secondary.opacity(0.14)))
                        }
                        .buttonStyle(.plain)

                        Button {
                            FolioHaptics.selection()
                            stepSearchMatch(delta: 1)
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.primary)
                                .frame(width: 30, height: 30)
                                .background(Circle().fill(Color.secondary.opacity(0.14)))
                        }
                        .buttonStyle(.plain)
                    }
                }

                Button {
                    FolioHaptics.light()
                    exitSearchMode()
                } label: {
                    Text("关闭")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.secondary.opacity(0.14)))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .liquidGlassCard(cornerRadius: 22, padding: 0)
            .padding(.horizontal, 16)
            .padding(.bottom, showHUD ? (settings.hudLayoutMode == .oneHanded ? 186 : 116) : 26)
        }
    }

    // MARK: - Apple Books Liquid Glass HUD Overlay (Classic & One-Handed Modes)

    @ViewBuilder
    private func readerHUDOverlay(book: ParsedBook) -> some View {
        if settings.hudLayoutMode == .oneHanded {
            oneHandedHUDOverlay(book: book)
        } else {
            classicHUDOverlay(book: book)
        }
    }

    // MARK: - One-Handed Ergonomic Bottom Command Dock HUD

    private func oneHandedHUDOverlay(book: ParsedBook) -> some View {
        VStack(spacing: 0) {
            // Minimal, unobtrusive floating title badge at top (no thumb-stretching buttons required)
            VStack(spacing: 2) {
                Text(record.title)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if !currentChapterTitle.isEmpty {
                    Text(currentChapterTitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
            .liquidGlassCapsule()
            .padding(.horizontal, 28)
            .padding(.top, 10)

            Spacer()

            // Unified Bottom Thumb-Reach Command Dock
            VStack(spacing: 12) {
                if isScrubbing {
                    scrubPreviewPopup(book: book)
                        .transition(.scale(scale: 0.94).combined(with: .opacity))
                }

                VStack(spacing: 11) {
                    scrubberControlBlock(book: book)

                    Divider()
                        .opacity(0.35)

                    HStack(spacing: 6) {
                        oneHandedActionButton(
                            icon: "xmark",
                            title: "关闭",
                            tint: .primary
                        ) {
                            FolioHaptics.light()
                            commitAndDismiss()
                        }

                        oneHandedActionButton(
                            icon: "list.bullet",
                            title: "目录",
                            tint: .primary
                        ) {
                            FolioHaptics.light()
                            showTOCSheet = true
                        }

                        oneHandedActionButton(
                            icon: isCurrentPageBookmarked ? "bookmark.fill" : "bookmark",
                            title: isCurrentPageBookmarked ? "已签" : "书签",
                            tint: isCurrentPageBookmarked ? Self.bookmarkRibbonColor : .primary,
                            isHighlighted: isCurrentPageBookmarked,
                            highlightColor: Self.bookmarkRibbonColor
                        ) {
                            FolioHaptics.light()
                            toggleBookmarkOrAddHighlight()
                        }

                        if !book.isPDF {
                            oneHandedActionButton(
                                icon: "magnifyingglass",
                                title: "搜索",
                                tint: isSearchModeActive ? FolioTheme.accent : .primary,
                                isHighlighted: isSearchModeActive,
                                highlightColor: FolioTheme.accent
                            ) {
                                FolioHaptics.light()
                                showSearchSheet = true
                            }
                        }

                        Button {
                            FolioHaptics.light()
                            appearanceDetent = .height(350)
                            showAppearanceSheet = true
                        } label: {
                            VStack(spacing: 4) {
                                Text("Aa")
                                    .font(.system(size: 16, weight: .bold, design: .serif))
                                    .foregroundStyle(.primary)
                                    .frame(height: 20)
                                Text("外观")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(Color.secondary.opacity(0.08))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 12)
                .liquidGlassCard(cornerRadius: 28, padding: 0)
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }
        }
    }

    private func oneHandedActionButton(
        icon: String,
        title: String,
        tint: Color,
        isHighlighted: Bool = false,
        highlightColor: Color = FolioTheme.accent,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(height: 20)
                Text(title)
                    .font(.system(size: 10, weight: isHighlighted ? .bold : .medium))
                    .foregroundStyle(isHighlighted ? highlightColor : .secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isHighlighted ? highlightColor.opacity(0.14) : Color.secondary.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(isHighlighted ? highlightColor.opacity(0.38) : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Classic Top + Bottom HUD

    private func classicHUDOverlay(book: ParsedBook) -> some View {
        VStack(spacing: 0) {
            // Top Bar
            HStack(spacing: 10) {
                Button {
                    FolioHaptics.light()
                    commitAndDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 38, height: 38)
                        .liquidGlassCapsule()
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 1) {
                    Text(record.title)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(currentChapterTitle.isEmpty ? record.authors : currentChapterTitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if !book.isPDF {
                    Button {
                        FolioHaptics.light()
                        showSearchSheet = true
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(isSearchModeActive ? FolioTheme.accent : .primary)
                            .frame(width: 36, height: 36)
                            .liquidGlassCapsule()
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    FolioHaptics.light()
                    toggleBookmarkOrAddHighlight()
                } label: {
                    Image(systemName: isCurrentPageBookmarked ? "bookmark.fill" : "bookmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(isCurrentPageBookmarked ? Self.bookmarkRibbonColor : .primary)
                        .frame(width: 36, height: 36)
                        .liquidGlassCapsule()
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    isCurrentPageBookmarked ? Self.bookmarkRibbonColor.opacity(0.45) : Color.clear,
                                    lineWidth: 1.2
                                )
                        )
                        .animation(.spring(response: 0.25, dampingFraction: 0.72), value: isCurrentPageBookmarked)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isCurrentPageBookmarked ? "取消本页书签" : "添加本页书签")

                Button {
                    FolioHaptics.light()
                    showTOCSheet = true
                } label: {
                    Image(systemName: "list.bullet")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(width: 36, height: 36)
                        .liquidGlassCapsule()
                }
                .buttonStyle(.plain)

                Button {
                    FolioHaptics.light()
                    appearanceDetent = .height(350)
                    showAppearanceSheet = true
                } label: {
                    Text("Aa")
                        .font(.system(.subheadline, design: .serif, weight: .bold))
                        .foregroundStyle(.primary)
                        .frame(width: 38, height: 36)
                        .liquidGlassCapsule()
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 12)
            .background(.ultraThinMaterial)

            Spacer()

            // Bottom Interactive Progress Scrubber + Illustration Thumbnail & Dwell Text Preview Pop-Up
            VStack(spacing: 12) {
                if isScrubbing {
                    scrubPreviewPopup(book: book)
                        .transition(.scale(scale: 0.94).combined(with: .opacity))
                }

                scrubberControlBlock(book: book)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .liquidGlassCard(cornerRadius: 24, padding: 0)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
            }
        }
    }

    // MARK: - Shared Scrubber Control Block (Used by Both Classic & One-Handed HUDs)

    private func scrubberControlBlock(book: ParsedBook) -> some View {
        VStack(spacing: 10) {
            HStack {
                Button {
                    FolioHaptics.light()
                    jumpRelativeChapter(delta: -1)
                } label: {
                    Image(systemName: "chevron.backward")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.primary)
                        .frame(width: 30, height: 30)
                        .liquidGlassCapsule()
                }
                .buttonStyle(.plain)
                .disabled(book.isPDF ? pdfCurrentPage <= 0 : bridge.currentChapterIndex <= 0)

                IllustrationProgressScrubber(
                    progress: isScrubbing ? scrubProgress : globalProgress,
                    illustrations: book.allIllustrations,
                    onScrubChanged: { newProgress, snappedIllus in
                        if !isScrubbing {
                            isScrubExcerptPinned = false
                            scrubDwellExcerpt = nil
                            preScrubAnchor = ScrubReturnAnchor(
                                chapterIndex: book.isPDF ? 0 : bridge.currentChapterIndex,
                                pageInChapter: book.isPDF ? pdfCurrentPage : bridge.currentPage,
                                globalProgress: globalProgress,
                                isPDF: book.isPDF,
                                remainingPageTurns: 4
                            )
                        }
                        isScrubbing = true
                        scrubProgress = newProgress

                        if snappedIllus?.id != hoveredIllustration?.id {
                            hoveredIllustration = snappedIllus
                            if let illus = snappedIllus {
                                FolioHaptics.selection()
                                hoveredIllusImage = UIImage(contentsOfFile: illus.imageURL.path)
                                scrubDwellTask?.cancel()
                            } else {
                                hoveredIllusImage = nil
                            }
                        }

                        if snappedIllus == nil {
                            updateScrubPreview(for: newProgress, in: book)
                        }
                    },
                    onScrubEnded: { finalProgress, snappedIllus in
                        scrubDwellTask?.cancel()
                        isScrubExcerptPinned = false
                        scrubDwellExcerpt = nil
                        isScrubbing = false

                        if let anchor = preScrubAnchor, abs(finalProgress - anchor.globalProgress) >= 0.012 {
                            ignoreNextPageTurnForReturn = true
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.84)) {
                                scrubReturnAnchor = anchor
                            }
                        }
                        preScrubAnchor = nil

                        if let illus = snappedIllus {
                            jumpToIllustration(illus)
                        } else {
                            jumpToGlobalProgress(finalProgress, in: book)
                        }
                        hoveredIllustration = nil
                        hoveredIllusImage = nil
                    }
                )

                Button {
                    FolioHaptics.light()
                    jumpRelativeChapter(delta: 1)
                } label: {
                    Image(systemName: "chevron.forward")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.primary)
                        .frame(width: 30, height: 30)
                        .liquidGlassCapsule()
                }
                .buttonStyle(.plain)
            }

            HStack {
                if !book.allIllustrations.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "diamond.fill")
                            .font(.system(size: 7))
                            .foregroundStyle(.orange)
                        Text("含 \(book.allIllustrations.count) 处插画标记 · 拖动停顿可预览内容")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else {
                    Text(currentChapterTitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Text("\(Int(((isScrubbing ? scrubProgress : globalProgress) * 100).rounded()))%")
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(FolioTheme.accent)
            }
        }
    }

    @ViewBuilder
    private func scrubPreviewPopup(book: ParsedBook) -> some View {
        if let illus = hoveredIllustration {
            VStack(spacing: 8) {
                if let img = hoveredIllusImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 168, maxHeight: 200)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .shadow(color: Color.black.opacity(0.22), radius: 8, x: 0, y: 4)
                }
                HStack(spacing: 5) {
                    Image(systemName: "photo.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Text(illus.caption)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                Text("松手定位至该插画位置 · \(Int((illus.globalProgress * 100).rounded()))%")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .liquidGlassCard(cornerRadius: 20, padding: 0)
            .padding(.horizontal, 36)
        } else {
            let previewTitle = chapterTitle(forProgress: scrubProgress, in: book)
            let showExpanded = isScrubExcerptPinned || (scrubDwellExcerpt?.isEmpty == false)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(previewTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text("\(Int((scrubProgress * 100).rounded()))%")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(FolioTheme.accent)
                }

                if showExpanded {
                    Divider()
                    Text((scrubDwellExcerpt?.isEmpty == false) ? (scrubDwellExcerpt ?? "") : "（本页暂无文字预览）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineSpacing(3)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, minHeight: 50, alignment: .topLeading)
                        .multilineTextAlignment(.leading)
                }
            }
            .frame(maxWidth: showExpanded ? 296 : 224, alignment: .leading)
            .padding(.horizontal, 15)
            .padding(.vertical, 10)
            .liquidGlassCard(cornerRadius: 18, padding: 0)
            .animation(.easeOut(duration: 0.18), value: showExpanded)
        }
    }

    // MARK: - Scrubber Dwell Preview (Latched Once Triggered Until Finger Release) & Return Logic

    private func updateScrubPreview(for progress: Double, in book: ParsedBook) {
        // Fast synchronous path when preview window is already pinned & chapter plain text is cached
        if isScrubExcerptPinned && !book.isPDF {
            if let targetChapter = book.chapters.first(where: { progress >= $0.startGlobalProgress && progress <= $0.endGlobalProgress })
                    ?? (progress >= 1.0 ? book.chapters.last : book.chapters.first),
               let cached = chapterPlainTextCache[targetChapter.index] {
                scrubDwellTask?.cancel()
                let span = max(0.0001, targetChapter.endGlobalProgress - targetChapter.startGlobalProgress)
                let localRatio = min(1.0, max(0.0, (progress - targetChapter.startGlobalProgress) / span))
                scrubDwellExcerpt = cached.isEmpty ? "" : Self.excerptAround(ratio: localRatio, in: cached, maxLength: 84)
                return
            }
        }

        let alreadyPinned = isScrubExcerptPinned
        scrubDwellTask?.cancel()
        if !alreadyPinned {
            scrubDwellExcerpt = nil
        }

        scrubDwellTask = Task {
            // Wait 220ms only for the initial dwell trigger; once pinned, update live without delay!
            if !alreadyPinned {
                try? await Task.sleep(nanoseconds: 220_000_000)
            }
            guard !Task.isCancelled, isScrubbing, hoveredIllustration == nil else { return }

            if book.isPDF, let pdfURL = book.pdfURL {
                let pageIdx = Int((progress * Double(max(1, pdfTotalPages - 1))).rounded())
                let snippet = await Task.detached(priority: .userInitiated) {
                    guard let doc = PDFDocument(url: pdfURL),
                          let raw = doc.page(at: pageIdx)?.string else { return "" }
                    let cleaned = raw
                        .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if cleaned.isEmpty { return "" }
                    return cleaned.count > 84 ? String(cleaned.prefix(84)) + "…" : cleaned
                }.value
                guard !Task.isCancelled, isScrubbing else { return }
                if !snippet.isEmpty || alreadyPinned {
                    isScrubExcerptPinned = true
                    scrubDwellExcerpt = snippet
                }
                return
            }

            guard let targetChapter = book.chapters.first(where: { progress >= $0.startGlobalProgress && progress <= $0.endGlobalProgress })
                    ?? (progress >= 1.0 ? book.chapters.last : book.chapters.first) else {
                return
            }
            let span = max(0.0001, targetChapter.endGlobalProgress - targetChapter.startGlobalProgress)
            let localRatio = min(1.0, max(0.0, (progress - targetChapter.startGlobalProgress) / span))

            let plainText: String
            if let cached = chapterPlainTextCache[targetChapter.index] {
                plainText = cached
            } else {
                let fileURL = targetChapter.fileURL
                let extracted = await Task.detached(priority: .userInitiated) {
                    let raw = (try? String(contentsOf: fileURL, encoding: .utf8))
                        ?? (try? String(contentsOf: fileURL, encoding: .isoLatin1))
                        ?? ""
                    let body = Self.extractBodyText(from: raw)
                    return EbookParser.stripTagsQuick(body)
                }.value
                guard !Task.isCancelled else { return }
                chapterPlainTextCache[targetChapter.index] = extracted
                plainText = extracted
            }

            guard !Task.isCancelled, isScrubbing else { return }
            let excerpt = plainText.isEmpty ? "" : Self.excerptAround(ratio: localRatio, in: plainText, maxLength: 84)
            if !excerpt.isEmpty || alreadyPinned {
                isScrubExcerptPinned = true
                scrubDwellExcerpt = excerpt
            }
        }
    }

    private func returnToPreScrubPosition(_ anchor: ScrubReturnAnchor) {
        ignoreNextPageTurnForReturn = true
        withAnimation(.easeOut(duration: 0.2)) {
            scrubReturnAnchor = nil
        }
        if anchor.isPDF {
            pdfJumpTarget = anchor.pageInChapter
        } else {
            bridge.loadChapter(anchor.chapterIndex, jump: .page(anchor.pageInChapter))
        }
        showToast("已回到拖动前的位置")
    }

    private func handleUserPageTurnCountdown(chapterIndex: Int, pageIndex: Int) {
        let locationChanged = (chapterIndex != lastObservedChapterIndex || pageIndex != lastObservedPageIndex)
        lastObservedChapterIndex = chapterIndex
        lastObservedPageIndex = pageIndex
        guard locationChanged else { return }

        if ignoreNextPageTurnForReturn {
            ignoreNextPageTurnForReturn = false
            return
        }
        guard var anchor = scrubReturnAnchor else { return }
        anchor.remainingPageTurns -= 1
        if anchor.remainingPageTurns <= 0 {
            withAnimation(.easeOut(duration: 0.25)) {
                scrubReturnAnchor = nil
            }
        } else {
            scrubReturnAnchor = anchor
        }
    }

    nonisolated private static func extractBodyText(from html: String) -> String {
        if let regex = try? NSRegularExpression(pattern: #"<body\b[^>]*>(.*)</body>"#, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            let ns = html as NSString
            if let m = regex.firstMatch(in: html, range: NSRange(location: 0, length: ns.length)), m.numberOfRanges >= 2 {
                return ns.substring(with: m.range(at: 1))
            }
        }
        return html
    }

    nonisolated private static func excerptAround(ratio: Double, in plain: String, maxLength: Int) -> String {
        let count = plain.count
        guard count > 0 else { return "" }
        let startOffset = min(max(0, Int(Double(max(0, count - maxLength)) * ratio)), max(0, count - 1))
        let startIdx = plain.index(plain.startIndex, offsetBy: startOffset, limitedBy: plain.endIndex) ?? plain.startIndex
        let endIdx = plain.index(startIdx, offsetBy: maxLength, limitedBy: plain.endIndex) ?? plain.endIndex
        let slice = String(plain[startIdx..<endIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !slice.isEmpty else { return "" }
        let prefix = startOffset > 0 ? "…" : ""
        let suffix = endIdx < plain.endIndex ? "…" : ""
        return prefix + slice + suffix
    }

    // MARK: - In-Book Search Logic (Persistent Session + Exact Match Highlighting)

    private func runBookSearch(query raw: String, in book: ParsedBook) {
        let needle = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else {
            searchMatches = []
            return
        }
        searchQuery = needle
        searchHistory = ReaderSearchHistory.add(needle, to: searchHistory)
        isSearchingInBook = true
        activeSearchMatchIndex = nil

        let chapters = book.chapters
        Task.detached(priority: .userInitiated) {
            var found: [ReaderSearchMatch] = []
            let lowerNeedle = needle.lowercased()

            for ch in chapters {
                guard let html = (try? String(contentsOf: ch.fileURL, encoding: .utf8))
                        ?? (try? String(contentsOf: ch.fileURL, encoding: .isoLatin1)) else {
                    continue
                }
                let bodyHTML = Self.extractBodyText(from: html)
                let plain = EbookParser.stripTagsQuick(bodyHTML)
                let lowerPlain = plain.lowercased()
                var searchStart = lowerPlain.startIndex
                var occurrenceInChapter = 0

                while occurrenceInChapter < 12,
                      let range = lowerPlain.range(of: lowerNeedle, range: searchStart..<lowerPlain.endIndex) {
                    let dist = lowerPlain.distance(from: lowerPlain.startIndex, to: range.lowerBound)
                    let ratio = Double(dist) / Double(max(1, lowerPlain.count))
                    let snipStart = plain.index(plain.startIndex, offsetBy: max(0, dist - 22), limitedBy: plain.endIndex) ?? plain.startIndex
                    let snipEnd = plain.index(plain.startIndex, offsetBy: min(plain.count, dist + needle.count + 46), limitedBy: plain.endIndex) ?? plain.endIndex
                    let prefix = snipStart > plain.startIndex ? "…" : ""
                    let suffix = snipEnd < plain.endIndex ? "…" : ""
                    let snippet = prefix + String(plain[snipStart..<snipEnd]) + suffix

                    found.append(
                        ReaderSearchMatch(
                            chapterIndex: ch.index,
                            chapterTitle: ch.title,
                            snippet: snippet,
                            localRatio: ratio,
                            occurrenceIndexInChapter: occurrenceInChapter
                        )
                    )
                    occurrenceInChapter += 1
                    searchStart = range.upperBound
                    if found.count >= 120 { break }
                }
                if found.count >= 120 { break }
            }

            let results = found
            await MainActor.run {
                searchMatches = results
                isSearchingInBook = false
            }
        }
    }

    private func selectSearchMatch(at index: Int) {
        guard index >= 0 && index < searchMatches.count else { return }
        let match = searchMatches[index]
        let needle = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return }

        activeSearchMatchIndex = index
        isSearchModeActive = true
        showSearchSheet = false
        showHUD = false
        bridge.loadChapter(
            match.chapterIndex,
            jump: .searchMatch(keyword: needle, occurrenceIndex: match.occurrenceIndexInChapter)
        )
    }

    private func stepSearchMatch(delta: Int) {
        guard !searchMatches.isEmpty else { return }
        let cur = activeSearchMatchIndex ?? 0
        let next = (cur + delta + searchMatches.count) % searchMatches.count
        selectSearchMatch(at: next)
    }

    private func exitSearchMode() {
        isSearchModeActive = false
        activeSearchMatchIndex = nil
        showSearchSheet = false
        bridge.clearSearchHighlights()
    }

    // MARK: - Book Loading & Navigation Logic

    private func openAndParseBook() async {
        isLoadingBook = true
        parseError = nil
        let currentRec = activeRecord ?? record
        activeRecord = currentRec
        let fileURL = downloadStore.localFileURL(for: currentRec)

        // Ensure metadata exists in ReadingAnalyticsStore
        analyticsStore.upsertBookMetadata(
            bookId: currentRec.bookId,
            title: currentRec.title,
            authors: currentRec.authors.components(separatedBy: " / ").filter { !$0.isEmpty },
            seriesName: currentRec.seriesName,
            seriesIndex: currentRec.seriesIndex
        )

        do {
            let parsed = try await Task.detached(priority: .userInitiated) {
                try EbookParser.parse(
                    bookId: currentRec.bookId,
                    fallbackTitle: currentRec.title,
                    fallbackAuthor: currentRec.authors,
                    format: currentRec.format,
                    fileURL: fileURL
                )
            }.value

            parsedBook = parsed
            isLoadingBook = false

            let saved = analyticsStore.stats(for: currentRec.bookId)
            sessionStartedAt = Date()
            lastHeartbeatAt = Date()
            sessionStartProgress = saved?.currentProgress ?? 0
            globalProgress = saved?.currentProgress ?? 0

            if !parsed.isPDF {
                setupBridgeCallbacks(book: parsed)
                let startChapter = min(max(0, saved?.currentChapterIndex ?? 0), max(0, parsed.chapters.count - 1))
                let startPage = max(0, saved?.currentPageInChapter ?? 0)
                lastObservedChapterIndex = startChapter
                lastObservedPageIndex = startPage
                currentChapterTitle = parsed.chapters[startChapter].title
                // Brief yield so WKWebView finishes makeUIView before first load
                try? await Task.sleep(nanoseconds: 80_000_000)

                if let snippet = saved?.pendingRelocatedSnippet, !snippet.isEmpty {
                    let ratio = saved?.pendingRelocatedRatio ?? 0
                    bridge.loadChapter(startChapter, jump: .textAnchor(snippet: snippet, fallbackRatio: ratio))
                    analyticsStore.consumePendingRelocation(bookId: currentRec.bookId)
                } else if let ratio = saved?.pendingRelocatedRatio {
                    bridge.loadChapter(startChapter, jump: .ratio(ratio))
                    analyticsStore.consumePendingRelocation(bookId: currentRec.bookId)
                } else {
                    bridge.loadChapter(startChapter, jump: .page(startPage))
                }
            } else {
                analyticsStore.consumePendingRelocation(bookId: currentRec.bookId)
            }

            startHeartbeatLoop()

            // Non-blocking background check: if the book was edited on PC, auto-update & relocate seamlessly!
            Task {
                await checkRemoteUpdateWhileReading(currentRecord: currentRec)
            }
        } catch {
            parseError = error.localizedDescription
            isLoadingBook = false
        }
    }

    private func checkRemoteUpdateWhileReading(currentRecord: DownloadRecord) async {
        guard let synced = await appState.syncSingleBookshelfRecordIfUpdated(currentRecord) else {
            return
        }
        let updatedRec = synced.updatedRecord
        let updatedURL = downloadStore.localFileURL(for: updatedRec)

        guard let newParsed = try? await Task.detached(priority: .userInitiated, operation: {
            try EbookParser.parse(
                bookId: updatedRec.bookId,
                fallbackTitle: updatedRec.title,
                fallbackAuthor: updatedRec.authors,
                format: updatedRec.format,
                fileURL: updatedURL
            )
        }).value else { return }

        // Re-run relocation using the user's live in-reader anchor in case they flipped pages during download
        var liveStats = analyticsStore.stats(for: updatedRec.bookId)
        if let liveAnchor = buildCurrentContentAnchor() {
            liveStats?.readingAnchor = liveAnchor
        }
        let finalRelocated: RelocatedBookPositions
        if let stats = liveStats {
            finalRelocated = await Task.detached(priority: .userInitiated) {
                ContentAnchorRelocator.relocateAll(stats: stats, in: newParsed)
            }.value
            analyticsStore.applyRelocatedPositions(bookId: updatedRec.bookId, relocated: finalRelocated)
        } else {
            finalRelocated = synced.relocated
        }

        activeRecord = updatedRec
        chapterPlainTextCache.removeAll()
        parsedBook = newParsed
        bridge.resetForBookReload()
        readerBookVersion = UUID()

        if newParsed.isPDF {
            if let page = finalRelocated.readingPosition?.pdfPageIndex {
                pdfJumpTarget = page
            }
        } else {
            setupBridgeCallbacks(book: newParsed)
            let targetChapter = min(
                max(0, finalRelocated.readingPosition?.chapterIndex ?? bridge.currentChapterIndex),
                max(0, newParsed.chapters.count - 1)
            )
            currentChapterTitle = newParsed.chapters[targetChapter].title
            try? await Task.sleep(nanoseconds: 100_000_000)
            if let pos = finalRelocated.readingPosition {
                if !pos.matchedSnippet.isEmpty {
                    bridge.loadChapter(targetChapter, jump: .textAnchor(snippet: pos.matchedSnippet, fallbackRatio: pos.localRatio))
                } else {
                    bridge.loadChapter(targetChapter, jump: .ratio(pos.localRatio))
                }
            } else {
                bridge.loadChapter(targetChapter, jump: .ratio(globalProgress))
            }
        }

        analyticsStore.consumePendingRelocation(bookId: updatedRec.bookId)
        FolioHaptics.success()
        showToast("检测到书籍已更新，已自动同步并恢复阅读位置与书签")
    }

    private func buildCurrentContentAnchor() -> ReadingContentAnchor? {
        if parsedBook?.isPDF == true, let pdfURL = parsedBook?.pdfURL {
            guard let doc = PDFDocument(url: pdfURL),
                  let raw = doc.page(at: pdfCurrentPage)?.string else { return nil }
            let cleaned = raw.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard cleaned.count >= 8 else { return nil }
            return ReadingContentAnchor(
                centerExcerpt: String(cleaned.prefix(200)),
                beforeContext: "",
                afterContext: String(cleaned.dropFirst(min(200, cleaned.count)).prefix(140)),
                chapterTitle: currentChapterTitle,
                approximateGlobalProgress: globalProgress
            )
        }
        let center = bridge.currentAnchorCenter.isEmpty ? bridge.currentExcerpt : bridge.currentAnchorCenter
        let anchor = ReadingContentAnchor(
            centerExcerpt: center,
            beforeContext: bridge.currentAnchorBefore,
            afterContext: bridge.currentAnchorAfter,
            chapterTitle: currentChapterTitle,
            approximateGlobalProgress: globalProgress
        )
        return anchor.hasUsableText ? anchor : nil
    }

    private func setupBridgeCallbacks(book: ParsedBook) {
        bridge.onToggleHUD = {
            withAnimation(.easeInOut(duration: 0.22)) {
                showHUD.toggle()
            }
        }

        bridge.onPageChanged = { chapterIdx, page, totalPages, ratio, _ in
            guard chapterIdx >= 0 && chapterIdx < book.chapters.count else { return }
            let ch = book.chapters[chapterIdx]
            currentChapterTitle = ch.title
            let span = max(0.0001, ch.endGlobalProgress - ch.startGlobalProgress)
            let prog = min(1.0, max(0.0, ch.startGlobalProgress + ratio * span))
            globalProgress = prog
            sessionPagesTurned += 1
            handleUserPageTurnCountdown(chapterIndex: chapterIdx, pageIndex: page)
            recordLiveTick(chapterIndex: chapterIdx, pageInChapter: page, chapterTitle: ch.title, progress: prog, pageDelta: 1)
        }

        bridge.onChapterEdge = { direction in
            if direction == "next" {
                let nextIdx = bridge.currentChapterIndex + 1
                if nextIdx < book.chapters.count {
                    FolioHaptics.light()
                    bridge.loadChapter(nextIdx, jump: .page(0))
                } else {
                    // Flipped past the very last page of the last chapter -> Celebration & Recommendations!
                    triggerBookFinished()
                }
            } else if direction == "prev" {
                let prevIdx = bridge.currentChapterIndex - 1
                if prevIdx >= 0 {
                    FolioHaptics.light()
                    bridge.loadChapter(prevIdx, jump: .page(-1))
                } else {
                    showToast("已经是第一页")
                }
            }
        }

        bridge.onIllustrationTapped = { src in
            if let img = resolveTappedIllustration(src: src, in: book) {
                FolioHaptics.light()
                withAnimation(.easeInOut(duration: 0.2)) {
                    lightboxImage = img
                }
            }
        }
    }

    private func jumpToIllustration(_ illus: BookIllustration) {
        guard let book = parsedBook, !book.isPDF else { return }
        currentChapterTitle = illus.chapterTitle
        globalProgress = illus.globalProgress
        bridge.loadChapter(illus.chapterIndex, jump: .illustration(illus.elementIndexInChapter))
        showToast("已定位至插画：\(illus.caption)")
    }

    private func jumpToGlobalProgress(_ progress: Double, in book: ParsedBook) {
        if book.isPDF {
            let page = Int((progress * Double(max(1, pdfTotalPages - 1))).rounded())
            pdfJumpTarget = page
            return
        }
        guard !book.chapters.isEmpty else { return }
        let target = book.chapters.first(where: { progress >= $0.startGlobalProgress && progress <= $0.endGlobalProgress })
            ?? (progress >= 1.0 ? book.chapters.last! : book.chapters.first!)
        let span = max(0.0001, target.endGlobalProgress - target.startGlobalProgress)
        let localRatio = min(1.0, max(0.0, (progress - target.startGlobalProgress) / span))
        bridge.loadChapter(target.index, jump: .ratio(localRatio))
    }

    private func jumpRelativeChapter(delta: Int) {
        guard let book = parsedBook else { return }
        if book.isPDF {
            let next = min(max(0, pdfCurrentPage + delta), max(0, pdfTotalPages - 1))
            pdfJumpTarget = next
            return
        }
        let target = bridge.currentChapterIndex + delta
        if target >= 0 && target < book.chapters.count {
            bridge.loadChapter(target, jump: .page(0))
        } else if target >= book.chapters.count {
            triggerBookFinished()
        }
    }

    private func chapterTitle(forProgress p: Double, in book: ParsedBook) -> String {
        if book.isPDF {
            let page = Int((p * Double(max(1, pdfTotalPages - 1))).rounded()) + 1
            return "第 \(page) / \(pdfTotalPages) 页"
        }
        return book.chapters.first(where: { p >= $0.startGlobalProgress && p <= $0.endGlobalProgress })?.title
            ?? book.chapters.last?.title
            ?? record.title
    }

    private func resolveTappedIllustration(src: String, in book: ParsedBook) -> UIImage? {
        let prefix = "\(ReaderSchemeHandler.scheme)://asset/"
        if src.hasPrefix(prefix) {
            let rel = String(src.dropFirst(prefix.count)).removingPercentEncoding ?? ""
            let full = book.rootDirectory.appendingPathComponent(rel)
            if let img = UIImage(contentsOfFile: full.path) { return img }
        }
        return nil
    }

    private func toggleBookmarkOrAddHighlight() {
        Task {
            let selected = await bridge.fetchSelectedText()
            let anchor = buildCurrentContentAnchor()
            if !selected.isEmpty {
                let hlAnchor = ReadingContentAnchor(
                    centerExcerpt: selected,
                    beforeContext: anchor?.beforeContext ?? "",
                    afterContext: anchor?.afterContext ?? "",
                    chapterTitle: currentChapterTitle,
                    approximateGlobalProgress: globalProgress
                )
                analyticsStore.addHighlight(
                    bookId: record.bookId,
                    chapterIndex: bridge.currentChapterIndex,
                    chapterTitle: currentChapterTitle,
                    progress: globalProgress,
                    text: selected,
                    anchor: hlAnchor
                )
                FolioHaptics.success()
                showToast("已保存划线标注")
            } else if let existing = currentPageBookmark {
                analyticsStore.removeBookmark(bookId: record.bookId, bookmarkId: existing.id)
                FolioHaptics.light()
                showToast("已取消本页书签")
            } else {
                let page = parsedBook?.isPDF == true ? pdfCurrentPage : bridge.currentPage
                let excerpt = bridge.currentExcerpt.isEmpty ? currentChapterTitle : bridge.currentExcerpt
                let localRatio = bridge.totalPagesInChapter > 1
                    ? Double(bridge.currentPage) / Double(bridge.totalPagesInChapter - 1)
                    : 0
                analyticsStore.addBookmark(
                    bookId: record.bookId,
                    chapterIndex: parsedBook?.isPDF == true ? 0 : bridge.currentChapterIndex,
                    chapterTitle: currentChapterTitle,
                    pageInChapter: page,
                    progress: globalProgress,
                    excerpt: excerpt,
                    anchor: anchor,
                    localRatioHint: parsedBook?.isPDF == true ? nil : localRatio
                )
                FolioHaptics.success()
                showToast("已添加本页书签")
            }
        }
    }

    private func triggerBookFinished() {
        flushSessionHeartbeat(commitSession: true)
        analyticsStore.markBookCompletedByReading(bookId: record.bookId)
        FolioHaptics.success()
        showFinishSheet = true
    }

    // MARK: - Reading Session Heartbeat & Persistence

    private func startHeartbeatLoop() {
        heartbeatTask?.cancel()
        heartbeatTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled else { break }
                if scenePhase == .active && !showFinishSheet {
                    flushSessionHeartbeat(commitSession: false)
                }
            }
        }
    }

    private func recordLiveTick(chapterIndex: Int, pageInChapter: Int, chapterTitle: String, progress: Double, pageDelta: Int) {
        let now = Date()
        let delta = min(120, max(0, now.timeIntervalSince(lastHeartbeatAt)))
        lastHeartbeatAt = now
        sessionSecondsAccumulated += delta

        analyticsStore.recordReadingProgress(
            bookId: record.bookId,
            chapterIndex: chapterIndex,
            pageInChapter: pageInChapter,
            chapterTitle: chapterTitle,
            progress: progress,
            deltaSeconds: delta,
            pagesTurnedDelta: pageDelta,
            anchor: buildCurrentContentAnchor()
        )
    }

    private func flushSessionHeartbeat(commitSession: Bool) {
        let now = Date()
        let delta = min(120, max(0, now.timeIntervalSince(lastHeartbeatAt)))
        lastHeartbeatAt = now
        sessionSecondsAccumulated += delta

        if delta >= 1 {
            let chIdx = parsedBook?.isPDF == true ? 0 : bridge.currentChapterIndex
            let pageIdx = parsedBook?.isPDF == true ? pdfCurrentPage : bridge.currentPage
            analyticsStore.recordReadingProgress(
                bookId: record.bookId,
                chapterIndex: chIdx,
                pageInChapter: pageIdx,
                chapterTitle: currentChapterTitle,
                progress: globalProgress,
                deltaSeconds: delta,
                pagesTurnedDelta: 0,
                anchor: buildCurrentContentAnchor()
            )
        }

        if commitSession && (sessionSecondsAccumulated >= 5 || sessionPagesTurned > 0) {
            analyticsStore.commitReadingSession(
                bookId: record.bookId,
                startedAt: sessionStartedAt,
                durationSeconds: sessionSecondsAccumulated,
                startProgress: sessionStartProgress,
                endProgress: globalProgress,
                pagesTurned: sessionPagesTurned
            )
            sessionSecondsAccumulated = 0
            sessionPagesTurned = 0
            sessionStartedAt = now
            sessionStartProgress = globalProgress
        }
    }

    private func commitAndDismiss() {
        flushSessionHeartbeat(commitSession: true)
        appState.backupManager.scheduleAutoBackup(appState: appState, delaySeconds: 0.4)
        dismiss()
    }

    private func customFontCSSIfNeeded(_ fontId: String) -> String? {
        if ReaderFontOption.catalog.contains(where: { $0.id == fontId }) { return nil }
        return "'\(fontId)', 'Songti SC', serif"
    }

    private func showToast(_ text: String) {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
            readerToast = text
        }
        Task {
            try? await Task.sleep(nanoseconds: 1_900_000_000)
            withAnimation(.easeOut) {
                if readerToast == text { readerToast = nil }
            }
        }
    }
}

// MARK: - Interactive Progress Bar with Glowing Illustration Markers

private struct IllustrationProgressScrubber: View {
    let progress: Double
    let illustrations: [BookIllustration]
    let onScrubChanged: (Double, BookIllustration?) -> Void
    let onScrubEnded: (Double, BookIllustration?) -> Void

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let clamped = min(1, max(0, progress))

            ZStack(alignment: .leading) {
                // Base track
                Capsule()
                    .fill(Color.secondary.opacity(0.22))
                    .frame(height: 5)

                // Filled track
                Capsule()
                    .fill(FolioTheme.accent)
                    .frame(width: max(5, width * clamped), height: 5)

                // Special illustration marker diamonds along the progress bar!
                ForEach(illustrations) { illus in
                    let x = width * min(1, max(0, illus.globalProgress))
                    Image(systemName: "diamond.fill")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.orange)
                        .shadow(color: .orange.opacity(0.55), radius: 3)
                        .position(x: x, y: geo.size.height / 2)
                }

                // Scrubber thumb
                Circle()
                    .fill(.white)
                    .frame(width: 20, height: 20)
                    .overlay(Circle().strokeBorder(FolioTheme.accent, lineWidth: 2.5))
                    .shadow(color: Color.black.opacity(0.22), radius: 4, x: 0, y: 2)
                    .position(x: width * clamped, y: geo.size.height / 2)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let rawP = min(1, max(0, value.location.x / width))
                        let snapped = nearestIllustration(to: rawP)
                        onScrubChanged(snapped?.globalProgress ?? rawP, snapped)
                    }
                    .onEnded { value in
                        let rawP = min(1, max(0, value.location.x / width))
                        let snapped = nearestIllustration(to: rawP)
                        onScrubEnded(snapped?.globalProgress ?? rawP, snapped)
                    }
            )
        }
        .frame(height: 30)
    }

    private func nearestIllustration(to progress: Double) -> BookIllustration? {
        guard !illustrations.isEmpty else { return nil }
        let threshold = 0.026
        return illustrations
            .map { ($0, abs($0.globalProgress - progress)) }
            .filter { $0.1 <= threshold }
            .min(by: { $0.1 < $1.1 })?
            .0
    }
}

// MARK: - Zero-Lag Apple Books `Aa` Appearance & Top-First Font Picker Sheet

private struct ReaderAppearanceSheet: View {
    @Binding var settings: ReaderSettings
    let onLiveChange: () -> Void
    let onCommitSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var screenBrightness: Double = Double(UIScreen.main.brightness)
    @State private var customFontNames: [String] = []
    @State private var showFontImporter: Bool = false
    @State private var selectedFontGroup: Int = 0

    private static let bundledChineseFonts: [ReaderFontOption] =
        ReaderFontOption.catalog.filter { $0.bundledFileName != nil }
    private static let systemChineseFonts: [ReaderFontOption] =
        ReaderFontOption.catalog.filter { $0.bundledFileName == nil && $0.isChinesePrimary }
    private static let westernFonts: [ReaderFontOption] =
        ReaderFontOption.catalog.filter { !$0.isChinesePrimary }

    private var sectionBackground: Color {
        Color(uiColor: .secondarySystemGroupedBackground)
    }

    private var activeFonts: [ReaderFontOption] {
        switch selectedFontGroup {
        case 0: return Self.bundledChineseFonts
        case 1: return Self.systemChineseFonts
        default: return Self.westernFonts
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    // 1. TOP SECTION: Font Size + Live Font Selector (Positioned at the very top for instant live preview!)
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 10) {
                            Text("字号 \(Int(settings.fontSize))")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 54, alignment: .leading)

                            Button {
                                FolioHaptics.light()
                                settings.fontSize = max(13, settings.fontSize - 1)
                                onLiveChange()
                                onCommitSave()
                            } label: {
                                Text("A-")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(.primary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(Capsule().fill(Color.secondary.opacity(0.14)))
                            }
                            .buttonStyle(.plain)

                            Button {
                                FolioHaptics.light()
                                settings.fontSize = min(32, settings.fontSize + 1)
                                onLiveChange()
                                onCommitSave()
                            } label: {
                                Text("A+")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(.primary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(Capsule().fill(Color.secondary.opacity(0.14)))
                            }
                            .buttonStyle(.plain)

                            Button {
                                showFontImporter = true
                            } label: {
                                Image(systemName: "plus.circle")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(FolioTheme.accent)
                                    .frame(width: 34, height: 34)
                                    .background(Circle().fill(FolioTheme.accent.opacity(0.12)))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("导入自定义字体")
                        }

                        // Compact font category pills
                        HStack(spacing: 6) {
                            fontGroupPill(title: "精选中文", index: 0)
                            fontGroupPill(title: "系统中文", index: 1)
                            fontGroupPill(title: "经典西文", index: 2)
                            if !customFontNames.isEmpty {
                                fontGroupPill(title: "自定义(\(customFontNames.count))", index: 3)
                            }
                            Spacer(minLength: 0)
                        }

                        // Lightweight horizontal font strip so you can preview every font while reading the upper half of the screen
                        if selectedFontGroup == 3 {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(customFontNames, id: \.self) { name in
                                        let selected = settings.fontId == name
                                        Button {
                                            FolioHaptics.selection()
                                            settings.fontId = name
                                            onLiveChange()
                                            onCommitSave()
                                        } label: {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(name)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(selected ? .white : .primary)
                                                    .lineLimit(1)
                                                Text("自定义导入")
                                                    .font(.system(size: 10))
                                                    .foregroundStyle(selected ? .white.opacity(0.85) : .secondary)
                                            }
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 9)
                                            .background(
                                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                    .fill(selected ? FolioTheme.accent : Color.secondary.opacity(0.11))
                                            )
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        } else {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(activeFonts) { font in
                                        let selected = settings.fontId == font.id
                                        Button {
                                            FolioHaptics.selection()
                                            settings.fontId = font.id
                                            onLiveChange()
                                            onCommitSave()
                                        } label: {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(font.displayName)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(selected ? .white : .primary)
                                                    .lineLimit(1)
                                                Text(font.subtitle)
                                                    .font(.system(size: 10))
                                                    .foregroundStyle(selected ? .white.opacity(0.85) : .secondary)
                                                    .lineLimit(1)
                                            }
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 9)
                                            .background(
                                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                    .fill(selected ? FolioTheme.accent : Color.secondary.opacity(0.11))
                                            )
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(sectionBackground))

                    // 2. 5 Apple Books Themes
                    VStack(alignment: .leading, spacing: 10) {
                        Text("阅读主题")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 9) {
                            ForEach(ReaderTheme.allCases) { theme in
                                let selected = settings.theme == theme
                                Button {
                                    FolioHaptics.selection()
                                    settings.theme = theme
                                    onLiveChange()
                                    onCommitSave()
                                } label: {
                                    VStack(spacing: 5) {
                                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                                            .fill(theme.backgroundColor)
                                            .frame(height: 40)
                                            .overlay(
                                                Text("永")
                                                    .font(.system(.headline, design: .serif, weight: .semibold))
                                                    .foregroundStyle(theme.textColor)
                                            )
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                                    .strokeBorder(selected ? FolioTheme.accent : Color.secondary.opacity(0.28), lineWidth: selected ? 2.2 : 0.8)
                                            )
                                        Text(theme.title)
                                            .font(.caption2.weight(selected ? .bold : .medium))
                                            .foregroundStyle(selected ? FolioTheme.accent : .secondary)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(sectionBackground))

                    // 2b. Reader HUD Layout Mode (Classic vs One-Handed Ergonomic Bottom Dock)
                    VStack(alignment: .leading, spacing: 10) {
                        Text("界面操作布局")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            ForEach(ReaderHUDLayoutMode.allCases) { mode in
                                let selected = settings.hudLayoutMode == mode
                                Button {
                                    FolioHaptics.selection()
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                                        settings.hudLayoutMode = mode
                                    }
                                    onCommitSave()
                                } label: {
                                    HStack(spacing: 9) {
                                        Image(systemName: mode.systemImage)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(selected ? .white : FolioTheme.accent)
                                            .frame(width: 28, height: 28)
                                            .background(
                                                Circle().fill(selected ? Color.white.opacity(0.22) : FolioTheme.accent.opacity(0.12))
                                            )
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(mode.title)
                                                .font(.caption.weight(.bold))
                                                .foregroundStyle(selected ? .white : .primary)
                                            Text(mode.subtitle)
                                                .font(.system(size: 10))
                                                .foregroundStyle(selected ? .white.opacity(0.85) : .secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 10)
                                    .background(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .fill(selected ? FolioTheme.accent : Color.secondary.opacity(0.10))
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(sectionBackground))

                    // 3. Page-Turn Animation Style (5 Modes: Slide / Card / Curl / Fade / Scroll)
                    VStack(alignment: .leading, spacing: 10) {
                        Text("翻页动效")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            ForEach(PageTurnStyle.allCases) { style in
                                let selected = settings.pageTurnStyle == style
                                Button {
                                    FolioHaptics.selection()
                                    settings.pageTurnStyle = style
                                    onLiveChange()
                                    onCommitSave()
                                } label: {
                                    VStack(spacing: 4) {
                                        Image(systemName: style.systemImage)
                                            .font(.caption)
                                        Text(style.title)
                                            .font(.system(size: 11, weight: .semibold))
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(selected ? .white : .primary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                                    .background(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(selected ? FolioTheme.accent : Color.secondary.opacity(0.11))
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(sectionBackground))

                    // 4. Typography Fine-Tuning
                    VStack(alignment: .leading, spacing: 12) {
                        Text("排版微调")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)

                        HStack {
                            Text("行距 \(String(format: "%.2f", settings.lineHeight))")
                                .font(.caption.weight(.medium))
                                .frame(width: 66, alignment: .leading)
                            Slider(value: $settings.lineHeight, in: 1.3...2.4, step: 0.05) { editing in
                                if !editing { onCommitSave() }
                            }
                            .tint(FolioTheme.accent)
                            .onChange(of: settings.lineHeight) { _, _ in onLiveChange() }
                        }

                        HStack {
                            Text("边距 \(Int(settings.horizontalMargin))")
                                .font(.caption.weight(.medium))
                                .frame(width: 66, alignment: .leading)
                            Slider(value: $settings.horizontalMargin, in: 12...38, step: 2) { editing in
                                if !editing { onCommitSave() }
                            }
                            .tint(FolioTheme.accent)
                            .onChange(of: settings.horizontalMargin) { _, _ in onLiveChange() }
                        }

                        Picker("对齐", selection: $settings.textAlignment) {
                            ForEach(ReaderTextAlignment.allCases) { a in
                                Text(a.title).tag(a)
                            }
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: settings.textAlignment) { _, _ in
                            onLiveChange()
                            onCommitSave()
                        }

                        Toggle("首行缩进两格", isOn: $settings.enableFirstLineIndent)
                            .font(.caption.weight(.medium))
                            .tint(FolioTheme.accent)
                            .onChange(of: settings.enableFirstLineIndent) { _, _ in
                                onLiveChange()
                                onCommitSave()
                            }
                    }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(sectionBackground))

                    // 5. Screen Brightness
                    VStack(alignment: .leading, spacing: 8) {
                        Text("屏幕亮度")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 12) {
                            Image(systemName: "sun.min")
                                .foregroundStyle(.secondary)
                            Slider(value: $screenBrightness, in: 0.05...1.0)
                                .tint(FolioTheme.accent)
                                .onChange(of: screenBrightness) { _, v in
                                    UIScreen.main.brightness = CGFloat(v)
                                }
                            Image(systemName: "sun.max.fill")
                                .foregroundStyle(.orange)
                        }
                    }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(sectionBackground))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .scrollIndicators(.hidden)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("字体与主题")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        onCommitSave()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .fileImporter(
                isPresented: $showFontImporter,
                allowedContentTypes: [.font, .data],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    importCustomFont(from: url)
                }
            }
            .onAppear {
                loadCustomFontNames()
                syncSelectedFontGroup()
            }
            .onDisappear {
                onCommitSave()
            }
        }
    }

    private func fontGroupPill(title: String, index: Int) -> some View {
        let active = selectedFontGroup == index
        return Button {
            FolioHaptics.selection()
            selectedFontGroup = index
        } label: {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(active ? .white : .secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(active ? FolioTheme.accent : Color.secondary.opacity(0.12))
                )
        }
        .buttonStyle(.plain)
    }

    private func syncSelectedFontGroup() {
        if Self.bundledChineseFonts.contains(where: { $0.id == settings.fontId }) {
            selectedFontGroup = 0
        } else if Self.systemChineseFonts.contains(where: { $0.id == settings.fontId }) {
            selectedFontGroup = 1
        } else if Self.westernFonts.contains(where: { $0.id == settings.fontId }) {
            selectedFontGroup = 2
        } else if customFontNames.contains(settings.fontId) {
            selectedFontGroup = 3
        }
    }

    private func loadCustomFontNames() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("CustomFonts", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        customFontNames = files.map { $0.deletingPathExtension().lastPathComponent }.sorted()
    }

    private func importCustomFont(from url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("CustomFonts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(url.lastPathComponent)
        try? FileManager.default.removeItem(at: dest)
        if (try? FileManager.default.copyItem(at: url, to: dest)) != nil {
            loadCustomFontNames()
            settings.fontId = dest.deletingPathExtension().lastPathComponent
            selectedFontGroup = 3
            onLiveChange()
            onCommitSave()
        }
    }
}

// MARK: - TOC, Illustrations Gallery & Bookmarks Sheet

private struct ReaderTOCSheet: View {
    let book: ParsedBook
    let currentChapterIndex: Int
    let stats: BookReadingStats?
    let onSelectChapter: (Int) -> Void
    let onSelectIllustration: (BookIllustration) -> Void
    let onSelectBookmark: (BookBookmark) -> Void
    let onDeleteBookmark: (UUID) -> Void
    let onDeleteHighlight: (UUID) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab: Int = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                Picker("", selection: $selectedTab) {
                    Text("目录 (\(book.chapters.count))").tag(0)
                    Text("插画 (\(book.allIllustrations.count))").tag(1)
                    Text("书签与划线").tag(2)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)

                if selectedTab == 0 {
                    ScrollViewReader { scrollProxy in
                        List(book.chapters) { chapter in
                            let isCurrent = chapter.index == currentChapterIndex
                            Button {
                                FolioHaptics.light()
                                onSelectChapter(chapter.index)
                            } label: {
                                HStack(spacing: 10) {
                                    if isCurrent {
                                        Capsule()
                                            .fill(FolioTheme.accent)
                                            .frame(width: 3.5, height: 20)
                                    }

                                    Text(chapter.title)
                                        .font(.subheadline.weight(isCurrent ? .bold : .regular))
                                        .foregroundStyle(isCurrent ? FolioTheme.accent : .primary)
                                        .lineLimit(2)

                                    Spacer()

                                    // Illustration marker badge directly in the TOC row!
                                    if chapter.hasIllustrations {
                                        HStack(spacing: 3) {
                                            Image(systemName: "photo.fill")
                                                .font(.system(size: 10))
                                            Text("\(chapter.illustrations.count)")
                                                .font(.caption2.weight(.bold).monospacedDigit())
                                        }
                                        .foregroundStyle(.orange)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(Capsule().fill(Color.orange.opacity(0.14)))
                                    }

                                    if isCurrent {
                                        Text("当前")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2.5)
                                            .background(Capsule().fill(FolioTheme.accent))
                                    }
                                }
                                .padding(.vertical, 3)
                            }
                            .id(chapter.index)
                            .listRowBackground(isCurrent ? FolioTheme.accent.opacity(0.08) : Color.clear)
                        }
                        .listStyle(.plain)
                        .onAppear {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                                scrollProxy.scrollTo(currentChapterIndex, anchor: .center)
                            }
                        }
                        .onChange(of: selectedTab) { _, tab in
                            if tab == 0 {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                    scrollProxy.scrollTo(currentChapterIndex, anchor: .center)
                                }
                            }
                        }
                    }
                } else if selectedTab == 1 {
                    if book.allIllustrations.isEmpty {
                        VStack(spacing: 10) {
                            Spacer()
                            Image(systemName: "photo.on.rectangle.angled")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                            Text("本书未检测到插画")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                    } else {
                        ScrollView {
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 14) {
                                ForEach(book.allIllustrations) { illus in
                                    Button {
                                        FolioHaptics.light()
                                        onSelectIllustration(illus)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 6) {
                                            if let img = UIImage(contentsOfFile: illus.imageURL.path) {
                                                Image(uiImage: img)
                                                    .resizable()
                                                    .scaledToFit()
                                                    .frame(maxWidth: .infinity)
                                                    .frame(height: 150)
                                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                            }
                                            Text(illus.chapterTitle)
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text("位于 \(Int((illus.globalProgress * 100).rounded()))%")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        .padding(10)
                                        .background(
                                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                .fill(Color(uiColor: .secondarySystemGroupedBackground))
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(16)
                        }
                    }
                } else {
                    List {
                        Section("书签（\(stats?.bookmarks.count ?? 0)）") {
                            if let bms = stats?.bookmarks, !bms.isEmpty {
                                ForEach(bms) { bm in
                                    Button {
                                        onSelectBookmark(bm)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack {
                                                Text(bm.chapterTitle)
                                                    .font(.caption.weight(.bold))
                                                    .foregroundStyle(FolioTheme.accent)
                                                Spacer()
                                                Text("\(Int((bm.progress * 100).rounded()))%")
                                                    .font(.caption2.monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                            }
                                            if !bm.excerpt.isEmpty {
                                                Text(bm.excerpt)
                                                    .font(.caption)
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(2)
                                            }
                                        }
                                    }
                                    .swipeActions {
                                        Button("删除", role: .destructive) { onDeleteBookmark(bm.id) }
                                    }
                                }
                            } else {
                                Text("点击右上角书签图标即可添加书签")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Section("划线标注（\(stats?.highlights.count ?? 0)）") {
                            if let hls = stats?.highlights, !hls.isEmpty {
                                ForEach(hls) { hl in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(hl.text)
                                            .font(.subheadline)
                                            .lineLimit(4)
                                        Text("\(hl.chapterTitle) · \(Int((hl.progress * 100).rounded()))%")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    .copyableText(hl.text, label: "划线文字")
                                    .swipeActions {
                                        Button("删除", role: .destructive) { onDeleteHighlight(hl.id) }
                                    }
                                }
                            } else {
                                Text("选中正文文字后点击右上角书签图标即可保存划线")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("目录与导航")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Persistent In-Book Full-Text Search Sheet (With Highlighting & History)

private struct ReaderSearchSheet: View {
    let book: ParsedBook
    @Binding var query: String
    @Binding var matches: [ReaderSearchMatch]
    @Binding var activeMatchIndex: Int?
    @Binding var isSearching: Bool
    @Binding var history: [String]
    let onRunSearch: (String) -> Void
    let onSelectMatch: (Int) -> Void
    let onDeleteHistoryItem: (String) -> Void
    let onClearHistory: () -> Void
    let onCloseSearchMode: () -> Void

    @FocusState private var isFieldFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                // Search Input Bar
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("在全书正文中搜索…", text: $query)
                        .focused($isFieldFocused)
                        .submitLabel(.search)
                        .onSubmit {
                            onRunSearch(query)
                        }
                    if !query.isEmpty {
                        Button {
                            query = ""
                            matches = []
                            activeMatchIndex = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    Capsule().fill(Color(uiColor: .secondarySystemGroupedBackground))
                )
                .padding(.horizontal, 16)
                .padding(.top, 4)

                if isSearching {
                    ProgressView("搜索全书中…")
                        .padding(.top, 44)
                    Spacer()
                } else if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // Recent Search History View
                    if history.isEmpty {
                        Spacer()
                        VStack(spacing: 8) {
                            Image(systemName: "text.magnifyingglass")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary.opacity(0.6))
                            Text("输入关键词搜索全书内容")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    } else {
                        List {
                            Section {
                                ForEach(history, id: \.self) { item in
                                    HStack(spacing: 10) {
                                        Button {
                                            FolioHaptics.light()
                                            query = item
                                            onRunSearch(item)
                                        } label: {
                                            HStack(spacing: 8) {
                                                Image(systemName: "clock.arrow.circlepath")
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                Text(item)
                                                    .font(.subheadline)
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                                Spacer()
                                            }
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)

                                        Button {
                                            FolioHaptics.light()
                                            withAnimation {
                                                onDeleteHistoryItem(item)
                                            }
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(.secondary)
                                                .padding(6)
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("删除搜索记录 \(item)")
                                    }
                                    .swipeActions {
                                        Button("删除", role: .destructive) {
                                            onDeleteHistoryItem(item)
                                        }
                                    }
                                }
                            } header: {
                                HStack {
                                    Text("最近搜索（\(history.count)）")
                                    Spacer()
                                    Button("清空全部") {
                                        FolioHaptics.light()
                                        withAnimation {
                                            onClearHistory()
                                        }
                                    }
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.red)
                                }
                            }
                        }
                        .listStyle(.insetGrouped)
                    }
                } else if matches.isEmpty {
                    Spacer()
                    Text("未找到包含「\(query)」的段落")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                } else {
                    HStack {
                        Text("共找到 \(matches.count) 处匹配")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("点击跳转并高亮，返回仍保持搜索")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 18)

                    List(Array(matches.enumerated()), id: \.element.id) { idx, m in
                        let isCurrent = (activeMatchIndex == idx)
                        Button {
                            FolioHaptics.light()
                            onSelectMatch(idx)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(m.chapterTitle)
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(FolioTheme.accent)
                                        .lineLimit(1)
                                    Spacer()
                                    if isCurrent {
                                        Text("当前定位")
                                            .font(.system(size: 9, weight: .bold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Capsule().fill(FolioTheme.accent))
                                    }
                                }
                                Text(highlightedSnippet(m.snippet, keyword: query))
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .lineLimit(3)
                                    .lineSpacing(2)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("书内搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") {
                        FolioHaptics.light()
                        onCloseSearchMode()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                if query.isEmpty {
                    isFieldFocused = true
                }
            }
        }
    }

    private func highlightedSnippet(_ snippet: String, keyword: String) -> AttributedString {
        var attributed = AttributedString(snippet)
        let needle = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return attributed }

        var searchRange = attributed.startIndex..<attributed.endIndex
        while let foundRange = attributed[searchRange].range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) {
            attributed[foundRange].backgroundColor = Color.orange.opacity(0.28)
            attributed[foundRange].foregroundColor = FolioTheme.accent
            attributed[foundRange].inlinePresentationIntent = .stronglyEmphasized
            if foundRange.upperBound < attributed.endIndex {
                searchRange = foundRange.upperBound..<attributed.endIndex
            } else {
                break
            }
        }
        return attributed
    }
}

// MARK: - Pinch-to-Zoom Full-Screen Illustration Lightbox

private struct IllustrationLightboxView: View {
    let image: UIImage
    let onClose: () -> Void

    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var showShare: Bool = false

    var body: some View {
        ZStack {
            Color.black.opacity(0.94)
                .ignoresSafeArea()
                .onTapGesture { onClose() }

            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .scaleEffect(scale)
                .gesture(
                    MagnificationGesture()
                        .onChanged { val in
                            scale = min(4.5, max(1.0, lastScale * val))
                        }
                        .onEnded { _ in
                            lastScale = scale
                        }
                )
                .onTapGesture(count: 2) {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        scale = scale > 1.2 ? 1.0 : 2.4
                        lastScale = scale
                    }
                }

            VStack {
                HStack {
                    Button {
                        onClose()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(Circle().fill(Color.white.opacity(0.18)))
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button {
                        showShare = true
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(Circle().fill(Color.white.opacity(0.18)))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
                Spacer()
            }
        }
        .sheet(isPresented: $showShare) {
            ShareSheet(activityItems: [image])
                .presentationDetents([.medium, .large])
        }
    }
}
