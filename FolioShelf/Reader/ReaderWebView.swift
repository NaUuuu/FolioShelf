import SwiftUI
import UIKit
import WebKit

enum ReaderJumpTarget {
    case page(Int)                                          // >=0 exact page, -1 means last page of chapter
    case ratio(Double)                                      // 0.0 ... 1.0
    case illustration(Int)                                  // DOM index of <img> / <image>
    case searchMatch(keyword: String, occurrenceIndex: Int) // Highlight keyword & jump to exact hit
    case textAnchor(snippet: String, fallbackRatio: Double) // Relocate to exact text snippet after book update
}

@MainActor
final class ReaderBridgeController: ObservableObject {
    weak var webView: WKWebView?
    weak var hostController: ReaderHostViewController?
    var schemeHandler: ReaderSchemeHandler?

    @Published var currentChapterIndex: Int = 0
    @Published var currentPage: Int = 0
    @Published var totalPagesInChapter: Int = 1
    @Published var currentExcerpt: String = ""
    var currentAnchorBefore: String = ""
    var currentAnchorCenter: String = ""
    var currentAnchorAfter: String = ""

    private var pendingJump: ReaderJumpTarget?
    private var pendingChapterIndex: Int?
    private var loadedChapterIndex: Int = -1
    var activeSearchKeyword: String? = nil

    var onPageChanged: ((Int, Int, Int, Double, String) -> Void)?
    var onChapterEdge: ((String) -> Void)?
    var onToggleHUD: (() -> Void)?
    var onIllustrationTapped: ((String) -> Void)?

    func resetForBookReload() {
        loadedChapterIndex = -1
        pendingChapterIndex = nil
        pendingJump = nil
        webView = nil
        hostController = nil
        schemeHandler = nil
    }

    func attachHost(_ host: ReaderHostViewController, webView: WKWebView, schemeHandler: ReaderSchemeHandler) {
        self.hostController = host
        self.webView = webView
        self.schemeHandler = schemeHandler
        if let pendingIdx = pendingChapterIndex, loadedChapterIndex != pendingIdx {
            let jump = pendingJump ?? .page(0)
            pendingChapterIndex = nil
            loadChapter(pendingIdx, jump: jump)
        }
    }

    func loadChapter(_ index: Int, jump: ReaderJumpTarget = .page(0)) {
        guard let webView else {
            pendingChapterIndex = index
            pendingJump = jump
            currentChapterIndex = index
            return
        }
        currentChapterIndex = index
        pendingChapterIndex = nil
        pendingJump = jump

        if loadedChapterIndex == index {
            applyPendingJump()
            return
        }

        loadedChapterIndex = index
        hostController?.invalidateCurlCache(resetToBlank: false)
        if let url = URL(string: "\(ReaderSchemeHandler.scheme)://chapter/\(index)?t=\(Int(Date().timeIntervalSince1970 * 1000))") {
            webView.load(URLRequest(url: url))
        }
    }

    func handleChapterReady() {
        let hadSearchJump: Bool
        if case .searchMatch = pendingJump {
            hadSearchJump = true
        } else {
            hadSearchJump = false
        }
        applyPendingJump()
        if !hadSearchJump, let kw = activeSearchKeyword, !kw.isEmpty {
            applyPassiveSearchHighlight(keyword: kw)
        }
        hostController?.scheduleCurlRefresh(invalidateCache: true, delayMs: 110)
    }

    private func applyPendingJump() {
        guard let jump = pendingJump, let webView else { return }
        pendingJump = nil
        switch jump {
        case .page(let p):
            webView.evaluateJavaScript("window.FolioReader && window.FolioReader.goToPage(\(p));")
        case .ratio(let r):
            webView.evaluateJavaScript("window.FolioReader && window.FolioReader.goToRatio(\(r));")
        case .illustration(let domIdx):
            webView.evaluateJavaScript("window.FolioReader && window.FolioReader.jumpToIllustration(\(domIdx));")
        case .searchMatch(let keyword, let occurrenceIndex):
            activeSearchKeyword = keyword
            let escaped = Self.jsStringLiteral(keyword)
            webView.evaluateJavaScript("window.FolioReader && window.FolioReader.highlightSearch(\(escaped), \(occurrenceIndex));")
            hostController?.scheduleCurlRefresh(invalidateCache: true, delayMs: 90)
        case .textAnchor(let snippet, let fallbackRatio):
            let escaped = Self.jsStringLiteral(snippet)
            webView.evaluateJavaScript("window.FolioReader && window.FolioReader.jumpToTextAnchor(\(escaped), \(fallbackRatio));")
            hostController?.scheduleCurlRefresh(invalidateCache: true, delayMs: 90)
        }
    }

    func applyPassiveSearchHighlight(keyword: String) {
        activeSearchKeyword = keyword
        guard let webView else { return }
        let escaped = Self.jsStringLiteral(keyword)
        webView.evaluateJavaScript("window.FolioReader && window.FolioReader.highlightSearch(\(escaped), -1);")
        hostController?.scheduleCurlRefresh(invalidateCache: true, delayMs: 90)
    }

    func clearSearchHighlights() {
        activeSearchKeyword = nil
        webView?.evaluateJavaScript("window.FolioReader && window.FolioReader.clearSearchHighlights();")
        hostController?.scheduleCurlRefresh(invalidateCache: true, delayMs: 70)
    }

    private static func jsStringLiteral(_ raw: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [raw]),
           let arr = String(data: data, encoding: .utf8),
           arr.count >= 2 {
            return String(arr.dropFirst().dropLast())
        }
        return "\"\""
    }

    func applySettings(_ settings: ReaderSettings, customFontFamily: String? = nil) {
        schemeHandler?.settings = settings
        hostController?.updateSettings(settings)
        guard let webView else { return }
        let family = customFontFamily ?? ReaderFontOption.find(settings.fontId).cssFamily
        let cfg: [String: Any] = [
            "bg": settings.theme.backgroundHex,
            "fg": settings.theme.textHex,
            "sub": settings.theme.secondaryTextHex,
            "fontFamily": family,
            "fontSize": settings.fontSize,
            "lineHeight": settings.lineHeight,
            "paraGap": settings.paragraphSpacing,
            "padX": settings.horizontalMargin,
            "textAlign": settings.textAlignment.rawValue,
            "indent": settings.enableFirstLineIndent,
            "turnStyle": settings.pageTurnStyle.rawValue
        ]
        if let data = try? JSONSerialization.data(withJSONObject: cfg),
           let json = String(data: data, encoding: .utf8) {
            webView.evaluateJavaScript("window.FolioReader && window.FolioReader.applyStyle(\(json));")
        }
        hostController?.scheduleCurlRefresh(invalidateCache: true, delayMs: 140)
    }

    func fetchSelectedText() async -> String {
        guard let webView else { return "" }
        let raw = try? await webView.evaluateJavaScript("window.FolioReader ? window.FolioReader.getSelectedText() : ''")
        return (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    func goNextPage() {
        if let host = hostController, host.isCurlModeActive {
            host.turnCurlPage(direction: .forward)
            return
        }
        webView?.evaluateJavaScript("window.FolioReader && window.FolioReader.goNext();")
    }

    func goPrevPage() {
        if let host = hostController, host.isCurlModeActive {
            host.turnCurlPage(direction: .reverse)
            return
        }
        webView?.evaluateJavaScript("window.FolioReader && window.FolioReader.goPrev();")
    }
}

// MARK: - Single Page Snapshot Controller for Native 3D UIPageViewController (.pageCurl)

private final class CurlPageViewController: UIViewController {
    let chapterIndex: Int
    let pageIndex: Int   // -1 = previous chapter edge sentinel, Int.max = next chapter edge sentinel
    private let imageView = UIImageView()

    init(chapterIndex: Int, pageIndex: Int, image: UIImage?, backgroundColor: UIColor) {
        self.chapterIndex = chapterIndex
        self.pageIndex = pageIndex
        super.init(nibName: nil, bundle: nil)
        self.view.backgroundColor = backgroundColor
        imageView.image = image
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        imageView.frame = view.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        imageView.contentMode = .scaleToFill
        imageView.clipsToBounds = true
        view.addSubview(imageView)
    }

    func setImage(_ image: UIImage?) {
        imageView.image = image
    }

    func setBackgroundColor(_ color: UIColor) {
        view.backgroundColor = color
    }
}

private final class WeakCurlPageBox {
    weak var value: CurlPageViewController?
    init(_ value: CurlPageViewController) { self.value = value }
}

private final class WeakScriptMessageProxy: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - Hybrid Reader Host (WKWebView + Native Apple Books UIPageViewController .pageCurl)

@MainActor
final class ReaderHostViewController: UIViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate, WKScriptMessageHandler {
    private let parsedBook: ParsedBook
    private var settings: ReaderSettings
    private let controller: ReaderBridgeController

    private var webView: WKWebView!
    private var schemeHandler: ReaderSchemeHandler!
    private var pageVC: UIPageViewController!

    private var snapshotCache: [Int: UIImage] = [:]
    private var snapshotCacheChapter: Int = -1
    private var liveVCsByPage: [Int: WeakCurlPageBox] = [:]
    private var renderGeneration: Int = 0
    private var snapshotTask: Task<Void, Never>?
    private var isCurlTransitioning: Bool = false
    private var ignoreNextPageChangeForCurlSync: Bool = false
    private var lastKnownBoundsSize: CGSize = .zero

    private static let messageNames = ["pageChanged", "chapterEdge", "toggleHUD", "chapterReady", "illustrationTapped"]

    var isCurlModeActive: Bool {
        settings.pageTurnStyle == .curl
    }

    init(parsedBook: ParsedBook, initialSettings: ReaderSettings, controller: ReaderBridgeController) {
        self.parsedBook = parsedBook
        self.settings = initialSettings
        self.controller = controller
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        let bg = UIColor(settings.theme.backgroundColor)
        view.backgroundColor = bg

        // 1. Live WKWebView (authoritative EPUB renderer + direct handler for Slide / Fade / Scroll)
        let userContent = WKUserContentController()
        let proxy = WeakScriptMessageProxy(self)
        for name in Self.messageNames {
            userContent.add(proxy, name: name)
        }
        let handler = ReaderSchemeHandler(parsedBook: parsedBook, settings: settings)
        self.schemeHandler = handler

        let config = WKWebViewConfiguration()
        config.userContentController = userContent
        config.setURLSchemeHandler(handler, forURLScheme: ReaderSchemeHandler.scheme)
        config.allowsInlineMediaPlayback = true

        let wv = WKWebView(frame: view.bounds, configuration: config)
        wv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        wv.isOpaque = true
        wv.backgroundColor = bg
        wv.scrollView.backgroundColor = bg
        wv.scrollView.bounces = false
        wv.scrollView.showsHorizontalScrollIndicator = false
        wv.scrollView.showsVerticalScrollIndicator = false
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(wv)
        self.webView = wv

        // 2. Native Apple Books 3D Page-Curl Controller (active only when pageTurnStyle == .curl)
        let pvc = UIPageViewController(transitionStyle: .pageCurl, navigationOrientation: .horizontal, options: nil)
        pvc.isDoubleSided = false
        pvc.dataSource = self
        pvc.delegate = self
        addChild(pvc)
        pvc.view.frame = view.bounds
        pvc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        pvc.view.backgroundColor = bg
        view.addSubview(pvc.view)
        pvc.didMove(toParent: self)
        self.pageVC = pvc

        // Disable UIPageViewController's default tap recognizer (keep its native 3D pan curl gesture!)
        // so our clean 3-zone tap recognizer can handle prev / HUD+illustration / next precisely.
        for gr in pvc.gestureRecognizers where gr is UITapGestureRecognizer {
            gr.isEnabled = false
        }
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleCurlSurfaceTap(_:)))
        tap.cancelsTouchesInView = false
        pvc.view.addGestureRecognizer(tap)

        let placeholder = makePageVC(chapterIndex: controller.currentChapterIndex, pageIndex: controller.currentPage)
        pvc.setViewControllers([placeholder], direction: .forward, animated: false)

        applyCurlVisibility()
        controller.attachHost(self, webView: wv, schemeHandler: handler)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if view.bounds.size != .zero && view.bounds.size != lastKnownBoundsSize {
            lastKnownBoundsSize = view.bounds.size
            if isCurlModeActive {
                scheduleCurlRefresh(invalidateCache: true, delayMs: 120)
            }
        }
    }

    func cleanup() {
        snapshotTask?.cancel()
        snapshotTask = nil
        if let wv = webView {
            for name in Self.messageNames {
                wv.configuration.userContentController.removeScriptMessageHandler(forName: name)
            }
        }
    }

    deinit {
        snapshotTask?.cancel()
    }

    // MARK: - Settings & Mode Switching

    func updateSettings(_ newSettings: ReaderSettings) {
        let wasCurl = (settings.pageTurnStyle == .curl)
        let themeChanged = (settings.theme != newSettings.theme)
        settings = newSettings

        let bg = UIColor(newSettings.theme.backgroundColor)
        view.backgroundColor = bg
        webView?.backgroundColor = bg
        webView?.scrollView.backgroundColor = bg
        pageVC?.view.backgroundColor = bg

        if themeChanged {
            for box in liveVCsByPage.values {
                box.value?.setBackgroundColor(bg)
            }
        }

        applyCurlVisibility()
        if isCurlModeActive && !wasCurl {
            scheduleCurlRefresh(invalidateCache: true, delayMs: 90)
        }
    }

    private func applyCurlVisibility() {
        let active = isCurlModeActive
        pageVC?.view.isHidden = !active
        pageVC?.view.isUserInteractionEnabled = active
        if !active {
            snapshotTask?.cancel()
            isCurlTransitioning = false
        }
    }

    // MARK: - WKScriptMessageHandler

    nonisolated func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        let body = message.body as? [String: Any] ?? [:]
        Task { @MainActor [weak self] in
            guard let self else { return }
            switch message.name {
            case "chapterReady":
                self.controller.handleChapterReady()

            case "pageChanged":
                let ch = body["chapterIndex"] as? Int ?? self.controller.currentChapterIndex
                let page = body["page"] as? Int ?? 0
                let total = max(1, body["totalPages"] as? Int ?? 1)
                let ratio = body["ratio"] as? Double ?? 0
                let excerpt = body["excerpt"] as? String ?? ""
                self.controller.currentPage = page
                self.controller.totalPagesInChapter = total
                self.controller.currentExcerpt = excerpt
                self.controller.currentAnchorBefore = body["anchorBefore"] as? String ?? ""
                self.controller.currentAnchorCenter = body["anchorCenter"] as? String ?? excerpt
                self.controller.currentAnchorAfter = body["anchorAfter"] as? String ?? ""
                self.controller.onPageChanged?(ch, page, total, ratio, excerpt)

                if self.isCurlModeActive {
                    if self.ignoreNextPageChangeForCurlSync {
                        self.ignoreNextPageChangeForCurlSync = false
                    } else {
                        let chapterSwitched = (ch != self.snapshotCacheChapter)
                        self.syncCurlControllerToCurrentPage(invalidateCache: chapterSwitched)
                    }
                }

            case "chapterEdge":
                if let dir = body["direction"] as? String {
                    self.controller.onChapterEdge?(dir)
                }

            case "toggleHUD":
                self.controller.onToggleHUD?()

            case "illustrationTapped":
                if let src = body["src"] as? String {
                    self.controller.onIllustrationTapped?(src)
                }

            default:
                break
            }
        }
    }

    // MARK: - Native 3D Page-Curl Synchronization & Retina Snapshot Pipeline

    func invalidateCurlCache(resetToBlank: Bool) {
        renderGeneration += 1
        snapshotTask?.cancel()
        snapshotCache.removeAll()
        if resetToBlank, let cur = pageVC?.viewControllers?.first as? CurlPageViewController {
            cur.setImage(nil)
        }
    }

    func scheduleCurlRefresh(invalidateCache: Bool, delayMs: Int) {
        guard isCurlModeActive else { return }
        if invalidateCache {
            renderGeneration += 1
            snapshotCache.removeAll()
            snapshotCacheChapter = controller.currentChapterIndex
        }
        let gen = renderGeneration
        snapshotTask?.cancel()
        snapshotTask = Task { [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
            }
            guard let self, !Task.isCancelled, self.isCurlModeActive, self.renderGeneration == gen else { return }
            self.syncCurlControllerToCurrentPage(invalidateCache: false)
        }
    }

    private func syncCurlControllerToCurrentPage(invalidateCache: Bool) {
        guard isCurlModeActive, !isCurlTransitioning else { return }
        let ch = controller.currentChapterIndex
        let page = controller.currentPage

        if invalidateCache || snapshotCacheChapter != ch {
            renderGeneration += 1
            snapshotCache.removeAll()
            snapshotCacheChapter = ch
        }

        let currentDisplayed = pageVC.viewControllers?.first as? CurlPageViewController
        if currentDisplayed?.chapterIndex != ch || currentDisplayed?.pageIndex != page {
            let vc = makePageVC(chapterIndex: ch, pageIndex: page)
            pageVC.setViewControllers([vc], direction: .forward, animated: false)
        } else if let img = snapshotCache[page] {
            currentDisplayed?.setImage(img)
        }

        enqueueSnapshots(priorityPages: [page, page + 1, page - 1], chapter: ch)
    }

    private func enqueueSnapshots(priorityPages: [Int], chapter: Int) {
        guard isCurlModeActive, view.bounds.width > 10, view.bounds.height > 10 else { return }
        let total = max(1, controller.totalPagesInChapter)
        let validPages = priorityPages.filter { $0 >= 0 && $0 < total }
        let needed = validPages.filter { snapshotCache[$0] == nil }
        guard !needed.isEmpty else { return }

        let gen = renderGeneration
        snapshotTask?.cancel()
        snapshotTask = Task { [weak self] in
            guard let self else { return }
            for targetPage in needed {
                guard !Task.isCancelled, self.isCurlModeActive, self.renderGeneration == gen, self.snapshotCacheChapter == chapter else {
                    return
                }
                if let img = await self.captureRetinaSnapshot(ofPage: targetPage, generation: gen) {
                    guard !Task.isCancelled, self.renderGeneration == gen, self.snapshotCacheChapter == chapter else { return }
                    self.snapshotCache[targetPage] = img
                    if let vc = self.liveVCsByPage[targetPage]?.value, vc.chapterIndex == chapter {
                        vc.setImage(img)
                    }
                    if let visible = self.pageVC.viewControllers?.first as? CurlPageViewController,
                       visible.chapterIndex == chapter, visible.pageIndex == targetPage {
                        visible.setImage(img)
                    }
                }
            }
            // Restore silent WKWebView transform to live current page after background pre-rendering
            if !Task.isCancelled, self.renderGeneration == gen {
                let livePage = self.controller.currentPage
                _ = try? await self.webView.evaluateJavaScript("window.FolioReader && window.FolioReader.previewPageSilent(\(livePage));")
            }
        }
    }

    private func captureRetinaSnapshot(ofPage pageIdx: Int, generation: Int) async -> UIImage? {
        guard let webView, view.bounds.width > 10, view.bounds.height > 10 else { return nil }
        _ = try? await webView.evaluateJavaScript("window.FolioReader && window.FolioReader.previewPageSilent(\(pageIdx));")
        // Give WebKit compositor ~28ms to commit the silent GPU transform
        try? await Task.sleep(nanoseconds: 28_000_000)
        guard !Task.isCancelled, renderGeneration == generation else { return nil }

        let snapConfig = WKSnapshotConfiguration()
        snapConfig.rect = webView.bounds
        snapConfig.afterScreenUpdates = true

        return await withCheckedContinuation { continuation in
            webView.takeSnapshot(with: snapConfig) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }

    private func makePageVC(chapterIndex: Int, pageIndex: Int) -> CurlPageViewController {
        let img = (chapterIndex == snapshotCacheChapter) ? snapshotCache[pageIndex] : nil
        let vc = CurlPageViewController(
            chapterIndex: chapterIndex,
            pageIndex: pageIndex,
            image: img,
            backgroundColor: UIColor(settings.theme.backgroundColor)
        )
        if pageIndex >= 0 && pageIndex != Int.max {
            liveVCsByPage[pageIndex] = WeakCurlPageBox(vc)
        }
        return vc
    }

    // MARK: - Programmatic 3D Curl & Tap Zones

    @objc private func handleCurlSurfaceTap(_ gesture: UITapGestureRecognizer) {
        guard isCurlModeActive, !isCurlTransitioning else { return }
        let pt = gesture.location(in: view)
        let xRatio = pt.x / max(1, view.bounds.width)

        if xRatio < 0.28 {
            turnCurlPage(direction: .reverse)
        } else if xRatio > 0.72 {
            turnCurlPage(direction: .forward)
        } else {
            // Center tap: check if user tapped an illustration first, otherwise toggle HUD
            Task { [weak self] in
                guard let self else { return }
                let js = "window.FolioReader ? window.FolioReader.hitTestIllustration(\(pt.x), \(pt.y)) : ''"
                let src = (try? await self.webView.evaluateJavaScript(js)) as? String ?? ""
                if !src.isEmpty {
                    self.controller.onIllustrationTapped?(src)
                } else {
                    self.controller.onToggleHUD?()
                }
            }
        }
    }

    func turnCurlPage(direction: UIPageViewController.NavigationDirection) {
        guard isCurlModeActive, !isCurlTransitioning else { return }
        guard let currentVC = pageVC.viewControllers?.first as? CurlPageViewController else { return }

        let targetVC: UIViewController?
        if direction == .forward {
            targetVC = pageViewController(pageVC, viewControllerAfter: currentVC)
        } else {
            targetVC = pageViewController(pageVC, viewControllerBefore: currentVC)
        }
        guard let nextVC = targetVC as? CurlPageViewController else {
            if direction == .reverse {
                controller.onChapterEdge?("prev")
            }
            return
        }

        isCurlTransitioning = true
        pageVC.setViewControllers([nextVC], direction: direction, animated: true) { [weak self] completed in
            guard let self else { return }
            self.isCurlTransitioning = false
            if completed {
                self.handleLandedOnCurlPage(nextVC)
            }
        }
    }

    private func handleLandedOnCurlPage(_ vc: CurlPageViewController) {
        if vc.pageIndex == Int.max {
            controller.onChapterEdge?("next")
            return
        }
        if vc.pageIndex == -1 {
            controller.onChapterEdge?("prev")
            return
        }

        ignoreNextPageChangeForCurlSync = true
        controller.currentPage = vc.pageIndex
        let targetPage = vc.pageIndex
        let targetCh = vc.chapterIndex
        Task { [weak self] in
            // Short settle yield ensures UIKit finishes final curl cleanup before background pre-rendering
            try? await Task.sleep(nanoseconds: 55_000_000)
            guard let self, self.isCurlModeActive else { return }
            _ = try? await self.webView.evaluateJavaScript("window.FolioReader && window.FolioReader.commitPageFromNative(\(targetPage));")
            self.enqueueSnapshots(priorityPages: [targetPage, targetPage + 1, targetPage - 1], chapter: targetCh)
        }
    }

    // MARK: - UIPageViewControllerDataSource & Delegate (Native 3D Paper Curl!)

    func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
        guard let cur = viewController as? CurlPageViewController else { return nil }
        if cur.pageIndex == -1 || cur.pageIndex == Int.max { return nil }

        let ch = controller.currentChapterIndex
        if cur.pageIndex > 0 {
            let prevIdx = cur.pageIndex - 1
            let vc = makePageVC(chapterIndex: ch, pageIndex: prevIdx)
            if snapshotCache[prevIdx] == nil {
                enqueueSnapshots(priorityPages: [prevIdx, prevIdx - 1], chapter: ch)
            }
            return vc
        }

        // At page 0 of chapter > 0 -> allow curling backward into previous chapter!
        if ch > 0 {
            return CurlPageViewController(
                chapterIndex: ch,
                pageIndex: -1,
                image: nil,
                backgroundColor: UIColor(settings.theme.backgroundColor)
            )
        }
        return nil
    }

    func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
        guard let cur = viewController as? CurlPageViewController else { return nil }
        if cur.pageIndex == -1 || cur.pageIndex == Int.max { return nil }

        let ch = controller.currentChapterIndex
        let total = max(1, controller.totalPagesInChapter)
        if cur.pageIndex < total - 1 {
            let nextIdx = cur.pageIndex + 1
            let vc = makePageVC(chapterIndex: ch, pageIndex: nextIdx)
            if snapshotCache[nextIdx] == nil {
                enqueueSnapshots(priorityPages: [nextIdx, nextIdx + 1], chapter: ch)
            }
            return vc
        }

        // At last page of chapter -> allow curling forward into next chapter (or End-of-Book Celebration!)
        return CurlPageViewController(
            chapterIndex: ch,
            pageIndex: Int.max,
            image: nil,
            backgroundColor: UIColor(settings.theme.backgroundColor)
        )
    }

    func pageViewController(_ pageViewController: UIPageViewController, willTransitionTo pendingViewControllers: [UIViewController]) {
        isCurlTransitioning = true
    }

    func pageViewController(
        _ pageViewController: UIPageViewController,
        didFinishAnimating finished: Bool,
        previousViewControllers: [UIViewController],
        transitionCompleted completed: Bool
    ) {
        isCurlTransitioning = false
        guard completed, let landed = pageViewController.viewControllers?.first as? CurlPageViewController else {
            return
        }
        handleLandedOnCurlPage(landed)
    }
}

// MARK: - SwiftUI Bridge Wrapper

struct ReaderWebView: UIViewControllerRepresentable {
    let parsedBook: ParsedBook
    let initialSettings: ReaderSettings
    let controller: ReaderBridgeController

    func makeUIViewController(context: Context) -> ReaderHostViewController {
        ReaderHostViewController(
            parsedBook: parsedBook,
            initialSettings: initialSettings,
            controller: controller
        )
    }

    func updateUIViewController(_ uiViewController: ReaderHostViewController, context: Context) {
        uiViewController.updateSettings(initialSettings)
    }

    static func dismantleUIViewController(_ uiViewController: ReaderHostViewController, coordinator: ()) {
        uiViewController.cleanup()
    }
}
