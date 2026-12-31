import Foundation

enum RoutePreference: String, CaseIterable, Codable, Identifiable {
    case auto = "auto"
    case lanOnly = "lan_only"
    case wanOnly = "wan_only"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "自动切换（局域网优先）"
        case .lanOnly: return "仅使用局域网"
        case .wanOnly: return "仅使用外网"
        }
    }

    var shortTitle: String {
        switch self {
        case .auto: return "自动"
        case .lanOnly: return "仅局域网"
        case .wanOnly: return "仅外网"
        }
    }
}

enum ActiveRoute: Equatable {
    case unconfigured
    case detecting
    case lan(URL)
    case wan(URL)
    case offline

    var url: URL? {
        switch self {
        case .lan(let url), .wan(let url): return url
        default: return nil
        }
    }

    var badgeText: String {
        switch self {
        case .unconfigured: return "未配置"
        case .detecting: return "检测中"
        case .lan: return "局域网"
        case .wan: return "外网只读"
        case .offline: return "离线"
        }
    }

    var systemImage: String {
        switch self {
        case .unconfigured: return "server.rack"
        case .detecting: return "antenna.radiowaves.left.and.right"
        case .lan: return "wifi"
        case .wan: return "globe"
        case .offline: return "wifi.slash"
        }
    }

    var isLAN: Bool {
        if case .lan = self { return true }
        return false
    }

    var isWAN: Bool {
        if case .wan = self { return true }
        return false
    }

    var isConnected: Bool {
        url != nil
    }
}

struct ServerConfig: Codable, Equatable {
    var lanURLString: String = ""
    var wanURLString: String = ""
    var username: String = ""
    var routePreference: RoutePreference = .auto

    static let defaultsKey = "folioshelf.server_config.v1"
    static let passwordAccount = "calibre_password"

    var normalizedLANURL: URL? {
        Self.normalizeURL(lanURLString)
    }

    var normalizedWANURL: URL? {
        Self.normalizeURL(wanURLString)
    }

    var hasAnyServerURL: Bool {
        normalizedLANURL != nil || normalizedWANURL != nil
    }

    static func normalizeURL(_ raw: String) -> URL? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.lowercased().hasPrefix("http://") && !trimmed.lowercased().hasPrefix("https://") {
            trimmed = "http://" + trimmed
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard let url = URL(string: trimmed), let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    static func load() -> ServerConfig {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(ServerConfig.self, from: data) else {
            return ServerConfig()
        }
        return decoded
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    static func loadPassword() -> String {
        KeychainHelper.load(account: passwordAccount) ?? ""
    }

    static func savePassword(_ password: String) {
        if password.isEmpty {
            KeychainHelper.delete(account: passwordAccount)
        } else {
            KeychainHelper.save(password, account: passwordAccount)
        }
    }
}
