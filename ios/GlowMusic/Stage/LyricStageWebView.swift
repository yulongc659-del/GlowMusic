import Foundation
import SwiftUI
import UIKit
import WebKit

/// 供 Swift 端向 Codex 离线 WebGL2 歌词舞台发送指令的桥接控制器：
/// - 长期保活单个 WKWebView 与 WebGL2 上下文，配合 iOS 26 `.fullScreenCover` + `.navigationTransition(.zoom)`
///   实现任意次数展开/收起 0ms 秒出歌词、零重载、零黑屏闪动。
/// - 严格遵循 `ios-stage/README.md` 协议：loadTrack / syncClock / updateOptions & amBridge。
@MainActor
final class LyricStageController {
    fileprivate var persistentWebView: WKWebView?
    fileprivate var persistentCoordinator: LyricStageCoordinator?
    private lazy var metalStage: MetalLyricStageController = {
        let m = MetalLyricStageController()
        wireMetalCallbacks(m)
        return m
    }()

    private(set) var backend: StageRendererBackend = .metal
    private(set) var isReady: Bool = false
    private(set) var renderProfile: StageRenderProfile = .balanced

    private var pendingTrackPayload: [String: Any]?
    // Metal 只保留数值快照，切换到 WebGL 时才构建桥接字典。
    private var lastClock: (trackKey: String, pos: Double, duration: Double, playing: Bool, seq: Int, calibrated: Bool)?
    private var resumeClock: [String: Any]? {
        guard let c = lastClock else { return nil }
        return ["trackKey": c.trackKey, "positionSec": c.pos, "durationSec": c.duration,
                "isPlaying": c.playing, "timelineSeq": c.seq, "positionCalibrated": c.calibrated,
                "discontinuity": true]
    }
    private var pendingOptionsPayload: [String: Any] = [:]
    private var lastLoadedTrackMeta: (
        id: String, title: String, artist: String, album: String,
        durationSec: Double,
        coverDataUrl: String?,
        lyricFormat: LyricFormat,
        lyricContent: String,
        translationLrc: String?,
        manualGlowTrackKey: String?,
        chineseScriptMode: ChineseScriptMode
    )?
    private var lastAlbumPalette: AlbumPalette = .defaultDarkVelvet
    private var lastArtworkImage: UIImage?
    private var lastShowLyricsLayer: Bool = false
    private var lastEngineConfig: EngineConfig = .default
    private var lastManualGlowMarks: [String: [ManualGlowMark]] = [:]

    var onReady: (() -> Void)? {
        didSet { metalStage.onReady = onReady }
    }
    var onSeek: ((Double, String) -> Void)? {
        didSet { metalStage.onSeek = onSeek }
    }
    var onPalette: ((String, [String]) -> Void)? {
        didSet { metalStage.onPalette = onPalette }
    }
    var onBrowsingChanged: ((Bool) -> Void)? {
        didSet { metalStage.onBrowsingChanged = onBrowsingChanged }
    }
    var onError: ((String) -> Void)? {
        didSet { metalStage.onError = onError }
    }
    /// 用户轻点歌词舞台任意位置时触发（WebGL2 兼容回调）
    var onCanvasTap: (() -> Void)? {
        didSet { metalStage.onCanvasTap = onCanvasTap }
    }
    /// 全屏隐藏态轻点底部播控原占位热区唤出播控（仅唤出播控，不触发该位置歌词跳句）
    var onBottomTapRevealControls: (() -> Void)? {
        didSet { metalStage.onBottomTapRevealControls = onBottomTapRevealControls }
    }
    /// 播控可见态触摸/交互顺延 4.0s 自动隐藏倒计时（对齐 Apple Music WindowDidReceiveEvent）
    var onWindowInteraction: (() -> Void)? {
        didSet { metalStage.onWindowInteraction = onWindowInteraction }
    }
    /// 歌词滑动方向触发播控显隐：true = 向下翻词（隐藏/不呼出），false = 向上回翻（呼出播控）
    var onScrollControlsVisibilityChanged: ((Bool) -> Void)? {
        didSet { metalStage.onScrollControlsVisibilityChanged = onScrollControlsVisibilityChanged }
    }
    /// 用户原生手指拖拽歌词开始/结束时回调
    var onUserScrollStateChanged: ((Bool) -> Void)?

    private let webTransport: ((String, [String: Any]) -> Void)?

    init(webTransport: ((String, [String: Any]) -> Void)? = nil) {
        self.webTransport = webTransport
    }

    private func wireMetalCallbacks(_ m: MetalLyricStageController) {
        m.onReady = onReady
        m.onSeek = onSeek
        m.onPalette = onPalette
        m.onBrowsingChanged = onBrowsingChanged
        m.onError = onError
        m.onCanvasTap = onCanvasTap
        m.onBottomTapRevealControls = onBottomTapRevealControls
        m.onWindowInteraction = onWindowInteraction
        m.onScrollControlsVisibilityChanged = onScrollControlsVisibilityChanged
    }

    /// 同步全屏播控隐藏状态与底部唤出热区高度到原生 Metal 歌词舞台
    func updateFullscreenControlsState(isHidden: Bool, bottomTapAreaHeight: Double) {
        metalStage.updateFullscreenControlsState(isHidden: isHidden, bottomTapAreaHeight: bottomTapAreaHeight)
    }

    func setBackend(_ newBackend: StageRendererBackend) {
        guard backend != newBackend else { return }
        backend = newBackend
        if newBackend == .metal {
            // 切回原生 Metal 时暂停可能存在过的 WebGL2 实例，零后台开销
            if isReady, persistentWebView != nil {
                sendJS(method: "updateOptions", payload: ["pausedVisual": true])
            }
            _ = metalStage.makeOrReuseMTKView()
            syncFullStateToMetal()
        } else {
            // 切到 WebGL2 对比时暂停 Metal MTKView，避免双渲染
            metalStage.updateOptions(pausedVisual: true)
            if webTransport == nil { _ = reusableWebView() }
            if isReady { restoreWebState() }
        }
    }

    private func restoreWebState() {
        if !pendingOptionsPayload.isEmpty {
            sendJS(method: "updateOptions", payload: pendingOptionsPayload)
        }
        if let track = pendingTrackPayload {
            sendJS(method: "loadTrack", payload: track)
        } else if let m = lastLoadedTrackMeta {
            loadTrack(id: m.id, title: m.title, artist: m.artist, album: m.album,
                      durationSec: m.durationSec, coverDataUrl: m.coverDataUrl,
                      lyricFormat: m.lyricFormat, lyricContent: m.lyricContent,
                      translationLrc: m.translationLrc, manualGlowTrackKey: m.manualGlowTrackKey,
                      chineseScriptMode: m.chineseScriptMode)
        }
        if let clock = resumeClock {
            sendJS(method: "syncClock", payload: clock, wakeInteractive: true)
        }
    }

    private func syncFullStateToMetal() {
        metalStage.applyRenderProfile(renderProfile)
        metalStage.updateConfig(lastEngineConfig)
        metalStage.updateManualGlowMarks(lastManualGlowMarks)
        metalStage.updatePalette(lastAlbumPalette, immediate: true)
        metalStage.updateArtwork(lastArtworkImage, immediate: true)
        metalStage.setLyricsLayerVisible(lastShowLyricsLayer)
        applyPendingOptionsToMetal(pendingOptionsPayload)
        if let meta = lastLoadedTrackMeta {
            metalStage.loadTrack(
                id: meta.id,
                durationSec: meta.durationSec,
                coverDataUrl: meta.coverDataUrl,
                lyricFormat: meta.lyricFormat,
                lyricContent: meta.lyricContent,
                translationLrc: meta.translationLrc,
                manualGlowTrackKey: meta.manualGlowTrackKey,
                albumPalette: lastAlbumPalette,
                chineseScriptMode: meta.chineseScriptMode
            )
        }
        if let c = lastClock {
            metalStage.syncClock(trackKey: c.trackKey, positionSec: c.pos, durationSec: c.duration,
                                 isPlaying: c.playing, timelineSeq: c.seq, positionCalibrated: c.calibrated,
                                 discontinuity: true, wakeInteractiveFrameRate: true)
        }
    }

    /// App 启动时静默预热当前选中的渲染后端（默认原生 Metal 120Hz，绝不启动 WKWebView）
    func prewarmIfNeeded() {
        if backend == .metal {
            _ = metalStage.makeOrReuseMTKView()
            metalStage.applyRenderProfile(renderProfile)
        } else {
            _ = reusableWebView()
        }
    }

    func reusableStageView() -> UIView {
        if backend == .metal {
            return metalStage.makeOrReuseMTKView()
        } else {
            return reusableWebView()
        }
    }

    /// 返回长期保活的单个 WKWebView 实例（仅首次创建并加载 stage-ios.html）
    func reusableWebView() -> WKWebView {
        if let existing = persistentWebView {
            return existing
        }

        let coordinator = LyricStageCoordinator(controller: self)
        persistentCoordinator = coordinator

        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        let contentController = WKUserContentController()
        contentController.add(WeakScriptMessageProxy(delegate: coordinator), name: "amBridge")

        let initProfile = renderProfile
        // 注入零开销原生滑动分发器 + GPU 温控/省电渲染调节（不动 Codex 源码：支持 DPR 档位热切换与暂停静置智能降帧）
        let bridgeAndThermalScript = WKUserScript(
            source: """
            (function() {
              var nativeDpr = window.devicePixelRatio || 2;
              window.__glowDprCap = \(String(format: "%.2f", initProfile.dprCap));
              window.__glowActiveFps = \(initProfile.activeFps);
              window.__glowIdleFps = \(initProfile.idleFps);
              window.__glowPlaying = false;
              window.__glowLastInteractMs = performance.now();

              try {
                Object.defineProperty(window, 'devicePixelRatio', {
                  configurable: true,
                  get: function() {
                    var cap = window.__glowDprCap;
                    return cap > 0 ? Math.min(nativeDpr, cap) : nativeDpr;
                  }
                });
              } catch (e) {}

              window.__glowTouch = function() {
                window.__glowLastInteractMs = performance.now();
                if (window.__glowWakeIdle) window.__glowWakeIdle();
              };

              window.__glowWheelSuppressUntilMs = 0;
              window.__glowSuppressWheel = function(ms) {
                window.__glowWheelSuppressUntilMs = performance.now() + (ms || 300);
                window.__glowLastInteractMs = performance.now();
                if (window.__glowWakeIdle) window.__glowWakeIdle();
              };

              window.__glowWheel = function(dy) {
                var now = performance.now();
                if (now < window.__glowWheelSuppressUntilMs) return;
                window.__glowLastInteractMs = now;
                if (window.__glowWakeIdle) window.__glowWakeIdle();
                var c = document.getElementById('lyrics');
                if (c) c.dispatchEvent(new WheelEvent('wheel', { deltaY: dy, deltaMode: 0 }));
              };

              window.__glowSetPlaying = function(playing, touch) {
                var next = !!playing;
                if (next !== window.__glowPlaying || touch) {
                  window.__glowPlaying = next;
                  window.__glowLastInteractMs = performance.now();
                  if (window.__glowWakeIdle) window.__glowWakeIdle();
                }
              };

              window.__glowSetRenderProfile = function(dprCap, activeFps, idleFps) {
                var prevCap = window.__glowDprCap;
                window.__glowDprCap = dprCap > 0 ? dprCap : 1.75;
                window.__glowActiveFps = activeFps > 0 ? activeFps : 60;
                window.__glowIdleFps = idleFps > 0 ? idleFps : 10;
                window.__glowLastInteractMs = performance.now();
                if (window.__glowWakeIdle) window.__glowWakeIdle();
                if (prevCap !== window.__glowDprCap && window.__AM_STAGE__) {
                  window.__AM_STAGE__.updateOptions({ leftInsetPx: 0 });
                }
              };

              var origRAF = window.requestAnimationFrame.bind(window);
              var origCAF = window.cancelAnimationFrame.bind(window);
              var nextToken = 1;
              var tokenMap = new Map(); // token -> { kind: 'raf' | 'timer', id: number, step: fn }
              var lastRenderedMs = 0;

              window.__glowWakeIdle = function() {
                tokenMap.forEach(function(entry, token) {
                  if (entry.kind === 'timer') {
                    clearTimeout(entry.id);
                    entry.kind = 'raf';
                    entry.id = origRAF(entry.step);
                  }
                });
              };

              window.addEventListener('pointerdown', window.__glowTouch, { passive: true, capture: true });
              window.addEventListener('pointermove', window.__glowTouch, { passive: true, capture: true });
              window.addEventListener('pointerup', window.__glowTouch, { passive: true, capture: true });

              window.requestAnimationFrame = function(cb) {
                var token = nextToken++;
                var entry = { kind: 'raf', id: 0, step: null };

                function step(ts) {
                  if (!tokenMap.has(token)) return;
                  var now = performance.now();
                  var interacting = (now - window.__glowLastInteractMs) < 1800;
                  // 严格封顶至 activeFps（最高 60fps），杜绝 iPhone 16 Pro 120Hz ProMotion rAF 翻倍空跑 GPU
                  var targetFps = interacting
                    ? Math.min(60, Math.max(window.__glowActiveFps, 60))
                    : (window.__glowPlaying ? window.__glowActiveFps : window.__glowIdleFps);
                  var minGap = (1000 / Math.max(1, targetFps)) - 2.0;
                  var elapsed = ts - lastRenderedMs;

                  if (elapsed >= minGap) {
                    tokenMap.delete(token);
                    lastRenderedMs = ts;
                    cb(ts);
                  } else if (minGap >= 36) {
                    // 暂停低帧率静置期改用 setTimeout 真正休眠，避免 60/120Hz 空转唤醒 WebContent 主线程
                    var waitMs = Math.max(8, Math.floor(minGap - elapsed));
                    entry.kind = 'timer';
                    entry.id = setTimeout(function() {
                      if (!tokenMap.has(token)) return;
                      entry.kind = 'raf';
                      entry.id = origRAF(step);
                    }, waitMs);
                  } else {
                    entry.kind = 'raf';
                    entry.id = origRAF(step);
                  }
                }

                entry.step = step;
                tokenMap.set(token, entry);
                entry.id = origRAF(step);
                return token;
              };

              window.cancelAnimationFrame = function(token) {
                var entry = tokenMap.get(token);
                if (entry) {
                  if (entry.kind === 'raf') {
                    origCAF(entry.id);
                  } else {
                    clearTimeout(entry.id);
                  }
                  tokenMap.delete(token);
                } else {
                  origCAF(token);
                }
              };
            })();
            """,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        contentController.addUserScript(bridgeAndThermalScript)
        config.userContentController = contentController

        let velvetBg = UIColor(red: 0.06, green: 0.06, blue: 0.09, alpha: 1.0)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 402, height: 874), configuration: config)
        // WebGL2 歌词画布本身 alpha: false 完全不透明，设为 isOpaque = true 让系统走硬件直通合成并自动遮挡剔除底层背景
        webView.isOpaque = true
        webView.backgroundColor = velvetBg
        webView.allowsLinkPreview = false
        webView.scrollView.backgroundColor = velvetBg
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.delaysContentTouches = false
        webView.scrollView.canCancelContentTouches = false
        webView.scrollView.panGestureRecognizer.isEnabled = false
        webView.scrollView.pinchGestureRecognizer?.isEnabled = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.navigationDelegate = coordinator
        coordinator.webView = webView

        // 原生 1:1 纵向滑动手势 + 苹果物理惯性减速：消除 WKWebView 触摸扣留与 8px 死区，顶部 156pt 抬头区让位给系统原生下拉收起
        let pan = UIPanGestureRecognizer(target: coordinator, action: #selector(LyricStageCoordinator.handleLyricPan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = true
        pan.delaysTouchesBegan = false
        pan.delaysTouchesEnded = false
        pan.delegate = coordinator
        webView.addGestureRecognizer(pan)
        coordinator.panGesture = pan

        // 非阻断式轻点监听：与 WKWebView 内部 pointer 事件并行识别，用于歌词全屏沉浸态下轻点唤出播控区
        let tap = UITapGestureRecognizer(target: coordinator, action: #selector(LyricStageCoordinator.handleCanvasTap))
        tap.cancelsTouchesInView = false
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        tap.delegate = coordinator
        webView.addGestureRecognizer(tap)
        coordinator.tapGesture = tap

        persistentWebView = webView

        if let htmlURL = Bundle.main.url(forResource: "stage-ios", withExtension: "html") {
            webView.loadFileURL(htmlURL, allowingReadAccessTo: htmlURL)
        } else {
            let fallbackHTML = """
            <!doctype html><html><body style="margin:0;background:#101018;color:#fff;font-family:-apple-system;display:flex;align-items:center;justify-content:center;height:100vh;">
            <p>未找到 stage-ios.html 资源</p></body></html>
            """
            webView.loadHTMLString(fallbackHTML, baseURL: nil)
        }

        return webView
    }

    /// 点击歌词跳转瞬间立即停掉原生惯性并在 320ms 内抑制排队中的尾随 wheel 事件，防止把刚退出的浏览模式重新锁死
    func notifyManualSeekStarted() {
        if backend == .metal {
            metalStage.notifyManualSeekStarted()
        }
        persistentCoordinator?.stopInertia()
        guard let webView = persistentWebView else { return }
        webView.evaluateJavaScript("window.__glowSuppressWheel && window.__glowSuppressWheel(320);", completionHandler: nil)
    }

    /// 进度条拖动状态透传给原生 Metal 滚动引擎（拖动期间关闭级联延迟，保持全行刚性平滑跟随）
    func setScrubbing(_ scrubbing: Bool) {
        metalStage.setScrubbing(scrubbing)
    }

    /// 播放页下拉收起与液态玻璃融汇期间冻结 Metal 重绘，保留最后一帧画面并让出全部 GPU 给系统转场
    func setTransitionFrozen(_ frozen: Bool) {
        metalStage.setTransitionFrozen(frozen)
    }

    func applyRenderProfile(_ profile: StageRenderProfile) {
        renderProfile = profile
        metalStage.applyRenderProfile(profile)
        guard let webView = persistentWebView else { return }
        let js = String(
            format: "window.__glowSetRenderProfile && window.__glowSetRenderProfile(%.2f, %d, %d);",
            profile.dprCap,
            profile.activeFps,
            profile.idleFps
        )
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func updatePalette(_ palette: AlbumPalette, immediate: Bool = false) {
        lastAlbumPalette = palette
        if backend == .metal {
            metalStage.updatePalette(palette, immediate: immediate)
        }
    }

    func updateArtwork(_ image: UIImage?, immediate: Bool = false) {
        lastArtworkImage = image
        if backend == .metal {
            metalStage.updateArtwork(image, immediate: immediate)
        }
    }

    func setLyricsLayerVisible(_ visible: Bool) {
        lastShowLyricsLayer = visible
        if backend == .metal {
            metalStage.setLyricsLayerVisible(visible)
        }
    }

    func updateEngineConfig(_ config: EngineConfig) {
        lastEngineConfig = config
        if backend == .metal {
            metalStage.updateConfig(config)
        }
    }

    func updateManualGlowMarks(_ marks: [String: [ManualGlowMark]]) {
        lastManualGlowMarks = marks
        if backend == .metal {
            metalStage.updateManualGlowMarks(marks)
        }
    }

    func handleReady() {
        isReady = true
        guard backend != .metal else {
            sendJS(method: "updateOptions", payload: ["pausedVisual": true])
            return
        }
        applyRenderProfile(renderProfile)
        onReady?()
        restoreWebState()
    }

    func loadTrack(
        id: String,
        title: String,
        artist: String,
        album: String,
        durationSec: Double,
        coverDataUrl: String?,
        lyricFormat: LyricFormat,
        lyricContent: String,
        translationLrc: String?,
        manualGlowTrackKey: String?,
        chineseScriptMode: ChineseScriptMode = .original
    ) {
        if lastClock?.trackKey != id { lastClock = nil }
        lastLoadedTrackMeta = (
            id: id, title: title, artist: artist, album: album,
            durationSec: durationSec,
            coverDataUrl: coverDataUrl,
            lyricFormat: lyricFormat,
            lyricContent: lyricContent,
            translationLrc: translationLrc,
            manualGlowTrackKey: manualGlowTrackKey,
            chineseScriptMode: chineseScriptMode
        )

        if backend == .metal {
            // 默认 Metal 模式下跳过 WebView 专用同步繁简转换与字典构造，切回 WebView 时由 lastLoadedTrackMeta 懒构建
            pendingTrackPayload = nil
            metalStage.loadTrack(
                id: id,
                durationSec: durationSec,
                coverDataUrl: coverDataUrl,
                lyricFormat: lyricFormat,
                lyricContent: lyricContent,
                translationLrc: translationLrc,
                manualGlowTrackKey: manualGlowTrackKey,
                albumPalette: lastAlbumPalette,
                chineseScriptMode: chineseScriptMode
            )
            return
        }

        let jsContent: String
        if chineseScriptMode == .original {
            jsContent = lyricContent
        } else if lyricFormat == .ttml || lyricContent.contains("<p") {
            jsContent = NativeLyricsCrypto.convertTtmlTextNodes(lyricContent, mode: chineseScriptMode)
        } else {
            jsContent = NativeLyricsCrypto.convertChineseScript(lyricContent, mode: chineseScriptMode, protectJapanese: true)
        }
        let jsTranslation = translationLrc.map {
            NativeLyricsCrypto.convertChineseScript($0, mode: chineseScriptMode, protectJapanese: true)
        }

        var payload: [String: Any] = [
            "id": id,
            "title": title,
            "artist": artist,
            "album": album,
            "durationSec": durationSec,
            "lyricFormat": lyricFormat.rawValue,
            "lyricContent": jsContent,
        ]
        if let coverDataUrl, !coverDataUrl.isEmpty {
            payload["coverDataUrl"] = coverDataUrl
        }
        if let jsTranslation, !jsTranslation.isEmpty {
            payload["translationLrc"] = jsTranslation
        }
        if let manualGlowTrackKey, !manualGlowTrackKey.isEmpty {
            payload["manualGlowTrackKey"] = manualGlowTrackKey
        }
        pendingTrackPayload = payload

        if isReady {
            sendJS(method: "loadTrack", payload: payload)
        }
    }

    func syncClock(
        trackKey: String,
        positionSec: Double,
        durationSec: Double,
        isPlaying: Bool,
        timelineSeq: Int,
        positionCalibrated: Bool = true,
        discontinuity: Bool = false,
        wakeInteractiveFrameRate: Bool = false
    ) {
        lastClock = (trackKey, positionSec, durationSec, isPlaying, timelineSeq, positionCalibrated)
        if backend == .metal {
            // 默认 Metal 模式下直接透传原生时钟，避免 4Hz 分配 WebView 字典
            metalStage.syncClock(
                trackKey: trackKey,
                positionSec: positionSec,
                durationSec: durationSec,
                isPlaying: isPlaying,
                timelineSeq: timelineSeq,
                positionCalibrated: positionCalibrated,
                discontinuity: discontinuity,
                wakeInteractiveFrameRate: wakeInteractiveFrameRate
            )
            return
        }

        var payload: [String: Any] = [
            "trackKey": trackKey,
            "positionSec": positionSec,
            "durationSec": durationSec,
            "isPlaying": isPlaying,
            "timelineSeq": timelineSeq,
            "positionCalibrated": positionCalibrated,
        ]
        if discontinuity {
            payload["discontinuity"] = true
        }

        if isReady {
            sendJS(
                method: "syncClock",
                payload: payload,
                wakeInteractive: discontinuity || wakeInteractiveFrameRate
            )
        }
    }

    func updateOptions(_ patch: [String: Any]) {
        for (k, v) in patch {
            pendingOptionsPayload[k] = v
        }
        if backend == .metal {
            applyPendingOptionsToMetal(patch)
        } else if isReady {
            // JS PlaybackClock.getTime() 已统一叠加 0.10s 视觉提前量，热更新直接透传原始 lyricOffsetSec 避免双重叠加 (F05)
            sendJS(method: "updateOptions", payload: patch)
        }
    }

    private func applyPendingOptionsToMetal(_ patch: [String: Any]) {
        metalStage.updateOptions(
            showTranslation: patch["showTranslation"] as? Bool,
            lyricOffsetSec: patch["lyricOffsetSec"] as? Double,
            pausedVisual: patch["pausedVisual"] as? Bool,
            topInsetPx: patch["topInsetPx"] as? Double,
            bottomInsetPx: patch["bottomInsetPx"] as? Double,
            leftInsetPx: patch["leftInsetPx"] as? Double,
            rightInsetPx: patch["rightInsetPx"] as? Double,
            widescreen: patch["widescreen"] as? Bool
        )
    }

    private func sendJS(method: String, payload: [String: Any], wakeInteractive: Bool = false) {
        if let webTransport {
            webTransport(method, payload)
            return
        }
        guard let webView = persistentWebView else { return }
        let prefix: String
        if method == "syncClock" {
            let touchFlag = wakeInteractive ? "true" : "false"
            prefix = "window.__glowSetPlaying && window.__glowSetPlaying(!!payload.isPlaying, \(touchFlag));"
        } else if method == "loadTrack" {
            prefix = "window.__glowTouch && window.__glowTouch();"
        } else {
            // updateOptions（如播控显隐 inset 调整或 pausedVisual）不拉高交互满帧窗口，避免省电模式被意外升频
            prefix = ""
        }
        let script = "\(prefix) window.__AM_STAGE__ && window.__AM_STAGE__.\(method)(payload);"
        webView.callAsyncJavaScript(
            script,
            arguments: ["payload": payload],
            in: nil,
            in: .page
        ) { result in
            #if DEBUG
            if case .failure(let error) = result {
                NSLog("[GlowStage] callAsyncJavaScript(%@) failed: %@", method, error.localizedDescription)
            }
            #endif
        }
    }
}

/// 防止 WKUserContentController 强引用 Coordinator 造成内存泄漏的弱代理
private final class WeakScriptMessageProxy: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?
    init(delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

/// 轻量宿主容器视图：按当前后端挂载长期保活的单个 MTKView（Metal 120Hz）或 WKWebView（WebGL2 兼容），绝不在模态收起时销毁 GPU 上下文
final class StageHostContainerView: UIView {
    private weak var hostedView: UIView?

    func mount(_ child: UIView) {
        if hostedView !== child {
            hostedView?.removeFromSuperview()
            hostedView = child
        }
        if child.superview !== self {
            child.removeFromSuperview()
            child.frame = bounds
            child.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(child)
        } else if child.frame != bounds {
            child.frame = bounds
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let child = hostedView, child.superview === self, child.frame != bounds {
            child.frame = bounds
        }
    }
}

/// 承载保活原生 Metal 120Hz / WebGL2 逐字歌词舞台的 SwiftUI 包装视图
struct LyricStageWebView: UIViewRepresentable {
    let controller: LyricStageController
    var backend: StageRendererBackend = .metal

    func makeUIView(context: Context) -> StageHostContainerView {
        let host = StageHostContainerView(frame: .zero)
        host.isOpaque = true
        host.backgroundColor = UIColor(red: 0.06, green: 0.06, blue: 0.09, alpha: 1.0)
        host.mount(controller.reusableStageView())
        return host
    }

    func updateUIView(_ uiView: StageHostContainerView, context: Context) {
        uiView.mount(controller.reusableStageView())
    }

    static func dismantleUIView(_ uiView: StageHostContainerView, coordinator: ()) {
        // 故意保留 MTKView / WKWebView 在 LyricStageController 中常驻保活，确保再次展开播放页 0ms 秒出歌词
    }
}

/// 长期保活的 WebView 协调器：处理 amBridge 协议与原生 1:1 滑动/惯性手势
final class LyricStageCoordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, UIGestureRecognizerDelegate {
    weak var controller: LyricStageController?
    weak var webView: WKWebView?
    weak var panGesture: UIPanGestureRecognizer?
    weak var tapGesture: UITapGestureRecognizer?

    private var lastPanY: CGFloat = 0
    private var inertiaLink: CADisplayLink?
    private var inertiaVelocityY: CGFloat = 0
    private var lastInertiaTimestamp: CFTimeInterval = 0

    init(controller: LyricStageController) {
        self.controller = controller
    }

    deinit {
        inertiaLink?.invalidate()
    }

    @objc func handleCanvasTap() {
        stopInertia()
        Task { @MainActor in
            controller?.onCanvasTap?()
        }
    }

    @objc func handleLyricPan(_ pan: UIPanGestureRecognizer) {
        guard let view = webView else { return }
        switch pan.state {
        case .began:
            stopInertia()
            lastPanY = pan.translation(in: view).y
            Task { @MainActor in
                controller?.onUserScrollStateChanged?(true)
                controller?.onCanvasTap?()
            }
        case .changed:
            let curY = pan.translation(in: view).y
            let dy = curY - lastPanY
            lastPanY = curY
            if abs(dy) > 0.01 {
                // 严格 1:1 像素跟手位移（Codex 舞台已切换为 direct 1:1 模式并移除额外惯性叠加）
                dispatchWheelDelta(-dy)
            }
        case .ended, .cancelled:
            let vy = -pan.velocity(in: view).y
            if abs(vy) > 65 {
                startInertia(initialVelocityY: max(-3600, min(3600, vy)))
            }
        default:
            break
        }
    }

    private func dispatchWheelDelta(_ deltaY: CGFloat) {
        guard let webView, deltaY.isFinite else { return }
        let js = String(format: "window.__glowWheel && window.__glowWheel(%.3f);", Double(deltaY))
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    private func startInertia(initialVelocityY: CGFloat) {
        stopInertia()
        inertiaVelocityY = initialVelocityY
        lastInertiaTimestamp = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(stepInertia(_:)))
        // 与 WebGL2 舞台 60fps 帧循环 1:1 对齐，减少滑词惯性期一半冗余跨进程 JS IPC
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        inertiaLink = link
    }

    @objc private func stepInertia(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        let dt = min(0.033, max(0.004, now - lastInertiaTimestamp))
        lastInertiaTimestamp = now

        // 贴近原生 Apple Music UIScrollView 的自然利落惯性减速曲线（不超滚、不乱冲）
        inertiaVelocityY *= CGFloat(exp(-3.8 * dt))
        if abs(inertiaVelocityY) < 25 {
            stopInertia()
            return
        }
        let stepDelta = inertiaVelocityY * CGFloat(dt)
        dispatchWheelDelta(stepDelta)
    }

    fileprivate func stopInertia() {
        inertiaLink?.invalidate()
        inertiaLink = nil
        inertiaVelocityY = 0
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGesture, let pan = gestureRecognizer as? UIPanGestureRecognizer, let view = webView {
            // 顶部 168pt 抬头区让位给 iOS 26 原生 Zoom 下拉收起播放页手势；下方歌词区保持 1:1 自由上下翻词
            let loc = pan.location(in: view)
            if loc.y < 168 {
                return false
            }
            let v = pan.velocity(in: view)
            return abs(v.y) >= abs(v.x) * 0.65
        }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // 歌词区纵向滑动手势严格优先于外层系统转场拖动手势，杜绝刚展开播放页时上滑歌词被外层抢占收起
        if gestureRecognizer === panGesture,
           otherGestureRecognizer is UIPanGestureRecognizer,
           otherGestureRecognizer !== panGesture {
            return true
        }
        return false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        if gestureRecognizer === tapGesture || otherGestureRecognizer === tapGesture {
            return true
        }
        return false
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "amBridge",
              let dict = message.body as? [String: Any],
              let type = dict["type"] as? String else { return }

        Task { @MainActor in
            switch type {
            case "ready":
                controller?.handleReady()
            case "seek":
                if let pos = dict["positionSec"] as? Double,
                   let trackKey = dict["trackKey"] as? String {
                    controller?.onSeek?(pos, trackKey)
                }
            case "palette":
                if let hex = dict["highlightHex"] as? String,
                   let colors = dict["colors"] as? [String] {
                    controller?.onPalette?(hex, colors)
                }
            case "browsingChanged":
                if let browsing = dict["isBrowsing"] as? Bool {
                    controller?.onBrowsingChanged?(browsing)
                }
            case "error":
                if let code = dict["code"] as? String {
                    controller?.onError?(code)
                }
            default:
                break
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        #if DEBUG
        NSLog("[GlowStage] didFail navigation: %@", error.localizedDescription)
        #endif
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        #if DEBUG
        NSLog("[GlowStage] didFailProvisionalNavigation: %@", error.localizedDescription)
        #endif
    }
}
