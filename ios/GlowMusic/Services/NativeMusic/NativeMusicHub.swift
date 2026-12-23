import Foundation

/// 手机端原生音乐聚合中心：
/// 统筹网易云 + QQ 音乐 + Apple Music (iTunes) 的全平台搜索、详情、跨平台无损音频流智能兜底，以及 Apple Music 联动高清封面补图。
actor NativeMusicHub {
    static let shared = NativeMusicHub()

    struct ResolvedDirectPlayback {
        var url: URL
        var ext: String
        var mimeType: String?
        var qualityLabel: String
        var bitrateKbps: Int
        var isTrial: Bool
        var headers: [String: String]
        var fallbackUsed: Bool
        var fallbackReason: String?
        var backupUrls: [URL] = []
    }

    private let session: URLSession

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 16
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
    }

    static func mimeType(for ext: String) -> String? {
        switch ext.lowercased() {
        case "flac": return "audio/flac"
        case "mp3": return "audio/mpeg"
        case "m4a", "mp4", "aac": return "audio/mp4"
        case "ogg": return "audio/ogg"
        case "wav": return "audio/wav"
        default: return nil
        }
    }

    // MARK: - Apple Music (iTunes) Search & High-Res Artwork Lookup

    func searchItunes(query: String, storefront: StorefrontCode) async -> CatalogSearchBucket {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return CatalogSearchBucket(songs: [], playlists: [], albums: [], artists: []) }
        var comp = URLComponents(string: "https://itunes.apple.com/search")!
        comp.queryItems = [
            URLQueryItem(name: "term", value: q),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "20"),
            URLQueryItem(name: "country", value: storefront.rawValue.lowercased()),
        ]
        guard let url = comp.url,
              let (data, resp) = try? await session.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = root["results"] as? [[String: Any]] else {
            return CatalogSearchBucket(songs: [], playlists: [], albums: [], artists: [])
        }

        let songs: [TrackItem] = results.compactMap { item -> TrackItem? in
            guard let tid = item["trackId"], let title = item["trackName"] as? String, !title.isEmpty else {
                return nil
            }
            let artRaw = (item["artworkUrl100"] as? String) ?? (item["artworkUrl60"] as? String) ?? ""
            let art = artRaw.replacingOccurrences(of: "100x100bb", with: "600x600bb")
                .replacingOccurrences(of: "60x60bb", with: "600x600bb")
            let ms = (item["trackTimeMillis"] as? Double) ?? Double((item["trackTimeMillis"] as? Int) ?? 0)
            return TrackItem(
                id: "itunes:\(tid)",
                rawId: "\(tid)",
                backend: "itunes",
                title: title,
                artist: (item["artistName"] as? String) ?? "未知艺人",
                album: (item["collectionName"] as? String) ?? "",
                durationSec: round(ms / 1000.0),
                artworkUrl: art,
                previewUrl: item["previewUrl"] as? String,
                appleMusicUrl: item["trackViewUrl"] as? String,
                trackViewUrl: item["trackViewUrl"] as? String,
                traits: ["apple-music"]
            )
        }
        return CatalogSearchBucket(songs: songs, playlists: [], albums: [], artists: [])
    }

    /// 精准检索 Apple Music (iTunes) 曲目条目，返回匹配度最高的 TrackItem（含 storeID 与 600×600 高清封面）
    func lookupItunesTrack(
        title: String,
        artist: String,
        album: String = "",
        durationSec: Double = 0,
        storefront: StorefrontCode
    ) async -> TrackItem? {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let q = "\(cleanTitle) \(cleanArtist)".trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }

        // 优先查询用户当前区服，若未命中再补充常用华语/美区兜底
        var storefronts: [StorefrontCode] = [storefront]
        for fallback in [StorefrontCode.us, .cn, .hk, .tw] where !storefronts.contains(fallback) {
            storefronts.append(fallback)
        }

        let songQuery = LyricSongQuery(title: cleanTitle, artist: cleanArtist, album: album, duration: durationSec)
        for sf in storefronts.prefix(3) {
            let bucket = await searchItunes(query: q, storefront: sf)
            let songs = bucket.songs ?? []
            guard !songs.isEmpty else { continue }

            var byId: [String: TrackItem] = [:]
            let cands = songs.enumerated().map { idx, s -> LyricSearchCandidate in
                byId[s.rawId] = s
                return LyricSearchCandidate(
                    id: s.rawId,
                    title: s.title,
                    artist: s.artist,
                    album: s.album,
                    duration: s.durationSec,
                    searchIndex: idx
                )
            }
            if let best = NativeLyricsMatcher.rankTcrrryCandidates(song: songQuery, candidates: cands, allowRankFallback: true).first,
               let hit = byId[best.id] {
                return hit
            }
            let targetTitle = NativeLyricsMatcher.normalize(cleanTitle)
            if let exact = songs.first(where: {
                NativeLyricsMatcher.normalize($0.title) == targetTitle
                    || NativeLyricsMatcher.textSimilarity(cleanTitle, $0.title) >= 0.72
            }) {
                return exact
            }
        }
        return nil
    }

    /// 给真机 Apple Music 联动曲目与资料库收藏补全高清专辑封面 URL
    func lookupItunesArtworkUrl(title: String, artist: String, storefront: StorefrontCode) async -> String? {
        if let hit = await lookupItunesTrack(title: title, artist: artist, storefront: storefront),
           !hit.artworkUrl.isEmpty {
            return hit.artworkUrl
        }
        // iTunes 偶发查不到时，再用网易云/QQ 搜索封面兜底
        let q = "\(title) \(artist)".trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }
        let ne = await NativeNeteaseService.shared.searchCatalog(query: q)
        if let art = ne.songs?.first(where: { !$0.artworkUrl.isEmpty })?.artworkUrl {
            return art
        }
        let qq = await NativeQqService.shared.searchCatalog(query: q)
        if let art = qq.songs?.first(where: { !$0.artworkUrl.isEmpty })?.artworkUrl {
            return art
        }
        return nil
    }

    // MARK: - Unified Multi-Platform Catalog Search

    func searchCatalog(backend: SearchSourceFilter, query: String, storefront: StorefrontCode) async -> CatalogSearchResult {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return CatalogSearchResult() }

        switch backend {
        case .netease:
            let ne = await NativeNeteaseService.shared.searchCatalog(query: q)
            return CatalogSearchResult(
                backend: "netease",
                songs: ne.songs ?? [], playlists: ne.playlists ?? [],
                albums: ne.albums ?? [], artists: ne.artists ?? [],
                byPlatform: CatalogSearchPlatformBuckets(netease: ne, qq: nil, kugou: nil, itunes: nil)
            )
        case .qq:
            let qq = await NativeQqService.shared.searchCatalog(query: q)
            return CatalogSearchResult(
                backend: "qq",
                songs: qq.songs ?? [], playlists: qq.playlists ?? [],
                albums: qq.albums ?? [], artists: qq.artists ?? [],
                byPlatform: CatalogSearchPlatformBuckets(netease: nil, qq: qq, kugou: nil, itunes: nil)
            )
        case .kugou:
            let kg = await NativeKugouService.shared.searchCatalog(query: q)
            return CatalogSearchResult(
                backend: "kugou",
                songs: kg.songs ?? [], playlists: kg.playlists ?? [], albums: [], artists: [],
                byPlatform: CatalogSearchPlatformBuckets(netease: nil, qq: nil, kugou: kg, itunes: nil)
            )
        case .itunes:
            let it = await searchItunes(query: q, storefront: storefront)
            return CatalogSearchResult(
                backend: "itunes",
                songs: it.songs ?? [], playlists: [], albums: [], artists: [],
                byPlatform: CatalogSearchPlatformBuckets(netease: nil, qq: nil, kugou: nil, itunes: it)
            )
        case .all:
            async let neTask = NativeNeteaseService.shared.searchCatalog(query: q)
            async let qqTask = NativeQqService.shared.searchCatalog(query: q)
            async let kgTask = NativeKugouService.shared.searchCatalog(query: q)
            async let itTask = searchItunes(query: q, storefront: storefront)
            let ne = await neTask
            let qq = await qqTask
            let kg = await kgTask
            let it = await itTask

            // 交错合并四平台单曲，兼顾排序相关度与平台多样性
            let neSongs = ne.songs ?? []
            let qqSongs = qq.songs ?? []
            let kgSongs = kg.songs ?? []
            let itSongs = it.songs ?? []
            var mergedSongs: [TrackItem] = []
            let maxCount = max(max(neSongs.count, qqSongs.count), max(kgSongs.count, itSongs.count))
            for i in 0..<maxCount {
                if i < neSongs.count { mergedSongs.append(neSongs[i]) }
                if i < qqSongs.count { mergedSongs.append(qqSongs[i]) }
                if i < kgSongs.count { mergedSongs.append(kgSongs[i]) }
                if i < itSongs.count { mergedSongs.append(itSongs[i]) }
            }
            let nePlaylists = ne.playlists ?? []
            let qqPlaylists = qq.playlists ?? []
            let kgPlaylists = kg.playlists ?? []
            var mergedPlaylists: [CatalogCard] = []
            let maxPl = max(nePlaylists.count, max(qqPlaylists.count, kgPlaylists.count))
            for i in 0..<maxPl {
                if i < nePlaylists.count { mergedPlaylists.append(nePlaylists[i]) }
                if i < qqPlaylists.count { mergedPlaylists.append(qqPlaylists[i]) }
                if i < kgPlaylists.count { mergedPlaylists.append(kgPlaylists[i]) }
            }
            return CatalogSearchResult(
                backend: "all",
                songs: mergedSongs,
                playlists: mergedPlaylists,
                albums: (ne.albums ?? []) + (qq.albums ?? []),
                artists: (ne.artists ?? []) + (qq.artists ?? []),
                byPlatform: CatalogSearchPlatformBuckets(netease: ne, qq: qq, kugou: kg, itunes: it)
            )
        }
    }

    func fetchCatalogDetail(backend: String, kind: String, id: String, title: String = "") async throws -> CatalogDetail {
        if backend == "kugou" || kind.hasPrefix("kg-") {
            return try await NativeKugouService.shared.fetchDetail(kind: kind, id: id, titleHint: title)
        }
        if backend == "qq" || kind.hasPrefix("qq-") {
            return try await NativeQqService.shared.fetchDetail(kind: kind, id: id, titleHint: title)
        }
        return try await NativeNeteaseService.shared.fetchDetail(kind: kind, id: id, titleHint: title)
    }

    // MARK: - Direct Audio Stream Resolution with Cross-Platform Fallback

    func resolveTrackStream(
        track: TrackItem,
        neteaseQuality: NetEaseQuality,
        qqQuality: QQQuality,
        kugouQuality: KugouQuality = .flac,
        allowFallback: Bool = true
    ) async -> ResolvedDirectPlayback? {
        // 1. 优先尝试原平台直连
        if track.backend == "netease" {
            if let direct = await NativeNeteaseService.shared.resolveStream(rawSongId: track.rawId, quality: neteaseQuality),
               !direct.isTrial {
                return wrap(direct, fallbackUsed: false, reason: nil)
            }
            if allowFallback, let cross = await resolveCrossPlatformMatch(track: track, target: "qq", neQuality: neteaseQuality, qqQuality: qqQuality, kgQuality: kugouQuality) {
                return wrap(cross, fallbackUsed: true, reason: "网易云受限，已手机直连切换 QQ 音乐音源")
            }
            if allowFallback, let cross = await resolveCrossPlatformMatch(track: track, target: "kugou", neQuality: neteaseQuality, qqQuality: qqQuality, kgQuality: kugouQuality),
               !cross.isTrial {
                return wrap(cross, fallbackUsed: true, reason: "网易云受限，已手机直连切换酷狗概念版音源")
            }
            // 若跨平台未命中，仍保留网易云试听流
            if let trial = await NativeNeteaseService.shared.resolveStream(rawSongId: track.rawId, quality: neteaseQuality) {
                return wrap(trial, fallbackUsed: false, reason: nil)
            }
            return nil
        }

        if track.backend == "qq" {
            if let direct = await NativeQqService.shared.resolveStream(rawSongMid: track.rawId, mediaMidOpt: track.mediaMid, quality: qqQuality) {
                return wrap(direct, fallbackUsed: false, reason: nil)
            }
            if allowFallback, let cross = await resolveCrossPlatformMatch(track: track, target: "kugou", neQuality: neteaseQuality, qqQuality: qqQuality, kgQuality: kugouQuality),
               !cross.isTrial {
                return wrap(cross, fallbackUsed: true, reason: "QQ 音乐受限，已手机直连切换酷狗概念版音源")
            }
            if allowFallback, let cross = await resolveCrossPlatformMatch(track: track, target: "netease", neQuality: neteaseQuality, qqQuality: qqQuality, kgQuality: kugouQuality) {
                return wrap(cross, fallbackUsed: true, reason: "QQ 音乐受限，已手机直连切换网易云音源")
            }
            return nil
        }

        if track.backend == "kugou" {
            if let direct = await NativeKugouService.shared.resolveStream(track: track, quality: kugouQuality),
               !direct.isTrial {
                return wrap(direct, fallbackUsed: false, reason: nil)
            }
            if allowFallback, let cross = await resolveCrossPlatformMatch(track: track, target: "qq", neQuality: neteaseQuality, qqQuality: qqQuality, kgQuality: kugouQuality) {
                return wrap(cross, fallbackUsed: true, reason: "酷狗概念版受限，已切换 QQ 音乐音源")
            }
            if allowFallback, let cross = await resolveCrossPlatformMatch(track: track, target: "netease", neQuality: neteaseQuality, qqQuality: qqQuality, kgQuality: kugouQuality) {
                return wrap(cross, fallbackUsed: true, reason: "酷狗概念版受限，已切换网易云音源")
            }
            if let trial = await NativeKugouService.shared.resolveStream(track: track, quality: kugouQuality) {
                return wrap(trial, fallbackUsed: false, reason: nil)
            }
            return nil
        }

        // 2. iTunes / Apple Music 曲目：尝试自动匹配网易云 / QQ / 酷狗概念版完整可播音源
        if allowFallback {
            if let neHit = await resolveCrossPlatformMatch(track: track, target: "netease", neQuality: neteaseQuality, qqQuality: qqQuality, kgQuality: kugouQuality),
               !neHit.isTrial {
                return wrap(neHit, fallbackUsed: true, reason: "已自动匹配网易云完整音源播放")
            }
            if let qqHit = await resolveCrossPlatformMatch(track: track, target: "qq", neQuality: neteaseQuality, qqQuality: qqQuality, kgQuality: kugouQuality) {
                return wrap(qqHit, fallbackUsed: true, reason: "已自动匹配 QQ 音乐完整音源播放")
            }
            if let kgHit = await resolveCrossPlatformMatch(track: track, target: "kugou", neQuality: neteaseQuality, qqQuality: qqQuality, kgQuality: kugouQuality),
               !kgHit.isTrial {
                return wrap(kgHit, fallbackUsed: true, reason: "已自动匹配酷狗概念版完整音源播放")
            }
        }
        return nil
    }

    private func resolveCrossPlatformMatch(
        track: TrackItem,
        target: String,
        neQuality: NetEaseQuality,
        qqQuality: QQQuality,
        kgQuality: KugouQuality
    ) async -> NativeNeteaseService.DirectStream? {
        let q = "\(track.title) \(track.artist)".trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }
        let songQuery = LyricSongQuery(title: track.title, artist: track.artist, album: track.album, duration: track.durationSec)

        if target == "netease" {
            let bucket = await NativeNeteaseService.shared.searchCatalog(query: q)
            let cands = (bucket.songs ?? []).enumerated().map { idx, s in
                LyricSearchCandidate(id: s.rawId, title: s.title, artist: s.artist, album: s.album, duration: s.durationSec, searchIndex: idx)
            }
            let ranked = NativeLyricsMatcher.rankTcrrryCandidates(song: songQuery, candidates: cands, allowRankFallback: true)
            for cand in ranked.prefix(3) {
                if let stream = await NativeNeteaseService.shared.resolveStream(rawSongId: cand.id, quality: neQuality),
                   !stream.isTrial {
                    return stream
                }
            }
        } else if target == "qq" {
            let bucket = await NativeQqService.shared.searchCatalog(query: q)
            let songs = bucket.songs ?? []
            var byId: [String: TrackItem] = [:]
            for s in songs { byId[s.rawId] = s }
            let cands = songs.enumerated().map { idx, s in
                LyricSearchCandidate(id: s.rawId, title: s.title, artist: s.artist, album: s.album, duration: s.durationSec, searchIndex: idx, qqSongId: s.qqSongId)
            }
            let ranked = NativeLyricsMatcher.rankTcrrryCandidates(song: songQuery, candidates: cands, allowRankFallback: true)
            for cand in ranked.prefix(3) {
                let mediaMid = byId[cand.id]?.mediaMid
                if let stream = await NativeQqService.shared.resolveStream(rawSongMid: cand.id, mediaMidOpt: mediaMid, quality: qqQuality) {
                    return stream
                }
            }
        } else if target == "kugou" {
            let bucket = await NativeKugouService.shared.searchCatalog(query: q)
            let songs = bucket.songs ?? []
            var byId: [String: TrackItem] = [:]
            for s in songs { byId[s.rawId] = s }
            let cands = songs.enumerated().map { idx, s in
                LyricSearchCandidate(id: s.rawId, title: s.title, artist: s.artist, album: s.album, duration: s.durationSec, searchIndex: idx)
            }
            let ranked = NativeLyricsMatcher.rankTcrrryCandidates(song: songQuery, candidates: cands, allowRankFallback: true)
            for cand in ranked.prefix(3) {
                if let hit = byId[cand.id],
                   let stream = await NativeKugouService.shared.resolveStream(track: hit, quality: kgQuality),
                   !stream.isTrial {
                    return stream
                }
            }
        }
        return nil
    }

    private func wrap(_ s: NativeNeteaseService.DirectStream, fallbackUsed: Bool, reason: String?) -> ResolvedDirectPlayback {
        ResolvedDirectPlayback(
            url: s.url,
            ext: s.ext,
            mimeType: Self.mimeType(for: s.ext),
            qualityLabel: s.qualityLabel,
            bitrateKbps: s.bitrateKbps,
            isTrial: s.isTrial,
            headers: s.headers,
            fallbackUsed: fallbackUsed,
            fallbackReason: reason,
            backupUrls: s.backupUrls
        )
    }
}
