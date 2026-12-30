import SwiftUI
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
        schemeHandler = nil
    }

    func attachWebView(_ webView: WKWebView, schemeHandler: ReaderSchemeHandler) {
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
        case .textAnchor(let snippet, let fallbackRatio):
            let escaped = Self.jsStringLiteral(snippet)
            webView.evaluateJavaScript("window.FolioReader && window.FolioReader.jumpToTextAnchor(\(escaped), \(fallbackRatio));")
        }
    }

    func applyPassiveSearchHighlight(keyword: String) {
        activeSearchKeyword = keyword
        guard let webView else { return }
        let escaped = Self.jsStringLiteral(keyword)
        webView.evaluateJavaScript("window.FolioReader && window.FolioReader.highlightSearch(\(escaped), -1);")
    }

    func clearSearchHighlights() {
        activeSearchKeyword = nil
        webView?.evaluateJavaScript("window.FolioReader && window.FolioReader.clearSearchHighlights();")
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
    }

    func fetchSelectedText() async -> String {
        guard let webView else { return "" }
        let raw = try? await webView.evaluateJavaScript("window.FolioReader ? window.FolioReader.getSelectedText() : ''")
        return (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    func goNextPage() {
        webView?.evaluateJavaScript("window.FolioReader && window.FolioReader.goNext();")
    }

    func goPrevPage() {
        webView?.evaluateJavaScript("window.FolioReader && window.FolioReader.goPrev();")
    }
}

struct ReaderWebView: UIViewRepresentable {
    let parsedBook: ParsedBook
    let initialSettings: ReaderSettings
    let controller: ReaderBridgeController

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> WKWebView {
        let userContent = WKUserContentController()
        let names = ["pageChanged", "chapterEdge", "toggleHUD", "chapterReady", "illustrationTapped"]
        for name in names {
            userContent.add(context.coordinator, name: name)
        }

        let handler = ReaderSchemeHandler(parsedBook: parsedBook, settings: initialSettings)
        let config = WKWebViewConfiguration()
        config.userContentController = userContent
        config.setURLSchemeHandler(handler, forURLScheme: ReaderSchemeHandler.scheme)
        config.allowsInlineMediaPlayback = true

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.isOpaque = false
        wv.backgroundColor = UIColor(initialSettings.theme.backgroundColor)
        wv.scrollView.backgroundColor = UIColor(initialSettings.theme.backgroundColor)
        wv.scrollView.bounces = false
        wv.scrollView.showsHorizontalScrollIndicator = false
        wv.scrollView.showsVerticalScrollIndicator = false
        wv.scrollView.contentInsetAdjustmentBehavior = .never

        controller.attachWebView(wv, schemeHandler: handler)
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        let bg = UIColor(initialSettings.theme.backgroundColor)
        uiView.backgroundColor = bg
        uiView.scrollView.backgroundColor = bg
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        let names = ["pageChanged", "chapterEdge", "toggleHUD", "chapterReady", "illustrationTapped"]
        for name in names {
            uiView.configuration.userContentController.removeScriptMessageHandler(forName: name)
        }
    }

    final class Coordinator: NSObject, WKScriptMessageHandler {
        private let controller: ReaderBridgeController

        init(controller: ReaderBridgeController) {
            self.controller = controller
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            let body = message.body as? [String: Any] ?? [:]
            Task { @MainActor in
                switch message.name {
                case "chapterReady":
                    controller.handleChapterReady()

                case "pageChanged":
                    let ch = body["chapterIndex"] as? Int ?? controller.currentChapterIndex
                    let page = body["page"] as? Int ?? 0
                    let total = max(1, body["totalPages"] as? Int ?? 1)
                    let ratio = body["ratio"] as? Double ?? 0
                    let excerpt = body["excerpt"] as? String ?? ""
                    controller.currentPage = page
                    controller.totalPagesInChapter = total
                    controller.currentExcerpt = excerpt
                    controller.currentAnchorBefore = body["anchorBefore"] as? String ?? ""
                    controller.currentAnchorCenter = body["anchorCenter"] as? String ?? excerpt
                    controller.currentAnchorAfter = body["anchorAfter"] as? String ?? ""
                    controller.onPageChanged?(ch, page, total, ratio, excerpt)

                case "chapterEdge":
                    if let dir = body["direction"] as? String {
                        controller.onChapterEdge?(dir)
                    }

                case "toggleHUD":
                    controller.onToggleHUD?()

                case "illustrationTapped":
                    if let src = body["src"] as? String {
                        controller.onIllustrationTapped?(src)
                    }

                default:
                    break
                }
            }
        }
    }
}
