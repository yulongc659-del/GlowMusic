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

/// 支持的可同步国内平台枚举（资料库中三个平台独立分区展示）
enum SyncPlatform: String, CaseIterable, Identifiable, Codable, Sendable {
    case netease
    case qq
    case kugou

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .netease: return "网易云音乐"
        case .qq: return "QQ 音乐"
        case .kugou: return "酷狗概念版"
        }
    }

    var shortName: String {
        switch self {
        case .netease: return "网易云"
        case .qq: return "QQ 音乐"
        case .kugou: return "酷狗"
        }
    }

    var likedListTitle: String {
        switch self {
        case .netease: return "网易云 · 我喜欢"
        case .qq: return "QQ 音乐 · 我喜欢"
        case .kugou: return "酷狗 · 我喜欢"
        }
    }

    var systemIcon: String {
        switch self {
        case .netease: return "heart.circle.fill"
        case .qq: return "music.note.list"
        case .kugou: return "headphones.circle.fill"
        }
    }
}

/// 平台个人资料库拉取协议（支持在单元测试中注入假服务，不访问真实账号）
protocol AccountLibraryProvider: Sendable {
    func fetchSnapshot(for scope: AccountScope) async throws -> PlatformLibrarySnapshot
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

/// 按账号严格隔离的三平台只读镜像存储：
/// - 独立持久化到 Application Support/GlowMusic/mirrors/，不含任何 Cookie/Token，也绝不混入本地 LibraryBackupBundle
/// - 刷新失败时保留上一份完整快照，绝不把网络错误/分页中断变成空数组覆盖旧数据 (L01 / L02)
/// - 换号或退出登录立即清理旧账号内存与磁盘镜像 (L04)
@Observable
@MainActor
final class LibraryMirrorStore {
    private(set) var snapshots: [SyncPlatform: PlatformLibrarySnapshot] = [:]
    private(set) var loadingPlatforms: Set<SyncPlatform> = []
    private(set) var lastErrors: [SyncPlatform: String] = [:]
    private(set) var activeScopes: [SyncPlatform: AccountScope] = [:]

    private var generations: [SyncPlatform: UInt64] = [.netease: 0, .qq: 0, .kugou: 0]
    private let providers: [SyncPlatform: any AccountLibraryProvider]
    private let storageDirectory: URL

    init(
        providers: [SyncPlatform: any AccountLibraryProvider]? = nil,
        storageDirectory: URL? = nil
    ) {
        self.providers = providers ?? [
            .netease: LiveNeteaseLibraryProvider(),
            .qq: LiveQqLibraryProvider(),
            .kugou: LiveKugouLibraryProvider(),
        ]
        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.storageDirectory = storageDirectory ?? baseDir.appendingPathComponent("GlowMusic/mirrors", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.storageDirectory, withIntermediateDirectories: true)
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

    /// 绑定或更新账号作用域：
    /// - 同账号不重复递增 generation
    /// - 换号或登出立即递增 generation 并隔离清理旧快照
    @discardableResult
    func updateAccount(platform: SyncPlatform, accountKey: String?) -> AccountScope? {
        let trimmed = (accountKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if activeScopes[platform] != nil || snapshots[platform] != nil {
                generations[platform] = (generations[platform] ?? 0) &+ 1
                let oldAccount = activeScopes[platform]?.accountKey
                activeScopes.removeValue(forKey: platform)
                snapshots.removeValue(forKey: platform)
                lastErrors.removeValue(forKey: platform)
                loadingPlatforms.remove(platform)
                if let oldAccount, !oldAccount.isEmpty {
                    deletePersistedSnapshot(platform: platform, accountKey: oldAccount)
                }
            }
            return nil
        }

        if let existing = activeScopes[platform], existing.accountKey == trimmed {
            return existing
        }

        // 账号变更：先清理旧账号内存与磁盘，递增 generation 后再加载新账号本地快照
        if let oldAccount = activeScopes[platform]?.accountKey, oldAccount != trimmed {
            deletePersistedSnapshot(platform: platform, accountKey: oldAccount)
        }
        let nextGen = (generations[platform] ?? 0) &+ 1
        generations[platform] = nextGen
        let scope = AccountScope(provider: platform.rawValue, accountKey: trimmed, generation: nextGen)
        activeScopes[platform] = scope
        lastErrors.removeValue(forKey: platform)
        if let loaded = loadPersistedSnapshot(platform: platform, accountKey: trimmed), loaded.accountKey == trimmed {
            var restored = loaded
            restored.generation = nextGen
            snapshots[platform] = restored
        } else {
            snapshots.removeValue(forKey: platform)
        }
        return scope
    }

    /// 判断曲目是否在原平台已喜欢（仅在拥有有效镜像快照时返回确定状态，否则 unknown）
    func remoteFavoriteState(for origin: TrackOrigin) -> RemoteFavoriteState {
        guard let platform = SyncPlatform(rawValue: origin.provider.lowercased()),
              let snap = snapshots[platform],
              snap.coverage != .unknown,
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
        guard !fileId.isEmpty, activeScopes[.kugou] == scope else { return }
        var snap = snapshots[.kugou] ?? PlatformLibrarySnapshot.empty(
            provider: scope.provider,
            accountKey: scope.accountKey,
            generation: scope.generation
        )
        snap.kugouFileIdByHash[hash.lowercased()] = fileId
        snapshots[.kugou] = snap
        persistSnapshot(snap, platform: .kugou)
    }

    /// 供 FavoriteCoordinator 写后本地即时镜像对齐（绝不再次触发远端写入）
    func applyConfirmedFavorite(_ liked: Bool, track: TrackItem, origin: TrackOrigin, in scope: AccountScope) {
        guard let platform = SyncPlatform(rawValue: scope.provider),
              activeScopes[platform] == scope else { return }
        var snap = snapshots[platform] ?? PlatformLibrarySnapshot.empty(
            provider: scope.provider,
            accountKey: scope.accountKey,
            generation: scope.generation
        )
        if liked {
            snap.likedSongKeys.insert(origin.strictKey)
            if !snap.likedTracks.contains(where: { $0.resolvedOrigin.strictKey == origin.strictKey }) {
                var inserted = track
                inserted.origin = origin
                snap.likedTracks.insert(inserted, at: 0)
            }
        } else {
            snap.likedSongKeys.remove(origin.strictKey)
            snap.likedTracks.removeAll { $0.resolvedOrigin.strictKey == origin.strictKey }
        }
        snap.snapshotVersion &+= 1
        snapshots[platform] = snap
        persistSnapshot(snap, platform: platform)
    }

    /// 刷新单个已登录平台的「我喜欢」与个人歌单镜像（若中途换号或拉取失败，绝不覆盖旧完整快照）
    func refresh(platform: SyncPlatform, force: Bool = false) async {
        guard let scope = activeScopes[platform],
              let provider = providers[platform] else {
            return
        }
        if !force, let existing = snapshots[platform],
           existing.coverage == .complete,
           Date().timeIntervalSince1970 - existing.lastSyncedAt < 90 {
            return
        }
        loadingPlatforms.insert(platform)
        defer { loadingPlatforms.remove(platform) }

        do {
            var fresh = try await provider.fetchSnapshot(for: scope)
            // 提交前二次校验账号代次，防止慢请求覆盖换号或登出后的新状态
            guard activeScopes[platform] == scope else { return }
            fresh.generation = scope.generation
            fresh.snapshotVersion = (snapshots[platform]?.snapshotVersion ?? 0) &+ 1
            fresh.lastSyncedAt = Date().timeIntervalSince1970
            snapshots[platform] = fresh
            lastErrors.removeValue(forKey: platform)
            persistSnapshot(fresh, platform: platform)
        } catch {
            guard activeScopes[platform] == scope else { return }
            // 页面快速跳转导致的任务取消（CancellationError / NSURLErrorCancelled）属正常生命周期，绝不显示为橙色“已取消”错误
            if error is CancellationError { return }
            if let urlErr = error as? URLError, urlErr.code == .cancelled { return }
            if (error as NSError).code == NSURLErrorCancelled { return }
            // L01: 失败时保留旧完整快照，仅记录错误文案
            lastErrors[platform] = error.localizedDescription
        }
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

    private func snapshotFileURL(platform: SyncPlatform, accountKey: String) -> URL {
        let safeKey = accountKey.replacingOccurrences(of: #"[^A-Za-z0-9_-]"#, with: "_", options: .regularExpression)
        return storageDirectory.appendingPathComponent("mirror-\(platform.rawValue)-\(safeKey).json")
    }

    private func persistSnapshot(_ snapshot: PlatformLibrarySnapshot, platform: SyncPlatform) {
        let url = snapshotFileURL(platform: platform, accountKey: snapshot.accountKey)
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func loadPersistedSnapshot(platform: SyncPlatform, accountKey: String) -> PlatformLibrarySnapshot? {
        let url = snapshotFileURL(platform: platform, accountKey: accountKey)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PlatformLibrarySnapshot.self, from: data)
    }

    private func deletePersistedSnapshot(platform: SyncPlatform, accountKey: String) {
        let url = snapshotFileURL(platform: platform, accountKey: accountKey)
        try? FileManager.default.removeItem(at: url)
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
    /// 每个平台是否启用「点喜欢自动同步到原 App」（按平台独立控制，已登录默认开启，可随时关闭）
    var syncEnabledByPlatform: [SyncPlatform: Bool] = [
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
    private var inFlightTasks: [String: Task<Void, Never>] = [:]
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
            .netease: LiveNeteaseFavoriteProvider(mirrorStore: mirrorStore),
            .qq: LiveQqFavoriteProvider(mirrorStore: mirrorStore),
            .kugou: LiveKugouFavoriteProvider(mirrorStore: mirrorStore),
        ]
        for p in SyncPlatform.allCases {
            let k = Self.syncPrefKeyPrefix + p.rawValue
            if defaults.object(forKey: k) != nil {
                syncEnabledByPlatform[p] = defaults.bool(forKey: k)
            }
        }
    }

    func isSyncEnabled(for platform: SyncPlatform) -> Bool {
        syncEnabledByPlatform[platform] ?? true
    }

    func setSyncEnabled(_ enabled: Bool, for platform: SyncPlatform) {
        syncEnabledByPlatform[platform] = enabled
        defaults.set(enabled, forKey: Self.syncPrefKeyPrefix + platform.rawValue)
        if !enabled {
            cancelPendingTasks(for: platform)
        }
    }

    /// 账号切换或退出时调用：立即取消并清理该平台的全部在途与排队任务，绝不向新账号补发 (F05)
    func cancelPendingTasks(for platform: SyncPlatform) {
        let prefix = "\(platform.rawValue):"
        let affected = outbox.keys.filter { $0.hasPrefix(prefix) }
        for k in affected {
            inFlightTasks[k]?.cancel()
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

    /// 统一判断某首歌当前是否处于已喜欢状态（兼顾本地收藏 + 已登录原平台镜像红心 + 待处理目标）
    func isTrackLiked(_ track: TrackItem) -> Bool {
        let origin = track.resolvedOrigin
        if let platform = SyncPlatform(rawValue: origin.provider.lowercased()),
           let scope = mirrorStore.activeScope(for: platform) {
            let opKey = "\(scope.storageKey)|\(origin.strictKey)"
            if let pending = outbox[opKey] {
                return pending.desired
            }
        }
        if let confirmed = confirmedRemoteByOriginKey[origin.strictKey] {
            if confirmed == .liked { return true }
            if confirmed == .unliked && !library.isFavorite(track) { return false }
        }
        if library.isFavorite(track) { return true }
        return mirrorStore.remoteFavoriteState(for: origin) == .liked
    }

    func syncRecord(for track: TrackItem) -> FavoriteSyncRecord {
        let origin = track.resolvedOrigin
        let local = library.isFavorite(track)
        let remote = confirmedRemoteByOriginKey[origin.strictKey] ?? mirrorStore.remoteFavoriteState(for: origin)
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
            let msg = desired ? "已加入 Glow Music 喜爱歌曲" : "已从本地喜爱移除"
            lastSyncNotice = msg
            return msg
        }

        guard let scope = mirrorStore.activeScope(for: platform) else {
            let msg = desired
                ? "已保存到本机（\(platform.shortName)未登录）"
                : "已从本地移除（\(platform.shortName)未登录）"
            lastSyncNotice = msg
            return msg
        }

        guard isSyncEnabled(for: platform) else {
            let msg = desired ? "已保存到本机（已关闭\(platform.shortName)同步）" : "已从本地移除"
            lastSyncNotice = msg
            return msg
        }

        // 3) 写入或合并 Outbox 意图（使用固定目标值 desired，绝不存 toggle）
        revisionCounter &+= 1
        let rev = revisionCounter
        let opKey = "\(scope.storageKey)|\(origin.strictKey)"

        if var existing = outbox[opKey], inFlightTasks[opKey] == nil {
            // 尚未发出请求时，直接原地覆盖为最新目标
            existing.desired = desired
            existing.revision = rev
            existing.track = track
            existing.attempts = 0
            outbox[opKey] = existing
        } else {
            outbox[opKey] = FavoriteOutboxItem(
                key: opKey,
                scope: scope,
                origin: origin,
                track: track,
                desired: desired,
                revision: rev,
                attempts: 0,
                lastError: nil
            )
        }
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
                await t.value
            }
        }
    }

    private func startDispatchLoop(for opKey: String, platform: SyncPlatform) {
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.inFlightTasks.removeValue(forKey: opKey)
                self.pendingKeys.remove(opKey)
            }

            while !Task.isCancelled {
                guard let item = self.outbox[opKey] else { break }
                // 出队前重新核验账号作用域、代次与开关 (F05)
                guard self.mirrorStore.activeScope(for: platform) == item.scope,
                      self.isSyncEnabled(for: platform),
                      let provider = self.providers[platform] else {
                    self.outbox.removeValue(forKey: opKey)
                    break
                }

                // 核验平台当前方向能力（绝不从能添加推断能取消，也不在不支持取消时误报远端已取消 F04）
                let caps = await provider.capabilities(in: item.scope)
                guard !Task.isCancelled, self.mirrorStore.activeScope(for: platform) == item.scope else {
                    self.outbox.removeValue(forKey: opKey)
                    break
                }
                if (item.desired && !caps.addFavorite) || (!item.desired && !caps.removeFavorite) {
                    if self.outbox[opKey]?.revision == item.revision {
                        self.outbox.removeValue(forKey: opKey)
                        let tip = item.desired
                            ? "\(platform.shortName)暂不支持远端添加喜欢，已仅保存本地"
                            : "\(platform.shortName)暂不支持远端取消喜欢，已仅取消本地"
                        self.lastErrorByOriginKey[item.origin.strictKey] = tip
                        self.lastSyncNotice = tip
                    }
                    continue
                }

                // 执行带有限退避与超时回读的远端写入
                var succeeded = false
                var attempt = 0
                var lastErrMsg: String?

                while attempt <= self.maxRetries && !Task.isCancelled {
                    // 发送前再次核对是否已有更新意图或已换号
                    guard self.mirrorStore.activeScope(for: platform) == item.scope,
                          self.isSyncEnabled(for: platform) else {
                        self.outbox.removeValue(forKey: opKey)
                        return
                    }
                    if let latest = self.outbox[opKey], latest.revision != item.revision {
                        break
                    }

                    do {
                        let receipt = try await provider.setFavorite(
                            item.desired,
                            track: item.track,
                            origin: item.origin,
                            in: item.scope
                        )
                        // 回包时核对账号代次与 revision (F02 / F05)
                        guard self.mirrorStore.activeScope(for: platform) == item.scope else {
                            self.outbox.removeValue(forKey: opKey)
                            return
                        }
                        if receipt == .confirmed {
                            self.confirmedRemoteByOriginKey[item.origin.strictKey] = item.desired ? .liked : .unliked
                            self.mirrorStore.applyConfirmedFavorite(item.desired, track: item.track, origin: item.origin, in: item.scope)
                        }
                        succeeded = true
                        break
                    } catch {
                        let nsErr = error as NSError
                        lastErrMsg = error.localizedDescription

                        // 鉴权失效 / 权限不足 / 参数无效立即停止，不重试
                        if nsErr.code == 401 || nsErr.code == 403 || nsErr.code == 400 {
                            break
                        }

                        // 超时或网络不确定时，先回读远端真实状态，已生效则直接确认避免重复写 (F05)
                        if caps.readFavorite,
                           let remoteNow = try? await provider.status(of: item.origin, in: item.scope) {
                            let expected: RemoteFavoriteState = item.desired ? .liked : .unliked
                            if remoteNow == expected {
                                guard self.mirrorStore.activeScope(for: platform) == item.scope else {
                                    self.outbox.removeValue(forKey: opKey)
                                    return
                                }
                                self.confirmedRemoteByOriginKey[item.origin.strictKey] = expected
                                self.mirrorStore.applyConfirmedFavorite(item.desired, track: item.track, origin: item.origin, in: item.scope)
                                succeeded = true
                                break
                            }
                        }

                        attempt += 1
                        if attempt <= self.maxRetries {
                            let delay = self.retryBaseDelayNs * UInt64(1 << (attempt - 1))
                            try? await Task.sleep(nanoseconds: delay)
                        }
                    }
                }

                // 若在途期间用户又有新点击（revision 变化），保留新意图进入下一轮补偿；否则清理当前项
                if let latest = self.outbox[opKey], latest.revision != item.revision {
                    continue
                }
                self.outbox.removeValue(forKey: opKey)

                if succeeded {
                    self.lastErrorByOriginKey.removeValue(forKey: item.origin.strictKey)
                    let okMsg = item.desired
                        ? "已同步喜欢到\(platform.displayName)"
                        : "已从\(platform.displayName)取消喜欢"
                    self.lastSyncNotice = okMsg
                    self.onSyncResultNotice?(okMsg)
                } else if let lastErrMsg {
                    self.lastErrorByOriginKey[item.origin.strictKey] = lastErrMsg
                    let failMsg = "\(platform.shortName)同步失败：\(lastErrMsg)"
                    self.lastSyncNotice = failMsg
                    self.onSyncResultNotice?(failMsg)
                }
                break
            }
        }
        inFlightTasks[opKey] = task
    }
}

// MARK: - Live Platform Providers (网易云 / QQ 音乐 / 酷狗概念版)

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
            coverage: .complete,
            lastSyncedAt: Date().timeIntervalSince1970
        )
    }
}

private struct LiveQqLibraryProvider: AccountLibraryProvider {
    func fetchSnapshot(for scope: AccountScope) async throws -> PlatformLibrarySnapshot {
        let payload = try await NativeQqService.shared.fetchUserLibraryOverview()
        var likedKeys = Set<String>()
        likedKeys.reserveCapacity(payload.likedTracks.count)
        for t in payload.likedTracks {
            likedKeys.insert(t.resolvedOrigin.strictKey)
        }
        let coverage: SyncCoverage = payload.likedDisstid.isEmpty ? .partial : .complete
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
        let payload = try await NativeKugouService.shared.fetchUserLibraryOverview()
        var likedKeys = Set<String>()
        var fileIdMap: [String: String] = [:]
        likedKeys.reserveCapacity(payload.likedTracks.count)
        for t in payload.likedTracks {
            let origin = t.resolvedOrigin
            likedKeys.insert(origin.strictKey)
            if let fid = t.kugouFileId, !fid.isEmpty {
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
            coverage: .complete,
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
           let liveIds = try? await NativeNeteaseService.shared.fetchLikedPlaylistTrackIds(playlistId: pid) {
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
        let payload = try await NativeQqService.shared.fetchUserLibraryOverview()
        let exists = payload.likedTracks.contains { $0.resolvedOrigin.strictKey == origin.strictKey }
        return exists ? .liked : .unliked
    }

    func setFavorite(_ desired: Bool, track: TrackItem, origin: TrackOrigin, in scope: AccountScope) async throws -> FavoriteWriteReceipt {
        let dirId = await MainActor.run { mirrorStore.snapshot(for: .qq)?.likedDirId ?? 201 }
        let ok = try await NativeQqService.shared.setSongFavorite(track: track, like: desired, likedDirId: dirId)
        return ok ? .confirmed : .accepted
    }
}

private struct LiveKugouFavoriteProvider: FavoriteSyncProvider {
    let mirrorStore: LibraryMirrorStore

    func capabilities(in scope: AccountScope) async -> LibraryCapabilities {
        .full
    }

    func status(of origin: TrackOrigin, in scope: AccountScope) async throws -> RemoteFavoriteState {
        let payload = try await NativeKugouService.shared.fetchUserLibraryOverview()
        let exists = payload.likedTracks.contains { $0.resolvedOrigin.strictKey == origin.strictKey }
        return exists ? .liked : .unliked
    }

    func setFavorite(_ desired: Bool, track: TrackItem, origin: TrackOrigin, in scope: AccountScope) async throws -> FavoriteWriteReceipt {
        let (cachedListId, cachedListVer, cachedFileId) = await MainActor.run { () -> (Int?, Int?, String?) in
            let snap = mirrorStore.snapshot(for: .kugou)
            let fid = snap?.kugouFileIdByHash[origin.songID.lowercased()]
            return (snap?.likedDirId, snap?.likedListVer, fid)
        }
        var resolvedListId = cachedListId ?? 0
        var resolvedListVer = cachedListVer ?? 0
        var resolvedFileId = cachedFileId ?? track.kugouFileId
        if resolvedListId <= 0 || (!desired && (resolvedFileId == nil || resolvedFileId?.isEmpty == true)) {
            if let payload = try? await NativeKugouService.shared.fetchUserLibraryOverview() {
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
            likedFileIdHint: resolvedFileId
        )
        if res.ok, let newFid = res.fileId, !newFid.isEmpty {
            await MainActor.run {
                mirrorStore.cacheKugouFileId(newFid, forHash: origin.songID, in: scope)
            }
        }
        return res.ok ? .confirmed : .accepted
    }
}
