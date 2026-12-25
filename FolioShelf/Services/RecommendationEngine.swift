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
            let candTags = Set(candidate.tags.map { $0.name.lowercased() })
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
