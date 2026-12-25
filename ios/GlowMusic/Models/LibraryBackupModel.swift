import Foundation

/// 与 Windows / Mac 桌面端 `am-lyric-library-backup-YYYY-MM-DD.json` 1:1 互通的备份结构
struct LibraryBackupBundle: Codable {
    var version: Int
    var app: String?
    var exportedAt: String
    var favorites: [TrackItem]
    var recent: [TrackItem]
    // 缺省表示旧备份，当时所有已入库歌曲都是本地点过喜欢的歌曲。
    var starredKeys: Set<String>?

    init(
        version: Int = 1,
        app: String? = "apple-music-lyric-lab",
        exportedAt: String = ISO8601DateFormatter().string(from: Date()),
        favorites: [TrackItem],
        recent: [TrackItem],
        starredKeys: Set<String>? = nil
    ) {
        self.version = version
        self.app = app
        self.exportedAt = exportedAt
        self.favorites = favorites
        self.recent = recent
        self.starredKeys = starredKeys
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        app = try c.decodeIfPresent(String.self, forKey: .app)
        exportedAt = try c.decodeIfPresent(String.self, forKey: .exportedAt) ?? ""
        favorites = try c.decodeIfPresent([TrackItem].self, forKey: .favorites) ?? []
        starredKeys = try c.decodeIfPresent(Set<String>.self, forKey: .starredKeys)
        recent = try c.decodeIfPresent([TrackItem].self, forKey: .recent) ?? []
    }

    var restoredStars: Set<String> {
        starredKeys ?? Set(favorites.map { $0.resolvedOrigin.strictKey })
    }
}
