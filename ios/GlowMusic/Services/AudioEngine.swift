import AVFoundation
import CryptoKit
import Foundation
import MediaPlayer
import UIKit

enum PlaybackSourceMode: String {
    case demoClock
    case avPlayer
    case systemAppleMusic
}

/// 明确分离播放意图、实际推进与错误态，避免音频加载失败与用户正常暂停混淆 (F21)
enum AudioPlaybackStatus: Equatable {
    case idle
    case loading
    case playing
    case paused
    case stalled
    case failed(String)
}

struct SystemMusicSnapshot {
    var hasSession: Bool
    var isPlaying: Bool
    var persistentID: String
    var title: String
    var artist: String
    var album: String
    var positionSec: Double
    var durationSec: Double
    var artwork: UIImage?
    var bpm: Double = 0
}

/// 播控进度条单调平滑锚点：
/// - 播放中由硬件单调时钟 `CACurrentMediaTime()` 连续推算位置，彻底消除 AVPlayer 0.25s 与系统联动 0.75s 轮询造成的进度条卡顿；
/// - 周期校准带 140ms 防抖死区与单调不回退护栏，吸收跨进程 XPC/定时回调抖动，确保每秒严格稳定为 1.000s，不忽快忽慢；
/// - 切歌、拖动、暂停/缓冲、外部大跳变立即硬对齐。
struct PlaybackProgressAnchor: Equatable, Sendable {
    var positionSec: Double
    var hostTimeSec: Double
    var durationSec: Double
    var isAdvancing: Bool
    var generation: UInt64

    static let zero = PlaybackProgressAnchor(
        positionSec: 0,
        hostTimeSec: 0,
        durationSec: 1,
        isAdvancing: false,
        generation: 0
    )

    /// 按单调时钟推算当前平滑播放秒数
    func interpolatedTime(at hostNow: Double) -> Double {
        let dur = max(1.0, durationSec.isFinite ? durationSec : 1.0)
        let base = max(0.0, min(dur, positionSec.isFinite ? positionSec : 0.0))
        guard isAdvancing else { return base }
        let elapsed = max(0.0, hostNow - hostTimeSec)
        return max(0.0, min(dur, base + elapsed))
    }

    /// 以同一整数总时长同步切分「已播 / 剩余」秒数，确保左右时间同帧翻转且始终满足 elapsed + remaining == total
    static func displayTimeComponents(positionSec: Double, durationSec: Double) -> (elapsedSec: Int, remainingSec: Int) {
        let safeDur = max(0.0, durationSec.isFinite ? durationSec : 0.0)
        let totalWhole = Int(safeDur.rounded(.down))
        let clampedPos = max(0.0, min(safeDur, positionSec.isFinite ? positionSec : 0.0))
        let elapsedWhole = min(totalWhole, max(0, Int((clampedPos + 0.001).rounded(.down))))
        let remainingWhole = max(0, totalWhole - elapsedWhole)
        return (elapsedWhole, remainingWhole)
    }

    /// 吸收高频/低频轮询抖动的平滑校准：小抖动忽略、中漂移轻柔收敛且不回翻整秒、真跳变或状态翻转立刻硬对齐
    func reconciled(
        reportedPos: Double,
        durationSec newDuration: Double,
        isAdvancing newAdvancing: Bool,
        hostNow: Double,
        discontinuity: Bool
    ) -> PlaybackProgressAnchor {
        let safeDur = max(1.0, (newDuration.isFinite && newDuration > 0) ? newDuration : self.durationSec)
        let clampedPos = max(0.0, min(safeDur, reportedPos.isFinite ? reportedPos : 0.0))

        if discontinuity || generation == 0 || newAdvancing != isAdvancing {
            return PlaybackProgressAnchor(
                positionSec: clampedPos,
                hostTimeSec: hostNow,
                durationSec: safeDur,
                isAdvancing: newAdvancing,
                generation: generation &+ 1
            )
        }

        if !newAdvancing {
            if abs(clampedPos - positionSec) > 0.005 || abs(safeDur - durationSec) > 0.05 {
                return PlaybackProgressAnchor(
                    positionSec: clampedPos,
                    hostTimeSec: hostNow,
                    durationSec: safeDur,
                    isAdvancing: false,
                    generation: generation
                )
            }
            return self
        }

        let predicted = interpolatedTime(at: hostNow)
        let drift = clampedPos - predicted

        // 140ms 以内属于周期观察器/XPC 常规调度抖动：保持原单调锚点纹丝不动，保证严格 1.000s/秒
        if abs(drift) <= 0.14 {
            if abs(safeDur - durationSec) > 0.25 {
                var updated = self
                updated.durationSec = safeDur
                return updated
            }
            return self
        }

        // 超过 650ms 视为真实外部跳转或长缓冲恢复：立即硬对齐
        if abs(drift) > 0.65 {
            return PlaybackProgressAnchor(
                positionSec: clampedPos,
                hostTimeSec: hostNow,
                durationSec: safeDur,
                isAdvancing: true,
                generation: generation &+ 1
            )
        }

        // 140ms..650ms 轻微真实漂移：柔和收敛 35%，且连续播放下绝不跨整秒向后回跳
        var blended = predicted + drift * 0.35
        if drift < 0 {
            let currentWholeFloor = floor(predicted + 0.001)
            blended = max(currentWholeFloor, blended)
        }
        blended = max(0.0, min(safeDur, blended))
        return PlaybackProgressAnchor(
            positionSec: blended,
            hostTimeSec: hostNow,
            durationSec: safeDur,
            isAdvancing: true,
            generation: generation
        )
    }
}

/// 统一原生音频层：
/// 1) AVPlayer：播网易云/QQ/酷狗无损流媒体与本地导入音频，远程 HTTP 流启用边下边播（关闭全量预扫 + 轻量前瞻缓冲），
///    并精确观测 timeControlStatus（仅在 .playing 时驱动歌词时钟推进，杜绝缓冲抢跑与跳转错位）
/// 2) DemoClock：离线 TTML 验收演示高精度时钟
/// 3) MPMusicPlayerController.systemMusicPlayer：真机直连系统 Apple Music 无损联动与双向播控
@MainActor
final class AudioEngine {
    /// UI 周期性进度回调（pos, dur, userIsPlayingIntent）
    var onTimeUpdate: ((Double, Double, Bool) -> Void)?
    /// 歌词权威时钟边沿回调（livePos, dur, isClockAdvancing, discontinuity）
    var onClockStateChanged: ((Double, Double, Bool, Bool) -> Void)?
    var onTrackEnded: (() -> Void)?
    /// 上游音频加载/播放失败回调（不触发 onTrackEnded，避免静默误切歌）(F21)
    var onPlaybackFailed: ((String) -> Void)?
    var onRemoteCommand: ((String, Double?) -> Void)?
    var onSystemAppleMusicSnapshot: ((SystemMusicSnapshot) -> Void)?

    private(set) var mode: PlaybackSourceMode = .demoClock
    /// 用户播放意图（用于播控按钮展示，短暂缓冲时不闪烁）
    private(set) var isPlaying: Bool = false
    /// 真实出声时钟是否在推进（AVPlayer 下严格等于 timeControlStatus == .playing）
    private(set) var isClockAdvancing: Bool = false
    /// 细粒度播放状态机（区分 loading / playing / paused / stalled / failed）(F21)
    private(set) var playbackStatus: AudioPlaybackStatus = .idle
    private(set) var currentTimeSec: Double = 0
    private(set) var durationSec: Double = 0
    private(set) var volume: Float = 1.0

    private var player: AVPlayer?
    private var currentAVItem: AVPlayerItem?
    private var timeObserverToken: Any?
    private var timeControlStatusObserver: NSKeyValueObservation?
    private var itemStatusObserver: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var failedToEndObserver: NSObjectProtocol?
    private var stallObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var seekGeneration: Int = 0
    private var isSeekingAVPlayer: Bool = false

    // 远程变码率流（FLAC / VBR MP3 / OGG）单流稀疏缓存、按需帧切片跳转与本地预热上下文
    private var activeRemoteStreamURL: URL?
    private var activeStreamHeaders: [String: String] = [:]
    private var activeStreamMIMEType: String?
    private var activeStreamCacheKey: String?
    private var activeStreamFileExt: String = "audio"
    private var activeLocalPreciseURL: URL?
    private var activeDownloadDelayTask: Task<Void, Never>?
    private var activeStreamDownloadTask: Task<URL?, Never>?
    private var activeUpgradeSeekTask: Task<Void, Never>?
    private var activeFastSeekTask: Task<Void, Never>?
    private var preloadedLocalWarmTask: Task<Void, Never>?
    private var activeRangeSession: SparseRangeAudioSession?
    private var activeResourceLoader: VirtualRangeResourceLoader?
    private var activeStreamTimeOffsetSec: Double = 0
    private var isUsingFastSlicedStream: Bool = false
    private var isUsingImpreciseRemoteStream: Bool = false
    private var didFallbackToDirectRemoteStream: Bool = false
    private var activeFallbackDurationSec: Double = 0
    private var hasRetriedRemoteAfterLocalFailure: Bool = false
    private var pendingInitialSeek: (targetSec: Double, seekGen: Int, completion: (Double) -> Void)?
    private var pendingFastSeek: (targetSec: Double, seekGen: Int, completion: (Double) -> Void)?
    private var pendingSliceReadySeek: (targetSec: Double, sliceStartSec: Double, seekGen: Int, completion: (Double) -> Void)?
    private var pendingUpgradeSeek: (targetSec: Double, seekGen: Int, completion: (Double) -> Void)?
    private var preloadedLocalPrecise: (url: URL, asset: AVURLAsset, audioTrack: AVAssetTrack?, durationSec: Double)?
    private let streamCache: AudioStreamCache

    // 演示时钟状态
    private var demoTimer: Timer?
    private var demoAnchorTime: CFTimeInterval = 0
    private var demoAnchorPos: Double = 0

    // 系统 Apple Music 联动状态（真机）
    private var appleMusicPollTimer: Timer?
    private var appleMusicPollInterval: TimeInterval = 0
    private var systemNowPlayingObserver: NSObjectProtocol?
    private var systemPlaybackStateObserver: NSObjectProtocol?
    private var isObservingSystemNotifications: Bool = false
    private var isAppForeground: Bool = true
    private var preferHighFreqPolling: Bool = false
    private(set) var appleMusicAuthorized: Bool = false
    private(set) var appleMusicSyncEnabled: Bool = false
    private var lastSystemTrackIdentity: String = ""
    private var lastSystemArtworkLoaded: Bool = false
    private var lastSystemArtworkRetryCount: Int = 0
    private var systemSeekGuardUntil: CFTimeInterval = 0
    private var systemSeekGuardStart: CFTimeInterval = 0
    private var systemSeekTargetSec: Double = 0
    private var systemPlayGuardUntil: CFTimeInterval = 0
    private var systemPlayGuardTitle: String = ""
    private let systemMusicXPCQueue = DispatchQueue(label: "com.glowmusic.systemMusicXPC", qos: .userInteractive)
    /// 曲目播放会话代数：每次切歌 / 停播 / 切音源递增，阻断旧异步 playAppleMusicTrack 越界覆盖新会话 (F06)
    private var playbackSessionId: UInt64 = 0

    // System I/O seam for replaying authorization and prepare/compensation
    // on the simulator without querying a media library or using an account.
    struct SystemMusicTransport {
        struct Session {
            let prepare: () async throws -> Void
            let play: () -> Void
            let playbackState: () -> MPMusicPlaybackState
            let currentTitle: () -> String?
            let currentDuration: () -> Double?
        }
        let authorize: () async -> Bool
        let enqueue: (String?, String?, String, String) -> Session?
        let compensationDelay: () async -> Void
    }

    private let systemMusicTransport: SystemMusicTransport?

    init(
        systemMusicTransport: SystemMusicTransport? = nil,
        streamCache: AudioStreamCache = .shared
    ) {
        self.systemMusicTransport = systemMusicTransport
        self.streamCache = streamCache
        configureAudioSession()
        configureRemoteCommands()
        observeInterruptions()
    }

    deinit {
        activeDownloadDelayTask?.cancel()
        activeUpgradeSeekTask?.cancel()
        activeFastSeekTask?.cancel()
        preloadedLocalWarmTask?.cancel()
        activeStreamDownloadTask?.cancel()
        activeResourceLoader?.invalidate()
        if let rangeSession = activeRangeSession {
            Task { await rangeSession.invalidate() }
        }
        timeControlStatusObserver?.invalidate()
        itemStatusObserver?.invalidate()
        if let token = timeObserverToken, let p = player {
            p.removeTimeObserver(token)
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        if let stallObserver {
            NotificationCenter.default.removeObserver(stallObserver)
        }
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        if let systemNowPlayingObserver {
            NotificationCenter.default.removeObserver(systemNowPlayingObserver)
        }
        if let systemPlaybackStateObserver {
            NotificationCenter.default.removeObserver(systemPlaybackStateObserver)
        }
        #if !targetEnvironment(simulator)
        if isObservingSystemNotifications {
            MPMusicPlayerController.systemMusicPlayer.endGeneratingPlaybackNotifications()
        }
        #endif
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.allowAirPlay, .allowBluetoothA2DP])
        try? session.setActive(true)
    }

    private func ensureAudioSessionActive() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.allowAirPlay, .allowBluetoothA2DP])
        try? session.setActive(true)
    }

    private func observeInterruptions() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notif in
            guard let self,
                  let info = notif.userInfo,
                  let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeVal) else { return }
            Task { @MainActor in
                if type == .began {
                    if self.mode == .avPlayer || self.mode == .demoClock {
                        self.pause()
                    }
                }
            }
        }
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onRemoteCommand?("play", nil) }
            return .success
        }
        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onRemoteCommand?("pause", nil) }
            return .success
        }
        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onRemoteCommand?("toggle", nil) }
            return .success
        }
        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onRemoteCommand?("next", nil) }
            return .success
        }
        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onRemoteCommand?("prev", nil) }
            return .success
        }
        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor in self?.onRemoteCommand?("seek", posEvent.positionTime) }
            return .success
        }
    }

    func updateNowPlayingInfo(title: String, artist: String, album: String, duration: Double, elapsed: Double, playing: Bool, artwork: UIImage?) {
        guard mode != .systemAppleMusic else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: artist,
            MPMediaItemPropertyAlbumTitle: album,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
        ]
        if let artwork {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artwork.size) { _ in artwork }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// 实时采样当前真实音频播放时间（AVPlayer.currentTime() 底层已对齐硬件音频输出时间；
    /// 逐字歌词的原版 +0.10s 视觉提前量统一在歌词时钟层叠加，保持进度条、锁屏时间与跳转锚点严格忠于真实音频秒数）
    func livePlaybackTimeSec() -> Double {
        switch mode {
        case .avPlayer:
            guard let p = player else { return currentTimeSec }
            let raw = p.currentTime().seconds
            guard raw.isFinite, raw >= 0 else { return currentTimeSec }
            let adjusted = activeStreamTimeOffsetSec + raw
            return durationSec > 0 ? min(durationSec, adjusted) : adjusted
        case .demoClock:
            if isPlaying {
                let elapsed = CACurrentMediaTime() - demoAnchorTime
                return min(durationSec, max(0, demoAnchorPos + elapsed))
            }
            return currentTimeSec
        case .systemAppleMusic:
            #if !targetEnvironment(simulator)
            let now = CACurrentMediaTime()
            let t = MPMusicPlayerController.systemMusicPlayer.currentPlaybackTime
            if now < systemSeekGuardUntil {
                let elapsed = isClockAdvancing ? max(0, now - systemSeekGuardStart) : 0
                let expected = min(durationSec > 0 ? durationSec : Double.greatestFiniteMagnitude, systemSeekTargetSec + elapsed)
                if t.isFinite, t >= 0, abs(t - expected) <= 1.2 {
                    systemSeekGuardUntil = 0
                } else {
                    return expected
                }
            }
            if t.isFinite, t >= 0 {
                // 仅补偿 MPMusicPlayerController XPC 跨进程读取微小延迟（~20ms）
                let xpcComp: Double = isClockAdvancing ? 0.020 : 0.0
                let adjusted = t + xpcComp
                return durationSec > 0 ? min(adjusted, durationSec) : adjusted
            }
            #endif
            return currentTimeSec
        }
    }

    /// 切歌解析流之前立即停掉上一首，防止旧曲目时钟泄漏到新歌歌词舞台；切向非 Apple Music 流时一并关闭联动并暂停系统音乐防叠音
    func stopForTrackSwitch(pauseSystemMusic: Bool = false) {
        playbackSessionId &+= 1
        seekGeneration &+= 1
        isSeekingAVPlayer = false
        AudioBeatAnalyzer.shared.markLiveAudioInactive()
        AudioBeatAnalyzer.shared.setTrackMetadata(bpm: 0)
        stopDemoTimer()
        teardownAVPlayer()
        AudioBeatAnalyzer.shared.markLiveAudioInactive()
        if pauseSystemMusic {
            deactivateAppleMusicSync(pauseSystemMusic: true)
        }
        isPlaying = false
        isClockAdvancing = false
        currentTimeSec = 0
    }

    /// 切到网易云/QQ/本地曲目时自动关闭 Apple Music 联动并暂停系统音乐，杜绝后台轮询抢回焦点或叠音
    func deactivateAppleMusicSync(pauseSystemMusic: Bool) {
        appleMusicSyncEnabled = false
        systemPlayGuardUntil = 0
        systemSeekGuardUntil = 0
        stopSystemAppleMusicPolling()
        #if !targetEnvironment(simulator)
        if pauseSystemMusic {
            let mp = MPMusicPlayerController.systemMusicPlayer
            if mp.playbackState == .playing || mode == .systemAppleMusic {
                mp.pause()
            }
        }
        #endif
        if mode == .systemAppleMusic {
            mode = .avPlayer
        }
    }

    /// 站内切换 Apple Music 曲目发起异步查询期间先挂起轮询，避免旧曲快照在解析窗口覆盖新曲目
    func suspendSystemPollingDuringSwitch() {
        stopSystemAppleMusicPolling()
    }

    // MARK: - Demo Clock Playback (Offline Simulator / TTML Verification)

    func loadDemoTrack(durationSec: Double, autoPlay: Bool = true) {
        playbackSessionId &+= 1
        seekGeneration &+= 1
        isSeekingAVPlayer = false
        AudioBeatAnalyzer.shared.markLiveAudioInactive()
        AudioBeatAnalyzer.shared.setTrackMetadata(bpm: 0)
        teardownAVPlayer()
        mode = .demoClock
        self.durationSec = max(1.0, durationSec)
        self.currentTimeSec = 0
        self.demoAnchorPos = 0
        self.demoAnchorTime = CACurrentMediaTime()
        if autoPlay {
            play()
        } else {
            isPlaying = false
            isClockAdvancing = false
            onTimeUpdate?(0, self.durationSec, false)
            onClockStateChanged?(0, self.durationSec, false, true)
        }
    }

    // MARK: - AVPlayer Streaming / Local File Playback

    /// 远程 HTTP 音频流首播禁用全量预扫（`PreferPreciseDuration = false`），避免 30–50 MB 无损 FLAC/MP3 在首声前扫描整首文件；
    /// 本地磁盘文件及跳转精确升级阶段开启精确帧表解析（`PreferPreciseDuration = true`），保证逐字歌词 ±0.00s 精确对齐
    nonisolated static func streamingAssetOptions(
        for url: URL,
        httpHeaders: [String: String] = [:],
        overrideMIMEType: String? = nil,
        preferPreciseTiming: Bool? = nil
    ) -> [String: Any] {
        let precise = preferPreciseTiming ?? url.isFileURL
        var options: [String: Any] = [AVURLAssetPreferPreciseDurationAndTimingKey: precise]
        if !httpHeaders.isEmpty && !url.isFileURL {
            options["AVURLAssetHTTPHeaderFieldsKey"] = httpHeaders
        }
        if let mime = overrideMIMEType, !mime.isEmpty, !url.isFileURL {
            options[AVURLAssetOverrideMIMETypeKey] = mime
        }
        return options
    }

    /// 远程流采用 3.0s 轻量前瞻缓冲，首包即出声并持续后台流式加载后续内容
    nonisolated static func recommendedForwardBufferDuration(for url: URL) -> TimeInterval {
        url.isFileURL ? 0 : 3.0
    }

    /// 判断该音源在远程关闭全量预扫模式下是否缺乏容器级精确采样表（FLAC / MP3 / OGG 变码率帧在 `PreferPrecise = false` 下
    /// 顺序播放 0.00s 精确，但任意 seek 会按均码率粗估字节偏移导致 10–24s 歌词错拍，需要后台静默落盘并在首次 seek 时无感切换本地精确帧表）
    nonisolated static func requiresPreciseCacheUpgrade(for url: URL, overrideMIMEType: String? = nil) -> Bool {
        guard !url.isFileURL else { return false }
        let ext = AudioStreamCache.fileExtension(for: url, overrideMIMEType: overrideMIMEType)
        switch ext {
        case "m4a", "mp4", "aac", "wav", "caf", "aif", "aiff":
            return false
        default:
            return true
        }
    }

    /// 远程变码率流在 `PreferPrecise = false` 下，无 Xing 头的 VBR MP3 可能回报严重偏离的总时长（如 120s 误估为 373s）；
    /// 当已有可信元数据参考时长且偏差过大时，优先保留参考时长直到本地精确帧表就绪
    nonisolated static func sanitizedReportedDuration(
        reported: Double,
        fallback: Double,
        isImpreciseRemote: Bool
    ) -> Double? {
        guard reported.isFinite, reported > 1.0 else { return nil }
        guard isImpreciseRemote, fallback.isFinite, fallback > 10.0 else {
            return reported
        }
        let maxDeviation = max(12.0, fallback * 0.15)
        if abs(reported - fallback) > maxDeviation {
            return nil
        }
        return reported
    }

    func invalidateLocalStreamCache(forCacheKey cacheKey: String) {
        let cache = streamCache
        Task { await cache.remove(forCacheKey: cacheKey) }
    }

    func clearLocalStreamCache() {
        let cache = streamCache
        Task { await cache.clearAll() }
    }

    /// 判断远程 HTTP/HTTPS 音频流是否可接入单流稀疏 Range 代理（兼容 FLAC / MP3 / M4A / OGG / WAV，
    /// 使已播区间全部留存本地 SSD 防止回调回源卡顿，且支持 FLAC / CBR MP3 冷缓存按需帧切片跳转）
    nonisolated static func shouldUseSparseRangeProxy(for url: URL) -> Bool {
        guard !url.isFileURL,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return false
        }
        return true
    }

    func loadStream(
        url: URL,
        fallbackDurationSec: Double,
        autoPlay: Bool = true,
        httpHeaders: [String: String] = [:],
        overrideMIMEType: String? = nil,
        cacheKey: String? = nil,
        initialSeekSec: Double? = nil
    ) {
        playbackSessionId &+= 1
        seekGeneration &+= 1
        isSeekingAVPlayer = false
        stopDemoTimer()
        teardownAVPlayer(keepStreamContext: false)
        AudioBeatAnalyzer.shared.markLiveAudioInactive()
        AudioBeatAnalyzer.shared.setTrackMetadata(bpm: 0)
        ensureAudioSessionActive()
        mode = .avPlayer
        activeFallbackDurationSec = max(0, fallbackDurationSec)
        durationSec = max(1.0, fallbackDurationSec)
        let clampedInitialSeek: Double? = {
            guard let sec = initialSeekSec, sec.isFinite, sec > 0.05 else { return nil }
            return min(durationSec > 0 ? durationSec : sec, sec)
        }()
        currentTimeSec = clampedInitialSeek ?? 0
        isPlaying = autoPlay
        // 关键：在 AVPlayer 真正进入 timeControlStatus == .playing 之前绝不让歌词时钟抢跑
        isClockAdvancing = false
        playbackStatus = autoPlay ? .loading : .paused

        let sessionGen = self.playbackSessionId
        let needsUpgrade = Self.requiresPreciseCacheUpgrade(for: url, overrideMIMEType: overrideMIMEType)
        let fileExt = AudioStreamCache.fileExtension(for: url, overrideMIMEType: overrideMIMEType)
        let trimmedKey = cacheKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedCacheKey = trimmedKey.isEmpty ? url.absoluteString : trimmedKey

        activeRemoteStreamURL = url
        activeStreamHeaders = httpHeaders
        activeStreamMIMEType = overrideMIMEType
        activeStreamCacheKey = resolvedCacheKey
        activeStreamFileExt = fileExt
        hasRetriedRemoteAfterLocalFailure = false
        didFallbackToDirectRemoteStream = false
        activeStreamTimeOffsetSec = 0
        isUsingFastSlicedStream = false

        let initialSeekTuple: (targetSec: Double, seekGen: Int, completion: (Double) -> Void)? = clampedInitialSeek.map { sec in
            isSeekingAVPlayer = true
            let gen = self.seekGeneration
            return (sec, gen, { _ in })
        }

        // 1) 命中本地 SSD 完整缓存（GlowAudioStreamCacheV2）：零流量直连本地精确帧表，重播/回跳毫秒级响应
        if !url.isFileURL,
           let cachedLocalURL = streamCache.cachedFileURLIfPresent(cacheKey: resolvedCacheKey, fileExtension: fileExt) {
            #if DEBUG
            NSLog("[AudioEngine] loadStream cache-hit host=%@ ext=%@ file=%@", url.host ?? "-", fileExt, cachedLocalURL.lastPathComponent)
            #endif
            activeLocalPreciseURL = cachedLocalURL
            isUsingImpreciseRemoteStream = false
            pendingUpgradeSeek = initialSeekTuple
            activeUpgradeSeekTask?.cancel()
            activeUpgradeSeekTask = Task { @MainActor [weak self] in
                await self?.preloadAndMountPreciseAVPlayer(
                    url: cachedLocalURL,
                    httpHeaders: [:],
                    overrideMIMEType: nil,
                    sessionGen: sessionGen
                )
            }
            return
        }

        // 2) 未命中缓存的远程 HTTP/HTTPS 流：优先通过单流稀疏 Range 代理起播，
        //    一边播一边按块落盘（零重复下载），并支持冷缓存 FLAC / CBR MP3 按需帧切片跳转与已播段本地回调
        if Self.shouldUseSparseRangeProxy(for: url) {
            let rangeSession = makeSparseRangeSession(
                remoteURL: url,
                httpHeaders: httpHeaders,
                cacheKey: resolvedCacheKey,
                fileExt: fileExt,
                sessionGen: sessionGen
            )
            activeRangeSession = rangeSession
            activeLocalPreciseURL = nil
            isUsingImpreciseRemoteStream = needsUpgrade

            // 冷启动或点词直达某秒且为远程变码率流（FLAC/MP3/OGG）：直接按需 Range 定位精确帧切片起播，避免等整首 40MB 下载
            if needsUpgrade, let pendingSeek = initialSeekTuple {
                #if DEBUG
                NSLog("[AudioEngine] loadStream cold-initial-fast-seek host=%@ target=%.2f", url.host ?? "-", pendingSeek.targetSec)
                #endif
                onTimeUpdate?(pendingSeek.targetSec, durationSec, isPlaying)
                onClockStateChanged?(pendingSeek.targetSec, durationSec, false, true)
                startFastRangeSeek(
                    targetSec: pendingSeek.targetSec,
                    seekGen: pendingSeek.seekGen,
                    sessionGen: sessionGen,
                    completion: pendingSeek.completion
                )
                return
            }

            #if DEBUG
            NSLog("[AudioEngine] loadStream sparse-proxy host=%@ ext=%@ needsUpgrade=%@", url.host ?? "-", fileExt, needsUpgrade ? "Y" : "N")
            #endif
            let loader = VirtualRangeResourceLoader(
                session: rangeSession,
                syntheticHeader: Data(),
                upstreamBodyOffset: 0,
                fallbackContentTypeUTI: SparseRangeAudioSession.contentTypeUTI(forExtension: fileExt),
                onRangeUnsupported: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.fallbackToDirectRemoteStream(sessionGen: sessionGen)
                    }
                }
            )
            let virtualURL = Self.makeVirtualStreamURL(tag: "stream", fileExt: fileExt)
            let asset = AVURLAsset(url: virtualURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
            asset.resourceLoader.setDelegate(loader, queue: loader.delegateQueue)

            replaceOrMountAVPlayerItem(
                preloadedAsset: asset,
                preloadedAudioTrack: nil,
                resourceLoader: loader,
                streamTimeOffsetSec: 0,
                url: virtualURL,
                preferPrecise: false,
                httpHeaders: [:],
                overrideMIMEType: nil,
                autoPlay: autoPlay,
                sessionGen: sessionGen,
                initialSeek: initialSeekTuple,
                sliceReadySeek: nil
            )

            // 正常起播后在 .playing + 250ms 启动后台缺口填充；此处保留 2.5s 保底调度（暂停起播或弱网慢起播也能逐步补全本地缓存）
            activeDownloadDelayTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(2500))
                guard let self,
                      !Task.isCancelled,
                      self.mode == .avPlayer,
                      self.playbackSessionId == sessionGen,
                      !self.didFallbackToDirectRemoteStream,
                      let rs = self.activeRangeSession else { return }
                await rs.startBackgroundFill()
            }
            return
        }

        // 3) 本地 file:// 或非 HTTP 流：直接挂载 AVPlayer
        #if DEBUG
        NSLog("[AudioEngine] loadStream direct host=%@ ext=%@ needsUpgrade=%@", url.host ?? "-", fileExt, needsUpgrade ? "Y" : "N")
        #endif
        activeLocalPreciseURL = url.isFileURL ? url : nil
        isUsingImpreciseRemoteStream = needsUpgrade
        replaceOrMountAVPlayerItem(
            preloadedAsset: nil,
            preloadedAudioTrack: nil,
            resourceLoader: nil,
            streamTimeOffsetSec: 0,
            url: url,
            preferPrecise: url.isFileURL,
            httpHeaders: httpHeaders,
            overrideMIMEType: overrideMIMEType,
            autoPlay: autoPlay,
            sessionGen: sessionGen,
            initialSeek: initialSeekTuple,
            sliceReadySeek: nil
        )
    }

    private nonisolated static func makeVirtualStreamURL(tag: String, fileExt: String) -> URL {
        let safeExt = fileExt.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        let ext = safeExt.isEmpty ? "audio" : safeExt
        return URL(string: "glowstream://v1/\(tag)-\(UUID().uuidString).\(ext)")!
    }

    private func makeSparseRangeSession(
        remoteURL: URL,
        httpHeaders: [String: String],
        cacheKey: String,
        fileExt: String,
        sessionGen: UInt64
    ) -> SparseRangeAudioSession {
        SparseRangeAudioSession(
            remoteURL: remoteURL,
            httpHeaders: httpHeaders,
            cacheKey: cacheKey,
            expectedExtension: fileExt,
            networkSession: streamCache.networkSession,
            streamCache: streamCache,
            sparseDirectory: streamCache.sparseStagingDirectory,
            onCompletedLocalCache: { [weak self] localURL in
                Task { @MainActor [weak self] in
                    self?.handleCompletedLocalCache(localURL, sessionGen: sessionGen)
                }
            }
        )
    }

    /// 本地整曲落盘完成回调：绝不打断正在播放的音频，立即在后台预热 `AVURLAsset(PreferPrecise: true)` 帧表与音轨，
    /// 下一次任意点词/回调直接复用现役 AVPlayer 毫秒切换（根治听了一会后首次回跳重建卡顿）
    private func handleCompletedLocalCache(_ localURL: URL, sessionGen: UInt64) {
        guard mode == .avPlayer, playbackSessionId == sessionGen else { return }
        activeLocalPreciseURL = localURL
        prewarmLocalPreciseAsset(from: localURL, sessionGen: sessionGen)
    }

    private func prewarmLocalPreciseAsset(from localURL: URL, sessionGen: UInt64) {
        preloadedLocalWarmTask?.cancel()
        preloadedLocalWarmTask = Task(priority: .utility) { [weak self] in
            let asset = AVURLAsset(url: localURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let loadedDur = try? await asset.load(.duration)
            let loadedTracks = try? await asset.loadTracks(withMediaType: .audio)
            let exactSec = loadedDur?.seconds ?? 0
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.mode == .avPlayer,
                      self.playbackSessionId == sessionGen else { return }
                guard let tracks = loadedTracks, !tracks.isEmpty else { return }
                let safeDur = (exactSec.isFinite && exactSec > 1.0) ? exactSec : self.durationSec
                self.preloadedLocalPrecise = (url: localURL, asset: asset, audioTrack: tracks.first, durationSec: safeDur)
                if exactSec.isFinite && exactSec > 1.0 && abs(self.durationSec - exactSec) > 0.25 {
                    self.durationSec = exactSec
                    let live = self.livePlaybackTimeSec()
                    self.onTimeUpdate?(live, exactSec, self.isPlaying)
                }
            }
        }
    }

    /// 上游 CDN 不支持 Range（例如忽略 Range 返回整曲 200）时无感回退直连 AVPlayer + 常规后台缓存
    private func fallbackToDirectRemoteStream(sessionGen: UInt64) {
        guard mode == .avPlayer,
              playbackSessionId == sessionGen,
              !didFallbackToDirectRemoteStream,
              let remoteURL = activeRemoteStreamURL,
              !remoteURL.isFileURL else { return }
        didFallbackToDirectRemoteStream = true
        activeFastSeekTask?.cancel()
        activeFastSeekTask = nil
        activeDownloadDelayTask?.cancel()
        activeDownloadDelayTask = nil
        activeResourceLoader?.invalidate()
        activeResourceLoader = nil
        if let oldRange = activeRangeSession {
            activeRangeSession = nil
            Task { await oldRange.invalidate() }
        }
        activeStreamTimeOffsetSec = 0
        isUsingFastSlicedStream = false
        let needsUpgrade = Self.requiresPreciseCacheUpgrade(for: remoteURL, overrideMIMEType: activeStreamMIMEType)
        isUsingImpreciseRemoteStream = needsUpgrade

        let carriedSeek: (targetSec: Double, seekGen: Int, completion: (Double) -> Void)? = {
            if let fastSeek = pendingFastSeek {
                pendingFastSeek = nil
                return fastSeek
            }
            if let sliceSeek = pendingSliceReadySeek {
                pendingSliceReadySeek = nil
                return (sliceSeek.targetSec, sliceSeek.seekGen, sliceSeek.completion)
            }
            if let initSeek = pendingInitialSeek {
                pendingInitialSeek = nil
                return initSeek
            }
            return nil
        }()

        if needsUpgrade, let carriedSeek {
            pendingUpgradeSeek = carriedSeek
            playbackStatus = .loading
            startPreciseSeekUpgradeTask(remoteURL: remoteURL, sessionGen: sessionGen)
            return
        }

        replaceOrMountAVPlayerItem(
            preloadedAsset: nil,
            preloadedAudioTrack: nil,
            resourceLoader: nil,
            streamTimeOffsetSec: 0,
            url: remoteURL,
            preferPrecise: false,
            httpHeaders: activeStreamHeaders,
            overrideMIMEType: activeStreamMIMEType,
            autoPlay: isPlaying,
            sessionGen: sessionGen,
            initialSeek: carriedSeek,
            sliceReadySeek: nil
        )

        if needsUpgrade {
            activeDownloadDelayTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(2500))
                guard let self,
                      !Task.isCancelled,
                      self.mode == .avPlayer,
                      self.playbackSessionId == sessionGen,
                      self.activeStreamDownloadTask == nil else { return }
                _ = self.ensureBackgroundStreamDownload(sessionGen: sessionGen, highPriority: false)
            }
        }
    }

    /// 冷缓存 / 缓冲中按需 Range 精确帧切片跳转（FLAC / 确认 CBR MP3）：
    /// 不等待整首 30–60MB 文件下载完成，通过 1–6 次微小 Range 探针（已播回调区间 0 次网络探针）定位精确帧并复用现役 AVPlayer 瞬时切换
    private func startFastRangeSeek(
        targetSec: Double,
        seekGen: Int,
        sessionGen: UInt64,
        completion: @escaping (Double) -> Void
    ) {
        activeFastSeekTask?.cancel()
        pendingFastSeek = (targetSec: targetSec, seekGen: seekGen, completion: completion)
        activeFastSeekTask = Task { @MainActor [weak self] in
            guard let self else { return }

            // 1) 若此时后台整曲已落盘并完成帧表预热，直接毫秒切至本地 SSD 精确资产（避免多余切片）
            if let preloaded = self.preloadedLocalPrecise {
                self.pendingFastSeek = nil
                self.upgradeToPreloadedLocalAndSeek(
                    preloaded: preloaded,
                    targetSec: targetSec,
                    seekGen: seekGen,
                    sessionGen: sessionGen,
                    completion: completion
                )
                return
            }

            guard let rangeSession = self.activeRangeSession,
                  !self.didFallbackToDirectRemoteStream else {
                self.pendingFastSeek = nil
                self.fallbackFastSeekToFullUpgrade(targetSec: targetSec, seekGen: seekGen, sessionGen: sessionGen, completion: completion)
                return
            }

            let slice: FastSeekSlice?
            do {
                slice = try await rangeSession.locateExactSeekSlice(targetSec: targetSec)
            } catch {
                slice = nil
            }

            guard !Task.isCancelled,
                  self.mode == .avPlayer,
                  self.playbackSessionId == sessionGen,
                  self.seekGeneration == seekGen else {
                return
            }

            self.pendingFastSeek = nil

            // 若探针等待期间整曲恰好完成落盘预热，优先直接切至本地精确文件
            if let preloaded = self.preloadedLocalPrecise {
                self.upgradeToPreloadedLocalAndSeek(
                    preloaded: preloaded,
                    targetSec: targetSec,
                    seekGen: seekGen,
                    sessionGen: sessionGen,
                    completion: completion
                )
                return
            }

            guard let slice else {
                // 非 FLAC / VBR MP3 / 上游不支持 Range：自动回退整文件精确缓存升级，绝不牺牲 0.00s 精度
                self.fallbackFastSeekToFullUpgrade(targetSec: targetSec, seekGen: seekGen, sessionGen: sessionGen, completion: completion)
                return
            }

            if slice.totalDurationSec.isFinite && slice.totalDurationSec > 1.0 {
                self.durationSec = slice.totalDurationSec
            }

            self.isUsingImpreciseRemoteStream = false
            self.isUsingFastSlicedStream = true
            self.activeFastSeekTask = nil

            let loader = VirtualRangeResourceLoader(
                session: rangeSession,
                syntheticHeader: slice.syntheticHeader,
                upstreamBodyOffset: slice.byteOffset,
                fallbackContentTypeUTI: slice.contentTypeUTI,
                onRangeUnsupported: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.fallbackToDirectRemoteStream(sessionGen: sessionGen)
                    }
                }
            )
            let sliceExt = slice.syntheticHeader.isEmpty ? self.activeStreamFileExt : "flac"
            let sliceURL = Self.makeVirtualStreamURL(tag: "slice", fileExt: sliceExt)
            let sliceAsset = AVURLAsset(url: sliceURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
            sliceAsset.resourceLoader.setDelegate(loader, queue: loader.delegateQueue)

            #if DEBUG
            NSLog("[AudioEngine] fast-range-slice target=%.2f exactFrame=%.3f offset=%lld", targetSec, slice.exactStartSec, slice.byteOffset)
            #endif
            self.replaceOrMountAVPlayerItem(
                preloadedAsset: sliceAsset,
                preloadedAudioTrack: nil,
                resourceLoader: loader,
                streamTimeOffsetSec: slice.exactStartSec,
                url: sliceURL,
                preferPrecise: false,
                httpHeaders: [:],
                overrideMIMEType: nil,
                autoPlay: false,
                sessionGen: sessionGen,
                initialSeek: nil,
                sliceReadySeek: (targetSec: targetSec, sliceStartSec: slice.exactStartSec, seekGen: seekGen, completion: completion)
            )
            // 确保后台缺口填充持续补齐剩余分块，最终晋升为本地完整文件缓存
            Task { await rangeSession.startBackgroundFill() }
        }
    }

    private func upgradeToPreloadedLocalAndSeek(
        preloaded: (url: URL, asset: AVURLAsset, audioTrack: AVAssetTrack?, durationSec: Double),
        targetSec: Double,
        seekGen: Int,
        sessionGen: UInt64,
        completion: @escaping (Double) -> Void
    ) {
        activeFastSeekTask?.cancel()
        activeFastSeekTask = nil
        pendingFastSeek = nil
        activeUpgradeSeekTask?.cancel()
        activeUpgradeSeekTask = nil
        pendingUpgradeSeek = nil
        pendingSliceReadySeek = nil
        isUsingImpreciseRemoteStream = false
        isUsingFastSlicedStream = false
        activeLocalPreciseURL = preloaded.url
        if preloaded.durationSec.isFinite && preloaded.durationSec > 1.0 {
            durationSec = preloaded.durationSec
        }
        #if DEBUG
        NSLog("[AudioEngine] fast-switch -> prewarmed local asset file=%@ target=%.2f", preloaded.url.lastPathComponent, targetSec)
        #endif
        replaceOrMountAVPlayerItem(
            preloadedAsset: preloaded.asset,
            preloadedAudioTrack: preloaded.audioTrack,
            resourceLoader: nil,
            streamTimeOffsetSec: 0,
            url: preloaded.url,
            preferPrecise: true,
            httpHeaders: [:],
            overrideMIMEType: nil,
            autoPlay: false,
            sessionGen: sessionGen,
            initialSeek: (targetSec: targetSec, seekGen: seekGen, completion: completion),
            sliceReadySeek: nil
        )
    }

    private func fallbackFastSeekToFullUpgrade(
        targetSec: Double,
        seekGen: Int,
        sessionGen: UInt64,
        completion: @escaping (Double) -> Void
    ) {
        activeFastSeekTask = nil
        guard let remoteURL = activeRemoteStreamURL else {
            isSeekingAVPlayer = false
            completion(targetSec)
            return
        }
        pendingUpgradeSeek = (targetSec: targetSec, seekGen: seekGen, completion: completion)
        playbackStatus = .loading
        startPreciseSeekUpgradeTask(remoteURL: remoteURL, sessionGen: sessionGen)
    }

    private func startPreciseSeekUpgradeTask(remoteURL: URL, sessionGen: UInt64) {
        activeUpgradeSeekTask?.cancel()
        activeUpgradeSeekTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if let preloaded = self.preloadedLocalPrecise,
               let seekToApply = self.pendingUpgradeSeek {
                self.upgradeToPreloadedLocalAndSeek(
                    preloaded: preloaded,
                    targetSec: seekToApply.targetSec,
                    seekGen: seekToApply.seekGen,
                    sessionGen: sessionGen,
                    completion: seekToApply.completion
                )
                return
            }

            let localURL: URL?
            if let readyLocal = self.activeLocalPreciseURL {
                localURL = readyLocal
            } else if let dlTask = self.ensureBackgroundStreamDownload(sessionGen: sessionGen, highPriority: true) {
                localURL = await dlTask.value
            } else {
                localURL = nil
            }
            guard !Task.isCancelled,
                  self.mode == .avPlayer,
                  self.playbackSessionId == sessionGen else { return }

            self.isUsingImpreciseRemoteStream = false
            self.isUsingFastSlicedStream = false
            if let localURL {
                #if DEBUG
                NSLog("[AudioEngine] seek-upgrade -> local file=%@", localURL.lastPathComponent)
                #endif
                self.activeLocalPreciseURL = localURL
                await self.preloadAndMountPreciseAVPlayer(
                    url: localURL,
                    httpHeaders: [:],
                    overrideMIMEType: nil,
                    sessionGen: sessionGen
                )
            } else {
                #if DEBUG
                NSLog("[AudioEngine] seek-upgrade -> remote fallback host=%@", remoteURL.host ?? "-")
                #endif
                // 单次签名 CDN 拒绝二次下载时，回退至远程 PreferPrecise = true（不限 3s 缓冲 + 预加载帧索引）
                await self.preloadAndMountPreciseAVPlayer(
                    url: remoteURL,
                    httpHeaders: self.activeStreamHeaders,
                    overrideMIMEType: self.activeStreamMIMEType,
                    sessionGen: sessionGen
                )
            }
        }
    }

    @discardableResult
    private func ensureBackgroundStreamDownload(sessionGen: UInt64, highPriority: Bool) -> Task<URL?, Never>? {
        guard playbackSessionId == sessionGen,
              let remoteURL = activeRemoteStreamURL,
              !remoteURL.isFileURL,
              let cacheKey = activeStreamCacheKey else {
            return nil
        }
        activeDownloadDelayTask?.cancel()
        activeDownloadDelayTask = nil

        if let existingLocal = activeLocalPreciseURL {
            return Task { existingLocal }
        }
        if let existingTask = activeStreamDownloadTask {
            if highPriority {
                let cache = streamCache
                Task { await cache.promotePriority(forCacheKey: cacheKey) }
            }
            return existingTask
        }

        let headers = activeStreamHeaders
        let fileExt = activeStreamFileExt
        let cache = streamCache
        let task = Task<URL?, Never>(priority: highPriority ? .userInitiated : .utility) { [weak self] in
            let localURL = await cache.downloadToCache(
                url: remoteURL,
                httpHeaders: headers,
                cacheKey: cacheKey,
                fileExtension: fileExt,
                highPriority: highPriority
            )
            await MainActor.run { [weak self] in
                guard let self,
                      self.mode == .avPlayer,
                      self.playbackSessionId == sessionGen else { return }
                if let localURL {
                    self.handleCompletedLocalCache(localURL, sessionGen: sessionGen)
                } else {
                    // 失败时清空失效任务引用，防止后续重试永久卡在旧 nil 任务
                    self.activeStreamDownloadTask = nil
                }
            }
            return localURL
        }
        activeStreamDownloadTask = task
        return task
    }

    /// 精确帧表挂载入口：在创建 `AVPlayerItem` 与执行 `avPlayer.seek` 之前显式等待 `asset.load(.duration)` 与 `.audio` 轨完成，
    /// 确保底层 `FigFormatReader` 已完整建好帧偏移索引（同时同步挂载节拍 Tap，并尽量复用现役 AVPlayer 避免音频硬件重建）
    private func preloadAndMountPreciseAVPlayer(
        url: URL,
        httpHeaders: [String: String],
        overrideMIMEType: String?,
        sessionGen: UInt64
    ) async {
        let asset: AVURLAsset
        let loadedDur: CMTime?
        let loadedTracks: [AVAssetTrack]?
        if url.isFileURL, let preloaded = self.preloadedLocalPrecise, preloaded.url == url {
            asset = preloaded.asset
            loadedDur = CMTime(seconds: preloaded.durationSec, preferredTimescale: 600)
            loadedTracks = preloaded.audioTrack.map { [$0] }
        } else {
            let options = Self.streamingAssetOptions(
                for: url,
                httpHeaders: httpHeaders,
                overrideMIMEType: overrideMIMEType,
                preferPreciseTiming: true
            )
            let freshAsset = AVURLAsset(url: url, options: options)
            asset = freshAsset
            loadedDur = try? await freshAsset.load(.duration)
            loadedTracks = try? await freshAsset.loadTracks(withMediaType: .audio)
        }
        guard !Task.isCancelled,
              self.mode == .avPlayer,
              self.playbackSessionId == sessionGen else { return }

        // 本地缓存损坏或无法解析音轨时，删掉坏缓存并自动回退远程精确帧表重试一次
        if url.isFileURL,
           (loadedTracks == nil || loadedTracks?.isEmpty == true),
           !self.hasRetriedRemoteAfterLocalFailure,
           let remoteURL = self.activeRemoteStreamURL,
           !remoteURL.isFileURL {
            #if DEBUG
            NSLog("[AudioEngine] local cache unreadable (%@), falling back to remote precise host=%@", url.lastPathComponent, remoteURL.host ?? "-")
            #endif
            self.hasRetriedRemoteAfterLocalFailure = true
            self.activeLocalPreciseURL = nil
            self.preloadedLocalPrecise = nil
            if let key = self.activeStreamCacheKey {
                self.invalidateLocalStreamCache(forCacheKey: key)
            }
            await self.preloadAndMountPreciseAVPlayer(
                url: remoteURL,
                httpHeaders: self.activeStreamHeaders,
                overrideMIMEType: self.activeStreamMIMEType,
                sessionGen: sessionGen
            )
            return
        }

        if let sec = loadedDur?.seconds, sec.isFinite, sec > 1.0 {
            self.durationSec = sec
        }
        let seekToApply = self.pendingUpgradeSeek
        self.pendingUpgradeSeek = nil
        self.activeUpgradeSeekTask = nil
        #if DEBUG
        NSLog("[AudioEngine] mountPrecise isFile=%@ dur=%.2f hasSeek=%@ target=%.2f",
              url.isFileURL ? "Y" : "N",
              self.durationSec,
              seekToApply != nil ? "Y" : "N",
              seekToApply?.targetSec ?? -1)
        #endif
        self.replaceOrMountAVPlayerItem(
            preloadedAsset: asset,
            preloadedAudioTrack: loadedTracks?.first,
            resourceLoader: nil,
            streamTimeOffsetSec: 0,
            url: url,
            preferPrecise: true,
            httpHeaders: httpHeaders,
            overrideMIMEType: overrideMIMEType,
            autoPlay: seekToApply == nil ? self.isPlaying : false,
            sessionGen: sessionGen,
            initialSeek: seekToApply,
            sliceReadySeek: nil
        )
    }

    private func detachItemObserversOnly() {
        itemStatusObserver?.invalidate()
        itemStatusObserver = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
        if let failedToEndObserver {
            NotificationCenter.default.removeObserver(failedToEndObserver)
        }
        failedToEndObserver = nil
        if let stallObserver {
            NotificationCenter.default.removeObserver(stallObserver)
        }
        stallObserver = nil
    }

    /// 优先通过 `replaceCurrentItem(with:)` 复用现役 `AVPlayer` 与 CoreAudio 渲染管线（显著降低真机/蓝牙切换停顿），
    /// 仅在首次起播或切歌新建会话时创建 `AVPlayer` 与播放器级 KVO/时钟观察器
    private func replaceOrMountAVPlayerItem(
        preloadedAsset: AVURLAsset?,
        preloadedAudioTrack: AVAssetTrack?,
        resourceLoader: VirtualRangeResourceLoader?,
        streamTimeOffsetSec: Double,
        url: URL,
        preferPrecise: Bool,
        httpHeaders: [String: String],
        overrideMIMEType: String?,
        autoPlay: Bool,
        sessionGen: UInt64,
        initialSeek: (targetSec: Double, seekGen: Int, completion: (Double) -> Void)?,
        sliceReadySeek: (targetSec: Double, sliceStartSec: Double, seekGen: Int, completion: (Double) -> Void)?
    ) {
        detachItemObserversOnly()
        activeResourceLoader?.invalidate()
        activeResourceLoader = resourceLoader
        activeStreamTimeOffsetSec = max(0, streamTimeOffsetSec.isFinite ? streamTimeOffsetSec : 0)
        pendingInitialSeek = initialSeek
        pendingSliceReadySeek = sliceReadySeek

        let asset: AVURLAsset
        if let preloadedAsset {
            asset = preloadedAsset
        } else {
            let options = Self.streamingAssetOptions(
                for: url,
                httpHeaders: httpHeaders,
                overrideMIMEType: overrideMIMEType,
                preferPreciseTiming: preferPrecise
            )
            asset = AVURLAsset(url: url, options: options)
        }
        let item = AVPlayerItem(asset: asset)
        // 仅在边下边播（preferPrecise == false）流上启用 3s 轻量前瞻缓冲；
        // 精确模式（本地缓存或远程精确回退）保持系统默认缓冲策略，确保完整帧表解析与跳转零受阻
        if !preferPrecise {
            let bufferSec = Self.recommendedForwardBufferDuration(for: url)
            if bufferSec > 0 {
                item.preferredForwardBufferDuration = bufferSec
            }
            item.canUseNetworkResourcesForLiveStreamingWhilePaused = false
        } else {
            item.preferredForwardBufferDuration = 0
            item.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        }
        AudioBeatAnalyzer.shared.attachTap(
            to: item,
            preloadedAudioTrack: preloadedAudioTrack,
            mediaTimeOffsetSec: activeStreamTimeOffsetSec
        )

        let avPlayer: AVPlayer
        let needsPlayerObservers: Bool
        if let existingPlayer = self.player, existingPlayer.status != .failed {
            avPlayer = existingPlayer
            needsPlayerObservers = false
            // 替换带挂起跳转的新 item 前先暂停，避免跳转前短暂播 0:00 首帧杂音
            if initialSeek != nil || sliceReadySeek != nil || !autoPlay {
                avPlayer.pause()
            }
            self.currentAVItem = item
            avPlayer.replaceCurrentItem(with: item)
        } else {
            if self.player != nil {
                timeControlStatusObserver?.invalidate()
                timeControlStatusObserver = nil
                if let token = timeObserverToken, let p = self.player {
                    p.removeTimeObserver(token)
                }
                timeObserverToken = nil
                self.player?.pause()
                self.player = nil
            }
            avPlayer = AVPlayer(playerItem: item)
            // 保持 AVPlayer 满电平 1.0，交由系统硬件音量统一控制（与 Apple Music / 实体音量键完全对齐，避免双重衰减）
            avPlayer.volume = 1.0
            avPlayer.automaticallyWaitsToMinimizeStalling = true
            self.player = avPlayer
            self.currentAVItem = item
            needsPlayerObservers = true
        }

        // 监听 AVPlayerItem.status：处理就绪瞬时跳转（整文件精确 seek / 帧切片即刻起播）及异常回退
        itemStatusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self, weak avPlayer, weak item] observedItem, _ in
            Task { @MainActor in
                guard let self,
                      self.mode == .avPlayer,
                      self.playbackSessionId == sessionGen,
                      let avPlayer,
                      self.player === avPlayer,
                      self.currentAVItem === item else { return }

                switch observedItem.status {
                case .readyToPlay:
                    if !self.isUsingFastSlicedStream {
                        let rawDur = observedItem.duration.seconds
                        if let safeDur = Self.sanitizedReportedDuration(
                            reported: rawDur,
                            fallback: self.activeFallbackDurationSec,
                            isImpreciseRemote: self.isUsingImpreciseRemoteStream
                        ) {
                            self.durationSec = safeDur
                        }
                    }
                    // 后台从 FLAC STREAMINFO 静默补齐精确总时长（无需下载整首）
                    if let rs = self.activeRangeSession, self.activeStreamFileExt == "flac" {
                        Task { @MainActor [weak self] in
                            guard let exactDur = await rs.exactDurationIfKnown(),
                                  exactDur.isFinite, exactDur > 1.0,
                                  let self,
                                  self.mode == .avPlayer,
                                  self.playbackSessionId == sessionGen else { return }
                            if abs(self.durationSec - exactDur) > 0.25 {
                                self.durationSec = exactDur
                            }
                        }
                    }

                    if let pendingSlice = self.pendingSliceReadySeek {
                        self.pendingSliceReadySeek = nil
                        let remainder = pendingSlice.targetSec - pendingSlice.sliceStartSec
                        if remainder > 0.14 {
                            // 罕见超长块（>140ms）在切片本地首缓冲内做微调对齐
                            self.executeDirectAVPlayerSeek(
                                avPlayer: avPlayer,
                                targetSec: remainder,
                                seekGen: pendingSlice.seekGen,
                                sessionGen: sessionGen,
                                resumeIfPlaying: true,
                                isSliceRelativeTarget: true,
                                completion: pendingSlice.completion
                            )
                        } else {
                            if self.isPlaying && avPlayer.timeControlStatus != .playing {
                                avPlayer.play()
                            }
                            self.isSeekingAVPlayer = false
                            let advancingNow = (avPlayer.timeControlStatus == .playing)
                            self.isClockAdvancing = advancingNow
                            let resolved = self.livePlaybackTimeSec()
                            self.currentTimeSec = resolved
                            self.onTimeUpdate?(resolved, self.durationSec, self.isPlaying)
                            self.onClockStateChanged?(resolved, self.durationSec, advancingNow, true)
                            pendingSlice.completion(resolved)
                        }
                    } else if let pending = self.pendingInitialSeek {
                        self.pendingInitialSeek = nil
                        self.executeDirectAVPlayerSeek(
                            avPlayer: avPlayer,
                            targetSec: pending.targetSec,
                            seekGen: pending.seekGen,
                            sessionGen: sessionGen,
                            resumeIfPlaying: true,
                            completion: pending.completion
                        )
                    }
                case .failed:
                    // 关键容灾：凡虚拟 Range 代理（glowstream://）加载或播放失败（含 200 非 Range、403/502 Range 受限、
                    // 魔数/UTI 差异、CoreMedia 包装的 NSError 等），一律先同步无感回退至系统原生直连 AVPlayer(url: remoteURL) 重试一次，
                    // 彻底杜绝因代理层策略误杀原本可直连播放的酷狗/QQ 音频流
                    if resourceLoader != nil {
                        if !self.didFallbackToDirectRemoteStream {
                            self.fallbackToDirectRemoteStream(sessionGen: sessionGen)
                        }
                        return
                    }
                    // 若帧切片播放异常，保留目标时间无感回退整文件精确缓存重试一次
                    if let pendingSlice = self.pendingSliceReadySeek,
                       !self.hasRetriedRemoteAfterLocalFailure {
                        self.pendingSliceReadySeek = nil
                        self.hasRetriedRemoteAfterLocalFailure = true
                        self.isUsingFastSlicedStream = false
                        self.activeStreamTimeOffsetSec = 0
                        self.fallbackFastSeekToFullUpgrade(
                            targetSec: pendingSlice.targetSec,
                            seekGen: pendingSlice.seekGen,
                            sessionGen: sessionGen,
                            completion: pendingSlice.completion
                        )
                        return
                    }
                    // 若本地缓存文件损坏导致打开失败，自动删掉坏缓存并无感回退至远程精确流重试一次
                    if url.isFileURL,
                       !self.hasRetriedRemoteAfterLocalFailure,
                       let remoteURL = self.activeRemoteStreamURL,
                       !remoteURL.isFileURL {
                        self.hasRetriedRemoteAfterLocalFailure = true
                        self.activeLocalPreciseURL = nil
                        self.preloadedLocalPrecise = nil
                        if let key = self.activeStreamCacheKey {
                            self.invalidateLocalStreamCache(forCacheKey: key)
                        }
                        let retrySeek = self.pendingInitialSeek
                        self.pendingInitialSeek = nil
                        if let retrySeek {
                            self.pendingUpgradeSeek = retrySeek
                        }
                        self.activeUpgradeSeekTask?.cancel()
                        self.activeUpgradeSeekTask = Task { @MainActor [weak self] in
                            await self?.preloadAndMountPreciseAVPlayer(
                                url: remoteURL,
                                httpHeaders: self?.activeStreamHeaders ?? [:],
                                overrideMIMEType: self?.activeStreamMIMEType,
                                sessionGen: sessionGen
                            )
                        }
                        return
                    }
                    if let pending = self.pendingInitialSeek {
                        self.pendingInitialSeek = nil
                        self.isSeekingAVPlayer = false
                        pending.completion(pending.targetSec)
                    }
                    if let pendingSlice = self.pendingSliceReadySeek {
                        self.pendingSliceReadySeek = nil
                        self.isSeekingAVPlayer = false
                        pendingSlice.completion(pendingSlice.targetSec)
                    }
                    let msg = observedItem.error?.localizedDescription ?? "音频流加载失败"
                    self.handleAVItemFailure(sessionGen: sessionGen, item: item, message: msg)
                default:
                    break
                }
            }
        }

        if needsPlayerObservers {
            // 播放器级 KVO（复用 AVPlayer 切换 AVPlayerItem 时持续生效，以 currentAVItem === observedPlayer.currentItem 校验身份）
            timeControlStatusObserver = avPlayer.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] observedPlayer, _ in
                Task { @MainActor in
                    guard let self,
                          self.mode == .avPlayer,
                          self.playbackSessionId == sessionGen,
                          self.player === observedPlayer,
                          self.currentAVItem === observedPlayer.currentItem else { return }
                    if !self.isUsingFastSlicedStream,
                       let itemDur = observedPlayer.currentItem?.duration.seconds,
                       let safeDur = Self.sanitizedReportedDuration(
                           reported: itemDur,
                           fallback: self.activeFallbackDurationSec,
                           isImpreciseRemote: self.isUsingImpreciseRemoteStream
                       ) {
                        self.durationSec = safeDur
                    }
                    let advancingNow = (observedPlayer.timeControlStatus == .playing) && !self.isSeekingAVPlayer
                    let changed = (advancingNow != self.isClockAdvancing)
                    self.isClockAdvancing = advancingNow
                    switch observedPlayer.timeControlStatus {
                    case .playing:
                        self.playbackStatus = .playing
                        // 确认首声真正进入稳态推进后再启动后台缓存补全，彻底避免与 AVPlayer 首包抢占弱网带宽
                        if let rs = self.activeRangeSession, !self.didFallbackToDirectRemoteStream {
                            self.activeDownloadDelayTask?.cancel()
                            self.activeDownloadDelayTask = Task { @MainActor [weak self] in
                                try? await Task.sleep(for: .milliseconds(250))
                                guard let self,
                                      !Task.isCancelled,
                                      self.mode == .avPlayer,
                                      self.playbackSessionId == sessionGen,
                                      self.activeRangeSession === rs else { return }
                                await rs.startBackgroundFill()
                            }
                        } else if self.isUsingImpreciseRemoteStream && self.activeStreamDownloadTask == nil {
                            self.activeDownloadDelayTask?.cancel()
                            self.activeDownloadDelayTask = Task { @MainActor [weak self] in
                                try? await Task.sleep(for: .milliseconds(250))
                                guard let self,
                                      !Task.isCancelled,
                                      self.mode == .avPlayer,
                                      self.playbackSessionId == sessionGen,
                                      self.isUsingImpreciseRemoteStream,
                                      self.activeStreamDownloadTask == nil else { return }
                                _ = self.ensureBackgroundStreamDownload(sessionGen: sessionGen, highPriority: false)
                            }
                        }
                    case .waitingToPlayAtSpecifiedRate:
                        if case .failed = self.playbackStatus { break }
                        self.playbackStatus = self.isPlaying ? .loading : .paused
                    case .paused:
                        if case .failed = self.playbackStatus { break }
                        self.playbackStatus = .paused
                    @unknown default:
                        break
                    }
                    if observedPlayer.timeControlStatus == .paused && !self.isSeekingAVPlayer {
                        // 系统外部暂停（如耳机摘下/中断）同步回用户播放态
                        if observedPlayer.rate == 0 && self.isPlaying && observedPlayer.currentItem?.status == .readyToPlay {
                            self.isPlaying = false
                        }
                    }
                    if changed {
                        let live = self.livePlaybackTimeSec()
                        self.currentTimeSec = live
                        // 从缓冲进入真正出声瞬间触发 discontinuity=true，零漂移锁相
                        self.onClockStateChanged?(live, self.durationSec, advancingNow, advancingNow)
                        // 起播后 0.35s 音频硬件渲染管线（含 AirPods 蓝牙路由）彻底稳态后再做一次静默精确校时
                        if advancingNow {
                            let gen = self.seekGeneration
                            Task { @MainActor [weak self, weak observedPlayer] in
                                try? await Task.sleep(for: .milliseconds(350))
                                guard let self,
                                      self.mode == .avPlayer,
                                      self.playbackSessionId == sessionGen,
                                      self.player === observedPlayer,
                                      self.seekGeneration == gen,
                                      self.isClockAdvancing,
                                      !self.isSeekingAVPlayer else { return }
                                let settled = self.livePlaybackTimeSec()
                                self.currentTimeSec = settled
                                self.onClockStateChanged?(settled, self.durationSec, true, false)
                            }
                        }
                    }
                }
            }

            // 0.25s（4Hz）足够让进度条与倒计时平滑更新，逐字推进完全由高精度时钟独立完成
            let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
            timeObserverToken = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self, weak avPlayer] _ in
                Task { @MainActor in
                    guard let self,
                          self.mode == .avPlayer,
                          self.playbackSessionId == sessionGen,
                          let avPlayer,
                          self.player === avPlayer,
                          self.currentAVItem === avPlayer.currentItem else { return }
                    if !self.isUsingFastSlicedStream,
                       let itemDur = avPlayer.currentItem?.duration.seconds,
                       let safeDur = Self.sanitizedReportedDuration(
                           reported: itemDur,
                           fallback: self.activeFallbackDurationSec,
                           isImpreciseRemote: self.isUsingImpreciseRemoteStream
                       ) {
                        self.durationSec = safeDur
                    }
                    guard !self.isSeekingAVPlayer else { return }
                    let live = self.livePlaybackTimeSec()
                    if live > self.durationSec && live.isFinite {
                        self.durationSec = live
                    }
                    self.currentTimeSec = live
                    let advancingNow = (avPlayer.timeControlStatus == .playing)
                    if advancingNow != self.isClockAdvancing {
                        self.isClockAdvancing = advancingNow
                        self.onClockStateChanged?(live, self.durationSec, advancingNow, advancingNow)
                    }
                    self.onTimeUpdate?(live, self.durationSec, self.isPlaying)
                }
            }
        }

        // 结束通知严格核对 mode、playbackSessionId 与 item 身份，彻底杜绝旧歌迟到结束通知误切新歌 (F21)
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor in
                self?.handleAVItemDidPlayToEnd(sessionGen: sessionGen, item: item)
            }
        }

        failedToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self, weak item] notification in
            let err = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            let msg = err?.localizedDescription ?? "音频流中断，未能播放完成"
            Task { @MainActor in
                guard let self,
                      self.mode == .avPlayer,
                      self.playbackSessionId == sessionGen,
                      self.currentAVItem === item else { return }
                if resourceLoader != nil {
                    if !self.didFallbackToDirectRemoteStream {
                        let resumePos = self.livePlaybackTimeSec()
                        if resumePos > 1.0 && self.pendingFastSeek == nil && self.pendingSliceReadySeek == nil && self.pendingInitialSeek == nil {
                            self.seekGeneration &+= 1
                            self.pendingInitialSeek = (targetSec: resumePos, seekGen: self.seekGeneration, completion: { _ in })
                        }
                        self.fallbackToDirectRemoteStream(sessionGen: sessionGen)
                    }
                    return
                }
                self.handleAVItemFailure(sessionGen: sessionGen, item: item, message: msg)
            }
        }

        stallObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor in
                guard let self,
                      self.mode == .avPlayer,
                      self.playbackSessionId == sessionGen,
                      self.currentAVItem === item else { return }
                self.playbackStatus = .stalled
                if self.isClockAdvancing {
                    self.isClockAdvancing = false
                    let live = self.livePlaybackTimeSec()
                    self.currentTimeSec = live
                    self.onClockStateChanged?(live, self.durationSec, false, false)
                }
            }
        }

        if initialSeek == nil && sliceReadySeek == nil {
            // 首次加载时把歌词舞台锚定在 0.000s 暂停待命，等 KVO 确认 .playing 再开跑
            onTimeUpdate?(activeStreamTimeOffsetSec, durationSec, isPlaying)
            onClockStateChanged?(activeStreamTimeOffsetSec, durationSec, false, true)
            if autoPlay {
                avPlayer.play()
            }
        }
    }

    private func executeDirectAVPlayerSeek(
        avPlayer: AVPlayer,
        targetSec: Double,
        seekGen: Int,
        sessionGen: UInt64,
        resumeIfPlaying: Bool,
        isSliceRelativeTarget: Bool = false,
        completion: @escaping (Double) -> Void
    ) {
        let clamped = isSliceRelativeTarget
            ? max(0, targetSec)
            : max(0, min(durationSec > 0 ? durationSec : targetSec, targetSec))
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        // 本地精确帧表或自索引容器（M4A/WAV）采用 .zero 零容差精确落点，彻底消除逐字歌词半拍偏差
        let tol: CMTime = (isUsingImpreciseRemoteStream || isSliceRelativeTarget)
            ? CMTime(seconds: 0.04, preferredTimescale: 600)
            : .zero
        avPlayer.seek(to: target, toleranceBefore: tol, toleranceAfter: tol) { [weak self] finished in
            Task { @MainActor in
                guard let self,
                      self.mode == .avPlayer,
                      self.playbackSessionId == sessionGen,
                      self.player === avPlayer else { return }
                // 连续快速点击多句歌词时丢弃被中断的旧 seek 回调
                guard seekGen == self.seekGeneration else { return }
                guard finished else {
                    self.isSeekingAVPlayer = false
                    return
                }

                if resumeIfPlaying && self.isPlaying && avPlayer.timeControlStatus != .playing {
                    avPlayer.play()
                }
                self.isSeekingAVPlayer = false
                if !self.isUsingFastSlicedStream,
                   let itemDur = avPlayer.currentItem?.duration.seconds, itemDur.isFinite, itemDur > 1 {
                    if let safeDur = Self.sanitizedReportedDuration(
                        reported: itemDur,
                        fallback: self.activeFallbackDurationSec,
                        isImpreciseRemote: self.isUsingImpreciseRemoteStream
                    ) {
                        self.durationSec = safeDur
                    }
                }
                let advancingNow = (avPlayer.timeControlStatus == .playing)
                self.isClockAdvancing = advancingNow
                let resolved = self.livePlaybackTimeSec()
                self.currentTimeSec = resolved
                self.onTimeUpdate?(resolved, self.durationSec, self.isPlaying)
                // 仅当 AVPlayer 已经真正 .playing 才立即启动歌词时钟；否则保持 paused 等 KVO .playing 回调零延迟触发
                self.onClockStateChanged?(resolved, self.durationSec, advancingNow, true)
                completion(resolved)
            }
        }
    }

    // MARK: - Transport Controls

    func play() {
        switch mode {
        case .demoClock:
            demoAnchorPos = currentTimeSec
            demoAnchorTime = CACurrentMediaTime()
            isPlaying = true
            isClockAdvancing = true
            startDemoTimer()
            onTimeUpdate?(currentTimeSec, durationSec, true)
            onClockStateChanged?(currentTimeSec, durationSec, true, true)
        case .avPlayer:
            ensureAudioSessionActive()
            isPlaying = true
            // 正在执行精确跳转升级或挂起初始/切片跳转时，不提前触发 0:00 起播，待 seek 完成回调自动续播
            if !isSeekingAVPlayer && pendingInitialSeek == nil && pendingFastSeek == nil && pendingUpgradeSeek == nil && pendingSliceReadySeek == nil {
                player?.play()
            }
            let advancing = (player?.timeControlStatus == .playing) && !isSeekingAVPlayer
            isClockAdvancing = advancing
            let live = isSeekingAVPlayer ? currentTimeSec : livePlaybackTimeSec()
            currentTimeSec = live
            onTimeUpdate?(live, durationSec, true)
            onClockStateChanged?(live, durationSec, advancing, advancing)
        case .systemAppleMusic:
            #if !targetEnvironment(simulator)
            systemMusicXPCQueue.async {
                MPMusicPlayerController.systemMusicPlayer.play()
            }
            #endif
            isPlaying = true
            isClockAdvancing = true
            let live = livePlaybackTimeSec()
            currentTimeSec = live
            onTimeUpdate?(live, durationSec, true)
            onClockStateChanged?(live, durationSec, true, true)
            scheduleSystemPostStartReconcile()
        }
    }

    func pause() {
        switch mode {
        case .demoClock:
            updateDemoClockNow()
            stopDemoTimer()
            isPlaying = false
            isClockAdvancing = false
            onTimeUpdate?(currentTimeSec, durationSec, false)
            onClockStateChanged?(currentTimeSec, durationSec, false, false)
        case .avPlayer:
            let live = isSeekingAVPlayer ? currentTimeSec : livePlaybackTimeSec()
            player?.pause()
            currentTimeSec = live
            isPlaying = false
            isClockAdvancing = false
            onTimeUpdate?(live, durationSec, false)
            onClockStateChanged?(live, durationSec, false, false)
        case .systemAppleMusic:
            #if !targetEnvironment(simulator)
            systemMusicXPCQueue.async {
                MPMusicPlayerController.systemMusicPlayer.pause()
            }
            #endif
            isPlaying = false
            isClockAdvancing = false
            onTimeUpdate?(currentTimeSec, durationSec, false)
            onClockStateChanged?(currentTimeSec, durationSec, false, false)
        }
    }

    func seek(to seconds: Double, completion: @escaping (Double) -> Void) {
        let clamped = max(0, min(durationSec > 0 ? durationSec : seconds, seconds))
        switch mode {
        case .demoClock:
            currentTimeSec = clamped
            demoAnchorPos = clamped
            demoAnchorTime = CACurrentMediaTime()
            isClockAdvancing = isPlaying
            onTimeUpdate?(clamped, durationSec, isPlaying)
            onClockStateChanged?(clamped, durationSec, isPlaying, true)
            completion(clamped)
        case .avPlayer:
            seekGeneration &+= 1
            let gen = seekGeneration
            let sessionGen = playbackSessionId
            isSeekingAVPlayer = true
            isClockAdvancing = false
            currentTimeSec = clamped

            // 跳转发起瞬间先让歌词对齐到目标位置并暂停等待音频到位，绝不在跳转缓冲期提前抢跑
            onTimeUpdate?(clamped, durationSec, isPlaying)
            onClockStateChanged?(clamped, durationSec, false, true)

            // 1. 若后台完整本地文件已预热就绪且当前仍处远程流或切片流：直接复用现役 AVPlayer 毫秒切换本地精确帧表
            //    （彻底消除“听了一会后首次点歌词回调重建播放器”的停顿，且后续所有跳转直走 2–15ms 本地快路径）
            if let preloaded = preloadedLocalPrecise,
               (isUsingImpreciseRemoteStream || isUsingFastSlicedStream) {
                upgradeToPreloadedLocalAndSeek(
                    preloaded: preloaded,
                    targetSec: clamped,
                    seekGen: gen,
                    sessionGen: sessionGen,
                    completion: completion
                )
                return
            }

            // 2. 远程变码率流（FLAC / MP3 / OGG）尚处边下边播或按需切片态：
            //    优先走稀疏 Range 帧级按需定位（冷缓存 FLAC 不等 40MB 整曲下载；已播回跳区间 0 网络请求直读 SSD），
            //    保留现役播放器并切为 .loading，仅 VBR MP3 / 非 Range 上游自动回退整文件升级
            if isUsingImpreciseRemoteStream || isUsingFastSlicedStream {
                if activeRangeSession != nil && !didFallbackToDirectRemoteStream {
                    playbackStatus = .loading
                    player?.pause()
                    startFastRangeSeek(
                        targetSec: clamped,
                        seekGen: gen,
                        sessionGen: sessionGen,
                        completion: completion
                    )
                    return
                }
                if let remoteURL = activeRemoteStreamURL {
                    let alreadyUpgrading = (pendingUpgradeSeek != nil)
                    pendingUpgradeSeek = (clamped, gen, completion)
                    playbackStatus = .loading
                    if alreadyUpgrading {
                        // 已在下载/建索引升级途中，覆盖为最新目标时间即可，不打断进行中的下载与索引扫描
                        return
                    }
                    player?.pause()
                    currentAVItem?.preferredForwardBufferDuration = 0.5
                    currentAVItem?.canUseNetworkResourcesForLiveStreamingWhilePaused = false
                    startPreciseSeekUpgradeTask(remoteURL: remoteURL, sessionGen: sessionGen)
                    return
                }
            }

            // 3. 已在精确升级 / 缓存预加载 / 挂载中：直接覆盖最新目标点，零重复重建且绝不丢弃跳转
            if pendingUpgradeSeek != nil || (player == nil && activeUpgradeSeekTask != nil) {
                pendingUpgradeSeek = (clamped, gen, completion)
                return
            }
            if pendingInitialSeek != nil {
                pendingInitialSeek = (clamped, gen, completion)
                return
            }

            // 4. 常规精确快路径（本地完整 SSD 文件 / 已升级精确流 / M4A / WAV）
            guard let avPlayer = player else {
                isSeekingAVPlayer = false
                completion(clamped)
                return
            }
            executeDirectAVPlayerSeek(
                avPlayer: avPlayer,
                targetSec: clamped,
                seekGen: gen,
                sessionGen: sessionGen,
                resumeIfPlaying: true,
                completion: completion
            )
        case .systemAppleMusic:
            currentTimeSec = clamped
            let now = CACurrentMediaTime()
            systemSeekTargetSec = clamped
            systemSeekGuardStart = now
            systemSeekGuardUntil = now + 1.35
            #if !targetEnvironment(simulator)
            // 将 MPMusicPlayerController XPC 写操作派发至专用高优串行队列，彻底消除点按歌词时主线程 50~200ms 阻塞
            systemMusicXPCQueue.async {
                MPMusicPlayerController.systemMusicPlayer.currentPlaybackTime = clamped
            }
            #endif
            onTimeUpdate?(clamped, durationSec, isPlaying)
            onClockStateChanged?(clamped, durationSec, isPlaying, true)
            completion(clamped)
        }
    }

    func setVolume(_ value: Float) {
        let clamped = max(0, min(1, value))
        volume = clamped
        // 统一走系统音量输出，AVPlayer 始终保持 1.0 单位增益
        player?.volume = 1.0
    }

    // MARK: - System Apple Music Sync (Real iPhone · 全自动切换)

    /// 检测用户是否在原生系统 Apple Music App 中主动开始了播放：
    /// 仅在已获系统媒体库授权且 Apple Music 当前处于 `.playing` 态时自动开启联动接管，
    /// 暂停/停止态绝不打扰 Glow Music 内的网易云/QQ/演示曲目。
    @discardableResult
    func probeExternalAppleMusicIfPlaying(onActivated: (() -> Void)? = nil) -> Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        let status = MPMediaLibrary.authorizationStatus()
        appleMusicAuthorized = (status == .authorized)
        guard appleMusicAuthorized else { return false }

        let mp = MPMusicPlayerController.systemMusicPlayer
        guard mp.playbackState == .playing, mp.nowPlayingItem != nil else {
            return false
        }

        appleMusicSyncEnabled = true
        onActivated?()
        if isAppForeground {
            startSystemAppleMusicPolling()
        }
        return true
        #endif
    }

    /// 根据 App 前后台与当前场景动态调节系统 Apple Music 事件通知与低频校时间隔：
    /// - 退后台 / 未联动：彻底停掉定时器与系统通知，杜绝后台唤醒耗电
    /// - 切歌与播放/暂停变化：改由系统原生 Notification 0ms 瞬时推送，无需高频轮询
    /// - 定时校时：歌词沉浸播放态 1.50s（仅校时防漂移），封面播控播放态 1.00s，暂停闲置态 3.00s
    func updateSystemPollingProfile(isForeground: Bool, highFrequency: Bool) {
        let wasForeground = isAppForeground
        isAppForeground = isForeground
        preferHighFreqPolling = highFrequency

        guard appleMusicSyncEnabled, appleMusicAuthorized else {
            stopSystemAppleMusicPolling()
            return
        }
        guard isForeground else {
            stopSystemAppleMusicPolling()
            return
        }

        startSystemAppleMusicNotificationsIfNeeded()
        let targetInterval: TimeInterval = recommendedSystemPollInterval()
        if appleMusicPollTimer == nil || abs(appleMusicPollInterval - targetInterval) > 0.05 {
            scheduleSystemAppleMusicTimer(interval: targetInterval)
        }
        if !wasForeground {
            pollSystemAppleMusicOnce()
        }
    }

    private func recommendedSystemPollInterval() -> TimeInterval {
        if preferHighFreqPolling {
            return 0.75
        }
        return isPlaying ? 1.00 : 3.00
    }

    func skipSystemAppleMusicNext() {
        #if !targetEnvironment(simulator)
        MPMusicPlayerController.systemMusicPlayer.skipToNextItem()
        #endif
    }

    func skipSystemAppleMusicPrevious() {
        #if !targetEnvironment(simulator)
        MPMusicPlayerController.systemMusicPlayer.skipToPreviousItem()
        #endif
    }

    func setSystemAppleMusicRepeat(_ repeatMode: RepeatMode) {
        #if !targetEnvironment(simulator)
        let mp = MPMusicPlayerController.systemMusicPlayer
        switch repeatMode {
        case .off: mp.repeatMode = .none
        case .all: mp.repeatMode = .all
        case .one: mp.repeatMode = .one
        }
        #endif
    }

    func setSystemAppleMusicShuffle(_ enabled: Bool) {
        #if !targetEnvironment(simulator)
        MPMusicPlayerController.systemMusicPlayer.shuffleMode = enabled ? .songs : .off
        #endif
    }

    func adoptSystemAppleMusicControl(snapshot: SystemMusicSnapshot? = nil) {
        stopDemoTimer()
        teardownAVPlayer()
        AudioBeatAnalyzer.shared.markLiveAudioInactive()
        mode = .systemAppleMusic
        if let snap = snapshot {
            currentTimeSec = snap.positionSec
            if snap.durationSec > 0 {
                durationSec = snap.durationSec
            }
            isPlaying = snap.isPlaying
            isClockAdvancing = snap.isPlaying
        }
    }

    /// 系统 Apple Music 起播/恢复播放后在 +0.35s 与 +0.95s 做两次轻量确认校时，消除起播缓冲导致的初始慢拍
    private func scheduleSystemPostStartReconcile() {
        #if !targetEnvironment(simulator)
        let gen = seekGeneration
        for delayMs in [350, 950] {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard let self,
                      self.mode == .systemAppleMusic,
                      self.appleMusicSyncEnabled,
                      self.isAppForeground,
                      self.seekGeneration == gen else { return }
                self.pollSystemAppleMusicOnce()
            }
        }
        #endif
    }

    /// 站内直接唤起系统 Apple Music 无损播放器播放指定曲目（优先本机资料库 MPMediaItem，其次 Apple Music Catalog storeID）
    func playAppleMusicTrack(
        storeId: String?,
        persistentId: String?,
        title: String,
        artist: String,
        durationSec fallbackDuration: Double
    ) async -> Bool {
        playbackSessionId &+= 1
        let sessionId = playbackSessionId

        if let systemMusicTransport {
            appleMusicAuthorized = await systemMusicTransport.authorize()
        } else {
            #if targetEnvironment(simulator)
            return false
            #else
            var authStatus = MPMediaLibrary.authorizationStatus()
            if authStatus == .notDetermined {
                authStatus = await withCheckedContinuation { cont in
                    MPMediaLibrary.requestAuthorization { status in
                        cont.resume(returning: status)
                    }
                }
            }
            appleMusicAuthorized = (authStatus == .authorized)
            #endif
        }
        guard sessionId == playbackSessionId, !Task.isCancelled else { return false }
        guard appleMusicAuthorized else { return false }

        stopDemoTimer()
        teardownAVPlayer()
        AudioBeatAnalyzer.shared.markLiveAudioInactive()

        let session: SystemMusicTransport.Session?
        if let systemMusicTransport {
            session = systemMusicTransport.enqueue(storeId, persistentId, title, artist)
        } else {
            #if targetEnvironment(simulator)
            return false
            #else
            session = enqueueSystemMusic(storeId: storeId, persistentId: persistentId, title: title, artist: artist)
            #endif
        }
        guard sessionId == playbackSessionId, !Task.isCancelled, let session else { return false }

        // 起播前设置 3.2 秒防回弹保护窗，防止系统切换期间轮询读到上一首旧曲目覆盖 UI
        systemSeekGuardUntil = 0
        systemPlayGuardTitle = title
        systemPlayGuardUntil = CACurrentMediaTime() + 3.2

        do {
            try await session.prepare()
            guard sessionId == playbackSessionId, !Task.isCancelled else { return false }
        } catch {
            guard sessionId == playbackSessionId, !Task.isCancelled else { return false }
            // 部分 iOS 版本对在线 storeID 队列偶发 prepareToPlay 报临时错误，但直接 play() 仍可正常起播；
            // 若仍无法进入播放/缓冲态再回退跨平台音源
            session.play()
            if let systemMusicTransport {
                await systemMusicTransport.compensationDelay()
            } else {
                try? await Task.sleep(for: .milliseconds(450))
            }
            guard sessionId == playbackSessionId, !Task.isCancelled else { return false }
            let state = session.playbackState()
            let currentTitle = (session.currentTitle() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let matchedNow = !currentTitle.isEmpty && (
                NativeLyricsMatcher.normalize(currentTitle) == NativeLyricsMatcher.normalize(title)
                    || NativeLyricsMatcher.textSimilarity(currentTitle, title) >= 0.65
            )
            guard state == .playing || matchedNow else {
                systemPlayGuardUntil = 0
                return false
            }
        }

        guard sessionId == playbackSessionId, !Task.isCancelled else { return false }
        session.play()
        mode = .systemAppleMusic
        durationSec = max(1, session.currentDuration() ?? fallbackDuration)
        currentTimeSec = 0
        isPlaying = true
        isClockAdvancing = true
        appleMusicSyncEnabled = true
        if systemMusicTransport == nil && isAppForeground {
            startSystemAppleMusicNotificationsIfNeeded()
            scheduleSystemAppleMusicTimer(interval: recommendedSystemPollInterval())
        }
        onTimeUpdate?(0, durationSec, true)
        onClockStateChanged?(0, durationSec, true, true)
        if systemMusicTransport == nil {
            scheduleSystemPostStartReconcile()
        }
        return true
    }

    #if !targetEnvironment(simulator)
    private func enqueueSystemMusic(
        storeId: String?, persistentId: String?, title: String, artist: String
    ) -> SystemMusicTransport.Session? {
        let player = MPMusicPlayerController.systemMusicPlayer
        if let item = findLocalMediaItem(persistentId: persistentId, title: title, artist: artist) {
            player.setQueue(with: MPMediaItemCollection(items: [item]))
        } else if let id = storeId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.isEmpty, id.allSatisfy(\.isNumber) {
            player.setQueue(with: [id])
        } else {
            return nil
        }
        return .init(prepare: { try await player.prepareToPlay() }, play: { player.play() },
                     playbackState: { player.playbackState }, currentTitle: { player.nowPlayingItem?.title },
                     currentDuration: { player.nowPlayingItem?.playbackDuration })
    }

    private func findLocalMediaItem(persistentId: String?, title: String, artist: String) -> MPMediaItem? {
        if let rawPid = persistentId {
            let pidToken = rawPid.split(separator: "|").first.map(String.init) ?? rawPid
            if let num = UInt64(pidToken), num != 0 {
                let query = MPMediaQuery.songs()
                query.addFilterPredicate(MPMediaPropertyPredicate(
                    value: NSNumber(value: num),
                    forProperty: MPMediaItemPropertyPersistentID
                ))
                if let hit = query.items?.first {
                    return hit
                }
            }
        }

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return nil }
        let query = MPMediaQuery.songs()
        query.addFilterPredicate(MPMediaPropertyPredicate(
            value: cleanTitle,
            forProperty: MPMediaItemPropertyTitle,
            comparisonType: .equalTo
        ))
        guard let items = query.items, !items.isEmpty else { return nil }
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanArtist.isEmpty { return items.first }
        if let exact = items.first(where: { item in
            let a = (item.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return NativeLyricsMatcher.normalize(a) == NativeLyricsMatcher.normalize(cleanArtist)
                || NativeLyricsMatcher.textSimilarity(a, cleanArtist) >= 0.55
        }) {
            return exact
        }
        return nil
    }
    #endif

    private func startSystemAppleMusicPolling() {
        guard isAppForeground else {
            stopSystemAppleMusicPolling()
            return
        }
        startSystemAppleMusicNotificationsIfNeeded()
        scheduleSystemAppleMusicTimer(interval: recommendedSystemPollInterval())
        pollSystemAppleMusicOnce()
    }

    private func startSystemAppleMusicNotificationsIfNeeded() {
        #if !targetEnvironment(simulator)
        guard !isObservingSystemNotifications else { return }
        isObservingSystemNotifications = true
        let mp = MPMusicPlayerController.systemMusicPlayer
        mp.beginGeneratingPlaybackNotifications()
        let nc = NotificationCenter.default
        systemNowPlayingObserver = nc.addObserver(
            forName: .MPMusicPlayerControllerNowPlayingItemDidChange,
            object: mp,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.appleMusicSyncEnabled, self.isAppForeground else { return }
                self.pollSystemAppleMusicOnce()
            }
        }
        systemPlaybackStateObserver = nc.addObserver(
            forName: .MPMusicPlayerControllerPlaybackStateDidChange,
            object: mp,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.appleMusicSyncEnabled, self.isAppForeground else { return }
                self.pollSystemAppleMusicOnce()
            }
        }
        #endif
    }

    private func stopSystemAppleMusicNotificationsIfNeeded() {
        if let obs = systemNowPlayingObserver {
            NotificationCenter.default.removeObserver(obs)
            systemNowPlayingObserver = nil
        }
        if let obs = systemPlaybackStateObserver {
            NotificationCenter.default.removeObserver(obs)
            systemPlaybackStateObserver = nil
        }
        #if !targetEnvironment(simulator)
        if isObservingSystemNotifications {
            isObservingSystemNotifications = false
            MPMusicPlayerController.systemMusicPlayer.endGeneratingPlaybackNotifications()
        }
        #endif
    }

    private func scheduleSystemAppleMusicTimer(interval: TimeInterval) {
        appleMusicPollTimer?.invalidate()
        appleMusicPollInterval = interval
        appleMusicPollTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollSystemAppleMusicOnce()
            }
        }
        appleMusicPollTimer?.tolerance = interval * 0.08
    }

    private func stopSystemAppleMusicPolling() {
        appleMusicPollTimer?.invalidate()
        appleMusicPollTimer = nil
        appleMusicPollInterval = 0
        stopSystemAppleMusicNotificationsIfNeeded()
    }

    private func pollSystemAppleMusicOnce() {
        #if !targetEnvironment(simulator)
        let mp = MPMusicPlayerController.systemMusicPlayer
        guard let item = mp.nowPlayingItem else { return }
        let playing = (mp.playbackState == .playing)
        let rawTitle = (item.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawArtist = (item.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawAlbum = (item.albumTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let title = rawTitle.isEmpty ? "未知歌曲" : rawTitle
        let artist = rawArtist.isEmpty ? "未知艺人" : rawArtist

        // 站内刚发起 Apple Music 点播切歌后的 3.2s 保护期内，忽略系统尚未切完前残留的上一首旧曲目快照
        let nowMono = CACurrentMediaTime()
        if nowMono < systemPlayGuardUntil && !systemPlayGuardTitle.isEmpty {
            let isTargetTrack = NativeLyricsMatcher.normalize(title) == NativeLyricsMatcher.normalize(systemPlayGuardTitle)
                || NativeLyricsMatcher.textSimilarity(title, systemPlayGuardTitle) >= 0.65
            if isTargetTrack {
                systemPlayGuardUntil = 0
            } else {
                return
            }
        }
        var pos = mp.currentPlaybackTime.isFinite ? max(0, mp.currentPlaybackTime) : 0
        let dur = item.playbackDuration.isFinite ? max(1, item.playbackDuration) : 0
        if playing {
            // 与 livePlaybackTimeSec 保持一致：补偿 MPMusicPlayerController XPC 跨进程读取微小延迟（~20ms）
            pos = dur > 0 ? min(dur, pos + 0.020) : (pos + 0.020)
        }
        let itemBpm = item.beatsPerMinute > 0 ? Double(item.beatsPerMinute) : 0
        // 非资料库 Apple Music 流媒体曲目 persistentID 可能为 0，组合标题/艺人/时长防漏切歌
        let rawPid = String(item.persistentID)
        let identity = "\(rawPid)|\(title)|\(artist)|\(Int(round(dur)))"
        var artImage: UIImage?
        if identity != lastSystemTrackIdentity {
            systemSeekGuardUntil = 0
            lastSystemTrackIdentity = identity
            lastSystemArtworkLoaded = false
            lastSystemArtworkRetryCount = 0
            artImage = item.artwork?.image(at: CGSize(width: 600, height: 600))
            if artImage != nil {
                lastSystemArtworkLoaded = true
            }
        } else {
            let now = CACurrentMediaTime()
            if now < systemSeekGuardUntil {
                let elapsed = playing ? max(0, now - systemSeekGuardStart) : 0
                let expected = min(dur > 0 ? dur : Double.greatestFiniteMagnitude, systemSeekTargetSec + elapsed)
                if abs(pos - expected) <= 1.2 {
                    systemSeekGuardUntil = 0
                } else {
                    pos = expected
                }
            }
            if !lastSystemArtworkLoaded && lastSystemArtworkRetryCount < 6 {
                lastSystemArtworkRetryCount += 1
                artImage = item.artwork?.image(at: CGSize(width: 600, height: 600))
                if artImage != nil {
                    lastSystemArtworkLoaded = true
                }
            }
        }
        if mode == .systemAppleMusic {
            currentTimeSec = pos
            durationSec = dur
            isPlaying = playing
            isClockAdvancing = playing
        }
        onSystemAppleMusicSnapshot?(SystemMusicSnapshot(
            hasSession: true,
            isPlaying: playing,
            persistentID: identity,
            title: title,
            artist: artist,
            album: rawAlbum,
            positionSec: pos,
            durationSec: dur,
            artwork: artImage,
            bpm: itemBpm
        ))
        #endif
    }

    // MARK: - Private Helpers

    private func startDemoTimer() {
        stopDemoTimer()
        demoTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateDemoClockNow()
            }
        }
        demoTimer?.tolerance = 0.04
    }

    private func stopDemoTimer() {
        demoTimer?.invalidate()
        demoTimer = nil
    }

    private func updateDemoClockNow() {
        guard mode == .demoClock, isPlaying else { return }
        let elapsed = CACurrentMediaTime() - demoAnchorTime
        let nextPos = demoAnchorPos + elapsed
        if nextPos >= durationSec {
            currentTimeSec = durationSec
            isPlaying = false
            isClockAdvancing = false
            stopDemoTimer()
            onTimeUpdate?(currentTimeSec, durationSec, false)
            onClockStateChanged?(currentTimeSec, durationSec, false, false)
            onTrackEnded?()
        } else {
            currentTimeSec = nextPos
            onTimeUpdate?(currentTimeSec, durationSec, true)
        }
    }

    /// 暴露给单测和通知回调复用：校验当前会话与 item 后再提交错误态，绝不触发正常播完切歌 (F21)
    func handleAVItemFailure(sessionGen: UInt64, item: AVPlayerItem?, message: String) {
        guard mode == .avPlayer,
              playbackSessionId == sessionGen,
              let item,
              currentAVItem === item else { return }
        if case .failed = playbackStatus { return }
        isPlaying = false
        isClockAdvancing = false
        playbackStatus = .failed(message)
        let live = livePlaybackTimeSec()
        currentTimeSec = live
        onTimeUpdate?(live, durationSec, false)
        onClockStateChanged?(live, durationSec, false, false)
        onPlaybackFailed?(message)
    }

    /// 暴露给单测和通知回调复用：校验当前会话与 item 身份，拦截旧曲迟到播完通知与失败 item 误跳下一首 (F21)
    func handleAVItemDidPlayToEnd(sessionGen: UInt64, item: AVPlayerItem?) {
        guard mode == .avPlayer,
              playbackSessionId == sessionGen,
              let item,
              currentAVItem === item,
              item.status != .failed else { return }
        if case .failed = playbackStatus { return }
        isClockAdvancing = false
        playbackStatus = .paused
        onTrackEnded?()
    }

    /// 供自动化测试读取当前 AVPlayer 会话代次与当前 item 引用，以注入迟到/失败事件 (F21)
    func debugCurrentAVSession() -> (sessionGen: UInt64, item: AVPlayerItem?) {
        (playbackSessionId, currentAVItem)
    }

    /// 供自动化测试观测远程变码率流是否已无感升级为精确帧表（本地完整缓存或按需 Range 帧切片）
    func debugPrecisionState() -> (isImpreciseRemote: Bool, localCacheURL: URL?, currentAssetURL: URL?) {
        let rawAssetURL = (currentAVItem?.asset as? AVURLAsset)?.url
        let logicalURL: URL?
        if let rawAssetURL, rawAssetURL.scheme == "glowstream", !isUsingFastSlicedStream {
            logicalURL = activeRemoteStreamURL
        } else {
            logicalURL = rawAssetURL
        }
        return (isUsingImpreciseRemoteStream, activeLocalPreciseURL, logicalURL)
    }

    /// 供自动化测试观测单流稀疏 Range 代理、帧切片与预热本地资产状态
    func debugRangeProxyState() -> (
        isFastSliced: Bool,
        streamTimeOffsetSec: Double,
        hasPreloadedLocal: Bool,
        playerIdentity: ObjectIdentifier?,
        rangeSession: SparseRangeAudioSession?
    ) {
        (
            isUsingFastSlicedStream,
            activeStreamTimeOffsetSec,
            preloadedLocalPrecise != nil,
            player.map(ObjectIdentifier.init),
            activeRangeSession
        )
    }

    private func teardownAVPlayer(keepStreamContext: Bool = false) {
        timeControlStatusObserver?.invalidate()
        timeControlStatusObserver = nil
        detachItemObserversOnly()
        if let token = timeObserverToken, let p = player {
            p.removeTimeObserver(token)
        }
        timeObserverToken = nil
        activeResourceLoader?.invalidate()
        activeResourceLoader = nil
        player?.pause()
        player = nil
        currentAVItem = nil

        if !keepStreamContext {
            pendingInitialSeek = nil
            pendingFastSeek = nil
            pendingSliceReadySeek = nil
            pendingUpgradeSeek = nil
            activeDownloadDelayTask?.cancel()
            activeDownloadDelayTask = nil
            activeUpgradeSeekTask?.cancel()
            activeUpgradeSeekTask = nil
            activeFastSeekTask?.cancel()
            activeFastSeekTask = nil
            preloadedLocalWarmTask?.cancel()
            preloadedLocalWarmTask = nil
            activeStreamDownloadTask?.cancel()
            activeStreamDownloadTask = nil
            if let rangeSession = activeRangeSession {
                activeRangeSession = nil
                Task { await rangeSession.invalidate() }
            }
            if let key = activeStreamCacheKey {
                let cache = streamCache
                Task { await cache.cancelDownload(forCacheKey: key) }
            }
            activeRemoteStreamURL = nil
            activeStreamHeaders = [:]
            activeStreamMIMEType = nil
            activeStreamCacheKey = nil
            activeStreamFileExt = "audio"
            activeLocalPreciseURL = nil
            preloadedLocalPrecise = nil
            activeStreamTimeOffsetSec = 0
            isUsingFastSlicedStream = false
            isUsingImpreciseRemoteStream = false
            didFallbackToDirectRemoteStream = false
            activeFallbackDurationSec = 0
            hasRetriedRemoteAfterLocalFailure = false
        }
    }
}

// MARK: - 远程无损/变码率音频渐进本地磁盘缓存（LRU 限容 + 魔数校验 + 跳转提优）

/// 配合 `AudioEngine` 实现「单流稀疏缓存 + 按需帧切片跳转 + 本地精确缓存」：
/// - 缓存目录升级为 `Caches/GlowAudioStreamCacheV2`，并在默认初始化时异步清理旧版 `v4.1` `GlowAudioStreamCache` 目录与残留 `.sparse` 碎片，
///   彻底杜绝旧版未做完整性校验的半截缓存被复用；
/// - 远程 FLAC / MP3 / M4A 流经单流稀疏分块落盘，全部补齐后零拷贝原子晋升为正式缓存；
/// - 重播、单曲循环或近期切回直接零流量命中本地 SSD 精确帧表。
actor AudioStreamCache {
    static let shared = AudioStreamCache()
    static let currentDirectoryName = "GlowAudioStreamCacheV2"
    static let legacyDirectoryName = "GlowAudioStreamCache"

    private let directory: URL
    private let session: URLSession
    private let maxTotalBytes: Int64
    private let maxEntries: Int

    nonisolated var networkSession: URLSession { session }
    nonisolated var sparseStagingDirectory: URL {
        directory.appendingPathComponent(".sparse", isDirectory: true)
    }

    private struct InFlightDownload {
        let transferID: UUID
        let epoch: UInt64
        var task: Task<URL?, Never>
        var urlTask: URLSessionDownloadTask?
    }
    private var inFlight: [String: InFlightDownload] = [:]
    private var cacheEpoch: UInt64 = 0

    init(
        directory: URL? = nil,
        session: URLSession? = nil,
        maxTotalBytes: Int64 = 250 * 1024 * 1024,
        maxEntries: Int = 12
    ) {
        let isDefaultDir = (directory == nil)
        let resolvedDir: URL
        let legacyDirToPurge: URL?
        if let directory {
            resolvedDir = directory
            legacyDirToPurge = nil
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            resolvedDir = caches.appendingPathComponent(Self.currentDirectoryName, isDirectory: true)
            legacyDirToPurge = caches.appendingPathComponent(Self.legacyDirectoryName, isDirectory: true)
        }
        self.directory = resolvedDir
        try? FileManager.default.createDirectory(at: resolvedDir, withIntermediateDirectories: true)

        if isDefaultDir {
            let sparseDir = resolvedDir.appendingPathComponent(".sparse", isDirectory: true)
            let cutoffDate = Date().addingTimeInterval(-2.0)
            Task.detached(priority: .utility) {
                let fm = FileManager.default
                // 一次性清除 v4.1 遗留的旧版未严格校验缓存目录，确保永不复用损坏半文件
                if let legacy = legacyDirToPurge, fm.fileExists(atPath: legacy.path) {
                    try? fm.removeItem(at: legacy)
                }
                // 仅清理启动前上次强退遗留的稀疏临时文件，绝不误删刚创建正在播放的新 .part 文件
                if let staleParts = try? fm.contentsOfDirectory(
                    at: sparseDir,
                    includingPropertiesForKeys: [.contentModificationDateKey]
                ) {
                    for part in staleParts {
                        let mtime = (try? part.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                        if mtime < cutoffDate {
                            try? fm.removeItem(at: part)
                        }
                    }
                }
            }
        }

        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 15
            cfg.timeoutIntervalForResource = 180
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            cfg.urlCache = nil
            // 禁止 HTTPCookieStorage 覆盖直连 CDN 显式注入的 Cookie 请求头，防止网易云/QQ 缓存下载 403
            cfg.httpShouldSetCookies = false
            cfg.httpCookieAcceptPolicy = .never
            cfg.waitsForConnectivity = false
            cfg.httpMaximumConnectionsPerHost = 2
            self.session = URLSession(configuration: cfg)
        }
        self.maxTotalBytes = max(16 * 1024 * 1024, maxTotalBytes)
        self.maxEntries = max(2, maxEntries)
    }

    nonisolated static func fileExtension(for url: URL, overrideMIMEType: String?) -> String {
        if let mime = overrideMIMEType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !mime.isEmpty {
            if mime.contains("flac") { return "flac" }
            if mime.contains("mpeg") || mime.contains("mp3") { return "mp3" }
            if mime.contains("mp4") || mime.contains("m4a") || mime.contains("aac") { return "m4a" }
            if mime.contains("ogg") { return "ogg" }
            if mime.contains("wav") { return "wav" }
        }
        let pathExt = url.pathExtension.lowercased()
        let known: Set<String> = ["flac", "mp3", "m4a", "mp4", "aac", "ogg", "wav", "caf", "aif", "aiff"]
        if known.contains(pathExt) {
            return pathExt
        }
        return "audio"
    }

    nonisolated func destinationURL(cacheKey: String, fileExtension: String) -> URL {
        let digest = SHA256.hash(data: Data(cacheKey.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        let safeExt = fileExtension.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return directory.appendingPathComponent("\(hex).\(safeExt.isEmpty ? "audio" : safeExt)")
    }

    /// 零等待同步查盘（仅检查文件存在且大小合法），供 `AudioEngine.loadStream` 首帧 0ms 判定缓存命中
    nonisolated func cachedFileURLIfPresent(cacheKey: String, fileExtension: String) -> URL? {
        let primary = destinationURL(cacheKey: cacheKey, fileExtension: fileExtension)
        var candidates: [URL] = [primary]
        let knownExts = ["flac", "mp3", "m4a", "ogg", "wav"]
        for ext in knownExts where ext != fileExtension.lowercased() {
            candidates.append(destinationURL(cacheKey: cacheKey, fileExtension: ext))
        }
        for dst in candidates {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: dst.path),
                  let size = attrs[.size] as? NSNumber,
                  size.int64Value >= 4096 else {
                continue
            }
            // 异步刷新 LRU 访问时间，绝不阻塞主线程起播
            Task.detached(priority: .utility) {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dst.path)
            }
            return dst
        }
        return nil
    }

    func promotePriority(forCacheKey cacheKey: String) {
        inFlight[cacheKey]?.urlTask?.priority = URLSessionTask.highPriority
    }

    func cancelDownload(forCacheKey cacheKey: String) {
        if let entry = inFlight.removeValue(forKey: cacheKey) {
            entry.urlTask?.cancel()
            entry.task.cancel()
        }
    }

    func remove(forCacheKey cacheKey: String) {
        cancelDownload(forCacheKey: cacheKey)
        let digest = SHA256.hash(data: Data(cacheKey.utf8))
        let prefix = digest.prefix(16).map { String(format: "%02x", $0) }.joined() + "."
        guard let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return
        }
        for file in items where file.lastPathComponent.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    func clearAll() {
        cacheEpoch &+= 1
        for (_, entry) in inFlight {
            entry.urlTask?.cancel()
            entry.task.cancel()
        }
        inFlight.removeAll()
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for file in items {
            try? FileManager.default.removeItem(at: file)
        }
    }

    func currentEpoch() -> UInt64 {
        cacheEpoch
    }

    /// 将单流稀疏缓存全部补齐的文件原子晋升为正式本地缓存（核验总字节数、上限与真实音频魔数）
    func commitCompletedSparseFile(
        at sparseURL: URL,
        cacheKey: String,
        resolvedExtension: String,
        expectedTotalBytes: Int64,
        expectedEpoch: UInt64? = nil
    ) -> URL? {
        if let expectedEpoch, expectedEpoch != cacheEpoch {
            return nil
        }
        let fm = FileManager.default
        let actualSize = (try? fm.attributesOfItem(atPath: sparseURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard expectedTotalBytes >= 4096,
              actualSize == expectedTotalBytes,
              actualSize <= maxTotalBytes,
              let sniffedExt = Self.sniffValidAudioExtension(at: sparseURL, expectedExtension: resolvedExtension) else {
            return nil
        }
        cancelDownload(forCacheKey: cacheKey)
        let dst = destinationURL(cacheKey: cacheKey, fileExtension: sniffedExt)
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            if fm.fileExists(atPath: dst.path) {
                try? fm.removeItem(at: dst)
            }
            try fm.moveItem(at: sparseURL, to: dst)
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: dst.path)
            evictLRUIfNeeded(protecting: dst)
            return dst
        } catch {
            return nil
        }
    }

    /// 解析标准 HTTP `Content-Range` 头（如 `bytes 0-326439/326440`），拒绝未知总长 `/*` 或非法范围
    nonisolated static func parseContentRange(_ header: String) -> (start: Int64, end: Int64, total: Int64)? {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let body = trimmed.dropFirst(6).trimmingCharacters(in: .whitespacesAndNewlines)
        let slashParts = body.split(separator: "/", maxSplits: 1)
        guard slashParts.count == 2,
              let total = Int64(slashParts[1].trimmingCharacters(in: .whitespaces)),
              total > 0 else { return nil }
        let dashParts = slashParts[0].split(separator: "-", maxSplits: 1)
        guard dashParts.count == 2,
              let start = Int64(dashParts[0].trimmingCharacters(in: .whitespaces)),
              let end = Int64(dashParts[1].trimmingCharacters(in: .whitespaces)),
              start >= 0, end >= start, end < total else { return nil }
        return (start, end, total)
    }

    /// 严格核验整文件缓存 HTTP 完整性：
    /// - 200：若声明了有效 Content-Length，实收文件体积必须精确相等（拦截中途截断）；
    /// - 206：必须携带覆盖 `0-(total-1)/total` 的完整 Content-Range 且实收体积等于 `total`（严防半文件被当成完整缓存提交）。
    nonisolated static func validateCompleteHTTPResponse(_ http: HTTPURLResponse, fileSize: Int64) -> Bool {
        guard fileSize >= 4096 else { return false }
        switch http.statusCode {
        case 200:
            if http.expectedContentLength > 0 && fileSize != http.expectedContentLength {
                return false
            }
            return true
        case 206:
            guard let cr = http.value(forHTTPHeaderField: "Content-Range"),
                  let parsed = parseContentRange(cr) else {
                return false
            }
            return parsed.start == 0 && parsed.end == parsed.total - 1 && fileSize == parsed.total
        default:
            return false
        }
    }

    func downloadToCache(
        url: URL,
        httpHeaders: [String: String],
        cacheKey: String,
        fileExtension: String,
        highPriority: Bool
    ) async -> URL? {
        if let hit = cachedFileURLIfPresent(cacheKey: cacheKey, fileExtension: fileExtension) {
            return hit
        }
        if let existing = inFlight[cacheKey] {
            if highPriority {
                existing.urlTask?.priority = URLSessionTask.highPriority
            }
            return await existing.task.value
        }

        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        for (k, v) in httpHeaders {
            req.setValue(v, forHTTPHeaderField: k)
        }

        let capturedSession = session
        let capturedDir = directory
        let priority: Float = highPriority ? URLSessionTask.highPriority : URLSessionTask.lowPriority
        let transferID = UUID()
        let capturedEpoch = cacheEpoch

        let downloadTask = Task<URL?, Never> { [weak self] in
            let stagedResult: (staging: URL, resolvedExt: String)? = await withCheckedContinuation { cont in
                let dl = capturedSession.downloadTask(with: req) { [weak self] location, response, error in
                    guard error == nil, let location else {
                        #if DEBUG
                        NSLog("[AudioStreamCache] download error host=%@ err=%@", url.host ?? "-", error?.localizedDescription ?? "no-location")
                        #endif
                        cont.resume(returning: nil)
                        return
                    }
                    let fileSize = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? NSNumber)?.int64Value ?? 0
                    if let http = response as? HTTPURLResponse {
                        guard Self.validateCompleteHTTPResponse(http, fileSize: fileSize) else {
                            #if DEBUG
                            NSLog("[AudioStreamCache] rejected incomplete http=%d bytes=%lld range=%@ host=%@",
                                  http.statusCode,
                                  fileSize,
                                  http.value(forHTTPHeaderField: "Content-Range") ?? "-",
                                  url.host ?? "-")
                            #endif
                            cont.resume(returning: nil)
                            return
                        }
                        // 仅拦截明确的文本错误页，不误杀部分返回 text/plain 或 octet-stream 的音乐 CDN
                        if let ct = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
                           (ct.contains("text/html") || ct.contains("application/json") || ct.contains("text/xml") || ct.contains("application/xml")) {
                            #if DEBUG
                            NSLog("[AudioStreamCache] rejected content-type=%@ host=%@", ct, url.host ?? "-")
                            #endif
                            cont.resume(returning: nil)
                            return
                        }
                    }
                    guard let sniffedExt = Self.sniffValidAudioExtension(at: location, expectedExtension: fileExtension) else {
                        #if DEBUG
                        NSLog("[AudioStreamCache] rejected magic-bytes ext=%@ host=%@", fileExtension, url.host ?? "-")
                        #endif
                        cont.resume(returning: nil)
                        return
                    }
                    let staging = capturedDir.appendingPathComponent(".\(UUID().uuidString).tmp")
                    do {
                        try FileManager.default.createDirectory(at: capturedDir, withIntermediateDirectories: true)
                        try FileManager.default.moveItem(at: location, to: staging)
                        cont.resume(returning: (staging, sniffedExt))
                    } catch {
                        try? FileManager.default.removeItem(at: staging)
                        cont.resume(returning: nil)
                    }
                    _ = self
                }
                dl.priority = priority
                Task { await self?.bindURLTask(dl, forCacheKey: cacheKey, transferID: transferID, epoch: capturedEpoch) }
                dl.resume()
            }

            guard let staged = stagedResult else {
                await self?.finishInFlight(cacheKey: cacheKey, transferID: transferID)
                return nil
            }
            let finalDst = self?.destinationURL(cacheKey: cacheKey, fileExtension: staged.resolvedExt)
                ?? capturedDir.appendingPathComponent("\(UUID().uuidString).\(staged.resolvedExt)")
            let committed = await self?.commitStagedFile(
                staged.staging,
                to: finalDst,
                cacheKey: cacheKey,
                transferID: transferID,
                epoch: capturedEpoch
            )
            return committed
        }

        inFlight[cacheKey] = InFlightDownload(transferID: transferID, epoch: capturedEpoch, task: downloadTask, urlTask: nil)
        return await downloadTask.value
    }

    private func bindURLTask(
        _ urlTask: URLSessionDownloadTask,
        forCacheKey cacheKey: String,
        transferID: UUID,
        epoch: UInt64
    ) {
        if cacheEpoch == epoch,
           var entry = inFlight[cacheKey],
           entry.transferID == transferID {
            entry.urlTask = urlTask
            inFlight[cacheKey] = entry
        } else if urlTask.state == .running || urlTask.state == .suspended {
            // 绑定前已被切歌取消、换号清缓存或被同键新任务顶替，立即终止旧底层下载
            urlTask.cancel()
        }
    }

    private func finishInFlight(cacheKey: String, transferID: UUID) {
        if inFlight[cacheKey]?.transferID == transferID {
            inFlight.removeValue(forKey: cacheKey)
        }
    }

    private func commitStagedFile(
        _ staging: URL,
        to dst: URL,
        cacheKey: String,
        transferID: UUID,
        epoch: UInt64
    ) -> URL? {
        let fm = FileManager.default
        // 严格核验任务身份与缓存代次：切歌取消、换号清库或同键新任务接手后，绝不得删改新登记或提交过期临时文件
        guard cacheEpoch == epoch,
              inFlight[cacheKey]?.transferID == transferID else {
            try? fm.removeItem(at: staging)
            return nil
        }
        defer {
            if inFlight[cacheKey]?.transferID == transferID {
                inFlight.removeValue(forKey: cacheKey)
            }
        }
        // 单文件超出总缓存上限时拒绝落盘，避免破坏容量预算
        let stagedSize = (try? fm.attributesOfItem(atPath: staging.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard stagedSize >= 4096, stagedSize <= maxTotalBytes else {
            try? fm.removeItem(at: staging)
            return nil
        }
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            if fm.fileExists(atPath: dst.path) {
                try? fm.removeItem(at: dst)
            }
            try fm.moveItem(at: staging, to: dst)
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: dst.path)
            evictLRUIfNeeded(protecting: dst)
            return dst
        } catch {
            try? fm.removeItem(at: staging)
            return nil
        }
    }

    private func evictLRUIfNeeded(protecting protectedURL: URL) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        struct Entry {
            var url: URL
            var size: Int64
            var mtime: Date
        }
        var entries: [Entry] = []
        var total: Int64 = 0
        for u in urls {
            let vals = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let sz = Int64(vals?.fileSize ?? 0)
            let mt = vals?.contentModificationDate ?? .distantPast
            entries.append(Entry(url: u, size: sz, mtime: mt))
            total += sz
        }
        entries.sort { $0.mtime < $1.mtime }

        var remainingCount = entries.count
        for e in entries {
            if total <= maxTotalBytes && remainingCount <= maxEntries { break }
            if e.url.standardizedFileURL == protectedURL.standardizedFileURL { continue }
            do {
                try fm.removeItem(at: e.url)
                total -= e.size
                remainingCount -= 1
            } catch {
                // 删除失败时不核减已用量，确保预算统计准确
            }
        }
    }

    /// 校验落盘临时文件的音频体积与头部魔数，严防 CDN 返回 HTML/JSON 错误页污染本地缓存
    nonisolated static func validateAudioFile(at url: URL, expectedExtension: String) -> Bool {
        sniffValidAudioExtension(at: url, expectedExtension: expectedExtension) != nil
    }

    /// 扫描内存头部字节（前 512B）识别真实音频容器后缀，供单流稀疏 Range 首包与落盘文件共用
    nonisolated static func sniffValidAudioExtension(
        fromHeaderBytes bytes: [UInt8],
        expectedExtension: String,
        id3PayloadSniffer: ((UInt64) -> [UInt8]?)? = nil
    ) -> String? {
        guard bytes.count >= 8 else { return nil }
        // 拒绝明显文本错误响应（HTML / XML / JSON）
        if let ascii = String(bytes: bytes.prefix(24), encoding: .ascii)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if ascii.hasPrefix("<!doc") || ascii.hasPrefix("<html") || ascii.hasPrefix("<?xml") || ascii.hasPrefix("{") {
                return nil
            }
        }

        let expected = expectedExtension.lowercased()
        if bytes[0] == 0x66 && bytes[1] == 0x4C && bytes[2] == 0x61 && bytes[3] == 0x43 { // "fLaC"
            return "flac"
        }
        if bytes[4] == 0x66 && bytes[5] == 0x74 && bytes[6] == 0x79 && bytes[7] == 0x70 { // ISO BMFF "ftyp" (M4A/MP4)
            return "m4a"
        }
        if bytes[0] == 0x4F && bytes[1] == 0x67 && bytes[2] == 0x67 && bytes[3] == 0x53 { // "OggS"
            return "ogg"
        }
        if bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46 { // "RIFF"
            return expected == "mp3" ? "mp3" : "wav"
        }
        if bytes[0] == 0x49 && bytes[1] == 0x44 && bytes[2] == 0x33 { // "ID3"
            if bytes.count >= 10 {
                let tagSize = (UInt64(bytes[6] & 0x7F) << 21)
                    | (UInt64(bytes[7] & 0x7F) << 14)
                    | (UInt64(bytes[8] & 0x7F) << 7)
                    | UInt64(bytes[9] & 0x7F)
                let hasFooter = (bytes[5] & 0x10) != 0
                let payloadOffset = 10 + tagSize + (hasFooter ? 10 : 0)
                if payloadOffset + 4 <= UInt64(bytes.count) {
                    let off = Int(payloadOffset)
                    if bytes[off] == 0x66 && bytes[off + 1] == 0x4C && bytes[off + 2] == 0x61 && bytes[off + 3] == 0x43 {
                        return "flac"
                    }
                } else if let body = id3PayloadSniffer?(payloadOffset), body.count >= 4 {
                    if body[0] == 0x66 && body[1] == 0x4C && body[2] == 0x61 && body[3] == 0x43 {
                        return "flac"
                    }
                }
            }
            return (expected == "flac" || expected == "mp3") ? expected : "mp3"
        }

        // 兼容带前导零填充或元数据偏移的裸 MPEG 帧同步头（0xFF 0xE0 掩码且非保留 layer/bitrate）以及 ADTS AAC（0xFF 0xF0/0xF8）
        for i in 0..<(bytes.count - 3) {
            if bytes[i] == 0xFF && (bytes[i + 1] & 0xE0) == 0xE0 {
                let layer = (bytes[i + 1] >> 1) & 0x03
                let bitrateIdx = (bytes[i + 2] >> 4) & 0x0F
                if layer != 0 && bitrateIdx != 0x0F {
                    return "mp3"
                }
                if (bytes[i + 1] & 0xF6) == 0xF0 {
                    return "aac"
                }
            }
        }

        if expected == "flac" || expected == "mp3" || expected == "ogg" {
            return nil
        }
        return expected.isEmpty ? "audio" : expected
    }

    /// 扫描文件前 512 字节识别真实音频容器后缀（兼容前导 0 填充 MP3、带 ID3 头的 FLAC/MP3 及 MP4 封装），拒绝 HTML/XML/JSON 误页
    nonisolated static func sniffValidAudioExtension(at url: URL, expectedExtension: String) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber,
              size.int64Value >= 4096,
              let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 512), header.count >= 8 else {
            return nil
        }
        let bytes = [UInt8](header)
        let totalBytes = UInt64(size.int64Value)
        return sniffValidAudioExtension(fromHeaderBytes: bytes, expectedExtension: expectedExtension) { payloadOffset in
            guard payloadOffset < totalBytes,
                  (try? handle.seek(toOffset: payloadOffset)) != nil,
                  let body = try? handle.read(upToCount: 16), body.count >= 4 else {
                return nil
            }
            return [UInt8](body)
        }
    }
}
