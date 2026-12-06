import Foundation

// MARK: - 级联波浪弹簧滚动引擎（1:1 翻译自 src/core/engine/physics.ts，支持 120Hz 原生 ProMotion）

struct MetalLineSpringState {
    var y: Double
    var vy: Double
    var targetY: Double
    var delayedTargetY: Double
    var activateAtSec: Double
    var blur: Double
    var opacity: Double
    var scale: Double
}

struct MetalInterludeScrollFocus {
    var docY: Double = 0
    var nextLineIndex: Int = 0
    var weight: Double = 0
    var gapPx: Double = 0
}

final class MetalCascadeSpringScrollEngine {
    private struct LyricFocusLevel {
        let blurFraction: Double
        let opacity: Double
    }

    private static let sungLyricFocus: [LyricFocusLevel] = [
        LyricFocusLevel(blurFraction: 0.44, opacity: 0.56),
        LyricFocusLevel(blurFraction: 0.68, opacity: 0.43),
        LyricFocusLevel(blurFraction: 0.84, opacity: 0.34),
        LyricFocusLevel(blurFraction: 0.96, opacity: 0.28),
        LyricFocusLevel(blurFraction: 1.00, opacity: 0.22),
    ]

    private static let upcomingLyricFocus: [LyricFocusLevel] = [
        LyricFocusLevel(blurFraction: 0.24, opacity: 0.68),
        LyricFocusLevel(blurFraction: 0.56, opacity: 0.52),
        LyricFocusLevel(blurFraction: 0.80, opacity: 0.39),
        LyricFocusLevel(blurFraction: 0.94, opacity: 0.30),
        LyricFocusLevel(blurFraction: 1.00, opacity: 0.22),
    ]

    private(set) var states: [MetalLineSpringState] = []
    private var activeLineIndex: Int = 0
    private var lastAnchorLineIndex: Int = -1
    private var focusInitialized: Bool = false

    private(set) var isBrowsing: Bool = false
    private(set) var isScrubbing: Bool = false
    private var scrubScrollOffsetY: Double = 0
    private var browseOffsetY: Double = 0
    private var browseVelocityY: Double = 0
    private var directBrowseOriginY: Double?
    private var lastInteractionPerfSec: Double = 0
    private var totalContentHeight: Double = 1000
    private var firstLineDocY: Double = 12
    private var actualContentBottom: Double = 600
    private var interludeGapPx: Double = 0
    private var viewportHeight: Double = 800
    private var anchorYRatio: Double = 0.25

    func setAnchorYRatio(_ ratio: Double) {
        if ratio.isFinite {
            anchorYRatio = max(0.1, min(0.6, ratio))
        }
    }

    func reset(
        lineLayoutYs: [Double],
        viewportHeight: Double,
        totalContentHeight: Double,
        firstLineDocY: Double = 12,
        actualContentBottom: Double? = nil,
        anchorDocY: Double? = nil
    ) {
        self.viewportHeight = viewportHeight
        self.totalContentHeight = totalContentHeight
        self.firstLineDocY = firstLineDocY
        self.actualContentBottom = actualContentBottom ?? max(firstLineDocY, totalContentHeight - viewportHeight * 0.55)
        self.interludeGapPx = 0
        self.activeLineIndex = 0
        self.lastAnchorLineIndex = 0
        self.focusInitialized = false
        self.isBrowsing = false
        self.isScrubbing = false
        self.browseVelocityY = 0
        self.directBrowseOriginY = nil

        let anchorY = viewportHeight * anchorYRatio
        let effectiveAnchor = anchorDocY ?? lineLayoutYs.first
        let baseScroll = effectiveAnchor.map { $0 - anchorY } ?? 0
        self.browseOffsetY = baseScroll
        self.scrubScrollOffsetY = baseScroll

        self.states = lineLayoutYs.map { ly in
            let y = ly - baseScroll
            return MetalLineSpringState(
                y: y,
                vy: 0,
                targetY: y,
                delayedTargetY: y,
                activateAtSec: 0,
                blur: 0,
                opacity: 1,
                scale: 1
            )
        }
    }

    func updateLayoutMetrics(
        lineLayoutYs: [Double],
        viewportHeight: Double,
        totalContentHeight: Double,
        firstLineDocY: Double = 12,
        actualContentBottom: Double? = nil
    ) {
        self.viewportHeight = viewportHeight
        self.totalContentHeight = totalContentHeight
        self.firstLineDocY = firstLineDocY
        self.actualContentBottom = actualContentBottom ?? max(firstLineDocY, totalContentHeight - viewportHeight * 0.55)
        if states.count != lineLayoutYs.count {
            reset(
                lineLayoutYs: lineLayoutYs,
                viewportHeight: viewportHeight,
                totalContentHeight: totalContentHeight,
                firstLineDocY: firstLineDocY,
                actualContentBottom: self.actualContentBottom
            )
        }
    }

    /// 精确歌词浏览滚动边界与当前归一化进度（确保末尾歌词始终留在可视区内，且滚动条与歌词位置严格 1:1 对应）
    var scrollableMetrics: (offset: Double, minScroll: Double, maxScroll: Double, contentSpan: Double) {
        let anchorY = viewportHeight * anchorYRatio
        let baseMin = firstLineDocY - anchorY
        let contentBottom = actualContentBottom + interludeGapPx
        let baseMax = max(baseMin, contentBottom - viewportHeight * 0.42)
        let contentSpan = max(1.0, contentBottom - firstLineDocY)
        return (browseOffsetY, baseMin, baseMax, contentSpan)
    }

    private func clampBrowseOffset(_ offsetY: Double) -> Double {
        let m = scrollableMetrics
        let minScroll = min(m.minScroll, directBrowseOriginY ?? Double.infinity)
        let maxScroll = max(minScroll, m.maxScroll, directBrowseOriginY ?? -Double.infinity)
        return max(minScroll, min(maxScroll, offsetY))
    }

    func applyUserScroll(deltaY: Double, nowPerfSec: Double, direct: Bool = false) {
        if !isBrowsing {
            isBrowsing = true
            browseVelocityY = 0
        }
        lastInteractionPerfSec = nowPerfSec
        directBrowseOriginY = direct ? (directBrowseOriginY ?? browseOffsetY) : nil
        browseOffsetY = clampBrowseOffset(browseOffsetY + deltaY)
        browseVelocityY = direct ? 0 : deltaY * 5.2
    }

    func exitBrowsing(targetLineIdx: Int? = nil) {
        isBrowsing = false
        browseVelocityY = 0
        directBrowseOriginY = nil
        if let targetLineIdx {
            lastAnchorLineIndex = -1
            activeLineIndex = targetLineIdx
        }
    }

    /// 进度条拖动模式开关：拖动期间关闭行级联延迟、全行刚性同步平滑滚动，彻底消除跨句叠行乱跳
    func setScrubbing(_ scrubbing: Bool) {
        guard isScrubbing != scrubbing else { return }
        isScrubbing = scrubbing
        if scrubbing {
            isBrowsing = false
            browseVelocityY = 0
            directBrowseOriginY = nil
            scrubScrollOffsetY = browseOffsetY
        } else {
            lastAnchorLineIndex = activeLineIndex
            for i in states.indices {
                states[i].vy = 0
                states[i].delayedTargetY = states[i].targetY
            }
        }
    }

    func step(
        dtSec: Double,
        nowPerfSec: Double,
        activeLineIndex: Int,
        lineLayoutYs: [Double],
        config: EngineConfigModel,
        interludeFocus: MetalInterludeScrollFocus?
    ) {
        let previousGapPx = interludeGapPx
        interludeGapPx = interludeFocus?.gapPx ?? 0
        if states.isEmpty || lineLayoutYs.isEmpty { return }

        let clampedDt = min(0.05, max(0.0005, dtSec))
        let anchorY = viewportHeight * anchorYRatio

        if isBrowsing && (nowPerfSec - lastInteractionPerfSec) > 4.2 {
            isBrowsing = false
            directBrowseOriginY = nil
            lastAnchorLineIndex = -1
        }
        let directBrowsing = (directBrowseOriginY != nil)

        let safeActive = max(0, min(lineLayoutYs.count - 1, activeLineIndex))
        let anchorChanged = (safeActive != lastAnchorLineIndex)
        self.activeLineIndex = safeActive

        let focusedScrollY = (interludeFocus?.docY ?? lineLayoutYs[safeActive]) - anchorY
        let count = min(states.count, lineLayoutYs.count)

        if isScrubbing {
            // 拖动进度条时由单一平滑滚动偏移刚性驱动全部歌词行：间距绝对恒定、零行间追尾重叠、120Hz 丝滑追随
            let scrubLerp = 1.0 - exp(-22.0 * clampedDt)
            scrubScrollOffsetY += (focusedScrollY - scrubScrollOffsetY) * scrubLerp
            if abs(focusedScrollY - scrubScrollOffsetY) < 0.05 {
                scrubScrollOffsetY = focusedScrollY
            }
            browseOffsetY = scrubScrollOffsetY
            lastAnchorLineIndex = safeActive

            for i in 0..<count {
                let y = lineLayoutYs[i] - scrubScrollOffsetY
                states[i].y = y
                states[i].vy = 0
                states[i].targetY = y
                states[i].delayedTargetY = y
                states[i].activateAtSec = nowPerfSec

                let lineDist = abs(i - safeActive)
                var targetBlur = 0.0
                var targetOpacity = 1.0
                var targetScale = 1.0
                if lineDist > 0 {
                    let profile = (i < safeActive) ? Self.sungLyricFocus : Self.upcomingLyricFocus
                    let focus = profile[min(lineDist, profile.count) - 1]
                    targetBlur = config.maxDofBlurPx * focus.blurFraction
                    targetOpacity = focus.opacity
                    targetScale = max(0.955, 1.0 - Double(lineDist) * 0.011)
                }
                let blurLerp = 1.0 - exp(-20.0 * clampedDt)
                let opLerp = 1.0 - exp(-18.0 * clampedDt)
                states[i].blur += (targetBlur - states[i].blur) * blurLerp
                states[i].opacity += (targetOpacity - states[i].opacity) * opLerp
                states[i].scale += (targetScale - states[i].scale) * opLerp
            }
            focusInitialized = true
            return
        }

        if !isBrowsing {
            browseOffsetY = focusedScrollY
        } else if abs(browseVelocityY) > 0.25 || previousGapPx != interludeGapPx {
            let inertia = abs(browseVelocityY) > 0.25 ? browseVelocityY * clampedDt : 0
            browseOffsetY = clampBrowseOffset(browseOffsetY + inertia)
            browseVelocityY *= exp(-9.0 * clampedDt)
        }

        let cascadeDelaySec = config.lineCascadeDelayMs * 0.001
        let k = config.springStiffness
        let c = config.springDamping

        for i in 0..<count {
            let desiredY = isBrowsing
                ? (lineLayoutYs[i] - browseOffsetY)
                : (lineLayoutYs[i] - focusedScrollY)

            if directBrowsing {
                states[i].y += desiredY - states[i].targetY
            }
            states[i].targetY = desiredY

            if isBrowsing {
                states[i].delayedTargetY = desiredY
                states[i].activateAtSec = nowPerfSec
            } else if anchorChanged {
                let dist = abs(i - safeActive)
                states[i].activateAtSec = nowPerfSec + Double(min(dist, 9)) * cascadeDelaySec
            }

            if nowPerfSec >= states[i].activateAtSec {
                states[i].delayedTargetY = states[i].targetY
            }
        }

        if anchorChanged && !isBrowsing {
            lastAnchorLineIndex = safeActive
        }

        let maxStep = 1.0 / 240.0
        let subSteps = max(1, Int(ceil(clampedDt / maxStep)))
        let h = clampedDt / Double(subSteps)

        let browseK = directBrowsing ? max(k * 10.0, 1800.0) : max(k * 1.6, 280.0)
        let browseC = 2.0 * sqrt(browseK) * 1.02

        let effK = isBrowsing ? browseK : k
        let effC = isBrowsing ? browseC : c

        for i in 0..<count {
            var y = states[i].y
            var vy = states[i].vy
            let target = states[i].delayedTargetY

            for _ in 0..<subSteps {
                let force = effK * (target - y) - effC * vy
                vy += force * h
                y += vy * h
            }

            if abs(target - y) < 0.002 && abs(vy) < 0.01 {
                y = target
                vy = 0
            }
            states[i].y = y
            states[i].vy = vy

            let lineDist = abs(i - safeActive)
            var targetBlur = 0.0
            var targetOpacity = 1.0
            var targetScale = 1.0

            if isBrowsing {
                targetOpacity = (i == safeActive) ? 1.0 : 0.78
            } else {
                if lineDist > 0 {
                    let profile = (i < safeActive) ? Self.sungLyricFocus : Self.upcomingLyricFocus
                    let focus = profile[min(lineDist, profile.count) - 1]
                    targetBlur = config.maxDofBlurPx * focus.blurFraction
                    targetOpacity = focus.opacity
                    targetScale = max(0.955, 1.0 - Double(lineDist) * 0.011)
                }
                if let interludeFocus {
                    let relative = i - interludeFocus.nextLineIndex
                    let profile = (relative < 0) ? Self.sungLyricFocus : Self.upcomingLyricFocus
                    let dist = relative < 0 ? -relative : (relative + 1)
                    let focus = profile[min(dist, profile.count) - 1]
                    let weight = interludeFocus.weight
                    targetBlur += (config.maxDofBlurPx * focus.blurFraction - targetBlur) * weight
                    targetOpacity += (focus.opacity - targetOpacity) * weight
                    targetScale += (max(0.955, 1.0 - Double(dist) * 0.011) - targetScale) * weight
                }
            }

            if !focusInitialized {
                states[i].blur = targetBlur
                states[i].opacity = targetOpacity
                states[i].scale = targetScale
                continue
            }

            let blurRate = isBrowsing ? 24.0 : (targetBlur < states[i].blur ? 16.0 : 8.5)
            let blurLerp = 1.0 - exp(-blurRate * clampedDt)
            let opLerp = 1.0 - exp(-(isBrowsing ? 14.0 : 9.0) * clampedDt)
            states[i].blur += (targetBlur - states[i].blur) * blurLerp
            states[i].opacity += (targetOpacity - states[i].opacity) * opLerp
            states[i].scale += (targetScale - states[i].scale) * opLerp
        }
        focusInitialized = true
    }

    /// 判断弹簧是否仍有残余运动（用于暂停态智能降帧/休眠）
    var hasActiveMotion: Bool {
        if isBrowsing && abs(browseVelocityY) > 0.25 { return true }
        for st in states {
            if abs(st.targetY - st.y) > 0.08 || abs(st.vy) > 0.08 {
                return true
            }
        }
        return false
    }
}
