import Foundation
import MediaPlayer
import Observation
import SwiftUI
import UIKit

/// Glow Music 全局核心状态协调器：
/// 统筹播放队列、AVPlayer/演示时钟/Apple Music 联动、Codex 歌词舞台同步、专辑封面取色、调参与手动特效、Bridge 曲库与设置
@Observable
@MainActor
final class PlayerStore {
    let library: LibraryStore
    let mirrorStore: LibraryMirrorStore
    let favoriteCoordinator: FavoriteCoordinator
    let systemVolume: SystemVolumeController
    let audio = AudioEngine()
    let stage = LyricStageController()

    /// 跨 Tab / 播放页「前往艺人 / 前往专辑」待执行的路由目标
    var pendingRouteTarget: CatalogRouteTarget? = nil
    /// 播放页收起动画完成后立即交付给前台 NavigationStack 的路由目标（避免被 fullScreen 遮盖时 push 卡黑）
    var deferredRouteAfterDismiss: CatalogRouteTarget? = nil

    // MARK: - Playback State
    var currentTrack: TrackItem?
    var queue: [TrackItem] = []
    var queueIndex: Int = 0
    var isPlaying: Bool = false {
        didSet {
            if isPlaying != oldValue {
                refreshIdleTimerState()
            }
        }
    }
    var currentTimeSec: Double = 0
    var durationSec: Double = 0
    /// 播控进度条单调平滑锚点（仅在状态变化、跳转或真实大漂移时更新，杜绝轮询跳帧与秒数忽快忽慢）
    var progressAnchor: PlaybackProgressAnchor = .zero
    /// 与 iOS 系统真实输出音量实时双向同步（[0..1]）
    var volume: Float = 1.0
    /// 当前音频输出路由名称（如 AirPods Pro / iPhone / iPad），随系统路由实时刷新
    var audioRouteName: String = SystemVolumeController.readCurrentAudioRouteName()
    var isShuffled: Bool = false
    var repeatMode: RepeatMode = .off
    var qualityBadge: String = "无损"

    // MARK: - UI & Sheet Presentation
    var isPlayerExpanded: Bool = false {
        didSet {
            if isPlayerExpanded != oldValue {
                refreshIdleTimerState()
            }
        }
    }
    var showLyrics: Bool = false {
        didSet {
            if showLyrics != oldValue {
                stage.setLyricsLayerVisible(showLyrics)
                refreshIdleTimerState()
            }
        }
    }
    var showTranslation: Bool = true
    var isBrowsingLyrics: Bool = false
    var lyricStatusText: String = "等待歌词"
    var lyricSourceLabel: String = ""
    /// 当前曲目实际命中的具体词源（自动匹配成功后更新，供播放页菜单自动勾选）
    var currentMatchedLyricSource: LyricSourcePref? = nil
    var stageErrorCode: String? = nil
    var stageReady: Bool = false
    var statusBanner: String? = nil
    /// 最近一次上游音频加载/播放失败错误文案，与正常暂停明确区分 (F21)
    var playbackErrorText: String? = nil

    // MARK: - Dynamic Album Artwork & Colors
    var currentArtworkImage: UIImage? {
        didSet {
            if let img = currentArtworkImage {
                stage.updateArtwork(img)
            } else if currentTrack == nil {
                stage.updateArtwork(nil)
            }
        }
    }
    var currentCoverDataUrl: String?
    var albumPalette: AlbumPalette = .defaultDarkVelvet {
        didSet {
            stage.updatePalette(albumPalette)
        }
    }

    // MARK: - Lyric Engine Config & Manual Glow
    var engineConfig: EngineConfig = .default
    var lyricOffsetSec: Double = 0.0
    var manualGlowBackup: [String: [ManualGlowMark]] = [:]
    /// 单曲繁简转换偏好（按 track.canonicalKey 独立持久化，默认保持原样）
    var trackChineseScriptModes: [String: ChineseScriptMode] = [:]
    /// 单曲独立词源偏好（按 track.canonicalKey 独立持久化，未单独设置时默认跟随自动最优/全局默认词源）
    var trackLyricSourcePrefs: [String: LyricSourcePref] = [:]

    // MARK: - Bridge & Settings
    var bridgeBaseURL: String
    var bridgeOnline: Bool = false
    var bridgeSettings: BridgeAppSettings = .default
    var kugouQuality: KugouQuality = .flac
    var accounts: AccountsState = .empty
    /// 系统 Apple Music 媒体资料库授权状态（免费证书通过 MediaPlayer 直接同步资料库与歌单）
    var appleMusicLibraryAuth: AppleMusicLibraryAuthState = AppleMusicLibraryService.currentAuthorizationState()
    var appleMusicSyncEnabled: Bool = false
    var lyricEngineMode: LyricEngineMode = .auto
    var stageRendererBackend: StageRendererBackend = .metal
    var stageRenderProfile: StageRenderProfile = .balanced
    var keepScreenAwakeOnLyrics: Bool = true
    /// 手机登录凭据默认仅保留在本机 Keychain，不自动同步到桌面桥接（需显式开启）(F12)
    var syncCredentialsToBridge: Bool = false

    // MARK: - Catalog & Official Charts Cache
    var homeShelves: [CatalogShelf] = []
    var officialCharts: [CatalogCard] = []
    var recommendedPlaylists: [CatalogCard] = []
    var catalogBackend: String = "netease"
    var isLoadingCatalog: Bool = false
    var searchHistory: [String] = []
    private var cachedHomeShelvesByBackend: [String: [CatalogShelf]] = [:]
    /// 歌单/榜单详情内存缓存（按 backend|kind|id 键缓存，防止从全屏播放页返回或重进歌单时重新加载丢滚动位置）
    @ObservationIgnored private var catalogDetailCache: [String: CatalogDetail] = [:]
    @ObservationIgnored private var catalogDetailCacheOrder: [String] = []

    /// 艺人/专辑详情带 TTL(15m) + LRU(48) 缓存与在途并发合并，杜绝预取撞车、同名串页和无限增长
    private struct TimedProfileCacheEntry<T> {
        var value: T
        var storedAt: Date
        var lastAccessTick: UInt64
    }
    private static let profileCacheMaxEntries = 48
    private static let profileCacheTTLSec: TimeInterval = 900
    @ObservationIgnored private var profileCacheTick: UInt64 = 0
    @ObservationIgnored private var profileLoadGeneration: UInt64 = 0
    @ObservationIgnored private var artistProfileCache: [String: TimedProfileCacheEntry<ArtistProfile>] = [:]
    @ObservationIgnored private var albumProfileCache: [String: TimedProfileCacheEntry<AlbumProfile>] = [:]
    @ObservationIgnored private var inFlightArtistLoads: [String: (generation: UInt64, task: Task<ArtistProfile, Error>)] = [:]
    @ObservationIgnored private var inFlightAlbumLoads: [String: (generation: UInt64, task: Task<AlbumProfile, Error>)] = [:]
    @ObservationIgnored private var inflightEnrichKeys: Set<String> = []
    /// 启动恢复最近一次听的歌时为 true：仅展示封面/标题与歌词不自动出声，点播放时无缝走完整起播解析
    private(set) var isCurrentTrackPendingLoad: Bool = false
    /// 绑定当前曲目会话的待生效跳转目标（覆盖冷启动恢复首点歌词、URL 解析中提前点词与连点只认最后一次）
    @ObservationIgnored private var pendingSeekIntent: (sessionId: Int, trackKey: String, seconds: Double, autoPlay: Bool)?

    // MARK: - Monotonic Clock Calibration for Codex Stage
    private var timelineSeq: Int = 0
    private var lastCalibrationSentAt: CFTimeInterval = 0
    private var lastSystemSnapshotAt: CFTimeInterval = 0
    private var lastStageVisualPaused: Bool = true
    private(set) var isAppForeground: Bool = true
    private var lastObservedSystemTrackId: String = ""
    private var playbackSessionId: Int = 0
    enum RecoveryStep { case original, downgraded, crossPlatform }
    private var recoveryStep: RecoveryStep = .original
    private var recovering = false
    private var pendingBackupStreamUrls: [URL] = []
    private var pendingBackupStreamHeaders: [String: String] = [:]
    private var pendingBackupStreamMime: String?
    private var currentStreamHost: String = ""
    private var triedSecondaryNeteaseRecovery: Bool = false
    private var isSwitchingTrack: Bool = false
    private var isPlayingAppQueue: Bool = false
    @ObservationIgnored private(set) var isUserScrubbing: Bool = false
    @ObservationIgnored private var lastScrubPreviewSentAt: CFTimeInterval = 0
    @ObservationIgnored private var lastScrubPreviewSec: Double = -1
    @ObservationIgnored private var suppressSystemClockUntil: CFTimeInterval = 0
    private var lastSentInsets: (top: CGFloat, bottom: CGFloat, left: CGFloat, right: CGFloat, widescreen: Bool) = (0, 0, 0, 0, false)
    private(set) var activeLyricTask: Task<Void, Never>?
    private var activeArtworkTask: Task<Void, Never>?
    private var activePlayResolutionTask: Task<Void, Never>?
    private var activeNextTrackPrefetchTask: Task<Void, Never>?
    private var activeBackgroundArtworkRepairTask: Task<Void, Never>?
    private let musicHub: NativeMusicHub
    private var currentLyricFormat: LyricFormat = .ttml
    private var currentLyricContent: String = ""
    private var currentTranslationLrc: String?
    private(set) var currentTrackDefaultChineseScript: DetectedChineseScript = .none
    @ObservationIgnored private var lastChineseScriptDetectKey: String = ""

    private let defaults: UserDefaults
    private let bridgeTransport: BridgeAPIClient.Transport?
    private let configKey = "glowmusic.engineConfig.v1"
    private let bridgeUrlKey = "glowmusic.bridgeURL.v1"
    private let offsetKey = "glowmusic.lyricOffset.v1"
    private let translationKey = "glowmusic.showTranslation.v1"
    private let manualGlowKey = "glowmusic.manualGlowBackup.v1"
    private let trackChineseScriptKey = "glowmusic.trackChineseScript.v1"
    private let trackLyricSourceKey = "glowmusic.trackLyricSourcePrefs.v1"
    private let perTrackLyricSourceMigratedKey = "glowmusic.perTrackLyricSourceMigrated.v1"
    private let searchHistoryKey = "glowmusic.searchHistory.v1"
    private let lyricEngineModeKey = "glowmusic.lyricEngineMode.v1"
    private let stageRendererBackendKey = "glowmusic.stageRendererBackend.v1"
    private let stageRenderProfileKey = "glowmusic.stageRenderProfile.v1"
    private let keepScreenAwakeKey = "glowmusic.keepScreenAwakeOnLyrics.v1"
    private let localStorefrontKey = "glowmusic.localStorefront.v1"
    private let localLyricSourceKey = "glowmusic.localLyricSource.v1"
    private let localAutoBackfillKey = "glowmusic.localAutoBackfill.v1"
    private let localNeQualityKey = "glowmusic.localNeQuality.v1"
    private let localQqQualityKey = "glowmusic.localQqQuality.v1"
    private let localKugouQualityKey = "glowmusic.localKugouQuality.v1"

    var api: BridgeAPIClient {
        BridgeAPIClient(baseURLString: bridgeBaseURL, transport: bridgeTransport)
    }

    init(
        library: LibraryStore,
        mirrorStore: LibraryMirrorStore? = nil,
        favoriteCoordinator: FavoriteCoordinator? = nil,
        systemVolume: SystemVolumeController? = nil,
        defaults: UserDefaults = .standard,
        bridgeTransport: BridgeAPIClient.Transport? = nil,
        musicHub: NativeMusicHub = .shared
    ) {
        let resolvedSystemVolume = systemVolume ?? .shared
        self.library = library
        self.musicHub = musicHub
        self.systemVolume = resolvedSystemVolume
        let resolvedMirror = mirrorStore ?? LibraryMirrorStore()
        self.mirrorStore = resolvedMirror
        self.favoriteCoordinator = favoriteCoordinator ?? FavoriteCoordinator(
            library: library,
            mirrorStore: resolvedMirror,
            defaults: defaults
        )
        self.defaults = defaults
        self.bridgeTransport = bridgeTransport
        self.bridgeBaseURL = defaults.string(forKey: "glowmusic.bridgeURL.v1") ?? BridgeAPIClient.defaultBaseURL
        self.volume = resolvedSystemVolume.volume
        self.audioRouteName = resolvedSystemVolume.routeName
        loadPersistedPreferences()
        wireAudioCallbacks()
        wireStageCallbacks()
        wireSystemVolumeCallbacks()
        AudioBeatAnalyzer.shared.setVisualConsumerActive(shouldStageVisualBeActive)
        self.favoriteCoordinator.onSyncResultNotice = { [weak self] notice in
            self?.showTransientBanner(notice)
            if notice.contains("失败") || notice.contains("异常") {
                HapticsManager.shared.actionError()
            }
        }

        // 启动时自动停留在最近一次播放的歌曲（暂停状态，不自动出声，点播放即无缝起播）
        if let lastPlayed = library.recent.first {
            self.queue = library.recent
            self.queueIndex = 0
            prepareRestoredTrackWithoutAutoplay(lastPlayed)
        }

        // 启动时若原生 Apple Music 正在播放，自动接管无损联动；若未播放则保持静默，不影响网易云/QQ/酷狗点播
        probeExternalAppleMusicIfNeeded()
    }

    // MARK: - Startup & Bridge / Native Refresh

    func bootstrap() async {
        // 启动即静默预热 TTML 词库索引到内存与 O(1) 哈希表，加速后续首次搜词
        Task(priority: .utility) {
            await NativeLyricsService.shared.prewarmIndexes()
        }
        // 启动后台清理超出 256 MiB 软限的过期封面磁盘缓存，保护资料库仍在引用的封面 (F19)
        let referencedArtworkURLs = (library.favorites + library.recent).map(\.artworkUrl)
        Task(priority: .utility) {
            _ = await ArtworkCacheActor.shared.pruneDiskCacheIfNeeded(preservingArtworkURLs: referencedArtworkURLs)
        }
        // 优先让当前页（首页与登录态）立即可用；历史补图延后在低优先级后台静默执行，避免与首屏搜索/首页抢占并发连接
        async let healthTask: Void = refreshBridgeHealthAndSettings()
        async let catalogTask: Void = loadCatalogAndCharts()
        _ = await (healthTask, catalogTask)

        activeBackgroundArtworkRepairTask?.cancel()
        activeBackgroundArtworkRepairTask = Task(priority: .utility) { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled, let self else { return }
            await self.repairMissingLibraryArtworks()
        }
    }

    /// 自动修复收藏夹与最近播放中缺失或旧沙盒失效的专辑封面（特别是历史 Apple Music 收藏）
    func repairMissingLibraryArtworks() async {
        let sf = bridgeSettings.storefront
        var candidates: [TrackItem] = []
        var pendingBatchUpdates: [(track: TrackItem, artworkUrl: String)] = []
        var seen: Set<String> = []
        let allItems = library.favorites + Array(library.recent.prefix(30))
        for item in allItems {
            let key = item.canonicalKey
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            guard item.backend != "local" else { continue }

            let art = item.artworkUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            if art.isEmpty {
                candidates.append(item)
            } else if art.hasPrefix("file://") || art.hasPrefix("local-art://") {
                if let migrated = ArtworkCacheActor.migratedLocalArtworkSchemeIfPresent(for: art) {
                    if migrated != art {
                        pendingBatchUpdates.append((track: item, artworkUrl: migrated))
                    }
                } else {
                    // 本地缓存文件已不存在，需要从远端补图
                    candidates.append(item)
                }
            }
        }
        if !pendingBatchUpdates.isEmpty {
            library.updateArtworksBatch(pendingBatchUpdates)
            pendingBatchUpdates.removeAll()
        }
        guard !candidates.isEmpty else { return }

        for item in candidates.prefix(25) {
            if Task.isCancelled { break }
            if let remoteArt = await musicHub.lookupItunesArtworkUrl(
                title: item.title,
                artist: item.artist,
                storefront: sf
            ) {
                pendingBatchUpdates.append((track: item, artworkUrl: remoteArt))
                if currentTrack?.canonicalKey == item.canonicalKey {
                    currentTrack?.artworkUrl = remoteArt
                    if currentArtworkImage == nil {
                        loadArtworkAndPalette(for: currentTrack ?? item)
                    }
                }
            }
        }
        if !pendingBatchUpdates.isEmpty {
            // 合并连续修图更新为单次后台原子写盘，避免主线程连写 25 次 (F22)
            library.updateArtworksBatch(pendingBatchUpdates)
        }
    }

    // 每个平台独立隔离凭据变更，旧扫码、旧校验和旧写入不能越过换号边界。
    @ObservationIgnored private var activeAppleMusicLibraryDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var mediaLibraryChangeObserver: NSObjectProtocol?
    @ObservationIgnored private var isObservingMediaLibraryChanges: Bool = false
    @ObservationIgnored private var accountRevision: [SyncPlatform: UInt64] = [:]
    @ObservationIgnored private var changingAccounts: Set<SyncPlatform> = []
    @ObservationIgnored private var qrKeys: [SyncPlatform: String] = [:]
    @ObservationIgnored private var refreshRevision: UInt64 = 0

    private func beginAccountChange(_ platform: SyncPlatform) -> UInt64 {
        accountRevision[platform, default: 0] &+= 1
        changingAccounts.insert(platform)
        qrKeys[platform] = nil
        favoriteCoordinator.cancelPendingTasks(for: platform)
        _ = mirrorStore.updateAccount(platform: platform, accountKey: nil)
        Task { await musicHub.clearStreamCache() }
        audio.clearLocalStreamCache()
        switch platform {
        case .appleMusic: break
        case .netease: accounts.netease = .empty
        case .qq: accounts.qq = .empty
        case .kugou: accounts.kugou = .empty
        }
        return accountRevision[platform, default: 0]
    }

    private func finishAccountChange(_ platform: SyncPlatform, revision: UInt64) {
        guard accountRevision[platform] == revision else { return }
        changingAccounts.remove(platform)
        accountRevision[platform, default: 0] &+= 1
    }

    func refreshBridgeHealthAndSettings() async {
        refreshRevision &+= 1
        let request = refreshRevision
        let revisions = accountRevision
        async let nativeNe = NativeNeteaseService.shared.verifyAccount()
        async let nativeQq = NativeQqService.shared.verifyAccount()
        async let nativeKg = NativeKugouService.shared.verifyAccount()
        async let healthTask = api.checkHealth()
        let (ne, qq, kg) = await (nativeNe, nativeQq, nativeKg)
        guard request == refreshRevision, !Task.isCancelled else { return }
        // 桥接端的登录凭据不能用于本机直连收藏。桥接离线也不阻塞本机镜像恢复。
        for platform in SyncPlatform.allCases where revisions[platform] == accountRevision[platform] && !changingAccounts.contains(platform) {
            switch platform {
            case .appleMusic:
                appleMusicLibraryAuth = AppleMusicLibraryService.currentAuthorizationState()
            case .netease: accounts.netease = ne
            case .qq: accounts.qq = qq
            case .kugou: accounts.kugou = kg
            }
        }
        startObservingAppleMusicLibraryChangesIfAuthorized()
        syncAccountScopesAndRefreshMirrors(triggerRefresh: true)
        let health = await healthTask
        guard request == refreshRevision else { return }
        bridgeOnline = health?.ok == true
        if bridgeOnline, let status = try? await api.fetchAccountStatus(),
           request == refreshRevision, let settings = status.settings {
            bridgeSettings = settings
            saveLocalLyricPreferences()
        }
    }

    // MARK: - Account Scopes, Mirror Refresh & Unified Favorite Sync

    /// 刷新系统 Apple Music 媒体资料库授权状态（如从系统设置返回前台后立即感知并自动拉取资料库与歌单）
    func refreshAppleMusicLibraryAuthState(triggerRefresh: Bool = true) {
        let next = AppleMusicLibraryService.currentAuthorizationState()
        let becameAuthorized = !appleMusicLibraryAuth.isAuthorized && next.isAuthorized
        appleMusicLibraryAuth = next
        startObservingAppleMusicLibraryChangesIfAuthorized()
        syncAccountScopesAndRefreshMirrors(triggerRefresh: triggerRefresh || becameAuthorized)
    }

    /// 请求系统 Apple Music 媒体资料库访问权限；授权成功后立即自动同步「喜爱歌曲」与个人歌单
    @discardableResult
    func requestAppleMusicLibraryAccess() async -> AppleMusicLibraryAuthState {
        let next = await AppleMusicLibraryService.requestAuthorization()
        appleMusicLibraryAuth = next
        startObservingAppleMusicLibraryChangesIfAuthorized()
        syncAccountScopesAndRefreshMirrors(triggerRefresh: false)
        if next.isAuthorized {
            await mirrorStore.refresh(platform: .appleMusic, force: true)
        }
        return next
    }

    private func startObservingAppleMusicLibraryChangesIfAuthorized() {
        #if !targetEnvironment(simulator)
        guard appleMusicLibraryAuth.isAuthorized, !isObservingMediaLibraryChanges else { return }
        isObservingMediaLibraryChanges = true
        MPMediaLibrary.default().beginGeneratingLibraryChangeNotifications()
        mediaLibraryChangeObserver = NotificationCenter.default.addObserver(
            forName: .MPMediaLibraryDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.appleMusicLibraryAuth.isAuthorized else { return }
                self.activeAppleMusicLibraryDebounceTask?.cancel()
                self.activeAppleMusicLibraryDebounceTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(1500))
                    guard !Task.isCancelled, let self, self.appleMusicLibraryAuth.isAuthorized else { return }
                    await self.mirrorStore.refresh(platform: .appleMusic, force: true)
                }
            }
        }
        #endif
    }

    /// 将当前各平台登录/授权状态同步到 LibraryMirrorStore，绑定/换号后自动拉取喜欢列表与个人歌单镜像
    func syncAccountScopesAndRefreshMirrors(triggerRefresh: Bool) {
        let amKey: String? = appleMusicLibraryAuth.isAuthorized ? "local-library" : nil
        let neKey: String? = (accounts.netease.loggedIn && accounts.netease.uid > 0) ? "\(accounts.netease.uid)" : nil
        let qqKey: String? = (accounts.qq.loggedIn && !accounts.qq.uin.isEmpty) ? accounts.qq.uin : nil
        let kgKey: String? = (accounts.kugou.loggedIn && !accounts.kugou.userid.isEmpty) ? accounts.kugou.userid : nil

        let prevNe = mirrorStore.activeScope(for: .netease)?.accountKey
        let prevQq = mirrorStore.activeScope(for: .qq)?.accountKey
        let prevKg = mirrorStore.activeScope(for: .kugou)?.accountKey

        if prevNe != neKey { favoriteCoordinator.cancelPendingTasks(for: .netease) }
        if prevQq != qqKey { favoriteCoordinator.cancelPendingTasks(for: .qq) }
        if prevKg != kgKey { favoriteCoordinator.cancelPendingTasks(for: .kugou) }

        _ = mirrorStore.updateAccount(platform: .appleMusic, accountKey: amKey)
        _ = mirrorStore.updateAccount(platform: .netease, accountKey: neKey)
        _ = mirrorStore.updateAccount(platform: .qq, accountKey: qqKey)
        _ = mirrorStore.updateAccount(platform: .kugou, accountKey: kgKey)

        if triggerRefresh {
            Task { @MainActor in
                await mirrorStore.refreshAllLoggedIn(force: false)
            }
        }
    }

    func isTrackInLocalLibrary(_ track: TrackItem) -> Bool {
        library.containsTrack(track)
    }

    @discardableResult
    func toggleLocalLibrary(_ track: TrackItem) -> Bool {
        let adding = !library.containsTrack(track)
        library.setMembership(adding, track: track)
        HapticsManager.shared.favoriteToggled(isActive: adding)
        showTransientBanner(adding ? "已添加到本地资料库" : "已从本地资料库移除")
        return adding
    }

    /// 喜欢状态与本地资料库成员身份分开。
    func isTrackFavorite(_ track: TrackItem) -> Bool {
        favoriteCoordinator.isTrackLiked(track)
    }

    /// 统一用户显式星标点击入口：即时更新本地收藏并按原曲来源平台后台同步红心
    @discardableResult
    func toggleTrackFavorite(_ track: TrackItem, showBanner: Bool = true) -> String {
        let msg = favoriteCoordinator.toggleFavorite(for: track)
        HapticsManager.shared.favoriteToggled(isActive: isTrackFavorite(track))
        if showBanner {
            showTransientBanner(msg)
        }
        return msg
    }

    // MARK: - Artist & Album Navigation / Profile Caching (Validated Keys + In-Flight Dedup + TTL/LRU)

    /// 规范化平台实体 ID：剔除空白、平台前缀与 "0"/"null" 占位值，避免无效 ID 被当成合法缓存键
    static func normalizedCatalogEntityID(_ raw: String, backend: String) -> String? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let b = backend.lowercased()
        cleaned = cleaned.replacingOccurrences(
            of: #"^(?:itunes:|apple:|ne:|netease:|qq:|kugou:|kg:)"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = cleaned.lowercased()
        if cleaned.isEmpty || lower == "0" || lower == "null" || lower == "undefined" || lower == "none" {
            return nil
        }
        if b == "netease" || b == "itunes" || b == "apple_music" || b == "smtc" {
            return cleaned.allSatisfy(\.isNumber) ? cleaned : nil
        }
        return cleaned
    }

    private static func normalizedCatalogBackend(_ backend: String) -> String {
        let b = backend.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if b == "apple_music" || b == "smtc" || b == "local" {
            return "itunes"
        }
        return b.isEmpty ? "netease" : b
    }

    private static func normalizedProfileToken(_ text: String) -> String {
        NativeLyricsCrypto.convertChineseScript(text, mode: .simplified, protectJapanese: false)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.diacriticInsensitive, .widthInsensitive, .caseInsensitive], locale: .current)
    }

    func artistProfileCacheKey(backend: String, id: String, name: String, storefront: StorefrontCode? = nil) -> String {
        let normB = Self.normalizedCatalogBackend(backend)
        let sf = (storefront ?? bridgeSettings.storefront).rawValue
        if let validId = Self.normalizedCatalogEntityID(id, backend: normB) {
            return "\(normB)|\(sf)|id:\(validId)"
        }
        return "\(normB)|\(sf)|name:\(Self.normalizedProfileToken(name))"
    }

    func albumProfileCacheKey(backend: String, id: String, title: String, artist: String, storefront: StorefrontCode? = nil) -> String {
        let normB = Self.normalizedCatalogBackend(backend)
        let sf = (storefront ?? bridgeSettings.storefront).rawValue
        if let validId = Self.normalizedCatalogEntityID(id, backend: normB) {
            return "\(normB)|\(sf)|id:\(validId)"
        }
        let normTitle = Self.normalizedProfileToken(title)
        let normArtist = Self.normalizedProfileToken(artist)
        return "\(normB)|\(sf)|title:\(normTitle)|artist:\(normArtist)"
    }

    private func readArtistCache(for key: String) -> ArtistProfile? {
        guard var entry = artistProfileCache[key] else { return nil }
        if Date().timeIntervalSince(entry.storedAt) > Self.profileCacheTTLSec {
            artistProfileCache.removeValue(forKey: key)
            return nil
        }
        profileCacheTick &+= 1
        entry.lastAccessTick = profileCacheTick
        artistProfileCache[key] = entry
        return entry.value
    }

    private func writeArtistCache(_ profile: ArtistProfile, keys: [String]) {
        // 仅缓存包含有效数据的档案，严禁把完全空白占位档案写入缓存
        let hasUsableContent = !profile.topSongs.isEmpty
            || !profile.albums.isEmpty
            || !profile.singlesAndEPs.isEmpty
            || !(profile.biography ?? "").isEmpty
            || !profile.artworkUrl.isEmpty
        guard hasUsableContent else { return }
        profileCacheTick &+= 1
        let now = Date()
        for key in Set(keys) where !key.isEmpty {
            artistProfileCache[key] = TimedProfileCacheEntry(value: profile, storedAt: now, lastAccessTick: profileCacheTick)
        }
        evictArtistCacheIfNeeded()
    }

    private func evictArtistCacheIfNeeded() {
        while artistProfileCache.count > Self.profileCacheMaxEntries {
            if let oldest = artistProfileCache.min(by: { $0.value.lastAccessTick < $1.value.lastAccessTick })?.key {
                artistProfileCache.removeValue(forKey: oldest)
            } else {
                break
            }
        }
    }

    private func readAlbumCache(for key: String) -> AlbumProfile? {
        guard var entry = albumProfileCache[key] else { return nil }
        if Date().timeIntervalSince(entry.storedAt) > Self.profileCacheTTLSec {
            albumProfileCache.removeValue(forKey: key)
            return nil
        }
        profileCacheTick &+= 1
        entry.lastAccessTick = profileCacheTick
        albumProfileCache[key] = entry
        return entry.value
    }

    private func writeAlbumCache(_ profile: AlbumProfile, keys: [String]) {
        guard !profile.tracks.isEmpty else { return }
        profileCacheTick &+= 1
        let now = Date()
        for key in Set(keys) where !key.isEmpty {
            albumProfileCache[key] = TimedProfileCacheEntry(value: profile, storedAt: now, lastAccessTick: profileCacheTick)
        }
        evictAlbumCacheIfNeeded()
    }

    private func evictAlbumCacheIfNeeded() {
        while albumProfileCache.count > Self.profileCacheMaxEntries {
            if let oldest = albumProfileCache.min(by: { $0.value.lastAccessTick < $1.value.lastAccessTick })?.key {
                albumProfileCache.removeValue(forKey: oldest)
            } else {
                break
            }
        }
    }

    func navigateToArtist(from track: TrackItem) {
        let primaryArtist = track.artist
            .components(separatedBy: CharacterSet(charactersIn: "/、,&"))
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? track.artist
        let backend = Self.normalizedCatalogBackend(track.backend)
        let validArtistId = Self.normalizedCatalogEntityID(track.artistId ?? "", backend: backend) ?? ""
        let target = CatalogRouteTarget.artist(
            backend: backend,
            id: validArtistId,
            name: primaryArtist.isEmpty ? track.artist : primaryArtist,
            artworkUrl: track.artworkUrl
        )
        prefetchRouteTarget(target)
        if isPlayerExpanded {
            deferredRouteAfterDismiss = target
            isPlayerExpanded = false
        } else {
            pendingRouteTarget = target
        }
    }

    func navigateToAlbum(from track: TrackItem) {
        let albumTitle = track.album.trimmingCharacters(in: .whitespacesAndNewlines)
        let backend = Self.normalizedCatalogBackend(track.backend)
        let validAlbumId = Self.normalizedCatalogEntityID(track.albumId ?? track.kugouAlbumId ?? "", backend: backend) ?? ""
        guard !albumTitle.isEmpty || !validAlbumId.isEmpty else { return }
        let target = CatalogRouteTarget.album(
            backend: backend,
            id: validAlbumId,
            title: albumTitle.isEmpty ? track.title : albumTitle,
            artist: track.artist,
            artworkUrl: track.artworkUrl
        )
        prefetchRouteTarget(target)
        if isPlayerExpanded {
            deferredRouteAfterDismiss = target
            isPlayerExpanded = false
        } else {
            pendingRouteTarget = target
        }
    }

    /// 在全屏播放页完全收起、底层 NavigationStack 回到前台时立即交付路由（丝滑 push，杜绝卡黑）
    func flushDeferredRouteAfterDismiss() {
        guard let target = deferredRouteAfterDismiss else { return }
        deferredRouteAfterDismiss = nil
        pendingRouteTarget = target
    }

    /// 抢先在后台预热目标艺人/专辑档案（与详情页共享同一 inFlight 任务，只发起 1 轮网络请求）
    func prefetchRouteTarget(_ target: CatalogRouteTarget) {
        Task { @MainActor in
            switch target {
            case .artist(let backend, let id, let name, _):
                _ = try? await self.fetchArtistProfile(backend: backend, id: id, nameHint: name, forceRefresh: false)
            case .album(let backend, let id, let title, let artist, _):
                _ = try? await self.fetchAlbumProfile(backend: backend, id: id, titleHint: title, artistHint: artist, forceRefresh: false)
            case .catalog, .artistAlbumGrid:
                break
            }
        }
    }

    func cachedArtistProfile(backend: String, id: String, name: String) -> ArtistProfile? {
        let key = artistProfileCacheKey(backend: backend, id: id, name: name)
        return readArtistCache(for: key)
    }

    func fetchArtistProfile(backend: String, id: String, nameHint: String, forceRefresh: Bool = false) async throws -> ArtistProfile {
        let sf = bridgeSettings.storefront
        let normB = Self.normalizedCatalogBackend(backend)
        let validId = Self.normalizedCatalogEntityID(id, backend: normB) ?? ""
        let key = artistProfileCacheKey(backend: normB, id: validId, name: nameHint, storefront: sf)
        if !forceRefresh, let cached = readArtistCache(for: key) {
            return cached
        }
        if !forceRefresh, let existing = inFlightArtistLoads[key] {
            return try await existing.task.value
        }

        profileLoadGeneration &+= 1
        let gen = profileLoadGeneration
        let hub = self.musicHub
        let task = Task<ArtistProfile, Error> {
            try await hub.fetchArtistProfile(
                backend: normB,
                id: validId,
                nameHint: nameHint,
                storefront: sf
            )
        }
        inFlightArtistLoads[key] = (gen, task)

        do {
            let fetched = try await task.value
            if inFlightArtistLoads[key]?.generation == gen {
                inFlightArtistLoads.removeValue(forKey: key)
                var cacheKeys = [key]
                if let resolvedValidId = Self.normalizedCatalogEntityID(fetched.id, backend: normB) {
                    cacheKeys.append("\(normB)|\(sf.rawValue)|id:\(resolvedValidId)")
                }
                writeArtistCache(fetched, keys: cacheKeys)
            }
            return fetched
        } catch {
            if inFlightArtistLoads[key]?.generation == gen {
                inFlightArtistLoads.removeValue(forKey: key)
            }
            throw error
        }
    }

    /// 艺人主页主正文展示后，后台异步补齐流派/缺省头像并原地回填缓存
    func enrichArtistProfileIfNeeded(_ base: ArtistProfile, idHint: String, nameHint: String) async -> ArtistProfile? {
        let sf = bridgeSettings.storefront
        let normB = Self.normalizedCatalogBackend(base.backend)
        guard normB != "itunes", (base.genre == nil || base.artworkUrl.isEmpty) else { return nil }
        let enrichKey = "artist|\(normB)|\(sf.rawValue)|\(base.id)"
        guard inflightEnrichKeys.insert(enrichKey).inserted else { return nil }
        defer { inflightEnrichKeys.remove(enrichKey) }

        guard let enriched = await musicHub.enrichArtistMetadata(for: base, storefront: sf) else {
            return nil
        }
        var cacheKeys = [artistProfileCacheKey(backend: normB, id: idHint, name: nameHint, storefront: sf)]
        if let resolvedId = Self.normalizedCatalogEntityID(enriched.id, backend: normB) {
            cacheKeys.append("\(normB)|\(sf.rawValue)|id:\(resolvedId)")
        }
        writeArtistCache(enriched, keys: cacheKeys)
        return enriched
    }

    func cachedAlbumProfile(backend: String, id: String, title: String, artist: String = "") -> AlbumProfile? {
        let key = albumProfileCacheKey(backend: backend, id: id, title: title, artist: artist)
        return readAlbumCache(for: key)
    }

    func fetchAlbumProfile(backend: String, id: String, titleHint: String, artistHint: String, forceRefresh: Bool = false) async throws -> AlbumProfile {
        let sf = bridgeSettings.storefront
        let normB = Self.normalizedCatalogBackend(backend)
        let validId = Self.normalizedCatalogEntityID(id, backend: normB) ?? ""
        let key = albumProfileCacheKey(backend: normB, id: validId, title: titleHint, artist: artistHint, storefront: sf)
        if !forceRefresh, let cached = readAlbumCache(for: key) {
            return cached
        }
        if !forceRefresh, let existing = inFlightAlbumLoads[key] {
            return try await existing.task.value
        }

        profileLoadGeneration &+= 1
        let gen = profileLoadGeneration
        let hub = self.musicHub
        let task = Task<AlbumProfile, Error> {
            try await hub.fetchAlbumProfile(
                backend: normB,
                id: validId,
                titleHint: titleHint,
                artistHint: artistHint,
                storefront: sf
            )
        }
        inFlightAlbumLoads[key] = (gen, task)

        do {
            let fetched = try await task.value
            if inFlightAlbumLoads[key]?.generation == gen {
                inFlightAlbumLoads.removeValue(forKey: key)
                var cacheKeys = [key]
                if let resolvedValidId = Self.normalizedCatalogEntityID(fetched.id, backend: normB) {
                    cacheKeys.append("\(normB)|\(sf.rawValue)|id:\(resolvedValidId)")
                }
                writeAlbumCache(fetched, keys: cacheKeys)
            }
            return fetched
        } catch {
            if inFlightAlbumLoads[key]?.generation == gen {
                inFlightAlbumLoads.removeValue(forKey: key)
            }
            throw error
        }
    }

    /// 专辑详情页主曲目展示后，后台异步补齐流派/发行日期并原地回填缓存
    func enrichAlbumProfileIfNeeded(_ base: AlbumProfile, idHint: String, titleHint: String, artistHint: String) async -> AlbumProfile? {
        let sf = bridgeSettings.storefront
        let normB = Self.normalizedCatalogBackend(base.backend)
        guard normB != "itunes", (base.genre == nil || base.releaseDate == nil || base.artworkUrl.isEmpty) else { return nil }
        let enrichKey = "album|\(normB)|\(sf.rawValue)|\(base.id)"
        guard inflightEnrichKeys.insert(enrichKey).inserted else { return nil }
        defer { inflightEnrichKeys.remove(enrichKey) }

        guard let enriched = await musicHub.enrichAlbumMetadata(for: base, storefront: sf) else {
            return nil
        }
        var cacheKeys = [albumProfileCacheKey(backend: normB, id: idHint, title: titleHint, artist: artistHint, storefront: sf)]
        if let resolvedId = Self.normalizedCatalogEntityID(enriched.id, backend: normB) {
            cacheKeys.append("\(normB)|\(sf.rawValue)|id:\(resolvedId)")
        }
        writeAlbumCache(enriched, keys: cacheKeys)
        return enriched
    }

    func loadCatalogAndCharts() async {
        isLoadingCatalog = true
        defer { isLoadingCatalog = false }

        var ne: [CatalogShelf] = []
        var qq: [CatalogShelf] = []
        async let kgNativeTask = NativeKugouService.shared.fetchHome()

        if bridgeOnline {
            async let neBridge = try? api.fetchCatalogHome(backend: "netease")
            async let qqBridge = try? api.fetchCatalogHome(backend: "qq")
            ne = (await neBridge) ?? []
            qq = (await qqBridge) ?? []
        }

        // Bridge 离线或拉取失败时，零等待无缝走手机纯 Swift 原生直连
        if ne.isEmpty || qq.isEmpty {
            let existingNe = ne
            let existingQq = qq
            async let neNative: [CatalogShelf] = existingNe.isEmpty ? NativeNeteaseService.shared.fetchHome() : existingNe
            async let qqNative: [CatalogShelf] = existingQq.isEmpty ? NativeQqService.shared.fetchHome() : existingQq
            ne = await neNative
            qq = await qqNative
        }
        let kg = await kgNativeTask

        // 分平台缓存主页书架（排除官方榜），切换「网易云 / QQ 音乐 / 酷狗」时零等待秒切
        var neCharts: [CatalogCard] = []
        var qqCharts: [CatalogCard] = []
        var kgCharts: [CatalogCard] = []
        var nePlaylists: [CatalogCard] = []
        var qqPlaylists: [CatalogCard] = []
        var kgPlaylists: [CatalogCard] = []

        var neHome: [CatalogShelf] = []
        var qqHome: [CatalogShelf] = []
        var kgHome: [CatalogShelf] = []

        for shelf in ne {
            if shelf.id == "ne-toplists" {
                neCharts.append(contentsOf: shelf.items ?? [])
            } else {
                neHome.append(shelf)
                if shelf.id == "ne-rec-playlists" {
                    nePlaylists.append(contentsOf: shelf.items ?? [])
                }
            }
        }
        for shelf in qq {
            if shelf.id == "qq-toplists" {
                qqCharts.append(contentsOf: shelf.items ?? [])
            } else {
                qqHome.append(shelf)
                if shelf.id == "qq-rec-playlists" {
                    qqPlaylists.append(contentsOf: shelf.items ?? [])
                }
            }
        }
        for shelf in kg {
            if shelf.id == "kg-toplists" {
                kgCharts.append(contentsOf: shelf.items ?? [])
            } else {
                kgHome.append(shelf)
                if shelf.id == "kg-rec-playlists" {
                    kgPlaylists.append(contentsOf: shelf.items ?? [])
                }
            }
        }

        cachedHomeShelvesByBackend["netease"] = neHome
        cachedHomeShelvesByBackend["qq"] = qqHome
        cachedHomeShelvesByBackend["kugou"] = kgHome

        // 交错汇聚三平台官方榜与精选歌单，让搜索页无需翻到底就能直接看到网易云 / QQ / 酷狗
        var interleavedCharts: [CatalogCard] = []
        let maxCharts = max(neCharts.count, max(qqCharts.count, kgCharts.count))
        for i in 0..<maxCharts {
            if i < neCharts.count { interleavedCharts.append(neCharts[i]) }
            if i < qqCharts.count { interleavedCharts.append(qqCharts[i]) }
            if i < kgCharts.count { interleavedCharts.append(kgCharts[i]) }
        }

        var interleavedPlaylists: [CatalogCard] = []
        let maxPls = max(nePlaylists.count, max(qqPlaylists.count, kgPlaylists.count))
        for i in 0..<maxPls {
            if i < nePlaylists.count { interleavedPlaylists.append(nePlaylists[i]) }
            if i < qqPlaylists.count { interleavedPlaylists.append(qqPlaylists[i]) }
            if i < kgPlaylists.count { interleavedPlaylists.append(kgPlaylists[i]) }
        }

        self.homeShelves = cachedHomeShelvesByBackend[catalogBackend] ?? neHome
        self.officialCharts = interleavedCharts
        self.recommendedPlaylists = interleavedPlaylists
    }

    func switchHomeCatalogBackend(_ backend: String) {
        catalogBackend = backend
        if let cached = cachedHomeShelvesByBackend[backend], !cached.isEmpty {
            homeShelves = cached
            return
        }
        Task { await loadCatalogAndCharts() }
    }

    // MARK: - Unified Catalog Search, Detail & Native Account APIs (Bridge Optional)

    /// 分源流式搜索入口：直接透传 NativeMusicHub 按需实体与增量流（首家到达即展示，不再等最慢平台或未展示实体）
    func searchCatalogProgressive(
        platforms: [SearchSourceFilter],
        query: String,
        storefront: StorefrontCode,
        scope: SearchEntityScope = .songsAndArtists
    ) -> AsyncStream<CatalogSearchSourceUpdate> {
        musicHub.searchCatalogProgressive(
            platforms: platforms,
            query: query,
            storefront: storefront,
            scope: scope
        )
    }

    func searchCatalog(
        backend: SearchSourceFilter,
        query: String,
        storefront: StorefrontCode,
        scope: SearchEntityScope = .all
    ) async throws -> CatalogSearchResult {
        if backend == .kugou || backend == .itunes {
            return await musicHub.searchCatalog(backend: backend, query: query, storefront: storefront, scope: scope)
        }
        if bridgeOnline {
            async let bridgeTask = try? api.searchCatalog(backend: backend, query: query, storefront: storefront)
            async let kgTask: CatalogSearchBucket? = (backend == .all) ? NativeKugouService.shared.searchCatalog(query: query, scope: scope) : nil
            async let appleTask: CatalogSearchBucket? = (backend == .all) ? AppleCatalogService.shared.searchCatalog(query: query, storefront: storefront, scope: scope) : nil
            if var res = await bridgeTask,
               (!res.songs.isEmpty || !res.playlists.isEmpty || !res.albums.isEmpty || !res.artists.isEmpty) {
                var buckets = res.byPlatform ?? CatalogSearchPlatformBuckets(netease: nil, qq: nil, kugou: nil, itunes: nil)
                if backend == .all, let kg = await kgTask {
                    buckets.kugou = kg
                    if let kgSongs = kg.songs, !kgSongs.isEmpty {
                        res.songs.append(contentsOf: kgSongs)
                    }
                    if let kgPlaylists = kg.playlists, !kgPlaylists.isEmpty {
                        res.playlists.append(contentsOf: kgPlaylists)
                    }
                }
                if backend == .all, let ap = await appleTask {
                    let existingIt = buckets.itunes
                    let needAppleArtists = (existingIt?.artists?.isEmpty ?? true) && !(ap.artists?.isEmpty ?? true)
                    let needAppleAlbums = (existingIt?.albums?.isEmpty ?? true) && !(ap.albums?.isEmpty ?? true)
                    if needAppleArtists || needAppleAlbums {
                        var mergedIt = existingIt ?? CatalogSearchBucket(songs: [], playlists: [], albums: [], artists: [])
                        if needAppleArtists {
                            mergedIt.artists = ap.artists
                            var seenArt = Set(res.artists.map(\.compositeKey))
                            for a in ap.artists ?? [] where seenArt.insert(a.compositeKey).inserted {
                                res.artists.append(a)
                            }
                        }
                        if needAppleAlbums {
                            mergedIt.albums = ap.albums
                            var seenAlb = Set(res.albums.map(\.compositeKey))
                            for a in ap.albums ?? [] where seenAlb.insert(a.compositeKey).inserted {
                                res.albums.append(a)
                            }
                        }
                        buckets.itunes = mergedIt
                    }
                }
                res.byPlatform = buckets
                return res
            }
        }
        return await musicHub.searchCatalog(backend: backend, query: query, storefront: storefront, scope: scope)
    }

    func catalogDetailCacheKey(backend: String, kind: String, id: String) -> String {
        "\(backend)|\(bridgeSettings.storefront.rawValue)|\(kind)|\(id)"
    }

    func cachedCatalogDetail(for card: CatalogCard) -> CatalogDetail? {
        catalogDetailCache[catalogDetailCacheKey(backend: card.backend, kind: card.kind, id: card.id)]
    }

    private func storeCatalogDetailCache(_ detail: CatalogDetail, key: String) {
        guard !detail.tracks.isEmpty else { return }
        catalogDetailCache[key] = detail
        catalogDetailCacheOrder.removeAll { $0 == key }
        catalogDetailCacheOrder.append(key)
        if catalogDetailCacheOrder.count > 40 {
            let evicted = catalogDetailCacheOrder.removeFirst()
            catalogDetailCache.removeValue(forKey: evicted)
        }
    }

    func fetchCatalogDetail(backend: String, kind: String, id: String, title: String = "", forceRefresh: Bool = false) async throws -> CatalogDetail {
        let cacheKey = catalogDetailCacheKey(backend: backend, kind: kind, id: id)
        if !forceRefresh, let cached = catalogDetailCache[cacheKey], !cached.tracks.isEmpty {
            return cached
        }
        let fetched: CatalogDetail
        if backend == "itunes" || backend == "apple_music" || kind.hasPrefix("itunes-") || kind.hasPrefix("apple-") {
            fetched = try await NativeMusicHub.shared.fetchCatalogDetail(
                backend: backend, kind: kind, id: id, title: title, storefront: bridgeSettings.storefront
            )
        } else if backend == "kugou" || kind.hasPrefix("kg-") {
            fetched = try await NativeMusicHub.shared.fetchCatalogDetail(
                backend: backend, kind: kind, id: id, title: title, storefront: bridgeSettings.storefront
            )
        } else if bridgeOnline,
                  let detail = try? await api.fetchCatalogDetail(backend: backend, kind: kind, id: id, title: title),
                  !detail.tracks.isEmpty {
            fetched = detail
        } else {
            fetched = try await NativeMusicHub.shared.fetchCatalogDetail(
                backend: backend, kind: kind, id: id, title: title, storefront: bridgeSettings.storefront
            )
        }
        storeCatalogDetailCache(fetched, key: cacheKey)
        return fetched
    }

    func startNeteaseQR() async throws -> QRStartResponse {
        let revision = accountRevision[.netease]
        qrKeys[.netease] = nil
        let start = try await NativeNeteaseService.shared.startQRLogin()
        guard !Task.isCancelled, revision == accountRevision[.netease] else { throw CancellationError() }
        qrKeys[.netease] = start.unikey
        return start
    }

    func pollNeteaseQR(key: String) async throws -> QRPollResponse {
        guard qrKeys[.netease] == key else { throw CancellationError() }
        let (result, credential) = try await NativeNeteaseService.shared.pollQRLogin(key: key)
        guard !Task.isCancelled, qrKeys[.netease] == key else { throw CancellationError() }
        if let credential {
            _ = await saveNeteaseCookie(credential)
        }
        return result
    }

    func saveNeteaseCookie(_ cookie: String) async -> NetEaseAccountInfo {
        let revision = beginAccountChange(.netease)
        defer { finishAccountChange(.netease, revision: revision) }
        let norm = await NativeNeteaseService.shared.saveCookie(cookie)
        guard accountRevision[.netease] == revision else { return .empty }
        if syncCredentialsToBridge && bridgeOnline && !norm.isEmpty {
            _ = try? await api.saveNeteaseCookie(norm)
        }
        let info = await NativeNeteaseService.shared.verifyAccount(rawCookie: norm)
        guard accountRevision[.netease] == revision else { return .empty }
        accounts.netease = info
        syncAccountScopesAndRefreshMirrors(triggerRefresh: info.loggedIn)
        return info
    }

    func logoutNetease() async {
        let revision = beginAccountChange(.netease)
        defer { finishAccountChange(.netease, revision: revision) }
        await NativeNeteaseService.shared.clearCookie()
        guard accountRevision[.netease] == revision else { return }
        if syncCredentialsToBridge && bridgeOnline {
            try? await api.logoutNetease()
        }
    }

    func startQqQR(mode: String) async throws -> QRStartResponse {
        let revision = accountRevision[.qq]
        qrKeys[.qq] = nil
        let start = try await NativeQqService.shared.startQRLogin(mode: mode)
        guard !Task.isCancelled, revision == accountRevision[.qq] else { throw CancellationError() }
        qrKeys[.qq] = start.key
        return start
    }

    func pollQqQR(key: String) async throws -> QRPollResponse {
        guard qrKeys[.qq] == key else { throw CancellationError() }
        let (result, credential) = try await NativeQqService.shared.pollQRLogin(key: key)
        guard !Task.isCancelled, qrKeys[.qq] == key else { throw CancellationError() }
        if let credential {
            _ = await saveQqCookie(credential)
        }
        return result
    }

    func saveQqCookie(_ cookie: String) async -> QQAccountInfo {
        let revision = beginAccountChange(.qq)
        defer { finishAccountChange(.qq, revision: revision) }
        let saved = await NativeQqService.shared.saveCookie(cookie)
        guard accountRevision[.qq] == revision else { return .empty }
        if syncCredentialsToBridge && bridgeOnline && !saved.isEmpty {
            _ = try? await api.saveQqCookie(saved)
        }
        let info = await NativeQqService.shared.verifyAccount(rawCookie: saved)
        guard accountRevision[.qq] == revision else { return .empty }
        accounts.qq = info
        syncAccountScopesAndRefreshMirrors(triggerRefresh: info.loggedIn)
        return info
    }

    func logoutQq() async {
        let revision = beginAccountChange(.qq)
        defer { finishAccountChange(.qq, revision: revision) }
        await NativeQqService.shared.clearCookie()
        guard accountRevision[.qq] == revision else { return }
        if syncCredentialsToBridge && bridgeOnline {
            try? await api.logoutQq()
        }
    }

    func startKugouQR() async throws -> QRStartResponse {
        let revision = accountRevision[.kugou]
        qrKeys[.kugou] = nil
        let start = try await NativeKugouService.shared.startQRLogin()
        guard !Task.isCancelled, revision == accountRevision[.kugou] else { throw CancellationError() }
        qrKeys[.kugou] = start.key
        return start
    }

    func pollKugouQR(key: String) async throws -> QRPollResponse {
        guard qrKeys[.kugou] == key else { throw CancellationError() }
        let (result, credential) = try await NativeKugouService.shared.pollQRLogin(key: key)
        guard !Task.isCancelled, qrKeys[.kugou] == key else { throw CancellationError() }
        if let credential {
            let revision = beginAccountChange(.kugou)
            defer { finishAccountChange(.kugou, revision: revision) }
            await NativeKugouService.shared.persistSession(credential)
            let info = await NativeKugouService.shared.verifyAccount()
            guard accountRevision[.kugou] == revision else { throw CancellationError() }
            accounts.kugou = info
            syncAccountScopesAndRefreshMirrors(triggerRefresh: info.loggedIn)
        }
        return result
    }

    func saveKugouCredentials(_ raw: String) async -> KugouAccountInfo {
        let revision = beginAccountChange(.kugou)
        defer { finishAccountChange(.kugou, revision: revision) }
        guard await NativeKugouService.shared.saveManualCredentials(raw) != nil else {
            let empty = KugouAccountInfo(
                loggedIn: false, userid: "", nickname: "", avatarUrl: "",
                isVip: false, vipLabel: "",
                message: "未识别到 token 与 userid，请使用上方「酷狗概念版」扫码或粘贴 token=...; userid=..."
            )
            guard accountRevision[.kugou] == revision else { return .empty }
            accounts.kugou = empty
            syncAccountScopesAndRefreshMirrors(triggerRefresh: false)
            return empty
        }
        let info = await NativeKugouService.shared.verifyAccount()
        guard accountRevision[.kugou] == revision else { return .empty }
        accounts.kugou = info
        syncAccountScopesAndRefreshMirrors(triggerRefresh: info.loggedIn)
        return info
    }

    func logoutKugou() async {
        let revision = beginAccountChange(.kugou)
        defer { finishAccountChange(.kugou, revision: revision) }
        await NativeKugouService.shared.clearSession()
    }

    // MARK: - Track Playback Entrypoints

    func appendToQueue(_ tracks: [TrackItem]) {
        queue.append(contentsOf: tracks)
        isPlayingAppQueue = queue.count > 1
    }

    func playTrack(
        _ track: TrackItem,
        inQueue list: [TrackItem]? = nil,
        at index: Int? = nil,
        openFullPlayer: Bool = false,
        initialSeekSec: Double? = nil
    ) {
        activePlayResolutionTask?.cancel()
        activePlayResolutionTask = nil
        activeNextTrackPrefetchTask?.cancel()
        activeNextTrackPrefetchTask = nil
        playbackSessionId &+= 1
        recoveryStep = .original
        recovering = false
        pendingBackupStreamUrls = []
        pendingBackupStreamHeaders = [:]
        pendingBackupStreamMime = nil
        let sessionId = playbackSessionId
        isSwitchingTrack = true
        isUserScrubbing = false
        stage.setScrubbing(false)

        if let list, !list.isEmpty {
            self.queue = list
            if let index, list.indices.contains(index), list[index].canonicalKey == track.canonicalKey {
                queueIndex = index
            } else {
                queueIndex = list.firstIndex(where: { $0.canonicalKey == track.canonicalKey }) ?? 0
            }
        } else if !queue.contains(where: { $0.canonicalKey == track.canonicalKey }) {
            self.queue.insert(track, at: 0)
            self.queueIndex = 0
        } else if let idx = queue.firstIndex(where: { $0.canonicalKey == track.canonicalKey }) {
            self.queueIndex = idx
        }
        isPlayingAppQueue = (self.queue.count > 1)

        let previousTrack = currentTrack
        let previousArtwork = currentArtworkImage
        let previousCoverDataUrl = currentCoverDataUrl

        isCurrentTrackPendingLoad = false
        currentTrack = track
        durationSec = max(1, track.durationSec)
        let startSec: Double = {
            guard let sec = initialSeekSec, sec.isFinite, sec > 0.05 else { return 0 }
            return min(durationSec, sec)
        }()
        if startSec > 0.05 {
            pendingSeekIntent = (sessionId: sessionId, trackKey: track.canonicalKey, seconds: startSec, autoPlay: true)
        } else {
            pendingSeekIntent = nil
        }
        currentTimeSec = startSec
        reconcileProgressAnchor(reportedPos: startSec, durationSec: durationSec, isAdvancing: false, discontinuity: true)
        isPlaying = true
        stageErrorCode = nil
        // 在展开全屏播放页前同步复用同曲/同专辑已显封面或内存缩略图镜像，杜绝重播与列表进播放页闪现灰占位或重新拉网
        let needsArtworkLoad = seedArtworkSynchronously(
            for: track,
            previousTrack: previousTrack,
            previousArtwork: previousArtwork,
            previousCoverDataUrl: previousCoverDataUrl
        )
        currentLyricContent = ""
        currentTranslationLrc = nil
        lyricSourceLabel = ""
        currentMatchedLyricSource = nil
        playbackErrorText = nil
        library.recordRecent(track)

        if openFullPlayer {
            isPlayerExpanded = true
        }

        let isAppleMusicTrack = (track.backend == "apple_music" || track.backend == "itunes" || track.backend == "smtc")

        // 自动切换 Apple Music 联动策略：
        // - 点播网易云 / QQ / 本地曲目：立即关闭 Apple Music 联动、停轮询、暂停系统音乐，彻底杜绝抢焦点与叠音
        // - 点播 Apple Music 曲目：先暂停上一首内部播放源并挂起旧轮询，待新曲目起播成功后自动开启联动
        if !isAppleMusicTrack {
            appleMusicSyncEnabled = false
            audio.stopForTrackSwitch(pauseSystemMusic: true)
        } else {
            audio.stopForTrackSwitch(pauseSystemMusic: false)
            audio.suspendSystemPollingDuringSwitch()
        }

        // 1. 立即清空上一首歌词并占位新曲目（遵守 Codex 协议）
        pushTrackToStage(track: track, format: .ttml, content: "", translation: nil, coverDataUrl: currentCoverDataUrl)

        // 2. 若已命中目标分辨率封面与调色板则直接完成，否则保持当前缩略图可见并在后台无感升级高清图与 6 色色盘
        if needsArtworkLoad {
            loadArtworkAndPalette(for: track)
        } else {
            activeArtworkTask?.cancel()
            activeArtworkTask = nil
            provideWebArtworkIfNeeded()
            syncNowPlayingMetadata()
        }

        // 3. 依据音源类型起播
        if track.backend == "local", let content = track.inlineLyricContent {
            let fmt = track.inlineLyricFormat ?? .ttml
            qualityBadge = "TTML 演示"
            lyricStatusText = "内置逐字验收歌词"
            lyricSourceLabel = "内置 TTML"
            currentMatchedLyricSource = (fmt == .ttml) ? .ttml : nil
            currentLyricFormat = fmt
            currentLyricContent = content
            currentTranslationLrc = track.inlineTranslationLrc
            pushTrackToStage(track: track, format: fmt, content: content, translation: track.inlineTranslationLrc, coverDataUrl: currentCoverDataUrl)
            audio.loadDemoTrack(durationSec: track.durationSec > 0 ? track.durationSec : 36, autoPlay: true)
            isSwitchingTrack = false
            if let seekSec = consumePendingSeekSeconds(sessionId: sessionId, trackKey: track.canonicalKey) {
                seek(to: seekSec, autoPlayIfPaused: true)
            }
            return
        }

        // 在线曲目：并发拉取多源逐字歌词 v5 + 原生起播 / 无损流解析
        qualityBadge = isAppleMusicTrack ? "Apple Music 连接中..." : "解析中..."
        lyricStatusText = "匹配逐字歌词中..."
        fetchLyricsForTrack(track, force: false)

        let neQuality = bridgeSettings.neteaseQuality
        let qqQuality = bridgeSettings.qqQuality
        let storefront = bridgeSettings.storefront
        let preferBridge = bridgeOnline && (lyricEngineMode != .nativeFirst)
        let hub = self.musicHub

        activePlayResolutionTask = Task {
            defer {
                if sessionId == self.playbackSessionId {
                    self.isSwitchingTrack = false
                }
            }

            // 3a. Apple Music / iTunes 曲目：已有本地 persistentID 或 storeID 时立刻起播，不等待联网反查；缺图后台异步补齐
            if isAppleMusicTrack {
                let persistentIdHint: String? = {
                    guard track.backend == "apple_music" else { return nil }
                    let raw = track.rawId.trimmingCharacters(in: .whitespacesAndNewlines)
                    return (!raw.isEmpty && raw != "0" && UInt64(raw) != nil) ? raw : nil
                }()
                var storeId = Self.extractAppleMusicStoreId(from: track)
                let needsArtwork = track.artworkUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

                if storeId == nil && persistentIdHint == nil {
                    if let hit = await hub.lookupItunesTrack(
                        title: track.title,
                        artist: track.artist,
                        album: track.album,
                        durationSec: track.durationSec,
                        storefront: storefront
                    ) {
                        guard !Task.isCancelled, sessionId == self.playbackSessionId else { return }
                        storeId = Self.extractAppleMusicStoreId(from: hit)
                        if needsArtwork && !hit.artworkUrl.isEmpty {
                            library.updateArtwork(for: track, artworkUrl: hit.artworkUrl)
                            if currentTrack?.canonicalKey == track.canonicalKey {
                                currentTrack?.artworkUrl = hit.artworkUrl
                                if currentArtworkImage == nil {
                                    loadArtworkAndPalette(for: currentTrack ?? track)
                                }
                            }
                        }
                    }
                } else if needsArtwork {
                    // 已有有效 persistentID / storeId 仅缺图时，异步后台补图，零阻塞起播
                    Task(priority: .utility) { @MainActor [weak self] in
                        guard let self else { return }
                        if let remoteArt = await hub.lookupItunesArtworkUrl(
                            title: track.title,
                            artist: track.artist,
                            storefront: storefront
                        ), !remoteArt.isEmpty {
                            self.library.updateArtwork(for: track, artworkUrl: remoteArt)
                            if sessionId == self.playbackSessionId, self.currentTrack?.canonicalKey == track.canonicalKey {
                                self.currentTrack?.artworkUrl = remoteArt
                                if self.currentArtworkImage == nil {
                                    self.loadArtworkAndPalette(for: self.currentTrack ?? track)
                                }
                            }
                        }
                    }
                }

                guard !Task.isCancelled, sessionId == self.playbackSessionId, currentTrack?.canonicalKey == track.canonicalKey else { return }
                let startedNativeAM = await audio.playAppleMusicTrack(
                    storeId: storeId,
                    persistentId: persistentIdHint,
                    title: track.title,
                    artist: track.artist,
                    durationSec: track.durationSec > 0 ? track.durationSec : 210
                )
                guard !Task.isCancelled, sessionId == self.playbackSessionId, currentTrack?.canonicalKey == track.canonicalKey else { return }
                if startedNativeAM {
                    qualityBadge = "Apple Music 无损"
                    appleMusicSyncEnabled = true
                    isSwitchingTrack = false
                    lastSystemSnapshotAt = CACurrentMediaTime()
                    refreshSystemPollingProfile()
                    if let seekSec = consumePendingSeekSeconds(sessionId: sessionId, trackKey: track.canonicalKey) {
                        seek(to: seekSec, autoPlayIfPaused: true)
                    }
                    return
                } else {
                    // Apple Music 站内起播失败时自动关闭联动，平滑回退至网易云/QQ 跨源音源
                    appleMusicSyncEnabled = false
                    audio.deactivateAppleMusicSync(pauseSystemMusic: false)
                }
            }

            guard !Task.isCancelled else { return }

            // 3b. 网易云 / QQ / 酷狗概念版曲目（或 Apple Music 站内起播失败时自动跨源兜底）
            if preferBridge && track.backend != "kugou",
               let resolved = try? await api.resolveTrackStream(track: track, allowFallback: true),
               resolved.ok, let audioPath = resolved.audioUrl, let url = api.resolveAbsoluteURL(audioPath) {
                guard !Task.isCancelled, sessionId == self.playbackSessionId, currentTrack?.canonicalKey == track.canonicalKey else { return }
                qualityBadge = resolved.qualityLabel ?? "高品"
                if resolved.fallbackUsed == true, let reason = resolved.fallbackReason, !reason.isEmpty {
                    showTransientBanner(reason)
                }
                let mime = resolved.ext.flatMap { NativeMusicHub.mimeType(for: $0) }
                let streamCacheKey = "\(track.canonicalKey)|bridge|\(resolved.ext ?? "audio")|\(resolved.qualityLabel ?? "std")"
                let pendingSec = consumePendingSeekSeconds(sessionId: sessionId, trackKey: track.canonicalKey)
                audio.loadStream(
                    url: url,
                    fallbackDurationSec: track.durationSec > 0 ? track.durationSec : 210,
                    autoPlay: isPlaying,
                    overrideMIMEType: mime,
                    cacheKey: streamCacheKey,
                    initialSeekSec: pendingSec
                )
                return
            }

            guard !Task.isCancelled else { return }

            // 手机纯 Swift 原生直连解析无损/高品 CDN 音频流（自带 Referer/Cookie 与精准 MIME 覆盖）
            let kgQuality = self.kugouQuality
            if let direct = await hub.resolveTrackStream(
                track: track,
                neteaseQuality: neQuality,
                qqQuality: qqQuality,
                kugouQuality: kgQuality,
                allowFallback: true
            ) {
                guard !Task.isCancelled, sessionId == self.playbackSessionId, currentTrack?.canonicalKey == track.canonicalKey else { return }
                if direct.fallbackUsed { recoveryStep = .crossPlatform }
                triedSecondaryNeteaseRecovery = false
                currentStreamHost = direct.url.host?.lowercased() ?? ""
                qualityBadge = direct.qualityLabel
                pendingBackupStreamUrls = direct.backupUrls
                pendingBackupStreamHeaders = direct.headers
                pendingBackupStreamMime = direct.mimeType
                if direct.fallbackUsed, let reason = direct.fallbackReason, !reason.isEmpty {
                    showTransientBanner(reason)
                }
                let streamCacheKey: String? = direct.isTrial
                    ? nil
                    : "\(track.canonicalKey)|\(direct.ext)|\(direct.qualityLabel)"
                let pendingSec = consumePendingSeekSeconds(sessionId: sessionId, trackKey: track.canonicalKey)
                audio.loadStream(
                    url: direct.url,
                    fallbackDurationSec: track.durationSec > 0 ? track.durationSec : 210,
                    autoPlay: isPlaying,
                    httpHeaders: direct.headers,
                    overrideMIMEType: direct.mimeType,
                    cacheKey: streamCacheKey,
                    initialSeekSec: pendingSec
                )
                scheduleNextTrackStreamPrefetch(currentSessionId: sessionId)
                return
            }

            guard sessionId == self.playbackSessionId, currentTrack?.canonicalKey == track.canonicalKey else { return }
            let pendingSec = consumePendingSeekSeconds(sessionId: sessionId, trackKey: track.canonicalKey)
            if let preview = track.previewUrl, let previewURL = URL(string: preview) {
                qualityBadge = "试听预览"
                audio.loadStream(
                    url: previewURL,
                    fallbackDurationSec: 30,
                    autoPlay: isPlaying,
                    initialSeekSec: pendingSec
                )
            } else {
                qualityBadge = "演示时钟"
                audio.loadDemoTrack(durationSec: track.durationSec > 0 ? track.durationSec : 210, autoPlay: isPlaying)
                if let pendingSec {
                    isSwitchingTrack = false
                    seek(to: pendingSec, autoPlayIfPaused: false)
                }
                let fallbackBanner: String
                if isAppleMusicTrack {
                    fallbackBanner = "Apple Music 未能起播该曲目，请检查系统媒体库权限与账号地区"
                } else if track.backend == "qq" && accounts.qq.loggedIn && accounts.qq.hasKey {
                    fallbackBanner = "该曲目在 QQ 音乐受绿钻/版权限制或凭证已过期，可在设置重新扫码刷新"
                } else if track.backend == "kugou" && accounts.kugou.loggedIn {
                    fallbackBanner = "该曲目在酷狗概念版受 VIP/版权限制，或登录凭证已过期"
                } else {
                    fallbackBanner = "该曲目受版权/VIP限制，可在设置扫码登录对应平台解锁完整音频"
                }
                showTransientBanner(fallbackBanner)
            }
        }
    }

    static func extractAppleMusicStoreId(from track: TrackItem) -> String? {
        for candidate in [track.appleMusicUrl, track.trackViewUrl] {
            guard let str = candidate, let url = URL(string: str),
                  let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { continue }
            if let iVal = comps.queryItems?.first(where: { $0.name == "i" })?.value,
               !iVal.isEmpty, iVal.allSatisfy(\.isNumber), iVal != "0" {
                return iVal
            }
        }
        if track.id.hasPrefix("itunes:") {
            let tail = String(track.id.dropFirst("itunes:".count))
            if !tail.isEmpty && tail.allSatisfy(\.isNumber) && tail != "0" {
                return tail
            }
        }
        // 对于 backend == "apple_music"，rawId 存放的是系统媒体库 persistentID，不可误当成 Apple Music 目录 storeID
        if track.backend.lowercased() != "apple_music" {
            let raw = track.rawId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty && raw.allSatisfy(\.isNumber) && raw != "0" {
                return raw
            }
        }
        return nil
    }

    private func consumePendingSeekSeconds(sessionId: Int, trackKey: String) -> Double? {
        guard let intent = pendingSeekIntent,
              intent.sessionId == sessionId,
              intent.trackKey == trackKey else { return nil }
        pendingSeekIntent = nil
        return intent.seconds
    }

    /// 当前曲目起播后在后台低优先级预解析队列下一首的流媒体地址与高清封面（切下一首即刻边下边播且封面零闪占位）
    private func scheduleNextTrackStreamPrefetch(currentSessionId: Int) {
        activeNextTrackPrefetchTask?.cancel()
        guard !isShuffled else { return }
        let nextIdx = queueIndex + 1
        guard queue.indices.contains(nextIdx) else { return }
        let nextTrack = queue[nextIdx]
        let shouldPrefetchStream = (nextTrack.backend == "netease" || nextTrack.backend == "qq" || nextTrack.backend == "kugou")
        let nextArtUrl = nextTrack.artworkUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard shouldPrefetchStream || !nextArtUrl.isEmpty else { return }
        let hub = self.musicHub
        let neQ = bridgeSettings.neteaseQuality
        let qqQ = bridgeSettings.qqQuality
        let kgQ = self.kugouQuality
        let base = bridgeBaseURL
        let artworkTargetPx = UIDevice.current.userInterfaceIdiom == .pad ? 1024 : 800
        activeNextTrackPrefetchTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled, let self, self.playbackSessionId == currentSessionId else { return }
            if !nextArtUrl.isEmpty {
                _ = await ArtworkCacheActor.shared.loadArtwork(
                    urlString: nextArtUrl,
                    bridgeBaseURL: base,
                    includeDataUrl: false,
                    maxPixelSize: artworkTargetPx,
                    includePalette: true
                )
            }
            guard !Task.isCancelled, self.playbackSessionId == currentSessionId else { return }
            if shouldPrefetchStream {
                _ = await hub.resolveTrackStream(
                    track: nextTrack,
                    neteaseQuality: neQ,
                    qqQuality: qqQ,
                    kugouQuality: kgQ,
                    allowFallback: true
                )
            }
        }
    }

    /// 冷启动恢复最近一次播放的歌曲（静默暂停态，不抢占音频焦点；加载封面与歌词以便随时展开或点击续播）
    func prepareRestoredTrackWithoutAutoplay(_ track: TrackItem) {
        let previousTrack = currentTrack
        let previousArtwork = currentArtworkImage
        let previousCoverDataUrl = currentCoverDataUrl
        currentTrack = track
        durationSec = max(1, track.durationSec)
        currentTimeSec = 0
        reconcileProgressAnchor(reportedPos: 0, durationSec: durationSec, isAdvancing: false, discontinuity: true)
        isPlaying = false
        isCurrentTrackPendingLoad = true
        playbackErrorText = nil
        qualityBadge = track.backendBadge
        let needsArtworkLoad = seedArtworkSynchronously(
            for: track,
            previousTrack: previousTrack,
            previousArtwork: previousArtwork,
            previousCoverDataUrl: previousCoverDataUrl
        )
        if needsArtworkLoad {
            loadArtworkAndPalette(for: track)
        } else {
            activeArtworkTask?.cancel()
            activeArtworkTask = nil
            syncNowPlayingMetadata()
        }

        if track.backend == "local", let content = track.inlineLyricContent {
            let fmt = track.inlineLyricFormat ?? .ttml
            lyricStatusText = "内置歌词"
            lyricSourceLabel = "内置"
            currentMatchedLyricSource = (fmt == .ttml) ? .ttml : nil
            currentLyricFormat = fmt
            currentLyricContent = content
            currentTranslationLrc = track.inlineTranslationLrc
            audio.loadDemoTrack(durationSec: track.durationSec > 0 ? track.durationSec : 36, autoPlay: false)
            isCurrentTrackPendingLoad = false
            pushTrackToStage(
                track: track,
                format: fmt,
                content: content,
                translation: track.inlineTranslationLrc,
                coverDataUrl: currentCoverDataUrl
            )
            sendClockSnapshotToStage(discontinuity: true)
            return
        }

        lyricStatusText = "点击播放继续聆听"
        lyricSourceLabel = ""
        currentMatchedLyricSource = nil
        currentLyricContent = ""
        currentTranslationLrc = nil
        pushTrackToStage(track: track, format: .ttml, content: "", translation: nil, coverDataUrl: nil)
        sendClockSnapshotToStage(discontinuity: true)
        fetchLyricsForTrack(track, force: false)
    }

    func fetchLyricsForTrack(_ track: TrackItem, force: Bool) {
        activeLyricTask?.cancel()
        if currentTrack?.canonicalKey == track.canonicalKey {
            currentMatchedLyricSource = nil
        }
        let mode = lyricEngineMode
        let useNativeDirectly = (mode == .nativeFirst) || (mode == .auto && !bridgeOnline)
        lyricStatusText = useNativeDirectly ? "原生直连匹配歌词中..." : "匹配逐字歌词中..."

        let pref = lyricSourcePref(for: track)
        let sf = bridgeSettings.storefront
        let backfill = bridgeSettings.autoBackfillTranslation

        activeLyricTask = Task {
            var resolved: AutoLyricsResponse?
            var bridgeFailed = false

            if useNativeDirectly {
                resolved = await NativeLyricsService.shared.resolveAutoLyrics(
                    track: track,
                    sourcePref: pref,
                    storefront: sf,
                    autoBackfillTranslation: backfill,
                    deferTranslationBackfill: true,
                    force: force
                )
            } else {
                do {
                    let bridgeRes = try await api.fetchAutoLyrics(
                        track: track,
                        sourcePref: pref,
                        storefront: sf,
                        autoBackfillTranslation: backfill,
                        force: force
                    )
                    resolved = bridgeRes
                } catch {
                    let isCancelled = Task.isCancelled
                        || error is CancellationError
                        || (error as? URLError)?.code == .cancelled
                    if isCancelled { return }
                    bridgeFailed = true
                    if mode == .auto {
                        bridgeOnline = false
                    }
                }

                // 智能路由：Bridge 断开、报错或未命中时，自动无感降级到手机端纯 Swift 原生多源直连引擎
                let shouldFallbackNative = (mode == .auto) && (bridgeFailed || resolved?.found != true)
                if shouldFallbackNative, !Task.isCancelled {
                    lyricStatusText = "原生直连匹配歌词中..."
                    let nativeRes = await NativeLyricsService.shared.resolveAutoLyrics(
                        track: track,
                        sourcePref: pref,
                        storefront: sf,
                        autoBackfillTranslation: backfill,
                        deferTranslationBackfill: true,
                        force: force
                    )
                    if nativeRes.found || resolved == nil {
                        resolved = nativeRes
                    }
                }
            }

            guard !Task.isCancelled, currentTrack?.canonicalKey == track.canonicalKey else { return }
            guard let res = resolved else {
                lyricStatusText = "歌词服务未连接"
                return
            }

            if res.found, let content = res.content, !content.isEmpty {
                let fmt = res.format ?? .lrc
                currentLyricFormat = fmt
                currentLyricContent = content
                currentTranslationLrc = res.translationLrc
                lyricSourceLabel = res.source ?? fmt.rawValue.uppercased()
                currentMatchedLyricSource = LyricSourcePref.fromMatched(sourceId: res.sourceId, sourceLabel: res.source)
                    ?? (pref != .auto ? pref : nil)
                lyricStatusText = res.syllableSynced == true ? "逐字同步 · \(lyricSourceLabel)" : "逐行同步 · \(lyricSourceLabel)"
                pushTrackToStage(track: track, format: fmt, content: content, translation: res.translationLrc, coverDataUrl: currentCoverDataUrl)
                // 歌词就绪瞬间用实时真实音频时钟（及真实出声状态）硬锁相，避免歌词晚到或音频尚在缓冲时错拍
                sendClockSnapshotToStage(discontinuity: true)

                // 两阶段无阻塞翻译补全：外文逐字词已先一步上屏，后台静默抓网易云中文译文并平滑挂载；
                // F28: 即使命中磁盘缓存，若上次翻译失败且已过重试冷却窗口，也自动后台重试补齐译文
                if backfill && NativeLyricsService.shouldAttemptTranslationBackfill(for: res, autoBackfill: backfill) {
                    if let updated = await NativeLyricsService.shared.backfillTranslationIfNeeded(
                        response: res,
                        track: track,
                        sourcePref: pref,
                        storefront: sf,
                        autoBackfillTranslation: backfill
                    ),
                    !Task.isCancelled,
                    currentTrack?.canonicalKey == track.canonicalKey,
                    let newContent = updated.content, !newContent.isEmpty {
                        let newFmt = updated.format ?? fmt
                        currentLyricFormat = newFmt
                        currentLyricContent = newContent
                        currentTranslationLrc = updated.translationLrc
                        lyricSourceLabel = updated.source ?? lyricSourceLabel
                        if let matched = LyricSourcePref.fromMatched(sourceId: updated.sourceId, sourceLabel: updated.source) {
                            currentMatchedLyricSource = matched
                        }
                        lyricStatusText = updated.syllableSynced == true ? "逐字同步 · \(lyricSourceLabel)" : "逐行同步 · \(lyricSourceLabel)"
                        pushTrackToStage(track: track, format: newFmt, content: newContent, translation: updated.translationLrc, coverDataUrl: currentCoverDataUrl)
                    }
                }
            } else if res.instrumental == true {
                lyricStatusText = "纯音乐，请欣赏"
                lyricSourceLabel = "纯音乐"
                currentMatchedLyricSource = nil
            } else {
                lyricStatusText = "暂未找到匹配歌词"
                lyricSourceLabel = ""
                currentMatchedLyricSource = nil
            }
        }
    }

    /// 在切歌/重播/恢复的同步主线程帧内优先复用当前已显同源封面或内存缓存镜像（含列表 200/320px 缩略图），
    /// 返回是否仍需后台异步补齐高清大图、调色板或 Web Data URL。
    private func seedArtworkSynchronously(
        for track: TrackItem,
        previousTrack: TrackItem?,
        previousArtwork: UIImage?,
        previousCoverDataUrl: String?
    ) -> Bool {
        let artworkTargetPx = UIDevice.current.userInterfaceIdiom == .pad ? 1024 : 800
        let prevUrl = previousTrack?.artworkUrl.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let newUrl = track.artworkUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let sameArtworkAsCurrent = previousArtwork != nil && (
            (!newUrl.isEmpty && newUrl == prevUrl)
                || (newUrl.isEmpty && previousTrack?.canonicalKey == track.canonicalKey)
        )
        let syncHit = newUrl.isEmpty
            ? nil
            : ArtworkCacheActor.shared.bestAvailableCachedImageSync(for: newUrl, targetPixelSize: artworkTargetPx)
        let syncPalette = newUrl.isEmpty
            ? nil
            : ArtworkCacheActor.shared.cachedPaletteSync(for: newUrl)

        if let syncHit {
            if currentArtworkImage !== syncHit.image {
                currentArtworkImage = syncHit.image
            }
            if !sameArtworkAsCurrent {
                currentCoverDataUrl = nil
            } else {
                currentCoverDataUrl = previousCoverDataUrl
            }
            if let syncPalette {
                albumPalette = syncPalette
            }
            let hasDataUrlIfNeeded = (stage.backend == .metal) || (currentCoverDataUrl != nil)
            return !syncHit.meetsTarget || syncPalette == nil || !hasDataUrlIfNeeded
        }

        if sameArtworkAsCurrent, let previousArtwork {
            if currentArtworkImage !== previousArtwork {
                currentArtworkImage = previousArtwork
            }
            currentCoverDataUrl = previousCoverDataUrl
            if let syncPalette {
                albumPalette = syncPalette
            }
            let hasDataUrlIfNeeded = (stage.backend == .metal) || (currentCoverDataUrl != nil)
            return !newUrl.isEmpty && (syncPalette == nil || !hasDataUrlIfNeeded)
        }

        currentArtworkImage = nil
        currentCoverDataUrl = nil
        if newUrl.isEmpty {
            stage.updateArtwork(nil)
            return false
        }
        return true
    }

    private func loadArtworkAndPalette(for track: TrackItem) {
        activeArtworkTask?.cancel()
        let urlStr = track.artworkUrl
        let trimmedUrl = urlStr.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = bridgeBaseURL
        let trackKey = track.canonicalKey
        let needsDataUrl = (stage.backend != .metal)

        activeArtworkTask = Task {
            let artworkTargetPx = UIDevice.current.userInterfaceIdiom == .pad ? 1024 : 800
            let result = await ArtworkCacheActor.shared.loadArtwork(
                urlString: urlStr,
                bridgeBaseURL: base,
                includeDataUrl: needsDataUrl,
                maxPixelSize: artworkTargetPx
            )
            guard !Task.isCancelled,
                  currentTrack?.canonicalKey == trackKey,
                  currentTrack?.artworkUrl.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedUrl else { return }
            if let img = result.image {
                // 直接替换高清纹理/图像，避免缩略图升级高清时叠加 0.55s SwiftUI 事务引起封面重绘闪烁；背景色盘仍平滑过渡
                if self.currentArtworkImage !== img {
                    self.currentArtworkImage = img
                }
                withAnimation(.easeInOut(duration: 0.55)) {
                    self.albumPalette = result.palette
                }
            } else if self.currentArtworkImage == nil {
                withAnimation(.easeInOut(duration: 0.55)) {
                    self.albumPalette = result.palette
                }
                self.stage.updateArtwork(nil)
            }
            if let dataUrl = result.dataUrl {
                self.currentCoverDataUrl = dataUrl
            }
            self.provideWebArtworkIfNeeded()
            // Metal 后端已通过 currentArtworkImage / albumPalette 的 didSet 直接增量更新封面纹理与色盘，无需整曲重排；
            // 仅 WebGL2 兼容后端补发 coverDataUrl（且 WebGL2 侧会跳过歌词重排与滚动复位）(F18)
            if self.stage.backend != .metal, let current = self.currentTrack {
                self.pushTrackToStage(
                    track: current,
                    format: self.currentLyricFormat,
                    content: self.currentLyricContent,
                    translation: self.currentTranslationLrc,
                    coverDataUrl: self.currentCoverDataUrl
                )
            }
            self.syncNowPlayingMetadata()
        }
    }

    // MARK: - Transport Actions

    func togglePlayPause() {
        guard let track = currentTrack else {
            if let fallback = library.recent.first ?? library.favorites.first {
                let fallbackQueue = !library.recent.isEmpty ? library.recent : library.favorites
                playTrack(fallback, inQueue: fallbackQueue, openFullPlayer: false)
            }
            return
        }
        if isCurrentTrackPendingLoad {
            let activeQueue = queue.isEmpty ? library.recent : queue
            let savedSeek = (pendingSeekIntent?.trackKey == track.canonicalKey) ? pendingSeekIntent?.seconds : nil
            playTrack(track, inQueue: activeQueue, at: queueIndex, openFullPlayer: false, initialSeekSec: savedSeek)
            return
        }
        if isPlaying {
            isPlaying = false
            pendingSeekIntent = nil
            audio.pause()
        } else {
            isPlaying = true
            audio.play()
        }
        syncNowPlayingMetadata()
    }

    func seek(to seconds: Double, autoPlayIfPaused: Bool = false) {
        let clamped = max(0, min(durationSec > 0 ? durationSec : seconds, seconds))
        if isCurrentTrackPendingLoad, let track = currentTrack {
            let activeQueue = queue.isEmpty ? library.recent : queue
            if autoPlayIfPaused || isPlaying {
                playTrack(track, inQueue: activeQueue, at: queueIndex, openFullPlayer: false, initialSeekSec: clamped)
            } else {
                // 冷启动暂停态仅拖动进度条时记录目标秒数，后续点播放即从该秒数起播
                pendingSeekIntent = (sessionId: playbackSessionId, trackKey: track.canonicalKey, seconds: clamped, autoPlay: false)
                currentTimeSec = clamped
                reconcileProgressAnchor(reportedPos: clamped, durationSec: durationSec, isAdvancing: false, discontinuity: true)
            }
            return
        }
        // 新歌正在解析直链 URL 尚未挂载音频流时点按歌词：记录最新目标秒数，等 loadStream 到达后一步精确落位，不被 0:00 覆盖
        if isSwitchingTrack, let track = currentTrack {
            let wantPlay = autoPlayIfPaused || isPlaying
            if wantPlay {
                isPlaying = true
            }
            pendingSeekIntent = (sessionId: playbackSessionId, trackKey: track.canonicalKey, seconds: clamped, autoPlay: wantPlay)
            currentTimeSec = clamped
            reconcileProgressAnchor(reportedPos: clamped, durationSec: durationSec, isAdvancing: false, discontinuity: true)
            return
        }
        currentTimeSec = clamped
        reconcileProgressAnchor(reportedPos: clamped, durationSec: durationSec, isAdvancing: false, discontinuity: true)
        let now = CACurrentMediaTime()
        lastSystemSnapshotAt = now
        // 对齐原版 Apple Music lastTapDate 1.0 秒防回跳守卫（0x97d4f8）：提交 seek 后 1.0s 内屏蔽滞后的旧进度快照
        suppressSystemClockUntil = now + 1.0
        let shouldStartPlaying = autoPlayIfPaused && !isPlaying
        audio.seek(to: clamped) { [weak self] confirmed in
            guard let self else { return }
            self.currentTimeSec = confirmed
            self.reconcileProgressAnchor(
                reportedPos: confirmed,
                durationSec: self.durationSec,
                isAdvancing: self.audio.isClockAdvancing,
                discontinuity: true
            )
            self.lastSystemSnapshotAt = CACurrentMediaTime()
            if shouldStartPlaying {
                self.isPlaying = true
                self.audio.play()
            }
            self.syncNowPlayingMetadata()
        }
    }

    /// 进度条开始横向拖动：冻结舞台自动走时并切换为刚性平滑跟随模式，准备 120Hz 1:1 实时预览逐字歌词进度
    func beginProgressScrubbing(initialSeconds: Double) {
        let clamped = max(0, min(durationSec > 0 ? durationSec : initialSeconds, initialSeconds))
        isUserScrubbing = true
        lastScrubPreviewSentAt = CACurrentMediaTime()
        lastScrubPreviewSec = clamped
        stage.notifyManualSeekStarted()
        stage.setScrubbing(true)
        guard !lastStageVisualPaused else { return }
        // 仅在起拖首帧带 discontinuity: true 退出歌词浏览态并唤醒暂停低帧率
        sendClockSnapshotToStage(
            discontinuity: true,
            explicitPos: clamped,
            explicitAdvancing: false,
            wakeInteractiveFrameRate: true
        )
    }

    /// 进度条拖动中实时同步逐字歌词进度与当前句滚动位置（不触发底层音频 seek，原生 Metal 120Hz 实时逐字预览）
    func previewProgressScrub(to seconds: Double) {
        guard isUserScrubbing else { return }
        let clamped = max(0, min(durationSec > 0 ? durationSec : seconds, seconds))
        guard !lastStageVisualPaused else { return }

        let now = CACurrentMediaTime()
        let elapsed = now - lastScrubPreviewSentAt
        let delta = abs(clamped - lastScrubPreviewSec)
        let isMetal = (stage.backend == .metal)
        let minInterval = isMetal ? 0.008 : 0.016
        let minDelta = isMetal ? 0.004 : 0.012
        guard elapsed >= minInterval || delta >= 0.06 else { return }
        guard delta >= minDelta || elapsed >= 0.06 else { return }

        lastScrubPreviewSentAt = now
        lastScrubPreviewSec = clamped
        sendClockSnapshotToStage(
            discontinuity: false,
            explicitPos: clamped,
            explicitAdvancing: false,
            wakeInteractiveFrameRate: true
        )
    }

    /// 进度条松手或手势取消：退出拖动刚性模式、提交最终目标时间到音频引擎并恢复正常时钟同步
    func endProgressScrubbing(commitSeconds: Double?) {
        let wasScrubbing = isUserScrubbing
        isUserScrubbing = false
        lastScrubPreviewSentAt = 0
        lastScrubPreviewSec = -1
        stage.setScrubbing(false)
        guard wasScrubbing else { return }

        if let target = commitSeconds {
            seek(to: target)
        } else {
            sendClockSnapshotToStage(discontinuity: true)
        }
    }

    func nextTrack() {
        if audio.mode == .systemAppleMusic && !isPlayingAppQueue {
            audio.skipSystemAppleMusicNext()
            return
        }
        guard !queue.isEmpty else { return }
        if isShuffled && queue.count > 1 {
            var nextIdx = Int.random(in: 0..<queue.count)
            if nextIdx == queueIndex { nextIdx = (queueIndex + 1) % queue.count }
            queueIndex = nextIdx
        } else {
            queueIndex = (queueIndex + 1) % queue.count
        }
        playTrack(queue[queueIndex], inQueue: queue, at: queueIndex, openFullPlayer: false)
    }

    func previousTrack() {
        if audio.mode == .systemAppleMusic && !isPlayingAppQueue {
            audio.skipSystemAppleMusicPrevious()
            return
        }
        if liveDisplayedTimeSec() > 3.5 {
            seek(to: 0)
            return
        }
        guard !queue.isEmpty else { return }
        queueIndex = (queueIndex - 1 + queue.count) % queue.count
        playTrack(queue[queueIndex], inQueue: queue, at: queueIndex, openFullPlayer: false)
    }

    func beginVolumeDrag() {
        systemVolume.beginUserDrag()
    }

    func updateVolume(_ val: Float) {
        let clamped = max(0, min(1, val))
        volume = clamped
        systemVolume.setUserVolume(clamped)
    }

    func endVolumeDrag(_ val: Float) {
        let clamped = max(0, min(1, val))
        volume = clamped
        systemVolume.endUserDrag(finalValue: clamped)
    }

    @discardableResult
    func stepVolume(delta: Float) -> Float {
        let updated = systemVolume.stepUserVolume(delta: delta)
        volume = updated
        return updated
    }

    func refreshSystemVolume() {
        systemVolume.refreshFromSystem()
        volume = systemVolume.volume
        audioRouteName = systemVolume.routeName
    }

    /// 支持待播清单拖拽重排，按原始槽位索引精确追踪当前播放曲目（队列含同名同曲重复项也不错位）
    func moveQueueItems(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard !queue.isEmpty, !source.isEmpty else { return }
        let oldPlayingIndex = queueIndex
        var trackedIndices = Array(queue.indices)
        queue.move(fromOffsets: source, toOffset: destination)
        trackedIndices.move(fromOffsets: source, toOffset: destination)
        if oldPlayingIndex >= 0 && oldPlayingIndex < trackedIndices.count,
           let movedPos = trackedIndices.firstIndex(of: oldPlayingIndex) {
            queueIndex = movedPos
        } else if let playingKey = currentTrack?.canonicalKey,
                  let fallbackIdx = queue.firstIndex(where: { $0.canonicalKey == playingKey }) {
            queueIndex = fallbackIdx
        }
        HapticsManager.shared.queueReordered()
    }

    private func wireSystemVolumeCallbacks() {
        systemVolume.onVolumeChanged = { [weak self] sysVol in
            guard let self else { return }
            if abs(self.volume - sysVol) >= 0.001 {
                self.volume = sysVol
            }
        }
        systemVolume.onRouteChanged = { [weak self] route in
            guard let self else { return }
            if self.audioRouteName != route {
                self.audioRouteName = route
            }
        }
    }

    func toggleShuffle() {
        isShuffled.toggle()
        if audio.mode == .systemAppleMusic {
            audio.setSystemAppleMusicShuffle(isShuffled)
        }
    }

    func cycleRepeatMode() {
        repeatMode = repeatMode.next
        if audio.mode == .systemAppleMusic {
            audio.setSystemAppleMusicRepeat(repeatMode)
        }
    }

    func chineseScriptMode(for track: TrackItem?) -> ChineseScriptMode {
        guard let key = track?.canonicalKey, !key.isEmpty else { return .original }
        return trackChineseScriptModes[key] ?? .original
    }

    func setChineseScriptMode(_ mode: ChineseScriptMode, for track: TrackItem) {
        let key = track.canonicalKey
        guard !key.isEmpty else { return }
        if mode == .original {
            trackChineseScriptModes.removeValue(forKey: key)
        } else {
            trackChineseScriptModes[key] = mode
        }
        persistTrackChineseScriptModes()
        HapticsManager.shared.toggleSwitch()

        if currentTrack?.canonicalKey == key {
            pushTrackToStage(
                track: currentTrack ?? track,
                format: currentLyricFormat,
                content: currentLyricContent,
                translation: currentTranslationLrc,
                coverDataUrl: currentCoverDataUrl
            )
            syncNowPlayingMetadata()
        }
    }

    func displayTitle(for track: TrackItem) -> String {
        NativeLyricsCrypto.convertChineseScript(track.title, mode: chineseScriptMode(for: track), protectJapanese: true)
    }

    func displayArtist(for track: TrackItem) -> String {
        NativeLyricsCrypto.convertChineseScript(track.artist, mode: chineseScriptMode(for: track), protectJapanese: true)
    }

    /// 智能单按钮繁简切换：自动识别默认歌词为简体还是繁体，提供一键反向切换并在切回时无损还原原稿
    func chineseScriptToggleAction(for track: TrackItem) -> (title: String, targetMode: ChineseScriptMode)? {
        let defaultScript: DetectedChineseScript
        if currentTrack?.canonicalKey == track.canonicalKey {
            defaultScript = currentTrackDefaultChineseScript
        } else {
            defaultScript = NativeLyricsCrypto.detectDefaultChineseScript(
                lyricContent: "",
                format: .lrc,
                translationLrc: nil,
                fallbackMetadata: "\(track.title) \(track.artist)"
            )
        }

        let currentMode = chineseScriptMode(for: track)
        if defaultScript == .none && currentMode == .original {
            return nil
        }

        let effectiveDefault: DetectedChineseScript = (defaultScript == .traditional) ? .traditional : .simplified
        let currentlyShowingTraditional = (currentMode == .traditional)
            || (currentMode == .original && effectiveDefault == .traditional)

        if currentlyShowingTraditional {
            let target: ChineseScriptMode = (effectiveDefault == .simplified) ? .original : .simplified
            return (title: "切换为简体", targetMode: target)
        } else {
            let target: ChineseScriptMode = (effectiveDefault == .traditional) ? .original : .traditional
            return (title: "切换为繁体", targetMode: target)
        }
    }

    private func refreshDetectedChineseScript(
        track: TrackItem,
        format: LyricFormat,
        content: String,
        translation: String?
    ) {
        let detectKey = "\(track.canonicalKey)|\(format.rawValue)|\(content.count)|\(content.prefix(48))|\(translation?.count ?? 0)|\(translation?.prefix(24) ?? "")"
        guard detectKey != lastChineseScriptDetectKey else { return }
        lastChineseScriptDetectKey = detectKey
        currentTrackDefaultChineseScript = NativeLyricsCrypto.detectDefaultChineseScript(
            lyricContent: content,
            format: format,
            translationLrc: translation,
            fallbackMetadata: "\(track.title) \(track.artist)"
        )
    }

    func setLyricEngineMode(_ mode: LyricEngineMode) {
        lyricEngineMode = mode
        defaults.set(mode.rawValue, forKey: lyricEngineModeKey)
    }

    private func provideWebArtworkIfNeeded() {
        if stage.backend != .metal, currentCoverDataUrl == nil, let image = currentArtworkImage, let track = currentTrack {
            // Metal 路径不编码封面。首次切到 WebGL 时后台补齐，切歌后丢弃迟到的结果。
            let session = playbackSessionId
            Task { [weak self] in
                let url = await Task.detached(priority: .utility) {
                    image.jpegData(compressionQuality: 0.8).map { "data:image/jpeg;base64," + $0.base64EncodedString() }
                }.value
                guard let self, let url, self.playbackSessionId == session, self.currentArtworkImage === image,
                      self.stage.backend != .metal else { return }
                self.currentCoverDataUrl = url
                self.pushTrackToStage(track: track, format: self.currentLyricFormat, content: self.currentLyricContent,
                                      translation: self.currentTranslationLrc, coverDataUrl: url)
            }
        }
    }

    func setStageRendererBackend(_ backend: StageRendererBackend) {
        stageRendererBackend = backend
        defaults.set(backend.rawValue, forKey: stageRendererBackendKey)
        stage.setBackend(backend)
        provideWebArtworkIfNeeded()
        stage.setLyricsLayerVisible(showLyrics)
        if let img = currentArtworkImage {
            stage.updateArtwork(img, immediate: true)
        }
        setStageVisualVisible(shouldStageVisualBeActive)
    }

    func setStageRenderProfile(_ profile: StageRenderProfile) {
        stageRenderProfile = profile
        defaults.set(profile.rawValue, forKey: stageRenderProfileKey)
        stage.applyRenderProfile(profile)
    }

    func setKeepScreenAwakeOnLyrics(_ enabled: Bool) {
        keepScreenAwakeOnLyrics = enabled
        defaults.set(enabled, forKey: keepScreenAwakeKey)
        refreshIdleTimerState()
    }

    @ObservationIgnored private var mirrorBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    private func finishMirrorFlush() {
        guard mirrorBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(mirrorBackgroundTask)
        mirrorBackgroundTask = .invalid
    }

    private func flushMirrorsInBackground() {
        guard mirrorBackgroundTask == .invalid else { return }
        mirrorBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Save library mirrors") { [weak self] in
            self?.finishMirrorFlush()
        }
        Task { @MainActor in
            await mirrorStore.flushPersistence()
            finishMirrorFlush()
        }
    }

    func setAppForeground(_ foreground: Bool) {
        isAppForeground = foreground
        refreshIdleTimerState()
        AudioBeatAnalyzer.shared.setVisualConsumerActive(foreground && !lastStageVisualPaused)
        if foreground {
            refreshSystemVolume()
            probeExternalAppleMusicIfNeeded()
        } else {
            refreshSystemPollingProfile()
            // 退后台前触发收藏镜像后台队列落盘，避免刚确认的收藏尚未写盘就被系统挂起
            flushMirrorsInBackground()
        }
    }

    /// 零开销防息屏控制（仅修改系统 isIdleTimerDisabled 标志，无定时器/无 CPU/GPU 额外开销）：
    /// 严格仅在「前台 + 展开播放页 + 正在看歌词 + 正在播放」时禁止自动变暗息屏，
    /// 一旦暂停、切回封面、收起播控页、曲目播完或退后台即刻恢复系统自动息屏。
    private func refreshIdleTimerState() {
        let shouldKeepAwake = keepScreenAwakeOnLyrics
            && isAppForeground
            && isPlayerExpanded
            && showLyrics
            && isPlaying
        if UIApplication.shared.isIdleTimerDisabled != shouldKeepAwake {
            UIApplication.shared.isIdleTimerDisabled = shouldKeepAwake
        }
    }

    /// 回到前台或启动时检测用户是否在原生 Apple Music App 中主动开始了播放：
    /// 若 Glow Music 当前未在播网易云/QQ/演示曲目，则自动开启联动接管，无需任何手动开关。
    private func probeExternalAppleMusicIfNeeded() {
        guard !isSwitchingTrack else { return }
        if (audio.mode == .avPlayer || audio.mode == .demoClock) && isPlaying {
            refreshSystemPollingProfile()
            return
        }
        if appleMusicSyncEnabled {
            refreshSystemPollingProfile()
            return
        }
        let activated = audio.probeExternalAppleMusicIfPlaying { [weak self] in
            self?.appleMusicSyncEnabled = true
        }
        if activated {
            refreshSystemPollingProfile()
        }
    }

    private func refreshSystemPollingProfile() {
        let highFreq = isAppForeground && !lastStageVisualPaused && isPlaying
        audio.updateSystemPollingProfile(isForeground: isAppForeground, highFrequency: highFreq)
    }

    func saveLocalLyricPreferences() {
        defaults.set(bridgeSettings.storefront.rawValue, forKey: localStorefrontKey)
        defaults.set(bridgeSettings.lyricSourcePref.rawValue, forKey: localLyricSourceKey)
        defaults.set(bridgeSettings.autoBackfillTranslation, forKey: localAutoBackfillKey)
        defaults.set(bridgeSettings.neteaseQuality.rawValue, forKey: localNeQualityKey)
        defaults.set(bridgeSettings.qqQuality.rawValue, forKey: localQqQualityKey)
        defaults.set(kugouQuality.rawValue, forKey: localKugouQualityKey)
    }

    /// 获取指定歌曲生效的逐字词源偏好：有单曲覆盖用单曲，否则自动回归全局默认（默认 `.auto` 自动最优）
    func lyricSourcePref(for track: TrackItem?) -> LyricSourcePref {
        guard let key = track?.canonicalKey, !key.isEmpty else {
            return bridgeSettings.lyricSourcePref
        }
        return trackLyricSourcePrefs[key] ?? bridgeSettings.lyricSourcePref
    }

    /// 播放页「本曲词源」菜单展示与打勾的实际词源：
    /// 优先显示当前实际命中的具体词源（自动最优命中哪家就勾选哪家）；尚未匹配完成时回退到单曲/全局手动指定词源
    func displayedLyricSource(for track: TrackItem?) -> LyricSourcePref? {
        guard let track else { return nil }
        let key = track.canonicalKey
        if currentTrack?.canonicalKey == key, let matched = currentMatchedLyricSource {
            return matched
        }
        if let pinned = trackLyricSourcePrefs[key], pinned != .auto {
            return pinned
        }
        if bridgeSettings.lyricSourcePref != .auto {
            return bridgeSettings.lyricSourcePref
        }
        return nil
    }

    /// 仅针对单首歌曲独立切换词源，不影响其他歌曲（切到下一首歌自动恢复自动最优），并立即重新匹配本曲歌词
    func setLyricSourcePref(_ pref: LyricSourcePref, for track: TrackItem?) {
        guard let track else { return }
        let key = track.canonicalKey
        guard !key.isEmpty else { return }
        if pref == bridgeSettings.lyricSourcePref {
            trackLyricSourcePrefs.removeValue(forKey: key)
        } else {
            trackLyricSourcePrefs[key] = pref
        }
        persistTrackLyricSourcePrefs()
        HapticsManager.shared.toggleSwitch()
        if currentTrack?.canonicalKey == key {
            fetchLyricsForTrack(track, force: true)
        }
    }

    // MARK: - Stage Visual Lifecycle & Options

    /// 原生 Metal 引擎在播放页展开期间统一承担封面模式与歌词模式背景，WebGL2 兼容模式仅在歌词模式运行
    var shouldStageVisualBeActive: Bool {
        guard isAppForeground, isPlayerExpanded else { return false }
        return stageRendererBackend == .metal ? true : showLyrics
    }

    func setStageVisualVisible(_ visible: Bool) {
        let shouldPause = !visible
        guard shouldPause != lastStageVisualPaused else { return }
        lastStageVisualPaused = shouldPause
        AudioBeatAnalyzer.shared.setVisualConsumerActive(visible && isAppForeground)
        refreshSystemPollingProfile()
        if !shouldPause {
            // 遵守 Codex 协议：恢复显示前先发送权威时钟，再解除暂停
            sendClockSnapshotToStage(discontinuity: true)
        }
        stage.updateOptions(["pausedVisual": shouldPause])
    }

    func updateStageInsets(
        top: CGFloat,
        bottom: CGFloat,
        left: CGFloat = 0,
        right: CGFloat = 0,
        widescreen: Bool = false
    ) {
        let roundedTop = round(top)
        let roundedBot = round(bottom)
        let roundedLeft = round(left)
        let roundedRight = round(right)
        guard abs(roundedTop - lastSentInsets.top) >= 1
            || abs(roundedBot - lastSentInsets.bottom) >= 1
            || abs(roundedLeft - lastSentInsets.left) >= 1
            || abs(roundedRight - lastSentInsets.right) >= 1
            || widescreen != lastSentInsets.widescreen else {
            return
        }
        lastSentInsets = (roundedTop, roundedBot, roundedLeft, roundedRight, widescreen)
        stage.updateOptions([
            "topInsetPx": Double(roundedTop),
            "bottomInsetPx": Double(roundedBot),
            "leftInsetPx": Double(roundedLeft),
            "rightInsetPx": Double(roundedRight),
            "widescreen": widescreen,
        ])
    }

    func applyEngineConfig() {
        persistEngineConfig()
        stage.updateEngineConfig(engineConfig)
        stage.updateOptions(["config": engineConfig.toBridgeDictionary()])
    }

    func resetEngineConfig() {
        engineConfig = .default
        lyricOffsetSec = 0.0
        persistEngineConfig()
        defaults.set(0.0, forKey: offsetKey)
        stage.updateEngineConfig(engineConfig)
        stage.updateOptions([
            "config": engineConfig.toBridgeDictionary(),
            "lyricOffsetSec": 0.0,
        ])
    }

    func applyVelvetPreset(_ preset: FluidVelvetPreset) {
        engineConfig.scrimStrength = preset.scrimStrength
        engineConfig.bgSaturation = preset.bgSaturation
        engineConfig.bgDepthContrast = preset.bgDepthContrast
        applyEngineConfig()
    }

    func setLyricOffset(_ offset: Double) {
        lyricOffsetSec = (offset * 100).rounded() / 100
        defaults.set(lyricOffsetSec, forKey: offsetKey)
        stage.updateOptions(["lyricOffsetSec": lyricOffsetSec])
    }

    func toggleTranslation() {
        showTranslation.toggle()
        defaults.set(showTranslation, forKey: translationKey)
        stage.updateOptions(["showTranslation": showTranslation])
        HapticsManager.shared.toggleSwitch()
    }

    func setBridgeBaseURL(_ newUrl: String) {
        let cleaned = newUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !cleaned.isEmpty else { return }
        bridgeBaseURL = cleaned
        defaults.set(cleaned, forKey: bridgeUrlKey)
        Task { await bootstrap() }
    }

    func updateBridgeSettings(_ patch: [String: Any]) async {
        saveLocalLyricPreferences()
        if let updated = try? await api.updateSettings(patch) {
            bridgeSettings = updated
            saveLocalLyricPreferences()
        }
    }

    // MARK: - Search History (Persisted Locally)

    func recordSearchHistory(_ rawQuery: String) {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        searchHistory.removeAll { $0.localizedCaseInsensitiveCompare(trimmed) == .orderedSame }
        searchHistory.insert(trimmed, at: 0)
        if searchHistory.count > 20 {
            searchHistory = Array(searchHistory.prefix(20))
        }
        defaults.set(searchHistory, forKey: searchHistoryKey)
    }

    func removeSearchHistory(_ keyword: String) {
        searchHistory.removeAll { $0 == keyword }
        defaults.set(searchHistory, forKey: searchHistoryKey)
    }

    func clearSearchHistory() {
        searchHistory.removeAll()
        defaults.removeObject(forKey: searchHistoryKey)
    }

    // MARK: - Manual Glow Backup (Windows localStorage 1:1 Compatible)

    /// 1:1 对齐 src/core/lyrics/manualGlow.ts 的 normalizeManualGlowText：
    /// 折叠多余空白并去掉汉字与汉字之间的空格（如「天青色等烟雨 而我在等你」->「天青色等烟雨而我在等你」），
    /// 保留英文词间及中英混排处的单个空格。
    static func normalizeManualGlowText(_ text: String) -> String {
        let collapsed = text
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return "" }
        return collapsed.replacingOccurrences(
            of: #"(?<=\p{Han}) (?=\p{Han})"#,
            with: "",
            options: .regularExpression
        )
    }

    /// 规范化任意行文本或已有 text: 键，确保与 Codex getManualGlowLines 的 Map 键 100% 一致
    static func makeManualGlowLineKey(_ raw: String) -> String {
        let stripped = raw.hasPrefix("text:") ? String(raw.dropFirst(5)) : raw
        let normalized = normalizeManualGlowText(stripped)
        return normalized.isEmpty ? "" : "text:\(normalized)"
    }

    private static func normalizeManualGlowMark(_ mark: ManualGlowMark) -> ManualGlowMark? {
        let key: String
        if mark.lineKey.hasPrefix("text:") {
            key = makeManualGlowLineKey(mark.lineKey)
        } else if mark.lineKey.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[") {
            // 保留旧版 JSON 数组键，交由 Codex decodeManualGlowMarks 升级
            key = mark.lineKey
        } else {
            key = makeManualGlowLineKey(mark.lineKey)
        }
        guard !key.isEmpty else { return nil }
        return ManualGlowMark(lineKey: key, phrase: normalizeManualGlowText(mark.phrase))
    }

    func importManualGlowJSON(_ data: Data) throws -> Int {
        let rawObj = try JSONSerialization.jsonObject(with: data)
        guard let dict = rawObj as? [String: Any] else {
            throw NSError(domain: "GlowMusic", code: 1, userInfo: [NSLocalizedDescriptionKey: "JSON 格式需为曲目键到标记数组的字典"])
        }
        var parsed: [String: [ManualGlowMark]] = manualGlowBackup
        var count = 0
        for (trackKey, val) in dict {
            guard let arr = val as? [[String: Any]] else { continue }
            var list = parsed[trackKey] ?? []
            for item in arr {
                let rawKey = (item["lineKey"] as? String) ?? ""
                let rawPhrase = (item["phrase"] as? String) ?? ""
                guard let mark = Self.normalizeManualGlowMark(ManualGlowMark(lineKey: rawKey, phrase: rawPhrase)) else {
                    continue
                }
                if !list.contains(mark) {
                    list.append(mark)
                    count += 1
                }
            }
            parsed[trackKey] = list
        }
        manualGlowBackup = parsed
        persistManualGlowBackup()
        pushManualGlowBackupToStage()
        return count
    }

    func addManualGlowMark(trackKey: String, lineText: String, phrase: String) {
        let lineKey = Self.makeManualGlowLineKey(lineText)
        guard !lineKey.isEmpty, !trackKey.isEmpty else { return }
        let normalizedPhrase = Self.normalizeManualGlowText(phrase)
        let mark = ManualGlowMark(lineKey: lineKey, phrase: normalizedPhrase)
        var list = manualGlowBackup[trackKey] ?? []
        if !list.contains(mark) {
            list.append(mark)
            manualGlowBackup[trackKey] = list
            persistManualGlowBackup()
            pushManualGlowBackupToStage()
        }
    }

    func removeManualGlowMark(trackKey: String, mark: ManualGlowMark) {
        var list = manualGlowBackup[trackKey] ?? []
        let targetNorm = Self.normalizeManualGlowMark(mark)
        list.removeAll { item in
            item == mark || (targetNorm != nil && Self.normalizeManualGlowMark(item) == targetNorm)
        }
        if list.isEmpty {
            manualGlowBackup.removeValue(forKey: trackKey)
        } else {
            manualGlowBackup[trackKey] = list
        }
        persistManualGlowBackup()
        pushManualGlowBackupToStage()
    }

    func exportManualGlowData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(manualGlowBackup)
    }

    var currentManualGlowKey: String {
        guard let track = currentTrack else { return "" }
        if let custom = track.manualGlowTrackKey, !custom.isEmpty { return custom }
        return track.id
    }

    struct ManualGlowLineChoice: Identifiable, Hashable {
        let lineKey: String
        let displayText: String
        let count: Int
        var id: String { lineKey }
    }

    /// 提取当前歌曲去重后的歌词行：直接复用舞台同一套 MetalLyricParser 与 MetalManualGlowResolver，
    /// 彻底消除正则解析偏差，完美支持嵌套 x-bg 和声、带命名空间前缀 TTML 与繁简切换后的行键一致 (F27)
    func currentParsedLyricLineGroups() -> [ManualGlowLineChoice] {
        Self.parseManualGlowLineChoices(
            content: currentLyricContent,
            format: currentLyricFormat,
            scriptMode: chineseScriptMode(for: currentTrack)
        )
    }

    nonisolated static func parseManualGlowLineChoices(
        content: String,
        format: LyricFormat,
        scriptMode: ChineseScriptMode = .original
    ) -> [ManualGlowLineChoice] {
        let trimmedRaw = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRaw.isEmpty else { return [] }

        let parsed: [MetalLyricLine]
        let isTTML = format == .ttml || trimmedRaw.hasPrefix("<?xml") || trimmedRaw.contains("<tt") || content.contains("<p ")
        let isYRC = !isTTML && (format == .yrc || content.range(of: #"(?m)^\[\d+,\d+\]\(\d+,\d+,\d+\)"#, options: .regularExpression) != nil)
        if isTTML {
            parsed = MetalLyricParser.parseTTML(content)
        } else if isYRC {
            parsed = MetalLyricParser.parseYRC(content)
        } else {
            parsed = MetalLyricParser.parseLRC(content)
        }

        // 行键始终锚定原文（与 MetalLyricStageHost.loadTrack 在 applyChineseScript 前构建 glowChoices 严格一致）；
        // 编辑器展示文案始终统一转简体（日文假名自动保护），确保用户切繁体浏览时在手动特效里搜简体/填简体始终清晰可用
        let _ = scriptMode
        let orderedOriginal = MetalManualGlowResolver.orderedLineChoices(from: parsed)
        return orderedOriginal.map { item in
            let simplifiedDisplay = NativeLyricsCrypto.convertChineseScript(
                item.choice.text,
                mode: .simplified,
                protectJapanese: true
            )
            return ManualGlowLineChoice(
                lineKey: item.key,
                displayText: simplifiedDisplay.isEmpty ? item.choice.text : simplifiedDisplay,
                count: item.choice.occurrences.count
            )
        }
    }

    // MARK: - Private Wiring

    func liveDisplayedTimeSec() -> Double {
        progressAnchor.interpolatedTime(at: CACurrentMediaTime())
    }

    private func reconcileProgressAnchor(
        reportedPos: Double,
        durationSec newDuration: Double,
        isAdvancing: Bool,
        discontinuity: Bool
    ) {
        let next = progressAnchor.reconciled(
            reportedPos: reportedPos,
            durationSec: newDuration,
            isAdvancing: isAdvancing,
            hostNow: CACurrentMediaTime(),
            discontinuity: discontinuity
        )
        if next != progressAnchor {
            progressAnchor = next
        }
    }

    private func wireAudioCallbacks() {
        audio.onClockStateChanged = { [weak self] pos, dur, advancing, discontinuity in
            guard let self else { return }
            if advancing {
                self.playbackErrorText = nil
            }
            self.currentTimeSec = pos
            if dur > 0 { self.durationSec = dur }
            self.reconcileProgressAnchor(
                reportedPos: pos,
                durationSec: dur > 0 ? dur : self.durationSec,
                isAdvancing: advancing,
                discontinuity: discontinuity
            )
            if !self.isUserScrubbing {
                self.sendClockSnapshotToStage(
                    discontinuity: discontinuity,
                    explicitPos: pos,
                    explicitAdvancing: advancing
                )
            }
            self.syncNowPlayingMetadata()
        }

        audio.onPlaybackFailed = { [weak self] reason in
            guard let self else { return }
            if let failedKey = self.currentTrack?.canonicalKey {
                Task { await self.musicHub.invalidateStreamCache(for: failedKey) }
            }
            guard !self.recovering else { return }
            let failedSession = self.playbackSessionId
            // 1. 优先尝试同音质备用 CDN 节点（如酷狗 backupUrl 或 QQ 备用 sip），无损直切零降质
            if !self.pendingBackupStreamUrls.isEmpty,
               let track = self.currentTrack {
                let nextUrl = self.pendingBackupStreamUrls.removeFirst()
                let headers = self.pendingBackupStreamHeaders
                let mime = self.pendingBackupStreamMime
                self.currentStreamHost = nextUrl.host?.lowercased() ?? ""
                self.playbackErrorText = nil
                self.audio.loadStream(
                    url: nextUrl,
                    fallbackDurationSec: track.durationSec > 0 ? track.durationSec : 210,
                    autoPlay: true,
                    httpHeaders: headers,
                    overrideMIMEType: mime
                )
                return
            }

            // 2. 若当前为酷狗直连流全部同档 CDN 均失败，自动降级 320k/128k 或跨源重连一次
            if let track = self.currentTrack,
               track.backend == "kugou",
               self.recoveryStep != .crossPlatform {
                self.recovering = true
                self.showTransientBanner("酷狗音频节点异常，正在自动切换备用线路…")
                self.activePlayResolutionTask = Task { @MainActor [weak self] in
                    guard let self, !Task.isCancelled, self.playbackSessionId == failedSession else { return }
                    defer {
                        if self.playbackSessionId == failedSession { self.recovering = false }
                    }
                    let tryDowngrade = self.recoveryStep == .original && self.kugouQuality != .mp3_128
                    var stream: NativeMusicHub.ResolvedDirectPlayback?
                    if tryDowngrade {
                        self.recoveryStep = .downgraded
                        stream = await self.musicHub.resolveTrackStream(
                            track: track, neteaseQuality: self.bridgeSettings.neteaseQuality,
                            qqQuality: self.bridgeSettings.qqQuality,
                            kugouQuality: self.kugouQuality == .flac ? .mp3_320 : .mp3_128,
                            allowFallback: false
                        )
                    }
                    guard !Task.isCancelled, self.playbackSessionId == failedSession else { return }
                    if stream?.isTrial != false {
                        self.recoveryStep = .crossPlatform
                        stream = await self.musicHub.resolveTrackStream(
                            track: track, neteaseQuality: self.bridgeSettings.neteaseQuality,
                            qqQuality: self.bridgeSettings.qqQuality, skipOriginal: true
                        )
                    }
                    guard !Task.isCancelled, self.playbackSessionId == failedSession,
                          self.currentTrack?.canonicalKey == track.canonicalKey else { return }
                    if let cross = stream, !cross.isTrial {
                        self.pendingBackupStreamUrls = cross.backupUrls
                        self.pendingBackupStreamHeaders = cross.headers
                        self.pendingBackupStreamMime = cross.mimeType
                        self.currentStreamHost = cross.url.host?.lowercased() ?? ""
                        self.recovering = false
                        self.qualityBadge = cross.qualityLabel
                        self.playbackErrorText = nil
                        if let r = cross.fallbackReason, !r.isEmpty {
                            self.showTransientBanner(r)
                        }
                        let crossCacheKey: String? = cross.isTrial
                            ? nil
                            : "\(track.canonicalKey)|\(cross.ext)|\(cross.qualityLabel)"
                        self.audio.loadStream(
                            url: cross.url,
                            fallbackDurationSec: track.durationSec > 0 ? track.durationSec : 210,
                            autoPlay: true,
                            httpHeaders: cross.headers,
                            overrideMIMEType: cross.mimeType,
                            cacheKey: crossCacheKey
                        )
                        return
                    }
                    self.isPlaying = false
                    self.playbackErrorText = reason
                    self.showTransientBanner("音频播放失败：\(reason)")
                    self.sendClockSnapshotToStage(discontinuity: false, explicitAdvancing: false)
                }
                return
            }

            // 3. 若 QQ / Apple Music 曲目在原节点或跨源酷狗节点全部失败，自动补救切至网易云音源（仅一次，绝不循环）
            if let track = self.currentTrack,
               track.backend != "netease",
               !self.triedSecondaryNeteaseRecovery {
                self.triedSecondaryNeteaseRecovery = true
                self.recovering = true
                let isKugouNode = self.currentStreamHost.contains("kugou")
                self.showTransientBanner(isKugouNode ? "酷狗备用节点异常，正在切换网易云音源…" : "当前音频节点异常，正在尝试切换备用音源…")
                self.activePlayResolutionTask = Task { @MainActor [weak self] in
                    guard let self, !Task.isCancelled, self.playbackSessionId == failedSession else { return }
                    defer {
                        if self.playbackSessionId == failedSession { self.recovering = false }
                    }
                    let fallback = await self.musicHub.resolveFallbackPlatformStream(
                        track: track,
                        target: "netease",
                        neteaseQuality: self.bridgeSettings.neteaseQuality,
                        qqQuality: self.bridgeSettings.qqQuality,
                        kugouQuality: self.kugouQuality,
                        reason: "已自动切换网易云音源继续播放"
                    )
                    guard !Task.isCancelled, self.playbackSessionId == failedSession,
                          self.currentTrack?.canonicalKey == track.canonicalKey else { return }
                    if let fallback, !fallback.isTrial {
                        self.pendingBackupStreamUrls = fallback.backupUrls
                        self.pendingBackupStreamHeaders = fallback.headers
                        self.pendingBackupStreamMime = fallback.mimeType
                        self.currentStreamHost = fallback.url.host?.lowercased() ?? ""
                        self.recovering = false
                        self.qualityBadge = fallback.qualityLabel
                        self.playbackErrorText = nil
                        if let r = fallback.fallbackReason, !r.isEmpty {
                            self.showTransientBanner(r)
                        }
                        let cacheKey = "\(track.canonicalKey)|\(fallback.ext)|\(fallback.qualityLabel)"
                        self.audio.loadStream(
                            url: fallback.url,
                            fallbackDurationSec: track.durationSec > 0 ? track.durationSec : 210,
                            autoPlay: true,
                            httpHeaders: fallback.headers,
                            overrideMIMEType: fallback.mimeType,
                            cacheKey: cacheKey
                        )
                        return
                    }
                    self.isPlaying = false
                    self.playbackErrorText = reason
                    self.showTransientBanner("音频播放失败：\(reason)")
                    self.sendClockSnapshotToStage(discontinuity: false, explicitAdvancing: false)
                }
                return
            }

            self.isPlaying = false
            self.playbackErrorText = reason
            self.reconcileProgressAnchor(
                reportedPos: self.currentTimeSec,
                durationSec: self.durationSec,
                isAdvancing: false,
                discontinuity: true
            )
            self.showTransientBanner("音频播放失败：\(reason)")
            self.sendClockSnapshotToStage(discontinuity: false, explicitAdvancing: false)
        }

        audio.onTimeUpdate = { [weak self] pos, dur, playing in
            guard let self else { return }
            self.currentTimeSec = pos
            if dur > 0 { self.durationSec = dur }
            self.reconcileProgressAnchor(
                reportedPos: pos,
                durationSec: dur > 0 ? dur : self.durationSec,
                isAdvancing: self.audio.isClockAdvancing,
                discontinuity: false
            )
            let playingChanged = (self.isPlaying != playing)
            self.isPlaying = playing
            if playingChanged {
                self.refreshSystemPollingProfile()
            }

            let now = CACurrentMediaTime()
            // 仅当歌词舞台可见且用户未在拖动进度条时才做周期校准（Metal 进程内同步零开销，0.5s 校准彻底杜绝微漂移）
            let calInterval: Double = (self.stage.backend == .metal) ? 0.50 : 1.20
            if !self.lastStageVisualPaused && !self.isUserScrubbing && self.audio.isClockAdvancing && now - self.lastCalibrationSentAt >= calInterval {
                self.sendClockSnapshotToStage(discontinuity: false)
            }
        }

        audio.onTrackEnded = { [weak self] in
            guard let self else { return }
            if self.repeatMode == .one {
                self.seek(to: 0)
                self.audio.play()
                self.isPlaying = true
                self.sendClockSnapshotToStage(discontinuity: true)
            } else if self.repeatMode == .all && !self.queue.isEmpty {
                self.nextTrack()
            } else if self.queueIndex + 1 < self.queue.count {
                self.nextTrack()
            } else {
                // F07: repeatMode == .off 且到达队尾时自然停止，不回卷到第一首
                self.isPlaying = false
                self.reconcileProgressAnchor(
                    reportedPos: self.durationSec,
                    durationSec: self.durationSec,
                    isAdvancing: false,
                    discontinuity: true
                )
                self.sendClockSnapshotToStage(discontinuity: false)
            }
        }

        audio.onRemoteCommand = { [weak self] cmd, value in
            guard let self else { return }
            switch cmd {
            case "play": if !self.isPlaying { self.togglePlayPause() }
            case "pause": if self.isPlaying { self.togglePlayPause() }
            case "toggle": self.togglePlayPause()
            case "next": self.nextTrack()
            case "prev": self.previousTrack()
            case "seek": if let sec = value { self.seek(to: sec) }
            default: break
            }
        }

        audio.onSystemAppleMusicSnapshot = { [weak self] snap in
            guard let self, self.appleMusicSyncEnabled, !self.isSwitchingTrack, snap.hasSession else { return }
            let sysId = "apple_music:\(snap.persistentID)"
            let systemTrackChangedExternally = (sysId != self.lastObservedSystemTrackId)
            self.lastObservedSystemTrackId = sysId

            // 判断当前是否已经在播同一首歌（兼容站内点播 itunes:<storeId> 平滑过渡到系统 apple_music:<pid> 进度接管，不重置歌词与封面）
            let isSameSong: Bool = {
                guard let cur = self.currentTrack else { return false }
                if cur.id == sysId { return true }
                if self.audio.mode == .systemAppleMusic {
                    let tMatch = NativeLyricsMatcher.normalize(cur.title) == NativeLyricsMatcher.normalize(snap.title)
                        || NativeLyricsMatcher.textSimilarity(cur.title, snap.title) >= 0.78
                    let aMatch = cur.artist.isEmpty || snap.artist.isEmpty
                        || NativeLyricsMatcher.normalize(cur.artist) == NativeLyricsMatcher.normalize(snap.artist)
                        || NativeLyricsMatcher.textSimilarity(cur.artist, snap.artist) >= 0.45
                    return tMatch && aMatch
                }
                return false
            }()

            // 若当前正在 Glow Music 内播放网易云/QQ 音频流，且系统 Apple Music 仅处于静态暂停，绝不抢回焦点
            if !isSameSong && self.audio.mode == .avPlayer && !snap.isPlaying && !systemTrackChangedExternally {
                return
            }

            if !isSameSong {
                self.isPlayingAppQueue = false
                self.audio.adoptSystemAppleMusicControl(snapshot: snap)
                // 系统快照已自带原生封面时直接同步上屏，仅无图切歌时清旧图，避免切曲瞬间闪灰占位
                self.currentArtworkImage = snap.artwork
                self.currentCoverDataUrl = nil
                if snap.artwork == nil {
                    self.albumPalette = .defaultDarkVelvet
                }
                self.currentLyricContent = ""
                self.currentTranslationLrc = nil

                let track = TrackItem(
                    id: sysId,
                    rawId: snap.persistentID,
                    backend: "apple_music",
                    title: snap.title,
                    artist: snap.artist,
                    album: snap.album,
                    durationSec: snap.durationSec,
                    artworkUrl: ""
                )
                self.isCurrentTrackPendingLoad = false
                self.currentTrack = track
                self.durationSec = max(1, snap.durationSec)
                self.currentTimeSec = snap.positionSec
                self.isPlaying = snap.isPlaying
                self.reconcileProgressAnchor(
                    reportedPos: snap.positionSec,
                    durationSec: self.durationSec,
                    isAdvancing: snap.isPlaying,
                    discontinuity: true
                )
                self.qualityBadge = "Apple Music 无损"
                self.library.recordRecent(track)
                self.pushTrackToStage(track: track, format: .ttml, content: "", translation: nil, coverDataUrl: nil)

                if let art = snap.artwork {
                    let needsDataUrl = (self.stage.backend != .metal)
                    Task {
                        let registered = await ArtworkCacheActor.shared.registerNativeImage(
                            art,
                            key: sysId,
                            includeDataUrl: needsDataUrl
                        )
                        guard self.currentTrack?.id == sysId else { return }
                        if let localSchemeUrl = registered.fileUrl {
                            self.currentTrack?.artworkUrl = localSchemeUrl
                            self.library.updateArtwork(for: track, artworkUrl: localSchemeUrl)
                        }
                        if self.currentArtworkImage !== art {
                            self.currentArtworkImage = art
                        }
                        withAnimation(.easeInOut(duration: 0.5)) {
                            self.albumPalette = registered.palette
                        }
                        self.currentCoverDataUrl = registered.dataUrl
                        if self.stage.backend != .metal {
                            self.pushTrackToStage(track: self.currentTrack ?? track, format: self.currentLyricFormat, content: self.currentLyricContent, translation: self.currentTranslationLrc, coverDataUrl: registered.dataUrl)
                        }
                    }
                } else {
                    // 非资料库流媒体首帧系统未返回封面时，并发用 iTunes 补高清专辑封面 URL
                    let sf = self.bridgeSettings.storefront
                    let base = self.bridgeBaseURL
                    let needsDataUrl = (self.stage.backend != .metal)
                    Task {
                        if let remoteArt = await NativeMusicHub.shared.lookupItunesArtworkUrl(
                            title: snap.title,
                            artist: snap.artist,
                            storefront: sf
                        ) {
                            self.library.updateArtwork(for: track, artworkUrl: remoteArt)
                            guard self.currentTrack?.id == sysId, self.currentArtworkImage == nil else { return }
                            self.currentTrack?.artworkUrl = remoteArt
                            let loaded = await ArtworkCacheActor.shared.loadArtwork(
                                urlString: remoteArt,
                                bridgeBaseURL: base,
                                includeDataUrl: needsDataUrl
                            )
                            guard self.currentTrack?.id == sysId, self.currentArtworkImage == nil, let img = loaded.image else { return }
                            self.currentArtworkImage = img
                            withAnimation(.easeInOut(duration: 0.5)) {
                                self.albumPalette = loaded.palette
                            }
                            self.currentCoverDataUrl = loaded.dataUrl
                            if self.stage.backend != .metal {
                                self.pushTrackToStage(track: self.currentTrack ?? track, format: self.currentLyricFormat, content: self.currentLyricContent, translation: self.currentTranslationLrc, coverDataUrl: loaded.dataUrl)
                            }
                        }
                    }
                }
                self.lastSystemSnapshotAt = CACurrentMediaTime()
                self.fetchLyricsForTrack(track, force: false)
                self.sendClockSnapshotToStage(discontinuity: true)
            } else {
                // 冷启动恢复最近一次播放的 Apple Music 曲目时 audio.mode 仍为默认 demoClock；
                // 若此时系统 Apple Music 正在播同一首歌，必须立刻接管系统控制权与同步时钟
                var adoptedSameSong = false
                if self.audio.mode != .systemAppleMusic {
                    if self.audio.mode == .avPlayer && self.isPlaying {
                        return
                    }
                    guard snap.isPlaying else { return }
                    self.audio.adoptSystemAppleMusicControl(snapshot: snap)
                    self.isCurrentTrackPendingLoad = false
                    self.qualityBadge = "Apple Music 无损"
                    adoptedSameSong = true
                }
                if let art = snap.artwork, let current = self.currentTrack {
                    let currentKey = current.canonicalKey
                    let needsDataUrl = (self.stage.backend != .metal)
                    Task {
                        let registered = await ArtworkCacheActor.shared.registerNativeImage(
                            art,
                            key: sysId,
                            includeDataUrl: needsDataUrl
                        )
                        guard self.currentTrack?.canonicalKey == currentKey else { return }
                        if let localSchemeUrl = registered.fileUrl {
                            // 若当前曲目尚未保存有效远程/本地封面，写入永久 local-art:// 路径供收藏与最近播放持久使用
                            let curArt = self.currentTrack?.artworkUrl ?? ""
                            if curArt.isEmpty || curArt.hasPrefix("file://") {
                                self.currentTrack?.artworkUrl = localSchemeUrl
                                self.library.updateArtwork(for: current, artworkUrl: localSchemeUrl)
                            }
                        }
                        if self.currentArtworkImage == nil {
                            withAnimation(.easeInOut(duration: 0.5)) {
                                self.currentArtworkImage = art
                                self.albumPalette = registered.palette
                            }
                            self.currentCoverDataUrl = registered.dataUrl
                            if self.stage.backend != .metal {
                                self.pushTrackToStage(track: self.currentTrack ?? current, format: self.currentLyricFormat, content: self.currentLyricContent, translation: self.currentTranslationLrc, coverDataUrl: registered.dataUrl)
                            }
                        }
                    }
                }
                let now = CACurrentMediaTime()
                let inSeekGrace = now < self.suppressSystemClockUntil
                let stateFlipped = self.isPlaying != snap.isPlaying
                let expectedPos: Double = {
                    guard self.isPlaying, self.lastSystemSnapshotAt > 0 else { return self.currentTimeSec }
                    let elapsed = max(0, now - self.lastSystemSnapshotAt)
                    return min(max(1, snap.durationSec), self.currentTimeSec + elapsed)
                }()
                // 按真实时钟漂移判断是否外部拖动进度，避免省电校时把正常前进误判为 jumped，导致滑词被强行拉回
                let drift = abs(snap.positionSec - expectedPos)
                let jumpThreshold = self.isBrowsingLyrics ? 2.5 : 1.35
                let jumped = !stateFlipped && !inSeekGrace && drift > jumpThreshold
                self.lastSystemSnapshotAt = now
                self.durationSec = max(1, snap.durationSec)
                self.isPlaying = snap.isPlaying
                if !inSeekGrace {
                    self.currentTimeSec = snap.positionSec
                    self.reconcileProgressAnchor(
                        reportedPos: snap.positionSec,
                        durationSec: self.durationSec,
                        isAdvancing: snap.isPlaying,
                        discontinuity: adoptedSameSong || jumped || stateFlipped
                    )
                } else if stateFlipped || adoptedSameSong {
                    let live = self.audio.livePlaybackTimeSec()
                    self.reconcileProgressAnchor(
                        reportedPos: live,
                        durationSec: self.durationSec,
                        isAdvancing: snap.isPlaying,
                        discontinuity: true
                    )
                }
                if stateFlipped || adoptedSameSong {
                    self.refreshSystemPollingProfile()
                }
                if !self.isUserScrubbing && (adoptedSameSong || stateFlipped || (!inSeekGrace && (jumped || (!self.lastStageVisualPaused && snap.isPlaying && now - self.lastCalibrationSentAt >= 0.65)))) {
                    self.sendClockSnapshotToStage(discontinuity: adoptedSameSong || jumped)
                }
            }
        }
    }

    private func wireStageCallbacks() {
        stage.onReady = { [weak self] in
            guard let self else { return }
            self.stageReady = true
            self.stageErrorCode = nil
            self.stage.setLyricsLayerVisible(self.showLyrics)
            if let img = self.currentArtworkImage {
                self.stage.updateArtwork(img, immediate: true)
            }
            let active = self.shouldStageVisualBeActive
            self.stage.updateOptions([
                "showTranslation": self.showTranslation,
                "lyricOffsetSec": self.lyricOffsetSec,
                "config": self.engineConfig.toBridgeDictionary(),
                "pausedVisual": !active,
                "manualGlowBackup": self.serializedManualGlowDictionary(),
            ])
            self.lastStageVisualPaused = !active
        }

        stage.onSeek = { [weak self] pos, trackKey in
            guard let self, let track = self.currentTrack, track.id == trackKey else { return }
            // 立即停掉残留滑词惯性并静默 320ms 尾随 wheel，防止把刚退出的浏览态重新锁死
            self.stage.notifyManualSeekStarted()
            // 还原原版 Apple Music 交互：点任意一句歌词不仅跳转进度，暂停时还会自动开始播放
            self.seek(to: pos, autoPlayIfPaused: true)
        }

        stage.onPalette = { [weak self] highlightHex, hexColors in
            guard let self else { return }
            // 已有高清专辑图时保留 Swift 端提取的通透封面色，避免被舞台较暗的 0.06..0.40 调色板回写压暗封面页背景
            guard self.currentArtworkImage == nil else { return }
            withAnimation(.easeInOut(duration: 0.6)) {
                self.albumPalette = AlbumPalette.fromHexes(highlightHex: highlightHex, colors: hexColors)
            }
        }

        stage.onBrowsingChanged = { [weak self] browsing in
            guard let self else { return }
            self.isBrowsingLyrics = browsing
        }

        stage.onUserScrollStateChanged = { [weak self] _ in
            // Codex physics.ts 已原生实现 direct 1:1 触屏紧贴与临界阻尼，不再临时覆写用户弹簧参数
            _ = self
        }

        stage.onError = { [weak self] code in
            self?.stageErrorCode = code
        }
    }

    private func pushTrackToStage(
        track: TrackItem,
        format: LyricFormat,
        content: String,
        translation: String?,
        coverDataUrl: String?
    ) {
        refreshDetectedChineseScript(
            track: track,
            format: format,
            content: content,
            translation: translation
        )
        let scriptMode = chineseScriptMode(for: track)
        stage.loadTrack(
            id: track.id,
            title: displayTitle(for: track),
            artist: displayArtist(for: track),
            album: NativeLyricsCrypto.convertChineseScript(track.album, mode: scriptMode, protectJapanese: true),
            durationSec: max(1, track.durationSec),
            coverDataUrl: coverDataUrl,
            lyricFormat: format,
            lyricContent: content,
            translationLrc: translation,
            manualGlowTrackKey: track.manualGlowTrackKey,
            chineseScriptMode: scriptMode
        )
    }

    func sendClockSnapshotToStage(
        discontinuity: Bool,
        explicitPos: Double? = nil,
        explicitAdvancing: Bool? = nil,
        wakeInteractiveFrameRate: Bool = false
    ) {
        guard let track = currentTrack else { return }
        let livePos = explicitPos ?? audio.livePlaybackTimeSec()
        let advancing = explicitAdvancing ?? audio.isClockAdvancing
        let dur = max(1, audio.durationSec > 0 ? audio.durationSec : durationSec)
        timelineSeq += 1
        lastCalibrationSentAt = CACurrentMediaTime()
        stage.syncClock(
            trackKey: track.id,
            positionSec: livePos,
            durationSec: dur,
            isPlaying: advancing,
            timelineSeq: timelineSeq,
            positionCalibrated: true,
            discontinuity: discontinuity,
            wakeInteractiveFrameRate: wakeInteractiveFrameRate
        )
    }

    private func syncNowPlayingMetadata() {
        guard let track = currentTrack else { return }
        let scriptMode = chineseScriptMode(for: track)
        audio.updateNowPlayingInfo(
            title: displayTitle(for: track),
            artist: displayArtist(for: track),
            album: NativeLyricsCrypto.convertChineseScript(track.album, mode: scriptMode, protectJapanese: true),
            duration: durationSec,
            elapsed: currentTimeSec,
            playing: isPlaying,
            artwork: currentArtworkImage
        )
    }

    func showTransientBanner(_ text: String) {
        statusBanner = text
        Task {
            try? await Task.sleep(for: .seconds(3.2))
            if self.statusBanner == text {
                withAnimation { self.statusBanner = nil }
            }
        }
    }

    private func serializedManualGlowDictionary() -> [String: [[String: String]]] {
        var out: [String: [[String: String]]] = [:]
        for (k, marks) in manualGlowBackup {
            var deduped: [ManualGlowMark] = []
            for raw in marks {
                guard let normalized = Self.normalizeManualGlowMark(raw) else { continue }
                if !deduped.contains(normalized) {
                    deduped.append(normalized)
                }
            }
            out[k] = deduped.map { ["lineKey": $0.lineKey, "phrase": $0.phrase] }
        }
        return out
    }

    private func pushManualGlowBackupToStage() {
        stage.updateManualGlowMarks(manualGlowBackup)
        stage.updateOptions(["manualGlowBackup": serializedManualGlowDictionary()])
    }

    private func loadPersistedPreferences() {
        if let data = defaults.data(forKey: configKey),
           let decoded = try? JSONDecoder().decode(EngineConfig.self, from: data) {
            engineConfig = decoded
            // v2.0 一次性自动迁移：若本地保留的是 v1 旧版偏暗背景默认值，自动升级为原版 Apple Music 通透流光默认参数
            let bgV2Key = "glowmusic.bgPresetMigratedV2.v1"
            if !defaults.bool(forKey: bgV2Key) {
                defaults.set(true, forKey: bgV2Key)
                let isLegacyDarkDefault = abs(engineConfig.scrimStrength - 0.54) < 0.04
                    && abs(engineConfig.bgSaturation - 0.72) < 0.05
                    && abs(engineConfig.bgDepthContrast - 1.06) < 0.05
                if isLegacyDarkDefault {
                    engineConfig.scrimStrength = EngineConfig.default.scrimStrength
                    engineConfig.bgSaturation = EngineConfig.default.bgSaturation
                    engineConfig.bgDepthContrast = EngineConfig.default.bgDepthContrast
                    persistEngineConfig()
                }
            }
            // v3.0 一次性自动迁移：对齐 Apple iOS 26.1 整词弹簧与 5pt 轮廓外光参数刻度，保留背景/滚屏/中英文阈值配置
            let appleEffectV3Key = "glowmusic.appleEffectEngineMigratedV3.v1"
            if !defaults.bool(forKey: appleEffectV3Key) {
                defaults.set(true, forKey: appleEffectV3Key)
                let d = EngineConfig.default
                engineConfig.longNoteScale = d.longNoteScale
                engineConfig.longNoteRiseSec = d.longNoteRiseSec
                engineConfig.longNoteRecoverySec = d.longNoteRecoverySec
                engineConfig.longNoteExpansionStrength = d.longNoteExpansionStrength
                engineConfig.longNoteLiftStrength = d.longNoteLiftStrength
                engineConfig.longNoteShiftStrength = d.longNoteShiftStrength
                engineConfig.lensSigma = d.lensSigma
                engineConfig.unitReleaseSec = d.unitReleaseSec
                engineConfig.bloomIntensity = d.bloomIntensity
                engineConfig.bloomRadius = d.bloomRadius
                engineConfig.bloomTintMix = d.bloomTintMix
                persistEngineConfig()
            }
            // v3.1 一次性升级：若仍为 v3.0 初始默认 0.40，自动升级到方案 A 通透高光默认值 0.65（保留手动调过的自定义值）
            let glowPlanAKey = "glowmusic.appleGlowPlanAMigratedV31.v1"
            if !defaults.bool(forKey: glowPlanAKey) {
                defaults.set(true, forKey: glowPlanAKey)
                if abs(engineConfig.bloomIntensity - 0.40) < 0.005 {
                    engineConfig.bloomIntensity = EngineConfig.default.bloomIntensity
                    persistEngineConfig()
                }
            }
            // v3.1 默认抬起幅度升级：若仍保留旧默认 1.05，自动升级为 1.70（保留用户自定义调参）
            let liftDefaultV31Key = "glowmusic.liftStrengthDefault170.v1"
            if !defaults.bool(forKey: liftDefaultV31Key) {
                defaults.set(true, forKey: liftDefaultV31Key)
                if abs(engineConfig.longNoteLiftStrength - 1.05) < 0.005 {
                    engineConfig.longNoteLiftStrength = EngineConfig.default.longNoteLiftStrength
                    persistEngineConfig()
                }
            }
            // v3.2 一次性升级：若仍为旧版过亮过艳默认值 (0.04 / 1.22 / 0.84)，自动校准至原版暗丝绒深邃默认参数 (0.22 / 1.00 / 1.04)
            let bgV32Key = "glowmusic.bgAppleVelvetMigratedV32.v1"
            if !defaults.bool(forKey: bgV32Key) {
                defaults.set(true, forKey: bgV32Key)
                let isLegacyBrightDefault = abs(engineConfig.scrimStrength - 0.04) < 0.03
                    && abs(engineConfig.bgSaturation - 1.22) < 0.05
                    && abs(engineConfig.bgDepthContrast - 0.84) < 0.05
                if isLegacyBrightDefault {
                    engineConfig.scrimStrength = EngineConfig.default.scrimStrength
                    engineConfig.bgSaturation = EngineConfig.default.bgSaturation
                    engineConfig.bgDepthContrast = EngineConfig.default.bgDepthContrast
                    persistEngineConfig()
                }
            }
            // v3.2 一次性升级：对齐 Apple Music Specs.lineDelay = 50ms（若用户未手动改动旧默认 22ms，自动升级至 50ms）
            let lineDelayV32Key = "glowmusic.appleLineDelay50MigratedV32.v1"
            if !defaults.bool(forKey: lineDelayV32Key) {
                defaults.set(true, forKey: lineDelayV32Key)
                if abs(engineConfig.lineCascadeDelayMs - 22.0) < 0.5 {
                    engineConfig.lineCascadeDelayMs = EngineConfig.default.lineCascadeDelayMs
                    persistEngineConfig()
                }
            }
        }
        lyricOffsetSec = defaults.double(forKey: offsetKey)
        if defaults.object(forKey: translationKey) != nil {
            showTranslation = defaults.bool(forKey: translationKey)
        }
        if let savedHistory = defaults.stringArray(forKey: searchHistoryKey) {
            searchHistory = savedHistory
        }
        if let rawMode = defaults.string(forKey: lyricEngineModeKey),
           let mode = LyricEngineMode(rawValue: rawMode) {
            lyricEngineMode = mode
        }
        if let rawBackend = defaults.string(forKey: stageRendererBackendKey),
           let backend = StageRendererBackend(rawValue: rawBackend) {
            stageRendererBackend = backend
        }
        stage.setBackend(stageRendererBackend)
        if let rawProfile = defaults.string(forKey: stageRenderProfileKey),
           let profile = StageRenderProfile(rawValue: rawProfile) {
            stageRenderProfile = profile
        }
        stage.applyRenderProfile(stageRenderProfile)
        stage.updateEngineConfig(engineConfig)
        if defaults.object(forKey: keepScreenAwakeKey) != nil {
            keepScreenAwakeOnLyrics = defaults.bool(forKey: keepScreenAwakeKey)
        }
        if let rawSf = defaults.string(forKey: localStorefrontKey),
           let sf = StorefrontCode(rawValue: rawSf) {
            bridgeSettings.storefront = sf
        }
        if let rawPref = defaults.string(forKey: localLyricSourceKey),
           let pref = LyricSourcePref(rawValue: rawPref) {
            bridgeSettings.lyricSourcePref = pref
        }
        // 升级到单曲独立词源后，执行一次历史全局词源归位，避免旧版单曲点过 QQ/网易云 导致所有新歌仍被锁死在单一词源
        if !defaults.bool(forKey: perTrackLyricSourceMigratedKey) {
            defaults.set(true, forKey: perTrackLyricSourceMigratedKey)
            if bridgeSettings.lyricSourcePref != .auto {
                bridgeSettings.lyricSourcePref = .auto
                defaults.set(LyricSourcePref.auto.rawValue, forKey: localLyricSourceKey)
            }
        }
        if let trackPrefData = defaults.data(forKey: trackLyricSourceKey),
           let decoded = try? JSONDecoder().decode([String: LyricSourcePref].self, from: trackPrefData) {
            trackLyricSourcePrefs = decoded
        }
        if defaults.object(forKey: localAutoBackfillKey) != nil {
            bridgeSettings.autoBackfillTranslation = defaults.bool(forKey: localAutoBackfillKey)
        }
        if let rawNeQ = defaults.string(forKey: localNeQualityKey),
           let neQ = NetEaseQuality(rawValue: rawNeQ) {
            bridgeSettings.neteaseQuality = neQ
        }
        if let rawQqQ = defaults.string(forKey: localQqQualityKey),
           let qqQ = QQQuality(rawValue: rawQqQ) {
            bridgeSettings.qqQuality = qqQ
        }
        if let rawKgQ = defaults.string(forKey: localKugouQualityKey),
           let kgQ = KugouQuality(rawValue: rawKgQ) {
            kugouQuality = kgQ
        }
        if let mgData = defaults.data(forKey: manualGlowKey),
           let decoded = try? JSONDecoder().decode([String: [ManualGlowMark]].self, from: mgData) {
            // 自动迁移并规范化旧版未去汉字间空格的 text: 键
            var migrated: [String: [ManualGlowMark]] = [:]
            var didChange = false
            for (k, marks) in decoded {
                var list: [ManualGlowMark] = []
                for raw in marks {
                    guard let norm = Self.normalizeManualGlowMark(raw) else {
                        didChange = true
                        continue
                    }
                    if norm != raw { didChange = true }
                    if !list.contains(norm) {
                        list.append(norm)
                    } else {
                        didChange = true
                    }
                }
                if !list.isEmpty { migrated[k] = list }
            }
            manualGlowBackup = migrated
            stage.updateManualGlowMarks(manualGlowBackup)
            if didChange { persistManualGlowBackup() }
        }
        if let scriptData = defaults.data(forKey: trackChineseScriptKey),
           let decoded = try? JSONDecoder().decode([String: ChineseScriptMode].self, from: scriptData) {
            trackChineseScriptModes = decoded.filter { $0.value != .original }
        }
    }

    private func persistTrackChineseScriptModes() {
        if let data = try? JSONEncoder().encode(trackChineseScriptModes) {
            defaults.set(data, forKey: trackChineseScriptKey)
        }
    }

    private func persistTrackLyricSourcePrefs() {
        if let data = try? JSONEncoder().encode(trackLyricSourcePrefs) {
            defaults.set(data, forKey: trackLyricSourceKey)
        }
    }

    private func persistEngineConfig() {
        if let data = try? JSONEncoder().encode(engineConfig) {
            defaults.set(data, forKey: configKey)
        }
    }

    private func persistManualGlowBackup() {
        if let data = try? JSONEncoder().encode(manualGlowBackup) {
            defaults.set(data, forKey: manualGlowKey)
        }
    }
}
