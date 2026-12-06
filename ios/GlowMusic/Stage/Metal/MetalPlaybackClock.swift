import Foundation
import QuartzCore

// MARK: - 严格单调锁相时钟（1:1 翻译自 src/core/clock.ts external 模式，原生支持 120Hz 零回跳插值与拖动实时对齐）

final class MetalPlaybackClock {
    private var duration: Double = 180
    private var playing: Bool = false
    private var timeOffsetSec: Double = 0

    private var lastTickSec: Double = CACurrentMediaTime()
    private var currentSec: Double = 0

    private var externalTargetAnchorSec: Double = 0
    private var externalTargetAnchorTime: Double = CACurrentMediaTime()
    private var hasExternalTarget: Bool = false
    private var lastExternalSeq: Int = -1
    private var lastExternalTrackKey: String = ""
    private var externalCalibrated: Bool = false

    func setTimeOffset(_ offsetSec: Double) {
        timeOffsetSec = offsetSec.isFinite ? offsetSec : 0
    }

    func loadExternal(durationSec: Double, initialPositionSec: Double = 0, isPlaying: Bool = false) {
        let now = CACurrentMediaTime()
        duration = max(1.0, durationSec > 0 ? durationSec : 180.0)
        playing = isPlaying
        currentSec = max(0, min(duration, initialPositionSec))
        lastTickSec = now
        externalTargetAnchorSec = currentSec
        externalTargetAnchorTime = now
        hasExternalTarget = false
        lastExternalSeq = -1
        externalCalibrated = false
    }

    private func hardSnapExternal(positionSec: Double, now: Double, calibrated: Bool) {
        let pos = max(0, min(duration, positionSec))
        currentSec = pos
        lastTickSec = now
        externalTargetAnchorSec = pos
        externalTargetAnchorTime = now
        hasExternalTarget = true
        externalCalibrated = calibrated
    }

    func syncExternal(
        positionSec: Double,
        isPlaying: Bool,
        durationSec: Double,
        timelineSeq: Int,
        positionCalibrated: Bool,
        trackKey: String
    ) {
        let now = CACurrentMediaTime()
        if durationSec > 1 {
            duration = durationSec
        }

        if playing {
            _ = getRawTime(nowSec: now)
        }

        if !trackKey.isEmpty && trackKey != lastExternalTrackKey {
            lastExternalTrackKey = trackKey
            lastExternalSeq = timelineSeq
            hardSnapExternal(positionSec: positionSec, now: now, calibrated: positionCalibrated)
            playing = isPlaying
            return
        }

        if isPlaying && playing && timelineSeq >= 0 && timelineSeq == lastExternalSeq && hasExternalTarget {
            return
        }

        let drift = positionSec - currentSec
        if !isPlaying || !playing {
            // 暂停/拖动预览/状态翻转立即精确对齐（双向支持，零延迟）
            hardSnapExternal(positionSec: positionSec, now: now, calibrated: positionCalibrated)
        } else if abs(drift) > 1.85 {
            hardSnapExternal(positionSec: positionSec, now: now, calibrated: positionCalibrated)
        } else if positionCalibrated {
            externalTargetAnchorSec = max(0, positionSec)
            externalTargetAnchorTime = now
            hasExternalTarget = true
            externalCalibrated = true
        } else if !externalCalibrated {
            externalTargetAnchorSec = max(0, positionSec)
            externalTargetAnchorTime = now
            hasExternalTarget = true
        }

        if timelineSeq >= 0 {
            lastExternalSeq = timelineSeq
        }
        playing = isPlaying
    }

    var isPlaying: Bool { playing }

    func getRawTime(nowSec: Double = CACurrentMediaTime()) -> Double {
        if !playing {
            lastTickSec = nowSec
            return currentSec
        }

        let dtSec = max(0, min(0.12, nowSec - lastTickSec))
        lastTickSec = nowSec

        var rate = 1.0
        if hasExternalTarget {
            let targetNow = externalTargetAnchorSec + (nowSec - externalTargetAnchorTime)
            let err = targetNow - currentSec
            if abs(err) > 0.025 {
                rate = max(0.84, min(1.22, 1.0 + err * 0.72))
            }
        }
        let next = max(currentSec, min(duration, currentSec + dtSec * rate))
        currentSec = next
        return next
    }

    func getTime(nowSec: Double = CACurrentMediaTime()) -> Double {
        max(0, getRawTime(nowSec: nowSec) + timeOffsetSec)
    }
}
