import Foundation
import UIKit

enum APIError: LocalizedError {
    case notConfigured
    case offline
    case invalidURL
    case unauthorized(String)
    case httpStatus(Int, String)
    case decodingError(String)
    case networkError(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "请先配置服务器地址"
        case .offline: return "无法连接到服务器，请检查局域网或外网地址"
        case .invalidURL: return "服务器地址格式无效"
        case .unauthorized(let msg): return msg.isEmpty ? "登录已过期或账号密码错误" : msg
        case .httpStatus(let code, let msg): return msg.isEmpty ? "服务器返回错误 (\(code))" : msg
        case .decodingError(let msg): return "数据解析失败：\(msg)"
        case .networkError(let msg): return "网络请求失败：\(msg)"
        }
    }
}

private struct APIErrorEnvelope: Decodable {
    struct Inner: Decodable {
        let code: String?
        let message: String?
    }
    let error: Inner?
}

final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, URLSessionDataDelegate {
    private let onProgress: @MainActor (Double) -> Void
    private var receivedData = Data()
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?

    init(onProgress: @escaping @MainActor (Double) -> Void) {
        self.onProgress = onProgress
    }

    func start(request: URLRequest, bodyFileURL: URL, session: URLSession) async throws -> (Data, URLResponse) {
        try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
            let task = session.uploadTask(with: request, fromFile: bodyFileURL)
            task.resume()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        if totalBytesExpectedToSend > 0 {
            let progress = min(1.0, max(0.0, Double(totalBytesSent) / Double(totalBytesExpectedToSend)))
            let callback = onProgress
            Task { @MainActor in
                callback(progress)
            }
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        receivedData.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            continuation?.resume(throwing: error)
        } else if let response = task.response {
            continuation?.resume(returning: (receivedData, response))
        } else {
            continuation?.resume(throwing: APIError.networkError("上传响应为空"))
        }
        continuation = nil
    }
}

final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate {
    private let onProgress: @MainActor (Double) -> Void
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?

    init(onProgress: @escaping @MainActor (Double) -> Void) {
        self.onProgress = onProgress
    }

    func start(request: URLRequest, session: URLSession) async throws -> (URL, URLResponse) {
        try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
            let task = session.downloadTask(with: request)
            task.resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 {
            let progress = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
            let callback = onProgress
            Task { @MainActor in
                callback(progress)
            }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        // Move out of system temp immediately before this delegate returns
        let tempCopy = FileManager.default.temporaryDirectory
            .appendingPathComponent("folioshelf_dl_\(UUID().uuidString)")
        do {
            try FileManager.default.copyItem(at: location, to: tempCopy)
            if let response = downloadTask.response {
                continuation?.resume(returning: (tempCopy, response))
            } else {
                continuation?.resume(throwing: APIError.networkError("下载响应为空"))
            }
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            continuation?.resume(throwing: error)
            continuation = nil
        }
    }
}

final class CalibreAPIClient {
    private let routeManager: NetworkRouteManager
    private let session: URLSession
    private let cookieStorage: HTTPCookieStorage

    private let imageMemoryCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 220
        cache.totalCostLimit = 80 * 1024 * 1024
        return cache
    }()

    private let coverDiskCacheURL: URL
    private let authLock = NSLock()
    private var authenticatedOrigin: String?
    private var inFlightAuthTask: Task<Void, Error>?
    private var credentialsProvider: () -> (username: String, password: String)

    // Lightweight TTL JSON response cache so navigating between tabs and screens feels instantaneous
    private struct CachedPayload {
        let data: Data
        let storedAt: Date
    }
    private let responseCacheLock = NSLock()
    private var responseCache: [String: CachedPayload] = [:]
    private let defaultCacheTTL: TimeInterval = 300 // 5 minutes

    init(routeManager: NetworkRouteManager,
         credentialsProvider: @escaping () -> (username: String, password: String)) {
        self.routeManager = routeManager
        self.credentialsProvider = credentialsProvider

        let storage = HTTPCookieStorage.shared
        storage.cookieAcceptPolicy = .always
        self.cookieStorage = storage

        let cfg = URLSessionConfiguration.default
        cfg.httpCookieStorage = storage
        cfg.httpShouldSetCookies = true
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 180
        cfg.requestCachePolicy = .useProtocolCachePolicy
        self.session = URLSession(configuration: cfg)

        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        self.coverDiskCacheURL = caches.appendingPathComponent("FolioShelfCovers", isDirectory: true)
        try? FileManager.default.createDirectory(at: coverDiskCacheURL, withIntermediateDirectories: true)
    }

    func invalidateAuthState() {
        authLock.lock()
        authenticatedOrigin = nil
        authLock.unlock()
    }

    func clearResponseCache() {
        responseCacheLock.lock()
        responseCache.removeAll()
        responseCacheLock.unlock()
    }

    func invalidateBookCaches(bookId: Int) {
        responseCacheLock.lock()
        let detailNeedle = "/api/v1/books/\(bookId)"
        responseCache = responseCache.filter { key, _ in
            !key.contains(detailNeedle) && !key.contains("/api/v1/books?") && !key.contains("/api/v1/magicshelf/")
        }
        responseCacheLock.unlock()
    }

    private func cacheKey(path: String, queryItems: [URLQueryItem]) -> String {
        if queryItems.isEmpty { return path }
        let sorted = queryItems.sorted { ($0.name, $0.value ?? "") < ($1.name, $1.value ?? "") }
        let qs = sorted.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&")
        return "\(path)?\(qs)"
    }

    private func cachedData(for key: String, ttl: TimeInterval) -> Data? {
        responseCacheLock.lock()
        defer { responseCacheLock.unlock() }
        guard let entry = responseCache[key] else { return nil }
        if Date().timeIntervalSince(entry.storedAt) > ttl {
            responseCache.removeValue(forKey: key)
            return nil
        }
        return entry.data
    }

    private func storeCachedData(_ data: Data, for key: String) {
        responseCacheLock.lock()
        if responseCache.count > 180 {
            let cutoff = Date().addingTimeInterval(-defaultCacheTTL)
            responseCache = responseCache.filter { $0.value.storedAt >= cutoff }
        }
        responseCache[key] = CachedPayload(data: data, storedAt: Date())
        responseCacheLock.unlock()
    }

    private func getAuthenticatedOrigin() -> String? {
        authLock.lock()
        defer { authLock.unlock() }
        return authenticatedOrigin
    }

    private func setAuthenticatedOrigin(_ origin: String?) {
        authLock.lock()
        authenticatedOrigin = origin
        authLock.unlock()
    }

    private func originKey(for baseURL: URL) -> String {
        "\(baseURL.scheme ?? "http")://\(baseURL.host ?? ""):\(baseURL.port ?? 80)"
    }

    private func currentBaseURL() async throws -> URL {
        let route = await routeManager.resolveRoute(force: false)
        switch route {
        case .lan(let url), .wan(let url):
            return url
        case .unconfigured:
            throw APIError.notConfigured
        case .offline, .detecting:
            let retried = await routeManager.resolveRoute(force: true)
            if let url = retried.url { return url }
            throw APIError.offline
        }
    }

    private func buildURL(baseURL: URL, path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw APIError.invalidURL
        }
        let cleanPath = path.hasPrefix("/") ? path : "/" + path
        // Separate existing query string if path already contains one (e.g. cover_url with ?c=...)
        if let qIdx = cleanPath.firstIndex(of: "?") {
            let pathPart = String(cleanPath[..<qIdx])
            let queryPart = String(cleanPath[cleanPath.index(after: qIdx)...])
            components.path = (components.path == "/" ? "" : components.path) + pathPart
            var existing = URLComponents(string: "http://placeholder?" + queryPart)?.queryItems ?? []
            existing.append(contentsOf: queryItems)
            if !existing.isEmpty { components.queryItems = existing }
        } else {
            components.path = (components.path == "/" ? "" : components.path) + cleanPath
            if !queryItems.isEmpty { components.queryItems = queryItems }
        }
        guard let finalURL = components.url else {
            throw APIError.invalidURL
        }
        return finalURL
    }

    // MARK: - Auth

    func login(username: String, password: String, baseURL explicitBaseURL: URL? = nil) async throws -> UserInfo {
        let baseURL: URL
        if let explicitBaseURL {
            baseURL = explicitBaseURL
        } else {
            baseURL = try await currentBaseURL()
        }

        // 1. Obtain CSRF token
        let csrfURL = try buildURL(baseURL: baseURL, path: "/api/v1/auth/csrf")
        var csrfReq = URLRequest(url: csrfURL)
        csrfReq.httpMethod = "GET"
        csrfReq.setValue("application/json", forHTTPHeaderField: "Accept")
        csrfReq.setValue("1", forHTTPHeaderField: "X-CWNG-Client")

        let (csrfData, csrfResp) = try await session.data(for: csrfReq)
        guard let httpCsrf = csrfResp as? HTTPURLResponse, (200...299).contains(httpCsrf.statusCode) else {
            throw APIError.networkError("无法获取登录令牌")
        }
        let csrfToken = (try? JSONDecoder().decode(CSRFResponse.self, from: csrfData).csrfToken) ?? ""

        // 2. If username is blank, check anonymous browsing via /auth/me
        if username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let me = try await fetchMeDirect(baseURL: baseURL)
            setAuthenticatedOrigin(originKey(for: baseURL))
            return me
        }

        // 3. POST /api/v1/auth/login
        let loginURL = try buildURL(baseURL: baseURL, path: "/api/v1/auth/login")
        var req = URLRequest(url: loginURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("1", forHTTPHeaderField: "X-CWNG-Client")
        if !csrfToken.isEmpty {
            req.setValue(csrfToken, forHTTPHeaderField: "X-CSRFToken")
        }
        let body: [String: Any] = [
            "username": username,
            "password": password,
            "remember": true
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.networkError("无效的服务器响应")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            let msg = parseErrorMessage(from: data) ?? "用户名或密码错误"
            throw APIError.unauthorized(msg)
        }
        if http.statusCode == 429 {
            throw APIError.httpStatus(429, "登录尝试过于频繁，请稍后再试")
        }
        guard (200...299).contains(http.statusCode) else {
            throw APIError.httpStatus(http.statusCode, parseErrorMessage(from: data) ?? "")
        }

        let user = try JSONDecoder().decode(UserInfo.self, from: data)
        setAuthenticatedOrigin(originKey(for: baseURL))
        return user
    }

    func fetchMe() async throws -> UserInfo {
        try await requestJSON(path: "/api/v1/auth/me")
    }

    private func fetchMeDirect(baseURL: URL) async throws -> UserInfo {
        let url = try buildURL(baseURL: baseURL, path: "/api/v1/auth/me")
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("1", forHTTPHeaderField: "X-CWNG-Client")
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw APIError.networkError("服务器无响应")
        }
        if http.statusCode == 401 {
            throw APIError.unauthorized("服务器需要账号登录")
        }
        guard (200...299).contains(http.statusCode) else {
            throw APIError.httpStatus(http.statusCode, parseErrorMessage(from: data) ?? "")
        }
        return try JSONDecoder().decode(UserInfo.self, from: data)
    }

    private func ensureAuthenticated(for baseURL: URL) async throws {
        let origin = originKey(for: baseURL)
        if getAuthenticatedOrigin() == origin { return }

        // Coalesce concurrent authentication calls into a single login request
        // so parallel API/cover fetches never trip Calibre-Web-NextGen's 3/min login rate limit.
        authLock.lock()
        if let existing = inFlightAuthTask {
            authLock.unlock()
            try await existing.value
            return
        }
        let task = Task<Void, Error> { [self] in
            defer {
                self.authLock.lock()
                self.inFlightAuthTask = nil
                self.authLock.unlock()
            }
            if self.getAuthenticatedOrigin() == origin { return }
            let creds = self.credentialsProvider()
            if !creds.username.isEmpty {
                _ = try await self.login(username: creds.username, password: creds.password, baseURL: baseURL)
            } else {
                _ = try? await self.fetchMeDirect(baseURL: baseURL)
                self.setAuthenticatedOrigin(origin)
            }
        }
        inFlightAuthTask = task
        authLock.unlock()
        try await task.value
    }

    func logout() async {
        if let baseURL = await routeManager.activeRoute.url,
           let url = try? buildURL(baseURL: baseURL, path: "/api/v1/auth/logout") {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("1", forHTTPHeaderField: "X-CWNG-Client")
            _ = try? await session.data(for: req)
        }
        setAuthenticatedOrigin(nil)
        if let cookies = cookieStorage.cookies {
            for cookie in cookies {
                cookieStorage.deleteCookie(cookie)
            }
        }
    }

    // MARK: - Generic Request with Auto Failover & Auto Re-auth

    private func performRawRequest(
        path: String,
        method: String = "GET",
        queryItems: [URLQueryItem] = [],
        jsonBody: Data? = nil,
        allowRetryAuth: Bool = true,
        allowFailover: Bool = true
    ) async throws -> (Data, HTTPURLResponse, URL) {
        let baseURL = try await currentBaseURL()
        try await ensureAuthenticated(for: baseURL)

        let url = try buildURL(baseURL: baseURL, path: path, queryItems: queryItems)
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("1", forHTTPHeaderField: "X-CWNG-Client")

        if let jsonBody {
            req.httpBody = jsonBody
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if method != "GET" {
                if let csrf = await fetchCSRFToken(baseURL: baseURL) {
                    req.setValue(csrf, forHTTPHeaderField: "X-CSRFToken")
                }
            }
        }

        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                throw APIError.networkError("无效响应")
            }

            if http.statusCode == 401 && allowRetryAuth {
                setAuthenticatedOrigin(nil)
                let creds = credentialsProvider()
                if !creds.username.isEmpty {
                    _ = try await login(username: creds.username, password: creds.password, baseURL: baseURL)
                    return try await performRawRequest(
                        path: path, method: method, queryItems: queryItems,
                        jsonBody: jsonBody, allowRetryAuth: false, allowFailover: allowFailover
                    )
                }
                throw APIError.unauthorized(parseErrorMessage(from: data) ?? "登录已失效")
            }

            guard (200...299).contains(http.statusCode) else {
                throw APIError.httpStatus(http.statusCode, parseErrorMessage(from: data) ?? "")
            }
            return (data, http, baseURL)
        } catch let error as APIError {
            throw error
        } catch is CancellationError {
            // Never treat SwiftUI Task cancellation (e.g. scrolling covers off-screen) as a network failure!
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            // If we were on LAN and hit a genuine transport error (not cancellation), re-verify LAN before failing over to WAN.
            let wasLAN = await routeManager.activeRoute.isLAN
            if allowFailover && wasLAN {
                let nextRoute = await routeManager.verifyLANOrFailover()
                if nextRoute.isConnected {
                    return try await performRawRequest(
                        path: path, method: method, queryItems: queryItems,
                        jsonBody: jsonBody, allowRetryAuth: allowRetryAuth, allowFailover: false
                    )
                }
            }
            throw APIError.networkError(error.localizedDescription)
        }
    }

    private func fetchCSRFToken(baseURL: URL) async -> String? {
        guard let url = try? buildURL(baseURL: baseURL, path: "/api/v1/auth/csrf") else { return nil }
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("1", forHTTPHeaderField: "X-CWNG-Client")
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let parsed = try? JSONDecoder().decode(CSRFResponse.self, from: data) else {
            return nil
        }
        return parsed.csrfToken
    }

    private func requestJSON<T: Decodable>(
        path: String,
        method: String = "GET",
        queryItems: [URLQueryItem] = [],
        jsonBody: Data? = nil,
        cacheTTL: TimeInterval? = nil,
        forceRefresh: Bool = false
    ) async throws -> T {
        let key = cacheKey(path: path, queryItems: queryItems)
        if method == "GET", let ttl = cacheTTL, !forceRefresh, let cached = cachedData(for: key, ttl: ttl) {
            if let decoded = try? JSONDecoder().decode(T.self, from: cached) {
                return decoded
            }
        }

        let (data, _, _) = try await performRawRequest(
            path: path, method: method, queryItems: queryItems, jsonBody: jsonBody
        )
        if method == "GET", cacheTTL != nil {
            storeCachedData(data, for: key)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw APIError.decodingError(error.localizedDescription)
        }
    }

    private func parseErrorMessage(from data: Data) -> String? {
        if let env = try? JSONDecoder().decode(APIErrorEnvelope.self, from: data),
           let msg = env.error?.message, !msg.isEmpty {
            return msg
        }
        return nil
    }

    // MARK: - Catalog & Discover Endpoints

    func fetchBooks(
        page: Int = 1,
        perPage: Int = 30,
        sort: BookSortOption = .newest,
        filter: String? = nil,
        search: String? = nil,
        authorId: Int? = nil,
        seriesId: Int? = nil,
        tagId: Int? = nil,
        publisherId: Int? = nil,
        languageCode: String? = nil,
        ratingId: Int? = nil,
        format: String? = nil,
        forceRefresh: Bool = false
    ) async throws -> BookListResponse {
        var items: [URLQueryItem] = [
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "per_page", value: String(perPage)),
            URLQueryItem(name: "sort", value: sort.rawValue)
        ]
        if let filter, !filter.isEmpty, filter != "all" {
            items.append(URLQueryItem(name: "filter", value: filter))
        }
        if let search, !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "search", value: search.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        if let authorId { items.append(URLQueryItem(name: "author", value: String(authorId))) }
        if let seriesId { items.append(URLQueryItem(name: "series", value: String(seriesId))) }
        if let tagId { items.append(URLQueryItem(name: "tag", value: String(tagId))) }
        if let publisherId { items.append(URLQueryItem(name: "publisher", value: String(publisherId))) }
        if let languageCode, !languageCode.isEmpty { items.append(URLQueryItem(name: "language", value: languageCode)) }
        if let ratingId { items.append(URLQueryItem(name: "rating", value: String(ratingId))) }
        if let format, !format.isEmpty { items.append(URLQueryItem(name: "format", value: format)) }

        let ttl: TimeInterval? = (filter == "discover") ? (forceRefresh ? nil : 180) : defaultCacheTTL
        return try await requestJSON(path: "/api/v1/books", queryItems: items, cacheTTL: ttl, forceRefresh: forceRefresh)
    }

    func fetchBookDetail(id: Int, forceRefresh: Bool = false) async throws -> BookDetail {
        try await requestJSON(path: "/api/v1/books/\(id)", cacheTTL: defaultCacheTTL, forceRefresh: forceRefresh)
    }

    /// Updates the per-user reading status on Calibre-Web-NextGen (`unread`, `in_progress`, `finished`, `on_hold`, `did_not_finish`).
    func setBookReadStatus(bookId: Int, status: ReadStatusOption) async throws {
        struct StatusBody: Encodable {
            let status: String
        }
        let body = try JSONEncoder().encode(StatusBody(status: status.rawValue))
        _ = try await performRawRequest(
            path: "/api/v1/books/\(bookId)/read-status",
            method: "POST",
            jsonBody: body
        )
        invalidateBookCaches(bookId: bookId)
    }

    // MARK: - Browse Categories & Shelves

    func fetchBrowseEntities(
        kind: BrowseCategoryKind,
        query: String? = nil,
        offset: Int = 0,
        limit: Int = 80,
        forceRefresh: Bool = false
    ) async throws -> BrowseListResponse {
        var items: [URLQueryItem] = []
        if kind.supportsServerPaging {
            items.append(URLQueryItem(name: "limit", value: String(limit)))
            items.append(URLQueryItem(name: "offset", value: String(offset)))
            if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                items.append(URLQueryItem(name: "q", value: query.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
        }
        return try await requestJSON(path: kind.apiPath, queryItems: items, cacheTTL: defaultCacheTTL, forceRefresh: forceRefresh)
    }

    /// Loads the complete list of entities for a browse category (for multilingual quick-index scrolling and random picking).
    func fetchAllBrowseEntities(kind: BrowseCategoryKind, forceRefresh: Bool = false) async throws -> [BrowseEntity] {
        if kind == .series {
            // Series includes cover_url only when limit is specified (max 500 per page).
            var all: [BrowseEntity] = []
            var offset = 0
            for _ in 0..<12 {
                let page = try await fetchBrowseEntities(kind: .series, query: nil, offset: offset, limit: 500, forceRefresh: forceRefresh)
                all.append(contentsOf: page.items)
                if let next = page.nextOffset, next > offset, !page.items.isEmpty {
                    offset = next
                } else {
                    break
                }
            }
            return all
        } else {
            // Omitting limit returns the entire list in one fast request for authors, tags, publishers, languages, formats, ratings.
            let resp: BrowseListResponse = try await requestJSON(path: kind.apiPath, cacheTTL: defaultCacheTTL, forceRefresh: forceRefresh)
            return resp.items
        }
    }

    func fetchShelves(forceRefresh: Bool = false) async throws -> [ShelfItem] {
        let resp: ShelfListResponse = try await requestJSON(path: "/api/v1/shelves", cacheTTL: defaultCacheTTL, forceRefresh: forceRefresh)
        return resp.items
    }

    func fetchShelfBooks(shelfId: Int, page: Int = 1, perPage: Int = 30, sort: String = "stored", forceRefresh: Bool = false) async throws -> BookListResponse {
        try await requestJSON(
            path: "/api/v1/shelves/\(shelfId)",
            queryItems: [
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "per_page", value: String(perPage)),
                URLQueryItem(name: "sort", value: sort)
            ],
            cacheTTL: defaultCacheTTL,
            forceRefresh: forceRefresh
        )
    }

    func fetchMagicShelves(forceRefresh: Bool = false) async throws -> [MagicShelfItem] {
        let resp: MagicShelfListResponse = try await requestJSON(path: "/api/v1/magicshelves", cacheTTL: defaultCacheTTL, forceRefresh: forceRefresh)
        return resp.items
    }

    func fetchMagicShelfBooks(shelfId: Int, page: Int = 1, perPage: Int = 30, sort: BookSortOption = .newest, forceRefresh: Bool = false) async throws -> BookListResponse {
        try await requestJSON(
            path: "/api/v1/magicshelf/\(shelfId)",
            queryItems: [
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "per_page", value: String(perPage)),
                URLQueryItem(name: "sort", value: sort.rawValue)
            ],
            cacheTTL: defaultCacheTTL,
            forceRefresh: forceRefresh
        )
    }

    // MARK: - Search

    func fetchSearchOptions() async throws -> SearchOptionsResponse {
        try await requestJSON(path: "/api/v1/search/options")
    }

    func advancedSearch(_ payload: AdvancedSearchPayload) async throws -> BookListResponse {
        let body = try JSONEncoder().encode(payload)
        return try await requestJSON(path: "/api/v1/search/advanced", method: "POST", jsonBody: body)
    }

    // MARK: - Authenticated Cover Loading with Memory + Disk Cache

    func cachedCoverImage(for relativePath: String) -> UIImage? {
        if let mem = imageMemoryCache.object(forKey: relativePath as NSString) {
            return mem
        }
        let diskFile = diskCacheFile(for: relativePath)
        if let data = try? Data(contentsOf: diskFile), let img = UIImage(data: data) {
            imageMemoryCache.setObject(img, forKey: relativePath as NSString)
            return img
        }
        return nil
    }

    func loadCoverImage(relativePath: String) async -> (UIImage?, Data?) {
        if let mem = imageMemoryCache.object(forKey: relativePath as NSString) {
            let diskData = try? Data(contentsOf: diskCacheFile(for: relativePath))
            return (mem, diskData ?? mem.jpegData(compressionQuality: 0.82))
        }
        let diskFile = diskCacheFile(for: relativePath)
        if let data = try? Data(contentsOf: diskFile), let img = UIImage(data: data) {
            imageMemoryCache.setObject(img, forKey: relativePath as NSString)
            return (img, data)
        }

        do {
            // Cover image fetches must never tear down or failover the active network route.
            let (data, _, _) = try await performRawRequest(path: relativePath, allowFailover: false)
            if let img = UIImage(data: data) {
                imageMemoryCache.setObject(img, forKey: relativePath as NSString)
                try? data.write(to: diskFile, options: .atomic)
                return (img, data)
            }
        } catch {
            return (nil, nil)
        }
        return (nil, nil)
    }

    func clearCoverCache() {
        imageMemoryCache.removeAllObjects()
        try? FileManager.default.removeItem(at: coverDiskCacheURL)
        try? FileManager.default.createDirectory(at: coverDiskCacheURL, withIntermediateDirectories: true)
    }

    private func diskCacheFile(for key: String) -> URL {
        var hash: UInt64 = 14695981039346656037
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return coverDiskCacheURL.appendingPathComponent(String(hash, radix: 16) + ".img")
    }

    // MARK: - Book Upload, Format Replacement & Metadata Editing

    func uploadNewBooks(
        fileURLs: [URL],
        onProgress: @escaping @MainActor (Double) -> Void
    ) async throws -> UploadBooksResponse {
        let items = fileURLs.map { (fieldName: "file", fileURL: $0, fileName: $0.lastPathComponent, mimeType: Self.mimeType(for: $0.pathExtension)) }
        let (data, _) = try await performMultipartUpload(path: "/api/v1/upload", files: items, onProgress: onProgress)
        clearResponseCache()
        return try JSONDecoder().decode(UploadBooksResponse.self, from: data)
    }

    func uploadFormatToBook(
        bookId: Int,
        fileURL: URL,
        onProgress: @escaping @MainActor (Double) -> Void
    ) async throws -> AddFormatResponse {
        let item = (fieldName: "file", fileURL: fileURL, fileName: fileURL.lastPathComponent, mimeType: Self.mimeType(for: fileURL.pathExtension))
        let (data, _) = try await performMultipartUpload(path: "/api/v1/books/\(bookId)/formats", files: [item], onProgress: onProgress)
        invalidateBookCaches(bookId: bookId)
        return try JSONDecoder().decode(AddFormatResponse.self, from: data)
    }

    func deleteBookFormat(bookId: Int, format: String) async throws {
        let fmt = format.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        _ = try await performRawRequest(
            path: "/api/v1/books/\(bookId)/formats/\(fmt)/delete",
            method: "POST",
            jsonBody: Data("{}".utf8)
        )
        invalidateBookCaches(bookId: bookId)
    }

    func fetchEditableMetadata(bookId: Int) async throws -> EditableMetadata {
        try await requestJSON(path: "/api/v1/books/\(bookId)/metadata", cacheTTL: nil, forceRefresh: true)
    }

    func updateBookMetadata(bookId: Int, payload: MetadataUpdatePayload) async throws -> EditableMetadata {
        let body = try JSONEncoder().encode(payload)
        let updated: EditableMetadata = try await requestJSON(
            path: "/api/v1/books/\(bookId)/metadata",
            method: "POST",
            jsonBody: body,
            cacheTTL: nil,
            forceRefresh: true
        )
        clearResponseCache()
        return updated
    }

    func fetchMetadataTypeahead(field: String, query: String) async -> [String] {
        let items = [URLQueryItem(name: "q", value: query)]
        guard let resp: TypeaheadResponse = try? await requestJSON(
            path: "/api/v1/metadata/typeahead/\(field)",
            queryItems: items,
            cacheTTL: 60,
            forceRefresh: false
        ) else {
            return []
        }
        return resp.suggestions
    }

    func uploadBookCover(
        bookId: Int,
        imageData: Data,
        fileName: String = "cover.jpg",
        onProgress: @escaping @MainActor (Double) -> Void = { _ in }
    ) async throws -> CoverUpdateResponse {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("folioshelf_cover_\(UUID().uuidString).jpg")
        try imageData.write(to: tempURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let item = (fieldName: "file", fileURL: tempURL, fileName: fileName, mimeType: "image/jpeg")
        let (data, _) = try await performMultipartUpload(path: "/api/v1/books/\(bookId)/cover", files: [item], onProgress: onProgress)
        invalidateBookCaches(bookId: bookId)
        return try JSONDecoder().decode(CoverUpdateResponse.self, from: data)
    }

    func updateBookCoverFromURL(bookId: Int, imageURL: String) async throws -> CoverUpdateResponse {
        struct CoverURLBody: Encodable { let url: String }
        let body = try JSONEncoder().encode(CoverURLBody(url: imageURL))
        let resp: CoverUpdateResponse = try await requestJSON(
            path: "/api/v1/books/\(bookId)/cover",
            method: "POST",
            jsonBody: body,
            cacheTTL: nil,
            forceRefresh: true
        )
        invalidateBookCaches(bookId: bookId)
        return resp
    }

    /// Polls the newest books list until a newly uploaded book finishes server ingest.
    func waitForNewlyIngestedBook(previousTopBookId: Int?, maxAttempts: Int = 12) async -> BookSummary? {
        for _ in 0..<maxAttempts {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if Task.isCancelled { return nil }
            if let resp = try? await fetchBooks(page: 1, perPage: 6, sort: .newest, forceRefresh: true) {
                if let prev = previousTopBookId {
                    if let newer = resp.items.first(where: { $0.id > prev }) {
                        return newer
                    }
                } else if let first = resp.items.first {
                    return first
                }
            }
        }
        return nil
    }

    /// Polls a book's detail endpoint until an added format appears in its formats list.
    func waitForFormatIngested(bookId: Int, expectedFormat: String, maxAttempts: Int = 12) async -> BookDetail? {
        let target = expectedFormat.uppercased()
        for _ in 0..<maxAttempts {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if Task.isCancelled { return nil }
            if let detail = try? await fetchBookDetail(id: bookId, forceRefresh: true) {
                if detail.formats.contains(where: { $0.format.uppercased() == target }) {
                    return detail
                }
            }
        }
        return try? await fetchBookDetail(id: bookId, forceRefresh: true)
    }

    private func performMultipartUpload(
        path: String,
        files: [(fieldName: String, fileURL: URL, fileName: String, mimeType: String)],
        allowRetryAuth: Bool = true,
        onProgress: @escaping @MainActor (Double) -> Void
    ) async throws -> (Data, HTTPURLResponse) {
        let baseURL = try await currentBaseURL()
        try await ensureAuthenticated(for: baseURL)

        let boundary = "Boundary-\(UUID().uuidString)"
        let bodyFileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("folioshelf_multipart_\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: bodyFileURL) }

        FileManager.default.createFile(atPath: bodyFileURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: bodyFileURL)
        defer { try? handle.close() }

        for item in files {
            let safeName = item.fileName.replacingOccurrences(of: "\"", with: "_")
            var header = "--\(boundary)\r\n"
            header += "Content-Disposition: form-data; name=\"\(item.fieldName)\"; filename=\"\(safeName)\"\r\n"
            header += "Content-Type: \(item.mimeType)\r\n\r\n"
            if let headerData = header.data(using: .utf8) {
                handle.write(headerData)
            }
            // Stream file in chunks so large PDFs/EPUBs never spike memory
            let readHandle = try FileHandle(forReadingFrom: item.fileURL)
            defer { try? readHandle.close() }
            while true {
                let chunk = readHandle.readData(ofLength: 256 * 1024)
                if chunk.isEmpty { break }
                handle.write(chunk)
            }
            if let crlf = "\r\n".data(using: .utf8) {
                handle.write(crlf)
            }
        }
        if let closing = "--\(boundary)--\r\n".data(using: .utf8) {
            handle.write(closing)
        }
        try? handle.synchronize()

        let url = try buildURL(baseURL: baseURL, path: path)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("1", forHTTPHeaderField: "X-CWNG-Client")
        if let csrf = await fetchCSRFToken(baseURL: baseURL) {
            req.setValue(csrf, forHTTPHeaderField: "X-CSRFToken")
        }

        let delegate = UploadProgressDelegate(onProgress: onProgress)
        let cfg = URLSessionConfiguration.default
        cfg.httpCookieStorage = cookieStorage
        cfg.httpShouldSetCookies = true
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 600
        let uploadSession = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { uploadSession.finishTasksAndInvalidate() }

        let (data, response) = try await delegate.start(request: req, bodyFileURL: bodyFileURL, session: uploadSession)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.networkError("无效的上传响应")
        }
        if http.statusCode == 401 && allowRetryAuth {
            setAuthenticatedOrigin(nil)
            let creds = credentialsProvider()
            if !creds.username.isEmpty {
                _ = try await login(username: creds.username, password: creds.password, baseURL: baseURL)
                return try await performMultipartUpload(path: path, files: files, allowRetryAuth: false, onProgress: onProgress)
            }
            throw APIError.unauthorized(parseErrorMessage(from: data) ?? "登录已失效")
        }
        guard (200...299).contains(http.statusCode) else {
            throw APIError.httpStatus(http.statusCode, parseErrorMessage(from: data) ?? "上传失败 (\(http.statusCode))")
        }
        return (data, http)
    }

    private static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "epub", "kepub": return "application/epub+zip"
        case "pdf": return "application/pdf"
        case "txt": return "text/plain"
        case "mobi", "azw", "azw3": return "application/x-mobipocket-ebook"
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "webp": return "image/webp"
        default: return "application/octet-stream"
        }
    }

    // MARK: - Remote File Signature Check (Detects PC-Side Book Content Edits)

    /// Queries the real on-disk book file via `HEAD /show/<bookId>/<format>` (unlike `/download/...` which
    /// regenerates temp files on each hit, `/show/...` exposes the real filesystem ETag & Last-Modified!).
    func fetchRemoteFileSignature(
        contentPath: String?,
        bookLastModified: String?,
        formatSizeBytes: Int64?
    ) async -> String? {
        if let contentPath, !contentPath.isEmpty {
            do {
                let baseURL = try await currentBaseURL()
                try await ensureAuthenticated(for: baseURL)
                let url = try buildURL(baseURL: baseURL, path: contentPath)
                var req = URLRequest(url: url)
                req.httpMethod = "HEAD"
                req.timeoutInterval = 12
                req.setValue("1", forHTTPHeaderField: "X-CWNG-Client")

                let (_, resp) = try await session.data(for: req)
                if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                    let etag = http.value(forHTTPHeaderField: "ETag") ?? ""
                    let lastMod = http.value(forHTTPHeaderField: "Last-Modified") ?? ""
                    let contentLen = http.value(forHTTPHeaderField: "Content-Length") ?? ""
                    if !etag.isEmpty || !lastMod.isEmpty {
                        return "show|etag=\(etag)|lm=\(lastMod)|len=\(contentLen)"
                    }
                }
            } catch {
                // Fall back to BookDetail metadata signature below
            }
        }

        let lm = bookLastModified ?? ""
        let sz = formatSizeBytes.map(String.init) ?? ""
        guard !lm.isEmpty || !sz.isEmpty else { return nil }
        return "meta|lm=\(lm)|sz=\(sz)"
    }

    // MARK: - Book File Download with Live Progress

    func downloadBook(
        downloadPath: String,
        fallbackFileName: String,
        onProgress: @escaping @MainActor (Double) -> Void
    ) async throws -> (tempURL: URL, suggestedFileName: String) {
        let baseURL = try await currentBaseURL()
        try await ensureAuthenticated(for: baseURL)

        let url = try buildURL(baseURL: baseURL, path: downloadPath)
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("1", forHTTPHeaderField: "X-CWNG-Client")

        let delegate = DownloadProgressDelegate(onProgress: onProgress)
        let cfg = URLSessionConfiguration.default
        cfg.httpCookieStorage = cookieStorage
        cfg.httpShouldSetCookies = true
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 600
        let dlSession = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { dlSession.finishTasksAndInvalidate() }

        let (tempURL, response) = try await delegate.start(request: req, session: dlSession)
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 401 {
                try? FileManager.default.removeItem(at: tempURL)
                setAuthenticatedOrigin(nil)
                let creds = credentialsProvider()
                if !creds.username.isEmpty {
                    _ = try await login(username: creds.username, password: creds.password, baseURL: baseURL)
                    return try await downloadBook(downloadPath: downloadPath, fallbackFileName: fallbackFileName, onProgress: onProgress)
                }
                throw APIError.unauthorized("下载需要重新登录")
            }
            guard (200...299).contains(http.statusCode) else {
                try? FileManager.default.removeItem(at: tempURL)
                throw APIError.httpStatus(http.statusCode, "下载失败 (\(http.statusCode))")
            }
            let fileName = Self.extractFileName(from: http) ?? fallbackFileName
            return (tempURL, fileName)
        }
        return (tempURL, fallbackFileName)
    }

    private static func extractFileName(from response: HTTPURLResponse) -> String? {
        if let disposition = response.value(forHTTPHeaderField: "Content-Disposition") {
            // Prefer RFC 5987 filename*=UTF-8''...
            if let range = disposition.range(of: "filename*=UTF-8''", options: .caseInsensitive) {
                let tail = String(disposition[range.upperBound...])
                let raw = tail.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? tail
                if let decoded = raw.removingPercentEncoding, !decoded.isEmpty {
                    return decoded
                }
            }
            if let range = disposition.range(of: "filename=", options: .caseInsensitive) {
                let tail = String(disposition[range.upperBound...])
                let raw = tail.components(separatedBy: ";").first?
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \"'")) ?? ""
                if let decoded = raw.removingPercentEncoding, !decoded.isEmpty {
                    return decoded
                }
                if !raw.isEmpty { return raw }
            }
        }
        if let suggested = response.suggestedFilename, !suggested.isEmpty, suggested != "Unknown" {
            return suggested
        }
        return nil
    }
}
