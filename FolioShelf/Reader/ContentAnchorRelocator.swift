import Foundation
import PDFKit

/// Result of relocating a reading position, bookmark, or highlight inside an updated ebook.
struct RelocatedPosition {
    let chapterIndex: Int
    let chapterTitle: String
    let localRatio: Double
    let globalProgress: Double
    let matchedSnippet: String
    let pdfPageIndex: Int?
    let confidence: Double
}

struct RelocatedBookPositions {
    let readingPosition: RelocatedPosition?
    let updatedBookmarks: [BookBookmark]
    let updatedHighlights: [BookHighlight]
}

/// 4-Tier Progressive Multi-Anchor Content Relocation Engine.
/// Relocates reading positions, bookmarks, and highlights accurately after an ebook has been
/// edited on PC (typos fixed, paragraphs inserted/deleted, chapters split/merged/reordered).
enum ContentAnchorRelocator {

    // MARK: - Batch Relocate All Positions for a Book

    static func relocateAll(
        stats: BookReadingStats,
        in updatedBook: ParsedBook
    ) -> RelocatedBookPositions {
        if updatedBook.isPDF, let pdfURL = updatedBook.pdfURL {
            return relocateAllPDF(stats: stats, pdfURL: pdfURL)
        }

        let chapterIndexCache = buildChapterIndex(for: updatedBook)

        // 1. Relocate main reading position
        let mainAnchor: ReadingContentAnchor? = {
            if let existing = stats.readingAnchor, existing.hasUsableText {
                return existing
            }
            if !stats.currentChapterTitle.isEmpty || stats.currentProgress > 0 {
                return ReadingContentAnchor(
                    centerExcerpt: "",
                    beforeContext: "",
                    afterContext: "",
                    chapterTitle: stats.currentChapterTitle,
                    approximateGlobalProgress: stats.currentProgress
                )
            }
            return nil
        }()

        let relocatedMain = mainAnchor.flatMap { relocate(anchor: $0, in: updatedBook, cache: chapterIndexCache) }

        // 2. Relocate every bookmark
        let relocatedBookmarks: [BookBookmark] = stats.bookmarks.map { bm in
            let bmAnchor = bm.anchor ?? ReadingContentAnchor(
                centerExcerpt: bm.excerpt,
                beforeContext: "",
                afterContext: "",
                chapterTitle: bm.chapterTitle,
                approximateGlobalProgress: bm.progress
            )
            guard let hit = relocate(anchor: bmAnchor, in: updatedBook, cache: chapterIndexCache) else {
                return bm
            }
            return BookBookmark(
                id: bm.id,
                chapterIndex: hit.chapterIndex,
                chapterTitle: hit.chapterTitle,
                pageInChapter: bm.pageInChapter,
                progress: hit.globalProgress,
                excerpt: hit.matchedSnippet.isEmpty ? bm.excerpt : hit.matchedSnippet,
                createdAt: bm.createdAt,
                anchor: ReadingContentAnchor(
                    centerExcerpt: hit.matchedSnippet.isEmpty ? bmAnchor.centerExcerpt : hit.matchedSnippet,
                    beforeContext: bmAnchor.beforeContext,
                    afterContext: bmAnchor.afterContext,
                    chapterTitle: hit.chapterTitle,
                    approximateGlobalProgress: hit.globalProgress
                ),
                localRatioHint: hit.localRatio
            )
        }

        // 3. Relocate every highlight
        let relocatedHighlights: [BookHighlight] = stats.highlights.map { hl in
            let hlAnchor = hl.anchor ?? ReadingContentAnchor(
                centerExcerpt: hl.text,
                beforeContext: "",
                afterContext: "",
                chapterTitle: hl.chapterTitle,
                approximateGlobalProgress: hl.progress
            )
            guard let hit = relocate(anchor: hlAnchor, in: updatedBook, cache: chapterIndexCache) else {
                return hl
            }
            return BookHighlight(
                id: hl.id,
                chapterIndex: hit.chapterIndex,
                chapterTitle: hit.chapterTitle,
                progress: hit.globalProgress,
                text: hl.text,
                colorHex: hl.colorHex,
                note: hl.note,
                createdAt: hl.createdAt,
                anchor: ReadingContentAnchor(
                    centerExcerpt: hlAnchor.centerExcerpt,
                    beforeContext: hlAnchor.beforeContext,
                    afterContext: hlAnchor.afterContext,
                    chapterTitle: hit.chapterTitle,
                    approximateGlobalProgress: hit.globalProgress
                )
            )
        }

        return RelocatedBookPositions(
            readingPosition: relocatedMain,
            updatedBookmarks: relocatedBookmarks,
            updatedHighlights: relocatedHighlights
        )
    }

    // MARK: - Indexed Chapter Representation

    private struct NormalizedChapter {
        let chapter: ReaderChapter
        let plainText: String
        let normalized: String
        let normChars: [Character]
        /// Maps each index in `normChars` -> UTF-16/Character offset in `plainText`
        let plainCharOffsets: [Int]
    }

    private static func buildChapterIndex(for book: ParsedBook) -> [NormalizedChapter] {
        book.chapters.map { ch in
            let raw = (try? String(contentsOf: ch.fileURL, encoding: .utf8))
                ?? (try? String(contentsOf: ch.fileURL, encoding: .isoLatin1))
                ?? ""
            let body = extractBodyHTML(from: raw)
            let plain = EbookParser.stripTagsQuick(body)
            let (norm, chars, map) = normalizeWithMap(plain)
            return NormalizedChapter(
                chapter: ch,
                plainText: plain,
                normalized: norm,
                normChars: chars,
                plainCharOffsets: map
            )
        }
    }

    // MARK: - 4-Tier Progressive Relocation Algorithm

    private static func relocate(
        anchor: ReadingContentAnchor,
        in book: ParsedBook,
        cache: [NormalizedChapter]
    ) -> RelocatedPosition? {
        guard !cache.isEmpty else { return nil }

        let normCenter = normalizeSimple(anchor.centerExcerpt)
        let normBefore = normalizeSimple(anchor.beforeContext)
        let normAfter = normalizeSimple(anchor.afterContext)
        let expectedProg = anchor.approximateGlobalProgress

        // TIER 1: Long-to-medium exact normalized match on centerExcerpt (140 -> 90 -> 50 -> 26 chars)
        if normCenter.count >= 12 {
            let probeLengths = [140, 90, 50, 26, 14].filter { $0 <= normCenter.count }
            let probes = probeLengths.isEmpty ? [normCenter.count] : probeLengths

            for len in probes {
                let probe = String(normCenter.prefix(len))
                let candidates = findAllExactMatches(probe: probe, in: cache)
                if !candidates.isEmpty {
                    let best = pickBestCandidate(
                        candidates,
                        normBefore: normBefore,
                        normAfter: normAfter,
                        expectedTitle: anchor.chapterTitle,
                        expectedProgress: expectedProg,
                        cache: cache
                    )
                    return makeResult(
                        chapterIdx: best.chapterIdx,
                        normCharOffset: best.normOffset,
                        confidence: len >= 50 ? 0.98 : 0.88,
                        cache: cache
                    )
                }
            }
        }

        // TIER 2: Flanking Context Recovery (survives edits/deletions right at the exact reading line!)
        // 2a. Match tail of beforeContext -> land immediately AFTER it
        if normBefore.count >= 16 {
            for len in [72, 42, 22] where len <= normBefore.count {
                let probe = String(normBefore.suffix(len))
                let candidates = findAllExactMatches(probe: probe, in: cache)
                if !candidates.isEmpty {
                    let best = pickBestCandidate(
                        candidates,
                        normBefore: "",
                        normAfter: normAfter,
                        expectedTitle: anchor.chapterTitle,
                        expectedProgress: expectedProg,
                        cache: cache
                    )
                    let landedOffset = min(
                        max(0, cache[best.chapterIdx].normChars.count - 1),
                        best.normOffset + len
                    )
                    return makeResult(
                        chapterIdx: best.chapterIdx,
                        normCharOffset: landedOffset,
                        confidence: 0.86,
                        cache: cache
                    )
                }
            }
        }

        // 2b. Match head of afterContext -> land immediately BEFORE it
        if normAfter.count >= 16 {
            for len in [72, 42, 22] where len <= normAfter.count {
                let probe = String(normAfter.prefix(len))
                let candidates = findAllExactMatches(probe: probe, in: cache)
                if !candidates.isEmpty {
                    let best = pickBestCandidate(
                        candidates,
                        normBefore: normBefore,
                        normAfter: "",
                        expectedTitle: anchor.chapterTitle,
                        expectedProgress: expectedProg,
                        cache: cache
                    )
                    return makeResult(
                        chapterIdx: best.chapterIdx,
                        normCharOffset: best.normOffset,
                        confidence: 0.84,
                        cache: cache
                    )
                }
            }
        }

        // TIER 3: Shingled 8-Character N-Gram Density Window (survives scattered edits & rewrites!)
        let combined = normBefore + normCenter + normAfter
        if combined.count >= 24 {
            let shingles = buildShingles(from: combined, size: 8, stride: 4, maxCount: 44)
            if !shingles.isEmpty {
                var bestScore: Double = 0
                var bestHit: (chapterIdx: Int, normOffset: Int)? = nil

                for (chIdx, item) in cache.enumerated() {
                    guard !item.normalized.isEmpty else { continue }
                    var hitOffsets: [Int] = []
                    hitOffsets.reserveCapacity(shingles.count)

                    for shingle in shingles {
                        if let range = item.normalized.range(of: shingle) {
                            let dist = item.normalized.distance(from: item.normalized.startIndex, to: range.lowerBound)
                            hitOffsets.append(dist)
                        }
                    }

                    guard hitOffsets.count >= max(3, shingles.count / 5) else { continue }
                    hitOffsets.sort()

                    // Sliding 520-char cluster window to find highest-density paragraph match
                    var left = 0
                    var clusterBestCount = 0
                    var clusterBestStart = hitOffsets[0]
                    for right in 0..<hitOffsets.count {
                        while hitOffsets[right] - hitOffsets[left] > 520 {
                            left += 1
                        }
                        let windowCount = right - left + 1
                        if windowCount > clusterBestCount {
                            clusterBestCount = windowCount
                            clusterBestStart = hitOffsets[left]
                        }
                    }

                    let density = Double(clusterBestCount) / Double(shingles.count)
                    guard density >= 0.22 else { continue }

                    let localRatio = Double(clusterBestStart) / Double(max(1, item.normChars.count))
                    let ch = item.chapter
                    let candProg = ch.startGlobalProgress + localRatio * max(0.0001, ch.endGlobalProgress - ch.startGlobalProgress)
                    let progProximity = 1.0 - min(1.0, abs(candProg - expectedProg))
                    let titleBonus = (!anchor.chapterTitle.isEmpty && ch.title == anchor.chapterTitle) ? 0.12 : 0.0
                    let score = density * 1.6 + progProximity * 0.25 + titleBonus

                    if score > bestScore {
                        bestScore = score
                        bestHit = (chIdx, clusterBestStart)
                    }
                }

                if let hit = bestHit {
                    return makeResult(
                        chapterIdx: hit.chapterIdx,
                        normCharOffset: hit.normOffset,
                        confidence: min(0.82, bestScore / 2.0),
                        cache: cache
                    )
                }
            }
        }

        // TIER 4: Graceful Fallback (Chapter title match -> nearest global progress)
        if !anchor.chapterTitle.isEmpty,
           let titleMatch = cache.firstIndex(where: { $0.chapter.title == anchor.chapterTitle }) {
            let ch = cache[titleMatch].chapter
            let span = max(0.0001, ch.endGlobalProgress - ch.startGlobalProgress)
            let localRatio = min(0.95, max(0.0, (expectedProg - ch.startGlobalProgress) / span))
            let normOff = Int(Double(max(0, cache[titleMatch].normChars.count - 1)) * localRatio)
            return makeResult(chapterIdx: titleMatch, normCharOffset: normOff, confidence: 0.45, cache: cache)
        }

        let targetIdx = cache.firstIndex(where: {
            expectedProg >= $0.chapter.startGlobalProgress && expectedProg <= $0.chapter.endGlobalProgress
        }) ?? (expectedProg >= 1.0 ? cache.count - 1 : 0)
        let ch = cache[targetIdx].chapter
        let span = max(0.0001, ch.endGlobalProgress - ch.startGlobalProgress)
        let localRatio = min(1.0, max(0.0, (expectedProg - ch.startGlobalProgress) / span))
        let normOff = Int(Double(max(0, cache[targetIdx].normChars.count - 1)) * localRatio)
        return makeResult(chapterIdx: targetIdx, normCharOffset: normOff, confidence: 0.25, cache: cache)
    }

    // MARK: - PDF Page Relocation

    private static func relocateAllPDF(stats: BookReadingStats, pdfURL: URL) -> RelocatedBookPositions {
        guard let doc = PDFDocument(url: pdfURL), doc.pageCount > 0 else {
            return RelocatedBookPositions(readingPosition: nil, updatedBookmarks: stats.bookmarks, updatedHighlights: stats.highlights)
        }

        let pageTexts: [String] = (0..<doc.pageCount).map { idx in
            normalizeSimple(doc.page(at: idx)?.string ?? "")
        }

        func locatePDFPage(anchor: ReadingContentAnchor) -> RelocatedPosition {
            let center = normalizeSimple(anchor.centerExcerpt)
            let total = max(1, doc.pageCount)
            var bestPage = min(total - 1, max(0, Int((anchor.approximateGlobalProgress * Double(total - 1)).rounded())))
            var bestConf = 0.25

            if center.count >= 16 {
                let probe = String(center.prefix(min(70, center.count)))
                let matches = pageTexts.enumerated().compactMap { idx, txt -> Int? in
                    txt.contains(probe) ? idx : nil
                }
                if !matches.isEmpty {
                    let expectedPage = anchor.approximateGlobalProgress * Double(max(1, total - 1))
                    bestPage = matches.min(by: { abs(Double($0) - expectedPage) < abs(Double($1) - expectedPage) }) ?? matches[0]
                    bestConf = 0.96
                } else {
                    let shingles = buildShingles(from: center, size: 8, stride: 4, maxCount: 24)
                    var topHits = 0
                    for (idx, txt) in pageTexts.enumerated() where !txt.isEmpty {
                        let hits = shingles.reduce(0) { $0 + (txt.contains($1) ? 1 : 0) }
                        if hits > topHits && hits >= max(3, shingles.count / 4) {
                            topHits = hits
                            bestPage = idx
                            bestConf = 0.75
                        }
                    }
                }
            }

            let prog = total > 1 ? Double(bestPage) / Double(total - 1) : 1.0
            let snippet = String((doc.page(at: bestPage)?.string ?? "")
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(80))
            return RelocatedPosition(
                chapterIndex: 0,
                chapterTitle: "第 \(bestPage + 1) 页 / 共 \(total) 页",
                localRatio: prog,
                globalProgress: prog,
                matchedSnippet: snippet,
                pdfPageIndex: bestPage,
                confidence: bestConf
            )
        }

        let mainPos = stats.readingAnchor.map { locatePDFPage(anchor: $0) }
        let newBms = stats.bookmarks.map { bm -> BookBookmark in
            let anc = bm.anchor ?? ReadingContentAnchor(
                centerExcerpt: bm.excerpt,
                beforeContext: "",
                afterContext: "",
                chapterTitle: bm.chapterTitle,
                approximateGlobalProgress: bm.progress
            )
            let hit = locatePDFPage(anchor: anc)
            return BookBookmark(
                id: bm.id,
                chapterIndex: 0,
                chapterTitle: hit.chapterTitle,
                pageInChapter: hit.pdfPageIndex ?? bm.pageInChapter,
                progress: hit.globalProgress,
                excerpt: hit.matchedSnippet.isEmpty ? bm.excerpt : hit.matchedSnippet,
                createdAt: bm.createdAt,
                anchor: anc,
                localRatioHint: hit.localRatio
            )
        }

        return RelocatedBookPositions(readingPosition: mainPos, updatedBookmarks: newBms, updatedHighlights: stats.highlights)
    }

    // MARK: - Search & Scoring Helpers

    private struct RawCandidate {
        let chapterIdx: Int
        let normOffset: Int
    }

    private static func findAllExactMatches(probe: String, in cache: [NormalizedChapter]) -> [RawCandidate] {
        guard !probe.isEmpty else { return [] }
        var hits: [RawCandidate] = []
        for (idx, item) in cache.enumerated() {
            var searchStart = item.normalized.startIndex
            var countInChapter = 0
            while countInChapter < 8,
                  let range = item.normalized.range(of: probe, range: searchStart..<item.normalized.endIndex) {
                let offset = item.normalized.distance(from: item.normalized.startIndex, to: range.lowerBound)
                hits.append(RawCandidate(chapterIdx: idx, normOffset: offset))
                countInChapter += 1
                searchStart = range.upperBound
            }
        }
        return hits
    }

    private static func pickBestCandidate(
        _ candidates: [RawCandidate],
        normBefore: String,
        normAfter: String,
        expectedTitle: String,
        expectedProgress: Double,
        cache: [NormalizedChapter]
    ) -> RawCandidate {
        if candidates.count == 1 { return candidates[0] }

        let beforeTail = String(normBefore.suffix(24))
        let afterHead = String(normAfter.prefix(24))

        return candidates.max { lhs, rhs in
            scoreCandidate(lhs, beforeTail: beforeTail, afterHead: afterHead, expectedTitle: expectedTitle, expectedProgress: expectedProgress, cache: cache)
                < scoreCandidate(rhs, beforeTail: beforeTail, afterHead: afterHead, expectedTitle: expectedTitle, expectedProgress: expectedProgress, cache: cache)
        } ?? candidates[0]
    }

    private static func scoreCandidate(
        _ cand: RawCandidate,
        beforeTail: String,
        afterHead: String,
        expectedTitle: String,
        expectedProgress: Double,
        cache: [NormalizedChapter]
    ) -> Double {
        let item = cache[cand.chapterIdx]
        let chars = item.normChars
        let total = max(1, chars.count)
        let localRatio = Double(cand.normOffset) / Double(total)
        let ch = item.chapter
        let candProg = ch.startGlobalProgress + localRatio * max(0.0001, ch.endGlobalProgress - ch.startGlobalProgress)

        var score: Double = (1.0 - min(1.0, abs(candProg - expectedProgress))) * 2.0
        if !expectedTitle.isEmpty && ch.title == expectedTitle {
            score += 1.0
        }

        if !beforeTail.isEmpty {
            let start = max(0, cand.normOffset - 40)
            let preWindow = String(chars[start..<min(chars.count, cand.normOffset)])
            if preWindow.contains(beforeTail.suffix(12)) {
                score += 4.0
            }
        }
        if !afterHead.isEmpty {
            let end = min(chars.count, cand.normOffset + 220)
            let postWindow = String(chars[min(chars.count, cand.normOffset)..<end])
            if postWindow.contains(afterHead.prefix(12)) {
                score += 4.0
            }
        }
        return score
    }

    private static func makeResult(
        chapterIdx: Int,
        normCharOffset: Int,
        confidence: Double,
        cache: [NormalizedChapter]
    ) -> RelocatedPosition {
        let item = cache[chapterIdx]
        let ch = item.chapter
        let normTotal = max(1, item.normChars.count)
        let clampedNorm = min(max(0, normCharOffset), max(0, normTotal - 1))
        let localRatio = min(1.0, max(0.0, Double(clampedNorm) / Double(normTotal)))
        let globalProg = min(1.0, max(0.0, ch.startGlobalProgress + localRatio * max(0.0001, ch.endGlobalProgress - ch.startGlobalProgress)))

        // Recover exact raw plain-text snippet at this offset for DOM anchoring in WKWebView
        let snippet: String
        if !item.plainCharOffsets.isEmpty {
            let plainOffset = item.plainCharOffsets[clampedNorm]
            let startIdx = item.plainText.index(item.plainText.startIndex, offsetBy: plainOffset, limitedBy: item.plainText.endIndex) ?? item.plainText.startIndex
            let endIdx = item.plainText.index(startIdx, offsetBy: 72, limitedBy: item.plainText.endIndex) ?? item.plainText.endIndex
            snippet = String(item.plainText[startIdx..<endIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            snippet = ""
        }

        return RelocatedPosition(
            chapterIndex: ch.index,
            chapterTitle: ch.title,
            localRatio: localRatio,
            globalProgress: globalProg,
            matchedSnippet: snippet,
            pdfPageIndex: nil,
            confidence: confidence
        )
    }

    private static func buildShingles(from text: String, size: Int, stride: Int, maxCount: Int) -> [String] {
        let chars = Array(text)
        guard chars.count >= size else { return [] }
        var out: [String] = []
        var i = 0
        while i + size <= chars.count && out.count < maxCount {
            out.append(String(chars[i..<(i + size)]))
            i += stride
        }
        return out
    }

    private static func normalizeWithMap(_ raw: String) -> (String, [Character], [Int]) {
        var normChars: [Character] = []
        var map: [Int] = []
        normChars.reserveCapacity(raw.count)
        map.reserveCapacity(raw.count)

        for (idx, ch) in raw.enumerated() {
            if isIgnorable(ch) { continue }
            let lower = String(ch).lowercased()
            for lc in lower {
                normChars.append(lc)
                map.append(idx)
            }
        }
        return (String(normChars), normChars, map)
    }

    private static func normalizeSimple(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for ch in raw {
            if isIgnorable(ch) { continue }
            out.append(String(ch).lowercased())
        }
        return out
    }

    private static func isIgnorable(_ ch: Character) -> Bool {
        if ch.isWhitespace || ch.isNewline { return true }
        for scalar in ch.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) { return true }
            // Zero-width space / BOM / soft hyphen / ideographic space
            if scalar.value == 0x200B || scalar.value == 0xFEFF || scalar.value == 0x00AD || scalar.value == 0x3000 {
                return true
            }
        }
        return false
    }

    private static func extractBodyHTML(from html: String) -> String {
        if let regex = try? NSRegularExpression(pattern: #"<body\b[^>]*>(.*)</body>"#, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            let ns = html as NSString
            if let m = regex.firstMatch(in: html, range: NSRange(location: 0, length: ns.length)), m.numberOfRanges >= 2 {
                return ns.substring(with: m.range(at: 1))
            }
        }
        return html
    }
}
