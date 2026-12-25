import Foundation
import Network

@MainActor
final class NetworkRouteManager: ObservableObject {
    @Published private(set) var activeRoute: ActiveRoute = .unconfigured
    @Published private(set) var isOnWiFi: Bool = false
    @Published private(set) var isOnCellular: Bool = false
    @Published private(set) var lastLatencyMs: Int?
    @Published private(set) var isProbing: Bool = false
    @Published private(set) var lastDiagnosticMessage: String?

    private var monitor: NWPathMonitor?
    private let monitorQueue = DispatchQueue(label: "com.nauuuu.folioshelf.nwmonitor")
    private var currentConfig: ServerConfig = .load()
    private var lastPathFingerprint: String = ""
    private var activeProbeId: UUID?
    private var probeTask: Task<ActiveRoute, Never>?

    var onRouteChanged: ((ActiveRoute) -> Void)?

    private lazy var probeSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpShouldSetCookies = false
        return URLSession(configuration: cfg)
    }()

    init() {
        startMonitoring()
    }

    deinit {
        monitor?.cancel()
    }

    func updateConfig(_ config: ServerConfig) {
        currentConfig = config
        if !config.hasAnyServerURL {
            activeRoute = .unconfigured
            lastLatencyMs = nil
            lastDiagnosticMessage = nil
        }
    }

    private func startMonitoring() {
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            let wifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            let cellular = path.usesInterfaceType(.cellular)
            let satisfied = path.status == .satisfied
            let fingerprint = "\(satisfied)-\(wifi)-\(cellular)"
            Task { @MainActor [weak self] in
                guard let self else { return }
                let hadPreviousFingerprint = !self.lastPathFingerprint.isEmpty
                self.isOnWiFi = wifi
                self.isOnCellular = cellular
                guard fingerprint != self.lastPathFingerprint else { return }
                self.lastPathFingerprint = fingerprint
                // Only auto-reprobe on actual network transitions (not the initial startup callback
                // which would otherwise race with bootstrap's probe).
                if hadPreviousFingerprint && self.currentConfig.hasAnyServerURL && !self.isProbing {
                    _ = await self.resolveRoute(force: true)
                }
            }
        }
        m.start(queue: monitorQueue)
        monitor = m
    }

    /// Resolves the best reachable server URL, prioritizing LAN whenever available.
    @discardableResult
    func resolveRoute(force: Bool = false) async -> ActiveRoute {
        guard currentConfig.hasAnyServerURL else {
            setRoute(.unconfigured, latencyMs: nil)
            return .unconfigured
        }

        if !force, activeRoute.isConnected {
            return activeRoute
        }

        // If a probe is already running and not forced, await the existing probe instead of cancelling it.
        if !force, let existing = probeTask {
            return await existing.value
        }

        probeTask?.cancel()
        let probeId = UUID()
        activeProbeId = probeId

        let task = Task<ActiveRoute, Never> { [weak self] in
            guard let self else { return .offline }
            return await self.performProbe(probeId: probeId)
        }
        probeTask = task
        let result = await task.value
        if activeProbeId == probeId {
            probeTask = nil
        }
        return result
    }

    /// Called by the API client when an active LAN call fails due to a transport error.
    func failoverToWANIfAvailable() async -> ActiveRoute {
        guard currentConfig.routePreference == .auto,
              let wanURL = currentConfig.normalizedWANURL else {
            return await resolveRoute(force: true)
        }
        let outcome = await probeHealth(url: wanURL, timeout: 9.0)
        switch outcome {
        case .success(let latency):
            lastDiagnosticMessage = nil
            setRoute(.wan(wanURL), latencyMs: latency)
            return .wan(wanURL)
        case .failure(let msg):
            lastDiagnosticMessage = "外网连接失败：\(msg)"
            setRoute(.offline, latencyMs: nil)
            return .offline
        }
    }

    private func performProbe(probeId: UUID) async -> ActiveRoute {
        isProbing = true
        defer {
            if activeProbeId == probeId {
                isProbing = false
            }
        }

        if !activeRoute.isConnected {
            activeRoute = .detecting
        }

        let lanURL = currentConfig.normalizedLANURL
        let wanURL = currentConfig.normalizedWANURL
        var errors: [String] = []

        func finish(_ route: ActiveRoute, latency: Int?, diagnostic: String?) -> ActiveRoute {
            guard !Task.isCancelled, activeProbeId == probeId else {
                return activeRoute
            }
            lastDiagnosticMessage = diagnostic
            setRoute(route, latencyMs: latency)
            return route
        }

        switch currentConfig.routePreference {
        case .lanOnly:
            guard let lan = lanURL else {
                return finish(.offline, latency: nil, diagnostic: "未配置局域网地址")
            }
            switch await probeHealth(url: lan, timeout: 3.0) {
            case .success(let ms):
                return finish(.lan(lan), latency: ms, diagnostic: nil)
            case .failure(let err):
                return finish(.offline, latency: nil, diagnostic: "局域网不可达：\(err)")
            }

        case .wanOnly:
            guard let wan = wanURL else {
                return finish(.offline, latency: nil, diagnostic: "未配置外网地址")
            }
            switch await probeHealth(url: wan, timeout: 9.0) {
            case .success(let ms):
                return finish(.wan(wan), latency: ms, diagnostic: nil)
            case .failure(let err):
                return finish(.offline, latency: nil, diagnostic: "外网不可达：\(err)")
            }

        case .auto:
            // On cellular-only networks (no Wi-Fi/Ethernet), skip LAN timeout and go straight to WAN.
            if isOnCellular && !isOnWiFi, let wan = wanURL {
                switch await probeHealth(url: wan, timeout: 9.0) {
                case .success(let ms):
                    return finish(.wan(wan), latency: ms, diagnostic: nil)
                case .failure(let err):
                    errors.append("外网：\(err)")
                }
            }

            // Prioritize LAN on Wi-Fi/Ethernet or unknown interface state.
            if let lan = lanURL {
                switch await probeHealth(url: lan, timeout: 2.0) {
                case .success(let ms):
                    return finish(.lan(lan), latency: ms, diagnostic: nil)
                case .failure(let err):
                    errors.append("局域网：\(err)")
                }
            }

            guard !Task.isCancelled else { return activeRoute }

            // Fallback to WAN
            if let wan = wanURL {
                switch await probeHealth(url: wan, timeout: 9.0) {
                case .success(let ms):
                    return finish(.wan(wan), latency: ms, diagnostic: nil)
                case .failure(let err):
                    errors.append("外网：\(err)")
                }
            }

            return finish(.offline, latency: nil, diagnostic: errors.joined(separator: "；"))
        }
    }

    private func setRoute(_ route: ActiveRoute, latencyMs: Int?) {
        let changed = activeRoute != route
        activeRoute = route
        lastLatencyMs = latencyMs
        if changed {
            onRouteChanged?(route)
        }
    }

    private enum ProbeResult {
        case success(Int)
        case failure(String)
    }

    /// Tests `/api/v1/health` with a clean timeout and returns latency or error reason.
    private func probeHealth(url baseURL: URL, timeout: TimeInterval) async -> ProbeResult {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return .failure("地址格式无效")
        }
        let basePath = components.path == "/" ? "" : components.path
        components.path = basePath + "/api/v1/health"
        guard let healthURL = components.url else {
            return .failure("地址格式无效")
        }

        var request = URLRequest(url: healthURL)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("1", forHTTPHeaderField: "X-CWNG-Client")

        let start = Date()
        do {
            let (data, response) = try await probeSession.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failure("无效的服务器响应")
            }
            if (200...399).contains(http.statusCode) {
                let elapsed = max(1, Int(Date().timeIntervalSince(start) * 1000))
                if let health = try? JSONDecoder().decode(HealthResponse.self, from: data),
                   health.status.lowercased() == "ok" {
                    return .success(elapsed)
                }
                return .success(elapsed)
            }
            return .failure("HTTP \(http.statusCode)")
        } catch is CancellationError {
            return .failure("探测已取消")
        } catch let urlError as URLError {
            if urlError.code == .cancelled {
                return .failure("探测已取消")
            }
            return .failure(urlError.localizedDescription)
        } catch {
            return .failure(error.localizedDescription)
        }
    }
}
