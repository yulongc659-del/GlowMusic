import AVFoundation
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

    init(systemMusicTransport: SystemMusicTransport? = nil) {
        self.systemMusicTransport = systemMusicTransport
        configureAudioSession()
        configureRemoteCommands()
        observeInterruptions()
    }

    deinit {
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
            return durationSec > 0 ? min(raw, durationSec) : raw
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

    /// 远程 HTTP 音频流禁用全量预扫（`PreferPreciseDuration = false`），避免 30–50 MB 无损 FLAC/MP3 在首声前扫描整首文件；
    /// 仅本地磁盘文件开启精确预扫（SSD 毫秒级无阻塞）
    nonisolated static func streamingAssetOptions(
        for url: URL,
        httpHeaders: [String: String] = [:],
        overrideMIMEType: String? = nil
    ) -> [String: Any] {
        var options: [String: Any] = [AVURLAssetPreferPreciseDurationAndTimingKey: url.isFileURL]
        if !httpHeaders.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = httpHeaders
        }
        if let mime = overrideMIMEType, !mime.isEmpty {
            options[AVURLAssetOverrideMIMETypeKey] = mime
        }
        return options
    }

    /// 远程流采用 3.0s 轻量前瞻缓冲，首包即出声并持续后台流式加载后续内容
    nonisolated static func recommendedForwardBufferDuration(for url: URL) -> TimeInterval {
        url.isFileURL ? 0 : 3.0
    }

    func loadStream(
        url: URL,
        fallbackDurationSec: Double,
        autoPlay: Bool = true,
        httpHeaders: [String: String] = [:],
        overrideMIMEType: String? = nil
    ) {
        playbackSessionId &+= 1
        seekGeneration &+= 1
        isSeekingAVPlayer = false
        stopDemoTimer()
        teardownAVPlayer()
        AudioBeatAnalyzer.shared.markLiveAudioInactive()
        AudioBeatAnalyzer.shared.setTrackMetadata(bpm: 0)
        ensureAudioSessionActive()
        mode = .avPlayer
        durationSec = max(1.0, fallbackDurationSec)
        currentTimeSec = 0
        isPlaying = autoPlay
        // 关键：在 AVPlayer 真正进入 timeControlStatus == .playing 之前绝不让歌词时钟抢跑
        isClockAdvancing = false
        playbackStatus = autoPlay ? .loading : .paused

        // 远程 HTTP 流关闭全量预扫 + 轻量前瞻缓冲（3s），点开即边播边下载，同时为直连 CDN 注入 Referer/Cookie 与精准 MIME
        let options = Self.streamingAssetOptions(for: url, httpHeaders: httpHeaders, overrideMIMEType: overrideMIMEType)
        let asset = AVURLAsset(url: url, options: options)
        let item = AVPlayerItem(asset: asset)
        let bufferSec = Self.recommendedForwardBufferDuration(for: url)
        if bufferSec > 0 {
            item.preferredForwardBufferDuration = bufferSec
        }
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = false
        AudioBeatAnalyzer.shared.attachTap(to: item)
        let avPlayer = AVPlayer(playerItem: item)
        // 保持 AVPlayer 满电平 1.0，交由系统硬件音量统一控制（与 Apple Music / 实体音量键完全对齐，避免双重衰减）
        avPlayer.volume = 1.0
        avPlayer.automaticallyWaitsToMinimizeStalling = true
        self.player = avPlayer
        self.currentAVItem = item
        let sessionGen = self.playbackSessionId

        // 监听 AVPlayerItem.status 失败分支，确保损坏/403/断网直链明确报错而非静默停成“假暂停” (F21)
        itemStatusObserver = item.observe(\.status, options: [.new]) { [weak self, weak avPlayer, weak item] observedItem, _ in
            Task { @MainActor in
                guard let self,
                      self.mode == .avPlayer,
                      self.playbackSessionId == sessionGen,
                      self.player === avPlayer,
                      self.currentAVItem === item,
                      observedItem.status == .failed else { return }
                let msg = observedItem.error?.localizedDescription ?? "音频流加载失败"
                self.handleAVItemFailure(sessionGen: sessionGen, item: item, message: msg)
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
                if let itemDur = observedPlayer.currentItem?.duration.seconds, itemDur.isFinite, itemDur > 1 {
                    self.durationSec = itemDur
                }
                let advancingNow = (observedPlayer.timeControlStatus == .playing) && !self.isSeekingAVPlayer
                let changed = (advancingNow != self.isClockAdvancing)
                self.isClockAdvancing = advancingNow
                switch observedPlayer.timeControlStatus {
                case .playing:
                    self.playbackStatus = .playing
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
                if let itemDur = avPlayer.currentItem?.duration.seconds, itemDur.isFinite, itemDur > 1 {
                    self.durationSec = itemDur
                }
                guard !self.isSeekingAVPlayer else { return }
                let live = self.livePlaybackTimeSec()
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

        // 先把歌词舞台锚定在 0.000s 暂停待命，等 KVO 确认 .playing 再开跑
        onTimeUpdate?(0, durationSec, isPlaying)
        onClockStateChanged?(0, durationSec, false, true)

        if autoPlay {
            avPlayer.play()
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
            player?.play()
            let advancing = (player?.timeControlStatus == .playing) && !isSeekingAVPlayer
            isClockAdvancing = advancing
            let live = livePlaybackTimeSec()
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
            let live = livePlaybackTimeSec()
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
            isSeekingAVPlayer = true
            isClockAdvancing = false
            currentTimeSec = clamped

            // 跳转发起瞬间先让歌词对齐到目标位置并暂停等待音频到位，绝不在跳转缓冲期提前抢跑
            onTimeUpdate?(clamped, durationSec, isPlaying)
            onClockStateChanged?(clamped, durationSec, false, true)

            let target = CMTime(seconds: clamped, preferredTimescale: 600)
            guard let avPlayer = player else {
                isSeekingAVPlayer = false
                completion(clamped)
                return
            }
            let seekTolerance = CMTime(seconds: 0.04, preferredTimescale: 600)
            avPlayer.seek(to: target, toleranceBefore: seekTolerance, toleranceAfter: seekTolerance) { [weak self] finished in
                Task { @MainActor in
                    guard let self, self.mode == .avPlayer, self.player === avPlayer else { return }
                    // 连续快速点击多句歌词时丢弃被中断的旧 seek 回调
                    guard gen == self.seekGeneration else { return }
                    self.isSeekingAVPlayer = false
                    guard finished else { return }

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

    private func teardownAVPlayer() {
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
    }
}
