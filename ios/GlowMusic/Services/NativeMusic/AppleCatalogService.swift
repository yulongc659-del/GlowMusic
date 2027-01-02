import Foundation

/// 公开 Apple Music / iTunes 目录服务（免签名直连可用）：
/// - 支持按地区分别检索歌曲、专辑、艺人（映射至 CatalogSearchBucket）
/// - 支持按 artistId / collectionId 拉取完整 ArtistProfile 与 AlbumProfile（严格区分 wrapperType 与 kind，不把专辑自身算作首曲）
/// - 保留多碟（discNumber）与曲号（trackNumber）原序，毫秒仅换算一次
actor AppleCatalogService {
    static let shared = AppleCatalogService()

    private let session: URLSession

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 10
            cfg.timeoutIntervalForResource = 16
            cfg.waitsForConnectivity = false
            self.session = URLSession(configuration: cfg)
        }
    }

    // MARK: - Search (On-Demand Scope + Error Distinction)

    func searchCatalog(
        query: String,
        storefront: StorefrontCode,
        scope: SearchEntityScope = .all
    ) async -> CatalogSearchBucket {
        await searchCatalogWithStatus(query: query, storefront: storefront, scope: scope).bucket
    }

    func searchCatalogWithStatus(
        query: String,
        storefront: StorefrontCode,
        scope: SearchEntityScope = .all
    ) async -> CatalogSearchSourceUpdate {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            return CatalogSearchSourceUpdate(
                platform: .itunes,
                bucket: CatalogSearchBucket(songs: [], playlists: [], albums: [], artists: []),
                succeeded: true,
                errorMessage: nil
            )
        }
        let cc = storefront.rawValue.lowercased()
        let needAlbums = scope.includesAlbums
        let needArtists = scope.includesArtists

        async let songsRes = searchEntityResult(term: q, entity: "song", limit: 20, country: cc)
        async let albumsRes: Result<[[String: Any]], Error> = needAlbums
            ? searchEntityResult(term: q, entity: "album", limit: 12, country: cc)
            : .success([])
        async let artistsRes: Result<[[String: Any]], Error> = needArtists
            ? searchEntityResult(term: q, entity: "musicArtist", limit: 8, country: cc)
            : .success([])

        let (rSongs, rAlbums, rArtists) = await (songsRes, albumsRes, artistsRes)

        var anySuccess = false
        var firstError: String?

        let rawSongs: [[String: Any]]
        switch rSongs {
        case .success(let rows):
            rawSongs = rows
            anySuccess = true
        case .failure(let err):
            rawSongs = []
            firstError = firstError ?? err.localizedDescription
        }

        let rawAlbums: [[String: Any]]
        if needAlbums {
            switch rAlbums {
            case .success(let rows):
                rawAlbums = rows
                anySuccess = true
            case .failure(let err):
                rawAlbums = []
                firstError = firstError ?? err.localizedDescription
            }
        } else {
            rawAlbums = []
        }

        let rawArtists: [[String: Any]]
        if needArtists {
            switch rArtists {
            case .success(let rows):
                rawArtists = rows
                anySuccess = true
            case .failure(let err):
                rawArtists = []
                firstError = firstError ?? err.localizedDescription
            }
        } else {
            rawArtists = []
        }

        let songs = rawSongs.compactMap { Self.parseSong($0, storefront: cc) }
        let albums = rawAlbums.compactMap { Self.parseAlbumCard($0, storefront: cc) }
        let artists = rawArtists.compactMap { Self.parseArtistCard($0) }

        return CatalogSearchSourceUpdate(
            platform: .itunes,
            bucket: CatalogSearchBucket(songs: songs, playlists: [], albums: albums, artists: artists),
            succeeded: anySuccess,
            errorMessage: anySuccess ? nil : (firstError ?? "Apple Music 搜索请求失败")
        )
    }

    func searchSongsOnly(query: String, storefront: StorefrontCode) async -> [TrackItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let cc = storefront.rawValue.lowercased()
        let raw = await searchEntity(term: q, entity: "song", limit: 20, country: cc)
        return raw.compactMap { Self.parseSong($0, storefront: cc) }
    }

    // MARK: - Artist Profile & Album Profile

    func fetchArtistProfile(
        id: String,
        nameHint: String = "",
        storefront: StorefrontCode
    ) async throws -> ArtistProfile {
        let cleanId = id.replacingOccurrences(of: #"^(?:itunes:|apple:)"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cc = storefront.rawValue.lowercased()

        // 若没有纯数字 artistId，尝试按艺人名检索拿到最匹配的 artistId（繁简归一化 + 优先有主音乐流派的高热度官方艺人）
        var resolvedId = cleanId
        if resolvedId.isEmpty || !resolvedId.allSatisfy(\.isNumber) {
            let q = nameHint.trimmingCharacters(in: .whitespacesAndNewlines)
            if !q.isEmpty {
                let found = try await searchEntityThrowing(term: q, entity: "musicArtist", limit: 8, country: cc)
                if let best = Self.selectBestArtistCandidate(from: found, query: q),
                   let aid = best["artistId"] {
                    resolvedId = "\(aid)"
                }
            }
        }
        guard !resolvedId.isEmpty else {
            throw NSError(domain: "GlowMusic", code: 404, userInfo: [NSLocalizedDescriptionKey: "未找到该艺人的目录信息"])
        }

        let finalArtistId = resolvedId
        async let albumsRes = lookupResult(id: finalArtistId, entity: "album", limit: 60, country: cc)
        async let songsRes = lookupResult(id: finalArtistId, entity: "song", limit: 40, country: cc)
        let (rAlbums, rSongs) = await (albumsRes, songsRes)

        let albumsRaw: [[String: Any]]
        let songsRaw: [[String: Any]]
        switch (rAlbums, rSongs) {
        case (.failure(let err), .failure):
            throw err
        default:
            albumsRaw = (try? rAlbums.get()) ?? []
            songsRaw = (try? rSongs.get()) ?? []
        }
        guard !albumsRaw.isEmpty || !songsRaw.isEmpty else {
            throw NSError(domain: "GlowMusic", code: 404, userInfo: [NSLocalizedDescriptionKey: "未能加载该艺人的目录信息"])
        }

        var artistName = nameHint
        var genre: String?
        for row in albumsRaw + songsRaw {
            if (row["wrapperType"] as? String) == "artist" {
                if let n = row["artistName"] as? String, !n.isEmpty { artistName = n }
                if let g = row["primaryGenreName"] as? String, !g.isEmpty { genre = g }
                break
            }
        }

        let allAlbums = albumsRaw
            .filter { ($0["wrapperType"] as? String) == "collection" }
            .compactMap { Self.parseAlbumCard($0, storefront: cc) }

        let topSongs = songsRaw
            .filter { ($0["wrapperType"] as? String) == "track" && ($0["kind"] as? String) == "song" }
            .compactMap { Self.parseSong($0, storefront: cc) }

        if artistName.isEmpty {
            artistName = topSongs.first?.artist ?? allAlbums.first?.subtitle ?? "未知艺人"
        }
        if genre == nil {
            genre = (albumsRaw.first(where: { ($0["wrapperType"] as? String) == "collection" })?["primaryGenreName"] as? String)
                ?? (songsRaw.first(where: { ($0["wrapperType"] as? String) == "track" })?["primaryGenreName"] as? String)
        }

        let classified = Self.classifyArtistReleases(allAlbums)
        let heroArt = classified.latestRelease?.artworkUrl
            ?? classified.albums.first?.artworkUrl
            ?? topSongs.first?.artworkUrl
            ?? ""

        return ArtistProfile(
            id: resolvedId,
            backend: "itunes",
            name: artistName,
            artworkUrl: heroArt,
            originPlace: nil,
            birthDate: nil,
            genre: genre,
            biography: nil,
            latestRelease: classified.latestRelease,
            topSongs: Array(topSongs.prefix(30)),
            essentialAlbums: classified.essentialAlbums,
            albums: classified.albums,
            singlesAndEPs: classified.singlesAndEPs
        )
    }

    nonisolated static func fallbackStorefronts(startingWith primary: StorefrontCode) -> [StorefrontCode] {
        var order: [StorefrontCode] = [primary]
        for sf in [StorefrontCode.hk, .tw, .cn, .us, .jp, .kr, .sg] where !order.contains(sf) {
            order.append(sf)
        }
        return order
    }

    /// 供无 nameHint 仅含数字 iTunes artistId 时快速反查艺人名
    func resolveArtistName(id: String, storefront: StorefrontCode) async -> String? {
        let cleanId = id.replacingOccurrences(of: #"^(?:itunes:|apple:)"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty, cleanId.allSatisfy(\.isNumber) else { return nil }
        for sf in Self.fallbackStorefronts(startingWith: storefront).prefix(3) {
            let rows = await lookup(id: cleanId, entity: "album", limit: 1, country: sf.rawValue.lowercased())
            if let name = rows.first(where: { ($0["wrapperType"] as? String) == "artist" })?["artistName"] as? String,
               !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return name
            }
        }
        return nil
    }

    func fetchAlbumProfile(
        id: String,
        titleHint: String = "",
        artistHint: String = "",
        storefront: StorefrontCode
    ) async throws -> AlbumProfile {
        let cleanId = id.replacingOccurrences(of: #"^(?:itunes:|apple:)"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateStorefronts = Self.fallbackStorefronts(startingWith: storefront)

        var resolvedId = cleanId
        var matchedStorefront = storefront
        if resolvedId.isEmpty || !resolvedId.allSatisfy(\.isNumber) {
            let qOrig = "\(titleHint) \(artistHint)".trimmingCharacters(in: .whitespacesAndNewlines)
            let qSimp = NativeLyricsCrypto.convertChineseScript(qOrig, mode: .simplified, protectJapanese: false)
            let queries = (qSimp != qOrig && !qSimp.isEmpty) ? [qOrig, qSimp] : [qOrig]
            let normTitle = Self.normalizeMatchToken(titleHint)
            let normArtist = Self.normalizeMatchToken(artistHint)

            outer: for sf in candidateStorefronts.prefix(4) {
                let cc = sf.rawValue.lowercased()
                for q in queries where !q.isEmpty {
                    let found = (try? await searchEntityThrowing(term: q, entity: "album", limit: 8, country: cc)) ?? []
                    let best = found.first(where: { row in
                        let cn = Self.normalizeMatchToken((row["collectionName"] as? String) ?? "")
                        let an = Self.normalizeMatchToken((row["artistName"] as? String) ?? "")
                        let titleOk = !normTitle.isEmpty && (cn == normTitle || cn.contains(normTitle) || normTitle.contains(cn))
                        let artistOk = normArtist.isEmpty || an == normArtist || an.contains(normArtist) || normArtist.contains(an)
                        return titleOk && artistOk
                    }) ?? (normArtist.isEmpty ? found.first(where: {
                        let cn = Self.normalizeMatchToken((($0["collectionName"] as? String) ?? ""))
                        return !normTitle.isEmpty && (cn == normTitle || cn.contains(normTitle))
                    }) : nil)
                    if let cid = best?["collectionId"] {
                        resolvedId = "\(cid)"
                        matchedStorefront = sf
                        break outer
                    }
                }
            }
        }
        guard !resolvedId.isEmpty else {
            throw NSError(domain: "GlowMusic", code: 404, userInfo: [NSLocalizedDescriptionKey: "未找到该专辑的目录信息"])
        }

        // 若主区服只返回了 collection 壳（tracks 为空，常见于美区查港台发行专辑如《太陽之子》），自动跨区拉取真实曲目列表
        let lookupOrder = Self.fallbackStorefronts(startingWith: matchedStorefront)
        var lastError: Error?
        for sf in lookupOrder.prefix(5) {
            let cc = sf.rawValue.lowercased()
            do {
                let rows = try await lookupThrowing(id: resolvedId, entity: "song", limit: 200, country: cc)
                guard !rows.isEmpty else { continue }
                let profile = Self.parseAlbumProfile(
                    fromLookupRows: rows,
                    fallbackId: resolvedId,
                    titleHint: titleHint,
                    artistHint: artistHint,
                    storefront: cc
                )
                if !profile.tracks.isEmpty {
                    return profile
                }
            } catch {
                if error is CancellationError || (error as NSError).code == NSURLErrorCancelled {
                    throw error
                }
                lastError = error
            }
        }
        if let lastError {
            throw lastError
        }
        throw NSError(domain: "GlowMusic", code: 404, userInfo: [NSLocalizedDescriptionKey: "未能加载专辑曲目"])
    }

    /// 供跨平台艺人页后台轻量补充流派与缺省头像（仅发 1 次 musicArtist 检索，绝不再跑整套 Apple 艺人主页）
    func lookupArtistMetadataHint(
        name: String,
        needArtwork: Bool,
        storefront: StorefrontCode
    ) async -> (genre: String?, artworkUrl: String?)? {
        let q = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }
        let cc = storefront.rawValue.lowercased()
        let normTarget = Self.normalizeMatchToken(q)
        guard !normTarget.isEmpty else { return nil }

        let rows = await searchEntity(term: q, entity: "musicArtist", limit: 8, country: cc)
        guard let hit = Self.selectBestArtistCandidate(from: rows, query: q, allowUnrelatedFallback: false) else {
            return nil
        }

        let genre = (hit["primaryGenreName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var artUrl: String?
        if needArtwork, let aid = hit["artistId"] {
            // 仅当主平台确实缺头像时才补查 1 张代表专辑封面作为回退图
            let albRows = await lookup(id: "\(aid)", entity: "album", limit: 1, country: cc)
            if let col = albRows.first(where: { ($0["wrapperType"] as? String) == "collection" }),
               let rawArt = (col["artworkUrl100"] as? String) ?? (col["artworkUrl60"] as? String) {
                let upgraded = Self.upgradeArtwork(rawArt)
                if !upgraded.isEmpty { artUrl = upgraded }
            }
        }
        let cleanGenre = (genre?.isEmpty == false) ? genre : nil
        if cleanGenre == nil && artUrl == nil { return nil }
        return (cleanGenre, artUrl)
    }

    /// 供跨平台专辑详情页后台轻量补充流派/发行日期（严格要求专辑名与艺人名双向可信匹配，绝不盲取首项串入错误元数据）
    func lookupMetadataHint(artist: String, album: String, storefront: StorefrontCode) async -> (genre: String?, releaseDate: String?, artworkUrl: String?)? {
        let cleanAlbum = album.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let q = "\(cleanAlbum) \(cleanArtist)".trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }
        let normAlbum = Self.normalizeMatchToken(cleanAlbum)
        let normArtist = Self.normalizeMatchToken(cleanArtist)
        guard !normAlbum.isEmpty else { return nil }

        let rows = await searchEntity(term: q, entity: "album", limit: 6, country: storefront.rawValue.lowercased())
        guard let hit = rows.first(where: { row in
            let cn = Self.normalizeMatchToken((row["collectionName"] as? String) ?? "")
            let an = Self.normalizeMatchToken((row["artistName"] as? String) ?? "")
            let albumMatched = !cn.isEmpty && (cn == normAlbum || cn.contains(normAlbum) || normAlbum.contains(cn))
            let artistMatched = normArtist.isEmpty || (!an.isEmpty && (an == normArtist || an.contains(normArtist) || normArtist.contains(an)))
            return albumMatched && artistMatched
        }) else {
            return nil
        }
        let genre = hit["primaryGenreName"] as? String
        let date = (hit["releaseDate"] as? String).map { String($0.prefix(10)) }
        let art = Self.upgradeArtwork((hit["artworkUrl100"] as? String) ?? "")
        return (genre, date, art.isEmpty ? nil : art)
    }

    nonisolated static func normalizeMatchToken(_ text: String) -> String {
        NativeLyricsCrypto.convertChineseScript(text, mode: .simplified, protectJapanese: false)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.diacriticInsensitive, .widthInsensitive, .caseInsensitive], locale: .current)
            .replacingOccurrences(of: #"[\s\-_·•\(\)\[\]（）【】《》'\".,!?:;]+"#, with: "", options: .regularExpression)
    }

    /// 在 iTunes `musicArtist` 搜索结果中挑选最可信的官方艺人：
    /// 先统一繁简体与符号再比对，并优先具备主音乐流派 (`primaryGenreName`) 的高热度条目，
    /// 避免简体查询「周杰伦」时跳过首位官方繁体「周杰倫」而误命中缺流派的山寨同名账号。
    nonisolated static func selectBestArtistCandidate(
        from rows: [[String: Any]],
        query: String,
        allowUnrelatedFallback: Bool = true
    ) -> [String: Any]? {
        guard !rows.isEmpty else { return nil }
        let normQuery = normalizeMatchToken(query)
        guard !normQuery.isEmpty else { return allowUnrelatedFallback ? rows.first : nil }

        let hasGenre: ([String: Any]) -> Bool = { row in
            let g = ((row["primaryGenreName"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return !g.isEmpty
        }

        if let exactWithGenre = rows.first(where: {
            normalizeMatchToken(($0["artistName"] as? String) ?? "") == normQuery && hasGenre($0)
        }) {
            return exactWithGenre
        }
        if let exactAny = rows.first(where: {
            normalizeMatchToken(($0["artistName"] as? String) ?? "") == normQuery
        }) {
            return exactAny
        }
        if let fuzzyWithGenre = rows.first(where: {
            let cand = normalizeMatchToken(($0["artistName"] as? String) ?? "")
            return !cand.isEmpty && (cand.contains(normQuery) || normQuery.contains(cand)) && hasGenre($0)
        }) {
            return fuzzyWithGenre
        }
        if let fuzzyAny = rows.first(where: {
            let cand = normalizeMatchToken(($0["artistName"] as? String) ?? "")
            return !cand.isEmpty && (cand.contains(normQuery) || normQuery.contains(cand))
        }) {
            return fuzzyAny
        }
        return allowUnrelatedFallback ? rows.first : nil
    }

    // MARK: - Pure Parsers (Testable)

    static func parseAlbumProfile(
        fromLookupRows rows: [[String: Any]],
        fallbackId: String,
        titleHint: String = "",
        artistHint: String = "",
        storefront: String = "us"
    ) -> AlbumProfile {
        let collectionRow = rows.first { ($0["wrapperType"] as? String) == "collection" }
        // 严格过滤 wrapperType == "track" && kind == "song"，绝不把专辑自身算作首曲
        let rawTracks = rows.filter {
            let wt = ($0["wrapperType"] as? String) ?? ""
            let kind = ($0["kind"] as? String) ?? ""
            return wt == "track" && (kind.isEmpty || kind == "song")
        }
        let tracks = rawTracks.compactMap { Self.parseSong($0, storefront: storefront) }

        let albumTitle = (collectionRow?["collectionName"] as? String)
            ?? tracks.first?.album
            ?? (titleHint.isEmpty ? "专辑" : titleHint)
        let artistName = (collectionRow?["artistName"] as? String)
            ?? tracks.first?.artist
            ?? (artistHint.isEmpty ? "未知艺人" : artistHint)
        let artistId = collectionRow?["artistId"].map { "\($0)" } ?? tracks.first?.artistId
        let rawArt = (collectionRow?["artworkUrl100"] as? String)
            ?? (collectionRow?["artworkUrl60"] as? String)
            ?? tracks.first?.artworkUrl
            ?? ""
        let art = Self.upgradeArtwork(rawArt)
        let genre = collectionRow?["primaryGenreName"] as? String
        let releaseDateRaw = (collectionRow?["releaseDate"] as? String) ?? ""
        let releaseDate = Self.formatChineseDate(releaseDateRaw)
        let releaseYear = releaseDateRaw.count >= 4 ? String(releaseDateRaw.prefix(4)) : nil
        let copyright = collectionRow?["copyright"] as? String
        let trackCount = (collectionRow?["trackCount"] as? Int) ?? tracks.count

        return AlbumProfile(
            id: collectionRow?["collectionId"].map { "\($0)" } ?? fallbackId,
            backend: "itunes",
            title: albumTitle,
            artist: artistName,
            artistId: artistId,
            artworkUrl: art,
            genre: genre,
            releaseYear: releaseYear,
            releaseDate: releaseDate,
            recordLabel: nil,
            copyright: copyright,
            editorialNotes: nil,
            isLossless: false,
            isHiRes: false,
            trackCount: max(trackCount, tracks.count),
            tracks: tracks
        )
    }

    static func parseSong(_ item: [String: Any], storefront: String) -> TrackItem? {
        guard let tid = item["trackId"],
              let title = item["trackName"] as? String,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let rawId = "\(tid)"
        let artRaw = (item["artworkUrl100"] as? String) ?? (item["artworkUrl60"] as? String) ?? ""
        let art = upgradeArtwork(artRaw)
        let ms = (item["trackTimeMillis"] as? Double) ?? Double((item["trackTimeMillis"] as? Int) ?? 0)
        let artistId = item["artistId"].map { "\($0)" }
        let albumId = item["collectionId"].map { "\($0)" }
        let discNum = (item["discNumber"] as? Int)
        let trackNum = (item["trackNumber"] as? Int)
        let isStreamable = (item["isStreamable"] as? Bool) ?? true

        return TrackItem(
            id: "itunes:\(rawId)",
            rawId: rawId,
            backend: "itunes",
            title: title,
            artist: (item["artistName"] as? String) ?? "未知艺人",
            album: (item["collectionName"] as? String) ?? "",
            durationSec: ms > 0 ? round(ms / 1000.0) : 0,
            artworkUrl: art,
            previewUrl: item["previewUrl"] as? String,
            appleMusicUrl: item["trackViewUrl"] as? String,
            trackViewUrl: item["trackViewUrl"] as? String,
            traits: ["apple-music"],
            artistId: artistId,
            albumId: albumId,
            discNumber: discNum,
            trackNumber: trackNum,
            origin: TrackOrigin(provider: "itunes", namespace: "catalog_id", songID: rawId, storefront: storefront),
            isPlayable: isStreamable
        )
    }

    static func parseAlbumCard(_ item: [String: Any], storefront: String) -> CatalogCard? {
        guard let cid = item["collectionId"],
              let name = item["collectionName"] as? String,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let releaseRaw = (item["releaseDate"] as? String) ?? ""
        let year = releaseRaw.count >= 4 ? String(releaseRaw.prefix(4)) : nil
        let dateStr = formatChineseDate(releaseRaw)
        let art = upgradeArtwork((item["artworkUrl100"] as? String) ?? (item["artworkUrl60"] as? String) ?? "")
        let trackCount = item["trackCount"] as? Int
        return CatalogCard(
            id: "\(cid)",
            kind: "itunes-album",
            backend: "itunes",
            title: name,
            subtitle: (item["artistName"] as? String) ?? "Apple Music 专辑",
            description: item["primaryGenreName"] as? String,
            badge: "专辑",
            artworkUrl: art,
            trackCount: trackCount,
            appleMusicUrl: item["collectionViewUrl"] as? String,
            releaseDate: dateStr,
            releaseYear: year,
            artistId: item["artistId"].map { "\($0)" }
        )
    }

    static func parseArtistCard(_ item: [String: Any]) -> CatalogCard? {
        guard let aid = item["artistId"],
              let name = item["artistName"] as? String,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let genre = (item["primaryGenreName"] as? String) ?? "Apple Music 艺人"
        return CatalogCard(
            id: "\(aid)",
            kind: "itunes-artist",
            backend: "itunes",
            title: name,
            subtitle: genre,
            description: nil,
            badge: "艺人",
            artworkUrl: "",
            trackCount: nil,
            appleMusicUrl: item["artistLinkUrl"] as? String,
            artistId: "\(aid)"
        )
    }

    /// 将艺人的全部发行作品按规则分为：最新发布、代表专辑、正式专辑、单曲与 EP
    static func releaseOrder(_ card: CatalogCard) -> Int {
        let parts = (card.releaseDate ?? "").split(whereSeparator: { !$0.isNumber }).prefix(3).compactMap { Int($0) }
        let year = parts.first ?? Int(card.releaseYear ?? "") ?? 0
        guard (1...9999).contains(year) else { return 0 }
        let month = parts.count > 1 && (1...12).contains(parts[1]) ? parts[1] : 0
        let day = parts.count > 2 && (1...31).contains(parts[2]) ? parts[2] : 0
        return year * 10000 + month * 100 + day
    }

    static func classifyArtistReleases(_ all: [CatalogCard]) -> (
        latestRelease: CatalogCard?,
        essentialAlbums: [CatalogCard],
        albums: [CatalogCard],
        singlesAndEPs: [CatalogCard]
    ) {
        var seen = Set<String>()
        let sorted = all.map { ($0, releaseOrder($0)) }.sorted { $0.1 > $1.1 }.map(\.0).filter { seen.insert("\($0.title.lowercased())|\($0.releaseYear ?? "")").inserted }

        var albums: [CatalogCard] = []
        var singles: [CatalogCard] = []
        for card in sorted {
            let lower = card.title.lowercased()
            let count = card.trackCount ?? 0
            let isSingleOrEP = lower.contains(" - single") || lower.contains(" - ep") || (count > 0 && count <= 5)
            if isSingleOrEP {
                singles.append(card)
            } else {
                albums.append(card)
            }
        }
        let latest = sorted.first
        let essential: [CatalogCard]
        if albums.count >= 4 {
            // 优先挑出高曲目数的经典完整录音室专辑作为代表专辑
            let studio = albums.filter { ($0.trackCount ?? 8) >= 7 }
            essential = Array((studio.count >= 3 ? studio : albums).prefix(3))
        } else {
            essential = Array(albums.prefix(3))
        }
        return (latest, essential, albums, singles)
    }

    static func upgradeArtwork(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return trimmed
            .replacingOccurrences(of: "100x100bb", with: "800x800bb")
            .replacingOccurrences(of: "60x60bb", with: "800x800bb")
            .replacingOccurrences(of: "http://", with: "https://", options: [.anchored, .caseInsensitive])
    }

    static func formatChineseDate(_ isoPrefix: String) -> String? {
        let datePart = String(isoPrefix.prefix(10))
        let comps = datePart.split(separator: "-")
        guard comps.count == 3,
              let y = Int(comps[0]), let m = Int(comps[1]), let d = Int(comps[2]) else {
            return nil
        }
        return "\(y)年\(m)月\(d)日"
    }

    static func formatChineseDate(millis: Double) -> (date: String?, year: String?) {
        guard millis.isFinite, millis != 0 else { return (nil, nil) }
        let sec = abs(millis) > 10_000_000_000 ? millis / 1000.0 : millis
        let dt = Date(timeIntervalSince1970: sec)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600) ?? .current
        let c = cal.dateComponents([.year, .month, .day], from: dt)
        guard let y = c.year, let m = c.month, let d = c.day, y >= 1900 else {
            return (nil, nil)
        }
        return ("\(y)年\(m)月\(d)日", "\(y)")
    }

    // MARK: - Network Helpers

    private func searchEntity(term: String, entity: String, limit: Int, country: String) async -> [[String: Any]] {
        (try? await searchEntityThrowing(term: term, entity: entity, limit: limit, country: country)) ?? []
    }

    private func searchEntityResult(term: String, entity: String, limit: Int, country: String) async -> Result<[[String: Any]], Error> {
        do {
            return .success(try await searchEntityThrowing(term: term, entity: entity, limit: limit, country: country))
        } catch {
            return .failure(error)
        }
    }

    private func searchEntityThrowing(term: String, entity: String, limit: Int, country: String) async throws -> [[String: Any]] {
        var comp = URLComponents(string: "https://itunes.apple.com/search")!
        comp.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: entity),
            URLQueryItem(name: "limit", value: "\(limit)"),
            URLQueryItem(name: "country", value: country),
        ]
        guard let url = comp.url else {
            throw URLError(.badURL)
        }
        return try await fetchResultsArrayThrowing(url: url)
    }

    private func lookup(id: String, entity: String, limit: Int, country: String) async -> [[String: Any]] {
        (try? await lookupThrowing(id: id, entity: entity, limit: limit, country: country)) ?? []
    }

    private func lookupResult(id: String, entity: String, limit: Int, country: String) async -> Result<[[String: Any]], Error> {
        do {
            return .success(try await lookupThrowing(id: id, entity: entity, limit: limit, country: country))
        } catch {
            return .failure(error)
        }
    }

    private func lookupThrowing(id: String, entity: String, limit: Int, country: String) async throws -> [[String: Any]] {
        var comp = URLComponents(string: "https://itunes.apple.com/lookup")!
        comp.queryItems = [
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "entity", value: entity),
            URLQueryItem(name: "limit", value: "\(limit)"),
            URLQueryItem(name: "country", value: country),
        ]
        guard let url = comp.url else {
            throw URLError(.badURL)
        }
        return try await fetchResultsArrayThrowing(url: url)
    }

    private func fetchResultsArrayThrowing(url: URL) async throws -> [[String: Any]] {
        let (data, resp) = try await session.data(from: url)
        guard let http = resp as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard (200...299).contains(http.statusCode) else {
            throw NSError(domain: "GlowMusic", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Apple 目录接口返回 HTTP \(http.statusCode)"])
        }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = root["results"] as? [[String: Any]] else {
            throw URLError(.cannotParseResponse)
        }
        return results
    }
}
