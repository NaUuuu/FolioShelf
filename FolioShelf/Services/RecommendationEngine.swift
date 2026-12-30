import Foundation

struct BookRecommendationsResult {
    let sameSeries: [BookSummary]
    let sameAuthor: [BookSummary]
    let algorithmic: [RecommendedBook]
}

actor RecommendationEngine {
    private let api: CalibreAPIClient
    private var tagDocumentFrequency: [String: Int] = [:]
    private var totalTagsLoadedAt: Date?

    init(api: CalibreAPIClient) {
        self.api = api
    }

    /// Loads same-series books, same-author books, and algorithmically ranked similar books in parallel.
    func loadRecommendations(for book: BookDetail) async -> BookRecommendationsResult {
        await ensureTagFrequenciesLoaded()

        // 1. Parallel fetch: same series + same author + algorithmic candidate pools
        async let seriesBooksTask: [BookSummary] = fetchSameSeries(for: book)
        async let authorBooksTask: [BookSummary] = fetchSameAuthor(for: book)
        async let algoPoolTask: [(source: String, books: [BookSummary])] = fetchAlgorithmicPools(for: book)

        let seriesBooks = await seriesBooksTask
        let authorBooks = await authorBooksTask
        let algoPools = await algoPoolTask

        let excludedSeriesIds = Set(seriesBooks.map(\.id)).union([book.id])
        let filteredAuthorBooks = authorBooks.filter { !excludedSeriesIds.contains($0.id) }

        let excludedAlgoIds = excludedSeriesIds.union(filteredAuthorBooks.map(\.id))
        let ranked = rankCandidates(for: book, pools: algoPools, excluding: excludedAlgoIds)

        return BookRecommendationsResult(
            sameSeries: seriesBooks,
            sameAuthor: filteredAuthorBooks,
            algorithmic: ranked
        )
    }

    /// Post-read recommendation engine shown when the user finishes a book.
    /// Weighs the just-finished book highest (~60%: next in series, same author, shared tags/publisher/title),
    /// blends in the user's whole-library reading taste profile (~40%), and appropriately demotes books
    /// that are already finished or currently being read.
    func loadPostReadRecommendations(
        for finishedBook: BookDetail,
        tasteProfile: GlobalTasteProfile
    ) async -> [RecommendedBook] {
        await ensureTagFrequenciesLoaded()

        // Fetch tag IDs for user's top global taste tags if we haven't mapped them
        let allTagsList = (try? await api.fetchBrowseEntities(kind: .tags).items) ?? []
        let tagIdByLowerName = Dictionary(
            allTagsList.compactMap { item -> (String, Int)? in
                guard let id = item.rawId.intValue else { return nil }
                return (item.name.lowercased(), id)
            },
            uniquingKeysWith: { first, _ in first }
        )

        async let seriesTask = fetchSameSeries(for: finishedBook)
        async let authorTask = fetchSameAuthor(for: finishedBook)
        async let bookPoolsTask = fetchAlgorithmicPools(for: finishedBook)

        // Fetch extra candidate pools driven by the user's whole-library favorite tags
        let finishedTagSet = Set(finishedBook.tags.map { $0.name.lowercased() })
        let globalExtraTags = tasteProfile.topPositiveTags
            .filter { !finishedTagSet.contains($0) }
            .prefix(3)

        async let globalPoolsTask: [(source: String, books: [BookSummary])] = withTaskGroup(of: (String, [BookSummary]).self) { group in
            for tagName in globalExtraTags {
                if let tid = tagIdByLowerName[tagName] {
                    group.addTask { [api] in
                        let items = (try? await api.fetchBooks(page: 1, perPage: 20, sort: .newest, tagId: tid).items) ?? []
                        return ("global_tag:\(tagName)", items)
                    }
                }
            }
            group.addTask { [api] in
                let items = (try? await api.fetchBooks(page: 1, perPage: 20, filter: "discover").items) ?? []
                return ("discover", items)
            }
            var out: [(String, [BookSummary])] = []
            for await item in group { out.append(item) }
            return out
        }

        let seriesBooks = await seriesTask
        let authorBooks = await authorTask
        var combinedPools = await bookPoolsTask
        combinedPools.append(contentsOf: await globalPoolsTask)

        var candidates: [Int: BookSummary] = [:]
        var hitSources: [Int: Set<String>] = [:]

        for item in seriesBooks where item.id != finishedBook.id {
            candidates[item.id] = item
            hitSources[item.id, default: []].insert("same_series")
        }
        for item in authorBooks where item.id != finishedBook.id {
            candidates[item.id] = item
            hitSources[item.id, default: []].insert("same_author")
        }
        for (src, list) in combinedPools {
            for item in list where item.id != finishedBook.id {
                candidates[item.id] = item
                hitSources[item.id, default: []].insert(src)
            }
        }

        let targetTags = finishedTagSet
        let targetTokens = Self.titleBigrams(finishedBook.title)
        let maxFreq = Double(max(10, tagDocumentFrequency.values.max() ?? 100))

        var scored: [RecommendedBook] = []

        for (bookId, cand) in candidates {
            let sources = hitSources[bookId] ?? []
            var currentBookScore: Double = 0
            var globalProfileScore: Double = 0
            var reason: String = "为你精选"

            // --- Part A: Just-Finished Book Signal (Primary ~60% weight) ---
            let isSameSeries = sources.contains("same_series")
            let isNextInSeries: Bool = {
                guard isSameSeries, let cur = finishedBook.seriesIndex, let idx = cand.seriesIndex else { return false }
                return idx > cur && idx <= cur + 1.05
            }()

            if isNextInSeries {
                currentBookScore += 16.0
                reason = "系列下一卷 · \(cand.seriesIndexFormatted ?? "续篇")"
            } else if isSameSeries {
                currentBookScore += 10.0
                reason = "同系列作品"
            }

            if sources.contains("same_author") {
                currentBookScore += 7.5
                if !isSameSeries { reason = "同作者力作" }
            }

            let candTagsLower = Set(cand.tags.map { $0.lowercased() })
            let sharedTags = targetTags.intersection(candTagsLower)
            var bestSharedTags: [(String, Double)] = []
            for rawTag in cand.tags {
                let key = rawTag.lowercased()
                if sharedTags.contains(key) {
                    let df = Double(tagDocumentFrequency[key] ?? 20)
                    let idf = log(1.0 + maxFreq / max(1.0, df))
                    currentBookScore += idf * 2.2
                    bestSharedTags.append((rawTag, idf))
                }
            }

            if sources.contains(where: { $0.hasPrefix("publisher:") }) {
                currentBookScore += 2.0
            }

            let candTokens = Self.titleBigrams(cand.title)
            if !targetTokens.isEmpty && !candTokens.isEmpty {
                let inter = targetTokens.intersection(candTokens).count
                let dice = (2.0 * Double(inter)) / Double(targetTokens.count + candTokens.count)
                currentBookScore += dice * 3.0
            }

            // --- Part B: Whole-Library Reading Profile Signal (~40% weight) ---
            var bestGlobalTag: (String, Double)? = nil
            for rawTag in cand.tags {
                let w = tasteProfile.tagWeights[rawTag.lowercased()] ?? 0
                globalProfileScore += w * 1.15
                if w > (bestGlobalTag?.1 ?? 0.5) {
                    bestGlobalTag = (rawTag, w)
                }
            }
            for author in cand.authors {
                globalProfileScore += (tasteProfile.authorWeights[author.lowercased()] ?? 0) * 1.5
            }
            if let s = cand.series, !s.isEmpty {
                globalProfileScore += (tasteProfile.seriesWeights[s.lowercased()] ?? 0) * 1.3
            }

            // Cap global component so current finished book stays the dominant influence
            let clampedGlobal = max(-6.0, min(11.0, globalProfileScore))
            var combined = currentBookScore * 0.65 + clampedGlobal * 0.35 + (sources.contains("hot") ? 0.8 : 0.0)

            // Human-readable reason selection
            if reason == "为你精选" {
                if !bestSharedTags.isEmpty {
                    let top = bestSharedTags.sorted { $0.1 > $1.1 }.prefix(2).map(\.0).joined(separator: " · ")
                    reason = "与本书相似 · \(top)"
                } else if let gTag = bestGlobalTag {
                    reason = "契合你的长期偏好 · \(gTag.0)"
                } else if sources.contains("hot") {
                    reason = "热门延伸阅读"
                }
            }

            // --- Part C: Demote Already Read / Currently Reading / Dropped Books ---
            let isFinished = cand.read || cand.readStatus == "finished" || tasteProfile.finishedBookIds.contains(bookId)
            let isInProgress = cand.inProgress || cand.readStatus == "in_progress" || tasteProfile.inProgressBookIds.contains(bookId)
            let isDropped = cand.readStatus == "did_not_finish" || tasteProfile.droppedBookIds.contains(bookId)

            if isFinished {
                combined = combined * 0.22 - 4.0
                reason = "已读 · \(reason)"
            } else if isDropped {
                combined = combined * 0.20 - 5.0
            } else if isInProgress {
                combined = combined * 0.62 - 1.5
                reason = "在读 · \(reason)"
            }

            scored.append(RecommendedBook(book: cand, score: combined, reason: reason))
        }

        let sorted = scored.sorted { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.001 { return lhs.score > rhs.score }
            return lhs.book.id > rhs.book.id
        }

        // Diversity pass (allow next-in-series freely, limit repeat authors otherwise)
        var finalList: [RecommendedBook] = []
        var authorCounts: [String: Int] = [:]
        for item in sorted {
            if finalList.count >= 18 { break }
            let primaryAuthor = item.book.authors.first?.lowercased() ?? ""
            let isSeriesNext = item.reason.hasPrefix("系列下一卷")
            if !isSeriesNext && !primaryAuthor.isEmpty && (authorCounts[primaryAuthor] ?? 0) >= 2 {
                continue
            }
            if !primaryAuthor.isEmpty {
                authorCounts[primaryAuthor, default: 0] += 1
            }
            finalList.append(item)
        }
        return finalList
    }

    private func ensureTagFrequenciesLoaded() async {
        if let loadedAt = totalTagsLoadedAt, Date().timeIntervalSince(loadedAt) < 1800, !tagDocumentFrequency.isEmpty {
            return
        }
        if let resp = try? await api.fetchBrowseEntities(kind: .tags) {
            var freq: [String: Int] = [:]
            for item in resp.items {
                freq[item.name.lowercased()] = max(1, item.count)
            }
            tagDocumentFrequency = freq
            totalTagsLoadedAt = Date()
        }
    }

    private func fetchSameSeries(for book: BookDetail) async -> [BookSummary] {
        guard let series = book.series else { return [] }
        do {
            let resp = try await api.fetchBooks(page: 1, perPage: 40, sort: .seriesAZ, seriesId: series.id)
            return resp.items
                .filter { $0.id != book.id }
                .sorted { lhs, rhs in
                    let lIdx = lhs.seriesIndex ?? Double.greatestFiniteMagnitude
                    let rIdx = rhs.seriesIndex ?? Double.greatestFiniteMagnitude
                    if lIdx != rIdx { return lIdx < rIdx }
                    return lhs.title < rhs.title
                }
        } catch {
            return []
        }
    }

    private func fetchSameAuthor(for book: BookDetail) async -> [BookSummary] {
        guard let primaryAuthor = book.authors.first else { return [] }
        do {
            let resp = try await api.fetchBooks(page: 1, perPage: 24, sort: .newest, authorId: primaryAuthor.id)
            return resp.items.filter { $0.id != book.id }
        } catch {
            return []
        }
    }

    private func fetchAlgorithmicPools(for book: BookDetail) async -> [(source: String, books: [BookSummary])] {
        // Choose up to 4 most informative (rarest, non-trivial) tags for IDF-targeted candidate retrieval
        let sortedTags = book.tags.sorted { a, b in
            let fa = tagDocumentFrequency[a.name.lowercased()] ?? 500
            let fb = tagDocumentFrequency[b.name.lowercased()] ?? 500
            // Prefer tags with at least 2 books, ordered by rarity (lowest count first)
            let aSingle = fa <= 1
            let bSingle = fb <= 1
            if aSingle != bSingle { return !aSingle }
            return fa < fb
        }
        let selectedTags = Array(sortedTags.prefix(4))
        let publisher = book.publishers.first

        return await withTaskGroup(of: (String, [BookSummary]).self) { group in
            for tag in selectedTags {
                group.addTask { [api] in
                    let items = (try? await api.fetchBooks(page: 1, perPage: 24, sort: .newest, tagId: tag.id).items) ?? []
                    return ("tag:\(tag.name)", items)
                }
            }
            if let pub = publisher {
                group.addTask { [api] in
                    let items = (try? await api.fetchBooks(page: 1, perPage: 16, sort: .newest, publisherId: pub.id).items) ?? []
                    return ("publisher:\(pub.name)", items)
                }
            }
            // Add hot + discover pools for quality & serendipity when tags are sparse
            group.addTask { [api] in
                let items = (try? await api.fetchBooks(page: 1, perPage: 16, filter: "hot").items) ?? []
                return ("hot", items)
            }
            group.addTask { [api] in
                let items = (try? await api.fetchBooks(page: 1, perPage: 16, filter: "discover").items) ?? []
                return ("discover", items)
            }

            var results: [(String, [BookSummary])] = []
            for await entry in group {
                results.append(entry)
            }
            return results
        }
    }

    private func rankCandidates(
        for book: BookDetail,
        pools: [(source: String, books: [BookSummary])],
        excluding: Set<Int>
    ) -> [RecommendedBook] {
        var candidates: [Int: BookSummary] = [:]
        var hitSources: [Int: Set<String>] = [:]

        for (source, list) in pools {
            for item in list where !excluding.contains(item.id) {
                candidates[item.id] = item
                hitSources[item.id, default: []].insert(source)
            }
        }

        let targetTags = Set(book.tags.map { $0.name.lowercased() })
        let targetAuthors = Set(book.authors.map { $0.name.lowercased() })
        let targetFormats = Set(book.formats.map { $0.format.uppercased() })
        let targetTokens = Self.titleBigrams(book.title)
        let maxFreq = Double(max(10, tagDocumentFrequency.values.max() ?? 100))

        var scored: [RecommendedBook] = []

        for (bookId, candidate) in candidates {
            let sources = hitSources[bookId] ?? []
            let candTags = Set(candidate.tags.map { $0.lowercased() })
            let sharedTags = targetTags.intersection(candTags)

            // 1. IDF-weighted tag similarity (dominant signal)
            var idfOverlap: Double = 0
            var bestSharedTagNames: [(name: String, weight: Double)] = []
            for rawTag in candidate.tags {
                let key = rawTag.lowercased()
                if sharedTags.contains(key) {
                    let df = Double(tagDocumentFrequency[key] ?? 20)
                    let idf = log(1.0 + maxFreq / max(1.0, df))
                    idfOverlap += idf
                    bestSharedTagNames.append((rawTag, idf))
                }
            }
            let unionCount = max(1, targetTags.union(candTags).count)
            let jaccard = Double(sharedTags.count) / Double(unionCount)
            let tagScore = idfOverlap * 2.4 + jaccard * 4.5

            // 2. Title CJK bigram + word similarity (captures shared sub-genre/theme)
            let candTokens = Self.titleBigrams(candidate.title)
            let titleDice: Double
            if !targetTokens.isEmpty && !candTokens.isEmpty {
                let inter = targetTokens.intersection(candTokens).count
                titleDice = (2.0 * Double(inter)) / Double(targetTokens.count + candTokens.count)
            } else {
                titleDice = 0
            }
            let titleScore = titleDice * 3.5

            // 3. Publisher match bonus
            let samePublisher = sources.contains { $0.hasPrefix("publisher:") }
            let publisherScore: Double = samePublisher ? 2.2 : 0.0

            // 4. Format compatibility & popularity/rating prior
            let candFormats = Set(candidate.formats.map { $0.uppercased() })
            let formatBonus: Double = !targetFormats.intersection(candFormats).isEmpty ? 0.35 : 0.0
            let hotBonus: Double = sources.contains("hot") ? 0.9 : 0.0
            let ratingBonus: Double = (candidate.personalRating ?? 0) >= 8 ? 0.8 : 0.0
            let unreadBonus: Double = !candidate.read ? 0.45 : 0.0

            // Slight de-duplication penalty if co-authored with same author (already shown in Same Author section)
            let candAuthors = Set(candidate.authors.map { $0.lowercased() })
            let sameAuthorPenalty: Double = !targetAuthors.intersection(candAuthors).isEmpty ? -3.0 : 0.0

            let totalScore = tagScore + titleScore + publisherScore + formatBonus + hotBonus + ratingBonus + unreadBonus + sameAuthorPenalty

            // Craft concise human-readable reason label
            let reason: String
            if !bestSharedTagNames.isEmpty {
                let topTags = bestSharedTagNames
                    .sorted { $0.weight > $1.weight }
                    .prefix(2)
                    .map(\.name)
                    .joined(separator: " · ")
                reason = "相似标签 · \(topTags)"
            } else if samePublisher {
                reason = "同出版社精选"
            } else if titleDice >= 0.18 {
                reason = "主题高度相关"
            } else if sources.contains("hot") {
                reason = "热门延伸阅读"
            } else {
                reason = "为你发现"
            }

            scored.append(RecommendedBook(book: candidate, score: totalScore, reason: reason))
        }

        // Sort descending by score, then apply diversity filter (max 2 per author, max 1 per series)
        let sorted = scored.sorted { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.001 { return lhs.score > rhs.score }
            return lhs.book.id > rhs.book.id
        }

        var finalList: [RecommendedBook] = []
        var authorCounts: [String: Int] = [:]
        var seenSeries: Set<Int> = []

        for item in sorted {
            if finalList.count >= 16 { break }
            let primaryAuthor = item.book.authors.first?.lowercased() ?? ""
            if !primaryAuthor.isEmpty, (authorCounts[primaryAuthor] ?? 0) >= 2 {
                continue
            }
            if let sid = item.book.seriesId, seenSeries.contains(sid) {
                continue
            }
            if !primaryAuthor.isEmpty {
                authorCounts[primaryAuthor, default: 0] += 1
            }
            if let sid = item.book.seriesId {
                seenSeries.insert(sid)
            }
            finalList.append(item)
        }

        return finalList
    }

    private static func titleBigrams(_ text: String) -> Set<String> {
        let cleaned = text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
        let chars = Array(cleaned)
        guard chars.count >= 2 else { return cleaned.isEmpty ? [] : [cleaned] }
        var result = Set<String>()
        for i in 0..<(chars.count - 1) {
            result.insert(String([chars[i], chars[i + 1]]))
        }
        return result
    }
}
