import Foundation
import Observation

/// 后台串行写盘协调器：避免 MainActor 编码落盘、自动合并高频连续写入（如 25 次补封面）、保留最后可用副本并支持原子替换 (F22)
private final class LibraryDiskWriter: @unchecked Sendable {
    static let shared = LibraryDiskWriter()

    private let queue = DispatchQueue(label: "com.glowmusic.libraryDiskWriter", qos: .utility)
    private let stateLock = NSLock()
    private var latestVersionByPath: [String: UInt64] = [:]
    private var lastErrorByPath: [String: String] = [:]

    func enqueueWrite(
        snapshot: LibraryBackupBundle,
        to fileURL: URL,
        backupURL: URL,
        version: UInt64,
        onComplete: (@Sendable (Bool, String?) -> Void)? = nil
    ) {
        let pathKey = fileURL.standardizedFileURL.path
        stateLock.lock()
        latestVersionByPath[pathKey] = version
        stateLock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let currentLatest = self.latestVersionByPath[pathKey] ?? 0
            self.stateLock.unlock()
            // 已有更新版本排队时直接跳过旧快照，实现连续写入自动合并
            if version < currentLatest {
                onComplete?(true, nil)
                return
            }

            let (ok, errorMsg) = Self.performAtomicWrite(snapshot: snapshot, to: fileURL, backupURL: backupURL)
            self.stateLock.lock()
            if ok {
                self.lastErrorByPath.removeValue(forKey: pathKey)
            } else if let errorMsg {
                self.lastErrorByPath[pathKey] = errorMsg
            }
            self.stateLock.unlock()
            onComplete?(ok, errorMsg)
        }
    }

    func flushPendingWrites() {
        queue.sync {}
    }

    private static func performAtomicWrite(
        snapshot: LibraryBackupBundle,
        to fileURL: URL,
        backupURL: URL
    ) -> (Bool, String?) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(snapshot)

            let fm = FileManager.default
            let dir = fileURL.deletingLastPathComponent()
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)

            // 若目标路径已存在有效旧文件，先保留一份最后可用副本再替换
            if fm.fileExists(atPath: fileURL.path),
               let existingData = try? Data(contentsOf: fileURL),
               (try? JSONDecoder().decode(LibraryBackupBundle.self, from: existingData)) != nil {
                try? existingData.write(to: backupURL, options: .atomic)
            }

            let tempURL = dir.appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
            try data.write(to: tempURL, options: [])
            do {
                _ = try fm.replaceItemAt(fileURL, withItemAt: tempURL, backupItemName: nil, options: [])
            } catch {
                try? fm.removeItem(at: tempURL)
                throw error
            }
            return (true, nil)
        } catch {
            return (false, error.localizedDescription)
        }
    }
}

/// Glow Music 完全独立的个人资料库：
/// 默认初始空白，与系统 Apple Music / 网易云 / QQ 歌单彻底隔离，仅存用户在本 App 内收藏的歌曲，
/// 同时 1:1 兼容 Windows / Mac 桌面端 `am-lyric-library-backup-*.json` 导入导出。
@Observable
@MainActor
final class LibraryStore {
    // 保留 v1 JSON 的 favorites 字段作资料库列表。星标独立保存，允许只喜欢而不在库中。
    private var starredKeys: Set<String> = []
    private(set) var favorites: [TrackItem] = [] {
        didSet {
            favoriteKeysDirty = true
        }
    }
    private(set) var recent: [TrackItem] = []
    /// 最近一次写盘或解码失败详情（nil 表示正常）(F22)
    private(set) var lastPersistenceError: String?
    /// 若启动时发现主库文件损坏，会先将其隔离到此路径，绝不静默覆盖原始数据 (F22)
    private(set) var quarantinedCorruptedFileURL: URL?

    private let fileURL: URL
    private let backupFileURL: URL
    private var writeVersion: UInt64 = 0
    @ObservationIgnored private var favoriteKeysCache: Set<String> = []
    @ObservationIgnored private var favoriteKeysDirty: Bool = true

    private func ensureFavoriteKeysCache() {
        guard favoriteKeysDirty else { return }
        var keys = Set<String>()
        keys.reserveCapacity(favorites.count * 3)
        for item in favorites {
            keys.insert(item.canonicalKey)
            keys.insert(item.resolvedOrigin.strictKey)
            // 仅对缺乏可靠远端标识的本地/旧条目保留歌名+艺人兼容键，避免同名录音室版与 Live 版错误合并
            if !item.resolvedOrigin.isStrictRemoteWritable {
                keys.insert("\(item.title.lowercased())::\(item.artist.lowercased())")
            }
        }
        favoriteKeysCache = keys
        favoriteKeysDirty = false
    }

    init(storageDirectory: URL? = nil) {
        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let folder = storageDirectory ?? baseDir.appendingPathComponent("GlowMusic", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.fileURL = folder.appendingPathComponent("library-state.json")
        self.backupFileURL = folder.appendingPathComponent("library-state.backup.json")
        loadFromDisk()
        favoriteKeysDirty = true
    }

    func isFavorite(_ track: TrackItem) -> Bool {
        starredKeys.contains(track.resolvedOrigin.strictKey)
    }

    func containsTrack(_ track: TrackItem) -> Bool {
        // 即使缓存已就绪也建立 Observation 依赖，让每个可见行响应入库变化。
        _ = favorites.count
        ensureFavoriteKeysCache()
        if favoriteKeysCache.contains(track.resolvedOrigin.strictKey) { return true }
        if !track.resolvedOrigin.isStrictRemoteWritable && favoriteKeysCache.contains(track.canonicalKey) { return true }
        if !track.resolvedOrigin.isStrictRemoteWritable {
            return favoriteKeysCache.contains("\(track.title.lowercased())::\(track.artist.lowercased())")
        }
        return false
    }

    /// 新点亮的星标同时入库，取消星标不影响资料库。
    @discardableResult
    func setLocalFavorite(_ desired: Bool, track: TrackItem) -> Bool {
        let key = track.resolvedOrigin.strictKey
        let changed = desired ? starredKeys.insert(key).inserted : starredKeys.remove(key) != nil
        if desired && !containsTrack(track), setMembership(true, track: track) { return true }
        if changed { saveToDisk() }
        return changed
    }

    /// 只处理本地曲库，不更改星标或同步队列。
    @discardableResult
    func setMembership(_ desired: Bool, track: TrackItem) -> Bool {
        let existingIdx = favorites.firstIndex(where: { strictMatches($0, track) })
        if desired {
            guard existingIdx == nil else { return false }
            var item = track
            item.key = track.canonicalKey
            item.origin = track.resolvedOrigin
            item.addedAt = Date().timeIntervalSince1970 * 1000
            if item.artworkUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let recentMatch = recent.first(where: { matches($0, item) && !$0.artworkUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                item.artworkUrl = recentMatch.artworkUrl
            }
            favorites.insert(item, at: 0)
            favoriteKeysDirty = true
            saveToDisk()
            return true
        } else {
            guard let idx = existingIdx else { return false }
            favorites.remove(at: idx)
            favoriteKeysDirty = true
            saveToDisk()
            return true
        }
    }

    func toggleFavorite(_ track: TrackItem) {
        let desired = !isFavorite(track)
        setLocalFavorite(desired, track: track)
    }

    func removeFavorite(_ track: TrackItem) {
        starredKeys.remove(track.resolvedOrigin.strictKey)
        favorites.removeAll { strictMatches($0, track) }
        favoriteKeysDirty = true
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
        updateArtworksBatch([(track: track, artworkUrl: artworkUrl)])
    }

    /// 批量更新封面 URL 并合并为单次后台原子写盘，避免启动修图连写 25 次 (F22)
    func updateArtworksBatch(_ updates: [(track: TrackItem, artworkUrl: String)]) {
        var changed = false
        for (track, artworkUrl) in updates {
            let trimmed = artworkUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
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
        }
        if changed {
            saveToDisk()
        }
    }

    func clearAll() {
        starredKeys.removeAll()
        favorites = []
        recent = []
        saveToDisk()
    }

    /// 等待所有后台排队写入完成（用于测试或退出前落盘确认）
    func flushPendingWrites() {
        LibraryDiskWriter.shared.flushPendingWrites()
    }

    func exportBackupData() throws -> Data {
        let bundle = LibraryBackupBundle(favorites: favorites, recent: recent, starredKeys: starredKeys)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(bundle)
    }

    func importBackupData(_ data: Data, replace: Bool = false) throws -> (addedFavorites: Int, addedRecent: Int) {
        let bundle = try JSONDecoder().decode(LibraryBackupBundle.self, from: data)
        if replace {
            starredKeys = bundle.restoredStars
            favorites = bundle.favorites
            recent = bundle.recent
            saveToDisk()
            return (favorites.count, recent.count)
        }

        starredKeys.formUnion(bundle.restoredStars)
        let oldCounts = (favorites.count, recent.count)
        var keys = Set(favorites.map { $0.resolvedOrigin.strictKey })
        for item in bundle.favorites where keys.insert(item.resolvedOrigin.strictKey).inserted {
            favorites.append(item)
        }
        var recentKeys = Set(recent.map { $0.resolvedOrigin.strictKey })
        for item in bundle.recent where recentKeys.insert(item.resolvedOrigin.strictKey).inserted {
            recent.append(item)
        }
        let addedFav = favorites.count - oldCounts.0
        let addedRec = recent.count - oldCounts.1
        favorites.sort { ($0.addedAt ?? 0) > ($1.addedAt ?? 0) }
        recent.sort { ($0.playedAt ?? 0) > ($1.playedAt ?? 0) }
        saveToDisk()
        return (addedFav, addedRec)
    }

    /// 严格收藏匹配：双方均具备明确平台来源时仅按 strictKey 判定，防止同名录音室版与 Live 版误合并
    func strictMatches(_ a: TrackItem, _ b: TrackItem) -> Bool {
        let oa = a.resolvedOrigin
        let ob = b.resolvedOrigin
        if oa.isStrictRemoteWritable && ob.isStrictRemoteWritable {
            return oa.strictKey == ob.strictKey
        }
        if !a.canonicalKey.isEmpty && a.canonicalKey == b.canonicalKey { return true }
        if !a.id.isEmpty && a.id == b.id { return true }
        if !oa.isStrictRemoteWritable && !ob.isStrictRemoteWritable {
            return a.normalizedMatchKey == b.normalizedMatchKey
        }
        return false
    }

    private func matches(_ a: TrackItem, _ b: TrackItem) -> Bool {
        if !a.canonicalKey.isEmpty && a.canonicalKey == b.canonicalKey { return true }
        if !a.id.isEmpty && a.id == b.id { return true }
        return a.normalizedMatchKey == b.normalizedMatchKey
    }

    private func loadFromDisk() {
        // 先确保同一路径尚未落盘的后台快照已写完，保证紧邻重启读取一致
        LibraryDiskWriter.shared.flushPendingWrites()
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else {
            favorites = []
            recent = []
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let bundle = try JSONDecoder().decode(LibraryBackupBundle.self, from: data)
            starredKeys = bundle.restoredStars
            favorites = bundle.favorites
            recent = bundle.recent
            lastPersistenceError = nil
            migrateLegacyLocalArtworkPaths()
        } catch {
            // F22: 主库文件损坏时隔离原文件（绝不静默重置并覆盖原数据），并尝试从最后可用备份自动恢复
            let stamp = Int(Date().timeIntervalSince1970)
            let quarantineURL = fileURL.deletingLastPathComponent()
                .appendingPathComponent("library-state.corrupted-\(stamp)-\(UUID().uuidString.prefix(6)).json")
            if (try? fm.moveItem(at: fileURL, to: quarantineURL)) != nil {
                quarantinedCorruptedFileURL = quarantineURL
            }
            if let backupData = try? Data(contentsOf: backupFileURL),
               let restored = try? JSONDecoder().decode(LibraryBackupBundle.self, from: backupData) {
                starredKeys = restored.restoredStars
                favorites = restored.favorites
                recent = restored.recent
                lastPersistenceError = "资料库主文件损坏已隔离备份，已自动从最近副本恢复"
                migrateLegacyLocalArtworkPaths()
            } else {
                favorites = []
                recent = []
                lastPersistenceError = "资料库文件读取失败，已将原文件隔离保全"
            }
        }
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
        writeVersion &+= 1
        let version = writeVersion
        let snapshot = LibraryBackupBundle(favorites: favorites, recent: recent, starredKeys: starredKeys)
        let targetURL = fileURL
        let backupURL = backupFileURL
        LibraryDiskWriter.shared.enqueueWrite(
            snapshot: snapshot,
            to: targetURL,
            backupURL: backupURL,
            version: version
        ) { [weak self] ok, errMsg in
            Task { @MainActor [weak self] in
                guard let self, self.writeVersion == version else { return }
                self.lastPersistenceError = ok ? nil : (errMsg ?? "资料库保存失败")
            }
        }
    }
}
