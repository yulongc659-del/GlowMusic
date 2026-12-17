import Foundation

/// 完整对接 server/bridge.mjs (:5174) 全部 HTTP API 的强类型客户端
final class BridgeAPIClient: Sendable {
    let baseURLString: String

    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private let transport: Transport

    init(baseURLString: String, transport: Transport? = nil) {
        self.transport = transport ?? { request in try await URLSession.shared.data(for: request) }
        self.baseURLString = baseURLString.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    }

    static var defaultBaseURL: String {
        "http://127.0.0.1:5174"
    }

    func resolveAbsoluteURL(_ pathOrUrl: String) -> URL? {
        let trimmed = pathOrUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return URL(string: trimmed)
        }
        let prefix = trimmed.hasPrefix("/") ? trimmed : "/" + trimmed
        return URL(string: baseURLString + prefix)
    }

    private func makeURL(path: String, query: [URLQueryItem] = []) throws -> URL {
        guard var comp = URLComponents(string: baseURLString + path) else {
            throw URLError(.badURL)
        }
        if !query.isEmpty {
            comp.queryItems = query
        }
        guard let url = comp.url else {
            throw URLError(.badURL)
        }
        return url
    }

    private func requestJSON<T: Decodable>(
        path: String,
        method: String = "GET",
        query: [URLQueryItem] = [],
        body: [String: Any]? = nil,
        timeout: TimeInterval = 12
    ) async throws -> T {
        let url = try makeURL(path: path, query: query)
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await transport(req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    func checkHealth() async -> BridgeHealthResponse? {
        try? await requestJSON(path: "/api/health", timeout: 4)
    }

    func fetchSettings() async throws -> BridgeAppSettings {
        struct Wrapper: Codable { var settings: BridgeAppSettings? }
        let res: Wrapper = try await requestJSON(path: "/api/settings")
        return res.settings ?? .default
    }

    func updateSettings(_ patch: [String: Any]) async throws -> BridgeAppSettings {
        struct Wrapper: Codable { var settings: BridgeAppSettings? }
        let res: Wrapper = try await requestJSON(path: "/api/settings", method: "POST", body: patch)
        return res.settings ?? .default
    }

    func fetchAccountStatus(force: Bool = false) async throws -> AccountStatusResponse {
        let query = force ? [URLQueryItem(name: "force", value: "1")] : []
        return try await requestJSON(path: "/api/account/status", query: query, timeout: 10)
    }

    func startNeteaseQR() async throws -> QRStartResponse {
        try await requestJSON(path: "/api/account/netease/qr/start", method: "POST")
    }

    func pollNeteaseQR(key: String) async throws -> QRPollResponse {
        try await requestJSON(
            path: "/api/account/netease/qr/poll",
            query: [URLQueryItem(name: "key", value: key)]
        )
    }

    func saveNeteaseCookie(_ cookie: String) async throws -> AccountStatusResponse {
        try await requestJSON(path: "/api/account/netease/cookie", method: "POST", body: ["cookie": cookie])
    }

    func logoutNetease() async throws {
        struct Ack: Codable { var ok: Bool? }
        let _: Ack = try await requestJSON(path: "/api/account/netease/logout", method: "POST")
    }

    func startQqQR(mode: String) async throws -> QRStartResponse {
        try await requestJSON(path: "/api/account/qq/qr/start", method: "POST", body: ["mode": mode])
    }

    func pollQqQR(key: String) async throws -> QRPollResponse {
        try await requestJSON(
            path: "/api/account/qq/qr/poll",
            query: [URLQueryItem(name: "key", value: key)]
        )
    }

    func saveQqCookie(_ cookie: String) async throws -> AccountStatusResponse {
        try await requestJSON(path: "/api/account/qq/cookie", method: "POST", body: ["cookie": cookie])
    }

    func logoutQq() async throws {
        struct Ack: Codable { var ok: Bool? }
        let _: Ack = try await requestJSON(path: "/api/account/qq/logout", method: "POST")
    }

    func fetchCatalogHome(backend: String) async throws -> [CatalogShelf] {
        let res: CatalogHomeResponse = try await requestJSON(
            path: "/api/catalog/home",
            query: [URLQueryItem(name: "backend", value: backend)],
            timeout: 15
        )
        return res.shelves ?? []
    }

    func fetchCatalogDetail(backend: String, kind: String, id: String, title: String = "") async throws -> CatalogDetail {
        try await requestJSON(
            path: "/api/catalog/detail",
            query: [
                URLQueryItem(name: "backend", value: backend),
                URLQueryItem(name: "kind", value: kind),
                URLQueryItem(name: "id", value: id),
                URLQueryItem(name: "title", value: title),
            ],
            timeout: 15
        )
    }

    func searchCatalog(backend: SearchSourceFilter, query: String, storefront: StorefrontCode) async throws -> CatalogSearchResult {
        try await requestJSON(
            path: "/api/catalog/search",
            query: [
                URLQueryItem(name: "backend", value: backend.rawValue),
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "storefront", value: storefront.rawValue),
            ],
            timeout: 15
        )
    }

    func resolveTrackStream(track: TrackItem, allowFallback: Bool = true) async throws -> ResolvedStreamInfo {
        var items: [URLQueryItem] = [
            URLQueryItem(name: "backend", value: track.backend),
            URLQueryItem(name: "id", value: track.rawId),
            URLQueryItem(name: "title", value: track.title),
            URLQueryItem(name: "artist", value: track.artist),
            URLQueryItem(name: "album", value: track.album),
        ]
        if let mediaMid = track.mediaMid, !mediaMid.isEmpty {
            items.append(URLQueryItem(name: "mediaMid", value: mediaMid))
        }
        if track.durationSec > 0 {
            items.append(URLQueryItem(name: "duration", value: String(Int(round(track.durationSec)))))
        }
        if !allowFallback {
            items.append(URLQueryItem(name: "fallback", value: "0"))
        }
        return try await requestJSON(path: "/api/stream/resolve", query: items, timeout: 15)
    }

    func fetchAutoLyrics(
        track: TrackItem,
        sourcePref: LyricSourcePref,
        storefront: StorefrontCode,
        autoBackfillTranslation: Bool,
        force: Bool = false
    ) async throws -> AutoLyricsResponse {
        var items: [URLQueryItem] = [
            URLQueryItem(name: "title", value: track.title),
            URLQueryItem(name: "artist", value: track.artist),
            URLQueryItem(name: "album", value: track.album),
            URLQueryItem(name: "duration", value: String(Int(round(track.durationSec)))),
            URLQueryItem(name: "source", value: sourcePref.rawValue),
            URLQueryItem(name: "storefront", value: storefront.rawValue),
            URLQueryItem(name: "backfill", value: autoBackfillTranslation ? "1" : "0"),
            URLQueryItem(name: "force", value: force ? "1" : "0"),
        ]
        if track.backend == "netease" {
            let tid = track.rawId.hasPrefix("ne:") ? track.rawId : "ne:\(track.rawId)"
            items.append(URLQueryItem(name: "trackId", value: tid))
        } else if track.backend == "qq" {
            let tid = track.rawId.hasPrefix("qq:") ? track.rawId : "qq:\(track.rawId)"
            items.append(URLQueryItem(name: "trackId", value: tid))
        }
        if let qqSongId = track.qqSongId, !qqSongId.isEmpty {
            items.append(URLQueryItem(name: "qqSongId", value: qqSongId))
        }
        return try await requestJSON(path: "/api/lyrics", query: items, timeout: 20)
    }
}
