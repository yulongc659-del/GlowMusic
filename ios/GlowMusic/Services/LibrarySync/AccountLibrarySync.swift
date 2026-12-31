import Foundation
import Observation

// MARK: - Scope, Capabilities & Sync Contracts

/// 账号作用域：不包含任何凭据；每次重新登录、换号或退出都会递增 generation 以隔离旧回调与旧任务
struct AccountScope: Hashable, Codable, Sendable {
    let provider: String      // "netease" | "qq" | "kugou"
    let accountKey: String    // uid / uin / userid
    let generation: UInt64

    var storageKey: String { "\(provider):\(accountKey)" }
}

enum RemoteFavoriteState: String, Codable, Sendable {
    case liked
    case unliked
    case unknown
}

enum FavoriteWriteReceipt: String, Codable, Sendable {
    case confirmed
    case accepted
}

enum SyncCoverage: String, Codable, Sendable {
    case complete
    case partial
    case capped  // 正常到达显示上限，缺失的条目仍视为未知
    case unknown
    case unsupported
}

struct LibraryCapabilities: Hashable, Sendable {
    let readFavorite: Bool
    let listFavorites: Bool
    let addFavorite: Bool
    let removeFavorite: Bool
    let listPlaylists: Bool
    let listEntries: Bool

    static let none = LibraryCapabilities(
        readFavorite: false,
        listFavorites: false,
        addFavorite: false,
        removeFavorite: false,
        listPlaylists: false,
        listEntries: false
    )

    static let full = LibraryCapabilities(
        readFavorite: true,
        listFavorites: true,
        addFavorite: true,
        removeFavorite: true,
        listPlaylists: true,
        listEntries: true
    )
}

/// 支持的可同步平台枚举（资料库中各平台独立分区展示；Apple Music 为系统媒体资料库单向只读同步）
enum SyncPlatform: String, CaseIterable, Identifiable, Codable, Sendable {
    case appleMusic = "apple_music"
    case netease
    case qq
    case kugou

    var id: String { rawValue }

    /// 是否支持从 Glow Music 反向写回星标/取消喜欢到原平台（Apple Music 受系统框架限制为单向只读同步）
    var supportsBidirectionalFavoriteSync: Bool {
        self != .appleMusic
    }

    var displayName: String {
        switch self {
        case .appleMusic: return "Apple Music"
        case .netease: return "网易云音乐"
        case .qq: return "QQ 音乐"
        case .kugou: return "酷狗概念版"
        }
    }

    var shortName: String {
        switch self {
        case .appleMusic: return "Apple Music"
        case .netease: return "网易云"
        case .qq: return "QQ 音乐"
        case .kugou: return "酷狗"
        }
    }

    var likedListTitle: String {
        switch self {
        case .appleMusic: return "Apple Music · 资料库歌曲"
        case .netease: return "网易云 · 我喜欢"
        case .qq: return "QQ 音乐 · 我喜欢"
        case .kugou: return "酷狗 · 我喜欢"
        }
    }

    var systemIcon: String {
        switch self {
        case .appleMusic: return "music.quarternote.3"
        case .netease: return "heart.circle.fill"
        case .qq: return "music.note.list"
        case .kugou: return "headphones.circle.fill"
        }
    }
}

/// 平台个人资料库拉取协议（支持在单元测试中注入假服务，不访问真实账号）
protocol AccountLibraryProvider: Sendable {
    func fetchSnapshot(for scope: AccountScope) async throws -> PlatformLibrarySnapshot
    func fetchSnapshot(for scope: AccountScope, knownLikedContainerId: String?) async throws -> PlatformLibrarySnapshot
}

extension AccountLibraryProvider {
    func fetchSnapshot(for scope: AccountScope, knownLikedContainerId: String?) async throws -> PlatformLibrarySnapshot {
        try await fetchSnapshot(for: scope)
    }
}

/// 平台单曲喜欢状态读取与写入协议（支持单元测试注入假适配器验证 F01–F05）
protocol FavoriteSyncProvider: Sendable {
    func capabilities(in scope: AccountScope) async -> LibraryCapabilities
    func status(of origin: TrackOrigin, in scope: AccountScope) async throws -> RemoteFavoriteState
    func setFavorite(
        _ desired: Bool,
        track: TrackItem,
        origin: TrackOrigin,
        in scope: AccountScope
    ) async throws -> FavoriteWriteReceipt
}

// MARK: - Platform Library Mirror Snapshot & Store

struct PlatformLibrarySnapshot: Codable, Sendable {
    var provider: String
    var accountKey: String
    var generation: UInt64
    var snapshotVersion: UInt64
    var likedContainerId: String?     // 网易云 likedPlaylistId / QQ disstid / 酷狗 globalCollectionId
    var likedDirId: Int?              // QQ dirId (201) / 酷狗 listid (2)
    var likedListVer: Int?            // 酷狗歌单版本号 list_ver
    var likedTracks: [TrackItem]
    var createdPlaylists: [CatalogCard]
    var collectedPlaylists: [CatalogCard]
    var likedSongKeys: Set<String>    // 严格 TrackOrigin.strictKey 集合，供快速红心状态核对
    var kugouFileIdByHash: [String: String]
    var coverage: SyncCoverage
    var lastSyncedAt: Double

    static func empty(provider: String, accountKey: String = "", generation: UInt64 = 0) -> PlatformLibrarySnapshot {
        PlatformLibrarySnapshot(
            provider: provider,
            accountKey: accountKey,
            generation: generation,
            snapshotVersion: 0,
            likedContainerId: nil,
            likedDirId: nil,
            likedTracks: [],
            createdPlaylists: [],
            collectedPlaylists: [],
            likedSongKeys: [],
            kugouFileIdByHash: [:],
            coverage: .unknown,
            lastSyncedAt: 0
        )
    }
}

/// 独立后台串行持久化 Actor：
/// - 所有大快照 JSON 编解码与原子文件 I/O 均在后台执行，彻底避免 5000 首收藏点红心阻塞主线程
/// - 按 (platform, accountKey) 合并短时间内的连续写入，并按账号代次 (generation) 拦截登出/换号后的过期写盘
actor LibraryMirrorPersistenceActor {
    private let storageDirectory: URL
    private let debounceNanoseconds: UInt64
    private var pendingWrites: [String: (platform: SyncPlatform, snapshot: PlatformLibrarySnapshot)] = [:]
    private var debounceTasks: [String: Task<Void, Never>] = [:]
    private var newest: [String: (generation: UInt64, version: UInt64)] = [:]
    private var minValidGeneration: [SyncPlatform: UInt64] = [.appleMusic: 0, .netease: 0, .qq: 0, .kugou: 0]
    private(set) var lastWriteError: String?
    private(set) var writeCount: Int = 0

    init(storageDirectory: URL, debounceNanoseconds: UInt64 = 120_000_000) {
        self.storageDirectory = storageDirectory
        self.debounceNanoseconds = debounceNanoseconds
        try? FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        var directory = storageDirectory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
    }

    private func fileKey(platform: SyncPlatform, accountKey: String) -> String {
        let safeKey = accountKey.replacingOccurrences(of: #"[^A-Za-z0-9_-]"#, with: "_", options: .regularExpression)
        return "mirror-\(platform.rawValue)-\(safeKey).json"
    }

    private func fileURL(forKey key: String) -> URL {
        storageDirectory.appendingPathComponent(key)
    }

    func scheduleSave(_ snapshot: PlatformLibrarySnapshot, platform: SyncPlatform, immediate: Bool = false) {
        let minGen = minValidGeneration[platform] ?? 0
        guard snapshot.generation >= minGen else { return }

        let key = fileKey(platform: platform, accountKey: snapshot.accountKey)
        let stamp = (snapshot.generation, snapshot.snapshotVersion)
        if let prior = newest[key], stamp < prior { return }
        newest[key] = stamp
        pendingWrites[key] = (platform, snapshot)
        debounceTasks[key]?.cancel()

        if immediate || debounceNanoseconds == 0 {
            debounceTasks.removeValue(forKey: key)
            writeNow(forKey: key)
            return
        }

        let delay = debounceNanoseconds
        debounceTasks[key] = Task {
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            self.writeNow(forKey: key)
        }
    }

    func invalidateAndDelete(platform: SyncPlatform, accountKey: String?, newGeneration: UInt64) {
        let prev = minValidGeneration[platform] ?? 0
        minValidGeneration[platform] = max(prev, newGeneration)

        // 丢弃该平台所有旧代次待写快照，避免后台任务重新把已登出账号写回磁盘
        for (key, item) in pendingWrites where item.platform == platform && item.snapshot.generation < newGeneration {
            debounceTasks[key]?.cancel()
            debounceTasks.removeValue(forKey: key)
            pendingWrites.removeValue(forKey: key)
        }

        if let accountKey, !accountKey.isEmpty {
            let key = fileKey(platform: platform, accountKey: accountKey)
            if let latest = newest[key], latest.generation >= newGeneration { return }
            newest.removeValue(forKey: key)
            debounceTasks[key]?.cancel()
            debounceTasks.removeValue(forKey: key)
            pendingWrites.removeValue(forKey: key)
            try? FileManager.default.removeItem(at: fileURL(forKey: key))
        }
    }

    func loadSnapshot(platform: SyncPlatform, accountKey: String) -> PlatformLibrarySnapshot? {
        let key = fileKey(platform: platform, accountKey: accountKey)
        if let pending = pendingWrites[key], pending.snapshot.accountKey == accountKey {
            return pending.snapshot
        }
        let url = fileURL(forKey: key)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PlatformLibrarySnapshot.self, from: data)
    }

    func flushAll() {
        let keys = Array(pendingWrites.keys)
        for key in keys {
            debounceTasks[key]?.cancel()
            debounceTasks.removeValue(forKey: key)
            writeNow(forKey: key)
        }
    }

    private func writeNow(forKey key: String) {
        guard let item = pendingWrites.removeValue(forKey: key) else { return }
        debounceTasks.removeValue(forKey: key)
        let minGen = minValidGeneration[item.platform] ?? 0
        guard item.snapshot.generation >= minGen else { return }
        do {
            try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(item.snapshot)
            try data.write(to: fileURL(forKey: key), options: .atomic)
            writeCount += 1
            lastWriteError = nil
        } catch {
            lastWriteError = error.localizedDescription
        }
    }
}

/// 按账号严格隔离的三平台只读镜像存储：
/// - 独立持久化到 Application Support/GlowMusic/mirrors/（后台串行 Actor 合并落盘，不阻塞主线程）
/// - 同账号并发刷新自动合并，按递增序号防止慢请求回退覆盖新快照，并保留刷新在途期间已确认的本地收藏操作
/// - 刷新失败或分页中断时保留上一份完整快照，绝不把截断数据错标为 complete 误熄红心 (L01 / L02)
/// - 换号或退出登录立即递增 generation 清理旧账号内存与磁盘镜像 (L04)
@Observable
@MainActor
final class LibraryMirrorStore {
    private(set) var snapshots: [SyncPlatform: PlatformLibrarySnapshot] = [:]
    private(set) var loadingPlatforms: Set<SyncPlatform> = []
    private(set) var lastErrors: [SyncPlatform: String] = [:]
    private(set) var activeScopes: [SyncPlatform: AccountScope] = [:]

    private struct ConfirmedFavoriteDelta {
        var liked: Bool
        var track: TrackItem
        var origin: TrackOrigin
        var scope: AccountScope
        var mutationSeq: UInt64
    }

    private var generations: [SyncPlatform: UInt64] = [.appleMusic: 0, .netease: 0, .qq: 0, .kugou: 0]
    private var refreshSeqCounter: [SyncPlatform: UInt64] = [.appleMusic: 0, .netease: 0, .qq: 0, .kugou: 0]
    private var lastCommittedRefreshSeq: [SyncPlatform: UInt64] = [.appleMusic: 0, .netease: 0, .qq: 0, .kugou: 0]
    private var mutationSeqCounter: [SyncPlatform: UInt64] = [.appleMusic: 0, .netease: 0, .qq: 0, .kugou: 0]
    private var inFlightRefreshes: [SyncPlatform: (scope: AccountScope, seq: UInt64, task: Task<Void, Never>)] = [:]
    // 以主线程提交顺序串联操作。flush 必须等到尚未进入 actor 的请求也已入队。
    @ObservationIgnored private var persistenceTail: Task<Void, Never>?
    private func enqueuePersistence(_ operation: @escaping @Sendable (LibraryMirrorPersistenceActor) async -> Void) {
        let previous = persistenceTail
        let store = persistence
        persistenceTail = Task(priority: .utility) {
            await previous?.value
            await operation(store)
        }
    }

    private var pendingRestoreTasks: [SyncPlatform: Task<Void, Never>] = [:]
    private var confirmedDeltas: [SyncPlatform: [String: ConfirmedFavoriteDelta]] = [:]

    private let providers: [SyncPlatform: any AccountLibraryProvider]
    private let persistence: LibraryMirrorPersistenceActor

    init(
        providers: [SyncPlatform: any AccountLibraryProvider]? = nil,
        storageDirectory: URL? = nil,
        persistenceDebounceNs: UInt64 = 120_000_000
    ) {
        self.providers = providers ?? [
            .appleMusic: LiveAppleMusicLibraryProvider(),
            .netease: LiveNeteaseLibraryProvider(),
            .qq: LiveQqLibraryProvider(),
            .kugou: LiveKugouLibraryProvider(),
        ]
        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let resolvedDir = storageDirectory ?? baseDir.appendingPathComponent("GlowMusic/mirrors", isDirectory: true)
        self.persistence = LibraryMirrorPersistenceActor(
            storageDirectory: resolvedDir,
            debounceNanoseconds: persistenceDebounceNs
        )
    }

    func snapshot(for platform: SyncPlatform) -> PlatformLibrarySnapshot? {
        snapshots[platform]
    }

    func isLoading(_ platform: SyncPlatform) -> Bool {
        loadingPlatforms.contains(platform)
    }

    func errorMessage(for platform: SyncPlatform) -> String? {
        lastErrors[platform]
    }

    func activeScope(for platform: SyncPlatform) -> AccountScope? {
        activeScopes[platform]
    }

    func currentGeneration(for platform: SyncPlatform) -> UInt64 {
        generations[platform] ?? 0
    }

    /// 将后台待写快照立即落盘（应用退后台与单元测试使用）
    func flushPersistence() async {
        for task in Array(pendingRestoreTasks.values) { await task.value }
        await persistenceTail?.value
        await persistence.flushAll()
    }

    /// 诊断观测：后台持久化写入次数与最近错误
    func persistenceDiagnostics() async -> (writeCount: Int, lastError: String?) {
        let count = await persistence.writeCount
        let err = await persistence.lastWriteError
        return (count, err)
    }

    /// 绑定或更新账号作用域：
    /// - 同账号不重复递增 generation
    /// - 换号或登出立即递增 generation、取消在途刷新并异步清理旧磁盘快照，不在主线程同步做文件 I/O
    @discardableResult
    func updateAccount(platform: SyncPlatform, accountKey: String?) -> AccountScope? {
        let trimmed = (accountKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if activeScopes[platform] != nil || snapshots[platform] != nil {
                let nextGen = (generations[platform] ?? 0) &+ 1
                generations[platform] = nextGen
                let oldAccount = activeScopes[platform]?.accountKey
                inFlightRefreshes[platform]?.task.cancel()
                inFlightRefreshes.removeValue(forKey: platform)
                pendingRestoreTasks[platform]?.cancel()
                pendingRestoreTasks.removeValue(forKey: platform)
                confirmedDeltas.removeValue(forKey: platform)
                lastCommittedRefreshSeq[platform] = 0
                activeScopes.removeValue(forKey: platform)
                snapshots.removeValue(forKey: platform)
                lastErrors.removeValue(forKey: platform)
                loadingPlatforms.remove(platform)
                enqueuePersistence { store in
                    await store.invalidateAndDelete(platform: platform, accountKey: oldAccount, newGeneration: nextGen)
                }
            }
            return nil
        }

        if let existing = activeScopes[platform], existing.accountKey == trimmed {
            return existing
        }

        // 账号变更：先作废旧代次并异步清理旧文件，递增 generation 后异步恢复新账号本地镜像（绝不阻塞主线程）
        let oldAccount = activeScopes[platform]?.accountKey
        let nextGen = (generations[platform] ?? 0) &+ 1
        generations[platform] = nextGen
        inFlightRefreshes[platform]?.task.cancel()
        inFlightRefreshes.removeValue(forKey: platform)
        pendingRestoreTasks[platform]?.cancel()
        pendingRestoreTasks.removeValue(forKey: platform)
        confirmedDeltas.removeValue(forKey: platform)
        lastCommittedRefreshSeq[platform] = 0

        let scope = AccountScope(provider: platform.rawValue, accountKey: trimmed, generation: nextGen)
        activeScopes[platform] = scope
        snapshots.removeValue(forKey: platform)
        lastErrors.removeValue(forKey: platform)
        loadingPlatforms.remove(platform)

        if let oldAccount, oldAccount != trimmed {
            enqueuePersistence { store in
                await store.invalidateAndDelete(platform: platform, accountKey: oldAccount, newGeneration: nextGen)
            }
        }
        let store = persistence
        let previous = persistenceTail
        pendingRestoreTasks[platform] = Task { @MainActor [weak self] in
            await previous?.value
            let loaded = await store.loadSnapshot(platform: platform, accountKey: trimmed)
            guard !Task.isCancelled, let self, self.activeScopes[platform] == scope else { return }
            self.pendingRestoreTasks[platform] = nil
            let pending = self.snapshots[platform]
            if var restored = loaded, restored.accountKey == trimmed, restored.provider == scope.provider {
                restored.generation = nextGen
                if let pending {
                    restored.kugouFileIdByHash.merge(pending.kugouFileIdByHash) { _, new in new }
                    let changes = self.confirmedDeltas[platform] ?? [:]
                    for change in changes.values.sorted(by: { $0.mutationSeq < $1.mutationSeq }) where change.scope == scope {
                        Self.applyFavoriteDelta(liked: change.liked, track: change.track, origin: change.origin, to: &restored)
                    }
                    restored.snapshotVersion &+= 1
                }
                self.snapshots[platform] = restored
            }
            self.confirmedDeltas[platform] = nil
            if pending != nil, let merged = self.snapshots[platform] {
                self.scheduleBackgroundSave(merged, platform: platform)
            }
        }
        return scope
    }

    /// 判断曲目是否在原平台已喜欢（仅在拥有有效镜像快照时返回确定状态，否则 unknown）
    func remoteFavoriteState(for origin: TrackOrigin) -> RemoteFavoriteState {
        guard let platform = SyncPlatform(rawValue: origin.provider.lowercased()),
              let snap = snapshots[platform],
              snap.coverage != .unsupported else {
            return .unknown
        }
        if snap.likedSongKeys.contains(origin.strictKey) {
            return .liked
        }
        return snap.coverage == .complete ? .unliked : .unknown
    }

    /// 缓存酷狗新添加曲目的 fileid，确保紧接着取消喜欢时立即可用
    func cacheKugouFileId(_ fileId: String, forHash hash: String, in scope: AccountScope) {
        guard (Int64(fileId) ?? 0) > 0, activeScopes[.kugou] == scope else { return }
        var snap = snapshots[.kugou] ?? PlatformLibrarySnapshot.empty(
            provider: scope.provider,
            accountKey: scope.accountKey,
            generation: scope.generation
        )
        snap.kugouFileIdByHash[hash.lowercased()] = fileId
        snap.snapshotVersion &+= 1
        snapshots[.kugou] = snap
        scheduleBackgroundSave(snap, platform: .kugou)
    }

    /// 供 FavoriteCoordinator 写后本地即时镜像对齐（主线程仅改内存差异 + 后台合并写盘，零同步磁盘 I/O）
    func applyConfirmedFavorite(_ liked: Bool, track: TrackItem, origin: TrackOrigin, in scope: AccountScope) {
        guard let platform = SyncPlatform(rawValue: scope.provider),
              activeScopes[platform] == scope else { return }
        var snap = snapshots[platform] ?? PlatformLibrarySnapshot.empty(
            provider: scope.provider,
            accountKey: scope.accountKey,
            generation: scope.generation
        )
        Self.applyFavoriteDelta(liked: liked, track: track, origin: origin, to: &snap)
        snap.snapshotVersion &+= 1
        snapshots[platform] = snap

        // 记录已确认变更，防止此刻在途的较旧刷新快照回写后把刚点的红心冲掉
        let mSeq = (mutationSeqCounter[platform] ?? 0) &+ 1
        mutationSeqCounter[platform] = mSeq
        if inFlightRefreshes[platform] != nil || pendingRestoreTasks[platform] != nil {
            var map = confirmedDeltas[platform] ?? [:]
            map[origin.strictKey] = ConfirmedFavoriteDelta(
                liked: liked,
                track: track,
                origin: origin,
                scope: scope,
                mutationSeq: mSeq
            )
            confirmedDeltas[platform] = map
        }

        scheduleBackgroundSave(snap, platform: platform)
    }

    private static func applyFavoriteDelta(
        liked: Bool,
        track: TrackItem,
        origin: TrackOrigin,
        to snap: inout PlatformLibrarySnapshot
    ) {
        if liked {
            snap.likedSongKeys.insert(origin.strictKey)
            if !snap.likedTracks.contains(where: { $0.resolvedOrigin.strictKey == origin.strictKey }) {
                var inserted = track
                inserted.origin = origin
                snap.likedTracks.insert(inserted, at: 0)
            }
        } else {
            if origin.provider == "kugou" { snap.kugouFileIdByHash.removeValue(forKey: origin.songID.lowercased()) }
            snap.likedSongKeys.remove(origin.strictKey)
            snap.likedTracks.removeAll { $0.resolvedOrigin.strictKey == origin.strictKey }
        }
    }

    /// 刷新单个已登录平台的「我喜欢」与个人歌单镜像：
    /// - 同账号非强制刷新自动合并在途任务，不发重复请求
    /// - 按严格递增 seq 防止先发慢刷新回退覆盖后发快刷新
    /// - 重放刷新期间已确认的红心变更，且分页中断/非完整快照绝不降级覆盖已有完整快照
    func refresh(platform: SyncPlatform, force: Bool = false) async {
        guard let scope = activeScopes[platform],
              let provider = providers[platform] else {
            return
        }
        await pendingRestoreTasks[platform]?.value
        guard !Task.isCancelled, activeScopes[platform] == scope else { return }
        if !force {
            if let inFlight = inFlightRefreshes[platform], inFlight.scope == scope {
                await inFlight.task.value
                return
            }
            if platform != .appleMusic,
               let existing = snapshots[platform],
               lastErrors[platform] == nil,
               (existing.coverage == .complete || existing.coverage == .capped),
               Date().timeIntervalSince1970 - existing.lastSyncedAt < 90 {
                return
            }
        }

        let seq = (refreshSeqCounter[platform] ?? 0) &+ 1
        refreshSeqCounter[platform] = seq
        let startMutationSeq = mutationSeqCounter[platform] ?? 0
        let knownLikedId: String? = (snapshots[platform]?.accountKey == scope.accountKey)
            ? snapshots[platform]?.likedContainerId
            : nil

        if force {
            if let prior = inFlightRefreshes[platform] {
                prior.task.cancel()
            }
            lastErrors.removeValue(forKey: platform)
        }

        loadingPlatforms.insert(platform)
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.inFlightRefreshes[platform]?.seq == seq {
                    self.inFlightRefreshes.removeValue(forKey: platform)
                    self.loadingPlatforms.remove(platform)
                    self.confirmedDeltas.removeValue(forKey: platform)
                }
            }

            do {
                var fresh = try await provider.fetchSnapshot(for: scope, knownLikedContainerId: knownLikedId)
                // 提交前校验：1) 账号代次未变；2) 当前请求不旧于已提交的最新刷新序号，彻底防止慢响应回退覆盖新快照
                guard !Task.isCancelled,
                      self.activeScopes[platform] == scope,
                      fresh.accountKey == scope.accountKey, fresh.provider == scope.provider,
                      seq >= (self.lastCommittedRefreshSeq[platform] ?? 0) else {
                    return
                }

                // 重放本次刷新在途期间经 applyConfirmedFavorite 确认的本地红心增删，避免较旧服务端快照冲掉刚点的心
                if let deltas = self.confirmedDeltas[platform]?.values {
                    for delta in deltas.sorted(by: { $0.mutationSeq < $1.mutationSeq }) where delta.scope == scope && delta.mutationSeq > startMutationSeq {
                        if delta.liked, platform == .kugou {
                            let hash = delta.origin.songID.lowercased()
                            if let fid = self.snapshots[platform]?.kugouFileIdByHash[hash] { fresh.kugouFileIdByHash[hash] = fid }
                        }
                        Self.applyFavoriteDelta(liked: delta.liked, track: delta.track, origin: delta.origin, to: &fresh)
                    }
                }

                // 分页中断/部分拉取保护：若已有同账号完整快照，绝不用残缺分页降级覆盖它导致误熄红心
                if fresh.coverage != .complete && fresh.coverage != .capped,
                   let existing = self.snapshots[platform],
                   existing.accountKey == scope.accountKey,
                   (existing.coverage == .complete || existing.coverage == .capped) {
                    self.lastErrors[platform] = "列表分页未完整拉取，已保留上次完整快照"
                    return
                }

                fresh.generation = scope.generation
                fresh.snapshotVersion = max(fresh.snapshotVersion, (self.snapshots[platform]?.snapshotVersion ?? 0) &+ 1)
                fresh.lastSyncedAt = Date().timeIntervalSince1970
                self.lastCommittedRefreshSeq[platform] = seq
                self.snapshots[platform] = fresh
                self.lastErrors.removeValue(forKey: platform)
                self.scheduleBackgroundSave(fresh, platform: platform)
            } catch {
                guard !Task.isCancelled, self.activeScopes[platform] == scope, self.inFlightRefreshes[platform]?.seq == seq else { return }
                if error is CancellationError { return }
                if let urlErr = error as? URLError, urlErr.code == .cancelled { return }
                if (error as NSError).code == NSURLErrorCancelled { return }
                // 仅当仍是最新刷新请求时记录错误，避免旧取消/失败污染新状态；保留旧完整快照 (L01)
                if seq >= (self.lastCommittedRefreshSeq[platform] ?? 0) {
                    self.lastErrors[platform] = error.localizedDescription
                }
            }
        }
        inFlightRefreshes[platform] = (scope, seq, task)
        await task.value
    }

    /// 并发刷新全部已登录平台
    func refreshAllLoggedIn(force: Bool = false) async {
        let loggedIn = SyncPlatform.allCases.filter { activeScopes[$0] != nil }
        await withTaskGroup(of: Void.self) { group in
            for p in loggedIn {
                group.addTask { @MainActor in
                    await self.refresh(platform: p, force: force)
                }
            }
        }
    }

    private func scheduleBackgroundSave(_ snapshot: PlatformLibrarySnapshot, platform: SyncPlatform) {
        guard pendingRestoreTasks[platform] == nil else { return }
        enqueuePersistence { store in
            await store.scheduleSave(snapshot, platform: platform)
        }
    }
}

// MARK: - Favorite Outbox & Coordinator (防连点合并 + 换号隔离 + 超时回读)

struct FavoriteOutboxItem: Codable, Sendable {
    var key: String               // "\(scope.storageKey)|\(origin.strictKey)"
    var scope: AccountScope
    var origin: TrackOrigin
    var track: TrackItem
    var desired: Bool
    var revision: UInt64
    var attempts: Int
    var lastError: String?
}

struct FavoriteSyncRecord: Equatable, Sendable {
    var localSaved: Bool
    var remoteState: RemoteFavoriteState
    var pendingTarget: Bool?
    var lastError: String?
}

/// 统一收藏协调器：
/// - 接收点击当刻的曲目快照与来源身份，不依赖异步结束时的 `currentTrack` (F01)
/// - 同键合并快速连点，单键在途请求严格 <= 1，过期回包绝不覆盖新意图 (F02)
/// - 仅按开关和平台能力提交，支持添加不支持取消时本地取消且绝不误报远端已取消 (F04)
/// - 换号/登出/关闭同步立即取消并隔离旧任务，超时先回读再决策 (F05)
@Observable
@MainActor
final class FavoriteCoordinator {
    /// 每个平台是否启用「点喜欢自动同步到原 App」（按平台独立控制，已登录默认开启，Apple Music 为单向只读）
    var syncEnabledByPlatform: [SyncPlatform: Bool] = [
        .appleMusic: false,
        .netease: true,
        .qq: true,
        .kugou: true,
    ]

    private(set) var pendingKeys: Set<String> = []
    private(set) var lastErrorByOriginKey: [String: String] = [:]
    private(set) var confirmedRemoteByOriginKey: [String: RemoteFavoriteState] = [:]
    private(set) var lastSyncNotice: String?

    private let library: LibraryStore
    private let mirrorStore: LibraryMirrorStore
    private let providers: [SyncPlatform: any FavoriteSyncProvider]
    private let defaults: UserDefaults

    /// 异步同步完成后的回调，便于播放器即时展示「已同步」或真实错误提示
    var onSyncResultNotice: (@MainActor (String) -> Void)?

    private var outbox: [String: FavoriteOutboxItem] = [:]
    private var inFlightTasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    private var localOnlyKeys: Set<String> = []
    private var revisionCounter: UInt64 = 0
    private let maxRetries: Int
    private let retryBaseDelayNs: UInt64

    private static let syncPrefKeyPrefix = "glowmusic.favoriteSyncEnabled."

    init(
        library: LibraryStore,
        mirrorStore: LibraryMirrorStore,
        providers: [SyncPlatform: any FavoriteSyncProvider]? = nil,
        defaults: UserDefaults = .standard,
        maxRetries: Int = 2,
        retryBaseDelayNs: UInt64 = 450_000_000
    ) {
        self.library = library
        self.mirrorStore = mirrorStore
        self.defaults = defaults
        self.maxRetries = maxRetries
        self.retryBaseDelayNs = retryBaseDelayNs
        self.providers = providers ?? [
            .appleMusic: LiveAppleMusicFavoriteProvider(),
            .netease: LiveNeteaseFavoriteProvider(mirrorStore: mirrorStore),
            .qq: LiveQqFavoriteProvider(mirrorStore: mirrorStore),
            .kugou: LiveKugouFavoriteProvider(mirrorStore: mirrorStore),
        ]
        for p in SyncPlatform.allCases where p.supportsBidirectionalFavoriteSync {
            let k = Self.syncPrefKeyPrefix + p.rawValue
            if defaults.object(forKey: k) != nil {
                syncEnabledByPlatform[p] = defaults.bool(forKey: k)
            }
        }
    }

    func isSyncEnabled(for platform: SyncPlatform) -> Bool {
        guard platform.supportsBidirectionalFavoriteSync else { return false }
        return syncEnabledByPlatform[platform] ?? true
    }

    func setSyncEnabled(_ enabled: Bool, for platform: SyncPlatform) {
        guard platform.supportsBidirectionalFavoriteSync else {
            syncEnabledByPlatform[platform] = false
            return
        }
        syncEnabledByPlatform[platform] = enabled
        defaults.set(enabled, forKey: Self.syncPrefKeyPrefix + platform.rawValue)
        if !enabled {
            cancelPendingTasks(for: platform)
        }
    }

    /// 账号切换或退出时调用：立即取消并清理该平台的全部在途与排队任务，绝不向新账号补发 (F05)
    func cancelPendingTasks(for platform: SyncPlatform) {
        let prefix = "\(platform.rawValue):"
        localOnlyKeys = localOnlyKeys.filter { !$0.hasPrefix(prefix) }
        let affected = Set(outbox.keys).union(inFlightTasks.keys).filter { $0.hasPrefix(prefix) }
        for k in affected {
            inFlightTasks[k]?.task.cancel()
            inFlightTasks.removeValue(forKey: k)
            outbox.removeValue(forKey: k)
            pendingKeys.remove(k)
        }
        let originPrefix = "\(platform.rawValue):"
        for ok in confirmedRemoteByOriginKey.keys where ok.hasPrefix(originPrefix) {
            confirmedRemoteByOriginKey.removeValue(forKey: ok)
        }
        for ek in lastErrorByOriginKey.keys where ek.hasPrefix(originPrefix) {
            lastErrorByOriginKey.removeValue(forKey: ek)
        }
    }

    // 同步时以当前账号的红心为准。单纯入库不会点亮星标，关闭同步后只看本地星标。
    func isTrackLiked(_ track: TrackItem) -> Bool {
        let origin = track.resolvedOrigin
        guard origin.isStrictRemoteWritable, let platform = SyncPlatform(rawValue: origin.provider.lowercased()),
              isSyncEnabled(for: platform), let scope = mirrorStore.activeScope(for: platform) else {
            return library.isFavorite(track)
        }
        let key = "\(scope.storageKey)|\(origin.strictKey)"
        if let item = outbox[key], item.scope == scope { return item.desired }
        if localOnlyKeys.contains(key) { return library.isFavorite(track) }
        return remoteState(origin) == .liked
    }

    private func remoteState(_ origin: TrackOrigin) -> RemoteFavoriteState {
        let state = mirrorStore.remoteFavoriteState(for: origin)
        if state != .unknown { return state }
        return confirmedRemoteByOriginKey[origin.strictKey] ?? .unknown
    }

    func syncRecord(for track: TrackItem) -> FavoriteSyncRecord {
        let origin = track.resolvedOrigin
        let local = library.containsTrack(track)
        let remote = remoteState(origin)
        var pending: Bool? = nil
        if let platform = SyncPlatform(rawValue: origin.provider.lowercased()),
           let scope = mirrorStore.activeScope(for: platform) {
            pending = outbox["\(scope.storageKey)|\(origin.strictKey)"]?.desired
        }
        return FavoriteSyncRecord(
            localSaved: local,
            remoteState: remote,
            pendingTarget: pending,
            lastError: lastErrorByOriginKey[origin.strictKey]
        )
    }

    /// 唯一的用户显式「点喜欢 / 取消喜欢」入口（全 App 星标按钮统一调用此方法）
    /// - Returns: 轻量状态文案，可供播放器顶部提示或界面 Toast 展示
    @discardableResult
    func setFavorite(_ desired: Bool, for track: TrackItem) -> String {
        let origin = track.resolvedOrigin
        // 1) 毫秒级更新本地收藏，不等待网络，绝不阻塞播放与动画
        library.setLocalFavorite(desired, track: track)
        lastErrorByOriginKey.removeValue(forKey: origin.strictKey)

        // 2) 校验是否满足严格来源 ID、对应平台已登录且开启同步
        guard origin.isStrictRemoteWritable,
              let platform = SyncPlatform(rawValue: origin.provider.lowercased()) else {
            let msg = desired ? "已在本机标记喜欢" : "已在本机取消喜欢"
            lastSyncNotice = msg
            return msg
        }

        guard let scope = mirrorStore.activeScope(for: platform) else {
            let msg = desired
                ? "已在本机标记喜欢（\(platform.shortName)未登录）"
                : "已在本机取消喜欢（\(platform.shortName)未登录）"
            lastSyncNotice = msg
            return msg
        }

        guard isSyncEnabled(for: platform) else {
            let msg = desired ? "已在本机标记喜欢（已关闭\(platform.shortName)同步）" : "已在本机取消喜欢"
            lastSyncNotice = msg
            return msg
        }

        // 3) 写入或合并 Outbox 意图（使用固定目标值 desired，绝不存 toggle）
        revisionCounter &+= 1
        let rev = revisionCounter
        let opKey = "\(scope.storageKey)|\(origin.strictKey)"

        outbox[opKey] = FavoriteOutboxItem(
            key: opKey, scope: scope, origin: origin, track: track,
            desired: desired, revision: rev, attempts: 0, lastError: nil
        )
        pendingKeys.insert(opKey)

        // 若该键当前无在途任务，立即启动串行派发；若有在途任务，等其结束后自动按最新 revision 补偿
        if inFlightTasks[opKey] == nil {
            startDispatchLoop(for: opKey, platform: platform)
        }

        let msg = desired ? "正在同步喜欢到\(platform.displayName)…" : "正在同步取消\(platform.displayName)喜欢…"
        lastSyncNotice = msg
        return msg
    }

    @discardableResult
    func toggleFavorite(for track: TrackItem) -> String {
        let nextDesired = !isTrackLiked(track)
        return setFavorite(nextDesired, for: track)
    }

    /// 供单元测试等待所有在途队列执行完毕
    func waitUntilIdle() async {
        while !inFlightTasks.isEmpty {
            let current = Array(inFlightTasks.values)
            for t in current {
                await t.task.value
            }
        }
    }

    private func startDispatchLoop(for opKey: String, platform: SyncPlatform) {
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.inFlightTasks[opKey]?.token == token {
                    self.inFlightTasks[opKey] = nil
                    self.pendingKeys.remove(opKey)
                    self.outbox[opKey] = nil
                }
            }

            @MainActor func current(_ item: FavoriteOutboxItem) -> Bool {
                !Task.isCancelled && self.inFlightTasks[opKey]?.token == token
                    && self.outbox[opKey]?.revision == item.revision
                    && self.mirrorStore.activeScope(for: platform) == item.scope
                    && self.isSyncEnabled(for: platform)
            }
            guard let provider = self.providers[platform] else { return }
            while let item = self.outbox[opKey], current(item) {
                let caps = await provider.capabilities(in: item.scope)
                guard current(item) else { continue }
                let id = item.origin.strictKey
                let expected: RemoteFavoriteState = item.desired ? .liked : .unliked
                var message: String?
                var confirmed = false
                if item.desired ? !caps.addFavorite : !caps.removeFavorite {
                    self.localOnlyKeys.insert(opKey)
                    message = "\(platform.shortName)不支持这项操作，仅更新本机星标"
                } else {
                    self.localOnlyKeys.remove(opKey)
                    for attempt in 0...self.maxRetries {
                        guard current(item) else { break }
                        do {
                            let result = try await provider.setFavorite(item.desired, track: item.track, origin: item.origin, in: item.scope)
                            if result == .confirmed { confirmed = true }
                            else { message = "请求已提交，尚未确认平台状态" }
                            break
                        } catch {
                            guard current(item) else { break }
                            let code = (error as NSError).code
                            if error is CancellationError || code == NSURLErrorCancelled { return }
                            message = "\(platform.shortName)同步失败：\(error.localizedDescription)"
                            if [400,401,403].contains(code) { break }
                            // 单次操作至多一次回读，避免在断网时重复拉取整个收藏列表。
                            if attempt == 0 && caps.readFavorite && code != NSURLErrorNotConnectedToInternet {
                                do {
                                    let state = try await provider.status(of: item.origin, in: item.scope)
                                    guard current(item) else { break }
                                    if state == expected { confirmed = true; break }
                                } catch {
                                    if current(item) && (error is CancellationError || (error as NSError).code == NSURLErrorCancelled) { return }
                                }
                            }
                            guard current(item), attempt < self.maxRetries, code != NSURLErrorNotConnectedToInternet else { break }
                            try? await Task.sleep(nanoseconds: self.retryBaseDelayNs * UInt64(1 << attempt))
                        }
                    }
                }
                guard current(item) else { continue }
                if confirmed {
                    self.confirmedRemoteByOriginKey[id] = expected
                    self.mirrorStore.applyConfirmedFavorite(item.desired, track: item.track, origin: item.origin, in: item.scope)
                    self.lastErrorByOriginKey[id] = nil
                    message = item.desired ? "已同步喜欢到\(platform.displayName)" : "已从\(platform.displayName)取消喜欢"
                } else {
                    self.lastErrorByOriginKey[id] = message
                }
                self.outbox[opKey] = nil
                if let message {
                    self.lastSyncNotice = message
                    self.onSyncResultNotice?(message)
                }
            }
        }
        inFlightTasks[opKey] = (token, task)
    }
}

extension RemoteFavoriteState {
    static func fromPage(found: Bool, complete: Bool) -> Self {
        found ? .liked : (complete ? .unliked : .unknown)
    }
}

// MARK: - Live Platform Providers (网易云 / QQ 音乐 / 酷狗概念版)

private struct LiveAppleMusicLibraryProvider: AccountLibraryProvider {
    func fetchSnapshot(for scope: AccountScope) async throws -> PlatformLibrarySnapshot {
        let payload = try await AppleMusicLibraryService.shared.fetchLibrarySnapshot(maxTracks: 5000)
        var likedKeys = Set<String>()
        likedKeys.reserveCapacity(payload.likedTracks.count)
        for t in payload.likedTracks {
            likedKeys.insert(t.resolvedOrigin.strictKey)
        }
        let coverage: SyncCoverage = payload.isComplete ? .complete : (payload.isCapped ? .capped : .partial)
        return PlatformLibrarySnapshot(
            provider: SyncPlatform.appleMusic.rawValue,
            accountKey: scope.accountKey,
            generation: scope.generation,
            snapshotVersion: 1,
            likedContainerId: payload.likedContainerId,
            likedDirId: nil,
            likedTracks: payload.likedTracks,
            createdPlaylists: payload.createdPlaylists,
            collectedPlaylists: payload.collectedPlaylists,
            likedSongKeys: likedKeys,
            kugouFileIdByHash: [:],
            coverage: coverage,
            lastSyncedAt: Date().timeIntervalSince1970
        )
    }
}

private struct LiveAppleMusicFavoriteProvider: FavoriteSyncProvider {
    func capabilities(in scope: AccountScope) async -> LibraryCapabilities {
        LibraryCapabilities(
            readFavorite: true,
            listFavorites: true,
            addFavorite: false,
            removeFavorite: false,
            listPlaylists: true,
            listEntries: true
        )
    }

    func status(of origin: TrackOrigin, in scope: AccountScope) async throws -> RemoteFavoriteState {
        .unknown
    }

    func setFavorite(_ desired: Bool, track: TrackItem, origin: TrackOrigin, in scope: AccountScope) async throws -> FavoriteWriteReceipt {
        throw NSError(domain: "GlowMusic", code: 501, userInfo: [NSLocalizedDescriptionKey: "Apple Music 资料库为单向只读同步"])
    }
}

private struct LiveNeteaseLibraryProvider: AccountLibraryProvider {
    func fetchSnapshot(for scope: AccountScope) async throws -> PlatformLibrarySnapshot {
        guard let uid = Int(scope.accountKey), uid > 0 else {
            throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "无效的网易云 UID"])
        }
        // 先取歌单列表拿到「我喜欢的音乐」真实 playlistId，再用该 ID 拉取实时无缓存曲目
        let plRes = try await NativeNeteaseService.shared.fetchUserPlaylists(uid: uid)
        let likedRes = try await NativeNeteaseService.shared.fetchUserLikedTracks(
            uid: uid,
            likedPlaylistId: plRes.likedPlaylistId,
            maxCount: 5000
        )
        var likedKeys = Set<String>()
        likedKeys.reserveCapacity(likedRes.orderedIds.count)
        for sid in likedRes.orderedIds {
            likedKeys.insert(TrackOrigin(provider: "netease", namespace: "song_id", songID: sid, storefront: nil).strictKey)
        }
        return PlatformLibrarySnapshot(
            provider: SyncPlatform.netease.rawValue,
            accountKey: scope.accountKey,
            generation: scope.generation,
            snapshotVersion: 1,
            likedContainerId: plRes.likedPlaylistId,
            likedDirId: nil,
            likedTracks: likedRes.tracks,
            createdPlaylists: plRes.created,
            collectedPlaylists: plRes.collected,
            likedSongKeys: likedKeys,
            kugouFileIdByHash: [:],
            coverage: likedRes.isComplete ? .complete : (likedRes.isCapped ? .capped : .partial),
            lastSyncedAt: Date().timeIntervalSince1970
        )
    }
}

private struct LiveQqLibraryProvider: AccountLibraryProvider {
    func fetchSnapshot(for scope: AccountScope) async throws -> PlatformLibrarySnapshot {
        try await fetchSnapshot(for: scope, knownLikedContainerId: nil)
    }

    func fetchSnapshot(for scope: AccountScope, knownLikedContainerId: String?) async throws -> PlatformLibrarySnapshot {
        let payload = try await NativeQqService.shared.fetchUserLibraryOverview(
            expectedAccountKey: scope.accountKey,
            fallbackLikedDisstid: knownLikedContainerId
        )
        var likedKeys = Set<String>()
        likedKeys.reserveCapacity(payload.likedTracks.count)
        for t in payload.likedTracks {
            likedKeys.insert(t.resolvedOrigin.strictKey)
        }
        let coverage: SyncCoverage = (!payload.likedDisstid.isEmpty && payload.isComplete) ? .complete : (payload.isCapped ? .capped : .partial)
        return PlatformLibrarySnapshot(
            provider: SyncPlatform.qq.rawValue,
            accountKey: scope.accountKey,
            generation: scope.generation,
            snapshotVersion: 1,
            likedContainerId: payload.likedDisstid.isEmpty ? nil : payload.likedDisstid,
            likedDirId: payload.likedDirId,
            likedTracks: payload.likedTracks,
            createdPlaylists: payload.createdPlaylists,
            collectedPlaylists: payload.collectedPlaylists,
            likedSongKeys: likedKeys,
            kugouFileIdByHash: [:],
            coverage: coverage,
            lastSyncedAt: Date().timeIntervalSince1970
        )
    }
}

private struct LiveKugouLibraryProvider: AccountLibraryProvider {
    func fetchSnapshot(for scope: AccountScope) async throws -> PlatformLibrarySnapshot {
        let payload = try await NativeKugouService.shared.fetchUserLibraryOverview(expectedAccountKey: scope.accountKey)
        var likedKeys = Set<String>()
        var fileIdMap: [String: String] = [:]
        likedKeys.reserveCapacity(payload.likedTracks.count)
        for t in payload.likedTracks {
            let origin = t.resolvedOrigin
            likedKeys.insert(origin.strictKey)
            if let fid = t.kugouFileId, (Int64(fid) ?? 0) > 0 {
                fileIdMap[origin.songID.lowercased()] = fid
            }
        }
        return PlatformLibrarySnapshot(
            provider: SyncPlatform.kugou.rawValue,
            accountKey: scope.accountKey,
            generation: scope.generation,
            snapshotVersion: 1,
            likedContainerId: payload.likedGlobalCollectionId.isEmpty ? nil : payload.likedGlobalCollectionId,
            likedDirId: payload.likedListId,
            likedListVer: payload.likedListVer,
            likedTracks: payload.likedTracks,
            createdPlaylists: payload.createdPlaylists,
            collectedPlaylists: payload.collectedPlaylists,
            likedSongKeys: likedKeys,
            kugouFileIdByHash: fileIdMap,
            coverage: payload.isComplete ? .complete : (payload.likedTracks.count == 5000 ? .capped : .partial),
            lastSyncedAt: Date().timeIntervalSince1970
        )
    }
}

private struct LiveNeteaseFavoriteProvider: FavoriteSyncProvider {
    let mirrorStore: LibraryMirrorStore

    func capabilities(in scope: AccountScope) async -> LibraryCapabilities {
        .full
    }

    func status(of origin: TrackOrigin, in scope: AccountScope) async throws -> RemoteFavoriteState {
        guard let uid = Int(scope.accountKey), uid > 0 else { return .unknown }
        let cachedPid = await MainActor.run { mirrorStore.snapshot(for: .netease)?.likedContainerId }
        if let pid = cachedPid, !pid.isEmpty,
           let liveIds = try? await NativeNeteaseService.shared.fetchLikedPlaylistTrackIds(playlistId: pid, uid: uid) {
            return liveIds.contains(origin.songID) ? .liked : .unliked
        }
        let ids = try await NativeNeteaseService.shared.fetchUserLikedSongIds(uid: uid)
        return ids.contains(origin.songID) ? .liked : .unliked
    }

    func setFavorite(_ desired: Bool, track: TrackItem, origin: TrackOrigin, in scope: AccountScope) async throws -> FavoriteWriteReceipt {
        guard let uid = Int(scope.accountKey), uid > 0 else {
            throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "网易云未登录"])
        }
        let cachedPid = await MainActor.run { mirrorStore.snapshot(for: .netease)?.likedContainerId }
        let ok = try await NativeNeteaseService.shared.setSongFavorite(
            songId: origin.songID,
            like: desired,
            uid: uid,
            likedPlaylistId: cachedPid
        )
        return ok ? .confirmed : .accepted
    }
}

private struct LiveQqFavoriteProvider: FavoriteSyncProvider {
    let mirrorStore: LibraryMirrorStore

    func capabilities(in scope: AccountScope) async -> LibraryCapabilities {
        .full
    }

    func status(of origin: TrackOrigin, in scope: AccountScope) async throws -> RemoteFavoriteState {
        guard let snapshot = await mirrorStore.snapshot(for: .qq),
              snapshot.accountKey == scope.accountKey, snapshot.generation == scope.generation else { return .unknown }
        return try await NativeQqService.shared.favoriteStatus(
            origin: origin, disstid: snapshot.likedContainerId ?? "", accountKey: scope.accountKey
        )
    }

    func setFavorite(_ desired: Bool, track: TrackItem, origin: TrackOrigin, in scope: AccountScope) async throws -> FavoriteWriteReceipt {
        let dirId = await MainActor.run { mirrorStore.snapshot(for: .qq)?.likedDirId ?? 201 }
        let ok = try await NativeQqService.shared.setSongFavorite(track: track, like: desired, likedDirId: dirId, expectedAccountKey: scope.accountKey)
        return ok ? .confirmed : .accepted
    }
}

private struct LiveKugouFavoriteProvider: FavoriteSyncProvider {
    let mirrorStore: LibraryMirrorStore

    func capabilities(in scope: AccountScope) async -> LibraryCapabilities {
        .full
    }

    func status(of origin: TrackOrigin, in scope: AccountScope) async throws -> RemoteFavoriteState {
        guard let snapshot = await mirrorStore.snapshot(for: .kugou),
              snapshot.accountKey == scope.accountKey, snapshot.generation == scope.generation else { return .unknown }
        let page = try await NativeKugouService.shared.fetchUserPlaylistTracksWithStatus(
            globalCollectionId: snapshot.likedContainerId ?? "", listId: snapshot.likedDirId ?? 2,
            maxTracks: 100, expectedAccountKey: scope.accountKey
        )
        let found = page.tracks.contains { $0.resolvedOrigin.strictKey == origin.strictKey }
        return .fromPage(found: found, complete: page.isComplete)
    }

    func setFavorite(_ desired: Bool, track: TrackItem, origin: TrackOrigin, in scope: AccountScope) async throws -> FavoriteWriteReceipt {
        let (cachedListId, cachedListVer, cachedFileId) = await MainActor.run { () -> (Int?, Int?, String?) in
            let snap = mirrorStore.snapshot(for: .kugou)
            let fid = snap?.kugouFileIdByHash[origin.songID.lowercased()]
            return (snap?.likedDirId, snap?.likedListVer, fid)
        }
        var resolvedListId = cachedListId ?? 0
        var resolvedListVer = cachedListVer ?? 0
        var resolvedFileId = cachedFileId.flatMap { (Int64($0) ?? 0) > 0 ? $0 : nil }
        if resolvedListId <= 0 || (!desired && (resolvedFileId == nil || resolvedFileId?.isEmpty == true)) {
            if let payload = try? await NativeKugouService.shared.fetchUserLibraryOverview(expectedAccountKey: scope.accountKey) {
                if resolvedListId <= 0 {
                    resolvedListId = payload.likedListId
                    resolvedListVer = payload.likedListVer
                }
                if !desired && (resolvedFileId == nil || resolvedFileId?.isEmpty == true) {
                    resolvedFileId = payload.likedTracks.first(where: { $0.resolvedOrigin.songID.lowercased() == origin.songID.lowercased() })?.kugouFileId
                }
            }
        }
        let res = try await NativeKugouService.shared.setSongFavorite(
            track: track,
            like: desired,
            likedListId: resolvedListId > 0 ? resolvedListId : 2,
            likedListVer: resolvedListVer,
            likedFileIdHint: resolvedFileId,
            expectedAccountKey: scope.accountKey
        )
        if desired, res.ok, let newFid = res.fileId, (Int64(newFid) ?? 0) > 0 {
            await MainActor.run {
                mirrorStore.cacheKugouFileId(newFid, forHash: origin.songID, in: scope)
            }
        }
        return res.ok ? .confirmed : .accepted
    }
}
