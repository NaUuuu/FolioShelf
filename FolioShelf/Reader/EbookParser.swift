import Foundation
import UIKit

// MARK: - Parsed Book Models

struct BookIllustration: Identifiable, Hashable {
    let id: String
    let chapterIndex: Int
    let chapterTitle: String
    let elementIndexInChapter: Int
    let imageURL: URL
    let caption: String
    let relativeOffsetInChapter: Double
    let globalProgress: Double
}

struct ReaderChapter: Identifiable, Hashable {
    var id: Int { index }
    let index: Int
    let title: String
    let relativeHref: String
    let fileURL: URL
    let characterWeight: Int
    let startGlobalProgress: Double
    let endGlobalProgress: Double
    let illustrations: [BookIllustration]

    var hasIllustrations: Bool { !illustrations.isEmpty }
}

struct ParsedBook {
    let bookId: Int
    let title: String
    let author: String
    let format: String
    let isPDF: Bool
    let pdfURL: URL?
    let rootDirectory: URL
    let chapters: [ReaderChapter]
    let allIllustrations: [BookIllustration]
}

enum EbookParserError: LocalizedError {
    case unsupportedFormat(String)
    case missingContent
    case invalidEPUB(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let fmt): return "暂不支持直接阅读 \(fmt.uppercased()) 格式，可使用「分享」导入 Apple Books 阅读"
        case .missingContent: return "未能读取到电子书正文内容"
        case .invalidEPUB(let reason): return "EPUB 解析失败：\(reason)"
        }
    }
}

// MARK: - Universal Ebook Parser (EPUB / TXT / PDF / CBZ / FB2 / HTML)

enum EbookParser {
    static func isFormatNativelyReadable(_ format: String) -> Bool {
        let supported: Set<String> = ["EPUB", "KEPUB", "TXT", "PDF", "CBZ", "HTML", "HTM", "FB2"]
        return supported.contains(format.uppercased())
    }

    static func parse(bookId: Int, fallbackTitle: String, fallbackAuthor: String, format: String, fileURL: URL) throws -> ParsedBook {
        let fmt = format.uppercased()
        switch fmt {
        case "PDF":
            return ParsedBook(
                bookId: bookId,
                title: fallbackTitle,
                author: fallbackAuthor,
                format: fmt,
                isPDF: true,
                pdfURL: fileURL,
                rootDirectory: fileURL.deletingLastPathComponent(),
                chapters: [],
                allIllustrations: []
            )
        case "EPUB", "KEPUB":
            return try parseEPUB(bookId: bookId, fallbackTitle: fallbackTitle, fallbackAuthor: fallbackAuthor, format: fmt, fileURL: fileURL)
        case "TXT":
            return try parseTXT(bookId: bookId, fallbackTitle: fallbackTitle, fallbackAuthor: fallbackAuthor, fileURL: fileURL)
        case "CBZ":
            return try parseCBZ(bookId: bookId, fallbackTitle: fallbackTitle, fallbackAuthor: fallbackAuthor, fileURL: fileURL)
        case "HTML", "HTM":
            return try parseSingleHTML(bookId: bookId, fallbackTitle: fallbackTitle, fallbackAuthor: fallbackAuthor, format: fmt, fileURL: fileURL)
        case "FB2":
            return try parseFB2(bookId: bookId, fallbackTitle: fallbackTitle, fallbackAuthor: fallbackAuthor, fileURL: fileURL)
        default:
            throw EbookParserError.unsupportedFormat(fmt)
        }
    }

    private static func extractionDir(bookId: Int, format: String, fileURL: URL) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let size = (attrs?[.size] as? Int64) ?? 0
        let mod = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let sig = "\(bookId)_\(format.lowercased())_\(size)_\(Int(mod))"
        return caches.appendingPathComponent("ReaderExtractedV2", isDirectory: true).appendingPathComponent(sig, isDirectory: true)
    }

    // MARK: - EPUB 2 & EPUB 3 Parser

    private static func parseEPUB(bookId: Int, fallbackTitle: String, fallbackAuthor: String, format: String, fileURL: URL) throws -> ParsedBook {
        let fm = FileManager.default
        let extractDir = extractionDir(bookId: bookId, format: format, fileURL: fileURL)
        let marker = extractDir.appendingPathComponent(".extracted_ok")

        if !fm.fileExists(atPath: marker.path) {
            try? fm.removeItem(at: extractDir)
            try ZipExtractor.extract(archiveURL: fileURL, to: extractDir)
            try? Data("ok".utf8).write(to: marker)
        }

        // 1. Parse META-INF/container.xml to locate OPF
        let containerURL = extractDir.appendingPathComponent("META-INF/container.xml")
        var opfRelPath: String? = nil
        if let containerXML = try? String(contentsOf: containerURL, encoding: .utf8) {
            opfRelPath = firstRegexCapture(in: containerXML, pattern: #"full-path\s*=\s*["']([^"']+)["']"#)
        }
        // Fallback: find any .opf file in archive
        let opfURL: URL
        if let rel = opfRelPath {
            opfURL = extractDir.appendingPathComponent(rel)
        } else if let found = findFile(in: extractDir, withExtension: "opf") {
            opfURL = found
        } else {
            throw EbookParserError.invalidEPUB("未找到 OPF 书籍描述文件")
        }

        let opfDir = opfURL.deletingLastPathComponent()
        let opfXML = (try? String(contentsOf: opfURL, encoding: .utf8))
            ?? (try? String(contentsOf: opfURL, encoding: .isoLatin1))
            ?? ""
        guard !opfXML.isEmpty else { throw EbookParserError.invalidEPUB("OPF 内容为空") }

        let opfParsed = OPFQuickParser.parse(xml: opfXML)
        let bookTitle = opfParsed.title.isEmpty ? fallbackTitle : opfParsed.title
        let bookAuthor = opfParsed.author.isEmpty ? fallbackAuthor : opfParsed.author

        // 2. Parse TOC titles from EPUB3 nav.xhtml or EPUB2 toc.ncx
        var tocTitleByNormalizedPath: [String: String] = [:]

        if let navItem = opfParsed.manifest.values.first(where: { $0.properties.contains("nav") }) {
            let navURL = resolveURL(href: navItem.href, relativeTo: opfDir)
            if let navHTML = try? String(contentsOf: navURL, encoding: .utf8) {
                parseNavTOC(html: navHTML, baseDir: navURL.deletingLastPathComponent(), rootDir: extractDir, into: &tocTitleByNormalizedPath)
            }
        }
        if let ncxItem = opfParsed.manifest.values.first(where: { $0.mediaType.contains("dtbncx") || $0.href.lowercased().hasSuffix(".ncx") }) {
            let ncxURL = resolveURL(href: ncxItem.href, relativeTo: opfDir)
            if let ncxXML = try? String(contentsOf: ncxURL, encoding: .utf8) {
                parseNCXTOC(xml: ncxXML, baseDir: ncxURL.deletingLastPathComponent(), rootDir: extractDir, into: &tocTitleByNormalizedPath)
            }
        }

        // 3. Build spine chapter list
        var rawChapters: [(title: String, relHref: String, fileURL: URL, html: String, weight: Int)] = []
        for idref in opfParsed.spineIdRefs {
            guard let item = opfParsed.manifest[idref] else { continue }
            let fileURL = resolveURL(href: item.href, relativeTo: opfDir)
            guard fm.fileExists(atPath: fileURL.path) else { continue }
            let html = (try? String(contentsOf: fileURL, encoding: .utf8))
                ?? (try? String(contentsOf: fileURL, encoding: .isoLatin1))
                ?? ""

            let relFromRoot = relativePath(of: fileURL, from: extractDir)
            let lookupKey = relFromRoot.lowercased()
            let titleFromTOC = tocTitleByNormalizedPath[lookupKey]
            let titleFromHTML = extractHTMLHeading(from: html)
            let chapterTitle: String
            if let t = titleFromTOC, !t.isEmpty {
                chapterTitle = t
            } else if let h = titleFromHTML, !h.isEmpty {
                chapterTitle = h
            } else {
                chapterTitle = "第 \(rawChapters.count + 1) 节"
            }

            let plainLen = stripTagsQuick(html).count
            // Weight image-heavy chapters (e.g. illustration pages) at least 350 chars so progress advances smoothly
            let weight = max(350, plainLen)
            rawChapters.append((chapterTitle, relFromRoot, fileURL, html, weight))
        }

        guard !rawChapters.isEmpty else {
            throw EbookParserError.missingContent
        }

        // 4. Compute global progress ranges and detect all real illustrations per chapter!
        let totalWeight = Double(max(1, rawChapters.reduce(0) { $0 + $1.weight }))
        var runningWeight: Double = 0
        var finalChapters: [ReaderChapter] = []
        var allIllustrations: [BookIllustration] = []

        for (idx, raw) in rawChapters.enumerated() {
            let startProg = runningWeight / totalWeight
            let span = Double(raw.weight) / totalWeight
            let endProg = min(1.0, (runningWeight + Double(raw.weight)) / totalWeight)
            runningWeight += Double(raw.weight)

            let illustrations = detectIllustrations(
                in: raw.html,
                chapterIndex: idx,
                chapterTitle: raw.title,
                chapterDir: raw.fileURL.deletingLastPathComponent(),
                startProgress: startProg,
                progressSpan: span
            )

            allIllustrations.append(contentsOf: illustrations)
            finalChapters.append(ReaderChapter(
                index: idx,
                title: raw.title,
                relativeHref: raw.relHref,
                fileURL: raw.fileURL,
                characterWeight: raw.weight,
                startGlobalProgress: startProg,
                endGlobalProgress: endProg,
                illustrations: illustrations
            ))
        }

        return ParsedBook(
            bookId: bookId,
            title: bookTitle,
            author: bookAuthor,
            format: format,
            isPDF: false,
            pdfURL: nil,
            rootDirectory: extractDir,
            chapters: finalChapters,
            allIllustrations: allIllustrations
        )
    }

    // MARK: - Illustration Scanner (<img> & <svg><image>)

    private static func detectIllustrations(
        in html: String,
        chapterIndex: Int,
        chapterTitle: String,
        chapterDir: URL,
        startProgress: Double,
        progressSpan: Double
    ) -> [BookIllustration] {
        // Match both <img ... src="..."> and <image ... href/xlink:href="..."> in document order
        let pattern = #"<(?:img|image)\b[^>]*?(?:src|xlink:href|href)\s*=\s*["']([^"']+)["'][^>]*>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return []
        }

        let nsHTML = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: nsHTML.length))
        guard !matches.isEmpty else { return [] }

        let totalLen = Double(max(1, nsHTML.length))
        var results: [BookIllustration] = []
        let fm = FileManager.default

        for (domIndex, match) in matches.enumerated() {
            guard match.numberOfRanges >= 2 else { continue }
            let rawSrc = nsHTML.substring(with: match.range(at: 1))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if rawSrc.isEmpty || rawSrc.hasPrefix("data:") || rawSrc.hasPrefix("http://") || rawSrc.hasPrefix("https://") {
                continue
            }

            let resolvedURL = resolveURL(href: rawSrc, relativeTo: chapterDir)
            guard fm.fileExists(atPath: resolvedURL.path) else { continue }

            // Filter out tiny decorative bullets/spacers/dividers (< 6 KB AND small pixel dimensions)
            let attrs = try? fm.attributesOfItem(atPath: resolvedURL.path)
            let fileSize = (attrs?[.size] as? Int64) ?? 0
            if fileSize < 6_000 {
                if let img = UIImage(contentsOfFile: resolvedURL.path),
                   img.size.width < 120 || img.size.height < 120 {
                    continue
                }
            }

            let fullTag = nsHTML.substring(with: match.range(at: 0))
            let altCaption = firstRegexCapture(in: fullTag, pattern: #"alt\s*=\s*["']([^"']+)["']"#)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let caption = altCaption.isEmpty ? "\(chapterTitle) · 插画 \(results.count + 1)" : altCaption

            let relOffset = min(0.98, max(0.02, Double(match.range.location) / totalLen))
            let globalProg = min(0.995, max(0.002, startProgress + relOffset * progressSpan))

            results.append(BookIllustration(
                id: "ch\(chapterIndex)_img\(domIndex)",
                chapterIndex: chapterIndex,
                chapterTitle: chapterTitle,
                elementIndexInChapter: domIndex,
                imageURL: resolvedURL,
                caption: caption,
                relativeOffsetInChapter: relOffset,
                globalProgress: globalProg
            ))
        }

        return results
    }

    // MARK: - TXT Parser (Auto-Encoding & Smart Chapter Splitter)

    private static func parseTXT(bookId: Int, fallbackTitle: String, fallbackAuthor: String, fileURL: URL) throws -> ParsedBook {
        let rawData = try Data(contentsOf: fileURL)
        let text = decodeTextAuto(rawData)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw EbookParserError.missingContent
        }

        let workDir = extractionDir(bookId: bookId, format: "txt", fileURL: fileURL)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        // Split into chapters by common Chinese/Japanese/English chapter headings
        let headingPattern = #"^\s*(第[零一二三四五六七八九十百千万0-9]+[章节卷回幕部集][^\n]{0,40}|Chapter\s+[0-9IVXivx]+[^\n]{0,50}|序章[^\n]{0,30}|终章[^\n]{0,30}|尾声[^\n]{0,30}|番外[^\n]{0,30}|后记[^\n]{0,30})\s*$"#
        let headingRegex = try? NSRegularExpression(pattern: headingPattern, options: [.caseInsensitive])

        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        var sections: [(title: String, paragraphs: [String])] = []
        var currentTitle = "正文"
        var currentParagraphs: [String] = []

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if let regex = headingRegex, regex.firstMatch(in: trimmed, range: range) != nil {
                if !currentParagraphs.isEmpty {
                    sections.append((currentTitle, currentParagraphs))
                }
                currentTitle = trimmed
                currentParagraphs = []
            } else {
                currentParagraphs.append(trimmed)
            }
        }
        if !currentParagraphs.isEmpty {
            sections.append((currentTitle, currentParagraphs))
        }

        // If no headings matched and book is huge, chunk cleanly every ~12,000 chars for crisp pagination
        if sections.count <= 1, let only = sections.first, only.paragraphs.joined().count > 16_000 {
            sections = []
            var chunk: [String] = []
            var charAcc = 0
            for p in only.paragraphs {
                chunk.append(p)
                charAcc += p.count
                if charAcc >= 12_000 {
                    sections.append(("第 \(sections.count + 1) 部分", chunk))
                    chunk = []
                    charAcc = 0
                }
            }
            if !chunk.isEmpty {
                sections.append(("第 \(sections.count + 1) 部分", chunk))
            }
        }

        let totalWeight = Double(max(1, sections.reduce(0) { $0 + max(350, $1.paragraphs.reduce(0) { $0 + $1.count }) }))
        var running: Double = 0
        var chapters: [ReaderChapter] = []

        for (idx, sec) in sections.enumerated() {
            let fileName = "chapter_\(idx).xhtml"
            let outURL = workDir.appendingPathComponent(fileName)
            var html = "<!DOCTYPE html><html><head><meta charset=\"utf-8\"></head><body>"
            html += "<h2>\(escapeHTML(sec.title))</h2>"
            for p in sec.paragraphs {
                html += "<p>\(escapeHTML(p))</p>"
            }
            html += "</body></html>"
            try html.write(to: outURL, atomically: true, encoding: .utf8)

            let w = max(350, sec.paragraphs.reduce(0) { $0 + $1.count })
            let start = running / totalWeight
            let end = min(1.0, (running + Double(w)) / totalWeight)
            running += Double(w)

            chapters.append(ReaderChapter(
                index: idx,
                title: sec.title,
                relativeHref: fileName,
                fileURL: outURL,
                characterWeight: w,
                startGlobalProgress: start,
                endGlobalProgress: end,
                illustrations: []
            ))
        }

        return ParsedBook(
            bookId: bookId,
            title: fallbackTitle,
            author: fallbackAuthor,
            format: "TXT",
            isPDF: false,
            pdfURL: nil,
            rootDirectory: workDir,
            chapters: chapters,
            allIllustrations: []
        )
    }

    // MARK: - CBZ Comic / Image Archive Parser

    private static func parseCBZ(bookId: Int, fallbackTitle: String, fallbackAuthor: String, fileURL: URL) throws -> ParsedBook {
        let fm = FileManager.default
        let extractDir = extractionDir(bookId: bookId, format: "cbz", fileURL: fileURL)
        let marker = extractDir.appendingPathComponent(".extracted_ok")
        if !fm.fileExists(atPath: marker.path) {
            try? fm.removeItem(at: extractDir)
            try ZipExtractor.extract(archiveURL: fileURL, to: extractDir)
            try? Data("ok".utf8).write(to: marker)
        }

        let imageExts: Set<String> = ["jpg", "jpeg", "png", "webp", "gif"]
        var images: [URL] = []
        if let enumerator = fm.enumerator(at: extractDir, includingPropertiesForKeys: nil) {
            for case let u as URL in enumerator {
                if imageExts.contains(u.pathExtension.lowercased()) && !u.lastPathComponent.hasPrefix(".") {
                    images.append(u)
                }
            }
        }
        images.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        guard !images.isEmpty else { throw EbookParserError.missingContent }

        let total = Double(images.count)
        var chapters: [ReaderChapter] = []
        var allIllus: [BookIllustration] = []

        for (idx, imgURL) in images.enumerated() {
            let relImg = relativePath(of: imgURL, from: extractDir)
            let htmlName = "_cbz_page_\(idx).xhtml"
            let htmlURL = extractDir.appendingPathComponent(htmlName)
            let html = "<!DOCTYPE html><html><head><meta charset=\"utf-8\"></head><body><div class=\"cbz-page\"><img src=\"\(relImg)\" alt=\"第 \(idx + 1) 页\"/></div></body></html>"
            try html.write(to: htmlURL, atomically: true, encoding: .utf8)

            let start = Double(idx) / total
            let end = Double(idx + 1) / total
            let illus = BookIllustration(
                id: "cbz_\(idx)",
                chapterIndex: idx,
                chapterTitle: "第 \(idx + 1) 页",
                elementIndexInChapter: 0,
                imageURL: imgURL,
                caption: "第 \(idx + 1) 页",
                relativeOffsetInChapter: 0.5,
                globalProgress: (start + end) / 2.0
            )
            allIllus.append(illus)
            chapters.append(ReaderChapter(
                index: idx,
                title: "第 \(idx + 1) 页",
                relativeHref: htmlName,
                fileURL: htmlURL,
                characterWeight: 500,
                startGlobalProgress: start,
                endGlobalProgress: end,
                illustrations: [illus]
            ))
        }

        return ParsedBook(
            bookId: bookId,
            title: fallbackTitle,
            author: fallbackAuthor,
            format: "CBZ",
            isPDF: false,
            pdfURL: nil,
            rootDirectory: extractDir,
            chapters: chapters,
            allIllustrations: allIllus
        )
    }

    // MARK: - Single HTML & FB2 Parsers

    private static func parseSingleHTML(bookId: Int, fallbackTitle: String, fallbackAuthor: String, format: String, fileURL: URL) throws -> ParsedBook {
        let workDir = extractionDir(bookId: bookId, format: format, fileURL: fileURL)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let dest = workDir.appendingPathComponent("index.xhtml")
        let html = decodeTextAuto(try Data(contentsOf: fileURL))
        try html.write(to: dest, atomically: true, encoding: .utf8)

        let ch = ReaderChapter(
            index: 0,
            title: fallbackTitle,
            relativeHref: "index.xhtml",
            fileURL: dest,
            characterWeight: max(500, stripTagsQuick(html).count),
            startGlobalProgress: 0,
            endGlobalProgress: 1,
            illustrations: []
        )
        return ParsedBook(bookId: bookId, title: fallbackTitle, author: fallbackAuthor, format: format, isPDF: false, pdfURL: nil, rootDirectory: workDir, chapters: [ch], allIllustrations: [])
    }

    private static func parseFB2(bookId: Int, fallbackTitle: String, fallbackAuthor: String, fileURL: URL) throws -> ParsedBook {
        let xml = decodeTextAuto(try Data(contentsOf: fileURL))
        let workDir = extractionDir(bookId: bookId, format: "fb2", fileURL: fileURL)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        // Extract <section> blocks into clean HTML chapters
        let sectionRegex = try? NSRegularExpression(pattern: #"<section\b[^>]*>(.*?)</section>"#, options: [.caseInsensitive, .dotMatchesLineSeparators])
        let nsXML = xml as NSString
        let matches = sectionRegex?.matches(in: xml, range: NSRange(location: 0, length: nsXML.length)) ?? []
        var rawParts: [(String, String)] = []
        for (i, m) in matches.enumerated() where m.numberOfRanges >= 2 {
            let body = nsXML.substring(with: m.range(at: 1))
            let title = firstRegexCapture(in: body, pattern: #"<title\b[^>]*>(.*?)</title>"#).map { stripTagsQuick($0) } ?? "第 \(i + 1) 章"
            rawParts.append((title.isEmpty ? "第 \(i + 1) 章" : title, body))
        }
        if rawParts.isEmpty {
            rawParts.append((fallbackTitle, "<p>\(escapeHTML(stripTagsQuick(xml)))</p>"))
        }

        let totalW = Double(max(1, rawParts.reduce(0) { $0 + max(350, stripTagsQuick($1.1).count) }))
        var running: Double = 0
        var chapters: [ReaderChapter] = []

        for (i, (title, body)) in rawParts.enumerated() {
            let name = "fb2_\(i).xhtml"
            let url = workDir.appendingPathComponent(name)
            let html = "<!DOCTYPE html><html><head><meta charset=\"utf-8\"></head><body><h2>\(escapeHTML(title))</h2>\(body)</body></html>"
            try html.write(to: url, atomically: true, encoding: .utf8)
            let w = max(350, stripTagsQuick(body).count)
            let start = running / totalW
            let end = min(1.0, (running + Double(w)) / totalW)
            running += Double(w)
            chapters.append(ReaderChapter(index: i, title: title, relativeHref: name, fileURL: url, characterWeight: w, startGlobalProgress: start, endGlobalProgress: end, illustrations: []))
        }
        return ParsedBook(bookId: bookId, title: fallbackTitle, author: fallbackAuthor, format: "FB2", isPDF: false, pdfURL: nil, rootDirectory: workDir, chapters: chapters, allIllustrations: [])
    }

    // MARK: - TOC & XML Helpers

    private static func parseNavTOC(html: String, baseDir: URL, rootDir: URL, into map: inout [String: String]) {
        let pattern = #"<a\b[^>]*href\s*=\s*["']([^"'#]+)(?:#[^"']*)?["'][^>]*>(.*?)</a>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return }
        let ns = html as NSString
        for m in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) where m.numberOfRanges >= 3 {
            let href = ns.substring(with: m.range(at: 1))
            let title = stripTagsQuick(ns.substring(with: m.range(at: 2))).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            let resolved = resolveURL(href: href, relativeTo: baseDir)
            let key = relativePath(of: resolved, from: rootDir).lowercased()
            if map[key] == nil { map[key] = title }
        }
    }

    private static func parseNCXTOC(xml: String, baseDir: URL, rootDir: URL, into map: inout [String: String]) {
        let pattern = #"<navPoint\b[^>]*>.*?<text>(.*?)</text>.*?<content\b[^>]*src\s*=\s*["']([^"'#]+)(?:#[^"']*)?["']"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return }
        let ns = xml as NSString
        for m in regex.matches(in: xml, range: NSRange(location: 0, length: ns.length)) where m.numberOfRanges >= 3 {
            let title = stripTagsQuick(ns.substring(with: m.range(at: 1))).trimmingCharacters(in: .whitespacesAndNewlines)
            let src = ns.substring(with: m.range(at: 2))
            guard !title.isEmpty else { continue }
            let resolved = resolveURL(href: src, relativeTo: baseDir)
            let key = relativePath(of: resolved, from: rootDir).lowercased()
            if map[key] == nil { map[key] = title }
        }
    }

    private static func extractHTMLHeading(from html: String) -> String? {
        for tag in ["h1", "h2", "h3", "title"] {
            if let raw = firstRegexCapture(in: html, pattern: "<\(tag)\\b[^>]*>(.*?)</\(tag)>") {
                let cleaned = stripTagsQuick(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty && cleaned.count <= 80 {
                    return cleaned
                }
            }
        }
        return nil
    }

    private static func resolveURL(href: String, relativeTo baseDir: URL) -> URL {
        let decoded = href.removingPercentEncoding ?? href
        let cleanHref = decoded.components(separatedBy: "#").first?.components(separatedBy: "?").first ?? decoded
        return URL(fileURLWithPath: cleanHref, relativeTo: baseDir).standardizedFileURL
    }

    private static func relativePath(of fileURL: URL, from rootDir: URL) -> String {
        let rootPath = rootDir.standardizedFileURL.path
        let filePath = fileURL.standardizedFileURL.path
        if filePath.hasPrefix(rootPath) {
            var rel = String(filePath.dropFirst(rootPath.count))
            if rel.hasPrefix("/") { rel.removeFirst() }
            return rel
        }
        return fileURL.lastPathComponent
    }

    private static func findFile(in dir: URL, withExtension ext: String) -> URL? {
        guard let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { return nil }
        for case let u as URL in enumerator {
            if u.pathExtension.lowercased() == ext.lowercased() { return u }
        }
        return nil
    }

    private static func firstRegexCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return nil }
        let ns = text as NSString
        guard let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)), m.numberOfRanges >= 2 else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    static func stripTagsQuick(_ html: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "<[^>]+>") else { return html }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        return regex.stringByReplacingMatches(in: html, range: range, withTemplate: " ")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func decodeTextAuto(_ data: Data) -> String {
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let gb = String(data: data, encoding: gb18030) { return gb }
        let big5 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue)))
        if let b5 = String(data: data, encoding: big5) { return b5 }
        if let sjis = String(data: data, encoding: .shiftJIS) { return sjis }
        if let utf16 = String(data: data, encoding: .utf16) { return utf16 }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Lightweight OPF Parser

private struct OPFManifestItem {
    let id: String
    let href: String
    let mediaType: String
    let properties: String
}

private struct OPFParsedResult {
    var title: String = ""
    var author: String = ""
    var manifest: [String: OPFManifestItem] = [:]
    var spineIdRefs: [String] = []
}

private final class OPFQuickParser: NSObject, XMLParserDelegate {
    private var result = OPFParsedResult()
    private var currentElement = ""
    private var currentText = ""

    static func parse(xml: String) -> OPFParsedResult {
        let parser = OPFQuickParser()
        if let data = xml.data(using: .utf8) {
            let xmlParser = XMLParser(data: data)
            xmlParser.delegate = parser
            xmlParser.parse()
        }
        return parser.result
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        currentElement = local
        currentText = ""

        if local == "item" {
            if let id = attributeDict["id"], let href = attributeDict["href"] {
                result.manifest[id] = OPFManifestItem(
                    id: id,
                    href: href,
                    mediaType: attributeDict["media-type"] ?? "",
                    properties: attributeDict["properties"] ?? ""
                )
            }
        } else if local == "itemref" {
            if let idref = attributeDict["idref"] {
                let linear = attributeDict["linear"]?.lowercased()
                if linear != "no" {
                    result.spineIdRefs.append(idref)
                }
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if local == "title" && result.title.isEmpty && !trimmed.isEmpty {
            result.title = trimmed
        } else if local == "creator" && result.author.isEmpty && !trimmed.isEmpty {
            result.author = trimmed
        }
        currentText = ""
    }
}
