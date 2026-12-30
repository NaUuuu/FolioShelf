import Foundation
import WebKit

/// Custom WKURLSchemeHandler (`folioshelf-book://`) serving:
/// - `folioshelf-book://chapter/<index>` -> Injected Apple Books HTML + CSS + JS pagination engine
/// - `folioshelf-book://asset/<relativePath>` -> Local EPUB images, stylesheets, SVG illustrations
/// - `folioshelf-book://font/<fileName>` -> Bundled offline Chinese/Western fonts & custom imported fonts
final class ReaderSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "folioshelf-book"

    let parsedBook: ParsedBook
    var settings: ReaderSettings

    init(parsedBook: ParsedBook, settings: ReaderSettings) {
        self.parsedBook = parsedBook
        self.settings = settings
        super.init()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }

        let host = url.host ?? ""
        let rawPath = url.path.hasPrefix("/") ? String(url.path.dropFirst()) : url.path

        switch host {
        case "chapter":
            let chapterIdx = Int(rawPath.components(separatedBy: "/").first ?? "0") ?? 0
            serveChapter(index: chapterIdx, url: url, task: urlSchemeTask)

        case "font":
            serveFont(fileName: rawPath, url: url, task: urlSchemeTask)

        case "asset":
            serveAsset(relativePath: rawPath, url: url, task: urlSchemeTask)

        default:
            // Relative asset paths inside a chapter resolve against folioshelf-book://chapter/...
            // Map them safely to the EPUB root directory.
            serveAsset(relativePath: rawPath, url: url, task: urlSchemeTask)
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

    // MARK: - Serve Chapter HTML with Apple Books Typography & Pagination Engine

    private func serveChapter(index: Int, url: URL, task: WKURLSchemeTask) {
        guard index >= 0 && index < parsedBook.chapters.count else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let chapter = parsedBook.chapters[index]
        let rawHTML = (try? String(contentsOf: chapter.fileURL, encoding: .utf8))
            ?? (try? String(contentsOf: chapter.fileURL, encoding: .isoLatin1))
            ?? ""

        // Rewrite relative src/href inside the chapter so images & styles load via folioshelf-book://asset/
        let chapterDir = chapter.fileURL.deletingLastPathComponent()
        let rewrittenBody = rewriteAssetPaths(in: extractBodyContent(from: rawHTML), chapterDir: chapterDir)

        let fullHTML = buildReaderDocumentHTML(
            chapterIndex: index,
            chapterTitle: chapter.title,
            bodyHTML: rewrittenBody,
            settings: settings
        )

        let data = Data(fullHTML.utf8)
        let resp = URLResponse(url: url, mimeType: "text/html", expectedContentLength: data.count, textEncodingName: "utf-8")
        task.didReceive(resp)
        task.didReceive(data)
        task.didFinish()
    }

    private func serveAsset(relativePath: String, url: URL, task: WKURLSchemeTask) {
        let decoded = relativePath.removingPercentEncoding ?? relativePath
        let fileURL = parsedBook.rootDirectory.appendingPathComponent(decoded).standardizedFileURL
        guard fileURL.path.hasPrefix(parsedBook.rootDirectory.standardizedFileURL.path),
              let data = try? Data(contentsOf: fileURL) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let mime = Self.mimeType(for: fileURL.pathExtension)
        let resp = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": mime,
                "Content-Length": "\(data.count)",
                "Cache-Control": "public, max-age=86400"
            ]
        )!
        task.didReceive(resp)
        task.didReceive(data)
        task.didFinish()
    }

    private func serveFont(fileName: String, url: URL, task: WKURLSchemeTask) {
        let decoded = (fileName.removingPercentEncoding ?? fileName).replacingOccurrences(of: "..", with: "")
        var fontURL: URL?

        // 1. Check user-imported custom fonts in Documents/CustomFonts/
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let customCandidate = docs.appendingPathComponent("CustomFonts", isDirectory: true).appendingPathComponent(decoded)
        if FileManager.default.fileExists(atPath: customCandidate.path) {
            fontURL = customCandidate
        }

        // 2. Check app bundle under Fonts/ subdirectory or bundle root
        if fontURL == nil {
            let nameNoExt = (decoded as NSString).deletingPathExtension
            let ext = (decoded as NSString).pathExtension
            fontURL = Bundle.main.url(forResource: nameNoExt, withExtension: ext, subdirectory: "Fonts")
                ?? Bundle.main.url(forResource: nameNoExt, withExtension: ext)
        }

        guard let resolved = fontURL, let data = try? Data(contentsOf: resolved) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }

        let mime = Self.mimeType(for: resolved.pathExtension)
        let resp = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": mime,
                "Content-Length": "\(data.count)",
                "Cache-Control": "public, max-age=31536000",
                "Access-Control-Allow-Origin": "*"
            ]
        )!
        task.didReceive(resp)
        task.didReceive(data)
        task.didFinish()
    }

    // MARK: - HTML Extraction & Asset Path Rewriting

    private func extractBodyContent(from html: String) -> String {
        if let regex = try? NSRegularExpression(pattern: #"<body\b[^>]*>(.*)</body>"#, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            let ns = html as NSString
            if let m = regex.firstMatch(in: html, range: NSRange(location: 0, length: ns.length)), m.numberOfRanges >= 2 {
                return ns.substring(with: m.range(at: 1))
            }
        }
        return html
    }

    private func rewriteAssetPaths(in html: String, chapterDir: URL) -> String {
        let rootPath = parsedBook.rootDirectory.standardizedFileURL.path
        let pattern = #"((?:src|xlink:href|href)\s*=\s*["'])([^"'#][^"']*)(["'])"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return html }

        let ns = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty { return html }

        var mutable = html
        for match in matches.reversed() {
            guard match.numberOfRanges >= 4 else { continue }
            let attrPrefix = ns.substring(with: match.range(at: 1))
            let rawTarget = ns.substring(with: match.range(at: 2))
            let quoteSuffix = ns.substring(with: match.range(at: 3))

            let lower = rawTarget.lowercased()
            if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("data:") || lower.hasPrefix("mailto:") || lower.hasPrefix("folioshelf-book://") {
                continue
            }

            // Skip internal XHTML links (keep them as anchor/href)
            let pathOnly = rawTarget.components(separatedBy: "#").first ?? rawTarget
            let ext = (pathOnly as NSString).pathExtension.lowercased()
            if ["xhtml", "html", "htm"].contains(ext) {
                continue
            }

            let decoded = pathOnly.removingPercentEncoding ?? pathOnly
            let resolved = URL(fileURLWithPath: decoded, relativeTo: chapterDir).standardizedFileURL
            if resolved.path.hasPrefix(rootPath) {
                var rel = String(resolved.path.dropFirst(rootPath.count))
                if rel.hasPrefix("/") { rel.removeFirst() }
                let encodedRel = rel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? rel
                let replacement = "\(attrPrefix)\(Self.scheme)://asset/\(encodedRel)\(quoteSuffix)"
                if let swiftRange = Range(match.range, in: mutable) {
                    mutable.replaceSubrange(swiftRange, with: replacement)
                }
            }
        }
        return mutable
    }

    // MARK: - Complete Apple Books Reader HTML/CSS/JS Engine

    private func buildReaderDocumentHTML(
        chapterIndex: Int,
        chapterTitle: String,
        bodyHTML: String,
        settings: ReaderSettings
    ) -> String {
        let fontRules = buildFontFaceCSS()
        let activeFont = ReaderFontOption.find(settings.fontId)
        let indentCSS = settings.enableFirstLineIndent ? "2em" : "0"
        let isScrollMode = settings.pageTurnStyle == .scroll

        return """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no, viewport-fit=cover">
        <style>
        \(fontRules)
        :root {
            --bg: \(settings.theme.backgroundHex);
            --fg: \(settings.theme.textHex);
            --sub: \(settings.theme.secondaryTextHex);
            --font-family: \(activeFont.cssFamily);
            --font-size: \(settings.fontSize)px;
            --line-height: \(settings.lineHeight);
            --para-gap: \(settings.paragraphSpacing)em;
            --pad-x: \(settings.horizontalMargin)px;
            --text-align: \(settings.textAlignment.rawValue);
            --indent: \(indentCSS);
        }
        * {
            box-sizing: border-box;
            -webkit-tap-highlight-color: transparent;
        }
        html, body {
            margin: 0;
            padding: 0;
            background: var(--bg) !important;
            color: var(--fg) !important;
            font-family: var(--font-family) !important;
            font-size: var(--font-size) !important;
            line-height: var(--line-height) !important;
            -webkit-font-smoothing: antialiased;
            text-rendering: optimizeLegibility;
            overflow: hidden;
            width: 100vw;
            height: 100vh;
            user-select: text;
            -webkit-user-select: text;
        }
        #reader-viewport {
            position: fixed;
            inset: 0;
            overflow: hidden;
            background: var(--bg);
        }
        #reader-stage {
            position: relative;
            width: 100%;
            height: 100%;
            will-change: transform, opacity;
        }
        #reader-content {
            padding: 64px var(--pad-x) 62px var(--pad-x);
            color: var(--fg) !important;
            font-family: var(--font-family) !important;
            font-size: var(--font-size) !important;
            line-height: var(--line-height) !important;
            text-align: var(--text-align);
            word-break: break-word;
            overflow-wrap: break-word;
        }
        /* Horizontal Paginated Mode (Apple Books multi-column) */
        body.paginated #reader-content {
            height: 100vh;
            column-gap: calc(var(--pad-x) * 2);
            column-fill: auto;
            column-width: calc(100vw - var(--pad-x) * 2);
        }
        /* Continuous Vertical Scroll Mode */
        body.scroll-mode, body.scroll-mode #reader-viewport {
            overflow-y: auto;
            overflow-x: hidden;
            -webkit-overflow-scrolling: touch;
        }
        body.scroll-mode #reader-stage {
            height: auto;
            transform: none !important;
        }
        body.scroll-mode #reader-content {
            height: auto;
            min-height: 100vh;
            padding-bottom: 120px;
        }
        /* Typography polish */
        #reader-content p, #reader-content div, #reader-content span, #reader-content li, #reader-content blockquote {
            color: inherit !important;
            background: transparent !important;
            font-family: var(--font-family) !important;
            line-height: var(--line-height) !important;
        }
        #reader-content p {
            margin: 0 0 var(--para-gap) 0;
            text-indent: var(--indent);
        }
        #reader-content h1, #reader-content h2, #reader-content h3, #reader-content h4 {
            font-family: var(--font-family) !important;
            color: var(--fg) !important;
            font-weight: 700;
            line-height: 1.38 !important;
            text-indent: 0 !important;
            margin: 0.6em 0 0.85em 0;
            break-after: avoid;
        }
        #reader-content h1 { font-size: 1.42em; }
        #reader-content h2 { font-size: 1.24em; }
        #reader-content h3 { font-size: 1.12em; }
        #reader-content img, #reader-content svg {
            max-width: 100% !important;
            max-height: calc(100vh - 148px) !important;
            width: auto !important;
            height: auto !important;
            display: block;
            margin: 12px auto !important;
            object-fit: contain;
            border-radius: 6px;
            break-inside: avoid;
            cursor: pointer;
            transition: box-shadow 0.45s ease, transform 0.35s ease;
        }
        #reader-content .cbz-page {
            display: flex;
            align-items: center;
            justify-content: center;
            height: calc(100vh - 126px);
        }
        .folio-illus-highlight {
            box-shadow: 0 0 0 4px rgba(235, 130, 56, 0.72), 0 12px 32px rgba(0, 0, 0, 0.22) !important;
            transform: scale(1.015);
        }
        mark.folio-search-hit {
            background: rgba(255, 204, 0, 0.36) !important;
            color: inherit !important;
            border-radius: 3px;
            padding: 0 1px;
        }
        mark.folio-search-hit.active {
            background: rgba(255, 149, 0, 0.56) !important;
            color: inherit !important;
            box-shadow: 0 0 0 2px rgba(255, 149, 0, 0.85);
            border-radius: 3px;
        }
        /* Realistic 3D Page-Curl Shadow Overlay */
        #curl-shadow {
            position: fixed;
            top: 0;
            bottom: 0;
            width: 68px;
            pointer-events: none;
            opacity: 0;
            z-index: 40;
            transition: opacity 0.22s ease;
        }
        #curl-shadow.active-next {
            right: 0;
            background: linear-gradient(to left, rgba(0,0,0,0.28), rgba(0,0,0,0.08) 45%, transparent);
            opacity: 1;
        }
        #curl-shadow.active-prev {
            left: 0;
            background: linear-gradient(to right, rgba(0,0,0,0.28), rgba(0,0,0,0.08) 45%, transparent);
            opacity: 1;
        }
        </style>
        </head>
        <body class="\(isScrollMode ? "scroll-mode" : "paginated")">
        <div id="reader-viewport">
            <div id="reader-stage">
                <article id="reader-content">\(bodyHTML)</article>
            </div>
        </div>
        <div id="curl-shadow"></div>
        <script>
        (function() {
            const chapterIndex = \(chapterIndex);
            let turnStyle = "\(settings.pageTurnStyle.rawValue)";
            let currentPage = 0;
            let totalPages = 1;
            let pageWidth = window.innerWidth;
            let isAnimating = false;
            let touchStartX = 0, touchStartY = 0, touchDeltaX = 0, touchStartTime = 0, isDraggingHorizontal = false;

            const viewport = document.getElementById('reader-viewport');
            const stage = document.getElementById('reader-stage');
            const content = document.getElementById('reader-content');
            const curlShadow = document.getElementById('curl-shadow');

            function post(name, payload) {
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers[name]) {
                    window.webkit.messageHandlers[name].postMessage(payload || {});
                }
            }

            function recalcLayout(preserveRatio) {
                const oldRatio = totalPages > 1 ? (currentPage / (totalPages - 1)) : 0;
                pageWidth = window.innerWidth;
                if (turnStyle === 'scroll') {
                    totalPages = Math.max(1, Math.ceil(content.scrollHeight / Math.max(1, window.innerHeight)));
                    if (preserveRatio) {
                        const maxScroll = Math.max(0, viewport.scrollHeight - viewport.clientHeight);
                        viewport.scrollTop = oldRatio * maxScroll;
                    }
                    reportState();
                    return;
                }
                const scrollW = content.scrollWidth;
                totalPages = Math.max(1, Math.round(scrollW / Math.max(1, pageWidth)));
                const activeHit = content.querySelector('mark.folio-search-hit.active');
                if (activeHit && preserveRatio) {
                    stage.style.transition = 'none';
                    stage.style.transform = 'translate3d(0px, 0, 0)';
                    const rect = activeHit.getBoundingClientRect();
                    currentPage = Math.min(totalPages - 1, Math.max(0, Math.floor((rect.left + 4) / Math.max(1, pageWidth))));
                } else if (preserveRatio) {
                    currentPage = Math.min(totalPages - 1, Math.max(0, Math.round(oldRatio * (totalPages - 1))));
                } else {
                    currentPage = Math.min(totalPages - 1, Math.max(0, currentPage));
                }
                applyPageOffset(false);
                reportState();
            }

            function applyPageOffset(animated, direction) {
                if (turnStyle === 'scroll') return;
                const x = -currentPage * pageWidth;
                if (!animated) {
                    stage.style.transition = 'none';
                    stage.style.opacity = '1';
                    stage.style.transform = 'translate3d(' + x + 'px, 0, 0)';
                    return;
                }
                isAnimating = true;
                if (turnStyle === 'fade') {
                    stage.style.transition = 'opacity 0.14s ease-out';
                    stage.style.opacity = '0.12';
                    setTimeout(() => {
                        stage.style.transition = 'none';
                        stage.style.transform = 'translate3d(' + x + 'px, 0, 0)';
                        requestAnimationFrame(() => {
                            stage.style.transition = 'opacity 0.22s ease-in';
                            stage.style.opacity = '1';
                            setTimeout(() => { isAnimating = false; }, 230);
                        });
                    }, 135);
                } else if (turnStyle === 'curl') {
                    curlShadow.className = direction === 'prev' ? 'active-prev' : 'active-next';
                    stage.style.transition = 'transform 0.36s cubic-bezier(0.22, 0.88, 0.32, 1.0), filter 0.36s ease';
                    stage.style.transform = 'translate3d(' + x + 'px, 0, 0)';
                    setTimeout(() => {
                        curlShadow.className = '';
                        isAnimating = false;
                    }, 370);
                } else {
                    // Smooth Apple Books spring slide
                    stage.style.transition = 'transform 0.32s cubic-bezier(0.22, 0.84, 0.32, 1.0)';
                    stage.style.transform = 'translate3d(' + x + 'px, 0, 0)';
                    setTimeout(() => { isAnimating = false; }, 330);
                }
            }

            function reportState() {
                let ratio = 0;
                if (turnStyle === 'scroll') {
                    const maxScroll = Math.max(1, viewport.scrollHeight - viewport.clientHeight);
                    ratio = Math.min(1, Math.max(0, viewport.scrollTop / maxScroll));
                    currentPage = Math.min(totalPages - 1, Math.floor(ratio * totalPages));
                } else {
                    ratio = totalPages > 1 ? (currentPage / (totalPages - 1)) : 1.0;
                }
                const anchor = getVisibleAnchor();
                post('pageChanged', {
                    chapterIndex: chapterIndex,
                    page: currentPage,
                    totalPages: totalPages,
                    ratio: ratio,
                    excerpt: anchor.excerpt,
                    anchorBefore: anchor.before,
                    anchorCenter: anchor.center,
                    anchorAfter: anchor.after
                });
            }

            function getVisibleAnchor() {
                const blocks = Array.from(content.querySelectorAll('p, h1, h2, h3, h4, li, blockquote, div'))
                    .filter(el => {
                        if (el.tagName === 'DIV' && el.querySelector('p, h1, h2, h3, li, blockquote')) return false;
                        return ((el.innerText || '').trim().length >= 2);
                    });
                let visIdx = -1;
                for (let i = 0; i < blocks.length; i++) {
                    const rect = blocks[i].getBoundingClientRect();
                    if (rect.right > 8 && rect.left < window.innerWidth && rect.bottom > 36 && rect.top < window.innerHeight - 36) {
                        visIdx = i;
                        break;
                    }
                }
                if (visIdx < 0) {
                    const allTxt = (content.innerText || '').replace(/\\s+/g, ' ').trim();
                    return { excerpt: allTxt.slice(0, 68), before: '', center: allTxt.slice(0, 180), after: allTxt.slice(180, 300) };
                }
                let center = '';
                let cIdx = visIdx;
                while (cIdx < blocks.length && center.length < 200) {
                    const t = (blocks[cIdx].innerText || '').replace(/\\s+/g, ' ').trim();
                    if (t) center += (center ? ' ' : '') + t;
                    cIdx++;
                }
                let after = '';
                while (cIdx < blocks.length && after.length < 150) {
                    const t = (blocks[cIdx].innerText || '').replace(/\\s+/g, ' ').trim();
                    if (t) after += (after ? ' ' : '') + t;
                    cIdx++;
                }
                let before = '';
                let bIdx = visIdx - 1;
                while (bIdx >= 0 && before.length < 150) {
                    const t = (blocks[bIdx].innerText || '').replace(/\\s+/g, ' ').trim();
                    if (t) before = t + (before ? ' ' + before : '');
                    bIdx--;
                }
                return {
                    excerpt: center.slice(0, 68),
                    before: before.slice(-140),
                    center: center.slice(0, 200),
                    after: after.slice(0, 140)
                };
            }

            function goNext() {
                if (isAnimating) return;
                if (turnStyle === 'scroll') {
                    const maxS = viewport.scrollHeight - viewport.clientHeight;
                    if (viewport.scrollTop + 40 >= maxS) {
                        post('chapterEdge', { direction: 'next' });
                    } else {
                        viewport.scrollBy({ top: window.innerHeight * 0.82, behavior: 'smooth' });
                    }
                    return;
                }
                if (currentPage < totalPages - 1) {
                    currentPage += 1;
                    applyPageOffset(true, 'next');
                    reportState();
                } else {
                    post('chapterEdge', { direction: 'next' });
                }
            }

            function goPrev() {
                if (isAnimating) return;
                if (turnStyle === 'scroll') {
                    if (viewport.scrollTop <= 10) {
                        post('chapterEdge', { direction: 'prev' });
                    } else {
                        viewport.scrollBy({ top: -window.innerHeight * 0.82, behavior: 'smooth' });
                    }
                    return;
                }
                if (currentPage > 0) {
                    currentPage -= 1;
                    applyPageOffset(true, 'prev');
                    reportState();
                } else {
                    post('chapterEdge', { direction: 'prev' });
                }
            }

            // Touch swipe & tap-zone gesture handling
            viewport.addEventListener('touchstart', function(e) {
                if (e.touches.length !== 1) return;
                touchStartX = e.touches[0].clientX;
                touchStartY = e.touches[0].clientY;
                touchDeltaX = 0;
                touchStartTime = Date.now();
                isDraggingHorizontal = false;
            }, { passive: true });

            viewport.addEventListener('touchmove', function(e) {
                if (turnStyle === 'scroll' || e.touches.length !== 1) return;
                const dx = e.touches[0].clientX - touchStartX;
                const dy = e.touches[0].clientY - touchStartY;
                if (!isDraggingHorizontal && Math.abs(dx) > 12 && Math.abs(dx) > Math.abs(dy) * 1.2) {
                    isDraggingHorizontal = true;
                }
                if (isDraggingHorizontal) {
                    touchDeltaX = dx;
                    const base = -currentPage * pageWidth;
                    const damped = (currentPage === 0 && dx > 0) || (currentPage === totalPages - 1 && dx < 0) ? dx * 0.32 : dx;
                    stage.style.transition = 'none';
                    stage.style.transform = 'translate3d(' + (base + damped) + 'px, 0, 0)';
                    if (turnStyle === 'curl') {
                        curlShadow.className = dx < 0 ? 'active-next' : 'active-prev';
                    }
                }
            }, { passive: true });

            viewport.addEventListener('touchend', function(e) {
                if (turnStyle !== 'scroll' && isDraggingHorizontal) {
                    const dt = Math.max(1, Date.now() - touchStartTime);
                    const velocity = Math.abs(touchDeltaX) / dt;
                    curlShadow.className = '';
                    if (touchDeltaX < -pageWidth * 0.22 || (touchDeltaX < -32 && velocity > 0.35)) {
                        if (currentPage < totalPages - 1) {
                            currentPage += 1;
                            applyPageOffset(true, 'next');
                            reportState();
                        } else {
                            applyPageOffset(true, 'next');
                            post('chapterEdge', { direction: 'next' });
                        }
                    } else if (touchDeltaX > pageWidth * 0.22 || (touchDeltaX > 32 && velocity > 0.35)) {
                        if (currentPage > 0) {
                            currentPage -= 1;
                            applyPageOffset(true, 'prev');
                            reportState();
                        } else {
                            applyPageOffset(true, 'prev');
                            post('chapterEdge', { direction: 'prev' });
                        }
                    } else {
                        applyPageOffset(true);
                    }
                    isDraggingHorizontal = false;
                    return;
                }

                // Short tap detection (ignore if user has active text selection)
                const sel = window.getSelection();
                if (sel && sel.toString().trim().length > 0) return;

                const dt = Date.now() - touchStartTime;
                const endX = e.changedTouches[0].clientX;
                const endY = e.changedTouches[0].clientY;
                if (dt < 320 && Math.abs(endX - touchStartX) < 12 && Math.abs(endY - touchStartY) < 12) {
                    // Check if user tapped an illustration
                    const target = e.target;
                    if (target && (target.tagName === 'IMG' || target.tagName === 'image')) {
                        const src = target.getAttribute('src') || target.getAttribute('href') || target.getAttribute('xlink:href') || '';
                        if (src) {
                            post('illustrationTapped', { src: src });
                            return;
                        }
                    }
                    const xRatio = endX / Math.max(1, window.innerWidth);
                    if (xRatio < 0.28) {
                        goPrev();
                    } else if (xRatio > 0.72) {
                        goNext();
                    } else {
                        post('toggleHUD', {});
                    }
                }
            }, { passive: true });

            let scrollReportTimer = null;
            viewport.addEventListener('scroll', function() {
                if (turnStyle !== 'scroll') return;
                clearTimeout(scrollReportTimer);
                scrollReportTimer = setTimeout(reportState, 120);
            }, { passive: true });

            // Public JS Bridge API called from Swift
            window.FolioReader = {
                applyStyle: function(cfg) {
                    const root = document.documentElement.style;
                    root.setProperty('--bg', cfg.bg);
                    root.setProperty('--fg', cfg.fg);
                    root.setProperty('--sub', cfg.sub);
                    root.setProperty('--font-family', cfg.fontFamily);
                    root.setProperty('--font-size', cfg.fontSize + 'px');
                    root.setProperty('--line-height', cfg.lineHeight);
                    root.setProperty('--para-gap', cfg.paraGap + 'em');
                    root.setProperty('--pad-x', cfg.padX + 'px');
                    root.setProperty('--text-align', cfg.textAlign);
                    root.setProperty('--indent', cfg.indent ? '2em' : '0');
                    const prevMode = turnStyle;
                    turnStyle = cfg.turnStyle;
                    document.body.className = (turnStyle === 'scroll') ? 'scroll-mode' : 'paginated';
                    setTimeout(() => recalcLayout(true), 60);
                },
                goToPage: function(pageIdx) {
                    if (turnStyle === 'scroll') return;
                    if (pageIdx < 0) {
                        currentPage = Math.max(0, totalPages - 1);
                    } else {
                        currentPage = Math.min(totalPages - 1, Math.max(0, pageIdx));
                    }
                    applyPageOffset(false);
                    reportState();
                },
                goToRatio: function(ratio) {
                    const r = Math.min(1, Math.max(0, ratio));
                    if (turnStyle === 'scroll') {
                        const maxS = Math.max(0, viewport.scrollHeight - viewport.clientHeight);
                        viewport.scrollTop = r * maxS;
                        reportState();
                    } else {
                        currentPage = Math.min(totalPages - 1, Math.max(0, Math.round(r * Math.max(0, totalPages - 1))));
                        applyPageOffset(false);
                        reportState();
                    }
                },
                jumpToIllustration: function(domIndex) {
                    const imgs = content.querySelectorAll('img, image');
                    const target = imgs[domIndex] || imgs[0];
                    if (!target) return;
                    if (turnStyle === 'scroll') {
                        target.scrollIntoView({ behavior: 'smooth', block: 'center' });
                    } else {
                        // Temporarily reset transform to measure exact column coordinate
                        stage.style.transition = 'none';
                        stage.style.transform = 'translate3d(0px, 0, 0)';
                        const rect = target.getBoundingClientRect();
                        const targetPage = Math.min(totalPages - 1, Math.max(0, Math.floor((rect.left + 8) / Math.max(1, pageWidth))));
                        currentPage = targetPage;
                        applyPageOffset(false);
                    }
                    target.classList.add('folio-illus-highlight');
                    setTimeout(() => target.classList.remove('folio-illus-highlight'), 1400);
                    reportState();
                },
                clearSearchHighlights: function() {
                    const marks = content.querySelectorAll('mark.folio-search-hit');
                    marks.forEach(m => {
                        const parent = m.parentNode;
                        if (parent) {
                            while (m.firstChild) parent.insertBefore(m.firstChild, m);
                            parent.removeChild(m);
                            parent.normalize();
                        }
                    });
                },
                highlightSearch: function(keyword, targetIndex) {
                    this.clearSearchHighlights();
                    const q = (keyword || '').trim();
                    if (!q) return 0;
                    const lowerQ = q.toLowerCase();
                    const walker = document.createTreeWalker(content, NodeFilter.SHOW_TEXT, null);
                    const textNodes = [];
                    let node;
                    while ((node = walker.nextNode())) {
                        if (node.nodeValue && node.nodeValue.toLowerCase().indexOf(lowerQ) !== -1) {
                            textNodes.push(node);
                        }
                    }
                    const marks = [];
                    for (let i = 0; i < textNodes.length; i++) {
                        const tn = textNodes[i];
                        const val = tn.nodeValue;
                        const lowerVal = val.toLowerCase();
                        let pos = 0;
                        let idx = lowerVal.indexOf(lowerQ, pos);
                        if (idx === -1) continue;
                        const frag = document.createDocumentFragment();
                        while (idx !== -1) {
                            if (idx > pos) {
                                frag.appendChild(document.createTextNode(val.slice(pos, idx)));
                            }
                            const mark = document.createElement('mark');
                            mark.className = 'folio-search-hit';
                            mark.textContent = val.slice(idx, idx + q.length);
                            frag.appendChild(mark);
                            marks.push(mark);
                            pos = idx + q.length;
                            idx = lowerVal.indexOf(lowerQ, pos);
                        }
                        if (pos < val.length) {
                            frag.appendChild(document.createTextNode(val.slice(pos)));
                        }
                        if (tn.parentNode) {
                            tn.parentNode.replaceChild(frag, tn);
                        }
                    }
                    if (marks.length > 0 && typeof targetIndex === 'number' && targetIndex >= 0) {
                        const clampedIdx = Math.min(marks.length - 1, Math.max(0, targetIndex));
                        const target = marks[clampedIdx];
                        target.classList.add('active');
                        if (turnStyle === 'scroll') {
                            target.scrollIntoView({ behavior: 'smooth', block: 'center' });
                        } else {
                            stage.style.transition = 'none';
                            stage.style.transform = 'translate3d(0px, 0, 0)';
                            const rect = target.getBoundingClientRect();
                            const targetPage = Math.min(totalPages - 1, Math.max(0, Math.floor((rect.left + 4) / Math.max(1, pageWidth))));
                            currentPage = targetPage;
                            applyPageOffset(false);
                        }
                        reportState();
                    }
                    return marks.length;
                },
                getSelectedText: function() {
                    const sel = window.getSelection();
                    return sel ? sel.toString().trim() : '';
                },
                jumpToTextAnchor: function(snippet, fallbackRatio) {
                    const raw = (snippet || '').replace(/\\s+/g, '').toLowerCase();
                    if (raw.length >= 6) {
                        const probes = [];
                        if (raw.length >= 36) probes.push(raw.slice(0, 36));
                        if (raw.length >= 20) probes.push(raw.slice(0, 20));
                        probes.push(raw.slice(0, Math.min(12, raw.length)));

                        const walker = document.createTreeWalker(content, NodeFilter.SHOW_TEXT, null);
                        const nodes = [];
                        let n;
                        let combined = '';
                        const map = [];
                        while ((n = walker.nextNode())) {
                            const v = n.nodeValue || '';
                            for (let i = 0; i < v.length; i++) {
                                const ch = v[i];
                                if (/\\s/.test(ch)) continue;
                                combined += ch.toLowerCase();
                                map.push({ node: n, offset: i });
                            }
                        }

                        for (let p = 0; p < probes.length; p++) {
                            const hit = combined.indexOf(probes[p]);
                            if (hit >= 0 && hit < map.length) {
                                const entry = map[hit];
                                const range = document.createRange();
                                range.setStart(entry.node, entry.offset);
                                range.setEnd(entry.node, Math.min(entry.node.nodeValue.length, entry.offset + 1));
                                if (turnStyle === 'scroll') {
                                    const rect = range.getBoundingClientRect();
                                    viewport.scrollTop = Math.max(0, viewport.scrollTop + rect.top - 96);
                                } else {
                                    stage.style.transition = 'none';
                                    stage.style.transform = 'translate3d(0px, 0, 0)';
                                    const rect = range.getBoundingClientRect();
                                    const targetPage = Math.min(totalPages - 1, Math.max(0, Math.floor((rect.left + 4) / Math.max(1, pageWidth))));
                                    currentPage = targetPage;
                                    applyPageOffset(false);
                                }
                                reportState();
                                return true;
                            }
                        }
                    }
                    this.goToRatio(typeof fallbackRatio === 'number' ? fallbackRatio : 0);
                    return false;
                },
                goNext: goNext,
                goPrev: goPrev
            };

            window.addEventListener('resize', () => recalcLayout(true));
            window.addEventListener('load', () => {
                recalcLayout(false);
                if (document.fonts && document.fonts.ready) {
                    document.fonts.ready.then(() => recalcLayout(true));
                }
                post('chapterReady', { chapterIndex: chapterIndex, totalPages: totalPages });
            });
            setTimeout(() => recalcLayout(false), 120);
        })();
        </script>
        </body>
        </html>
        """
    }

    private func buildFontFaceCSS() -> String {
        var rules: [String] = []
        for font in ReaderFontOption.catalog {
            guard let file = font.bundledFileName else { continue }
            let encoded = file.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file
            rules.append("""
            @font-face {
                font-family: '\(font.id)';
                src: url('\(Self.scheme)://font/\(encoded)') format('\(font.mimeFormatHint)');
                font-display: swap;
            }
            """)
        }
        // Also expose any user-imported custom fonts in Documents/CustomFonts/
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let customDir = docs.appendingPathComponent("CustomFonts", isDirectory: true)
        if let files = try? FileManager.default.contentsOfDirectory(at: customDir, includingPropertiesForKeys: nil) {
            for f in files {
                let family = f.deletingPathExtension().lastPathComponent
                let encoded = f.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? f.lastPathComponent
                let ext = f.pathExtension.lowercased()
                let fmt = ext == "woff2" ? "woff2" : (ext == "woff" ? "woff" : (ext == "otf" ? "opentype" : "truetype"))
                rules.append("""
                @font-face {
                    font-family: '\(family)';
                    src: url('\(Self.scheme)://font/\(encoded)') format('\(fmt)');
                    font-display: swap;
                }
                """)
            }
        }
        return rules.joined(separator: "\n")
    }

    private static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm", "xhtml": return "text/html"
        case "css": return "text/css"
        case "js": return "application/javascript"
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "woff2": return "font/woff2"
        case "woff": return "font/woff"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        default: return "application/octet-stream"
        }
    }
}
