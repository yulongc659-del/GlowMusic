import Foundation
import Observation

/// Glow Music 完全独立的个人资料库：
/// 默认初始空白，与系统 Apple Music / 网易云 / QQ 歌单彻底隔离，仅存用户在本 App 内收藏的歌曲，
/// 同时 1:1 兼容 Windows / Mac 桌面端 `am-lyric-library-backup-*.json` 导入导出。
@Observable
@MainActor
final class LibraryStore {
    private(set) var favorites: [TrackItem] = []
    private(set) var recent: [TrackItem] = []

    private let fileURL: URL

    init(storageDirectory: URL? = nil) {
        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let folder = storageDirectory ?? baseDir.appendingPathComponent("GlowMusic", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.fileURL = folder.appendingPathComponent("library-state.json")
        loadFromDisk()
    }

    func isFavorite(_ track: TrackItem) -> Bool {
        favorites.contains { matches($0, track) }
    }

    func toggleFavorite(_ track: TrackItem) {
        if let idx = favorites.firstIndex(where: { matches($0, track) }) {
            favorites.remove(at: idx)
        } else {
            var item = track
            item.key = track.canonicalKey
            item.addedAt = Date().timeIntervalSince1970 * 1000
            // 收藏瞬间若当前曲目尚未写入封面 URL，优先从最近播放中同名条目继承已有封面
            if item.artworkUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let recentMatch = recent.first(where: { matches($0, item) && !$0.artworkUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                item.artworkUrl = recentMatch.artworkUrl
            }
            favorites.insert(item, at: 0)
        }
        saveToDisk()
    }

    func removeFavorite(_ track: TrackItem) {
        favorites.removeAll { matches($0, track) }
        saveToDisk()
    }

    func recordRecent(_ track: TrackItem) {
        recent.removeAll { matches($0, track) }
        var item = track
        item.key = track.canonicalKey
        item.playedAt = Date().timeIntervalSince1970 * 1000
        recent.insert(item, at: 0)
        if recent.count > 120 {
            recent = Array(recent.prefix(120))
        }
        saveToDisk()
    }

    func updateArtwork(for track: TrackItem, artworkUrl: String) {
        let trimmed = artworkUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var changed = false
        for i in 0..<recent.count where matches(recent[i], track) {
            if recent[i].artworkUrl != trimmed {
                recent[i].artworkUrl = trimmed
                changed = true
            }
        }
        for i in 0..<favorites.count where matches(favorites[i], track) {
            if favorites[i].artworkUrl != trimmed {
                favorites[i].artworkUrl = trimmed
                changed = true
            }
        }
        if changed {
            saveToDisk()
        }
    }

    func clearAll() {
        favorites = []
        recent = []
        saveToDisk()
    }

    func exportBackupData() throws -> Data {
        let bundle = LibraryBackupBundle(favorites: favorites, recent: recent)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(bundle)
    }

    func importBackupData(_ data: Data, replace: Bool = false) throws -> (addedFavorites: Int, addedRecent: Int) {
        let bundle = try JSONDecoder().decode(LibraryBackupBundle.self, from: data)
        if replace {
            favorites = bundle.favorites
            recent = bundle.recent
            saveToDisk()
            return (favorites.count, recent.count)
        }

        var addedFav = 0
        for item in bundle.favorites {
            if !favorites.contains(where: { matches($0, item) }) {
                favorites.append(item)
                addedFav += 1
            }
        }
        var addedRec = 0
        for item in bundle.recent {
            if !recent.contains(where: { matches($0, item) }) {
                recent.append(item)
                addedRec += 1
            }
        }
        favorites.sort { ($0.addedAt ?? 0) > ($1.addedAt ?? 0) }
        recent.sort { ($0.playedAt ?? 0) > ($1.playedAt ?? 0) }
        saveToDisk()
        return (addedFav, addedRec)
    }

    private func matches(_ a: TrackItem, _ b: TrackItem) -> Bool {
        if !a.canonicalKey.isEmpty && a.canonicalKey == b.canonicalKey { return true }
        if !a.id.isEmpty && a.id == b.id { return true }
        return a.normalizedMatchKey == b.normalizedMatchKey
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: fileURL),
              let bundle = try? JSONDecoder().decode(LibraryBackupBundle.self, from: data) else {
            // 默认干净空白，不预填充外部曲库
            favorites = []
            recent = []
            return
        }
        favorites = bundle.favorites
        recent = bundle.recent
        migrateLegacyLocalArtworkPaths()
    }

    /// 将历史旧版含容器 UUID 的 `file://.../artwork-cache/art-xxx.jpg` 自动迁移为永久沙盒无关的 `local-art://art-xxx.jpg`
    private func migrateLegacyLocalArtworkPaths() {
        var changed = false
        for i in 0..<favorites.count {
            let raw = favorites[i].artworkUrl
            if raw.hasPrefix("file://"),
               let migrated = ArtworkCacheActor.migratedLocalArtworkSchemeIfPresent(for: raw) {
                favorites[i].artworkUrl = migrated
                changed = true
            }
        }
        for i in 0..<recent.count {
            let raw = recent[i].artworkUrl
            if raw.hasPrefix("file://"),
               let migrated = ArtworkCacheActor.migratedLocalArtworkSchemeIfPresent(for: raw) {
                recent[i].artworkUrl = migrated
                changed = true
            }
        }
        if changed {
            saveToDisk()
        }
    }

    private func saveToDisk() {
        guard let data = try? exportBackupData() else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
