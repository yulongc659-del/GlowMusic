import Foundation
import MediaPlayer
import UIKit

/// 系统 Apple Music 媒体资料库授权状态（免费个人证书可直接通过 MediaPlayer 使用，无需付费 MusicKit Token）
enum AppleMusicLibraryAuthState: String, Codable, Sendable, Equatable {
    case notDetermined
    case authorized
    case denied
    case restricted
    case unavailable

    var isAuthorized: Bool { self == .authorized }
}

/// 纯 Swift 系统 Apple Music 资料库与歌单单向读取服务（基于 MediaPlayer）：
/// - 读取系统「音乐」App 里的「喜爱歌曲」智能歌单（若系统未暴露或为空，自动兜底读取全部资料库歌曲并按添加时间倒序排列）
/// - 读取自建歌单与订阅/收藏歌单，点击歌单直接读取真实曲目并通过系统 Apple Music 原生无损起播
/// - 按需解析 `am-art://<songPID>` / `am-pl-art://<playlistPID>` 封面，扫描时不解码图片，零卡顿不占磁盘
actor AppleMusicLibraryService {
    static let shared = AppleMusicLibraryService()

    static let allLibrarySongsContainerId = "all-library-songs"
    static let favoritePlaylistContainerPrefix = "favorite-playlist:"

    /// 供单元测试与真机扫描共用的纯值歌曲快照
    struct SongRecord: Sendable {
        var persistentID: UInt64
        var storeID: String
        var title: String
        var artist: String
        var album: String
        var durationSec: Double
        var dateAdded: TimeInterval
        var discNumber: Int?
        var trackNumber: Int?
        var isCloudItem: Bool
    }

    /// 供单元测试与真机扫描共用的纯值歌单快照
    struct PlaylistRecord: Sendable {
        var persistentID: UInt64
        var name: String
        var author: String
        var descriptionText: String
        var isSmart: Bool
        var isFolder: Bool
        var tracks: [SongRecord]
    }

    struct SnapshotBuildResult: Sendable {
        var likedContainerId: String
        var usedFavoritePlaylist: Bool
        var likedTracks: [TrackItem]
        var createdPlaylists: [CatalogCard]
        var collectedPlaylists: [CatalogCard]
        var isComplete: Bool
        var isCapped: Bool
    }

    // MARK: - Authorization

    nonisolated static func currentAuthorizationState() -> AppleMusicLibraryAuthState {
        #if targetEnvironment(simulator)
        return .unavailable
        #else
        return mapAuthStatus(MPMediaLibrary.authorizationStatus())
        #endif
    }

    nonisolated static func requestAuthorization() async -> AppleMusicLibraryAuthState {
        #if targetEnvironment(simulator)
        return .unavailable
        #else
        let current = MPMediaLibrary.authorizationStatus()
        if current != .notDetermined {
            return mapAuthStatus(current)
        }
        let status = await withCheckedContinuation { (cont: CheckedContinuation<MPMediaLibraryAuthorizationStatus, Never>) in
            MPMediaLibrary.requestAuthorization { result in
                cont.resume(returning: result)
            }
        }
        return mapAuthStatus(status)
        #endif
    }

    #if !targetEnvironment(simulator)
    private nonisolated static func mapAuthStatus(_ status: MPMediaLibraryAuthorizationStatus) -> AppleMusicLibraryAuthState {
        switch status {
        case .authorized: return .authorized
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .restricted: return .restricted
        @unknown default: return .denied
        }
    }
    #endif

    // MARK: - Library & Playlist Snapshot

    func fetchLibrarySnapshot(maxTracks: Int? = nil) async throws -> SnapshotBuildResult {
        #if targetEnvironment(simulator)
        throw NSError(
            domain: "GlowMusic",
            code: 403,
            userInfo: [NSLocalizedDescriptionKey: "模拟器不支持读取系统 Apple Music 资料库，请在真机授权使用"]
        )
        #else
        let auth = Self.currentAuthorizationState()
        guard auth == .authorized else {
            throw NSError(
                domain: "GlowMusic",
                code: 401,
                userInfo: [NSLocalizedDescriptionKey: "请先开启 Apple Music 媒体资料库访问权限"]
            )
        }

        let limit = maxTracks.map { max(1, $0) }
        return await Task.detached(priority: .userInitiated) {
            let playlistCollections = (MPMediaQuery.playlists().collections as? [MPMediaPlaylist]) ?? []
            var playlistRecords: [PlaylistRecord] = []
            playlistRecords.reserveCapacity(playlistCollections.count)

            for pl in playlistCollections {
                let rawName = (pl.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let author = (pl.authorDisplayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let desc = (pl.descriptionText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let attrs = pl.playlistAttributes
                let isSmart = attrs.contains(.smart)
                let isFolder = (pl.value(forProperty: "isFolder") as? Bool) ?? false
                let items = pl.items
                    .filter { $0.mediaType.contains(.music) }
                    .map { Self.makeSongRecord(from: $0) }
                playlistRecords.append(PlaylistRecord(
                    persistentID: pl.persistentID,
                    name: rawName,
                    author: author,
                    descriptionText: desc,
                    isSmart: isSmart,
                    isFolder: isFolder,
                    tracks: items
                ))
            }

            let songItems = (MPMediaQuery.songs().items ?? [])
                .filter { $0.mediaType.contains(.music) }
                .map { Self.makeSongRecord(from: $0) }

            return Self.buildSnapshot(songs: songItems, playlists: playlistRecords, maxTracks: limit)
        }.value
        #endif
    }

    /// 读取单个 Apple Music 系统歌单的完整曲目列表（供「平台歌单」与 iPad 侧边栏点击进入详情页使用）
    func fetchPlaylistDetail(persistentIDString: String, titleHint: String = "") async throws -> CatalogDetail {
        #if targetEnvironment(simulator)
        throw NSError(
            domain: "GlowMusic",
            code: 403,
            userInfo: [NSLocalizedDescriptionKey: "模拟器不支持读取系统 Apple Music 歌单"]
        )
        #else
        let auth = Self.currentAuthorizationState()
        guard auth == .authorized else {
            throw NSError(
                domain: "GlowMusic",
                code: 401,
                userInfo: [NSLocalizedDescriptionKey: "请先开启 Apple Music 媒体资料库访问权限"]
            )
        }
        let cleaned = persistentIDString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let targetPid = UInt64(cleaned), targetPid != 0 else {
            throw NSError(
                domain: "GlowMusic",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "无效的 Apple Music 歌单标识"]
            )
        }

        let maybeDetail: CatalogDetail? = await Task.detached(priority: .userInitiated) {
            let query = MPMediaQuery.playlists()
            query.addFilterPredicate(MPMediaPropertyPredicate(
                value: NSNumber(value: targetPid),
                forProperty: MPMediaPlaylistPropertyPersistentID
            ))
            let matchedPlaylist = (query.collections as? [MPMediaPlaylist])?.first
                ?? ((MPMediaQuery.playlists().collections as? [MPMediaPlaylist])?.first { $0.persistentID == targetPid })
            guard let pl = matchedPlaylist else { return nil }

            let title = (pl.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle = title.isEmpty ? (titleHint.isEmpty ? "Apple Music 歌单" : titleHint) : title
            let author = (pl.authorDisplayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let desc = (pl.descriptionText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let tracks = pl.items
                .filter { $0.mediaType.contains(.music) }
                .map { Self.makeTrackItem(from: Self.makeSongRecord(from: $0)) }
            let subtitle = author.isEmpty
                ? "Apple Music · \(tracks.count) 首歌曲"
                : "\(author) · \(tracks.count) 首歌曲"

            return CatalogDetail(
                id: "\(pl.persistentID)",
                kind: "apple-library-playlist",
                backend: "apple_music",
                title: resolvedTitle,
                subtitle: subtitle,
                description: desc,
                artworkUrl: "am-pl-art://\(pl.persistentID)",
                tracks: tracks
            )
        }.value

        guard let detail = maybeDetail else {
            throw NSError(
                domain: "GlowMusic",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "未在系统音乐资料库中找到该歌单，可能已被删除或尚未同步"]
            )
        }
        return detail
        #endif
    }

    // MARK: - On-Demand Native Artwork Loader (`am-art://<songPID>` / `am-pl-art://<playlistPID>`)

    nonisolated static func loadNativeArtwork(urlString: String, maxPixelSize: Int) -> UIImage? {
        #if targetEnvironment(simulator)
        return nil
        #else
        guard MPMediaLibrary.authorizationStatus() == .authorized else { return nil }
        let clampedPx = CGFloat(max(96, min(1024, maxPixelSize)))
        let requestSize = CGSize(width: clampedPx, height: clampedPx)

        if urlString.hasPrefix("am-art://") {
            let pidStr = String(urlString.dropFirst("am-art://".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let pid = UInt64(pidStr), pid != 0 else { return nil }
            let query = MPMediaQuery.songs()
            query.addFilterPredicate(MPMediaPropertyPredicate(
                value: NSNumber(value: pid),
                forProperty: MPMediaItemPropertyPersistentID
            ))
            guard let item = query.items?.first,
                  let img = item.artwork?.image(at: requestSize) else {
                return nil
            }
            return img
        }

        if urlString.hasPrefix("am-pl-art://") {
            let pidStr = String(urlString.dropFirst("am-pl-art://".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let pid = UInt64(pidStr), pid != 0 else { return nil }
            let query = MPMediaQuery.playlists()
            query.addFilterPredicate(MPMediaPropertyPredicate(
                value: NSNumber(value: pid),
                forProperty: MPMediaPlaylistPropertyPersistentID
            ))
            guard let pl = (query.collections as? [MPMediaPlaylist])?.first else { return nil }
            if let customArt = pl.value(forProperty: MPMediaItemPropertyArtwork) as? MPMediaItemArtwork,
               let img = customArt.image(at: requestSize) {
                return img
            }
            if let repImg = pl.representativeItem?.artwork?.image(at: requestSize) {
                return repImg
            }
            for item in pl.items.prefix(6) {
                if let img = item.artwork?.image(at: requestSize) {
                    return img
                }
            }
            return nil
        }

        return nil
        #endif
    }

    // MARK: - Pure Testable Classification & Mapping

    private static let favoritePlaylistNames: Set<String> = [
        "喜爱歌曲",
        "喜愛歌曲",
        "favorite songs",
        "favourite songs",
        "お気に入りの曲",
        "즐겨찾는 노래",
        "canciones favoritas",
        "morceaux favoris",
        "lieblingstitel",
        "brani preferiti",
        "músicas favoritas",
    ]

    nonisolated static func isFavoriteSongsPlaylistName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return false }
        return favoritePlaylistNames.contains(trimmed)
    }

    nonisolated static func makeTrackItem(from record: SongRecord) -> TrackItem {
        let title = record.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = record.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let album = record.album.trimmingCharacters(in: .whitespacesAndNewlines)
        let pidStr = "\(record.persistentID)"
        let cleanStoreId = record.storeID.trimmingCharacters(in: .whitespacesAndNewlines)
        let validStoreId = (!cleanStoreId.isEmpty && cleanStoreId != "0" && cleanStoreId.allSatisfy(\.isNumber)) ? cleanStoreId : nil
        let appleUrl = validStoreId.map { "https://music.apple.com/song/\($0)?i=\($0)" }
        let artworkUrl = record.persistentID != 0 ? "am-art://\(pidStr)" : ""

        return TrackItem(
            id: "apple_music:\(pidStr)",
            rawId: pidStr,
            backend: "apple_music",
            title: title.isEmpty ? "未知歌曲" : title,
            artist: artist.isEmpty ? "未知艺人" : artist,
            album: album,
            durationSec: record.durationSec > 0 ? round(record.durationSec) : 0,
            artworkUrl: artworkUrl,
            appleMusicUrl: appleUrl,
            traits: ["lossless"],
            addedAt: record.dateAdded > 0 ? record.dateAdded : nil,
            discNumber: record.discNumber,
            trackNumber: record.trackNumber,
            origin: TrackOrigin(
                provider: "apple_music",
                namespace: validStoreId != nil ? "catalog_id" : "local",
                songID: validStoreId ?? pidStr,
                storefront: nil
            )
        )
    }

    nonisolated static func buildSnapshot(
        songs: [SongRecord],
        playlists: [PlaylistRecord],
        maxTracks: Int? = nil
    ) -> SnapshotBuildResult {
        let limit = maxTracks.map { max(1, $0) }

        // 1) 优先展示系统 Apple Music 全部资料库歌曲（按添加时间倒序，最新添加在最前）；
        //    仅当全部歌曲查询为空时，兜底回退到系统「喜爱歌曲」歌单
        let favCandidates = playlists.filter { !$0.isFolder && isFavoriteSongsPlaylistName($0.name) }
        let favoritePlaylist = favCandidates.first(where: { $0.isSmart && !$0.tracks.isEmpty })
            ?? favCandidates.first(where: { !$0.tracks.isEmpty })

        let likedContainerId: String
        let usedFavoritePlaylist: Bool
        let sourceLikedRecords: [SongRecord]

        if !songs.isEmpty {
            likedContainerId = allLibrarySongsContainerId
            usedFavoritePlaylist = false
            sourceLikedRecords = songs.sorted { lhs, rhs in
                if lhs.dateAdded != rhs.dateAdded {
                    return lhs.dateAdded > rhs.dateAdded
                }
                return lhs.persistentID > rhs.persistentID
            }
        } else if let fav = favoritePlaylist {
            likedContainerId = "\(favoritePlaylistContainerPrefix)\(fav.persistentID)"
            usedFavoritePlaylist = true
            sourceLikedRecords = fav.tracks
        } else {
            likedContainerId = allLibrarySongsContainerId
            usedFavoritePlaylist = false
            sourceLikedRecords = []
        }

        let totalLikedCount = sourceLikedRecords.count
        let capped = limit.map { totalLikedCount > $0 } ?? false
        let likedTracks: [TrackItem]
        if let limit {
            likedTracks = sourceLikedRecords.prefix(limit).map { makeTrackItem(from: $0) }
        } else {
            likedTracks = sourceLikedRecords.map { makeTrackItem(from: $0) }
        }

        // 2) 拆分自建/智能歌单（保留「喜爱歌曲」方便在歌单中随时查看）与订阅/收藏歌单，过滤文件夹与空占位歌单
        var created: [CatalogCard] = []
        var collected: [CatalogCard] = []
        var seenPlaylistIds = Set<UInt64>()

        for pl in playlists {
            guard pl.persistentID != 0, !pl.isFolder else { continue }
            guard seenPlaylistIds.insert(pl.persistentID).inserted else { continue }
            if usedFavoritePlaylist, let fav = favoritePlaylist, fav.persistentID == pl.persistentID {
                continue
            }
            let title = pl.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            // 过滤空智能歌单与空占位歌单
            if pl.tracks.isEmpty { continue }

            let count = pl.tracks.count
            let author = pl.author.trimmingCharacters(in: .whitespacesAndNewlines)
            let isSubscribedOrCurated = !author.isEmpty && !pl.isSmart
            let subtitle = author.isEmpty
                ? "\(count) 首 · Apple Music 歌单"
                : "\(author) · \(count) 首"
            let badge = isSubscribedOrCurated ? "收藏" : (pl.isSmart ? "智能" : "自建")
            let card = CatalogCard(
                id: "\(pl.persistentID)",
                kind: "apple-library-playlist",
                backend: "apple_music",
                title: title,
                subtitle: subtitle,
                description: pl.descriptionText.isEmpty ? nil : pl.descriptionText,
                badge: badge,
                artworkUrl: "am-pl-art://\(pl.persistentID)",
                trackCount: count,
                appleMusicUrl: nil
            )
            if isSubscribedOrCurated {
                collected.append(card)
            } else {
                created.append(card)
            }
        }

        return SnapshotBuildResult(
            likedContainerId: likedContainerId,
            usedFavoritePlaylist: usedFavoritePlaylist,
            likedTracks: likedTracks,
            createdPlaylists: created,
            collectedPlaylists: collected,
            isComplete: !capped,
            isCapped: capped
        )
    }

    #if !targetEnvironment(simulator)
    private nonisolated static func makeSongRecord(from item: MPMediaItem) -> SongRecord {
        let disc = item.discNumber > 0 ? item.discNumber : nil
        let trackNum = item.albumTrackNumber > 0 ? item.albumTrackNumber : nil
        return SongRecord(
            persistentID: item.persistentID,
            storeID: item.playbackStoreID,
            title: item.title ?? "",
            artist: item.artist ?? item.albumArtist ?? "",
            album: item.albumTitle ?? "",
            durationSec: item.playbackDuration,
            dateAdded: item.dateAdded.timeIntervalSince1970,
            discNumber: disc,
            trackNumber: trackNum,
            isCloudItem: item.isCloudItem
        )
    }
    #endif
}
