import Foundation
import Network

@MainActor
final class NetworkRouteManager: ObservableObject {
    @Published private(set) var activeRoute: ActiveRoute = .unconfigured
    @Published private(set) var isOnWiFi: Bool = false
    @Published private(set) var isOnCellular: Bool = false
    @Published private(set) var lastLatencyMs: Int?
    @Published private(set) var isProbing: Bool = false

    private var monitor: NWPathMonitor?
    private let monitorQueue = DispatchQueue(label: "com.nauuuu.folioshelf.nwmonitor")
    private var currentConfig: ServerConfig = .load()
    private var lastPathFingerprint: String = ""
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
                self.isOnWiFi = wifi
                self.isOnCellular = cellular
                guard fingerprint != self.lastPathFingerprint else { return }
                self.lastPathFingerprint = fingerprint
                if self.currentConfig.hasAnyServerURL {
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

        probeTask?.cancel()
        let task = Task<ActiveRoute, Never> { [weak self] in
            guard let self else { return .offline }
            return await self.performProbe()
        }
        probeTask = task
        return await task.value
    }

    /// Called by the API client when an active LAN call fails due to a transport error.
    func failoverToWANIfAvailable() async -> ActiveRoute {
        guard currentConfig.routePreference == .auto,
              let wanURL = currentConfig.normalizedWANURL else {
            return await resolveRoute(force: true)
        }
        if let latency = await probeHealth(url: wanURL, timeout: 4.5) {
            setRoute(.wan(wanURL), latencyMs: latency)
            return .wan(wanURL)
        }
        setRoute(.offline, latencyMs: nil)
        return .offline
    }

    private func performProbe() async -> ActiveRoute {
        isProbing = true
        defer { isProbing = false }

        if !activeRoute.isConnected {
            activeRoute = .detecting
        }

        let lanURL = currentConfig.normalizedLANURL
        let wanURL = currentConfig.normalizedWANURL

        switch currentConfig.routePreference {
        case .lanOnly:
            guard let lan = lanURL else {
                setRoute(.offline, latencyMs: nil)
                return .offline
            }
            if let ms = await probeHealth(url: lan, timeout: 2.5) {
                setRoute(.lan(lan), latencyMs: ms)
                return .lan(lan)
            }
            setRoute(.offline, latencyMs: nil)
            return .offline

        case .wanOnly:
            guard let wan = wanURL else {
                setRoute(.offline, latencyMs: nil)
                return .offline
            }
            if let ms = await probeHealth(url: wan, timeout: 5.0) {
                setRoute(.wan(wan), latencyMs: ms)
                return .wan(wan)
            }
            setRoute(.offline, latencyMs: nil)
            return .offline

        case .auto:
            // On cellular-only networks (no Wi-Fi/Ethernet), skip LAN timeout and go straight to WAN.
            if isOnCellular && !isOnWiFi, let wan = wanURL {
                if let ms = await probeHealth(url: wan, timeout: 5.0) {
                    setRoute(.wan(wan), latencyMs: ms)
                    return .wan(wan)
                }
            }

            // Always prioritize LAN when Wi-Fi/Ethernet is active or interface state is uncertain.
            if let lan = lanURL {
                if let ms = await probeHealth(url: lan, timeout: 1.8) {
                    setRoute(.lan(lan), latencyMs: ms)
                    return .lan(lan)
                }
            }

            // Fallback to WAN
            if let wan = wanURL {
                if let ms = await probeHealth(url: wan, timeout: 5.0) {
                    setRoute(.wan(wan), latencyMs: ms)
                    return .wan(wan)
                }
            }

            setRoute(.offline, latencyMs: nil)
            return .offline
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

    /// Tests `/api/v1/health` (and falls back to `/api/v1/auth/config` if needed) with a strict timeout.
    func probeHealth(url baseURL: URL, timeout: TimeInterval) async -> Int? {
        guard let healthURL = URL(string: "/api/v1/health", relativeTo: baseURL)?.absoluteURL else {
            return nil
        }
        var request = URLRequest(url: healthURL)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let start = Date()
        do {
            let (data, response) = try await probeSession.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            if let health = try? JSONDecoder().decode(HealthResponse.self, from: data),
               health.status.lowercased() == "ok" {
                return max(1, Int(Date().timeIntervalSince(start) * 1000))
            }
            return max(1, Int(Date().timeIntervalSince(start) * 1000))
        } catch {
            return nil
        }
    }
}
