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
    private let netease: NativeNeteaseService
    private let qq: NativeQqService
    private let kugou: NativeKugouService
    private let apple: AppleCatalogService

    private var inflightArtworkLookups: [String: Task<String?, Never>] = [:]
    private var failedArtworkLookupAt: [String: Date] = [:]
    private static let artworkLookupFailureCooldownSec: TimeInterval = 600

    private struct CachedResolvedStream {
        var playback: ResolvedDirectPlayback
        var storedAt: Date
    }
    private struct InFlightStreamResolution {
        let epoch: UInt64
        let task: Task<ResolvedDirectPlayback?, Never>
    }
    typealias StreamResolverOverride = @Sendable (
        TrackItem,
        NetEaseQuality,
        QQQuality,
        KugouQuality,
        Bool,
        Bool
    ) async -> ResolvedDirectPlayback?

    private let streamResolverOverride: StreamResolverOverride?
    private var streamCache: [String: CachedResolvedStream] = [:]
    private var streamCacheOrder: [String] = []
    private var streamCacheEpoch: UInt64 = 0
    private var inflightStreamResolutions: [String: InFlightStreamResolution] = [:]
    private static let streamCacheTTLSec: TimeInterval = 180
    private static let streamCacheMaxEntries = 16

    func clearStreamCache() {
        streamCacheEpoch &+= 1
        streamCache.removeAll()
        streamCacheOrder.removeAll()
        inflightStreamResolutions.removeAll()
    }

    func invalidateStreamCache(for trackCanonicalKey: String) {
        let prefix = "\(trackCanonicalKey)|"
        streamCache = streamCache.filter { !$0.key.hasPrefix(prefix) }
        streamCacheOrder.removeAll { $0.hasPrefix(prefix) }
        inflightStreamResolutions = inflightStreamResolutions.filter { !$0.key.hasPrefix(prefix) }
    }

    private func streamCacheKey(
        track: TrackItem,
        ne: NetEaseQuality,
        qq: QQQuality,
        kg: KugouQuality,
        allowFallback: Bool,
        skipOriginal: Bool
    ) -> String {
        "\(track.canonicalKey)|\(ne.rawValue)|\(qq.rawValue)|\(kg.rawValue)|fb:\(allowFallback ? 1 : 0)|so:\(skipOriginal ? 1 : 0)"
    }

    private func readCachedStream(for key: String) -> ResolvedDirectPlayback? {
        guard let entry = streamCache[key] else { return nil }
        if Date().timeIntervalSince(entry.storedAt) > Self.streamCacheTTLSec {
            streamCache.removeValue(forKey: key)
            streamCacheOrder.removeAll { $0 == key }
            return nil
        }
        return entry.playback
    }

    private func writeCachedStream(_ playback: ResolvedDirectPlayback, for key: String, epoch: UInt64) {
        guard streamCacheEpoch == epoch, !playback.isTrial else { return }
        streamCache[key] = CachedResolvedStream(playback: playback, storedAt: Date())
        streamCacheOrder.removeAll { $0 == key }
        streamCacheOrder.append(key)
        while streamCacheOrder.count > Self.streamCacheMaxEntries {
            let victim = streamCacheOrder.removeFirst()
            streamCache.removeValue(forKey: victim)
        }
    }

    private func clearInFlightStreamResolution(for key: String, epoch: UInt64) {
        if inflightStreamResolutions[key]?.epoch == epoch {
            inflightStreamResolutions.removeValue(forKey: key)
        }
    }

    init(
        netease: NativeNeteaseService = .shared,
        qq: NativeQqService = .shared,
        kugou: NativeKugouService = .shared,
        apple: AppleCatalogService = .shared,
        streamResolverOverride: StreamResolverOverride? = nil
    ) {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 16
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
        self.netease = netease
        self.qq = qq
        self.kugou = kugou
        self.apple = apple
        self.streamResolverOverride = streamResolverOverride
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

    func searchItunes(
        query: String,
        storefront: StorefrontCode,
        scope: SearchEntityScope = .all
    ) async -> CatalogSearchBucket {
        await apple.searchCatalog(query: query, storefront: storefront, scope: scope)
    }

    /// 精准检索 Apple Music (iTunes) 曲目条目，返回匹配度最高的 TrackItem（含 storeID 与 600×600 高清封面）
    /// 仅发起 song 单实体请求（每区 3→1 次），并在跨区前检查取消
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
            if Task.isCancelled { return nil }
            let songs = await apple.searchSongsOnly(query: q, storefront: sf)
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

    /// 给真机 Apple Music 联动曲目与资料库收藏补全高清专辑封面 URL（同曲并发去重 + 失败冷却 + 仅查单曲）
    func lookupItunesArtworkUrl(title: String, artist: String, storefront: StorefrontCode) async -> String? {
        let normTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let normArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let q = "\(normTitle) \(normArtist)".trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }

        let lookupKey = "\(storefront.rawValue)|\(normTitle.lowercased())|\(normArtist.lowercased())"
        if let failedAt = failedArtworkLookupAt[lookupKey],
           Date().timeIntervalSince(failedAt) < Self.artworkLookupFailureCooldownSec {
            return nil
        }
        if let existing = inflightArtworkLookups[lookupKey] {
            return await existing.value
        }

        let task = Task<String?, Never> {
            if let hit = await self.lookupItunesTrack(title: normTitle, artist: normArtist, storefront: storefront),
               !hit.artworkUrl.isEmpty {
                return hit.artworkUrl
            }
            if Task.isCancelled { return nil }
            // iTunes 偶发查不到时，再用网易云/QQ 单曲搜索兜底（每平台 1 请求）
            let ne = await self.netease.searchCatalog(query: q, scope: .songsOnly)
            if let art = ne.songs?.first(where: { !$0.artworkUrl.isEmpty })?.artworkUrl {
                return art
            }
            if Task.isCancelled { return nil }
            let qqBucket = await self.qq.searchCatalog(query: q, scope: .songsOnly)
            if let art = qqBucket.songs?.first(where: { !$0.artworkUrl.isEmpty })?.artworkUrl {
                return art
            }
            return nil
        }
        inflightArtworkLookups[lookupKey] = task
        let result = await task.value
        if inflightArtworkLookups[lookupKey] == task {
            inflightArtworkLookups.removeValue(forKey: lookupKey)
        }
        if result == nil && !Task.isCancelled {
            failedArtworkLookupAt[lookupKey] = Date()
        } else if result != nil {
            failedArtworkLookupAt.removeValue(forKey: lookupKey)
        }
        return result
    }

    // MARK: - Unified Multi-Platform Catalog Search (Progressive + On-Demand Scope)

    /// 分源流式搜索：仅查询目标平台与指定实体范围，每个平台完成瞬间立刻产出增量，慢平台绝不拖慢首屏
    nonisolated func searchCatalogProgressive(
        platforms: [SearchSourceFilter],
        query: String,
        storefront: StorefrontCode,
        scope: SearchEntityScope = .songsAndArtists
    ) -> AsyncStream<CatalogSearchSourceUpdate> {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetPlatforms: [SearchSourceFilter] = {
            if platforms.contains(.all) || platforms.isEmpty {
                return SearchSourceFilter.concretePlatforms
            }
            var dedup: [SearchSourceFilter] = []
            for p in platforms where p != .all && !dedup.contains(p) {
                dedup.append(p)
            }
            return dedup
        }()

        return AsyncStream { continuation in
            guard !q.isEmpty, !targetPlatforms.isEmpty else {
                continuation.finish()
                return
            }
            let producer = Task {
                await withTaskGroup(of: CatalogSearchSourceUpdate.self) { group in
                    for platform in targetPlatforms {
                        group.addTask {
                            await self.searchSinglePlatform(
                                platform: platform,
                                query: q,
                                storefront: storefront,
                                scope: scope
                            )
                        }
                    }
                    for await update in group {
                        if Task.isCancelled { break }
                        continuation.yield(update)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                producer.cancel()
            }
        }
    }

    func searchSinglePlatform(
        platform: SearchSourceFilter,
        query: String,
        storefront: StorefrontCode,
        scope: SearchEntityScope
    ) async -> CatalogSearchSourceUpdate {
        switch platform {
        case .netease:
            return await netease.searchCatalogWithStatus(query: query, scope: scope)
        case .qq:
            return await qq.searchCatalogWithStatus(query: query, scope: scope)
        case .kugou:
            return await kugou.searchCatalogWithStatus(query: query, scope: scope)
        case .itunes:
            return await apple.searchCatalogWithStatus(query: query, storefront: storefront, scope: scope)
        case .all:
            let bucket = await netease.searchCatalog(query: query, scope: scope)
            return CatalogSearchSourceUpdate(platform: .netease, bucket: bucket, succeeded: true, errorMessage: nil)
        }
    }

    func searchCatalog(
        backend: SearchSourceFilter,
        query: String,
        storefront: StorefrontCode,
        scope: SearchEntityScope = .all
    ) async -> CatalogSearchResult {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return CatalogSearchResult() }

        switch backend {
        case .netease:
            let ne = await netease.searchCatalog(query: q, scope: scope)
            return CatalogSearchResult(
                backend: "netease",
                songs: ne.songs ?? [], playlists: ne.playlists ?? [],
                albums: ne.albums ?? [], artists: ne.artists ?? [],
                byPlatform: CatalogSearchPlatformBuckets(netease: ne, qq: nil, kugou: nil, itunes: nil)
            )
        case .qq:
            let qqBucket = await qq.searchCatalog(query: q, scope: scope)
            return CatalogSearchResult(
                backend: "qq",
                songs: qqBucket.songs ?? [], playlists: qqBucket.playlists ?? [],
                albums: qqBucket.albums ?? [], artists: qqBucket.artists ?? [],
                byPlatform: CatalogSearchPlatformBuckets(netease: nil, qq: qqBucket, kugou: nil, itunes: nil)
            )
        case .kugou:
            let kg = await kugou.searchCatalog(query: q, scope: scope)
            return CatalogSearchResult(
                backend: "kugou",
                songs: kg.songs ?? [], playlists: kg.playlists ?? [], albums: [], artists: [],
                byPlatform: CatalogSearchPlatformBuckets(netease: nil, qq: nil, kugou: kg, itunes: nil)
            )
        case .itunes:
            let it = await searchItunes(query: q, storefront: storefront, scope: scope)
            return CatalogSearchResult(
                backend: "itunes",
                songs: it.songs ?? [], playlists: [],
                albums: it.albums ?? [], artists: it.artists ?? [],
                byPlatform: CatalogSearchPlatformBuckets(netease: nil, qq: nil, kugou: nil, itunes: it)
            )
        case .all:
            async let neTask = netease.searchCatalog(query: q, scope: scope)
            async let qqTask = qq.searchCatalog(query: q, scope: scope)
            async let kgTask = kugou.searchCatalog(query: q, scope: scope)
            async let itTask = searchItunes(query: q, storefront: storefront, scope: scope)
            let ne = await neTask
            let qqBucket = await qqTask
            let kg = await kgTask
            let it = await itTask

            // 交错合并四平台单曲，兼顾排序相关度与平台多样性
            let neSongs = ne.songs ?? []
            let qqSongs = qqBucket.songs ?? []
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
            let qqPlaylists = qqBucket.playlists ?? []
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
                albums: Self.deduplicateCards((ne.albums ?? []) + (qqBucket.albums ?? []) + (it.albums ?? [])),
                artists: Self.deduplicateCards((ne.artists ?? []) + (qqBucket.artists ?? []) + (it.artists ?? [])),
                byPlatform: CatalogSearchPlatformBuckets(netease: ne, qq: qqBucket, kugou: kg, itunes: it)
            )
        }
    }

    private static func deduplicateCards(_ cards: [CatalogCard]) -> [CatalogCard] {
        var seen = Set<String>()
        return cards.filter { seen.insert($0.compositeKey).inserted }
    }

    func fetchCatalogDetail(
        backend: String,
        kind: String,
        id: String,
        title: String = "",
        storefront: StorefrontCode = .us
    ) async throws -> CatalogDetail {
        if kind == "apple-library-playlist" {
            return try await AppleMusicLibraryService.shared.fetchPlaylistDetail(persistentIDString: id, titleHint: title)
        }
        if backend == "itunes" || backend == "apple_music" || kind.hasPrefix("itunes-") || kind.hasPrefix("apple-") {
            if kind.contains("artist") {
                return try await apple.fetchArtistProfile(id: id, nameHint: title, storefront: storefront).toCatalogDetail()
            }
            return try await apple.fetchAlbumProfile(id: id, titleHint: title, storefront: storefront).toCatalogDetail()
        }
        if backend == "kugou" || kind.hasPrefix("kg-") {
            return try await kugou.fetchDetail(kind: kind, id: id, titleHint: title)
        }
        if backend == "qq" || kind.hasPrefix("qq-") {
            return try await qq.fetchDetail(kind: kind, id: id, titleHint: title)
        }
        return try await netease.fetchDetail(kind: kind, id: id, titleHint: title)
    }

    /// 统一获取沉浸式艺人主页主平台正文（立即返回主平台身份、热门歌与作品，绝不被 Apple 补全阻塞首屏）
    func fetchArtistProfile(
        backend: String,
        id: String,
        nameHint: String,
        storefront: StorefrontCode
    ) async throws -> ArtistProfile {
        let normBackend = backend.lowercased()
        switch normBackend {
        case "qq":
            return try await qq.fetchArtistProfile(mid: id, nameHint: nameHint)
        case "kugou":
            return try await kugou.fetchArtistProfile(id: id, nameHint: nameHint)
        case "itunes", "apple_music", "smtc":
            // Apple 公开 iTunes Lookup 缺少艺人真人头像、简介与真实热度排行，
            // 先按繁简/别名归一化对齐完整档案（与 QQ 音乐音源体验一致），未收录的小众艺人再平滑回退 Apple 原目录
            var lookupName = nameHint.trimmingCharacters(in: .whitespacesAndNewlines)
            if lookupName.isEmpty, !id.isEmpty {
                lookupName = (await apple.resolveArtistName(id: id, storefront: storefront)) ?? ""
            }
            if !lookupName.isEmpty,
               let unified = try? await qq.fetchArtistProfile(mid: "", nameHint: lookupName, requireReliableMatch: true),
               (!unified.topSongs.isEmpty || !unified.albums.isEmpty) {
                return unified
            }
            return try await apple.fetchArtistProfile(id: id, nameHint: lookupName.isEmpty ? nameHint : lookupName, storefront: storefront)
        default:
            return try await netease.fetchArtistProfile(id: id, nameHint: nameHint)
        }
    }

    /// 后台轻量补齐艺人流派与缺省头像（仅 1 次轻量 musicArtist 搜索，绝不拉取整套 Apple 歌手主页、绝不修改任何曲目 ID）
    func enrichArtistMetadata(
        for profile: ArtistProfile,
        storefront: StorefrontCode
    ) async -> ArtistProfile? {
        let normBackend = profile.backend.lowercased()
        guard normBackend != "itunes", (profile.genre == nil || profile.artworkUrl.isEmpty) else {
            return nil
        }
        guard let hint = await apple.lookupArtistMetadataHint(
            name: profile.name,
            needArtwork: profile.artworkUrl.isEmpty,
            storefront: storefront
        ) else {
            return nil
        }
        var updated = profile
        var changed = false
        if updated.genre == nil, let g = hint.genre, !g.isEmpty {
            updated.genre = g
            changed = true
        }
        if updated.artworkUrl.isEmpty, let art = hint.artworkUrl, !art.isEmpty {
            updated.artworkUrl = art
            changed = true
        }
        return changed ? updated : nil
    }

    /// 统一获取沉浸式专辑详情主平台正文（立即返回主平台多碟曲目与简介，绝不被外部流派/日期补全拖住首屏）
    func fetchAlbumProfile(
        backend: String,
        id: String,
        titleHint: String,
        artistHint: String,
        storefront: StorefrontCode
    ) async throws -> AlbumProfile {
        let normBackend = backend.lowercased()
        switch normBackend {
        case "qq":
            return try await qq.fetchAlbumProfile(mid: id, titleHint: titleHint, artistHint: artistHint)
        case "kugou":
            return try await kugou.fetchAlbumProfile(id: id, titleHint: titleHint, artistHint: artistHint)
        case "itunes", "apple_music", "smtc":
            do {
                let appleProfile = try await apple.fetchAlbumProfile(
                    id: id,
                    titleHint: titleHint,
                    artistHint: artistHint,
                    storefront: storefront
                )
                if !appleProfile.tracks.isEmpty {
                    return appleProfile
                }
            } catch {
                if error is CancellationError || (error as NSError).code == NSURLErrorCancelled {
                    throw error
                }
            }
            // 若 Apple 跨区仍无曲目（如地区版权限制或仅大陆上架专辑），自动回退 QQ / 网易云补齐完整曲目列表，杜绝空白专辑页
            let cleanTitle = titleHint.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanTitle.isEmpty {
                if let qqProfile = try? await qq.fetchAlbumProfile(mid: "", titleHint: cleanTitle, artistHint: artistHint),
                   !qqProfile.tracks.isEmpty {
                    return qqProfile
                }
                if let neProfile = try? await netease.fetchAlbumProfile(id: "", titleHint: cleanTitle, artistHint: artistHint),
                   !neProfile.tracks.isEmpty {
                    return neProfile
                }
            }
            throw NSError(domain: "GlowMusic", code: 404, userInfo: [NSLocalizedDescriptionKey: "暂未读取到该专辑的曲目列表"])
        default:
            return try await netease.fetchAlbumProfile(id: id, titleHint: titleHint, artistHint: artistHint)
        }
    }

    /// 后台轻量补齐专辑流派与发行日期（严格校验专辑名+艺人名双向可信匹配，绝不修改任何曲目 ID）
    func enrichAlbumMetadata(
        for profile: AlbumProfile,
        storefront: StorefrontCode
    ) async -> AlbumProfile? {
        let normBackend = profile.backend.lowercased()
        guard normBackend != "itunes",
              !profile.title.isEmpty,
              (profile.genre == nil || profile.releaseDate == nil || profile.artworkUrl.isEmpty) else {
            return nil
        }
        guard let hint = await apple.lookupMetadataHint(
            artist: profile.artist,
            album: profile.title,
            storefront: storefront
        ) else {
            return nil
        }
        var updated = profile
        var changed = false
        if updated.genre == nil, let g = hint.genre, !g.isEmpty {
            updated.genre = g
            changed = true
        }
        if updated.releaseDate == nil, let d = hint.releaseDate, let formatted = AppleCatalogService.formatChineseDate(d) {
            updated.releaseDate = formatted
            changed = true
        }
        if updated.releaseYear == nil, let d = hint.releaseDate, d.count >= 4 {
            updated.releaseYear = String(d.prefix(4))
            changed = true
        }
        if updated.artworkUrl.isEmpty, let art = hint.artworkUrl, !art.isEmpty {
            updated.artworkUrl = art
            changed = true
        }
        return changed ? updated : nil
    }

    // MARK: - Direct Audio Stream Resolution with Cross-Platform Fallback

    func resolveTrackStream(
        track: TrackItem,
        neteaseQuality: NetEaseQuality,
        qqQuality: QQQuality,
        kugouQuality: KugouQuality = .flac,
        allowFallback: Bool = true,
        skipOriginal: Bool = false
    ) async -> ResolvedDirectPlayback? {
        if Task.isCancelled { return nil }

        let cacheKey = streamCacheKey(
            track: track,
            ne: neteaseQuality,
            qq: qqQuality,
            kg: kugouQuality,
            allowFallback: allowFallback,
            skipOriginal: skipOriginal
        )
        let cacheable = allowFallback && !skipOriginal
        if cacheable, let cached = readCachedStream(for: cacheKey) {
            return cached
        }

        let currentEpoch = streamCacheEpoch
        if let existing = inflightStreamResolutions[cacheKey], existing.epoch == currentEpoch {
            // 共享在途解析任务：单个订阅者（如预取）被取消时绝不打断已被点播复用的解析请求
            let result = await existing.task.value
            return Task.isCancelled ? nil : result
        }

        let overrideResolver = streamResolverOverride
        let sharedTask = Task<ResolvedDirectPlayback?, Never> { [weak self] in
            guard let self else { return nil }
            let resolved: ResolvedDirectPlayback?
            if let overrideResolver {
                resolved = await overrideResolver(
                    track,
                    neteaseQuality,
                    qqQuality,
                    kugouQuality,
                    allowFallback,
                    skipOriginal
                )
            } else {
                resolved = await self.resolveTrackStreamUncached(
                    track: track,
                    neteaseQuality: neteaseQuality,
                    qqQuality: qqQuality,
                    kugouQuality: kugouQuality,
                    allowFallback: allowFallback,
                    skipOriginal: skipOriginal
                )
            }
            if cacheable, let resolved {
                await self.writeCachedStream(resolved, for: cacheKey, epoch: currentEpoch)
            }
            await self.clearInFlightStreamResolution(for: cacheKey, epoch: currentEpoch)
            return resolved
        }

        inflightStreamResolutions[cacheKey] = InFlightStreamResolution(epoch: currentEpoch, task: sharedTask)
        let result = await sharedTask.value
        return Task.isCancelled ? nil : result
    }

    private func resolveTrackStreamUncached(
        track: TrackItem,
        neteaseQuality: NetEaseQuality,
        qqQuality: QQQuality,
        kugouQuality: KugouQuality,
        allowFallback: Bool,
        skipOriginal: Bool
    ) async -> ResolvedDirectPlayback? {
        if Task.isCancelled { return nil }

        // 1. 优先尝试原平台直连（暂存首次试听流，跨源救场失败直接复用，不再重复请求原平台）
        if track.backend == "netease" {
            let direct = skipOriginal ? nil : await netease.resolveStream(rawSongId: track.rawId, quality: neteaseQuality)
            if let direct, !direct.isTrial {
                return wrap(direct, fallbackUsed: false, reason: nil)
            }
            if Task.isCancelled { return nil }
            if allowFallback, let cross = await resolveCrossPlatformMatch(track: track, target: "qq", neQuality: neteaseQuality, qqQuality: qqQuality, kgQuality: kugouQuality) {
                return wrap(cross, fallbackUsed: true, reason: "网易云受限，已手机直连切换 QQ 音乐音源")
            }
            if Task.isCancelled { return nil }
            if allowFallback, let cross = await resolveCrossPlatformMatch(track: track, target: "kugou", neQuality: neteaseQuality, qqQuality: qqQuality, kgQuality: kugouQuality),
               !cross.isTrial {
                return wrap(cross, fallbackUsed: true, reason: "网易云受限，已手机直连切换酷狗概念版音源")
            }
            if let trial = direct {
                return wrap(trial, fallbackUsed: false, reason: nil)
            }
            return nil
        }

        if track.backend == "qq" {
            if let direct = skipOriginal ? nil : await qq.resolveStream(rawSongMid: track.rawId, mediaMidOpt: track.mediaMid, quality: qqQuality) {
                return wrap(direct, fallbackUsed: false, reason: nil)
            }
            if Task.isCancelled { return nil }
            if allowFallback, let cross = await resolveCrossPlatformMatch(track: track, target: "kugou", neQuality: neteaseQuality, qqQuality: qqQuality, kgQuality: kugouQuality),
               !cross.isTrial {
                return wrap(cross, fallbackUsed: true, reason: "QQ 音乐受限，已手机直连切换酷狗概念版音源")
            }
            if Task.isCancelled { return nil }
            if allowFallback, let cross = await resolveCrossPlatformMatch(track: track, target: "netease", neQuality: neteaseQuality, qqQuality: qqQuality, kgQuality: kugouQuality) {
                return wrap(cross, fallbackUsed: true, reason: "QQ 音乐受限，已手机直连切换网易云音源")
            }
            return nil
        }

        if track.backend == "kugou" {
            let direct = skipOriginal ? nil : await kugou.resolveStream(track: track, quality: kugouQuality)
            if let direct, !direct.isTrial {
                return wrap(direct, fallbackUsed: false, reason: nil)
            }
            if Task.isCancelled { return nil }
            if allowFallback, let cross = await resolveCrossPlatformMatch(track: track, target: "qq", neQuality: neteaseQuality, qqQuality: qqQuality, kgQuality: kugouQuality) {
                return wrap(cross, fallbackUsed: true, reason: "酷狗概念版受限，已切换 QQ 音乐音源")
            }
            if Task.isCancelled { return nil }
            if allowFallback, let cross = await resolveCrossPlatformMatch(track: track, target: "netease", neQuality: neteaseQuality, qqQuality: qqQuality, kgQuality: kugouQuality) {
                return wrap(cross, fallbackUsed: true, reason: "酷狗概念版受限，已切换网易云音源")
            }
            if let trial = direct {
                return wrap(trial, fallbackUsed: false, reason: nil)
            }
            return nil
        }

        // 2. iTunes / Apple Music 曲目：尝试自动匹配网易云 / QQ / 酷狗概念版完整可播音源
        if allowFallback {
            if Task.isCancelled { return nil }
            if let neHit = await resolveCrossPlatformMatch(track: track, target: "netease", neQuality: neteaseQuality, qqQuality: qqQuality, kgQuality: kugouQuality),
               !neHit.isTrial {
                return wrap(neHit, fallbackUsed: true, reason: "已自动匹配网易云完整音源播放")
            }
            if Task.isCancelled { return nil }
            if let qqHit = await resolveCrossPlatformMatch(track: track, target: "qq", neQuality: neteaseQuality, qqQuality: qqQuality, kgQuality: kugouQuality) {
                return wrap(qqHit, fallbackUsed: true, reason: "已自动匹配 QQ 音乐完整音源播放")
            }
            if Task.isCancelled { return nil }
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
        if Task.isCancelled { return nil }
        let q = "\(track.title) \(track.artist)".trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }
        let songQuery = LyricSongQuery(title: track.title, artist: track.artist, album: track.album, duration: track.durationSec)

        if target == "netease" {
            let bucket = await netease.searchCatalog(query: q, scope: .songsOnly)
            if Task.isCancelled { return nil }
            let cands = (bucket.songs ?? []).enumerated().map { idx, s in
                LyricSearchCandidate(id: s.rawId, title: s.title, artist: s.artist, album: s.album, duration: s.durationSec, searchIndex: idx)
            }
            let ranked = NativeLyricsMatcher.rankTcrrryCandidates(song: songQuery, candidates: cands, allowRankFallback: true)
            for cand in ranked.prefix(3) {
                if Task.isCancelled { return nil }
                if let stream = await netease.resolveStream(rawSongId: cand.id, quality: neQuality),
                   !stream.isTrial {
                    return stream
                }
            }
        } else if target == "qq" {
            let bucket = await qq.searchCatalog(query: q, scope: .songsOnly)
            if Task.isCancelled { return nil }
            let songs = bucket.songs ?? []
            var byId: [String: TrackItem] = [:]
            for s in songs { byId[s.rawId] = s }
            let cands = songs.enumerated().map { idx, s in
                LyricSearchCandidate(id: s.rawId, title: s.title, artist: s.artist, album: s.album, duration: s.durationSec, searchIndex: idx, qqSongId: s.qqSongId)
            }
            let ranked = NativeLyricsMatcher.rankTcrrryCandidates(song: songQuery, candidates: cands, allowRankFallback: true)
            for cand in ranked.prefix(3) {
                if Task.isCancelled { return nil }
                let mediaMid = byId[cand.id]?.mediaMid
                if let stream = await qq.resolveStream(rawSongMid: cand.id, mediaMidOpt: mediaMid, quality: qqQuality) {
                    return stream
                }
            }
        } else if target == "kugou" {
            let bucket = await kugou.searchCatalog(query: q, scope: .songsOnly)
            if Task.isCancelled { return nil }
            let songs = bucket.songs ?? []
            var byId: [String: TrackItem] = [:]
            for s in songs { byId[s.rawId] = s }
            let cands = songs.enumerated().map { idx, s in
                LyricSearchCandidate(id: s.rawId, title: s.title, artist: s.artist, album: s.album, duration: s.durationSec, searchIndex: idx)
            }
            let ranked = NativeLyricsMatcher.rankTcrrryCandidates(song: songQuery, candidates: cands, allowRankFallback: true)
            for cand in ranked.prefix(3) {
                if Task.isCancelled { return nil }
                if let hit = byId[cand.id],
                   let stream = await kugou.resolveStream(track: hit, quality: kgQuality),
                   !stream.isTrial {
                    return stream
                }
            }
        }
        return nil
    }

    /// 供播放失败容灾精确指定单一目标平台救场（例如 QQ 切酷狗节点失效后自动补救切网易云）
    func resolveFallbackPlatformStream(
        track: TrackItem,
        target: String,
        neteaseQuality: NetEaseQuality,
        qqQuality: QQQuality,
        kugouQuality: KugouQuality = .flac,
        reason: String
    ) async -> ResolvedDirectPlayback? {
        guard let cross = await resolveCrossPlatformMatch(
            track: track,
            target: target,
            neQuality: neteaseQuality,
            qqQuality: qqQuality,
            kgQuality: kugouQuality
        ) else { return nil }
        if target == "kugou" && cross.isTrial { return nil }
        return wrap(cross, fallbackUsed: true, reason: reason)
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
