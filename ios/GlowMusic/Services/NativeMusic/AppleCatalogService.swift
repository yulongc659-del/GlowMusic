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

    // MARK: - Search (Songs + Albums + Artists)

    func searchCatalog(query: String, storefront: StorefrontCode) async -> CatalogSearchBucket {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            return CatalogSearchBucket(songs: [], playlists: [], albums: [], artists: [])
        }
        let cc = storefront.rawValue.lowercased()

        async let songsTask = searchEntity(term: q, entity: "song", limit: 20, country: cc)
        async let albumsTask = searchEntity(term: q, entity: "album", limit: 12, country: cc)
        async let artistsTask = searchEntity(term: q, entity: "musicArtist", limit: 8, country: cc)

        let (rawSongs, rawAlbums, rawArtists) = await (songsTask, albumsTask, artistsTask)

        let songs = rawSongs.compactMap { Self.parseSong($0, storefront: cc) }
        let albums = rawAlbums.compactMap { Self.parseAlbumCard($0, storefront: cc) }
        let artists = rawArtists.compactMap { Self.parseArtistCard($0) }

        return CatalogSearchBucket(songs: songs, playlists: [], albums: albums, artists: artists)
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

        // 若没有纯数字 artistId，尝试按艺人名检索拿到最匹配的 artistId
        var resolvedId = cleanId
        if resolvedId.isEmpty || !resolvedId.allSatisfy(\.isNumber) {
            let q = nameHint.trimmingCharacters(in: .whitespacesAndNewlines)
            if !q.isEmpty {
                let found = await searchEntity(term: q, entity: "musicArtist", limit: 5, country: cc)
                if let best = found.first(where: { (($0["artistName"] as? String) ?? "").caseInsensitiveCompare(q) == .orderedSame }) ?? found.first,
                   let aid = best["artistId"] {
                    resolvedId = "\(aid)"
                }
            }
        }
        guard !resolvedId.isEmpty else {
            throw NSError(domain: "GlowMusic", code: 404, userInfo: [NSLocalizedDescriptionKey: "未找到该艺人的目录信息"])
        }

        async let albumsRawTask = lookup(id: resolvedId, entity: "album", limit: 60, country: cc)
        async let songsRawTask = lookup(id: resolvedId, entity: "song", limit: 40, country: cc)
        let (albumsRaw, songsRaw) = await (albumsRawTask, songsRawTask)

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
            .sorted { ($0.releaseDate ?? "") > ($1.releaseDate ?? "") }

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

    func fetchAlbumProfile(
        id: String,
        titleHint: String = "",
        artistHint: String = "",
        storefront: StorefrontCode
    ) async throws -> AlbumProfile {
        let cleanId = id.replacingOccurrences(of: #"^(?:itunes:|apple:)"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cc = storefront.rawValue.lowercased()

        var resolvedId = cleanId
        if resolvedId.isEmpty || !resolvedId.allSatisfy(\.isNumber) {
            let q = "\(titleHint) \(artistHint)".trimmingCharacters(in: .whitespacesAndNewlines)
            if !q.isEmpty {
                let found = await searchEntity(term: q, entity: "album", limit: 8, country: cc)
                if let best = found.first(where: {
                    let cname = ($0["collectionName"] as? String) ?? ""
                    return cname.localizedCaseInsensitiveContains(titleHint)
                }) ?? found.first,
                   let cid = best["collectionId"] {
                    resolvedId = "\(cid)"
                }
            }
        }
        guard !resolvedId.isEmpty else {
            throw NSError(domain: "GlowMusic", code: 404, userInfo: [NSLocalizedDescriptionKey: "未找到该专辑的目录信息"])
        }

        let rows = await lookup(id: resolvedId, entity: "song", limit: 200, country: cc)
        guard !rows.isEmpty else {
            throw NSError(domain: "GlowMusic", code: 404, userInfo: [NSLocalizedDescriptionKey: "未能加载专辑曲目"])
        }
        return Self.parseAlbumProfile(fromLookupRows: rows, fallbackId: resolvedId, titleHint: titleHint, artistHint: artistHint, storefront: cc)
    }

    /// 供跨平台详情页在缺少流派/发行日期时做轻量补充（绝不修改原曲来源 ID）
    func lookupMetadataHint(artist: String, album: String, storefront: StorefrontCode) async -> (genre: String?, releaseDate: String?, artworkUrl: String?)? {
        let q = "\(album) \(artist)".trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }
        let rows = await searchEntity(term: q, entity: "album", limit: 5, country: storefront.rawValue.lowercased())
        guard let hit = rows.first(where: {
            let cn = (($0["collectionName"] as? String) ?? "").lowercased()
            let an = (($0["artistName"] as? String) ?? "").lowercased()
            return cn.contains(album.lowercased()) || an.contains(artist.lowercased())
        }) ?? rows.first else {
            return nil
        }
        let genre = hit["primaryGenreName"] as? String
        let date = (hit["releaseDate"] as? String).map { String($0.prefix(10)) }
        let art = Self.upgradeArtwork((hit["artworkUrl100"] as? String) ?? "")
        return (genre, date, art.isEmpty ? nil : art)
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
            isLossless: true,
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
    static func classifyArtistReleases(_ all: [CatalogCard]) -> (
        latestRelease: CatalogCard?,
        essentialAlbums: [CatalogCard],
        albums: [CatalogCard],
        singlesAndEPs: [CatalogCard]
    ) {
        var seen = Set<String>()
        let unique = all.filter { seen.insert("\($0.title.lowercased())|\($0.releaseYear ?? "")").inserted }
        let sorted = unique.sorted { ($0.releaseYear ?? "") > ($1.releaseYear ?? "") }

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
        guard millis > 0 else { return (nil, nil) }
        let sec = millis > 10_000_000_000 ? millis / 1000.0 : millis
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
        var comp = URLComponents(string: "https://itunes.apple.com/search")!
        comp.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: entity),
            URLQueryItem(name: "limit", value: "\(limit)"),
            URLQueryItem(name: "country", value: country),
        ]
        guard let url = comp.url else { return [] }
        return await fetchResultsArray(url: url)
    }

    private func lookup(id: String, entity: String, limit: Int, country: String) async -> [[String: Any]] {
        var comp = URLComponents(string: "https://itunes.apple.com/lookup")!
        comp.queryItems = [
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "entity", value: entity),
            URLQueryItem(name: "limit", value: "\(limit)"),
            URLQueryItem(name: "country", value: country),
        ]
        guard let url = comp.url else { return [] }
        return await fetchResultsArray(url: url)
    }

    private func fetchResultsArray(url: URL) async -> [[String: Any]] {
        guard let (data, resp) = try? await session.data(from: url),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = root["results"] as? [[String: Any]] else {
            return []
        }
        return results
    }
}
