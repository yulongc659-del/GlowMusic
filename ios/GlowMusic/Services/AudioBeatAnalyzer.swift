import Accelerate
import AVFoundation
import Foundation
import MediaToolbox
import os

/// 音频三频段实时能量与原版 LFO 双轨分析器（对齐 Apple Music `ShaderFallbackKit.SpectrumAnalysis` & `Calculator`）：
/// - 直连流 / 本地音频（网易云 / QQ / 酷狗 / 本地，走 AVPlayer）：通过官方公开 `MTAudioProcessingTap` + `vDSP` FFT
///   实时提取 20–300Hz (Bass) / 300–3500Hz (Mid) / 3500–24000Hz (Hi) 三频段能量，鼓点瞬态快起慢落；
/// - Apple Music DRM 系统音源 / 离线演示：自动回退至原版 `ShaderFallback.Calculator` (`0x8c7180..0x8c7320`)
///   三路有机 LFO 律动，保证所有音源背景角落都自然灵动。
final class AudioBeatAnalyzer: @unchecked Sendable {
    static let shared = AudioBeatAnalyzer()

    struct Bands: Equatable, Sendable {
        var bass: Float
        var mid: Float
        var hi: Float
        var isLive: Bool

        static let zero = Bands(bass: 0, mid: 0, hi: 0, isLive: false)
    }

    private struct LiveState {
        var bass: Float = 0
        var mid: Float = 0
        var hi: Float = 0
        var updatedAtSec: Double = -.infinity
        var activeGeneration: UInt64 = 0
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: LiveState())
    private var smoothedBass: Float = 0
    private var smoothedMid: Float = 0
    private var smoothedHi: Float = 0

    init() {}

    /// 停播或切换到非 AVPlayer 音源（如 Apple Music 系统音源 / 演示时钟）时立即释放实时音频状态
    func markLiveAudioInactive() {
        stateLock.withLock { st in
            st.activeGeneration &+= 1
            st.bass = 0
            st.mid = 0
            st.hi = 0
            st.updatedAtSec = -.infinity
        }
    }

    /// 异步为当前 `AVPlayerItem` 挂载非破坏性 `MTAudioProcessingTap`（仅分析 PCM，不修改音量与输出信号）
    @MainActor
    func attachTap(to item: AVPlayerItem) {
        let gen: UInt64 = stateLock.withLock { st in
            st.activeGeneration &+= 1
            st.bass = 0
            st.mid = 0
            st.hi = 0
            st.updatedAtSec = -.infinity
            return st.activeGeneration
        }

        let asset = item.asset
        Task { @MainActor [weak item] in
            guard let tracks = try? await asset.loadTracks(withMediaType: .audio),
                  let audioTrack = tracks.first,
                  let item else {
                return
            }
            let stillActive = AudioBeatAnalyzer.shared.stateLock.withLock { $0.activeGeneration == gen }
            guard stillActive else { return }

            let tapContext = AudioTapDSPContext(analyzer: AudioBeatAnalyzer.shared, generation: gen)
            let retainedClientInfo = Unmanaged.passRetained(tapContext)
            var callbacks = MTAudioProcessingTapCallbacks(
                version: kMTAudioProcessingTapCallbacksVersion_0,
                clientInfo: retainedClientInfo.toOpaque(),
                init: audioTapInit,
                finalize: audioTapFinalize,
                prepare: audioTapPrepare,
                unprepare: audioTapUnprepare,
                process: audioTapProcess
            )

            var tapOut: MTAudioProcessingTap?
            let status = MTAudioProcessingTapCreate(
                kCFAllocatorDefault,
                &callbacks,
                kMTAudioProcessingTapCreationFlag_PostEffects,
                &tapOut
            )
            guard status == noErr, let tap = tapOut else {
                retainedClientInfo.release()
                return
            }

            let params = AVMutableAudioMixInputParameters(track: audioTrack)
            params.audioTapProcessor = tap
            let mix = AVMutableAudioMix()
            mix.inputParameters = [params]
            item.audioMix = mix
        }
    }

    fileprivate func pushLiveSample(generation: UInt64, bass: Float, mid: Float, hi: Float, nowSec: Double) {
        stateLock.withLock { st in
            guard st.activeGeneration == generation else { return }
            st.bass = bass
            st.mid = mid
            st.hi = hi
            st.updatedAtSec = nowSec
        }
    }

    /// 每帧在渲染线程调用（零分配、纳秒级锁读取），返回平滑后的三频段 [0..1] 能量
    func sampleFrame(dtSec: Double, timeSec: Double, isPlaying: Bool) -> Bands {
        let now = CACurrentMediaTime()
        let live = stateLock.withLock { st -> (bass: Float, mid: Float, hi: Float, active: Bool) in
            let fresh = (now - st.updatedAtSec) < 0.45
            return (st.bass, st.mid, st.hi, fresh)
        }

        let targetBass: Float
        let targetMid: Float
        let targetHi: Float
        let isLiveNow: Bool

        if !isPlaying {
            targetBass = 0
            targetMid = 0
            targetHi = 0
            isLiveNow = false
        } else if live.active {
            targetBass = live.bass
            targetMid = live.mid
            targetHi = live.hi
            isLiveNow = true
        } else {
            // 原版 Apple Music `ShaderFallback.Calculator` (`0x8c724c..0x8c7320`) LFO 兜底：
            // 供 Apple Music DRM 系统音源与离线演示提供柔和有机的背景律动
            let lfo = Self.computeAppleFallbackLFO(timeSec: timeSec)
            targetBass = lfo.bass
            targetMid = lfo.mid
            targetHi = lfo.hi
            isLiveNow = false
        }

        let safeDt = Float(max(0.001, min(0.05, dtSec)))
        // 鼓点快起利落回落包络：上升 30/s 瞬时踩点，回落 8.5/s 让每一拍之间有清晰起伏对比
        let bassRate: Float = targetBass > smoothedBass ? 30.0 : 8.5
        let midRate: Float = targetMid > smoothedMid ? 20.0 : 6.5
        let hiRate: Float = targetHi > smoothedHi ? 18.0 : 6.5

        smoothedBass += (targetBass - smoothedBass) * (1.0 - exp(-bassRate * safeDt))
        smoothedMid += (targetMid - smoothedMid) * (1.0 - exp(-midRate * safeDt))
        smoothedHi += (targetHi - smoothedHi) * (1.0 - exp(-hiRate * safeDt))

        if smoothedBass < 0.001 && targetBass == 0 { smoothedBass = 0 }
        if smoothedMid < 0.001 && targetMid == 0 { smoothedMid = 0 }
        if smoothedHi < 0.001 && targetHi == 0 { smoothedHi = 0 }

        return Bands(
            bass: max(0, min(1, smoothedBass)),
            mid: max(0, min(1, smoothedMid)),
            hi: max(0, min(1, smoothedHi)),
            isLive: isLiveNow
        )
    }

    /// 复刻 Apple Music `ShaderFallback.Calculator` 三路有机 LFO 兜底（增强律动动态范围，确保 DRM 系统音源肉眼可见四角呼吸）
    static func computeAppleFallbackLFO(timeSec t: Double, bassAmount: Double = 0.88) -> Bands {
        let primary = 0.5 * (sin(t * 1.45) + 1.0)
        let accent = 0.5 * (sin(t * 2.90 + 0.6) + 1.0)
        let beatPulse = pow(primary, 1.8) * 0.72 + pow(accent, 2.4) * 0.28
        let lfoBass = 0.06 + (bassAmount - 0.06) * beatPulse

        let sMid = sin(t * 1.05 + 0.9)
        let shapedMid = (sMid >= 0 ? 1.0 : -1.0) * sqrt(abs(sMid))
        let lfoMid = 0.12 + 0.76 * (0.5 * (shapedMid + 1.0))

        let sHi = sin(t * 1.85 + 1.7)
        let shapedHi = (sHi >= 0 ? 1.0 : -1.0) * pow(abs(sHi), 0.75)
        let lfoHi = 0.15 + 0.75 * (0.5 * (shapedHi + 1.0))

        return Bands(
            bass: Float(max(0, min(1, lfoBass))),
            mid: Float(max(0, min(1, lfoMid))),
            hi: Float(max(0, min(1, lfoHi))),
            isLive: false
        )
    }
}

// MARK: - 音频线程零分配 vDSP 512 点实数 FFT 上下文（对齐 Apple 20–300 / 300–3500 / 3500–24000 Hz 频段）

private final class AudioTapDSPContext {
    let analyzer: AudioBeatAnalyzer
    let generation: UInt64

    static let fftSize = 512
    static let halfSize = 256
    static let log2n: vDSP_Length = 9

    var sampleRate: Double = 44100.0
    var fftSetup: FFTSetup?
    var hannWindow: [Float]
    var monoBuffer: [Float]
    var realBuffer: [Float]
    var imagBuffer: [Float]
    var magnitudes: [Float]
    var slowBassFloor: Float = 0.12

    init(analyzer: AudioBeatAnalyzer, generation: UInt64) {
        self.analyzer = analyzer
        self.generation = generation
        self.fftSetup = vDSP_create_fftsetup(Self.log2n, FFTRadix(kFFTRadix2))
        self.hannWindow = [Float](repeating: 0, count: Self.fftSize)
        vDSP_hann_window(&self.hannWindow, vDSP_Length(Self.fftSize), Int32(vDSP_HANN_NORM))
        self.monoBuffer = [Float](repeating: 0, count: Self.fftSize)
        self.realBuffer = [Float](repeating: 0, count: Self.halfSize)
        self.imagBuffer = [Float](repeating: 0, count: Self.halfSize)
        self.magnitudes = [Float](repeating: 0, count: Self.halfSize)
    }

    deinit {
        if let setup = fftSetup {
            vDSP_destroy_fftsetup(setup)
        }
    }

    func analyze(bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        guard frameCount > 0, let setup = fftSetup else { return }
        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        guard !abl.isEmpty else { return }

        let copyCount = min(Self.fftSize, frameCount)
        if copyCount < Self.fftSize {
            for i in copyCount..<Self.fftSize { monoBuffer[i] = 0 }
        }

        // 提取浮点单声道混合（兼容非交错双声道与交错 Float32 PCM）
        if abl.count >= 2,
           let leftRaw = abl[0].mData,
           let rightRaw = abl[1].mData,
           abl[0].mDataByteSize >= UInt32(copyCount * MemoryLayout<Float>.stride),
           abl[1].mDataByteSize >= UInt32(copyCount * MemoryLayout<Float>.stride) {
            let lPtr = leftRaw.assumingMemoryBound(to: Float.self)
            let rPtr = rightRaw.assumingMemoryBound(to: Float.self)
            for i in 0..<copyCount {
                monoBuffer[i] = 0.5 * (lPtr[i] + rPtr[i])
            }
        } else if let firstRaw = abl[0].mData {
            let channels = max(1, Int(abl[0].mNumberChannels))
            let totalFloats = Int(abl[0].mDataByteSize) / MemoryLayout<Float>.stride
            let availFrames = min(copyCount, totalFloats / channels)
            let ptr = firstRaw.assumingMemoryBound(to: Float.self)
            if channels == 1 {
                for i in 0..<availFrames { monoBuffer[i] = ptr[i] }
            } else {
                let invCh = 1.0 / Float(channels)
                for i in 0..<availFrames {
                    var sum: Float = 0
                    let base = i * channels
                    for c in 0..<channels { sum += ptr[base + c] }
                    monoBuffer[i] = sum * invCh
                }
            }
            if availFrames < Self.fftSize {
                for i in availFrames..<Self.fftSize { monoBuffer[i] = 0 }
            }
        } else {
            return
        }

        // Hann 窗 + 实数 FFT
        vDSP_vmul(monoBuffer, 1, hannWindow, 1, &monoBuffer, 1, vDSP_Length(Self.fftSize))
        realBuffer.withUnsafeMutableBufferPointer { rBuf in
            imagBuffer.withUnsafeMutableBufferPointer { iBuf in
                guard let rBase = rBuf.baseAddress, let iBase = iBuf.baseAddress else { return }
                var split = DSPSplitComplex(realp: rBase, imagp: iBase)
                monoBuffer.withUnsafeBytes { rawBytes in
                    guard let complexPtr = rawBytes.bindMemory(to: DSPComplex.self).baseAddress else { return }
                    vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(Self.halfSize))
                }
                vDSP_fft_zrip(setup, &split, 1, Self.log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(Self.halfSize))
            }
        }

        let binHz = max(1.0, sampleRate / Double(Self.fftSize))
        func bandNorm(loHz: Double, hiHz: Double) -> Float {
            let b0 = max(1, Int(floor(loHz / binHz)))
            let b1 = min(Self.halfSize - 1, max(b0, Int(ceil(hiHz / binHz))))
            var sum: Float = 0
            for b in b0...b1 { sum += magnitudes[b] }
            let avgPower = sum / Float(max(1, b1 - b0 + 1))
            let rms = sqrt(max(1e-12, avgPower)) / Float(Self.fftSize)
            let db = 20.0 * log10f(max(1e-6, rms))
            // 映射 [-54 dB .. -12 dB] -> [0..1]
            return max(0, min(1, (db + 54.0) / 42.0))
        }

        // Apple `SpectrumAnalysis` (`0x8c2420..0x8c2474`) 三频段切分
        let rawBass = bandNorm(loHz: 20, hiHz: 300)
        let rawMid = bandNorm(loHz: 300, hiHz: 3500)
        let rawHi = bandNorm(loHz: 3500, hiHz: 24000)

        // 低频鼓点瞬态增强：压低稳态底噪、放大底鼓瞬态冲击，让每一下鼓点都能拉开清晰明暗与形变对比
        slowBassFloor += (rawBass - slowBassFloor) * 0.08
        let transient = max(0, rawBass - slowBassFloor * 0.88)
        let punch = powf(min(1.0, transient * 3.1), 0.82)
        let bass = max(0, min(1, rawBass * 0.35 + punch * 0.92))

        analyzer.pushLiveSample(
            generation: generation,
            bass: bass,
            mid: rawMid,
            hi: rawHi,
            nowSec: CACurrentMediaTime()
        )
    }
}

private func audioTapInit(
    tap: MTAudioProcessingTap,
    clientInfo: UnsafeMutableRawPointer?,
    tapStorageOut: UnsafeMutablePointer<UnsafeMutableRawPointer?>
) {
    tapStorageOut.pointee = clientInfo
}

private func audioTapFinalize(tap: MTAudioProcessingTap) {
    let storage = MTAudioProcessingTapGetStorage(tap)
    Unmanaged<AudioTapDSPContext>.fromOpaque(storage).release()
}

private func audioTapPrepare(
    tap: MTAudioProcessingTap,
    maxFrames: CMItemCount,
    processingFormat: UnsafePointer<AudioStreamBasicDescription>
) {
    let storage = MTAudioProcessingTapGetStorage(tap)
    let ctx = Unmanaged<AudioTapDSPContext>.fromOpaque(storage).takeUnretainedValue()
    let sr = processingFormat.pointee.mSampleRate
    if sr > 8000 && sr.isFinite {
        ctx.sampleRate = sr
    }
}

private func audioTapUnprepare(tap: MTAudioProcessingTap) {
    let storage = MTAudioProcessingTapGetStorage(tap)
    let ctx = Unmanaged<AudioTapDSPContext>.fromOpaque(storage).takeUnretainedValue()
    ctx.slowBassFloor = 0.12
}

private func audioTapProcess(
    tap: MTAudioProcessingTap,
    numberFrames: CMItemCount,
    flags: MTAudioProcessingTapFlags,
    bufferListInOut: UnsafeMutablePointer<AudioBufferList>,
    numberFramesOut: UnsafeMutablePointer<CMItemCount>,
    flagsOut: UnsafeMutablePointer<MTAudioProcessingTapFlags>
) {
    var timeRange = CMTimeRange.zero
    let status = MTAudioProcessingTapGetSourceAudio(
        tap,
        numberFrames,
        bufferListInOut,
        flagsOut,
        &timeRange,
        numberFramesOut
    )
    guard status == noErr else { return }
    let frames = Int(numberFramesOut.pointee)
    guard frames > 0 else { return }
    let storage = MTAudioProcessingTapGetStorage(tap)
    let ctx = Unmanaged<AudioTapDSPContext>.fromOpaque(storage).takeUnretainedValue()
    ctx.analyze(bufferList: bufferListInOut, frameCount: frames)
}
