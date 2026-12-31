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

    // 远程变码率流（FLAC / VBR MP3 / OGG）渐进缓存与跳转精确升级上下文
    private var activeRemoteStreamURL: URL?
    private var activeStreamHeaders: [String: String] = [:]
    private var activeStreamMIMEType: String?
    private var activeStreamCacheKey: String?
    private var activeStreamFileExt: String = "audio"
    private var activeLocalPreciseURL: URL?
    private var activeDownloadDelayTask: Task<Void, Never>?
    private var activeStreamDownloadTask: Task<URL?, Never>?
    private var activeUpgradeSeekTask: Task<Void, Never>?
    private var isUsingImpreciseRemoteStream: Bool = false
    private var activeFallbackDurationSec: Double = 0
    private var hasRetriedRemoteAfterLocalFailure: Bool = false
    private var pendingInitialSeek: (targetSec: Double, seekGen: Int, completion: (Double) -> Void)?
    private var pendingUpgradeSeek: (targetSec: Double, seekGen: Int, completion: (Double) -> Void)?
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
        activeStreamDownloadTask?.cancel()
        timeControlStatusObserver?.invalidate()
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
            return raw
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

        let initialSeekTuple: (targetSec: Double, seekGen: Int, completion: (Double) -> Void)? = clampedInitialSeek.map { sec in
            isSeekingAVPlayer = true
            let gen = self.seekGeneration
            return (sec, gen, { _ in })
        }

        // 命中本地磁盘精确缓存（重播 / 单曲循环 / 近期切回）：0ms 零流量直连 SSD 精确帧表，首声即 0.00s 全精确
        if needsUpgrade,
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

        // 冷启动或点词直达某秒且为远程变码率流（FLAC/MP3/OGG）：直接高优拉取精确索引落位，避免先从 0:00 误出声
        if needsUpgrade, let pendingSeek = initialSeekTuple {
            #if DEBUG
            NSLog("[AudioEngine] loadStream cold-initial-seek host=%@ target=%.2f", url.host ?? "-", pendingSeek.targetSec)
            #endif
            activeLocalPreciseURL = nil
            isUsingImpreciseRemoteStream = true
            pendingUpgradeSeek = pendingSeek
            onTimeUpdate?(pendingSeek.targetSec, durationSec, isPlaying)
            onClockStateChanged?(pendingSeek.targetSec, durationSec, false, true)
            startPreciseSeekUpgradeTask(remoteURL: url, sessionGen: sessionGen)
            return
        }

        // 未命中缓存：远程 HTTP 流立即以边下边播模式极速出声，待真实出声推进后再异步缓存完整文件以备精确跳转
        #if DEBUG
        NSLog("[AudioEngine] loadStream progressive host=%@ ext=%@ needsUpgrade=%@", url.host ?? "-", fileExt, needsUpgrade ? "Y" : "N")
        #endif
        activeLocalPreciseURL = nil
        isUsingImpreciseRemoteStream = needsUpgrade
        mountAVPlayer(
            url: url,
            preferPrecise: url.isFileURL,
            httpHeaders: httpHeaders,
            overrideMIMEType: overrideMIMEType,
            autoPlay: autoPlay,
            sessionGen: sessionGen,
            initialSeek: initialSeekTuple
        )

        if needsUpgrade {
            // 仅在播放器未自动播放或弱网久未起播时作为 2.5s 保底调度；正常播歌优先在 timeControlStatus == .playing 后启动，零首声带宽竞争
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

    private func startPreciseSeekUpgradeTask(remoteURL: URL, sessionGen: UInt64) {
        activeUpgradeSeekTask?.cancel()
        activeUpgradeSeekTask = Task { @MainActor [weak self] in
            guard let self else { return }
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
            guard let localURL else { return nil }
            await MainActor.run { [weak self] in
                guard let self,
                      self.mode == .avPlayer,
                      self.playbackSessionId == sessionGen else { return }
                self.activeLocalPreciseURL = localURL
                // 静默用本地精确帧表校准总时长（修正 VBR MP3 无 Xing 头时长误差），绝不打断正在播放的音频
                self.refreshExactDurationSilently(from: localURL, sessionGen: sessionGen)
            }
            return localURL
        }
        activeStreamDownloadTask = task
        return task
    }

    private func refreshExactDurationSilently(from localURL: URL, sessionGen: UInt64) {
        Task(priority: .utility) { [weak self] in
            let asset = AVURLAsset(url: localURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            guard let cmDur = try? await asset.load(.duration) else { return }
            let sec = cmDur.seconds
            guard sec.isFinite, sec > 1.0 else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.mode == .avPlayer,
                      self.playbackSessionId == sessionGen else { return }
                if abs(self.durationSec - sec) > 0.25 {
                    self.durationSec = sec
                    let live = self.livePlaybackTimeSec()
                    self.onTimeUpdate?(live, sec, self.isPlaying)
                }
            }
        }
    }

    /// 精确帧表挂载入口：在创建 `AVPlayerItem` 与执行 `avPlayer.seek` 之前显式等待 `asset.load(.duration)` 与 `.audio` 轨完成，
    /// 确保底层 `FigFormatReader` 已完整建好帧偏移索引（同时同步挂载节拍 Tap，杜绝跳转中途二次重建管线）
    private func preloadAndMountPreciseAVPlayer(
        url: URL,
        httpHeaders: [String: String],
        overrideMIMEType: String?,
        sessionGen: UInt64
    ) async {
        let options = Self.streamingAssetOptions(
            for: url,
            httpHeaders: httpHeaders,
            overrideMIMEType: overrideMIMEType,
            preferPreciseTiming: true
        )
        let asset = AVURLAsset(url: url, options: options)
        let loadedDur = try? await asset.load(.duration)
        let loadedTracks = try? await asset.loadTracks(withMediaType: .audio)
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
        self.mountAVPlayer(
            preloadedAsset: asset,
            preloadedAudioTrack: loadedTracks?.first,
            url: url,
            preferPrecise: true,
            httpHeaders: httpHeaders,
            overrideMIMEType: overrideMIMEType,
            autoPlay: seekToApply == nil ? self.isPlaying : false,
            sessionGen: sessionGen,
            initialSeek: seekToApply
        )
    }

    private func mountAVPlayer(
        preloadedAsset: AVURLAsset? = nil,
        preloadedAudioTrack: AVAssetTrack? = nil,
        url: URL,
        preferPrecise: Bool,
        httpHeaders: [String: String],
        overrideMIMEType: String?,
        autoPlay: Bool,
        sessionGen: UInt64,
        initialSeek: (targetSec: Double, seekGen: Int, completion: (Double) -> Void)?
    ) {
        teardownAVPlayer(keepStreamContext: true)
        pendingInitialSeek = initialSeek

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
        // 仅在边下边播（preferPrecise == false）远程流上启用 3s 轻量前瞻缓冲；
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
        AudioBeatAnalyzer.shared.attachTap(to: item, preloadedAudioTrack: preloadedAudioTrack)
        let avPlayer = AVPlayer(playerItem: item)
        // 保持 AVPlayer 满电平 1.0，交由系统硬件音量统一控制（与 Apple Music / 实体音量键完全对齐，避免双重衰减）
        avPlayer.volume = 1.0
        avPlayer.automaticallyWaitsToMinimizeStalling = true
        self.player = avPlayer
        self.currentAVItem = item

        // 监听 AVPlayerItem.status：既处理失败恢复（缓存损坏回退远程精确流），也在就绪瞬间执行挂起的精确跳转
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
                    let rawDur = observedItem.duration.seconds
                    if let safeDur = Self.sanitizedReportedDuration(
                        reported: rawDur,
                        fallback: self.activeFallbackDurationSec,
                        isImpreciseRemote: self.isUsingImpreciseRemoteStream
                    ) {
                        self.durationSec = safeDur
                    }
                    if let pending = self.pendingInitialSeek {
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
                    // 若本地缓存文件损坏导致打开失败，自动删掉坏缓存并无感回退至远程精确流重试一次
                    if url.isFileURL,
                       !self.hasRetriedRemoteAfterLocalFailure,
                       let remoteURL = self.activeRemoteStreamURL,
                       !remoteURL.isFileURL {
                        self.hasRetriedRemoteAfterLocalFailure = true
                        self.activeLocalPreciseURL = nil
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
                    let msg = observedItem.error?.localizedDescription ?? "音频流加载失败"
                    self.handleAVItemFailure(sessionGen: sessionGen, item: item, message: msg)
                default:
                    break
                }
            }
        }

        // 实时 KVO 监听真实出声状态（.playing / .waitingToPlayAtSpecifiedRate / .paused）
        timeControlStatusObserver = avPlayer.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self, weak item] observedPlayer, _ in
            Task { @MainActor in
                guard let self,
                      self.mode == .avPlayer,
                      self.playbackSessionId == sessionGen,
                      self.player === observedPlayer,
                      self.currentAVItem === item else { return }
                if let itemDur = observedPlayer.currentItem?.duration.seconds,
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
                    // 确认首声真正进入稳态推进后再启动后台整曲缓存，彻底避免与 AVPlayer 首包抢占弱网带宽
                    if self.isUsingImpreciseRemoteStream && self.activeStreamDownloadTask == nil {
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
        timeObserverToken = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self, weak avPlayer, weak item] _ in
            Task { @MainActor in
                guard let self,
                      self.mode == .avPlayer,
                      self.playbackSessionId == sessionGen,
                      self.player === avPlayer,
                      self.currentAVItem === item,
                      let avPlayer else { return }
                if let itemDur = avPlayer.currentItem?.duration.seconds,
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
                self?.handleAVItemFailure(sessionGen: sessionGen, item: item, message: msg)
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

        if initialSeek == nil {
            // 首次加载时把歌词舞台锚定在 0.000s 暂停待命，等 KVO 确认 .playing 再开跑
            onTimeUpdate?(0, durationSec, isPlaying)
            onClockStateChanged?(0, durationSec, false, true)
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
        completion: @escaping (Double) -> Void
    ) {
        let clamped = max(0, min(durationSec > 0 ? durationSec : targetSec, targetSec))
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        // 本地精确帧表或自索引容器（M4A/WAV）采用 .zero 零容差精确落点，彻底消除逐字歌词半拍偏差
        let tol: CMTime = isUsingImpreciseRemoteStream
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
                if let itemDur = avPlayer.currentItem?.duration.seconds, itemDur.isFinite, itemDur > 1 {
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
            // 正在执行精确跳转升级或挂起初始跳转时，不提前触发 0:00 起播，待 seek 完成回调自动续播
            if !isSeekingAVPlayer && pendingInitialSeek == nil && pendingUpgradeSeek == nil {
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

            // 1. 远程变码率流（FLAC / MP3 / OGG）尚处于边下边播（PreferPrecise = false）阶段：
            //    在替代的精确 AVPlayerItem 预加载就绪前保留现役播放器（仅暂停并收缩其前瞻缓冲让出带宽，绝不提前销毁清空），
            //    状态明确切为 .loading；精确索引就绪后原子切换并以 .zero 精确落位至最新目标时间
            if isUsingImpreciseRemoteStream, let remoteURL = activeRemoteStreamURL {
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

            // 2. 已在精确升级 / 缓存预加载 / 挂载中：直接覆盖最新目标点，零重复重建且绝不丢弃跳转
            if pendingUpgradeSeek != nil || (player == nil && activeUpgradeSeekTask != nil) {
                pendingUpgradeSeek = (clamped, gen, completion)
                return
            }
            if pendingInitialSeek != nil {
                pendingInitialSeek = (clamped, gen, completion)
                return
            }

            // 3. 常规精确快路径（本地缓存文件 / 已升级精确流 / M4A / WAV）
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

    /// 供自动化测试观测远程变码率流是否已无感升级为本地精确帧表
    func debugPrecisionState() -> (isImpreciseRemote: Bool, localCacheURL: URL?, currentAssetURL: URL?) {
        (isUsingImpreciseRemoteStream, activeLocalPreciseURL, (currentAVItem?.asset as? AVURLAsset)?.url)
    }

    private func teardownAVPlayer(keepStreamContext: Bool = false) {
        timeControlStatusObserver?.invalidate()
        timeControlStatusObserver = nil
        itemStatusObserver?.invalidate()
        itemStatusObserver = nil
        if let token = timeObserverToken, let p = player {
            p.removeTimeObserver(token)
        }
        timeObserverToken = nil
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
        player?.pause()
        player = nil
        currentAVItem = nil

        if !keepStreamContext {
            pendingInitialSeek = nil
            pendingUpgradeSeek = nil
            activeDownloadDelayTask?.cancel()
            activeDownloadDelayTask = nil
            activeUpgradeSeekTask?.cancel()
            activeUpgradeSeekTask = nil
            activeStreamDownloadTask?.cancel()
            activeStreamDownloadTask = nil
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
            isUsingImpreciseRemoteStream = false
            activeFallbackDurationSec = 0
            hasRetriedRemoteAfterLocalFailure = false
        }
    }
}

// MARK: - 远程无损/变码率音频渐进本地磁盘缓存（LRU 限容 + 魔数校验 + 跳转提优）

/// 配合 `AudioEngine` 实现「点开即边下边播 + 任意跳转 0.00s 精确对齐」：
/// - 首播远程 FLAC / MP3 时立即流式出声，同时后台静默落盘至 `Caches/GlowAudioStreamCache`；
/// - 首次点击歌词或拖动进度条时原子切至本地 SSD `PreferPrecise = true` 帧表（~25ms），彻底根除 FLAC / VBR MP3 10–24s 跳转错位；
/// - 再次播放或单曲循环直接零流量命中本地缓存。
actor AudioStreamCache {
    static let shared = AudioStreamCache()

    private let directory: URL
    private let session: URLSession
    private let maxTotalBytes: Int64
    private let maxEntries: Int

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
        if let directory {
            self.directory = directory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.directory = caches.appendingPathComponent("GlowAudioStreamCache", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)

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
        guard let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return
        }
        for file in items {
            try? FileManager.default.removeItem(at: file)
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
            // 穿透 ID3v2 标签头（含大尺寸封面）探查真实底层编码，准确区分 ID3+FLAC 与 ID3+MP3
            if bytes.count >= 10 {
                let tagSize = (UInt64(bytes[6] & 0x7F) << 21)
                    | (UInt64(bytes[7] & 0x7F) << 14)
                    | (UInt64(bytes[8] & 0x7F) << 7)
                    | UInt64(bytes[9] & 0x7F)
                let hasFooter = (bytes[5] & 0x10) != 0
                let payloadOffset = 10 + tagSize + (hasFooter ? 10 : 0)
                if payloadOffset < UInt64(size.int64Value),
                   (try? handle.seek(toOffset: payloadOffset)) != nil,
                   let body = try? handle.read(upToCount: 16), body.count >= 4 {
                    let b = [UInt8](body)
                    if b[0] == 0x66 && b[1] == 0x4C && b[2] == 0x61 && b[3] == 0x43 { // "fLaC"
                        return "flac"
                    }
                }
            }
            return (expected == "flac" || expected == "mp3") ? expected : "mp3"
        }

        // 兼容带前导零填充或元数据偏移的裸 MPEG 帧同步头（0xFF 0xE0 掩码且非保留 layer/bitrate）
        for i in 0..<(bytes.count - 3) {
            if bytes[i] == 0xFF && (bytes[i + 1] & 0xE0) == 0xE0 {
                let layer = (bytes[i + 1] >> 1) & 0x03
                let bitrateIdx = (bytes[i + 2] >> 4) & 0x0F
                if layer != 0 && bitrateIdx != 0x0F {
                    return "mp3"
                }
            }
        }

        if expected == "flac" || expected == "mp3" || expected == "ogg" {
            return nil
        }
        return expected.isEmpty ? "audio" : expected
    }
}
