import Foundation
import Metal
import MetalKit
import QuartzCore
import SwiftUI
import UIKit

// MARK: - 原生 Metal 120Hz 歌词舞台控制器与 MTKView 宿主

@MainActor
final class MetalLyricStageController: NSObject, MTKViewDelegate, UIGestureRecognizerDelegate {
    var onReady: (() -> Void)?
    var onSeek: ((Double, String) -> Void)?
    var onPalette: ((String, [String]) -> Void)?
    var onBrowsingChanged: ((Bool) -> Void)?
    var onError: ((String) -> Void)?
    var onCanvasTap: (() -> Void)?
    /// 歌词滚动方向变化：true 表示向下翻看后续歌词（原版隐藏/不呼出播控），false 表示向上回翻（呼出播控）
    var onScrollControlsVisibilityChanged: ((Bool) -> Void)?

    private var renderer: MetalLyricRenderer?
    private let clock = MetalPlaybackClock()
    private let scroll = MetalCascadeSpringScrollEngine()

    // 强引用常驻单实例 MTKView，收起播放页后零销毁重建，确保流体配色与字体图集 100% 持久保活
    private var mtkView: MTKView?
    private var currentPalette: MetalExtractedPalette?
    private weak var panGesture: UIPanGestureRecognizer?
    private weak var tapGesture: UITapGestureRecognizer?

    // 曲目与状态
    private var currentTrackId: String = ""
    private var currentTrackDuration: Double = 180
    private var currentManualGlowTrackKey: String = ""
    private var lines: [MetalLyricLine] = []
    private var glowChoices: [String: MetalManualGlowResolver.LineChoice] = [:]
    private var manualGlowBackup: [String: [ManualGlowMark]] = [:]
    private var manualGlowGlyphs: [ObjectIdentifier: MetalManualGlowMarkState] = [:]
    private var manualGlowVersion: Int = 0

    private var config: EngineConfigModel = .default
    private var renderProfile: StageRenderProfile = .balanced
    private var showTranslation: Bool = true
    private var topInsetPx: Double = 138
    private var bottomInsetPx: Double = 248
    private var leftInsetPx: Double = 0
    private var rightInsetPx: Double = 0
    private var pausedVisual: Bool = true

    private var timelineSeq: Int = -1
    private var needsClockAnchor: Bool = true
    private var lastBrowsing: Bool = false
    private var announcedReady: Bool = false

    // 渲染时间与 120Hz 动态节能调度
    private var lastFramePerfSec: Double?
    private var interactiveBoostUntil: Double = 0
    private var pendingTap: (lineIndex: Int, expiresAt: Double)?
    private var isTouchingPan: Bool = false
    private var panLastY: CGFloat = 0
    private var panDirectionAccumulator: Double = 0
    private var lastReportedHideControls: Bool? = nil
    private var inertiaVelocityPtPerSec: Double = 0
    private var suppressScrollUntil: Double = 0
    private var lastScrollMotionPerfSec: Double = -10
    private var scrollIndicatorAlpha: Double = 0
    private var currentViewWidth: Double = 402
    private var currentViewHeight: Double = 874

    // MARK: - MTKView 持久化挂载（单实例保活，切回封面或收起播放页零销毁重载）

    func makeOrReuseMTKView() -> MTKView {
        if let existing = mtkView {
            return existing
        }

        let device = MTLCreateSystemDefaultDevice()
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: 402, height: 874), device: device)
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .invalid
        view.framebufferOnly = true
        view.isOpaque = true
        view.backgroundColor = UIColor(red: 0.06, green: 0.06, blue: 0.09, alpha: 1.0)
        view.clearColor = MTLClearColor(red: 0.06, green: 0.06, blue: 0.09, alpha: 1.0)
        view.enableSetNeedsDisplay = false
        view.isPaused = pausedVisual
        view.preferredFramesPerSecond = targetActiveFps()
        view.contentScaleFactor = targetContentScale()
        view.delegate = self

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = true
        pan.delaysTouchesBegan = false
        pan.delaysTouchesEnded = false
        pan.delegate = self
        view.addGestureRecognizer(pan)
        self.panGesture = pan

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        tap.delegate = self
        view.addGestureRecognizer(tap)
        self.tapGesture = tap

        self.mtkView = view

        if let device {
            do {
                let r = try MetalLyricRenderer(device: device, colorPixelFormat: view.colorPixelFormat)
                self.renderer = r
                if let pal = currentPalette {
                    r.setPalette(pal, immediate: true)
                }
                applyLayoutAndResizeIfReady()
                if !lines.isEmpty {
                    r.setLines(lines, config: config, manualGlowGlyphs: manualGlowGlyphs, manualGlowVersion: manualGlowVersion)
                    resetScroll()
                }
                if !announcedReady {
                    announcedReady = true
                    onReady?()
                }
            } catch {
                #if DEBUG
                NSLog("[MetalStage] 初始化失败: %@", error.localizedDescription)
                #endif
                onError?("metal-unavailable")
            }
        } else {
            onError?("metal-unavailable")
        }

        return view
    }

    // MARK: - 渲染档位与 120Hz 调度

    private func targetContentScale() -> CGFloat {
        let traitScale = mtkView?.traitCollection.displayScale ?? 0
        let native: CGFloat = traitScale > 0 ? traitScale : 3.0
        switch renderProfile {
        case .balanced: return min(native, 2.0)
        case .cool: return min(native, 1.5)
        case .ultra: return native
        }
    }

    private func targetActiveFps() -> Int {
        switch renderProfile {
        case .balanced: return 120
        case .cool: return 60
        case .ultra: return 120
        }
    }

    func applyRenderProfile(_ profile: StageRenderProfile) {
        renderProfile = profile
        guard let view = mtkView else { return }
        view.contentScaleFactor = targetContentScale()
        wakeInteractive(duration: 1.5)
        updatePreferredFrameRate(nowPerfSec: CACurrentMediaTime())
    }

    private func wakeInteractive(duration: Double = 1.8) {
        let now = CACurrentMediaTime()
        interactiveBoostUntil = max(interactiveBoostUntil, now + duration)
        if !pausedVisual {
            mtkView?.isPaused = false
            mtkView?.preferredFramesPerSecond = 120
        }
    }

    private func updatePreferredFrameRate(nowPerfSec: Double) {
        guard let view = mtkView else { return }
        if pausedVisual {
            if !view.isPaused {
                view.isPaused = true
            }
            return
        }
        if view.isPaused {
            view.isPaused = false
        }

        let interacting = isTouchingPan
            || scroll.isScrubbing
            || abs(inertiaVelocityPtPerSec) > 12
            || scrollIndicatorAlpha > 0.005
            || nowPerfSec < interactiveBoostUntil
            || scroll.hasActiveMotion
            || (renderer?.isPaletteTransitioning ?? false)

        let desiredFps: Int
        if interacting {
            desiredFps = 120
        } else if clock.isPlaying {
            desiredFps = targetActiveFps()
        } else {
            // 暂停且歌词静止时降至 10fps 极省电，触摸/拖动/切歌毫秒级唤回 120Hz
            desiredFps = 10
        }

        if view.preferredFramesPerSecond != desiredFps {
            view.preferredFramesPerSecond = desiredFps
        }
    }

    // MARK: - 外部业务接口（对齐 LyricStageController）

    func loadTrack(
        id: String,
        durationSec: Double,
        coverDataUrl: String?,
        lyricFormat: LyricFormat,
        lyricContent: String,
        translationLrc: String?,
        manualGlowTrackKey: String?,
        albumPalette: AlbumPalette?
    ) {
        let changed = (currentTrackId != id)
        currentTrackId = id
        currentTrackDuration = max(1, durationSec)
        currentManualGlowTrackKey = manualGlowTrackKey ?? id

        if changed {
            stopInertia()
            clock.loadExternal(durationSec: currentTrackDuration, initialPositionSec: 0, isPlaying: false)
            needsClockAnchor = true
            timelineSeq = -1
        }

        var parsed = MetalLyricParser.parseAuto(content: lyricContent, format: lyricFormat)
        parsed = MetalLyricParser.attachTranslationLrc(parsed, translationLrc: translationLrc)
        self.lines = parsed
        self.glowChoices = MetalManualGlowResolver.buildLineChoices(from: parsed)
        syncManualGlowGlyphs()

        if let albumPalette {
            let pal = MetalExtractedPalette.fromAlbumPalette(albumPalette)
            currentPalette = pal
            renderer?.setPalette(pal, immediate: false)
        } else if let coverDataUrl, !coverDataUrl.isEmpty, let img = decodeImageFromDataUrl(coverDataUrl) {
            let pal = MetalExtractedPalette.fromAlbumPalette(ArtworkCacheActor.extractPalette(from: img))
            currentPalette = pal
            renderer?.setPalette(pal, immediate: false)
        }

        if let r = renderer {
            applyLayoutAndResizeIfReady()
            r.setLines(parsed, config: config, manualGlowGlyphs: manualGlowGlyphs, manualGlowVersion: manualGlowVersion)
            resetScroll()
        }
        wakeInteractive(duration: 2.0)
    }

    func updatePalette(_ palette: AlbumPalette, immediate: Bool = false) {
        let pal = MetalExtractedPalette.fromAlbumPalette(palette)
        currentPalette = pal
        renderer?.setPalette(pal, immediate: immediate)
        wakeInteractive(duration: 1.4)
    }

    func setScrubbing(_ scrubbing: Bool) {
        if scrubbing {
            stopInertia()
            pendingTap = nil
        }
        scroll.setScrubbing(scrubbing)
        publishBrowsing()
        wakeInteractive(duration: scrubbing ? 2.4 : 1.5)
    }

    func syncClock(
        trackKey: String,
        positionSec: Double,
        durationSec: Double,
        isPlaying: Bool,
        timelineSeq seq: Int,
        positionCalibrated: Bool = true,
        discontinuity: Bool = false,
        wakeInteractiveFrameRate: Bool = false
    ) {
        guard !currentTrackId.isEmpty,
              trackKey == currentTrackId,
              seq > self.timelineSeq,
              positionSec.isFinite else { return }

        let dur = durationSec > 0 ? durationSec : currentTrackDuration
        let pos = max(0, min(dur, positionSec))
        let isInitialAnchor = needsClockAnchor

        if isInitialAnchor || discontinuity {
            clock.loadExternal(durationSec: dur, initialPositionSec: pos, isPlaying: isPlaying)
            needsClockAnchor = false
        }
        self.timelineSeq = seq
        clock.syncExternal(
            positionSec: pos,
            isPlaying: isPlaying,
            durationSec: dur,
            timelineSeq: seq,
            positionCalibrated: positionCalibrated,
            trackKey: trackKey
        )

        if isInitialAnchor {
            resetScroll()
        } else if discontinuity {
            pendingTap = nil
            if let active = renderer?.findActiveLineIndex(nowSec: pos) {
                scroll.exitBrowsing(targetLineIdx: active)
            } else {
                scroll.exitBrowsing()
            }
            publishBrowsing()
        }

        if discontinuity || wakeInteractiveFrameRate {
            wakeInteractive(duration: 1.6)
        } else {
            updatePreferredFrameRate(nowPerfSec: CACurrentMediaTime())
        }
    }

    func updateConfig(_ newConfig: EngineConfigModel) {
        config = newConfig
        renderer?.syncLongNoteConfig(config, manualGlowGlyphs: manualGlowGlyphs, manualGlowVersion: manualGlowVersion)
        wakeInteractive(duration: 1.2)
    }

    func updateManualGlowMarks(_ marksByTrack: [String: [ManualGlowMark]]) {
        manualGlowBackup = marksByTrack
        syncManualGlowGlyphs()
        renderer?.syncLongNoteConfig(config, manualGlowGlyphs: manualGlowGlyphs, manualGlowVersion: manualGlowVersion)
        wakeInteractive(duration: 1.2)
    }

    func updateOptions(
        showTranslation: Bool? = nil,
        lyricOffsetSec: Double? = nil,
        pausedVisual: Bool? = nil,
        topInsetPx: Double? = nil,
        bottomInsetPx: Double? = nil,
        leftInsetPx: Double? = nil,
        rightInsetPx: Double? = nil
    ) {
        var layoutDirty = false
        if let st = showTranslation, st != self.showTranslation {
            self.showTranslation = st
            layoutDirty = true
        }
        if let offset = lyricOffsetSec {
            clock.setTimeOffset(offset)
        }
        if let pv = pausedVisual {
            self.pausedVisual = pv
            if pv {
                stopInertia()
                mtkView?.isPaused = true
                lastFramePerfSec = nil
            } else {
                mtkView?.isPaused = false
                wakeInteractive(duration: 1.2)
            }
        }
        if let t = topInsetPx, abs(t - self.topInsetPx) > 0.5 {
            self.topInsetPx = t
            layoutDirty = true
        }
        if let b = bottomInsetPx, abs(b - self.bottomInsetPx) > 0.5 {
            self.bottomInsetPx = b
            layoutDirty = true
        }
        if let l = leftInsetPx, abs(l - self.leftInsetPx) > 0.5 {
            self.leftInsetPx = l
            layoutDirty = true
        }
        if let r = rightInsetPx, abs(r - self.rightInsetPx) > 0.5 {
            self.rightInsetPx = r
            layoutDirty = true
        }
        if layoutDirty {
            applyLayoutAndResizeIfReady()
        }
    }

    func notifyManualSeekStarted() {
        stopInertia()
        suppressScrollUntil = CACurrentMediaTime() + 0.32
        wakeInteractive(duration: 1.5)
    }

    // MARK: - 内部排版与同步

    private func syncManualGlowGlyphs() {
        let marks = manualGlowBackup[currentManualGlowTrackKey] ?? []
        manualGlowGlyphs = MetalManualGlowResolver.resolveGlyphs(choices: glowChoices, marks: marks)
        manualGlowVersion &+= 1
    }

    private func resetScroll() {
        pendingTap = nil
        guard let r = renderer else { return }
        let time = clock.getTime()
        let layout = r.getPlaybackLayout(nowSec: time)
        let active = r.findActiveLineIndex(nowSec: time)
        let anchorDocY = layout.focus?.docY ?? (active < layout.lineYs.count ? layout.lineYs[active] : nil)
        scroll.reset(
            lineLayoutYs: layout.lineYs,
            viewportHeight: currentViewHeight,
            totalContentHeight: r.totalContentHeight,
            firstLineDocY: r.firstLineDocY,
            actualContentBottom: r.actualContentBottom,
            anchorDocY: anchorDocY
        )
        publishBrowsing()
    }

    private func publishBrowsing() {
        let nowBrowsing = scroll.isBrowsing
        if lastBrowsing != nowBrowsing {
            lastBrowsing = nowBrowsing
            onBrowsingChanged?(nowBrowsing)
        }
    }

    private func applyLayoutAndResizeIfReady() {
        guard let r = renderer, let view = mtkView else { return }
        let bounds = view.bounds
        let w = max(240.0, Double(bounds.width))
        let h = max(320.0, Double(bounds.height))
        currentViewWidth = w
        currentViewHeight = h

        let scale = Double(view.contentScaleFactor > 0 ? view.contentScaleFactor : targetContentScale())
        let fbW = max(2, Int(round(w * scale)))
        let fbH = max(2, Int(round(h * scale)))

        let left = min(w * 0.4, max(0, leftInsetPx))
        let right = min(w * 0.4, max(0, rightInsetPx))
        let top = min(0.55, max(0, topInsetPx / h))
        let bottom = min(0.86 - top, max(0, bottomInsetPx / h))
        scroll.setAnchorYRatio(max(0.25, top + 0.08))

        r.resize(cssWidth: w, cssHeight: h, drawableWidth: fbW, drawableHeight: fbH, config: config)
        let stageLayout = MetalStageLayout(
            contentLeftPx: left,
            contentWidthPx: max(0, w - left - right),
            edgeTopStart: top > 0 ? top : nil,
            edgeTopSolid: top > 0 ? (top + 0.06) : nil,
            edgeBotSolid: bottom > 0 ? (1.0 - bottom - 0.06) : nil,
            edgeBotEnd: bottom > 0 ? (1.0 - bottom) : nil,
            showTranslation: showTranslation,
            mobileTypography: true,
            widescreen: false
        )
        _ = r.setStageLayout(stageLayout, config: config)
        scroll.updateLayoutMetrics(
            lineLayoutYs: r.lineDocYs,
            viewportHeight: h,
            totalContentHeight: r.totalContentHeight,
            firstLineDocY: r.firstLineDocY,
            actualContentBottom: r.actualContentBottom
        )
    }

    private func decodeImageFromDataUrl(_ dataUrl: String) -> UIImage? {
        guard let comma = dataUrl.firstIndex(of: ",") else { return nil }
        let b64 = String(dataUrl[dataUrl.index(after: comma)...])
        guard let data = Data(base64Encoded: b64) else { return nil }
        return UIImage(data: data)
    }

    // MARK: - MTKViewDelegate (原生 120Hz 渲染循环)

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        applyLayoutAndResizeIfReady()
    }

    func draw(in view: MTKView) {
        guard !pausedVisual, let r = renderer else { return }
        let nowPerfSec = CACurrentMediaTime()
        let dtSec = min(0.05, max(0.0005, nowPerfSec - (lastFramePerfSec ?? (nowPerfSec - (1.0 / 120.0)))))
        lastFramePerfSec = nowPerfSec

        // 120Hz 锁帧原生惯性减速（与渲染帧完美同步，零抖动）
        if !isTouchingPan && abs(inertiaVelocityPtPerSec) > 12 {
            if nowPerfSec >= suppressScrollUntil {
                let stepPx = inertiaVelocityPtPerSec * dtSec
                scroll.applyUserScroll(deltaY: stepPx, nowPerfSec: nowPerfSec, direct: true)
                lastScrollMotionPerfSec = nowPerfSec
            }
            let decay = pow(0.998, dtSec * 1000.0)
            inertiaVelocityPtPerSec *= decay
            if abs(inertiaVelocityPtPerSec) <= 12 {
                inertiaVelocityPtPerSec = 0
            }
        }

        // 原版 Apple Music 滚动条逻辑：仅在手指滑动与惯性滚动期间浮现，静止约 0.5s 后平滑淡出（不在静止读词时滞留）
        let wantsIndicator = scroll.isBrowsing && (
            isTouchingPan
            || abs(inertiaVelocityPtPerSec) > 15
            || (nowPerfSec - lastScrollMotionPerfSec) < 0.50
        )
        let targetIndicatorAlpha = wantsIndicator ? 1.0 : 0.0
        let indicatorRate = wantsIndicator ? 24.0 : 7.5
        scrollIndicatorAlpha += (targetIndicatorAlpha - scrollIndicatorAlpha) * (1.0 - exp(-indicatorRate * dtSec))
        if scrollIndicatorAlpha < 0.004 && !wantsIndicator {
            scrollIndicatorAlpha = 0
        }

        let nowSec = clock.getTime(nowSec: nowPerfSec)
        let activeLineIndex = r.findActiveLineIndex(nowSec: nowSec)
        if let tap = pendingTap, nowPerfSec >= tap.expiresAt {
            pendingTap = nil
        }

        let layout: MetalLyricRenderer.PlaybackLyricLayout? = pendingTap != nil ? nil : r.getPlaybackLayout(nowSec: nowSec)
        scroll.step(
            dtSec: dtSec,
            nowPerfSec: nowPerfSec,
            activeLineIndex: pendingTap?.lineIndex ?? activeLineIndex,
            lineLayoutYs: layout?.lineYs ?? r.lineDocYs,
            config: config,
            interludeFocus: layout?.focus
        )

        r.renderFrame(
            in: view,
            nowSec: nowSec,
            elapsedPerfSec: nowPerfSec,
            dtSec: dtSec,
            activeLineIndex: activeLineIndex,
            scrollEngine: scroll,
            config: config,
            scrollIndicatorAlpha: scrollIndicatorAlpha
        )
        publishBrowsing()
        updatePreferredFrameRate(nowPerfSec: nowPerfSec)
    }

    // MARK: - 原生零延迟 120Hz 滑动与轻点手势

    private func stopInertia() {
        inertiaVelocityPtPerSec = 0
        isTouchingPan = false
    }

    @objc private func handlePan(_ gr: UIPanGestureRecognizer) {
        guard let view = gr.view else { return }
        let now = CACurrentMediaTime()
        let pt = gr.location(in: view)

        switch gr.state {
        case .began:
            stopInertia()
            isTouchingPan = true
            panLastY = pt.y
            panDirectionAccumulator = 0
            lastReportedHideControls = nil
            lastScrollMotionPerfSec = now
            wakeInteractive(duration: 2.0)
        case .changed:
            let delta = Double(pt.y - panLastY)
            panLastY = pt.y
            if abs(delta) > 0.01 && now >= suppressScrollUntil {
                pendingTap = nil
                let scrollStep = -delta // 正值=向下翻看后续歌词，负值=向上回翻前面歌词
                scroll.applyUserScroll(deltaY: scrollStep, nowPerfSec: now, direct: true)
                lastScrollMotionPerfSec = now
                publishBrowsing()

                // 对齐原版 Apple Music 播控显隐逻辑：
                // - 仅在大范围向下翻看后续歌词（累计下滑 >= 110pt）时才隐藏播控，轻滑微调绝不误收起；
                // - 向上回翻前面歌词（累计上滑 >= 32pt）则自然唤出播控。
                if (panDirectionAccumulator > 0 && scrollStep < 0) || (panDirectionAccumulator < 0 && scrollStep > 0) {
                    panDirectionAccumulator = scrollStep
                } else {
                    panDirectionAccumulator += scrollStep
                }
                if panDirectionAccumulator >= 110.0 && lastReportedHideControls != true {
                    lastReportedHideControls = true
                    onScrollControlsVisibilityChanged?(true)
                } else if panDirectionAccumulator <= -32.0 && lastReportedHideControls != false {
                    lastReportedHideControls = false
                    onScrollControlsVisibilityChanged?(false)
                }
            }
            wakeInteractive(duration: 2.0)
        case .ended, .cancelled, .failed:
            isTouchingPan = false
            let vy = Double(gr.velocity(in: view).y)
            let clamped = max(-4200.0, min(4200.0, -vy))
            if abs(clamped) > 60 && now >= suppressScrollUntil {
                inertiaVelocityPtPerSec = clamped
                // 松手时若存在明确的大幅度向下快甩（速度 >= 520pt/s 且本次已向下拖过 44pt），也顺滑收起播控
                if clamped >= 520.0 && panDirectionAccumulator >= 44.0 && lastReportedHideControls != true {
                    lastReportedHideControls = true
                    onScrollControlsVisibilityChanged?(true)
                }
                wakeInteractive(duration: 2.2)
            }
        default:
            break
        }
    }

    @objc private func handleTap(_ gr: UITapGestureRecognizer) {
        guard gr.state == .ended, let view = gr.view else { return }
        onCanvasTap?()
        guard let r = renderer, !lines.isEmpty, !currentTrackId.isEmpty else { return }
        let pt = gr.location(in: view)
        // 顶部抬头区域不触发歌词点选跳转
        if pt.y < 130 { return }
        let hitIndex = r.hitTestLine(y: Double(pt.y), x: Double(pt.x), springStates: scroll.states)
        guard hitIndex >= 0, hitIndex < lines.count else { return }

        stopInertia()
        let line = lines[hitIndex]
        pendingTap = (hitIndex, CACurrentMediaTime() + 1.0)
        scroll.exitBrowsing(targetLineIdx: hitIndex)
        publishBrowsing()
        wakeInteractive(duration: 2.0)
        onSeek?(line.startTime, currentTrackId)
    }

    // MARK: - UIGestureRecognizerDelegate

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGesture, let pan = gestureRecognizer as? UIPanGestureRecognizer, let view = pan.view {
            let loc = pan.location(in: view)
            // 顶部 168pt 抬头区让给系统原生 Zoom 下拉收起
            if loc.y < 168 { return false }
            let vel = pan.velocity(in: view)
            return abs(vel.y) >= abs(vel.x) * 0.65
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGesture,
           otherGestureRecognizer !== tapGesture,
           otherGestureRecognizer is UIPanGestureRecognizer {
            return true
        }
        return false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === tapGesture && otherGestureRecognizer !== panGesture {
            return true
        }
        return false
    }
}

struct MetalLyricStageView: UIViewRepresentable {
    let controller: MetalLyricStageController

    func makeUIView(context: Context) -> MTKView {
        controller.makeOrReuseMTKView()
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        // 单实例 MTKView 保活，状态由 MetalLyricStageController 增量同步
    }
}
