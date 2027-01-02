import Foundation
import SwiftUI

/// 应用底部四个原生 Liquid Glass 标签页
enum AppTab: String, CaseIterable, Hashable {
    case home
    case tuning
    case library
    case search

    var title: String {
        switch self {
        case .home: return "主页"
        case .tuning: return "调参"
        case .library: return "资料库"
        case .search: return "搜索"
        }
    }

    var systemImage: String {
        switch self {
        case .home: return "house.fill"
        case .tuning: return "slider.horizontal.3"
        case .library: return "music.note.square.stack.fill"
        case .search: return "magnifyingglass"
        }
    }
}

enum MusicBackend: String, Codable, CaseIterable, Identifiable {
    case smtc
    case netease
    case qq

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .smtc: return "Apple Music 联动"
        case .netease: return "网易云音乐"
        case .qq: return "QQ 音乐"
        }
    }
}

enum SearchSourceFilter: String, Codable, CaseIterable, Identifiable, Sendable {
    case all
    case netease
    case qq
    case kugou
    case itunes

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return "全平台"
        case .netease: return "网易云"
        case .qq: return "QQ 音乐"
        case .kugou: return "酷狗概念版"
        case .itunes: return "Apple Music"
        }
    }

    static let concretePlatforms: [SearchSourceFilter] = [.netease, .qq, .kugou, .itunes]
}

/// 目录搜索请求的实体范围：按界面真实消费字段精确裁剪请求数，避免为未展示的专辑/歌单拖慢首屏
enum SearchEntityScope: String, Hashable, Sendable {
    case all
    case songsAndArtists
    case songsOnly

    var includesSongs: Bool { true }
    var includesArtists: Bool { self == .all || self == .songsAndArtists }
    var includesAlbums: Bool { self == .all }
    var includesPlaylists: Bool { self == .all }
}

enum StorefrontCode: String, Codable, CaseIterable, Identifiable {
    case us, cn, hk, tw, jp, kr, gb, sg

    var id: String { rawValue }

    var label: String {
        switch self {
        case .us: return "US 美区"
        case .cn: return "CN 国区"
        case .hk: return "HK 港区"
        case .tw: return "TW 台区"
        case .jp: return "JP 日区"
        case .kr: return "KR 韩区"
        case .gb: return "GB 英区"
        case .sg: return "SG 新加坡"
        }
    }
}

enum LyricSourcePref: String, Codable, CaseIterable, Identifiable {
    case auto
    case ttml
    case qq
    case kugou
    case netease
    case soda
    case lrclib

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "自动最优"
        case .ttml: return "TTML 精校逐字"
        case .qq: return "QQ 音乐 QRC"
        case .kugou: return "酷狗 KRC"
        case .netease: return "网易云 YRC"
        case .soda: return "汽水音乐"
        case .lrclib: return "LRCLIB"
        }
    }

    var shortLabel: String {
        switch self {
        case .auto: return "自动"
        case .ttml: return "TTML"
        case .qq: return "QQ"
        case .kugou: return "酷狗"
        case .netease: return "网易云"
        case .soda: return "汽水"
        case .lrclib: return "LRC"
        }
    }

    /// 单曲播放页菜单可选的具体词源（不含「自动最优」，由实际命中的词源自动打勾）
    static var manualCases: [LyricSourcePref] {
        [.ttml, .qq, .kugou, .netease, .soda, .lrclib]
    }

    /// 将多源歌词引擎返回的 sourceId / source 文案映射为对应具体词源
    static func fromMatched(sourceId: String?, sourceLabel: String?) -> LyricSourcePref? {
        if let rawId = sourceId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !rawId.isEmpty {
            switch rawId {
            case "ttml", "amll", "amll-ttml", "amll_ttml", "lunabeat", "am-lyrics", "am_lyrics", "apple", "apple_music":
                return .ttml
            case "qq", "qqmusic", "qrc":
                return .qq
            case "kugou", "kg", "krc":
                return .kugou
            case "netease", "ne", "ncm", "yrc":
                return .netease
            case "soda", "qishui":
                return .soda
            case "lrclib":
                return .lrclib
            default:
                if let exact = LyricSourcePref(rawValue: rawId), exact != .auto {
                    return exact
                }
            }
        }
        if let label = sourceLabel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !label.isEmpty {
            if label.contains("ttml") || label.contains("lunabeat") || label.contains("am-lyrics") || label.contains("amll") {
                return .ttml
            }
            if label.contains("qq") || label.contains("qrc") {
                return .qq
            }
            if label.contains("酷狗") || label.contains("kugou") || label.contains("krc") {
                return .kugou
            }
            if label.contains("网易云") || label.contains("netease") || label.contains("yrc") {
                return .netease
            }
            if label.contains("汽水") || label.contains("soda") {
                return .soda
            }
            if label.contains("lrclib") {
                return .lrclib
            }
        }
        return nil
    }
}

enum LyricEngineMode: String, Codable, CaseIterable, Identifiable {
    case auto
    case nativeFirst
    case bridgeOnly

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "智能路由 (离线自动直连)"
        case .nativeFirst: return "手机原生直连优先"
        case .bridgeOnly: return "仅使用 Bridge 服务"
        }
    }
}

/// 单曲繁简字体显示模式（按曲目独立记忆，作用于歌词、翻译与歌名/歌手展示，不破坏 TTML 时间轴与搜词元数据）
enum ChineseScriptMode: String, Codable, CaseIterable, Identifiable {
    case original
    case simplified
    case traditional

    var id: String { rawValue }

    var label: String {
        switch self {
        case .original: return "保持原样"
        case .simplified: return "转为简体中文"
        case .traditional: return "转为繁体中文"
        }
    }

    var shortLabel: String {
        switch self {
        case .original: return "原样"
        case .simplified: return "简体"
        case .traditional: return "繁体"
        }
    }
}

/// 自动识别当前曲目默认歌词的中文繁简形态
enum DetectedChineseScript: Equatable {
    case simplified
    case traditional
    case none
}

/// 歌词舞台渲染后端：默认原生 Swift + Metal 120Hz（ProMotion 满帧、零 WebKit 进程发热），保留 WebGL2 作同曲 A/B 对比
enum StageRendererBackend: String, Codable, CaseIterable, Identifiable {
    case metal
    case webgl2

    var id: String { rawValue }

    var label: String {
        switch self {
        case .metal: return "原生 Metal 120Hz (推荐)"
        case .webgl2: return "WebGL2 兼容引擎 (60Hz)"
        }
    }

    var summary: String {
        switch self {
        case .metal:
            return "纯 Swift + Metal 原生渲染，解锁 ProMotion 120Hz 丝滑滑词与逐字扫光，彻底免除 WKWebView 跨进程开销与发热。"
        case .webgl2:
            return "原版离线 WebGL2 舞台（受 iOS WebKit 限制锁定 60Hz），仅用于同曲画质与动效 A/B 对比。"
        }
    }
}

/// 歌词舞台性能与温控档位（Metal 模式下支持 120Hz ProMotion，暂停静置自动降帧至 10fps）
enum StageRenderProfile: String, Codable, CaseIterable, Identifiable {
    case balanced
    case cool
    case ultra

    var id: String { rawValue }

    var label: String {
        switch self {
        case .balanced: return "均衡流畅 (推荐)"
        case .cool: return "超凉续航"
        case .ultra: return "原画极清"
        }
    }

    var summary: String {
        switch self {
        case .balanced:
            return "Metal：2× 高清 · 120Hz ProMotion 满帧滑词与播放（暂停自动降帧至 10fps）；WebGL2：1.75× · 60fps"
        case .cool:
            return "Metal：1.5× 轻量 · 60Hz 播放（手指滑词瞬时升至 120Hz），极致凉爽省电；WebGL2：1.35× · 40fps"
        case .ultra:
            return "Metal：3× 原生满血视网膜分辨率 · 120Hz 全程极清；WebGL2：2.5× · 60fps"
        }
    }

    var dprCap: Double {
        switch self {
        case .balanced: return 1.75
        case .cool: return 1.35
        case .ultra: return 2.50
        }
    }

    var activeFps: Int {
        switch self {
        case .balanced: return 60
        case .cool: return 40
        case .ultra: return 60
        }
    }

    var idleFps: Int {
        switch self {
        case .balanced: return 10
        case .cool: return 8
        case .ultra: return 15
        }
    }
}

enum NetEaseQuality: String, Codable, CaseIterable, Identifiable {
    case standard, exhigh, lossless, hires

    var id: String { rawValue }

    var label: String {
        switch self {
        case .standard: return "标准 128k"
        case .exhigh: return "极高 320k"
        case .lossless: return "无损 FLAC"
        case .hires: return "Hi-Res"
        }
    }
}

enum QQQuality: String, Codable, CaseIterable, Identifiable {
    case m4a
    case mp3_128
    case mp3_320
    case flac

    var id: String { rawValue }

    var label: String {
        switch self {
        case .m4a: return "标准 M4A"
        case .mp3_128: return "标准 128k"
        case .mp3_320: return "HQ 320k"
        case .flac: return "SQ 无损 FLAC"
        }
    }
}

enum KugouQuality: String, Codable, CaseIterable, Identifiable {
    case mp3_128
    case mp3_320
    case flac

    var id: String { rawValue }

    var label: String {
        switch self {
        case .mp3_128: return "标准 128k"
        case .mp3_320: return "HQ 320k"
        case .flac: return "SQ 无损 FLAC"
        }
    }
}

enum RepeatMode: String, Codable, CaseIterable {
    case off
    case all
    case one

    var next: RepeatMode {
        switch self {
        case .off: return .all
        case .all: return .one
        case .one: return .off
        }
    }

    var systemImage: String {
        switch self {
        case .off, .all: return "repeat"
        case .one: return "repeat.1"
        }
    }
}

enum LyricFormat: String, Codable {
    case ttml
    case yrc
    case lrc
}

/// 固定来源曲目身份：无论播放时如何跨平台容灾换源、换词或补全资料，远端收藏写入永远绑定此原始身份
struct TrackOrigin: Codable, Hashable, Sendable {
    var provider: String       // "netease" | "qq" | "kugou" | "itunes" | "apple_music" | "smtc" | "local"
    var namespace: String      // "song_id" | "song_mid" | "hash" | "catalog_id" | "local"
    var songID: String         // 平台原始 ID（一律字符串持久化）
    var storefront: String?    // 商店地区（仅 Apple/iTunes 有效）

    var strictKey: String {
        let sf = (storefront ?? "").lowercased()
        return "\(provider.lowercased()):\(namespace.lowercased()):\(sf):\(songID)"
    }

    /// 是否具备可安全提交到远端平台的严格歌曲 ID（排除本地、演示、smtc 组合键与 itunes 前缀）
    var isStrictRemoteWritable: Bool {
        let sid = songID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sid.isEmpty else { return false }
        let lowerSid = sid.lowercased()
        if lowerSid.hasPrefix("itunes:") || lowerSid.hasPrefix("smtc:") || lowerSid.hasPrefix("demo:") || lowerSid.hasPrefix("local:") {
            return false
        }
        switch provider.lowercased() {
        case "netease":
            return namespace == "song_id" && sid.allSatisfy(\.isNumber)
        case "qq":
            return (namespace == "song_mid" || namespace == "song_id") && !sid.contains("|") && !sid.contains(":")
        case "kugou":
            return namespace == "hash" && sid.count >= 16 && !sid.contains("|") && !sid.contains(":")
        default:
            return false
        }
    }
}

/// 统一曲目模型，兼容搜索、榜单、Apple Music 联动、本地演示与资料库备份
struct TrackItem: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var rawId: String
    var mediaMid: String?
    var qqSongId: String?
    var backend: String // "netease" | "qq" | "kugou" | "itunes" | "smtc" | "local" | "apple_music"
    var title: String
    var artist: String
    var album: String
    var durationSec: Double
    var artworkUrl: String
    var previewUrl: String?
    var appleMusicUrl: String?
    var trackViewUrl: String?
    var traits: [String]?
    var key: String?
    var addedAt: Double?
    var playedAt: Double?

    /// 艺人 / 专辑关联与多碟曲序（全可选，完全向后兼容旧版备份 JSON）
    var artistId: String?
    var albumId: String?
    var discNumber: Int?
    var trackNumber: Int?
    var isrc: String?
    /// 固定来源引用（不随播放换源、换词或资料补全而改变）
    var origin: TrackOrigin?
    /// 酷狗歌单条目 fileid（删除歌单内条目时使用）
    var kugouFileId: String?
    /// 曲目在原平台是否可播（nil 默认为 true，false 表示歌单中的灰歌/下架占位）
    var isPlayable: Bool?

    /// 酷狗概念版高品/无损文件哈希与专辑/混音标识
    var kugouHqHash: String?
    var kugouSqHash: String?
    var kugouAlbumId: String?
    var kugouAlbumAudioId: String?

    /// 离线内嵌歌词（供演示曲或本地导入使用）
    var inlineLyricFormat: LyricFormat?
    var inlineLyricContent: String?
    var inlineTranslationLrc: String?
    /// 供 Codex 手动特效匹配使用的原始 Windows 曲目键
    var manualGlowTrackKey: String?

    /// 解析当前曲目固定的原始来源身份
    var resolvedOrigin: TrackOrigin {
        if let origin, !origin.songID.isEmpty {
            return origin
        }
        let b = backend.lowercased()
        let cleanedRaw = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
        switch b {
        case "netease":
            let sid = cleanedRaw.replacingOccurrences(of: #"^(?:ne-song:|ne:|netease:)"#, with: "", options: [.regularExpression, .caseInsensitive])
            return TrackOrigin(provider: "netease", namespace: "song_id", songID: sid, storefront: nil)
        case "qq":
            let mid = cleanedRaw.replacingOccurrences(of: #"^(?:qq-song:|qq:)"#, with: "", options: [.regularExpression, .caseInsensitive])
            return TrackOrigin(provider: "qq", namespace: "song_mid", songID: mid, storefront: nil)
        case "kugou":
            let hash = cleanedRaw.replacingOccurrences(of: #"^kugou:"#, with: "", options: [.regularExpression, .caseInsensitive]).lowercased()
            return TrackOrigin(provider: "kugou", namespace: "hash", songID: hash, storefront: nil)
        case "itunes", "apple_music":
            let cid = cleanedRaw.replacingOccurrences(of: #"^(?:itunes:|apple:|am:)"#, with: "", options: [.regularExpression, .caseInsensitive])
            let ns = (cid.allSatisfy(\.isNumber) && !cid.isEmpty) ? "catalog_id" : "local"
            return TrackOrigin(provider: b, namespace: ns, songID: cid, storefront: nil)
        default:
            return TrackOrigin(provider: b, namespace: "local", songID: canonicalKey, storefront: nil)
        }
    }

    var canonicalKey: String {
        if let k = key, !k.isEmpty { return k }
        if !id.isEmpty { return id }
        return "\(backend):\(title.lowercased())|\(artist.lowercased())"
    }

    var normalizedMatchKey: String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let a = artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(t)|\(a)"
    }

    var backendBadge: String {
        switch backend {
        case "netease": return "网易云"
        case "qq": return "QQ"
        case "kugou": return "酷狗概念版"
        case "itunes", "smtc", "apple_music": return "Apple Music"
        case "local": return "演示"
        default: return backend.uppercased()
        }
    }

    init(
        id: String,
        rawId: String = "",
        mediaMid: String? = nil,
        qqSongId: String? = nil,
        backend: String = "local",
        title: String,
        artist: String,
        album: String = "",
        durationSec: Double = 0,
        artworkUrl: String = "",
        previewUrl: String? = nil,
        appleMusicUrl: String? = nil,
        trackViewUrl: String? = nil,
        traits: [String]? = nil,
        key: String? = nil,
        addedAt: Double? = nil,
        playedAt: Double? = nil,
        artistId: String? = nil,
        albumId: String? = nil,
        discNumber: Int? = nil,
        trackNumber: Int? = nil,
        isrc: String? = nil,
        origin: TrackOrigin? = nil,
        kugouFileId: String? = nil,
        isPlayable: Bool? = nil,
        kugouHqHash: String? = nil,
        kugouSqHash: String? = nil,
        kugouAlbumId: String? = nil,
        kugouAlbumAudioId: String? = nil,
        inlineLyricFormat: LyricFormat? = nil,
        inlineLyricContent: String? = nil,
        inlineTranslationLrc: String? = nil,
        manualGlowTrackKey: String? = nil
    ) {
        self.id = id
        self.rawId = rawId.isEmpty ? id : rawId
        self.mediaMid = mediaMid
        self.qqSongId = qqSongId
        self.backend = backend
        self.title = title
        self.artist = artist
        self.album = album
        self.durationSec = durationSec
        self.artworkUrl = artworkUrl
        self.previewUrl = previewUrl
        self.appleMusicUrl = appleMusicUrl
        self.trackViewUrl = trackViewUrl
        self.traits = traits
        self.key = key
        self.addedAt = addedAt
        self.playedAt = playedAt
        self.artistId = artistId
        self.albumId = albumId
        self.discNumber = discNumber
        self.trackNumber = trackNumber
        self.isrc = isrc
        self.origin = origin
        self.kugouFileId = kugouFileId
        self.isPlayable = isPlayable
        self.kugouHqHash = kugouHqHash
        self.kugouSqHash = kugouSqHash
        self.kugouAlbumId = kugouAlbumId
        self.kugouAlbumAudioId = kugouAlbumAudioId
        self.inlineLyricFormat = inlineLyricFormat
        self.inlineLyricContent = inlineLyricContent
        self.inlineTranslationLrc = inlineTranslationLrc
        self.manualGlowTrackKey = manualGlowTrackKey
    }

    enum CodingKeys: String, CodingKey {
        case id, rawId, mediaMid, qqSongId, backend, title, artist, album
        case durationSec, artworkUrl, previewUrl, appleMusicUrl, trackViewUrl
        case traits, key, addedAt, playedAt
        case artistId, albumId, discNumber, trackNumber, isrc, origin, kugouFileId, isPlayable
        case kugouHqHash, kugouSqHash, kugouAlbumId, kugouAlbumAudioId
        case inlineLyricFormat, inlineLyricContent, inlineTranslationLrc, manualGlowTrackKey
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        rawId = try c.decodeIfPresent(String.self, forKey: .rawId) ?? id
        mediaMid = try c.decodeIfPresent(String.self, forKey: .mediaMid)
        qqSongId = try c.decodeIfPresent(String.self, forKey: .qqSongId)
        backend = try c.decodeIfPresent(String.self, forKey: .backend) ?? "netease"
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "未知歌曲"
        artist = try c.decodeIfPresent(String.self, forKey: .artist) ?? "未知艺人"
        album = try c.decodeIfPresent(String.self, forKey: .album) ?? ""
        durationSec = try c.decodeIfPresent(Double.self, forKey: .durationSec) ?? 0
        artworkUrl = try c.decodeIfPresent(String.self, forKey: .artworkUrl) ?? ""
        previewUrl = try c.decodeIfPresent(String.self, forKey: .previewUrl)
        appleMusicUrl = try c.decodeIfPresent(String.self, forKey: .appleMusicUrl)
        trackViewUrl = try c.decodeIfPresent(String.self, forKey: .trackViewUrl)
        traits = try c.decodeIfPresent([String].self, forKey: .traits)
        key = try c.decodeIfPresent(String.self, forKey: .key)
        addedAt = try c.decodeIfPresent(Double.self, forKey: .addedAt)
        playedAt = try c.decodeIfPresent(Double.self, forKey: .playedAt)
        artistId = try c.decodeIfPresent(String.self, forKey: .artistId)
        albumId = try c.decodeIfPresent(String.self, forKey: .albumId)
        discNumber = try c.decodeIfPresent(Int.self, forKey: .discNumber)
        trackNumber = try c.decodeIfPresent(Int.self, forKey: .trackNumber)
        isrc = try c.decodeIfPresent(String.self, forKey: .isrc)
        origin = try c.decodeIfPresent(TrackOrigin.self, forKey: .origin)
        kugouFileId = try c.decodeIfPresent(String.self, forKey: .kugouFileId)
        isPlayable = try c.decodeIfPresent(Bool.self, forKey: .isPlayable)
        kugouHqHash = try c.decodeIfPresent(String.self, forKey: .kugouHqHash)
        kugouSqHash = try c.decodeIfPresent(String.self, forKey: .kugouSqHash)
        kugouAlbumId = try c.decodeIfPresent(String.self, forKey: .kugouAlbumId)
        kugouAlbumAudioId = try c.decodeIfPresent(String.self, forKey: .kugouAlbumAudioId)
        inlineLyricFormat = try c.decodeIfPresent(LyricFormat.self, forKey: .inlineLyricFormat)
        inlineLyricContent = try c.decodeIfPresent(String.self, forKey: .inlineLyricContent)
        inlineTranslationLrc = try c.decodeIfPresent(String.self, forKey: .inlineTranslationLrc)
        manualGlowTrackKey = try c.decodeIfPresent(String.self, forKey: .manualGlowTrackKey)
    }
}

struct CatalogCard: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var kind: String
    var backend: String
    var title: String
    var subtitle: String
    var description: String?
    var badge: String?
    var artworkUrl: String
    var trackCount: Int?
    var appleMusicUrl: String?
    var releaseDate: String?
    var releaseYear: String?
    var artistId: String?

    var compositeKey: String { "\(backend):\(kind):\(id)" }
}

/// 沉浸式艺人主页完整资料模型（对应艺人主页与艺人简介弹窗）
struct ArtistProfile: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var backend: String
    var name: String
    var artworkUrl: String
    var originPlace: String?
    var birthDate: String?
    var genre: String?
    var biography: String?
    var latestRelease: CatalogCard?
    var topSongs: [TrackItem]
    var essentialAlbums: [CatalogCard]
    var albums: [CatalogCard]
    var singlesAndEPs: [CatalogCard]

    var hasBioInfo: Bool {
        let hasText = !(biography ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasMeta = !(originPlace ?? "").isEmpty || !(birthDate ?? "").isEmpty || !(genre ?? "").isEmpty
        return hasText || hasMeta
    }

    func toCatalogDetail() -> CatalogDetail {
        CatalogDetail(
            id: id,
            kind: "\(backend)-artist",
            backend: backend,
            title: name,
            subtitle: topSongs.isEmpty ? "艺人" : "\(topSongs.count) 首热门歌曲",
            description: biography ?? "",
            artworkUrl: artworkUrl,
            tracks: topSongs
        )
    }
}

/// 沉浸式专辑详情页完整资料模型（保留多碟与原始曲序）
struct AlbumProfile: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var backend: String
    var title: String
    var artist: String
    var artistId: String?
    var artworkUrl: String
    var genre: String?
    var releaseYear: String?
    var releaseDate: String?
    var recordLabel: String?
    var copyright: String?
    var editorialNotes: String?
    var isLossless: Bool
    var isHiRes: Bool
    var trackCount: Int
    var tracks: [TrackItem]

    func toCatalogDetail() -> CatalogDetail {
        CatalogDetail(
            id: id,
            kind: "\(backend)-album",
            backend: backend,
            title: title,
            subtitle: artist,
            description: editorialNotes ?? "",
            artworkUrl: artworkUrl,
            tracks: tracks
        )
    }
}

/// 跨 Tab / 播放页「前往艺人 / 前往专辑」及艺人全集网格统一值驱动路由
enum CatalogRouteTarget: Hashable, Identifiable {
    case artist(backend: String, id: String, name: String, artworkUrl: String)
    case album(backend: String, id: String, title: String, artist: String, artworkUrl: String)
    case artistAlbumGrid(title: String, artistName: String, albums: [CatalogCard])
    case catalog(CatalogCard)

    var id: String {
        switch self {
        case .artist(let b, let id, let name, _): return "artist|\(b)|\(id)|\(name)"
        case .album(let b, let id, let title, let artist, _): return "album|\(b)|\(id)|\(title)|\(artist)"
        case .artistAlbumGrid(let title, let artistName, let albums): return "grid|\(artistName)|\(title)|\(albums.count)"
        case .catalog(let card): return "catalog|\(card.compositeKey)"
        }
    }
}

struct CatalogShelf: Codable, Identifiable {
    var id: String
    var title: String
    var subtitle: String?
    var layout: String
    var items: [CatalogCard]?
    var tracks: [TrackItem]?
}

struct CatalogHomeResponse: Codable {
    var backend: String?
    var shelves: [CatalogShelf]?
}

struct CatalogDetail: Codable, Identifiable {
    var id: String
    var kind: String
    var backend: String
    var title: String
    var subtitle: String
    var description: String
    var artworkUrl: String
    var tracks: [TrackItem]

    enum CodingKeys: String, CodingKey {
        case id, kind, backend, title, subtitle, description, artworkUrl, tracks
    }

    init(
        id: String,
        kind: String,
        backend: String,
        title: String,
        subtitle: String,
        description: String,
        artworkUrl: String,
        tracks: [TrackItem]
    ) {
        self.id = id
        self.kind = kind
        self.backend = backend
        self.title = title
        self.subtitle = subtitle
        self.description = description
        self.artworkUrl = artworkUrl
        self.tracks = tracks
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        backend = try c.decodeIfPresent(String.self, forKey: .backend) ?? "netease"
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle) ?? ""
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        artworkUrl = try c.decodeIfPresent(String.self, forKey: .artworkUrl) ?? ""
        tracks = try c.decodeIfPresent([TrackItem].self, forKey: .tracks) ?? []
    }
}

struct CatalogSearchBucket: Codable, Sendable {
    var songs: [TrackItem]?
    var playlists: [CatalogCard]?
    var albums: [CatalogCard]?
    var artists: [CatalogCard]?

    var isEmpty: Bool {
        (songs?.isEmpty ?? true)
            && (playlists?.isEmpty ?? true)
            && (albums?.isEmpty ?? true)
            && (artists?.isEmpty ?? true)
    }
}

/// 单平台流式搜索增量结果：明确区分「确认无匹配」与「网络/服务失败」，便于渐进渲染与精准报错重试
struct CatalogSearchSourceUpdate: Sendable {
    var platform: SearchSourceFilter
    var bucket: CatalogSearchBucket
    var succeeded: Bool
    var errorMessage: String?
}

struct CatalogSearchPlatformBuckets: Codable, Sendable {
    var netease: CatalogSearchBucket?
    var qq: CatalogSearchBucket?
    var kugou: CatalogSearchBucket?
    var itunes: CatalogSearchBucket?
}

struct CatalogSearchResult: Codable, Sendable {
    var backend: String?
    var songs: [TrackItem]
    var playlists: [CatalogCard]
    var albums: [CatalogCard]
    var artists: [CatalogCard]
    var byPlatform: CatalogSearchPlatformBuckets?

    enum CodingKeys: String, CodingKey {
        case backend, songs, playlists, albums, artists, byPlatform
    }

    init(
        backend: String? = "all",
        songs: [TrackItem] = [],
        playlists: [CatalogCard] = [],
        albums: [CatalogCard] = [],
        artists: [CatalogCard] = [],
        byPlatform: CatalogSearchPlatformBuckets? = nil
    ) {
        self.backend = backend
        self.songs = songs
        self.playlists = playlists
        self.albums = albums
        self.artists = artists
        self.byPlatform = byPlatform
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        backend = try c.decodeIfPresent(String.self, forKey: .backend)
        songs = try c.decodeIfPresent([TrackItem].self, forKey: .songs) ?? []
        playlists = try c.decodeIfPresent([CatalogCard].self, forKey: .playlists) ?? []
        albums = try c.decodeIfPresent([CatalogCard].self, forKey: .albums) ?? []
        artists = try c.decodeIfPresent([CatalogCard].self, forKey: .artists) ?? []
        byPlatform = try c.decodeIfPresent(CatalogSearchPlatformBuckets.self, forKey: .byPlatform)
    }
}

struct ResolvedStreamInfo: Codable {
    var ok: Bool
    var audioUrl: String?
    var qualityLabel: String?
    var bitrateKbps: Int?
    var ext: String?
    var isTrial: Bool?
    var fallbackUsed: Bool?
    var resolvedBackend: String?
    var resolvedId: String?
    var fallbackReason: String?
    var error: String?
}

struct AutoLyricsResponse: Codable {
    var found: Bool
    var fromCache: Bool?
    var source: String?
    var sourceId: String?
    var sourcePref: String?
    var format: LyricFormat?
    var syllableSynced: Bool?
    var translationBackfilled: Bool?
    /// 翻译补全状态（"available" / "unavailable" / "failed" / "notNeeded"）与重试窗口时间戳 (F28)
    var translationStatus: String?
    var translationAttemptedAt: Double?
    var translationRetryAfter: Double?
    var instrumental: Bool?
    var content: String?
    var translationLrc: String?
    var matchedTitle: String?
    var matchedArtist: String?
    var reason: String?
}

struct BridgeAppSettings: Codable {
    var activeBackend: MusicBackend
    var storefront: StorefrontCode
    var lyricSourcePref: LyricSourcePref
    var autoBackfillTranslation: Bool
    var smtcLyricOffsetSec: Double
    var playbackVolume: Double
    var playbackMuted: Bool
    var neteaseQuality: NetEaseQuality
    var qqQuality: QQQuality
    var hasNeteaseCookie: Bool
    var hasQqCookie: Bool

    static let `default` = BridgeAppSettings(
        activeBackend: .smtc,
        storefront: .us,
        lyricSourcePref: .auto,
        autoBackfillTranslation: true,
        smtcLyricOffsetSec: 0,
        playbackVolume: 0.85,
        playbackMuted: false,
        neteaseQuality: .lossless,
        qqQuality: .mp3_320,
        hasNeteaseCookie: false,
        hasQqCookie: false
    )

    init(
        activeBackend: MusicBackend,
        storefront: StorefrontCode,
        lyricSourcePref: LyricSourcePref,
        autoBackfillTranslation: Bool,
        smtcLyricOffsetSec: Double,
        playbackVolume: Double,
        playbackMuted: Bool,
        neteaseQuality: NetEaseQuality,
        qqQuality: QQQuality,
        hasNeteaseCookie: Bool,
        hasQqCookie: Bool
    ) {
        self.activeBackend = activeBackend
        self.storefront = storefront
        self.lyricSourcePref = lyricSourcePref
        self.autoBackfillTranslation = autoBackfillTranslation
        self.smtcLyricOffsetSec = smtcLyricOffsetSec
        self.playbackVolume = playbackVolume
        self.playbackMuted = playbackMuted
        self.neteaseQuality = neteaseQuality
        self.qqQuality = qqQuality
        self.hasNeteaseCookie = hasNeteaseCookie
        self.hasQqCookie = hasQqCookie
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        activeBackend = (try? c.decode(MusicBackend.self, forKey: .activeBackend)) ?? .smtc
        storefront = (try? c.decode(StorefrontCode.self, forKey: .storefront)) ?? .us
        lyricSourcePref = (try? c.decode(LyricSourcePref.self, forKey: .lyricSourcePref)) ?? .auto
        autoBackfillTranslation = try c.decodeIfPresent(Bool.self, forKey: .autoBackfillTranslation) ?? true
        smtcLyricOffsetSec = try c.decodeIfPresent(Double.self, forKey: .smtcLyricOffsetSec) ?? 0
        playbackVolume = try c.decodeIfPresent(Double.self, forKey: .playbackVolume) ?? 0.85
        playbackMuted = try c.decodeIfPresent(Bool.self, forKey: .playbackMuted) ?? false
        neteaseQuality = (try? c.decode(NetEaseQuality.self, forKey: .neteaseQuality)) ?? .lossless
        qqQuality = (try? c.decode(QQQuality.self, forKey: .qqQuality)) ?? .mp3_320
        hasNeteaseCookie = try c.decodeIfPresent(Bool.self, forKey: .hasNeteaseCookie) ?? false
        hasQqCookie = try c.decodeIfPresent(Bool.self, forKey: .hasQqCookie) ?? false
    }
}

struct NetEaseAccountInfo: Codable {
    var loggedIn: Bool
    var uid: Int
    var nickname: String
    var avatarUrl: String
    var isVip: Bool
    var vipLabel: String
    var message: String

    static let empty = NetEaseAccountInfo(
        loggedIn: false, uid: 0, nickname: "", avatarUrl: "",
        isVip: false, vipLabel: "", message: "未登录网易云账号"
    )
}

struct QQAccountInfo: Codable {
    var loggedIn: Bool
    var uin: String
    var nickname: String
    var avatarUrl: String
    var hasKey: Bool
    var message: String

    static let empty = QQAccountInfo(
        loggedIn: false, uin: "", nickname: "", avatarUrl: "",
        hasKey: false, message: "未登录 QQ 音乐账号"
    )
}

struct KugouAccountInfo: Codable {
    var loggedIn: Bool
    var userid: String
    var nickname: String
    var avatarUrl: String
    var isVip: Bool
    var vipLabel: String
    var message: String

    static let empty = KugouAccountInfo(
        loggedIn: false, userid: "", nickname: "", avatarUrl: "",
        isVip: false, vipLabel: "", message: "未登录酷狗概念版账号"
    )
}

struct AccountsState: Codable {
    var netease: NetEaseAccountInfo
    var qq: QQAccountInfo
    var kugou: KugouAccountInfo

    static let empty = AccountsState(netease: .empty, qq: .empty, kugou: .empty)

    init(netease: NetEaseAccountInfo, qq: QQAccountInfo, kugou: KugouAccountInfo = .empty) {
        self.netease = netease
        self.qq = qq
        self.kugou = kugou
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        netease = (try? c.decode(NetEaseAccountInfo.self, forKey: .netease)) ?? .empty
        qq = (try? c.decode(QQAccountInfo.self, forKey: .qq)) ?? .empty
        kugou = (try? c.decode(KugouAccountInfo.self, forKey: .kugou)) ?? .empty
    }
}

struct AccountStatusResponse: Codable {
    var settings: BridgeAppSettings?
    var accounts: AccountsState?
}

struct BridgeHealthResponse: Codable {
    var ok: Bool
    var platform: String?
    var smtcRunning: Bool?
    var hasSession: Bool?
    var isAppleMusic: Bool?
}

struct QRStartResponse: Codable {
    var ok: Bool
    var unikey: String?
    var key: String?
    var mode: String?
    var qrUrl: String?
    var qrDataUrl: String?
    var message: String?
    var error: String?
}

struct QRPollResponse: Codable {
    var ok: Bool
    var code: Int?
    var message: String?
    var loggedIn: Bool?
    var error: String?
}

/// 专辑封面提取的 6 色动态调色板（同步驱动全屏流体背景与高亮色）
struct AlbumPalette: Equatable {
    var colors: [Color]
    var highlight: Color
    var highlightHex: String

    static let defaultDarkVelvet = AlbumPalette(
        colors: [
            Color(hex: "#1C1B33"),
            Color(hex: "#30234A"),
            Color(hex: "#192B44"),
            Color(hex: "#3D223C"),
            Color(hex: "#141D2E"),
            Color(hex: "#2B3252"),
        ],
        highlight: Color(hex: "#FF5A78"),
        highlightHex: "#FF5A78"
    )

    static func fromHexes(highlightHex: String, colors hexes: [String]) -> AlbumPalette {
        let parsed = hexes.map { Color(hex: $0) }
        var padded = parsed
        while padded.count < 6 {
            padded.append(padded.last ?? Color(hex: "#1C1B33"))
        }
        return AlbumPalette(
            colors: Array(padded.prefix(6)),
            highlight: Color(hex: highlightHex),
            highlightHex: highlightHex
        )
    }
}

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b: Double
        if cleaned.count == 6 {
            r = Double((int >> 16) & 0xFF) / 255.0
            g = Double((int >> 8) & 0xFF) / 255.0
            b = Double(int & 0xFF) / 255.0
        } else {
            r = 0.14; g = 0.14; b = 0.22
        }
        self.init(red: r, green: g, blue: b)
    }
}

/// 播放页、转场和手势共用同一套几何边界。
enum PlayerLayout {
    static let wideBarMinimum: CGFloat = 600

    static func tabletSplit(_ size: CGSize) -> Bool {
        size.height >= 560 && size.width >= 760 && size.width > size.height * 0.92
    }

    static func shortLandscape(_ size: CGSize) -> Bool {
        size.height > 0 && size.height < 560 && size.width >= 540 && size.width > size.height
    }

    static func controlsWidth(_ width: CGFloat) -> CGFloat {
        min(350, max(270, width * 0.4))
    }

    static func lyricStart(_ size: CGSize) -> CGFloat {
        let w = size.width
        if shortLandscape(size) { return controlsWidth(w) + min(78, w * 0.09) }
        guard tabletSplit(size) else { return 0 }
        let margin = min(68, max(36, w * 0.052))
        let column = min(430, max(330, w * 0.365))
        return margin + column + min(64, max(36, w * 0.042))
    }
}
