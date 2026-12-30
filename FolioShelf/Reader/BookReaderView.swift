import SwiftUI
import UniformTypeIdentifiers

/// Full-screen Apple Books-inspired Ebook Reader supporting:
/// - EPUB / TXT / PDF / CBZ / FB2 / HTML
/// - 16 curated Chinese & Western fonts (led by 京华老宋体, 霞鹜文楷, 汇文明朝体, 思源宋体, 仓耳今楷, 思源黑体) + custom font import
/// - 5 Apple Books themes, 4 smooth page-turn animations (Slide / 3D Curl / Fade / Vertical Scroll)
/// - Illustration markers in TOC titles AND along the progress scrubber with live pop-up illustration thumbnails!
/// - Live reading telemetry, dynamic status syncing, bookmarks, highlights, in-book search, and End-of-Book Celebration & Recommendations!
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

    @State private var settings: ReaderSettings = .load()
    @StateObject private var bridge = ReaderBridgeController()

    // HUD & Sheets
    @State private var showHUD: Bool = false
    @State private var showAppearanceSheet: Bool = false
    @State private var showTOCSheet: Bool = false
    @State private var showSearchSheet: Bool = false
    @State private var showFinishSheet: Bool = false
    @State private var lightboxImage: UIImage?
    @State private var readerToast: String?

    // Reading Progress & Telemetry
    @State private var globalProgress: Double = 0
    @State private var currentChapterTitle: String = ""
    @State private var pdfCurrentPage: Int = 0
    @State private var pdfTotalPages: Int = 1
    @State private var pdfJumpTarget: Int? = nil

    // Interactive Scrubber & Illustration Thumbnail Popup
    @State private var isScrubbing: Bool = false
    @State private var scrubProgress: Double = 0
    @State private var hoveredIllustration: BookIllustration? = nil
    @State private var hoveredIllusImage: UIImage? = nil

    // Session timing
    @State private var sessionStartedAt: Date = Date()
    @State private var sessionStartProgress: Double = 0
    @State private var lastHeartbeatAt: Date = Date()
    @State private var sessionPagesTurned: Int = 0
    @State private var sessionSecondsAccumulated: TimeInterval = 0
    @State private var heartbeatTask: Task<Void, Never>?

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
                            if page != prev { sessionPagesTurned += 1 }
                            recordLiveTick(chapterIndex: 0, pageInChapter: page, chapterTitle: currentChapterTitle, progress: prog, pageDelta: page != prev ? 1 : 0)
                        },
                        onToggleHUD: {
                            withAnimation(.easeInOut(duration: 0.22)) { showHUD.toggle() }
                        },
                        onReachedEnd: {
                            triggerBookFinished()
                        }
                    )
                    .ignoresSafeArea()
                } else {
                    ReaderWebView(
                        parsedBook: book,
                        initialSettings: settings,
                        controller: bridge
                    )
                    .ignoresSafeArea()
                }

                // Subtle Apple Books Reading Footer & Header (visible when HUD is hidden)
                if !showHUD && settings.showFooterInfo {
                    ambientReadingChrome
                }

                // Interactive Apple Books HUD (Top Bar + Bottom Scrubber with Illustration Markers)
                if showHUD {
                    readerHUDOverlay(book: book)
                        .transition(.opacity)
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
            ReaderAppearanceSheet(settings: $settings) {
                settings.save()
                bridge.applySettings(settings, customFontFamily: customFontCSSIfNeeded(settings.fontId))
            }
            .presentationDetents([.medium, .large])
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
                ReaderSearchSheet(book: book) { chapterIdx, ratio in
                    showSearchSheet = false
                    showHUD = false
                    bridge.loadChapter(chapterIdx, jump: .ratio(ratio))
                }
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

    // MARK: - Apple Books Liquid Glass HUD Overlay

    private func readerHUDOverlay(book: ParsedBook) -> some View {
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
                            .foregroundStyle(.primary)
                            .frame(width: 36, height: 36)
                            .liquidGlassCapsule()
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    FolioHaptics.light()
                    addBookmarkOrHighlight()
                } label: {
                    Image(systemName: "bookmark")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(width: 36, height: 36)
                        .liquidGlassCapsule()
                }
                .buttonStyle(.plain)

                Button {
                    FolioHaptics.light()
                    showTOCSheet = true
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "list.bullet")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .frame(width: 36, height: 36)
                            .liquidGlassCapsule()
                        if !book.allIllustrations.isEmpty {
                            Circle()
                                .fill(FolioTheme.accent)
                                .frame(width: 7, height: 7)
                                .offset(x: -2, y: 2)
                        }
                    }
                }
                .buttonStyle(.plain)

                Button {
                    FolioHaptics.light()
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

            // Bottom Interactive Progress Scrubber + Illustration Thumbnail Pop-Up
            VStack(spacing: 12) {
                // Floating Illustration Thumbnail Popup when scrubbing near an illustration marker!
                if isScrubbing {
                    scrubPreviewPopup(book: book)
                        .transition(.scale(scale: 0.92).combined(with: .opacity))
                }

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
                                isScrubbing = true
                                scrubProgress = newProgress
                                if snappedIllus?.id != hoveredIllustration?.id {
                                    hoveredIllustration = snappedIllus
                                    if let illus = snappedIllus {
                                        FolioHaptics.selection()
                                        hoveredIllusImage = UIImage(contentsOfFile: illus.imageURL.path)
                                    } else {
                                        hoveredIllusImage = nil
                                    }
                                }
                            },
                            onScrubEnded: { finalProgress, snappedIllus in
                                isScrubbing = false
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
                                Text("含 \(book.allIllustrations.count) 处插画标记 · 拖动可预览")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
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
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .liquidGlassCard(cornerRadius: 24, padding: 0)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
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
            VStack(spacing: 2) {
                Text(previewTitle)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text("\(Int((scrubProgress * 100).rounded()))%")
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundStyle(FolioTheme.accent)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .liquidGlassCapsule()
        }
    }

    // MARK: - Book Loading & Navigation Logic

    private func openAndParseBook() async {
        isLoadingBook = true
        parseError = nil
        let fileURL = downloadStore.localFileURL(for: record)

        // Ensure metadata exists in ReadingAnalyticsStore
        analyticsStore.upsertBookMetadata(
            bookId: record.bookId,
            title: record.title,
            authors: record.authors.components(separatedBy: " / ").filter { !$0.isEmpty },
            seriesName: record.seriesName,
            seriesIndex: record.seriesIndex
        )

        do {
            let parsed = try await Task.detached(priority: .userInitiated) {
                try EbookParser.parse(
                    bookId: record.bookId,
                    fallbackTitle: record.title,
                    fallbackAuthor: record.authors,
                    format: record.format,
                    fileURL: fileURL
                )
            }.value

            parsedBook = parsed
            isLoadingBook = false

            let saved = analyticsStore.stats(for: record.bookId)
            sessionStartedAt = Date()
            lastHeartbeatAt = Date()
            sessionStartProgress = saved?.currentProgress ?? 0
            globalProgress = saved?.currentProgress ?? 0

            if !parsed.isPDF {
                setupBridgeCallbacks(book: parsed)
                let startChapter = min(max(0, saved?.currentChapterIndex ?? 0), max(0, parsed.chapters.count - 1))
                let startPage = max(0, saved?.currentPageInChapter ?? 0)
                currentChapterTitle = parsed.chapters[startChapter].title
                // Brief yield so WKWebView finishes makeUIView before first load
                try? await Task.sleep(nanoseconds: 80_000_000)
                bridge.loadChapter(startChapter, jump: .page(startPage))
            }

            startHeartbeatLoop()
        } catch {
            parseError = error.localizedDescription
            isLoadingBook = false
        }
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

    private func addBookmarkOrHighlight() {
        Task {
            let selected = await bridge.fetchSelectedText()
            if !selected.isEmpty {
                analyticsStore.addHighlight(
                    bookId: record.bookId,
                    chapterIndex: bridge.currentChapterIndex,
                    chapterTitle: currentChapterTitle,
                    progress: globalProgress,
                    text: selected
                )
                FolioHaptics.success()
                showToast("已保存划线标注")
            } else {
                let page = parsedBook?.isPDF == true ? pdfCurrentPage : bridge.currentPage
                let excerpt = bridge.currentExcerpt.isEmpty ? currentChapterTitle : bridge.currentExcerpt
                analyticsStore.addBookmark(
                    bookId: record.bookId,
                    chapterIndex: parsedBook?.isPDF == true ? 0 : bridge.currentChapterIndex,
                    chapterTitle: currentChapterTitle,
                    pageInChapter: page,
                    progress: globalProgress,
                    excerpt: excerpt
                )
                FolioHaptics.success()
                showToast("已添加书签")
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
            pagesTurnedDelta: pageDelta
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
                pagesTurnedDelta: 0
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

// MARK: - Apple Books `Aa` Appearance & Font Picker Sheet

private struct ReaderAppearanceSheet: View {
    @Binding var settings: ReaderSettings
    let onChanged: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var screenBrightness: Double = Double(UIScreen.main.brightness)
    @State private var customFontNames: [String] = []
    @State private var showFontImporter: Bool = false

    private var bundledChineseFonts: [ReaderFontOption] {
        ReaderFontOption.catalog.filter { $0.bundledFileName != nil }
    }

    private var systemChineseFonts: [ReaderFontOption] {
        ReaderFontOption.catalog.filter { $0.bundledFileName == nil && $0.isChinesePrimary }
    }

    private var westernFonts: [ReaderFontOption] {
        ReaderFontOption.catalog.filter { !$0.isChinesePrimary }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Brightness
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
                    .liquidGlassCard(cornerRadius: 20, padding: 14)

                    // 5 Apple Books Themes
                    VStack(alignment: .leading, spacing: 10) {
                        Text("阅读主题")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            ForEach(ReaderTheme.allCases) { theme in
                                let selected = settings.theme == theme
                                Button {
                                    FolioHaptics.selection()
                                    settings.theme = theme
                                    onChanged()
                                } label: {
                                    VStack(spacing: 6) {
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(theme.backgroundColor)
                                            .frame(height: 44)
                                            .overlay(
                                                Text("永")
                                                    .font(.system(.headline, design: .serif, weight: .semibold))
                                                    .foregroundStyle(theme.textColor)
                                            )
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                    .strokeBorder(selected ? FolioTheme.accent : Color.secondary.opacity(0.25), lineWidth: selected ? 2.2 : 0.8)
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
                    .liquidGlassCard(cornerRadius: 20, padding: 14)

                    // Page-Turn Animation Style
                    VStack(alignment: .leading, spacing: 10) {
                        Text("翻页动效")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            ForEach(PageTurnStyle.allCases) { style in
                                let selected = settings.pageTurnStyle == style
                                Button {
                                    FolioHaptics.selection()
                                    settings.pageTurnStyle = style
                                    onChanged()
                                } label: {
                                    VStack(spacing: 4) {
                                        Image(systemName: style.systemImage)
                                            .font(.caption)
                                        Text(style.title)
                                            .font(.caption2.weight(.semibold))
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(selected ? .white : .primary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                                    .liquidGlassCapsule(isSelected: selected)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .liquidGlassCard(cornerRadius: 20, padding: 14)

                    // Font Size, Line Spacing, Margin, Alignment
                    VStack(alignment: .leading, spacing: 14) {
                        Text("排版微调")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)

                        HStack {
                            Text("字号 \(Int(settings.fontSize))")
                                .font(.caption.weight(.medium))
                                .frame(width: 64, alignment: .leading)
                            Button {
                                settings.fontSize = max(13, settings.fontSize - 1)
                                onChanged()
                            } label: {
                                Text("A-")
                                    .font(.subheadline.weight(.bold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .liquidGlassCapsule()
                            }
                            .buttonStyle(.plain)
                            Button {
                                settings.fontSize = min(32, settings.fontSize + 1)
                                onChanged()
                            } label: {
                                Text("A+")
                                    .font(.subheadline.weight(.bold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .liquidGlassCapsule()
                            }
                            .buttonStyle(.plain)
                        }

                        HStack {
                            Text("行距 \(String(format: "%.2f", settings.lineHeight))")
                                .font(.caption.weight(.medium))
                                .frame(width: 68, alignment: .leading)
                            Slider(value: $settings.lineHeight, in: 1.3...2.4, step: 0.05)
                                .tint(FolioTheme.accent)
                                .onChange(of: settings.lineHeight) { _, _ in onChanged() }
                        }

                        HStack {
                            Text("边距 \(Int(settings.horizontalMargin))")
                                .font(.caption.weight(.medium))
                                .frame(width: 68, alignment: .leading)
                            Slider(value: $settings.horizontalMargin, in: 12...38, step: 2)
                                .tint(FolioTheme.accent)
                                .onChange(of: settings.horizontalMargin) { _, _ in onChanged() }
                        }

                        HStack {
                            Picker("对齐", selection: $settings.textAlignment) {
                                ForEach(ReaderTextAlignment.allCases) { a in
                                    Text(a.title).tag(a)
                                }
                            }
                            .pickerStyle(.segmented)
                            .onChange(of: settings.textAlignment) { _, _ in onChanged() }
                        }

                        Toggle("首行缩进两格", isOn: $settings.enableFirstLineIndent)
                            .font(.caption.weight(.medium))
                            .tint(FolioTheme.accent)
                            .onChange(of: settings.enableFirstLineIndent) { _, _ in onChanged() }
                    }
                    .liquidGlassCard(cornerRadius: 20, padding: 14)

                    // Rich Chinese & Western Font Catalog
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            Text("精选字体（内置离线可用）")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                showFontImporter = true
                            } label: {
                                Label("导入字体", systemImage: "plus.circle")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(FolioTheme.accent)
                            }
                            .buttonStyle(.plain)
                        }

                        fontGrid(title: "特色中文出版字体", fonts: bundledChineseFonts)
                        fontGrid(title: "系统原生中文字体", fonts: systemChineseFonts)
                        fontGrid(title: "经典西文衬线", fonts: westernFonts)

                        if !customFontNames.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("已导入自定义字体")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                                    ForEach(customFontNames, id: \.self) { name in
                                        let selected = settings.fontId == name
                                        Button {
                                            FolioHaptics.selection()
                                            settings.fontId = name
                                            onChanged()
                                        } label: {
                                            Text(name)
                                                .font(.caption.weight(.semibold))
                                                .lineLimit(1)
                                                .foregroundStyle(selected ? .white : .primary)
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 10)
                                                .padding(.horizontal, 8)
                                                .liquidGlassCapsule(isSelected: selected)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }
                    .liquidGlassCard(cornerRadius: 20, padding: 14)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }
            .navigationTitle("主题与字体")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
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
            }
        }
    }

    private func fontGrid(title: String, fonts: [ReaderFontOption]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                ForEach(fonts) { font in
                    let selected = settings.fontId == font.id
                    Button {
                        FolioHaptics.selection()
                        settings.fontId = font.id
                        onChanged()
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
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .fill(selected ? FolioTheme.accent : Color.secondary.opacity(0.10))
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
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
            onChanged()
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
                    List(book.chapters) { chapter in
                        Button {
                            FolioHaptics.light()
                            onSelectChapter(chapter.index)
                        } label: {
                            HStack(spacing: 10) {
                                Text(chapter.title)
                                    .font(.subheadline.weight(chapter.index == currentChapterIndex ? .bold : .regular))
                                    .foregroundStyle(chapter.index == currentChapterIndex ? FolioTheme.accent : .primary)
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

                                if chapter.index == currentChapterIndex {
                                    Image(systemName: "bookmark.fill")
                                        .font(.caption2)
                                        .foregroundStyle(FolioTheme.accent)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .listStyle(.plain)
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
                                        .liquidGlassCard(cornerRadius: 16, padding: 0)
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

// MARK: - In-Book Full-Text Search Sheet

private struct ReaderSearchMatch: Identifiable {
    let id = UUID()
    let chapterIndex: Int
    let chapterTitle: String
    let snippet: String
    let localRatio: Double
}

private struct ReaderSearchSheet: View {
    let book: ParsedBook
    let onSelectMatch: (Int, Double) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query: String = ""
    @State private var matches: [ReaderSearchMatch] = []
    @State private var isSearching: Bool = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("在全书正文中搜索…", text: $query)
                        .submitLabel(.search)
                        .onSubmit { runSearch() }
                    if !query.isEmpty {
                        Button {
                            query = ""
                            matches = []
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
                .padding(.horizontal, 16)

                if isSearching {
                    ProgressView("搜索全书中…")
                        .padding(.top, 40)
                    Spacer()
                } else if matches.isEmpty {
                    Spacer()
                    Text(query.isEmpty ? "输入关键词搜索全书内容" : "未找到匹配段落")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                } else {
                    List(matches) { m in
                        Button {
                            onSelectMatch(m.chapterIndex, m.localRatio)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(m.chapterTitle)
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(FolioTheme.accent)
                                Text(m.snippet)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .lineLimit(3)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("书内搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func runSearch() {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return }
        isSearching = true
        let chapters = book.chapters
        Task.detached(priority: .userInitiated) {
            var found: [ReaderSearchMatch] = []
            for ch in chapters {
                guard let html = try? String(contentsOf: ch.fileURL, encoding: .utf8) else { continue }
                let plain = EbookParser.stripTagsQuick(html)
                let lowerPlain = plain.lowercased()
                let lowerNeedle = needle.lowercased()
                var searchStart = lowerPlain.startIndex
                var hitsInChapter = 0
                while hitsInChapter < 4,
                      let range = lowerPlain.range(of: lowerNeedle, range: searchStart..<lowerPlain.endIndex) {
                    let dist = lowerPlain.distance(from: lowerPlain.startIndex, to: range.lowerBound)
                    let ratio = Double(dist) / Double(max(1, lowerPlain.count))
                    let snipStart = plain.index(plain.startIndex, offsetBy: max(0, dist - 24), limitedBy: plain.endIndex) ?? plain.startIndex
                    let snipEnd = plain.index(plain.startIndex, offsetBy: min(plain.count, dist + needle.count + 48), limitedBy: plain.endIndex) ?? plain.endIndex
                    let snippet = "…" + String(plain[snipStart..<snipEnd]) + "…"
                    found.append(ReaderSearchMatch(chapterIndex: ch.index, chapterTitle: ch.title, snippet: snippet, localRatio: ratio))
                    hitsInChapter += 1
                    searchStart = range.upperBound
                    if found.count >= 80 { break }
                }
                if found.count >= 80 { break }
            }
            let results = found
            await MainActor.run {
                matches = results
                isSearching = false
            }
        }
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
