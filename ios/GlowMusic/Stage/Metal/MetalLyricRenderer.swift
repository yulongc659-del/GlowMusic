import Foundation
import Metal
import MetalKit
import QuartzCore
import simd
import UIKit

// MARK: - 原生 Metal 120Hz 歌词渲染引擎（1:1 翻译自 src/renderer/LyricEngineGL.ts + Apple Music 真实封面流体背景）

private struct MetalFluidUniforms {
    var fb0: SIMD4<Float>
    var fb1: SIMD4<Float>
    var fb2: SIMD4<Float>
    var fb3: SIMD4<Float>
    var resolution: SIMD2<Float>
    var time: Float
    var transitionMix: Float
    var scrimStrength: Float
    var bgSaturation: Float
    var bgContrast: Float
    var hasArtwork: Float
    var lyricsMode: Float
    var audioBass: Float = 0
    var audioMid: Float = 0
    var audioHi: Float = 0
    var whiteScrimAlpha: Float = 0.10
    var warpMix: Float = 0.5
    var isLandscape: Float = 0.0
    var pad0: Float = 0.0
}

private struct MetalBackdropKawaseUniforms {
    var halfPixel: SIMD2<Float>
    var offset: Float
    var pad: Float = 0
}

private struct MetalGlyphUniforms {
    var viewport: SIMD2<Float>
    var perspectiveDistance: Float
    var pad: Float = 0
    var edgeMask: SIMD4<Float>
}

private struct MetalGlowBlurUniforms {
    var stepUv: SIMD2<Float>
    var pad: SIMD2<Float> = .zero
}

private struct MetalBloomCompositeUniforms {
    var edgeMask: SIMD4<Float>
    var highlightColor: SIMD4<Float>
    var intensity: Float
    var tintMix: Float
    var pad: SIMD2<Float> = .zero
}

private struct MetalGlyphInstance {
    var rect: SIMD4<Float>
    var uvRect: SIMD4<Float>
    var anim: SIMD4<Float>
    var sweep: SIMD4<Float>
    var perspective: SIMD4<Float>
}

final class MetalLyricRenderer {
    // MARK: - 排版内部结构

    private struct LaidOutNoteGlyph {
        let startTime: Double
        let timing: MetalWordSpring.Timing
        let index: Int
        let stretchOffset: Double
        let emphasisFactor: Double
    }

    private struct OrdinaryLiftUnit {
        let startTime: Double
        var spring = MetalOrdinaryLiftSpring()
    }

    private final class LaidOutChar {
        let char: String
        let han: Bool
        var offsetX: Double
        var advance: Double
        let startTime: Double
        let endTime: Double
        let indexInSyllable: Int
        var ordinaryLiftUnitIndex: Int
        var glyphIndex: Int = -1
        var longNote: LaidOutNoteGlyph?

        init(
            char: String,
            han: Bool,
            offsetX: Double,
            advance: Double,
            startTime: Double,
            endTime: Double,
            indexInSyllable: Int,
            ordinaryLiftUnitIndex: Int = -1,
            glyphIndex: Int = -1
        ) {
            self.char = char
            self.han = han
            self.offsetX = offsetX
            self.advance = advance
            self.startTime = startTime
            self.endTime = endTime
            self.indexInSyllable = indexInSyllable
            self.ordinaryLiftUnitIndex = ordinaryLiftUnitIndex
            self.glyphIndex = glyphIndex
        }

        func copyWithOffset(_ newOffset: Double) -> LaidOutChar {
            LaidOutChar(
                char: char,
                han: han,
                offsetX: newOffset,
                advance: advance,
                startTime: startTime,
                endTime: endTime,
                indexInSyllable: indexInSyllable,
                ordinaryLiftUnitIndex: ordinaryLiftUnitIndex,
                glyphIndex: glyphIndex
            )
        }
    }

    private final class LaidOutSyllable {
        let syl: MetalLyricSyllable
        let x: Double
        let rowY: Double
        let sweepOffsetX: Double
        let sweepGlyphOffset: Int
        let width: Double
        let spaceWidth: Double
        let chars: [LaidOutChar]

        init(
            syl: MetalLyricSyllable,
            x: Double,
            rowY: Double,
            sweepOffsetX: Double,
            sweepGlyphOffset: Int,
            width: Double,
            spaceWidth: Double,
            chars: [LaidOutChar]
        ) {
            self.syl = syl
            self.x = x
            self.rowY = rowY
            self.sweepOffsetX = sweepOffsetX
            self.sweepGlyphOffset = sweepGlyphOffset
            self.width = width
            self.spaceWidth = spaceWidth
            self.chars = chars
        }
    }

    private final class MeasuredLyricSpan {
        let syl: MetalLyricSyllable
        var width: Double
        var trailSpace: Double
        var chars: [LaidOutChar]
        var leadTracking: Double = 0

        init(syl: MetalLyricSyllable, width: Double, trailSpace: Double, chars: [LaidOutChar]) {
            self.syl = syl
            self.width = width
            self.trailSpace = trailSpace
            self.chars = chars
        }
    }

    private struct LyricWrapGroup {
        let englishWord: Bool
        var items: [MeasuredLyricSpan]
        var isAtomicEffect: Bool = false
    }

    private enum EffectWrapTag: Equatable {
        case auto(ObjectIdentifier)
        case manual
    }

    private struct LyricRow {
        var items: [MeasuredLyricSpan]
        var totalWidth: Double
    }

    private struct LaidOutTransChar {
        let char: String
        let x: Double
        let y: Double
        var glyphIndex: Int = -1
    }

    private final class LaidOutLine {
        let line: MetalLyricLine
        let fontSize: Double
        let fontWeight: Int
        let lineHeight: Double
        let isBacking: Bool
        let isRightAligned: Bool
        let docY: Double
        let height: Double
        let vocalStartSec: Double
        let vocalEndSec: Double
        let syllables: [LaidOutSyllable]
        let sweep: MetalLyricSweep
        var ordinaryLiftUnits: [OrdinaryLiftUnit]
        var hasActiveOrdinaryLift: Bool = false
        var allOrdinaryUnitsSettledAtOne: Bool = false
        var longNoteLiftReturnSpring = MetalOrdinaryLiftSpring()
        var wasLineSelectedForLift: Bool = false
        let transFontSize: Double
        var transChars: [LaidOutTransChar]
        var unitList: [MetalLongNoteUnit] = []

        init(
            line: MetalLyricLine,
            fontSize: Double,
            fontWeight: Int,
            lineHeight: Double,
            isBacking: Bool,
            isRightAligned: Bool,
            docY: Double,
            height: Double,
            vocalStartSec: Double,
            vocalEndSec: Double,
            syllables: [LaidOutSyllable],
            sweep: MetalLyricSweep,
            ordinaryLiftUnits: [OrdinaryLiftUnit],
            transFontSize: Double,
            transChars: [LaidOutTransChar],
            unitList: [MetalLongNoteUnit]
        ) {
            self.line = line
            self.fontSize = fontSize
            self.fontWeight = fontWeight
            self.lineHeight = lineHeight
            self.isBacking = isBacking
            self.isRightAligned = isRightAligned
            self.docY = docY
            self.height = height
            self.vocalStartSec = vocalStartSec
            self.vocalEndSec = vocalEndSec
            self.syllables = syllables
            self.sweep = sweep
            self.ordinaryLiftUnits = ordinaryLiftUnits
            self.transFontSize = transFontSize
            self.transChars = transChars
            self.unitList = unitList
        }
    }

    struct Interlude: Equatable {
        let previousLineIndex: Int
        let nextLineIndex: Int
        let startTime: Double
        let endTime: Double
        let showStart: Double
        let showEnd: Double
    }

    struct InterludeDotSample: Equatable {
        let centerX: Double
        let centerY: Double
        let size: Double
        let scale: Double
        let alpha: Double
    }

    struct PlaybackLyricLayout {
        var lineYs: [Double]
        var interlude: Interlude?
        var focus: MetalInterludeScrollFocus?
    }

    // MARK: - 常量

    private static let maxInstances = 8192
    private(set) var droppedInstancesCount: Int = 0
    var metalDevice: MTLDevice { device }
    private static let dofPxPerLevel: Double = 2.4
    private static let edgeBlurMargin: Double = 0.08
    private static let minEdgeFadeSpan: Double = 0.0001
    private static let vocalFocusLeadSec: Double = 0.12
    private static let vocalFocusReleaseSec: Double = 0.22
    /// 间奏三点严格触发门槛：前奏与曲中统一 > 7.0s
    static let interludeThresholdSec: Double = 7.0
    /// 人声前 1.8s 触发收尾预热脉冲（1.0s 蓄力膨至 1.2× → 0.3s 弹缩至 0.2× + 0.5s 淡出，在 endTime - 0.30s 淡尽）
    static let interludeCueLeadSec: Double = 1.8
    private static let interludeOpenSec: Double = 0.50
    private static let interludeCloseSec: Double = 0.50
    private static let interludeExitLeadSec: Double = 0.30
    private static let interludeFocusReleaseSec: Double = 0.55
    /// 歌词层非对称进出转场参数：进场延迟 0.10s / 0.18s 淡入 + 0.30s 缓出位移，退场 0.0s 延迟 / 0.10s 极速清空
    static let lyricsEnterDelaySec: Double = 0.10
    static let lyricsEnterFadeDurationSec: Double = 0.18
    static let lyricsEnterOffsetDurationSec: Double = 0.30
    static let lyricsEnterInitialOffsetY: Double = 130.0
    static let lyricsExitFadeDurationSec: Double = 0.10
    static let lyricsExitTargetOffsetY: Double = 24.0
    /// 背景模式（封面 ⇄ 歌词）与切歌 Crossfade 过渡时长
    static let backdropCrossfadeDurationSec: Double = 0.80
    static let backdropModeDurationSec: Double = 0.80
    static let backdropWarpTimingSpeed: Double = 3.5
    static let backdropWhiteScrimAlpha: Float = 0.10
    private static let mobileFluidInterval: Double = 1.0 / 30.0
    private static let beatActiveFluidInterval: Double = 1.0 / 60.0
    private static let bloomEmissiveScale: Double = 1.0
    private static let mobileEnglishTrackingEm: Double = 0.014
    private static let glyphPerspectiveDistance = 420.0

    private static let closingPunctuationSet = Set(",.;:!?%…，。；：！？、）】》」』”’")
    private static let englishWrapWordRegex = try? NSRegularExpression(
        pattern: "[\\p{Script=Latin}\\p{Decimal_Number}][\\p{Script=Latin}\\p{Decimal_Number}\\p{Mark}]*(?:['’\\u2010\\u2011\\u2013\\uFF0D-][\\p{Script=Latin}\\p{Decimal_Number}][\\p{Script=Latin}\\p{Decimal_Number}\\p{Mark}]*)*",
        options: []
    )

    // MARK: - Metal 管线资源

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    private let measurer = MetalTextMeasurer()
    private let atlas: MetalGlyphAtlas

    private let fluidPipeline: MTLRenderPipelineState
    private let fluidCompositePipeline: MTLRenderPipelineState
    private let glyphMainPipeline: MTLRenderPipelineState
    private let glyphEmissivePipeline: MTLRenderPipelineState
    private let kawaseDownPipeline: MTLRenderPipelineState
    private let kawaseUpPipeline: MTLRenderPipelineState
    private let glowBlurPipeline: MTLRenderPipelineState
    private let bloomCompositePipeline: MTLRenderPipelineState

    private let linearSampler: MTLSamplerState
    private let sharpAtlasSampler: MTLSamplerState

    // 三缓冲实例 Buffer（彻底避免 120Hz CPU/GPU 写读争用）
    private var mainInstanceBuffers: [MTLBuffer] = []
    private var emissiveInstanceBuffers: [MTLBuffer] = []
    private var bufferRingIndex: Int = 0
    private let inflightSemaphore = DispatchSemaphore(value: 3)

    // 离屏纹理：原版 Apple Music 风格真实封面流光缓存 + 4 级 Dual-Kawase 重度模糊金字塔 + 光学辉光
    private var prevPerformanceFrameSec: Double?
    private var lastMemorySampleSec = -Double.infinity
    private var fluidTarget: MTLTexture?
    private var fluidBlurPyr: [MTLTexture] = []
    private var fluidDirty: Bool = true
    private var lastFluidTime: Double = -.infinity
    private var lastFluidMix: Float = -1.0
    private var lastFluidScrim: Double = .nan
    private var lastFluidSaturation: Double = .nan
    private var lastFluidContrast: Double = .nan
    private var lastFluidBass: Float = 0
    private var lastFluidMid: Float = 0
    private var lastFluidHi: Float = 0
    private var lastFluidBlurRadius: Double = .nan
    private var lastFluidLyricsMode: Float = -1.0
    private var lastFluidLandscape: Bool = false
    /// 三频段色块律动活跃标记（供 StageHost 在封面模式下动态解锁 60fps 丝滑呼吸，静默/待机段落自动回落 30fps）
    private(set) var isBeatBackdropActive: Bool = false

    // 真实专辑封面共享纹理与切歌 crossfade 状态（CPU 写入 .shared 零后台 GPU 提交）
    private let fallbackArtTex: MTLTexture
    private var sourceArtworkTex: MTLTexture?
    private var destArtworkTex: MTLTexture?
    private var artworkTransitionMix: Float = 1.0
    private var hasArtworkTexture: Bool = false
    /// 复用离屏 RenderPassDescriptor，消除 120Hz 帧循环每帧新建 10+ 个 Obj-C 描述符对象
    private let rotPassDesc: MTLRenderPassDescriptor = {
        let d = MTLRenderPassDescriptor()
        d.colorAttachments[0].loadAction = .dontCare
        d.colorAttachments[0].storeAction = .store
        return d
    }()
    private let kawasePassDesc: MTLRenderPassDescriptor = {
        let d = MTLRenderPassDescriptor()
        d.colorAttachments[0].loadAction = .dontCare
        d.colorAttachments[0].storeAction = .store
        return d
    }()
    private let emissivePassDesc: MTLRenderPassDescriptor = {
        let d = MTLRenderPassDescriptor()
        d.colorAttachments[0].loadAction = .clear
        d.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        d.colorAttachments[0].storeAction = .store
        return d
    }()
    private let glowBlurPassDesc: MTLRenderPassDescriptor = {
        let d = MTLRenderPassDescriptor()
        d.colorAttachments[0].loadAction = .dontCare
        d.colorAttachments[0].storeAction = .store
        return d
    }()
    private static let backdropKawaseDownOffsets: [Float] = [2.0, 2.6, 3.2, 3.8]
    private static let backdropKawaseUpOffsets: [Float] = [3.2, 2.6, 2.0, 1.4]

    private weak var lastArtworkImage: UIImage?

    // 背景时间推进、2×2 模糊半径平滑步进与封面⇄歌词非对称交错转场状态
    private var backdropTimeSec: Double = 0.0
    private var currentBackdropBlurRadius: Double = 160.0
    private var hasInitializedBackdropBlur: Bool = false
    private var lyricsLayerAlpha: Float = 0.0
    private var lyricsLayerOffsetY: Double = 0.0
    private var targetLyricsLayerVisible: Bool = false
    private var lyricsTransitionInitialized: Bool = false
    private var lyricsTransitionElapsed: Double = 1.0
    private var lyricsTransitionStartAlpha: Double = 0.0
    private var lyricsTransitionStartOffsetY: Double = 0.0
    private var backdropLyricsMode: Float = 0.0
    private var backdropLyricsModeElapsed: Double = 1.0
    private var backdropLyricsModeStart: Double = 0.0

    private var emissiveTarget: MTLTexture?
    private var glowBlurTempTarget: MTLTexture?
    private var glowBlurTarget: MTLTexture?

    // 调色板平滑过渡状态
    private var currentColors: [SIMD3<Float>] = MetalExtractedPalette.fallback.colors
    private var targetColors: [SIMD3<Float>] = MetalExtractedPalette.fallback.colors
    private var currentHighlight: SIMD3<Float> = MetalExtractedPalette.fallback.highlightColor
    private var targetHighlight: SIMD3<Float> = MetalExtractedPalette.fallback.highlightColor

    // 视口与排版状态
    private var cssWidth: Double = 402
    private var cssHeight: Double = 874
    private var fbWidth: Int = 804
    private var fbHeight: Int = 1748
    private var stageLayout = MetalStageLayout()
    private var contentLeftPx: Double = 0
    private var contentWidthPx: Double = 402

    private var paddingX: Double {
        if stageLayout.widescreen {
            return min(24.0, contentWidthPx * 0.04)
        }
        if stageLayout.mobileTypography {
            return min(32.0, contentWidthPx * 0.08)
        }
        return min(max(22.0, contentWidthPx * 0.072), contentWidthPx * 0.25)
    }

    /// 统一计算正文 / 和声 / 译文字号，确保后台预烘焙（collectGlyphRequests）与主线程排版（relayout）100% 一致：
    /// - 宽屏（iPad 常规宽度）：采用 iPad 端 48pt / 32pt / 28pt / 15pt 标尺，并随列宽自适应回落至 38pt 防止窄分栏过度折行；
    /// - 紧凑屏（iPhone / 分屏窄窗）：保持 34pt / 23pt / 20pt / 14pt 标尺零改动。
    private static func resolvedFontSizes(
        contentWidth: Double,
        widescreen: Bool,
        mobileTypography: Bool
    ) -> (lead: Double, backing: Double, leadTrans: Double, backingTrans: Double) {
        if widescreen {
            let lead: Double = contentWidth < 500 ? 38 : (contentWidth < 560 ? 44 : 48)
            let backing = round(lead * (32.0 / 48.0))
            let leadTrans = round(lead * (28.0 / 48.0))
            let backingTrans = round(max(15.0, backing * (15.0 / 32.0)))
            return (lead, backing, leadTrans, backingTrans)
        }
        let lead: Double = mobileTypography
            ? (contentWidth < 360 ? 30.0 : 34.0)
            : (contentWidth < 360 ? 28.0 : 33.0)
        let backing: Double = mobileTypography
            ? round(lead * 0.67)
            : (contentWidth < 360 ? 19.0 : 22.0)
        let leadTrans: Double = contentWidth < 360 ? 18.0 : 20.0
        let backingTrans: Double = 14.0
        return (lead, backing, leadTrans, backingTrans)
    }

    private(set) var lines: [MetalLyricLine] = []
    private var laidOut: [LaidOutLine] = []
    private(set) var interludes: [Interlude] = []
    struct ActiveLineSelection: Equatable {
        let index: Int
        let transitionGapSec: Double
    }

    private(set) var isWordSyncedTrack: Bool = false
    private(set) var lineDocYs: [Double] = []
    private var interludeLineYs: [Double] = []
    private var layoutTimeSec: Double = .nan
    private var cachedPlaybackLayout = PlaybackLyricLayout(lineYs: [], interlude: nil, focus: nil)
    private(set) var totalContentHeight: Double = 0
    var firstLineDocY: Double { laidOut.first?.docY ?? 12.0 }
    var actualContentBottom: Double { laidOut.last.map { $0.docY + $0.height } ?? 0.0 }

    private var cachedLongNoteSig: String = ""
    private var cachedManualGlowVersion: Int = -1
    private var manualGlowGlyphs: [ObjectIdentifier: MetalManualGlowMarkState] = [:]


    // MARK: - Init

    init(device: MTLDevice, colorPixelFormat: MTLPixelFormat = .bgra8Unorm) throws {
        self.device = device
        guard let queue = device.makeCommandQueue() else {
            throw NSError(domain: "MetalLyricRenderer", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法创建 MTLCommandQueue"])
        }
        self.commandQueue = queue

        let library = try MetalLyricShaderLibrary.makeLibrary(device: device)

        func makePipeline(
            vertex: String,
            fragment: String,
            pixelFormat: MTLPixelFormat,
            blendMode: Int // 0=none, 1=premultipliedAlpha, 2=additive, 3=max
        ) throws -> MTLRenderPipelineState {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = library.makeFunction(name: vertex)
            desc.fragmentFunction = library.makeFunction(name: fragment)
            desc.colorAttachments[0].pixelFormat = pixelFormat
            if blendMode == 1 {
                desc.colorAttachments[0].isBlendingEnabled = true
                desc.colorAttachments[0].rgbBlendOperation = .add
                desc.colorAttachments[0].alphaBlendOperation = .add
                desc.colorAttachments[0].sourceRGBBlendFactor = .one
                desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                desc.colorAttachments[0].sourceAlphaBlendFactor = .one
                desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            } else if blendMode == 2 {
                desc.colorAttachments[0].isBlendingEnabled = true
                desc.colorAttachments[0].rgbBlendOperation = .add
                desc.colorAttachments[0].alphaBlendOperation = .add
                desc.colorAttachments[0].sourceRGBBlendFactor = .one
                desc.colorAttachments[0].destinationRGBBlendFactor = .one
                desc.colorAttachments[0].sourceAlphaBlendFactor = .one
                desc.colorAttachments[0].destinationAlphaBlendFactor = .one
            } else if blendMode == 3 {
                desc.colorAttachments[0].isBlendingEnabled = true
                desc.colorAttachments[0].rgbBlendOperation = .max
                desc.colorAttachments[0].alphaBlendOperation = .max
                desc.colorAttachments[0].sourceRGBBlendFactor = .one
                desc.colorAttachments[0].destinationRGBBlendFactor = .one
                desc.colorAttachments[0].sourceAlphaBlendFactor = .one
                desc.colorAttachments[0].destinationAlphaBlendFactor = .one
            }
            return try device.makeRenderPipelineState(descriptor: desc)
        }

        self.fluidPipeline = try makePipeline(vertex: "fullscreenVertex", fragment: "fluidFragment", pixelFormat: .rgba16Float, blendMode: 0)
        self.fluidCompositePipeline = try makePipeline(vertex: "fullscreenVertex", fragment: "fluidCompositeFragment", pixelFormat: colorPixelFormat, blendMode: 0)
        self.kawaseDownPipeline = try makePipeline(vertex: "fullscreenVertex", fragment: "kawaseDownFragment", pixelFormat: .rgba16Float, blendMode: 0)
        self.kawaseUpPipeline = try makePipeline(vertex: "fullscreenVertex", fragment: "kawaseUpFragment", pixelFormat: .rgba16Float, blendMode: 0)
        self.glowBlurPipeline = try makePipeline(vertex: "fullscreenVertex", fragment: "glowGaussianBlurFragment", pixelFormat: .r8Unorm, blendMode: 0)
        self.bloomCompositePipeline = try makePipeline(vertex: "fullscreenVertex", fragment: "bloomCompositeFragment", pixelFormat: colorPixelFormat, blendMode: 2)
        self.glyphMainPipeline = try makePipeline(vertex: "glyphVertex", fragment: "glyphFragment", pixelFormat: colorPixelFormat, blendMode: 1)
        self.glyphEmissivePipeline = try makePipeline(vertex: "glyphVertex", fragment: "glyphFragment", pixelFormat: .r8Unorm, blendMode: 3)

        let linDesc = MTLSamplerDescriptor()
        linDesc.minFilter = .linear
        linDesc.magFilter = .linear
        linDesc.mipFilter = .notMipmapped
        linDesc.sAddressMode = .clampToEdge
        linDesc.tAddressMode = .clampToEdge
        guard let linSampler = device.makeSamplerState(descriptor: linDesc) else {
            throw NSError(domain: "MetalLyricRenderer", code: -2)
        }
        self.linearSampler = linSampler

        let sharpDesc = MTLSamplerDescriptor()
        sharpDesc.minFilter = .linear
        sharpDesc.magFilter = .linear
        sharpDesc.mipFilter = .linear
        sharpDesc.sAddressMode = .clampToEdge
        sharpDesc.tAddressMode = .clampToEdge
        guard let shSampler = device.makeSamplerState(descriptor: sharpDesc) else {
            throw NSError(domain: "MetalLyricRenderer", code: -3)
        }
        self.sharpAtlasSampler = shSampler

        self.atlas = MetalGlyphAtlas(
            device: device,
            commandQueue: queue,
            downPipeline: kawaseDownPipeline,
            upPipeline: kawaseUpPipeline,
            linearSampler: linSampler,
            measurer: measurer
        )

        let bufBytes = Self.maxInstances * MemoryLayout<MetalGlyphInstance>.stride
        for _ in 0..<3 {
            guard let mBuf = device.makeBuffer(length: bufBytes, options: .storageModeShared),
                  let eBuf = device.makeBuffer(length: bufBytes, options: .storageModeShared) else {
                throw NSError(domain: "MetalLyricRenderer", code: -4)
            }
            mainInstanceBuffers.append(mBuf)
            emissiveInstanceBuffers.append(eBuf)
        }

        let fbArtDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: 2,
            height: 2,
            mipmapped: false
        )
        fbArtDesc.usage = [.shaderRead]
        fbArtDesc.storageMode = .shared
        guard let fbArt = device.makeTexture(descriptor: fbArtDesc) else {
            throw NSError(domain: "MetalLyricRenderer", code: -5)
        }
        var fbPixels: [UInt8] = [
            24, 30, 48, 255,  32, 42, 66, 255,
            18, 22, 38, 255,  28, 26, 52, 255,
        ]
        fbArt.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: &fbPixels, bytesPerRow: 8)
        self.fallbackArtTex = fbArt
    }

    // MARK: - 公开状态更新接口

    func setPalette(_ palette: MetalExtractedPalette, immediate: Bool = false) {
        fluidDirty = true
        targetColors = palette.colors
        targetHighlight = palette.highlightColor
        if immediate {
            currentColors = palette.colors
            currentHighlight = palette.highlightColor
        }
    }

    /// 更新真实专辑封面纹理（切歌时自动执行原版同款平滑 crossfade；仅 CPU 写入 .shared 内存，退后台 100% 安全）
    func setArtworkImage(_ image: UIImage?, immediate: Bool = false) {
        guard let image else {
            if hasArtworkTexture {
                hasArtworkTexture = false
                sourceArtworkTex = nil
                destArtworkTex = nil
                artworkTransitionMix = 1.0
                lastArtworkImage = nil
                fluidDirty = true
            }
            return
        }
        if lastArtworkImage === image && hasArtworkTexture {
            return
        }
        guard let newTex = makeArtworkTexture(from: image) else { return }
        lastArtworkImage = image
        if immediate || !hasArtworkTexture || destArtworkTex == nil {
            sourceArtworkTex = newTex
            destArtworkTex = newTex
            artworkTransitionMix = 1.0
        } else {
            sourceArtworkTex = destArtworkTex
            destArtworkTex = newTex
            artworkTransitionMix = 0.0
        }
        hasArtworkTexture = true
        fluidDirty = true
    }

    private func makeArtworkTexture(from image: UIImage) -> MTLTexture? {
        let side = 128
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: side * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        if let cg = image.cgImage {
            // CoreGraphics CGContext 默认左下原点，翻转 Y 以对齐 Metal Top-Left UV 坐标系
            ctx.translateBy(x: 0, y: CGFloat(side))
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(cg, in: rect)
        } else {
            UIGraphicsPushContext(ctx)
            image.draw(in: rect)
            UIGraphicsPopContext()
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: side,
            height: side,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.replace(
            region: MTLRegionMake2D(0, 0, side, side),
            mipmapLevel: 0,
            withBytes: pixels,
            bytesPerRow: side * 4
        )
        return tex
    }

    /// 回到前台时失效所有 GPU 离线预烘焙/缓存目标（3 级景深模糊 + 流光缓存），在首个前台活动渲染帧重新烘焙，杜绝后台花屏
    func handleForegroundResume() {
        atlas.invalidateBlurTextures()
        fluidDirty = true
    }

    /// 退后台或收到系统内存警告时释放高占用离屏 GPU 纹理（3 级景深模糊 + 3 张发光缓冲，可释放 ~25–50 MiB），回前台按需懒重建防 Jetsam 杀后台
    func releaseOffscreenTexturesForBackground() {
        atlas.releaseBlurTexturesForBackground()
        emissiveTarget = nil
        glowBlurTempTarget = nil
        glowBlurTarget = nil
        fluidDirty = true
    }

    var isPaletteTransitioning: Bool {
        if artworkTransitionMix < 0.998 { return true }
        let targetLyricA: Float = targetLyricsLayerVisible ? 1.0 : 0.0
        if abs(lyricsLayerAlpha - targetLyricA) > 0.004 { return true }
        if abs(lyricsLayerOffsetY) > 0.25 { return true }
        if lyricsTransitionInitialized {
            let lyricTotalDur = targetLyricsLayerVisible
                ? max(Self.lyricsEnterDelaySec + Self.lyricsEnterFadeDurationSec, Self.lyricsEnterOffsetDurationSec)
                : Self.lyricsExitFadeDurationSec
            if lyricsTransitionElapsed < lyricTotalDur { return true }
            if backdropLyricsModeElapsed < Self.backdropModeDurationSec { return true }
        }
        for i in 0..<6 {
            if simd_length_squared(targetColors[i] - currentColors[i]) > 1e-6 { return true }
        }
        return simd_length_squared(targetHighlight - currentHighlight) > 1e-6
    }

    var isShowingLyricsContent: Bool {
        targetLyricsLayerVisible || lyricsLayerAlpha > 0.003
    }

    func setStageLayout(_ layout: MetalStageLayout, config: EngineConfigModel, relayoutExisting: Bool = true) -> Bool {
        let prevLeft = contentLeftPx
        let prevWidth = contentWidthPx
        let prevWidescreen = stageLayout.widescreen
        let prevMobile = stageLayout.mobileTypography
        let prevTrans = stageLayout.showTranslation

        stageLayout = layout
        updateContentBounds()

        let changed = prevLeft != contentLeftPx
            || prevWidth != contentWidthPx
            || prevWidescreen != layout.widescreen
            || prevMobile != layout.mobileTypography
            || prevTrans != layout.showTranslation
        if relayoutExisting && changed && !lines.isEmpty {
            relayout(config: config)
        }
        return changed
    }

    /// 零重排更新上下柔化边罩（供 120Hz 播控显隐弹簧动画逐帧平滑延展/收缩底部歌词区域）
    func updateEdgeMask(edgeTopStart: Double?, edgeTopSolid: Double?, edgeBotSolid: Double?, edgeBotEnd: Double?) {
        stageLayout.edgeTopStart = edgeTopStart
        stageLayout.edgeTopSolid = edgeTopSolid
        stageLayout.edgeBotSolid = edgeBotSolid
        stageLayout.edgeBotEnd = edgeBotEnd
    }

    private func updateContentBounds() {
        let left = stageLayout.contentLeftPx
        let width = stageLayout.contentWidthPx
        contentLeftPx = max(0, min(cssWidth, left.isFinite ? left : 0))
        let avail = cssWidth - contentLeftPx
        contentWidthPx = max(0, min(avail, width.isFinite ? width : avail))
    }

    @discardableResult
    func resize(cssWidth: Double, cssHeight: Double, drawableWidth: Int, drawableHeight: Int, config: EngineConfigModel, relayoutExisting: Bool = true) -> Bool {
        let w = max(240, cssWidth)
        let h = max(320, cssHeight)
        let fbW = max(2, drawableWidth)
        let fbH = max(2, drawableHeight)

        let layoutChanged = abs(w - self.cssWidth) > 0.5 || abs(h - self.cssHeight) > 0.5
        let fbChanged = fbW != self.fbWidth || fbH != self.fbHeight || emissiveTarget == nil
        if !layoutChanged && !fbChanged { return false }

        self.cssWidth = w
        self.cssHeight = h
        self.fbWidth = fbW
        self.fbHeight = fbH
        updateContentBounds()

        if fbChanged {
            resizeFluidTarget()
            rebuildBloomTargets(
                emW: max(4, Int(round(w * Self.bloomEmissiveScale))),
                emH: max(4, Int(round(h * Self.bloomEmissiveScale)))
            )
        }
        if relayoutExisting && layoutChanged && !lines.isEmpty {
            relayout(config: config)
        }
        return true
    }

    func setLines(
        _ lines: [MetalLyricLine],
        config: EngineConfigModel,
        manualGlowGlyphs: [ObjectIdentifier: MetalManualGlowMarkState],
        manualGlowVersion: Int,
        prebakedAtlas: MetalGlyphAtlas.BakedSnapshot? = nil
    ) {
        self.lines = lines
        self.manualGlowGlyphs = manualGlowGlyphs
        self.cachedManualGlowVersion = manualGlowVersion
        relayout(config: config, prebakedAtlas: prebakedAtlas)
    }

    /// 供后台切歌线程预收集与 `relayout` 1:1 严格一致的字形请求，以便 off-main-thread 预烘焙图集
    static func collectGlyphRequests(
        for lines: [MetalLyricLine],
        stageLayout: MetalStageLayout,
        cssWidth: Double
    ) -> [MetalGlyphRequest] {
        let w = max(240.0, cssWidth)
        let left = max(0, min(w, stageLayout.contentLeftPx.isFinite ? stageLayout.contentLeftPx : 0))
        let avail = w - left
        let contentWidth = max(0, min(avail, stageLayout.contentWidthPx.isFinite ? stageLayout.contentWidthPx : avail))
        let widescreen = stageLayout.widescreen
        let mobileTypography = stageLayout.mobileTypography
        let showTranslation = stageLayout.showTranslation

        let fonts = Self.resolvedFontSizes(
            contentWidth: contentWidth,
            widescreen: widescreen,
            mobileTypography: mobileTypography
        )
        let leadFontSize = fonts.lead
        let backingFontSize = fonts.backing
        let leadTransFontSize = fonts.leadTrans
        let backingTransFontSize = fonts.backingTrans

        var requests: [MetalGlyphRequest] = []
        requests.reserveCapacity(lines.count * 24)
        for line in lines {
            let isBacking = (line.role == .backing)
            let fontSize = isBacking ? backingFontSize : leadFontSize
            for syl in line.syllables {
                for ch in syl.text {
                    let s = String(ch)
                    if !s.isEmpty && !MetalUnicode.isWhitespaceOnly(s) {
                        requests.append(MetalGlyphRequest(char: s, fontSize: fontSize, fontWeight: 700))
                    }
                }
            }
            if showTranslation, let trans = line.translation, !trans.isEmpty {
                let transFontSize = isBacking ? backingTransFontSize : leadTransFontSize
                for ch in trans {
                    let s = String(ch)
                    if !s.isEmpty && !MetalUnicode.isWhitespaceOnly(s) {
                        requests.append(MetalGlyphRequest(char: s, fontSize: transFontSize, fontWeight: 700))
                    }
                }
            }
        }
        return requests
    }

    /// 根据歌词结构估算当前段落能量（主歌/副歌 1.0，间奏 0.88，前奏/尾奏 0.68），用于系统联动无 PCM 权限时的自然律动起伏
    private func lyricSectionEnergy(at nowSec: Double, activeLineIndex: Int) -> Double {
        guard let first = lines.first, let last = lines.last else { return 0.90 }
        if nowSec < first.startTime - 0.6 || nowSec > last.endTime + 1.5 {
            return 0.68
        }
        if activeLineIndex >= 0 && activeLineIndex < lines.count {
            let line = lines[activeLineIndex]
            if nowSec >= line.startTime - 0.8 && nowSec <= line.endTime + 1.2 {
                return 1.0
            }
        }
        return 0.88
    }

    /// 同步长音触发阈值与手动高光标记；因特效片段会整体换行，变化时重新排版并通知调用方同步滚动高度
    @discardableResult
    func syncLongNoteConfig(_ config: EngineConfigModel, manualGlowGlyphs: [ObjectIdentifier: MetalManualGlowMarkState], manualGlowVersion: Int) -> Bool {
        let sig = longNoteLayoutSignature(config)
        if sig == cachedLongNoteSig && manualGlowVersion == cachedManualGlowVersion { return false }
        cachedLongNoteSig = sig
        cachedManualGlowVersion = manualGlowVersion
        self.manualGlowGlyphs = manualGlowGlyphs
        if !lines.isEmpty {
            relayout(config: config)
            return true
        }
        return false
    }

    // MARK: - 离屏 RenderTarget 管理

    private func makeRenderTexture(width: Int, height: Int, pixelFormat: MTLPixelFormat = .rgba8Unorm) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: max(2, width),
            height: max(2, height),
            mipmapped: false
        )
        desc.usage = [.shaderRead, .renderTarget]
        desc.storageMode = .private
        return device.makeTexture(descriptor: desc)
    }

    private func resizeFluidTarget() {
        let shortEdge = Double(min(fbWidth, fbHeight))
        let longEdge = Double(max(fbWidth, fbHeight))
        let scale = min(1.0, min(168.0 / max(1, shortEdge), 336.0 / max(1, longEdge)))
        let w = max(16, Int(round(Double(fbWidth) * scale)))
        let h = max(16, Int(round(Double(fbHeight) * scale)))
        fluidDirty = true
        if fluidTarget?.width == w && fluidTarget?.height == h && fluidBlurPyr.count == 4 { return }
        fluidTarget = makeRenderTexture(width: w, height: h, pixelFormat: .rgba16Float)
        var pyr: [MTLTexture] = []
        var pw = w
        var ph = h
        for _ in 0..<4 {
            pw = max(4, pw / 2)
            ph = max(4, ph / 2)
            if let tex = makeRenderTexture(width: pw, height: ph, pixelFormat: .rgba16Float) {
                pyr.append(tex)
            }
        }
        fluidBlurPyr = pyr
    }

    private func rebuildBloomTargets(emW: Int, emH: Int) {
        emissiveTarget = makeRenderTexture(width: emW, height: emH, pixelFormat: .r8Unorm)
        glowBlurTempTarget = makeRenderTexture(width: emW, height: emH, pixelFormat: .r8Unorm)
        glowBlurTarget = makeRenderTexture(width: emW, height: emH, pixelFormat: .r8Unorm)
    }

    // MARK: - 排版与换行（1:1 对齐 LyricEngineGL.relayout）

    private func longNoteLayoutSignature(_ config: EngineConfigModel) -> String {
        String(
            format: "%@|%.3f|%.3f|%.3f",
            config.zhTriggerMode.rawValue,
            config.zhBaseDurationSec,
            config.zhStepDurationSec,
            config.enWordDurationSec
        )
    }

    private func sliceMeasuredSpan(_ span: MeasuredLyricSpan, start: Int, end: Int) -> MeasuredLyricSpan {
        if start == 0 && end == span.chars.count { return span }
        let offset = span.chars[start].offsetX
        let nextOffset = end < span.chars.count ? span.chars[end].offsetX : span.width
        let slicedChars = span.chars[start..<end].map { $0.copyWithOffset($0.offsetX - offset) }
        return MeasuredLyricSpan(
            syl: span.syl,
            width: nextOffset - offset,
            trailSpace: end == span.chars.count ? span.trailSpace : 0,
            chars: slicedChars
        )
    }

    private func groupLyricsForWrap(_ spans: [MeasuredLyricSpan]) -> [LyricWrapGroup] {
        let text = spans.map { $0.syl.text + ($0.syl.hasTrailingSpace ? " " : "") }.joined()
        guard let regex = Self.englishWrapWordRegex else {
            return spans.map { LyricWrapGroup(englishWord: false, items: [$0]) }
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty {
            return spans.map { LyricWrapGroup(englishWord: false, items: [$0]) }
        }
        let words: [(start: Int, end: Int)] = matches.map { ($0.range.location, $0.range.location + $0.range.length) }

        var groups: [LyricWrapGroup] = []
        var offset = 0 // UTF-16 offset matching NSRange
        var cursor = 0
        var previousWord = -1

        for span in spans {
            var sliceStart = 0
            var sliceWord = -1

            func appendSlice(end: Int) {
                guard end > sliceStart else { return }
                let item = sliceMeasuredSpan(span, start: sliceStart, end: end)
                if sliceWord != -1 && sliceWord == previousWord && !groups.isEmpty {
                    groups[groups.count - 1].items.append(item)
                } else {
                    groups.append(LyricWrapGroup(englishWord: sliceWord != -1, items: [item]))
                }
                previousWord = sliceWord
            }

            for (idx, ch) in span.chars.enumerated() {
                while cursor < words.count && offset >= words[cursor].end { cursor += 1 }
                let word = (cursor < words.count && offset >= words[cursor].start) ? cursor : -1
                if word != sliceWord {
                    appendSlice(end: idx)
                    sliceStart = idx
                    sliceWord = word
                }
                offset += (ch.char as NSString).length
            }
            appendSlice(end: span.chars.count)
            if span.syl.hasTrailingSpace { offset += 1 }
        }
        return groups
    }

    private func measureMobileEnglishWord(items: [MeasuredLyricSpan], fontSize: Double, fontWeight: Int) {
        let maxTightening = fontSize * 0.036
        let minInkGap = fontSize * 0.026
        let tracking = fontSize * Self.mobileEnglishTrackingEm
        var previous: (glyph: LaidOutChar, metrics: MetalTextMeasurement)?

        for item in items {
            for glyph in item.chars {
                let metrics = measurer.measure(glyph.char, fontSize: fontSize, fontWeight: fontWeight)
                glyph.advance = metrics.width
                if let prev = previous {
                    let pairW = measurer.measureWidth(prev.glyph.char + glyph.char, fontSize: fontSize, fontWeight: fontWeight)
                    let naturalAdvance = pairW - metrics.width
                    let naturalGap = naturalAdvance - prev.metrics.actualBoundingBoxRight - metrics.actualBoundingBoxLeft
                    let tightening = min(maxTightening, max(0, naturalGap - minInkGap))
                    prev.glyph.advance = max(1.0, naturalAdvance - tightening) + tracking
                }
                previous = (glyph, metrics)
            }
        }

        for item in items {
            var width = 0.0
            for glyph in item.chars {
                glyph.offsetX = width
                width += glyph.advance
            }
            item.width = width
        }
    }

    private func groupMobileWrapItems(groups: [LyricWrapGroup], fontSize: Double, fontWeight: Int) -> [LyricWrapGroup] {
        var result: [LyricWrapGroup] = []
        for group in groups {
            if group.englishWord {
                measureMobileEnglishWord(items: group.items, fontSize: fontSize, fontWeight: fontWeight)
                result.append(group)
                continue
            }
            for span in group.items {
                for index in 0..<span.chars.count {
                    let glyph = sliceMeasuredSpan(span, start: index, end: index + 1)
                    let ch = glyph.chars[0].char
                    if MetalUnicode.isWhitespaceOnly(ch) {
                        if !result.isEmpty, let last = result[result.count - 1].items.last {
                            last.trailSpace += glyph.width + glyph.trailSpace
                        }
                        continue
                    }
                    let isClosing = ch.first.map { Self.closingPunctuationSet.contains($0) } ?? false
                    if !result.isEmpty,
                       let last = result[result.count - 1].items.last,
                       last.trailSpace == 0,
                       isClosing {
                        result[result.count - 1].items.append(glyph)
                    } else {
                        result.append(LyricWrapGroup(englishWord: false, items: [glyph]))
                    }
                }
            }
        }
        return result
    }

    private func rowUnits(_ char: LaidOutChar) -> Double {
        if MetalUnicode.isMarkFormatOrSpace(char.char) { return 0 }
        return MetalUnicode.isLatinOrASCII(char.char) ? 0.5 : 1.0
    }

    private func countRowUnits(_ spans: [MeasuredLyricSpan]) -> Double {
        var units = 0.0
        for span in spans {
            for ch in span.chars { units += rowUnits(ch) }
        }
        return units
    }

    private func measureGroupWidth(
        _ items: [MeasuredLyricSpan],
        measureLeadTracking: (MeasuredLyricSpan?, MeasuredLyricSpan) -> Double
    ) -> Double {
        guard !items.isEmpty else { return 0 }
        var width = items[0].width
        if items.count > 1 {
            for i in 1..<items.count {
                width += items[i - 1].trailSpace + measureLeadTracking(items[i - 1], items[i]) + items[i].width
            }
        }
        return width
    }

    private func measureRowGroupsWidth(
        _ rowGroups: [LyricWrapGroup],
        measureLeadTracking: (MeasuredLyricSpan?, MeasuredLyricSpan) -> Double
    ) -> Double {
        var total = 0.0
        var prevItem: MeasuredLyricSpan? = nil
        for group in rowGroups {
            for item in group.items {
                if let prev = prevItem {
                    total += prev.trailSpace + measureLeadTracking(prev, item)
                }
                total += item.width
                prevItem = item
            }
        }
        return total
    }

    private func effectTagForChar(
        syl: MetalLyricSyllable,
        char: LaidOutChar,
        glyphsBySyllable: [String: [Int: MetalLongNoteGlyphRef]],
        manualGlyphs: [ObjectIdentifier: MetalManualGlowMarkState]
    ) -> EffectWrapTag? {
        if MetalUnicode.isWhitespaceOnly(char.char) { return nil }
        if let effect = glyphsBySyllable[syl.id]?[char.indexInSyllable] {
            return .auto(ObjectIdentifier(effect.unit))
        }
        if let marked = manualGlyphs[ObjectIdentifier(syl)], marked.contains(char.indexInSyllable) {
            return .manual
        }
        return nil
    }

    /// 将触发特效（自然长音或手动标记）的连续片段打包为不可跨行拆断的原子折行组；
    /// 若整段特效本身超过单行可用宽度（如整行手动特效），则保持原有拆词组不强行溢出。
    private func applyEffectWrapGrouping(
        groups: [LyricWrapGroup],
        maxWidth: Double,
        glyphsBySyllable: [String: [Int: MetalLongNoteGlyphRef]],
        manualGlyphs: [ObjectIdentifier: MetalManualGlowMarkState],
        measureLeadTracking: (MeasuredLyricSpan?, MeasuredLyricSpan) -> Double
    ) -> [LyricWrapGroup] {
        var tagged: [(group: LyricWrapGroup, tag: EffectWrapTag?)] = []

        for group in groups {
            if group.englishWord {
                var dominantTag: EffectWrapTag? = nil
                var mixed = false
                for item in group.items {
                    for ch in item.chars where !MetalUnicode.isPunctuationMarkOrFormatOnly(ch.char) && !MetalUnicode.isWhitespaceOnly(ch.char) {
                        let t = effectTagForChar(syl: item.syl, char: ch, glyphsBySyllable: glyphsBySyllable, manualGlyphs: manualGlyphs)
                        if dominantTag == nil {
                            dominantTag = t
                        } else if dominantTag != t {
                            mixed = true
                            break
                        }
                    }
                    if mixed { break }
                }
                tagged.append((group, mixed ? nil : dominantTag))
                continue
            }

            // 非英文词组（尤其是多字音节）：若内部跨过特效边界则先按字符切齐，避免把无特效前字绑进特效段
            for span in group.items {
                guard !span.chars.isEmpty else { continue }
                var runStart = 0
                var runTag = effectTagForChar(syl: span.syl, char: span.chars[0], glyphsBySyllable: glyphsBySyllable, manualGlyphs: manualGlyphs)
                for idx in 1..<span.chars.count {
                    let ch = span.chars[idx]
                    let t: EffectWrapTag?
                    if MetalUnicode.isWhitespaceOnly(ch.char) {
                        t = nil
                    } else if MetalUnicode.isPunctuationMarkOrFormatOnly(ch.char),
                              let first = ch.char.first,
                              Self.closingPunctuationSet.contains(first) {
                        t = runTag
                    } else {
                        t = effectTagForChar(syl: span.syl, char: ch, glyphsBySyllable: glyphsBySyllable, manualGlyphs: manualGlyphs)
                    }
                    if t != runTag {
                        let sliced = sliceMeasuredSpan(span, start: runStart, end: idx)
                        tagged.append((LyricWrapGroup(englishWord: false, items: [sliced]), runTag))
                        runStart = idx
                        runTag = t
                    }
                }
                let tail = sliceMeasuredSpan(span, start: runStart, end: span.chars.count)
                tagged.append((LyricWrapGroup(englishWord: false, items: [tail]), runTag))
            }
        }

        var result: [LyricWrapGroup] = []
        var i = 0
        while i < tagged.count {
            guard let tag = tagged[i].tag else {
                result.append(tagged[i].group)
                i += 1
                continue
            }
            var j = i + 1
            while j < tagged.count && tagged[j].tag == tag {
                j += 1
            }

            // 若特效段末尾紧贴无空格后置标点（如逗号/句号/感叹号），合并吸收以免标点孤立折行
            var end = j
            if end < tagged.count,
               tagged[end].tag == nil,
               let prevLast = tagged[end - 1].group.items.last,
               prevLast.trailSpace == 0,
               tagged[end].group.items.count == 1,
               tagged[end].group.items[0].chars.allSatisfy({ ch in
                   ch.char.first.map { Self.closingPunctuationSet.contains($0) } ?? false
               }) {
                end += 1
            }

            if end - i >= 2 {
                var mergedItems: [MeasuredLyricSpan] = []
                for k in i..<end {
                    mergedItems.append(contentsOf: tagged[k].group.items)
                }
                let runWidth = measureGroupWidth(mergedItems, measureLeadTracking: measureLeadTracking)
                if runWidth <= maxWidth {
                    result.append(LyricWrapGroup(englishWord: false, items: mergedItems, isAtomicEffect: true))
                    i = end
                    continue
                }
            }

            for k in i..<j {
                result.append(tagged[k].group)
            }
            i = j
        }
        return result
    }

    /// 对齐系统 TextKit `.pushOut` 防孤字/避头尾策略：
    /// 1) 末行仅剩 1 个孤立汉字/全角字时，优先在上一行尾部空格处整体下推，否则下推 1 个相邻字组；
    /// 2) 英文末行仅剩 1 个短孤词时，从上一行末尾下推 1 个词使两行更均衡；
    /// 3) 始终不拆分英文整词与原子特效段，且严格保证下推后不超出 `maxWidth`。
    private func applyPushOutLineBreakStrategy(
        _ rowGroups: inout [[LyricWrapGroup]],
        maxWidth: Double,
        measureLeadTracking: (MeasuredLyricSpan?, MeasuredLyricSpan) -> Double
    ) {
        guard rowGroups.count >= 2 else { return }
        let prevIdx = rowGroups.count - 2
        let lastIdx = rowGroups.count - 1
        let prevRow = rowGroups[prevIdx]
        let lastRow = rowGroups[lastIdx]
        guard prevRow.count >= 3, !lastRow.isEmpty else { return }

        var lastNonLatinVisible = 0
        var lastLatinVisible = 0
        for g in lastRow {
            for item in g.items {
                for ch in item.chars {
                    if MetalUnicode.isWhitespaceOnly(ch.char) || MetalUnicode.isPunctuationMarkOrFormatOnly(ch.char) {
                        continue
                    }
                    if MetalUnicode.isLatinOrASCII(ch.char) {
                        lastLatinVisible += 1
                    } else {
                        lastNonLatinVisible += 1
                    }
                }
            }
        }

        // Case 1: 中/日/韩孤字（末行仅剩 1 个非拉丁可见字，如「天青色等烟雨 而我在等 / 你」）
        if lastNonLatinVisible == 1 && lastLatinVisible == 0 && prevRow.count >= 4 {
            // 优先在上一行尾部空格边界处整体下推（如把「而我在等」整体推到下一行与「你」组成「而我在等你」）
            for split in stride(from: prevRow.count - 1, through: 2, by: -1) {
                guard (prevRow[split - 1].items.last?.trailSpace ?? 0) > 0 else { continue }
                let moved = Array(prevRow[split...])
                let candidateLast = moved + lastRow
                let candidateLastW = measureRowGroupsWidth(candidateLast, measureLeadTracking: measureLeadTracking)
                let candidatePrev = Array(prevRow[..<split])
                let candidatePrevW = measureRowGroupsWidth(candidatePrev, measureLeadTracking: measureLeadTracking)
                if candidateLastW <= maxWidth && candidatePrevW >= maxWidth * 0.30 {
                    rowGroups[prevIdx] = candidatePrev
                    rowGroups[lastIdx] = candidateLast
                    return
                }
            }

            // 无合适空格边界时，下推上一行最后 1 个完整组，消除单字孤行
            let split = prevRow.count - 1
            let candidateLast = [prevRow[split]] + lastRow
            if measureRowGroupsWidth(candidateLast, measureLeadTracking: measureLeadTracking) <= maxWidth {
                rowGroups[prevIdx] = Array(prevRow[..<split])
                rowGroups[lastIdx] = candidateLast
            }
            return
        }

        // Case 2: 英文短孤词（末行仅剩 1 个短词且宽 < 30% 行宽）
        if lastRow.count == 1 && lastRow[0].englishWord && lastLatinVisible > 0 && lastLatinVisible <= 6 {
            let lastW = measureRowGroupsWidth(lastRow, measureLeadTracking: measureLeadTracking)
            if lastW < maxWidth * 0.30 {
                let split = prevRow.count - 1
                let candidatePrev = Array(prevRow[..<split])
                let candidateLast = [prevRow[split]] + lastRow
                let candidateLastW = measureRowGroupsWidth(candidateLast, measureLeadTracking: measureLeadTracking)
                let candidatePrevW = measureRowGroupsWidth(candidatePrev, measureLeadTracking: measureLeadTracking)
                if candidatePrev.count >= 2 && candidateLastW <= maxWidth && candidatePrevW >= maxWidth * 0.35 {
                    rowGroups[prevIdx] = candidatePrev
                    rowGroups[lastIdx] = candidateLast
                }
            }
        }
    }

    private func wrapLyricRows(
        groups: [LyricWrapGroup],
        maxWidth: Double,
        measureLeadTracking: (MeasuredLyricSpan?, MeasuredLyricSpan) -> Double,
        maxRowUnits: Double
    ) -> [LyricRow] {
        var rowGroups: [[LyricWrapGroup]] = []
        let limitCharacters = maxRowUnits.isFinite
        var currentGroups: [LyricWrapGroup] = []
        var currentWidth = 0.0
        var lastSpanInRow: MeasuredLyricSpan? = nil
        var usedUnits = 0.0

        for group in groups {
            let items = group.items
            guard !items.isEmpty else { continue }
            let width = measureGroupWidth(items, measureLeadTracking: measureLeadTracking)

            let groupUnits = limitCharacters ? countRowUnits(items) : 0
            var parts: [LyricWrapGroup] = [group]

            if !group.isAtomicEffect && (group.englishWord || limitCharacters) && (width > maxWidth || groupUnits > maxRowUnits) {
                parts = []
                for span in items {
                    var start = 0
                    while start < span.chars.count {
                        var end = start + 1
                        var units = limitCharacters ? rowUnits(span.chars[start]) : 0
                        while end < span.chars.count {
                            let nextEdge = (end + 1 < span.chars.count) ? span.chars[end + 1].offsetX : span.width
                            if nextEdge - span.chars[start].offsetX > maxWidth { break }
                            let nextUnits = limitCharacters ? rowUnits(span.chars[end]) : 0
                            if units + nextUnits > maxRowUnits { break }
                            units += nextUnits
                            end += 1
                        }
                        parts.append(LyricWrapGroup(englishWord: group.englishWord, items: [sliceMeasuredSpan(span, start: start, end: end)]))
                        start = end
                    }
                }
            }

            for part in parts {
                guard let firstItem = part.items.first else { continue }
                let partWidth = measureGroupWidth(part.items, measureLeadTracking: measureLeadTracking)
                let lead = measureLeadTracking(lastSpanInRow, firstItem)
                let partUnits = limitCharacters ? countRowUnits(part.items) : 0
                let prevIsHalf = lastSpanInRow.flatMap { $0.chars.last }.map { rowUnits($0) == 0.5 } ?? false
                let spaceUnits: Double = (limitCharacters && (lastSpanInRow?.trailSpace ?? 0) > 0 && (part.englishWord || prevIsHalf)) ? 0.5 : 0

                if !currentGroups.isEmpty &&
                    (currentWidth + lead + partWidth > maxWidth || usedUnits + spaceUnits + partUnits > maxRowUnits) {
                    rowGroups.append(currentGroups)
                    currentGroups = []
                    currentWidth = 0
                    lastSpanInRow = nil
                    usedUnits = 0
                }
                usedUnits += partUnits + (currentGroups.isEmpty ? 0 : spaceUnits)
                currentGroups.append(part)
                for item in part.items {
                    let lt = measureLeadTracking(lastSpanInRow, item)
                    currentWidth += lt + item.width + item.trailSpace
                    lastSpanInRow = item
                }
            }
        }

        if !currentGroups.isEmpty {
            rowGroups.append(currentGroups)
        }

        applyPushOutLineBreakStrategy(&rowGroups, maxWidth: maxWidth, measureLeadTracking: measureLeadTracking)

        var rows: [LyricRow] = []
        rows.reserveCapacity(rowGroups.count)
        for rg in rowGroups {
            var row = LyricRow(items: [], totalWidth: 0)
            for group in rg {
                for item in group.items {
                    let lt = measureLeadTracking(row.items.last, item)
                    item.leadTracking = lt
                    row.items.append(item)
                    row.totalWidth += lt + item.width + item.trailSpace
                }
            }
            if let last = row.items.last {
                row.totalWidth -= last.trailSpace
                last.trailSpace = 0
                rows.append(row)
            }
        }
        return rows
    }

    private func needsHanTracking(left: LaidOutChar?, rightChar: String, rightHan: Bool) -> Bool {
        guard let left else { return false }
        if left.han {
            return MetalUnicode.isLetterOrNumber(rightChar)
        }
        return rightHan && MetalUnicode.isLetterOrNumber(left.char)
    }

    private func measureEnglishPairTracking(left: String, right: String, advance: Double, limit: Double, fontSize: Double, fontWeight: Int) -> Double {
        let a = measurer.measure(left, fontSize: fontSize, fontWeight: fontWeight)
        let b = measurer.measure(right, fontSize: fontSize, fontWeight: fontWeight)
        let naturalGap = advance - a.actualBoundingBoxRight - b.actualBoundingBoxLeft
        let inkWidth = a.actualBoundingBoxLeft + a.actualBoundingBoxRight + b.actualBoundingBoxLeft + b.actualBoundingBoxRight
        let preferredGap = inkWidth * MetalLongNoteConstants.englishLongNoteGapPerInkWidth
        return min(limit, max(0, preferredGap - naturalGap))
    }

    private func layoutLongNotes(
        syllables: [LaidOutSyllable],
        glyphsBySyllable: [String: [Int: MetalLongNoteGlyphRef]],
        manualGlyphs: [ObjectIdentifier: MetalManualGlowMarkState]
    ) {
        final class Entry {
            let english: Bool
            let emphasisFactor: Double
            let unitStartTime: Double?
            let unitEndTime: Double?
            var glyphs: [(char: LaidOutChar, x: Double, rowY: Double)] = []

            init(english: Bool, emphasisFactor: Double, unitStartTime: Double? = nil, unitEndTime: Double? = nil) {
                self.english = english
                self.emphasisFactor = emphasisFactor
                self.unitStartTime = unitStartTime
                self.unitEndTime = unitEndTime
            }
        }

        var automaticUnits: [ObjectIdentifier: Entry] = [:]
        var entries: [Entry] = []
        var manualEntry: Entry?

        func addEntry(english: Bool, emphasisFactor: Double, unitStartTime: Double? = nil, unitEndTime: Double? = nil) -> Entry {
            let entry = Entry(english: english, emphasisFactor: emphasisFactor, unitStartTime: unitStartTime, unitEndTime: unitEndTime)
            entries.append(entry)
            return entry
        }

        for syllable in syllables {
            let glyphs = glyphsBySyllable[syllable.syl.id]
            let marked = manualGlyphs[ObjectIdentifier(syllable.syl)]

            for ch in syllable.chars {
                ch.longNote = nil
                let entry: Entry

                if let effect = glyphs?[ch.indexInSyllable] {
                    manualEntry = nil
                    let key = ObjectIdentifier(effect.unit)
                    if let existing = automaticUnits[key] {
                        entry = existing
                    } else {
                        entry = addEntry(
                            english: effect.unit.lang == .en,
                            emphasisFactor: effect.unit.emphasisFactor,
                            unitStartTime: effect.unit.startTime,
                            unitEndTime: effect.unit.endTime
                        )
                        automaticUnits[key] = entry
                    }
                } else if let marked, marked.contains(ch.indexInSyllable), !MetalUnicode.isWhitespaceOnly(ch.char) {
                    let english = !ch.han && (syllable.syl.lang == .en || MetalUnicode.containsLatinOrDigit(ch.char))
                    if let existing = manualEntry, existing.english == english {
                        entry = existing
                    } else {
                        // 手动标注固定使用满系数 1.0
                        entry = addEntry(english: english, emphasisFactor: 1.0)
                        manualEntry = entry
                    }
                } else {
                    manualEntry = nil
                    continue
                }

                entry.glyphs.append((ch, syllable.x + ch.offsetX, syllable.rowY))
            }
            if syllable.spaceWidth > 0 { manualEntry = nil }
        }

        for entry in entries {
            var glyphStart = Double.infinity
            var glyphEnd = -Double.infinity
            var rowBounds: [Double: (left: Double, right: Double)] = [:]
            for (ch, x, rowY) in entry.glyphs {
                glyphStart = min(glyphStart, ch.startTime)
                glyphEnd = max(glyphEnd, ch.endTime)
                let right = x + ch.advance
                if let bounds = rowBounds[rowY] {
                    rowBounds[rowY] = (min(bounds.left, x), max(bounds.right, right))
                } else {
                    rowBounds[rowY] = (x, right)
                }
            }

            let start = entry.unitStartTime ?? glyphStart
            let end = entry.unitEndTime ?? glyphEnd
            let duration = end - start
            guard duration.isFinite && duration > 0 else { continue }
            let timing = MetalWordSpring.Timing(duration: duration, glyphCount: entry.glyphs.count)
            for (index, glyph) in entry.glyphs.enumerated() {
                guard let bounds = rowBounds[glyph.rowY] else { continue }
                let relativeCenter = glyph.x + glyph.char.advance * 0.5 - (bounds.left + bounds.right) * 0.5
                glyph.char.longNote = LaidOutNoteGlyph(
                    startTime: start,
                    timing: timing,
                    index: index,
                    stretchOffset: relativeCenter * 0.5,
                    emphasisFactor: entry.emphasisFactor
                )
            }
        }
    }

    func relayout(config: EngineConfigModel, prebakedAtlas: MetalGlyphAtlas.BakedSnapshot? = nil) {
        let metric = StagePerformance.begin("Lyrics Layout")

        let contentWidth = contentWidthPx
        let padX = paddingX
        let leadX = contentLeftPx + padX
        let backingX = contentLeftPx + contentWidth - padX
        let maxLineWidth = contentWidth - padX * 2.0
        let widescreen = stageLayout.widescreen
        let mobileTypography = stageLayout.mobileTypography
        let showTranslation = stageLayout.showTranslation

        let fonts = Self.resolvedFontSizes(
            contentWidth: contentWidth,
            widescreen: widescreen,
            mobileTypography: mobileTypography
        )
        let leadFontSize = fonts.lead
        let backingFontSize = fonts.backing
        let transFontWeight = 700
        let leadTransFontSize = fonts.leadTrans
        let backingTransFontSize = fonts.backingTrans

        cachedLongNoteSig = longNoteLayoutSignature(config)

        var glyphRequests: [MetalGlyphRequest] = []
        var results: [LaidOutLine] = []
        var docYs: [Double] = []
        var newInterludes: [Interlude] = []
        var latestVocalEndSec = 0.0
        var cursorY = 12.0

        let songHasMultipleVocalists = lines.contains { $0.role != .backing && $0.alignmentRight == true }

        for line in lines {
            let isBacking = (line.role == .backing)
            let isRightAligned = line.alignmentRight ?? isBacking
            let fontSize = isBacking ? backingFontSize : leadFontSize
            let fontWeight = 700
            let lineHeight: Double
            if widescreen {
                lineHeight = fontSize * (isBacking ? 1.32 : 1.46)
            } else {
                lineHeight = fontSize * (isBacking ? 1.24 : (mobileTypography ? 1.25 : 1.18))
            }
            // 对齐 vocalGroupWidthCoefficient = 0.85：单人主唱占满可用宽度的 100%，多人对唱及和声行占 85%
            let widthCoefficient = (isBacking || songHasMultipleVocalists) ? 0.85 : 1.0
            let maxWidthForLine = maxLineWidth * widthCoefficient

            let resolved = MetalLongNoteEngine.resolveLineLongNoteUnits(line: line, config: config)
            let englishTrackingGlyphs: [String: [Int: MetalLongNoteGlyphRef]]?
            if mobileTypography {
                englishTrackingGlyphs = nil
            } else if config.enWordDurationSec <= MetalLongNoteConstants.minEnglishLongNoteDurationSec {
                englishTrackingGlyphs = resolved.map
            } else {
                var minCfg = config
                minCfg.enWordDurationSec = MetalLongNoteConstants.minEnglishLongNoteDurationSec
                englishTrackingGlyphs = MetalLongNoteEngine.resolveLineLongNoteUnits(line: line, config: minCfg).map
            }

            let spaceWidth = measurer.measureWidth(" ", fontSize: fontSize, fontWeight: fontWeight)
            let hanTracking = mobileTypography ? 0.0 : fontSize * 0.015
            let mixedHanTracking = fontSize * (mobileTypography ? 0.075 : MetalLongNoteConstants.hanTrackingEm)
            let englishTrackingLimit = fontSize * MetalLongNoteConstants.englishLongNoteTrackingEm

            var spans: [MeasuredLyricSpan] = []
            var ordinaryLiftUnits: [OrdinaryLiftUnit] = []

            for (sIdx, syl) in line.syllables.enumerated() {
                let (wordW, graphemeOffsets) = measurer.measureGraphemeOffsets(syl.text, fontSize: fontSize, fontWeight: fontWeight)
                let trail = (syl.hasTrailingSpace && sIdx < line.syllables.count - 1) ? spaceWidth : 0.0

                let graphemes = Array(syl.text)
                var chars: [LaidOutChar] = []
                chars.reserveCapacity(graphemes.count)
                let sylDur = max(0.04, syl.endTime - syl.startTime)
                let trackingGlyphs = englishTrackingGlyphs?[syl.id]

                var innerTracking = 0.0
                for k in 0..<graphemes.count {
                    let chStr = String(graphemes[k])
                    let han = MetalUnicode.containsHan(chStr)
                    let previousChar = k > 0 ? chars[k - 1] : nil
                    let word = trackingGlyphs?[k]?.unit
                    glyphRequests.append(MetalGlyphRequest(char: chStr, fontSize: fontSize, fontWeight: fontWeight))

                    let prefixW = k < graphemeOffsets.count ? graphemeOffsets[k] : 0.0
                    let nextPrefixW = (k + 1 < graphemeOffsets.count) ? graphemeOffsets[k + 1] : wordW
                    let advance = max(1.0, nextPrefixW - prefixW)

                    if needsHanTracking(left: previousChar, rightChar: chStr, rightHan: han) {
                        innerTracking += ((previousChar?.han == true) && han) ? hanTracking : mixedHanTracking
                    } else if let prev = previousChar, let word, word.lang == .en, word === trackingGlyphs?[k - 1]?.unit {
                        let naturalAdvance = prefixW - (prev.offsetX - innerTracking)
                        innerTracking += measureEnglishPairTracking(
                            left: prev.char, right: chStr, advance: naturalAdvance,
                            limit: englishTrackingLimit, fontSize: fontSize, fontWeight: fontWeight
                        )
                    }

                    let fracStart = wordW > 0 ? prefixW / wordW : Double(k) / Double(max(1, graphemes.count))
                    let fracEnd = wordW > 0 ? nextPrefixW / wordW : Double(k + 1) / Double(max(1, graphemes.count))

                    chars.append(LaidOutChar(
                        char: chStr,
                        han: han,
                        offsetX: prefixW + innerTracking,
                        advance: advance,
                        startTime: syl.startTime + sylDur * fracStart,
                        endTime: syl.startTime + sylDur * fracEnd,
                        indexInSyllable: k
                    ))
                }
                if !chars.isEmpty {
                    // 对齐 Apple Music `SyllableContainerView` (0x95d054 / 0x95797c)：
                    // 普通英文单词 / 音节内所有字母作为一个刚体整体在 syl.startTime 同时抬升，不再拆成逐字母波浪；
                    // 若单个 span 内意外混含多个汉字或空格，则退化为按汉字 / 空格分词块各自整体抬升。
                    let hasHanOrSpace = chars.contains { $0.han || MetalUnicode.isWhitespaceOnly($0.char) }
                    if !hasHanOrSpace {
                        let unitIdx = ordinaryLiftUnits.count
                        ordinaryLiftUnits.append(OrdinaryLiftUnit(startTime: syl.startTime))
                        for ch in chars {
                            ch.ordinaryLiftUnitIndex = unitIdx
                        }
                    } else {
                        var currentTokenUnit: Int? = nil
                        for k in 0..<chars.count {
                            let ch = chars[k]
                            if MetalUnicode.isWhitespaceOnly(ch.char) {
                                currentTokenUnit = nil
                                ch.ordinaryLiftUnitIndex = -1
                            } else if ch.han {
                                currentTokenUnit = nil
                                let unitIdx = ordinaryLiftUnits.count
                                ordinaryLiftUnits.append(OrdinaryLiftUnit(startTime: ch.startTime))
                                ch.ordinaryLiftUnitIndex = unitIdx
                            } else if MetalUnicode.isPunctuationMarkOrFormatOnly(ch.char) {
                                if let existing = currentTokenUnit {
                                    ch.ordinaryLiftUnitIndex = existing
                                } else if k > 0 && chars[k - 1].ordinaryLiftUnitIndex >= 0 {
                                    ch.ordinaryLiftUnitIndex = chars[k - 1].ordinaryLiftUnitIndex
                                } else {
                                    let unitIdx = ordinaryLiftUnits.count
                                    ordinaryLiftUnits.append(OrdinaryLiftUnit(startTime: ch.startTime))
                                    ch.ordinaryLiftUnitIndex = unitIdx
                                }
                            } else {
                                if let existing = currentTokenUnit {
                                    ch.ordinaryLiftUnitIndex = existing
                                } else {
                                    let unitIdx = ordinaryLiftUnits.count
                                    ordinaryLiftUnits.append(OrdinaryLiftUnit(startTime: ch.startTime))
                                    currentTokenUnit = unitIdx
                                    ch.ordinaryLiftUnitIndex = unitIdx
                                }
                            }
                        }
                    }
                    spans.append(MeasuredLyricSpan(syl: syl, width: wordW + innerTracking, trailSpace: trail, chars: chars))
                }
            }

            let leadTrackingMeasurer: (MeasuredLyricSpan?, MeasuredLyricSpan) -> Double = { last, next in
                guard let last, last.syl !== next.syl, last.trailSpace == 0 else { return 0 }
                guard let lastChar = last.chars.last, let firstChar = next.chars.first else { return 0 }
                if self.needsHanTracking(left: lastChar, rightChar: firstChar.char, rightHan: firstChar.han) {
                    return (lastChar.han && firstChar.han) ? hanTracking : mixedHanTracking
                }
                let firstWord = englishTrackingGlyphs?[next.syl.id]?[firstChar.indexInSyllable]?.unit
                let prevWord = englishTrackingGlyphs?[last.syl.id]?[lastChar.indexInSyllable]?.unit
                if let fw = firstWord, fw.lang == .en, fw === prevWord {
                    return self.measureEnglishPairTracking(
                        left: lastChar.char,
                        right: firstChar.char,
                        advance: last.width - lastChar.offsetX + firstChar.offsetX,
                        limit: englishTrackingLimit,
                        fontSize: fontSize,
                        fontWeight: fontWeight
                    )
                }
                return 0
            }

            let groups = groupLyricsForWrap(spans)
            let baseWrapGroups = mobileTypography
                ? groupMobileWrapItems(groups: groups, fontSize: fontSize, fontWeight: fontWeight)
                : groups
            let wrapGroups = applyEffectWrapGrouping(
                groups: baseWrapGroups,
                maxWidth: maxWidthForLine,
                glyphsBySyllable: resolved.map,
                manualGlyphs: manualGlowGlyphs,
                measureLeadTracking: leadTrackingMeasurer
            )
            let rows = wrapLyricRows(
                groups: wrapGroups,
                maxWidth: maxWidthForLine,
                measureLeadTracking: leadTrackingMeasurer,
                maxRowUnits: Double.infinity
            )

            let sweepWordMeta = MetalLongNoteEngine.resolveSweepWordInfo(line: line)
            var syllables: [LaidOutSyllable] = []
            var sweepSpans: [MetalSweepSpan] = []
            var sweepGlyphCount = 0

            for (rIdx, row) in rows.enumerated() {
                let baselineY = Double(rIdx) * lineHeight + fontSize * 0.88
                let rowInkWidth = row.totalWidth - (row.items.last?.trailSpace ?? 0)
                let rowStartX = isRightAligned ? (backingX - rowInkWidth) : leadX
                var x = rowStartX
                var rowX = 0.0
                // 每个折行视觉行使用独立局部 X 坐标系 [0, rowInkWidth]，对齐 Apple 逐视觉行 LineView，杜绝行尾满羽化渗入下一行
                let sweepOffsetX = -rowStartX

                for (itemIdx, item) in row.items.enumerated() {
                    x += item.leadTracking
                    rowX += item.leadTracking
                    let firstIdx = item.chars.first?.indexInSyllable ?? 0
                    let charCount = item.chars.count
                    syllables.append(LaidOutSyllable(
                        syl: item.syl,
                        x: x,
                        rowY: baselineY,
                        sweepOffsetX: sweepOffsetX,
                        sweepGlyphOffset: sweepGlyphCount - firstIdx,
                        width: item.width,
                        spaceWidth: item.trailSpace,
                        chars: item.chars
                    ))

                    if charCount > 0 {
                        let spanStartTime = item.chars[0].startTime
                        let spanEndTime = item.chars[charCount - 1].endTime
                        let nextItem: MeasuredLyricSpan? = (itemIdx + 1 < row.items.count) ? row.items[itemIdx + 1] : nil
                        let sameSyllableFollows = (nextItem?.syl === item.syl)
                        let nonPunctCount = item.chars.reduce(0) {
                            $0 + (MetalUnicode.isPunctuationMarkOrFormatOnly($1.char) ? 0 : 1)
                        }
                        let sylTextCount = nonPunctCount > 0 ? nonPunctCount : charCount
                        let meta = item.chars.last.flatMap { sweepWordMeta[item.syl.id]?[$0.indexInSyllable] }
                            ?? item.chars.first.flatMap { sweepWordMeta[item.syl.id]?[$0.indexInSyllable] }
                        let wordLength = meta?.wordLength ?? max(1, sylTextCount)
                        let isWordEnd: Bool
                        if sameSyllableFollows {
                            isWordEnd = false
                        } else if item.trailSpace > 0 {
                            isWordEnd = true
                        } else {
                            isWordEnd = meta?.isWordEnd ?? true
                        }
                        let hasNextSyllableInWord = !isWordEnd && nextItem != nil

                        sweepSpans.append(MetalSweepSpan(
                            rowIndex: rIdx,
                            startTime: spanStartTime,
                            endTime: spanEndTime,
                            startX: rowX,
                            endX: rowX + item.width,
                            wordLength: wordLength,
                            syllableTextCount: sylTextCount,
                            hasNextSyllableInWord: hasNextSyllableInWord,
                            isWordEnd: isWordEnd,
                            glyphCount: charCount
                        ))
                        sweepGlyphCount += charCount
                    }

                    let adv = item.width + item.trailSpace
                    x += adv
                    rowX += adv
                }
            }

            var lineTotalHeight = max(lineHeight, Double(rows.count) * lineHeight)

            // 翻译副标题逐字排版：以正文末行 descender 底部为基准独立留白，避免行高差异挤压译文间距
            let lineTransFontSize = isBacking ? backingTransFontSize : leadTransFontSize
            let lineTransLineHeight = ceil(lineTransFontSize * 1.32)
            var transChars: [LaidOutTransChar] = []
            if showTranslation, let trans = line.translation, !trans.isEmpty {
                let wrappedTrans = wrapPlainText(trans, maxWidth: maxWidthForLine, fontSize: lineTransFontSize, fontWeight: transFontWeight)
                let lastRowVisualBottom = Double(max(0, rows.count - 1)) * lineHeight + fontSize * 1.10
                let translationTopGap: Double = widescreen
                    ? round(fontSize * (isBacking ? 0.30 : 0.31))
                    : round(fontSize * (isBacking ? 0.28 : 0.32))
                let transStartY = lastRowVisualBottom + translationTopGap + lineTransFontSize * 0.86
                for (tIdx, txt) in wrappedTrans.enumerated() {
                    let (rowW, transOffsets) = measurer.measureGraphemeOffsets(txt, fontSize: lineTransFontSize, fontWeight: transFontWeight)
                    let rowX = isRightAligned ? (backingX - rowW) : leadX
                    let rowY = transStartY + Double(tIdx) * lineTransLineHeight
                    let gs = Array(txt)
                    for k in 0..<gs.count {
                        let chStr = String(gs[k])
                        if MetalUnicode.isWhitespaceOnly(chStr) { continue }
                        glyphRequests.append(MetalGlyphRequest(char: chStr, fontSize: lineTransFontSize, fontWeight: transFontWeight))
                        let px = k < transOffsets.count ? transOffsets[k] : 0.0
                        transChars.append(LaidOutTransChar(char: chStr, x: rowX + px, y: rowY))
                    }
                }
                let transBottomY = transStartY + Double(max(0, wrappedTrans.count - 1)) * lineTransLineHeight + lineTransFontSize * 0.24
                lineTotalHeight = max(lineTotalHeight, transBottomY + 4.0)
            }

            let sweep = MetalLyricSweep.build(
                spans: sweepSpans,
                feather: MetalLongNoteConstants.lyricSweepFeatherPt
            )
            layoutLongNotes(syllables: syllables, glyphsBySyllable: resolved.map, manualGlyphs: manualGlowGlyphs)
            let vocalStartSec = min(line.startTime, sweep.startTime)
            let vocalEndSec = sweepSpans.reduce(line.endTime) { max($0, $1.endTime) }
            let lineIndex = results.count
            let isIntro = (lineIndex == 0)
            let gapBeforeLine = vocalStartSec - latestVocalEndSec
            if gapBeforeLine > Self.interludeThresholdSec {
                let startTime = isIntro ? 0.0 : (latestVocalEndSec + 0.1)
                let endTime = vocalStartSec
                newInterludes.append(Interlude(
                    previousLineIndex: lineIndex - 1,
                    nextLineIndex: lineIndex,
                    startTime: startTime,
                    endTime: endTime,
                    showStart: startTime,
                    showEnd: max(startTime + 0.5, endTime - Self.interludeExitLeadSec)
                ))
            }
            latestVocalEndSec = max(latestVocalEndSec, vocalEndSec)

            results.append(LaidOutLine(
                line: line,
                fontSize: fontSize,
                fontWeight: fontWeight,
                lineHeight: lineHeight,
                isBacking: isBacking,
                isRightAligned: isRightAligned,
                docY: cursorY,
                height: lineTotalHeight,
                vocalStartSec: vocalStartSec,
                vocalEndSec: vocalEndSec,
                syllables: syllables,
                sweep: sweep,
                ordinaryLiftUnits: ordinaryLiftUnits,
                transFontSize: lineTransFontSize,
                transChars: transChars,
                unitList: resolved.list
            ))
            docYs.append(cursorY)

            let hasTranslation = !transChars.isEmpty
            let gapAfter: Double = isBacking
                ? (widescreen ? 30 : 22)
                : (widescreen ? (hasTranslation ? 48 : 38) : (mobileTypography ? 28 : 34))
            cursorY += lineTotalHeight + gapAfter
        }

        laidOut = results
        isWordSyncedTrack = results.contains { $0.syllables.count > 1 }
        interludes = newInterludes
        lineDocYs = docYs
        interludeLineYs = Array(repeating: 0, count: docYs.count)
        layoutTimeSec = .nan
        totalContentHeight = cursorY + cssHeight * 0.55

        StagePerformance.end("Lyrics Layout", metric)
        if let prebaked = prebakedAtlas,
           atlas.canReuseSnapshot(prebaked, for: glyphRequests, mobileTypography: mobileTypography) {
            atlas.commitSnapshot(prebaked)
        } else {
            atlas.build(requests: glyphRequests, mobileTypography: mobileTypography)
        }
        bindAtlasGlyphIndices()
    }

    /// 排版与图集构建完成后一次性将所有正文与译文字形绑定为图集数组整数下标，120Hz 渲染循环彻底零字符串分配与字典哈希
    private func bindAtlasGlyphIndices() {
        for item in laidOut {
            let fontSize = item.fontSize
            let fontWeight = item.fontWeight
            for s in item.syllables {
                for ch in s.chars {
                    ch.glyphIndex = atlas.indexOf(char: ch.char, fontSize: fontSize, fontWeight: fontWeight)
                }
            }
            let transFontSize = item.transFontSize
            for idx in item.transChars.indices {
                item.transChars[idx].glyphIndex = atlas.indexOf(char: item.transChars[idx].char, fontSize: transFontSize, fontWeight: 700)
            }
        }
    }

    /// 供自动化测试校验所有正文与译文字符均已完成图集整数下标绑定且与字形字典 1:1 一致
    func debugVerifyBoundGlyphIndices() -> (boundMain: Int, boundTrans: Int, mismatched: Int, hasSpecials: Bool) {
        var boundMain = 0
        var boundTrans = 0
        var mismatched = 0
        for item in laidOut {
            for s in item.syllables {
                for ch in s.chars {
                    if ch.char.isEmpty || MetalUnicode.isWhitespaceOnly(ch.char) { continue }
                    let expected = atlas.get(char: ch.char, fontSize: item.fontSize, fontWeight: item.fontWeight)
                    let actual = atlas.metric(at: ch.glyphIndex)
                    if expected != nil, actual?.key == expected?.key {
                        boundMain += 1
                    } else {
                        mismatched += 1
                    }
                }
            }
            for tc in item.transChars {
                if tc.char.isEmpty || MetalUnicode.isWhitespaceOnly(tc.char) { continue }
                let expected = atlas.get(char: tc.char, fontSize: item.transFontSize, fontWeight: 700)
                let actual = atlas.metric(at: tc.glyphIndex)
                if expected != nil, actual?.key == expected?.key {
                    boundTrans += 1
                } else {
                    mismatched += 1
                }
            }
        }
        return (boundMain, boundTrans, mismatched, atlas.dotMetric != nil && atlas.pillMetric != nil)
    }

    private func wrapPlainText(_ text: String, maxWidth: Double, fontSize: Double, fontWeight: Int) -> [String] {
        if measurer.measureWidth(text, fontSize: fontSize, fontWeight: fontWeight) <= maxWidth {
            return [text]
        }
        var parts: [String] = []
        var buf = ""
        var inSpace = false
        for ch in text {
            let sp = ch.isWhitespace
            if buf.isEmpty {
                buf.append(ch)
                inSpace = sp
            } else if sp == inSpace {
                buf.append(ch)
            } else {
                parts.append(buf)
                buf = String(ch)
                inSpace = sp
            }
        }
        if !buf.isEmpty { parts.append(buf) }

        var out: [String] = []
        var cur = ""
        for part in parts {
            if measurer.measureWidth(cur + part, fontSize: fontSize, fontWeight: fontWeight) <= maxWidth {
                cur += part
                continue
            }
            let trimmedCur = cur.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedCur.isEmpty { out.append(trimmedCur) }
            cur = ""
            let trimmedPart = String(part.drop(while: { $0.isWhitespace }))
            for ch in trimmedPart {
                let chStr = String(ch)
                if !cur.isEmpty && measurer.measureWidth(cur + chStr, fontSize: fontSize, fontWeight: fontWeight) > maxWidth {
                    out.append(cur)
                    cur = ""
                }
                cur += chStr
            }
        }
        let finalTrim = cur.trimmingCharacters(in: .whitespacesAndNewlines)
        if !finalTrim.isEmpty { out.append(finalTrim) }
        return out
    }

    // MARK: - 活跃句查找、间奏布局与点击命中

    func getPlaybackLayout(nowSec: Double) -> PlaybackLyricLayout {
        if nowSec == layoutTimeSec { return cachedPlaybackLayout }
        layoutTimeSec = nowSec
        cachedPlaybackLayout.lineYs = lineDocYs
        cachedPlaybackLayout.focus = nil

        guard let interlude = interludes.first(where: { nowSec >= $0.showStart && nowSec < $0.showEnd }) else {
            cachedPlaybackLayout.interlude = nil
            return cachedPlaybackLayout
        }
        cachedPlaybackLayout.interlude = interlude

        let elapsed = nowSec - interlude.showStart
        let remaining = interlude.showEnd - nowSec
        let widescreen = stageLayout.widescreen
        let hasPrev = interlude.previousLineIndex >= 0
        let gapPx: Double = hasPrev
            ? (widescreen ? 46.0 : 40.0) * smoothstep01(elapsed / Self.interludeOpenSec) * smoothstep01(remaining / Self.interludeCloseSec)
            : 0.0

        if gapPx > 0 {
            if interludeLineYs.count != lineDocYs.count {
                interludeLineYs = Array(repeating: 0, count: lineDocYs.count)
            }
            for i in 0..<lineDocYs.count {
                interludeLineYs[i] = lineDocYs[i] + (i >= interlude.nextLineIndex ? gapPx : 0)
            }
            cachedPlaybackLayout.lineYs = interludeLineYs
        }

        let nextY = cachedPlaybackLayout.lineYs[interlude.nextLineIndex]
        let previous: LaidOutLine? = interlude.previousLineIndex >= 0 ? laidOut[interlude.previousLineIndex] : nil
        let dotY = previous.map { ($0.docY + $0.height + nextY) * 0.5 } ?? (nextY - (widescreen ? 58.0 : 48.0))
        let dotFocusY = dotY - laidOut[interlude.nextLineIndex].fontSize * 0.64
        let focusWeight = smoothstep01((elapsed - 0.14) / 0.50) * smoothstep01(remaining / Self.interludeFocusReleaseSec)
        let baseY = remaining < Self.interludeFocusReleaseSec ? nextY : (previous?.docY ?? nextY)
        cachedPlaybackLayout.focus = MetalInterludeScrollFocus(
            docY: baseY + (dotFocusY - baseY) * focusWeight,
            nextLineIndex: interlude.nextLineIndex,
            weight: focusWeight,
            gapPx: gapPx
        )
        return cachedPlaybackLayout
    }

    /// 整句基本唱完（最后 ≤ 0.06s 收尾）才允许换行，确保快歌/说唱最后一个字完整亮完再上滚；
    /// 句间有停顿气口时，唱完后立刻触发原版 0.42s..0.64s 提前预滚，下一句开口即稳稳落位
    private static func isLineInTail(startSec: Double, endSec: Double, nowSec: Double) -> Bool {
        let dur = max(0.05, endSec - startSec)
        let tailAllowance = min(0.06, dur * 0.08)
        return nowSec >= endSec - tailAllowance
    }

    /// 原版 Apple Music 换行选句逻辑：
    /// - 快歌连唱等待整句唱完（最后 ≤ 0.06s）再换行，长音拖尾句（如《受难曲》）也会完整唱完高潮再滚动，绝不抢跑截断；
    /// - 句间有气口停顿时按自适应弹簧提前量 (0.42s..0.64s) 预滚，下一句开口即稳稳落位；
    /// - 双人对唱重叠时与预滚共享同一 `isLineInTail` 交接阈值，全程严格单调不回跳。
    func resolveActiveLine(nowSec: Double, allowLookahead: Bool = true) -> ActiveLineSelection {
        guard !laidOut.isEmpty else { return ActiveLineSelection(index: 0, transitionGapSec: 0.20) }

        var curLead = -1
        var curBacking = -1
        var lastStarted = -1
        var lastStartedLead = -1

        for i in 0..<laidOut.count {
            let item = laidOut[i]
            if nowSec >= item.vocalStartSec {
                lastStarted = i
                if !item.isBacking {
                    lastStartedLead = i
                }
            }
            guard nowSec >= item.vocalStartSec && nowSec < item.vocalEndSec else { continue }
            if !item.isBacking {
                if curLead == -1 {
                    curLead = i
                } else {
                    let prev = laidOut[curLead]
                    if Self.isLineInTail(startSec: prev.vocalStartSec, endSec: prev.vocalEndSec, nowSec: nowSec) {
                        curLead = i
                    }
                }
            } else {
                if curBacking == -1 {
                    curBacking = i
                } else {
                    let prev = laidOut[curBacking]
                    if Self.isLineInTail(startSec: prev.vocalStartSec, endSec: prev.vocalEndSec, nowSec: nowSec) {
                        curBacking = i
                    }
                }
            }
        }

        let currentIdx: Int
        if curLead != -1 {
            currentIdx = curLead
        } else if curBacking != -1 {
            currentIdx = curBacking
        } else if lastStartedLead != -1 {
            currentIdx = lastStartedLead
        } else {
            currentIdx = lastStarted
        }

        if allowLookahead {
            let searchStart = max(0, currentIdx + 1)
            var nextIdx = -1
            for j in searchStart..<laidOut.count {
                if laidOut[j].vocalStartSec > nowSec {
                    if !laidOut[j].isBacking {
                        nextIdx = j
                        break
                    }
                    if nextIdx == -1 {
                        nextIdx = j
                    }
                }
            }

            if nextIdx != -1 {
                let nextItem = laidOut[nextIdx]
                let gap: Double
                let canAdvanceFromPrev: Bool
                if currentIdx >= 0 {
                    let prevItem = laidOut[currentIdx]
                    gap = max(0.0, nextItem.vocalStartSec - prevItem.vocalEndSec)
                    canAdvanceFromPrev = Self.isLineInTail(
                        startSec: prevItem.vocalStartSec,
                        endSec: prevItem.vocalEndSec,
                        nowSec: nowSec
                    )
                } else {
                    gap = 0.75
                    canAdvanceFromPrev = true
                }

                if canAdvanceFromPrev {
                    let spring = MetalCascadeSpringScrollEngine.appleLineChangeSpring(
                        gapSec: gap,
                        isWordSynced: isWordSyncedTrack
                    )
                    if nowSec + spring.leadSec >= nextItem.vocalStartSec {
                        return ActiveLineSelection(index: nextIdx, transitionGapSec: gap)
                    }
                }
            }
        }

        if currentIdx >= 0 {
            let prevGap: Double = currentIdx > 0
                ? max(0.0, laidOut[currentIdx].vocalStartSec - laidOut[currentIdx - 1].vocalEndSec)
                : 0.75
            return ActiveLineSelection(index: currentIdx, transitionGapSec: prevGap)
        }
        return ActiveLineSelection(index: 0, transitionGapSec: 0.75)
    }

    func findActiveLineIndex(nowSec: Double, allowLookahead: Bool = true) -> Int {
        resolveActiveLine(nowSec: nowSec, allowLookahead: allowLookahead).index
    }

    /// 供自动化测试检查折行后每一视觉行的纯文本序列（按 `rowY` 分组）
    func debugRowTexts(at lineIndex: Int) -> [String] {
        guard lineIndex >= 0 && lineIndex < laidOut.count else { return [] }
        let item = laidOut[lineIndex]
        var rows: [(y: Double, text: String)] = []
        for syl in item.syllables {
            let chunk = syl.chars.map(\.char).joined() + (syl.spaceWidth > 0 ? " " : "")
            if let idx = rows.firstIndex(where: { abs($0.y - syl.rowY) < 0.5 }) {
                rows[idx].text += chunk
            } else {
                rows.append((syl.rowY, chunk))
            }
        }
        return rows.map { $0.text.trimmingCharacters(in: .whitespaces) }
    }

    /// 供自动化测试检查折行后每一视觉行的实际渲染宽度
    func debugRowWidths(at lineIndex: Int) -> [Double] {
        guard lineIndex >= 0 && lineIndex < laidOut.count else { return [] }
        let item = laidOut[lineIndex]
        var rows: [(y: Double, minX: Double, maxX: Double)] = []
        for syl in item.syllables {
            let left = syl.x
            let right = syl.x + syl.width
            if let idx = rows.firstIndex(where: { abs($0.y - syl.rowY) < 0.5 }) {
                rows[idx].minX = min(rows[idx].minX, left)
                rows[idx].maxX = max(rows[idx].maxX, right)
            } else {
                rows.append((syl.rowY, left, right))
            }
        }
        return rows.map { max(0, $0.maxX - $0.minX) }
    }

    func hitTestLine(y: Double, x: Double?, springStates: [MetalLineSpringState]) -> Int {
        if let x, !(x >= contentLeftPx && x <= contentLeftPx + contentWidthPx) { return -1 }
        for i in 0..<min(laidOut.count, springStates.count) {
            let st = springStates[i]
            if y >= st.y - 10 && y <= st.y + laidOut[i].height + 16 {
                return i
            }
        }
        return -1
    }

    /// 供自动化测试推进单行普通字抬升弹簧并读取每字当前垂直抬起量（pt）
    func debugStepAndSampleOrdinaryLiftY(at lineIndex: Int, nowSec: Double, dtSec: Double) -> [Double] {
        guard lineIndex >= 0 && lineIndex < laidOut.count else { return [] }
        let item = laidOut[lineIndex]
        stepOrdinaryLiftUnits(for: item, nowSec: nowSec, dtSec: dtSec, isOffscreen: false)
        return item.ordinaryLiftUnits.map { -MetalWordSpring.settledLiftPx * $0.spring.value }
    }

    private func stepOrdinaryLiftUnits(for item: LaidOutLine, nowSec: Double, dtSec: Double, isOffscreen: Bool) {
        guard !item.ordinaryLiftUnits.isEmpty else { return }
        if item.allOrdinaryUnitsSettledAtOne && nowSec >= item.vocalEndSec {
            return
        }
        if !item.hasActiveOrdinaryLift && !item.allOrdinaryUnitsSettledAtOne && nowSec < item.vocalStartSec {
            return
        }
        if isOffscreen {
            if nowSec > item.vocalEndSec + 1.5 {
                for uIdx in item.ordinaryLiftUnits.indices {
                    item.ordinaryLiftUnits[uIdx].spring.value = 1.0
                    item.ordinaryLiftUnits[uIdx].spring.velocity = 0.0
                }
                item.hasActiveOrdinaryLift = false
                item.allOrdinaryUnitsSettledAtOne = true
                return
            }
            if nowSec < item.vocalStartSec - 0.5 {
                for uIdx in item.ordinaryLiftUnits.indices {
                    item.ordinaryLiftUnits[uIdx].spring.reset()
                }
                item.hasActiveOrdinaryLift = false
                item.allOrdinaryUnitsSettledAtOne = false
                return
            }
        }
        var anyMoving = false
        var allAtOne = true
        for uIdx in item.ordinaryLiftUnits.indices {
            let target = (nowSec >= item.ordinaryLiftUnits[uIdx].startTime) ? 1.0 : 0.0
            let moving = item.ordinaryLiftUnits[uIdx].spring.step(target: target, dt: dtSec)
            if moving { anyMoving = true }
            if target < 0.5 || moving || item.ordinaryLiftUnits[uIdx].spring.value < 0.9999 {
                allAtOne = false
            }
        }
        item.hasActiveOrdinaryLift = anyMoving
        item.allOrdinaryUnitsSettledAtOne = allAtOne
    }

    /// 原版点按跳转逐字扫光瞬时复位（0x982190..0x982474）：将目标行扫光前沿与普通字抬升弹簧立刻清回行首，杜绝旧进度闪影
    func resetLineProgressForTap(at index: Int) {
        guard index >= 0 && index < laidOut.count else { return }
        let item = laidOut[index]
        item.sweep.update(nowSec: item.line.startTime - 0.001)
        for uIdx in item.ordinaryLiftUnits.indices {
            item.ordinaryLiftUnits[uIdx].spring.reset()
        }
        item.hasActiveOrdinaryLift = false
        item.allOrdinaryUnitsSettledAtOne = false
        item.longNoteLiftReturnSpring.reset()
        item.wasLineSelectedForLift = false
    }

    // MARK: - 逐帧长音膨胀、精确三次贝塞尔与间奏三点状态机

    @inline(__always)
    private func clamp01(_ v: Double) -> Double { min(1.0, max(0.0, v)) }

    @inline(__always)
    private static func clamp01Static(_ v: Double) -> Double { min(1.0, max(0.0, v)) }

    @inline(__always)
    private func smoothstep01(_ v: Double) -> Double {
        let t = clamp01(v)
        return t * t * (3.0 - 2.0 * t)
    }

    /// 精确求解标准三次贝塞尔时间曲线 `cubic-bezier(x1, y1, x2, y2)`（等价 CAMediaTimingFunction），零内存分配
    static func evalCubicBezier(x1: Double, y1: Double, x2: Double, y2: Double, t rawT: Double) -> Double {
        let x = clamp01Static(rawT)
        if x <= 0.0 { return 0.0 }
        if x >= 1.0 { return 1.0 }

        let cx = 3.0 * x1
        let bx = 3.0 * (x2 - x1) - cx
        let ax = 1.0 - cx - bx

        let cy = 3.0 * y1
        let by = 3.0 * (y2 - y1) - cy
        let ay = 1.0 - cy - by

        @inline(__always)
        func sampleX(_ u: Double) -> Double { ((ax * u + bx) * u + cx) * u }
        @inline(__always)
        func sampleDerivativeX(_ u: Double) -> Double { (3.0 * ax * u + 2.0 * bx) * u + cx }
        @inline(__always)
        func sampleY(_ u: Double) -> Double { ((ay * u + by) * u + cy) * u }

        var u = x
        for _ in 0..<6 {
            let err = sampleX(u) - x
            if abs(err) < 1e-6 { break }
            let d = sampleDerivativeX(u)
            if abs(d) < 1e-6 { break }
            u -= err / d
        }
        if u < 0.0 || u > 1.0 || abs(sampleX(u) - x) > 1e-4 {
            var lo = 0.0
            var hi = 1.0
            u = x
            for _ in 0..<12 {
                let val = sampleX(u)
                if abs(val - x) < 1e-6 { break }
                if val < x { lo = u } else { hi = u }
                u = (lo + hi) * 0.5
            }
        }
        return clamp01Static(sampleY(u))
    }

    /// 计算 2×2 环境（横/竖屏 × 封面/歌词态）对应的目标背景饱和度倍率与目标模糊半径
    static func backdropEnvironmentTargets(isLandscape: Bool, lyricsMode: Double) -> (satScale: Double, blurRadius: Double) {
        let m = clamp01Static(lyricsMode)
        if isLandscape {
            let sat = (2.9 + (2.4 - 2.9) * m) / 2.4
            let blur = 200.0 + (120.0 - 200.0) * m
            return (sat, blur)
        } else {
            let sat = (2.4 + (2.0 - 2.4) * m) / 2.4
            let blur = 160.0 + (85.0 - 160.0) * m
            return (sat, blur)
        }
    }

    /// 计算歌词层非对称进出转场的实时透明度与纵向位移：
    /// - 进场：延迟 0.10s 后用 0.18s easeInOut 淡入，同时 0.30s cubic-bezier(0.33, 0, 0.20, 1) 从 +130pt 滑落归零；
    /// - 退场：0.0s 延迟、0.10s easeInOut 极速清空，让回落的大封面画面完全干净。
    static func sampleLyricsLayerTransition(
        entering: Bool,
        elapsed: Double,
        startAlpha: Double,
        startOffsetY: Double
    ) -> (alpha: Double, offsetY: Double) {
        let t = max(0.0, elapsed)
        if entering {
            let fadeU = clamp01Static((t - lyricsEnterDelaySec) / lyricsEnterFadeDurationSec)
            let fadeEase = evalCubicBezier(x1: 0.42, y1: 0.0, x2: 0.58, y2: 1.0, t: fadeU)
            let alpha = startAlpha + (1.0 - startAlpha) * fadeEase

            let moveU = clamp01Static(t / lyricsEnterOffsetDurationSec)
            let moveEase = evalCubicBezier(x1: 0.33, y1: 0.0, x2: 0.20, y2: 1.0, t: moveU)
            let offsetY = startOffsetY * (1.0 - moveEase)
            return (alpha, offsetY)
        } else {
            let exitU = clamp01Static(t / lyricsExitFadeDurationSec)
            let exitEase = evalCubicBezier(x1: 0.42, y1: 0.0, x2: 0.58, y2: 1.0, t: exitU)
            let alpha = startAlpha * (1.0 - exitEase)
            let offsetY = startOffsetY + (lyricsExitTargetOffsetY - startOffsetY) * exitEase
            return (alpha, offsetY)
        }
    }

    /// 计算间奏三点在任意时刻的几何位置、缩放与透明度：
    /// - 尺寸：iPhone 12pt 圆点 + 8pt 间距（iPad 等比 15pt + 10pt）；
    /// - 错位锚点：左点 anchorPoint.x +1.3、右点 -1.3，使膨胀时整体外扩、收缩时向中心聚拢；
    /// - 整数周期呼吸：在 [startTime, endTime - 1.8] 内按 floor(span * 0.25) 均分整数周期，0.9× ⇄ 1.2× 交替并在 endTime - 1.8 精准落回 0.9×；
    /// - 逐点充能：开场留 1.0s 缓冲，随后三点依次在 (dotSlot - 0.1s) 内由 0.25 渐亮至 1.0；
    /// - 收尾预热脉冲：endTime - 1.8 起 1.0s ease 膨至 1.2×，endTime - 0.8 起并发 0.3s 弹缩至 0.2× 与 0.5s 淡出。
    static func sampleInterludeDots(
        nowSec: Double,
        interlude: Interlude,
        startX: Double,
        anchorY: Double,
        widescreen: Bool,
        layerAlpha: Double = 1.0
    ) -> [InterludeDotSample] {
        guard nowSec >= interlude.showStart && nowSec < interlude.showEnd else { return [] }

        let dotLength: Double = widescreen ? 15.0 : 12.0
        let dotMargin: Double = widescreen ? 10.0 : 8.0
        let dotSpacing: Double = dotLength + dotMargin
        let activeEnd = interlude.endTime - interludeCueLeadSec
        let elapsed = max(0.0, nowSec - interlude.startTime)

        let groupScale: Double
        let exitAlpha: Double
        if nowSec < activeEnd {
            let breathSpan = max(0.5, activeEnd - interlude.startTime)
            let breathCount = max(1.0, floor(breathSpan * 0.25))
            let halfCycle = (breathSpan / breathCount) * 0.5
            let totalHalfCycles = Int(breathCount) * 2
            let rawHalfIdx = Int(floor(elapsed / halfCycle))
            let halfIdx = min(totalHalfCycles - 1, max(0, rawHalfIdx))
            let localT = elapsed - Double(halfIdx) * halfCycle
            let moveDur = max(0.1, halfCycle - 0.4)
            let u = clamp01Static((localT - 0.2) / moveDur)
            let ease = evalCubicBezier(x1: 0.42, y1: 0.0, x2: 0.58, y2: 1.0, t: u)
            if halfIdx % 2 == 0 {
                groupScale = 0.9 + (1.2 - 0.9) * ease
            } else {
                groupScale = 1.2 + (0.9 - 1.2) * ease
            }
            exitAlpha = 1.0
        } else {
            let cueElapsed = nowSec - activeEnd
            if cueElapsed < 1.0 {
                let u = clamp01Static(cueElapsed / 1.0)
                let ease = evalCubicBezier(x1: 0.25, y1: 0.1, x2: 0.25, y2: 1.0, t: u)
                groupScale = 0.9 + (1.2 - 0.9) * ease
                exitAlpha = 1.0
            } else {
                let shrinkU = clamp01Static((cueElapsed - 1.0) / 0.30)
                let shrinkEase = evalCubicBezier(x1: 0.42, y1: 0.0, x2: 0.58, y2: 1.0, t: shrinkU)
                groupScale = 1.2 + (0.2 - 1.2) * shrinkEase

                let fadeU = clamp01Static((cueElapsed - 1.0) / 0.50)
                let fadeEase = evalCubicBezier(x1: 0.42, y1: 0.0, x2: 0.58, y2: 1.0, t: fadeU)
                exitAlpha = 1.0 - fadeEase
            }
        }
        if exitAlpha <= 0.004 || groupScale <= 0.004 { return [] }

        let chargeStart = interlude.startTime + 1.0
        let dotSlot = max(0.2, (activeEnd - chargeStart) / 3.0)
        let dotFadeDur = max(0.1, dotSlot - 0.1)

        var samples: [InterludeDotSample] = []
        samples.reserveCapacity(3)
        for d in 0..<3 {
            let enterT = clamp01Static((elapsed - Double(d) * 0.06) / 0.80)
            let enterEase = evalCubicBezier(x1: 0.25, y1: 0.1, x2: 0.25, y2: 1.0, t: enterT)
            if enterEase <= 0.004 { continue }

            let dotScale = 0.2 + (groupScale - 0.2) * enterEase
            let size = dotLength * max(0.0, dotScale)
            if size <= 0.2 { continue }

            let dotChargeStart = chargeStart + Double(d) * dotSlot
            let chargeP = clamp01Static((nowSec - dotChargeStart) / dotFadeDur)
            let lit = evalCubicBezier(x1: 0.42, y1: 0.0, x2: 0.58, y2: 1.0, t: chargeP)
            let baseDotAlpha = 0.25 + 0.75 * lit
            let alpha = baseDotAlpha * enterEase * exitAlpha * layerAlpha
            if alpha <= 0.004 { continue }

            let baseCenterX = startX + dotLength * 0.5 + Double(d) * dotSpacing
            let anchorOffsetX: Double = (d == 0 ? 1.3 : (d == 2 ? -1.3 : 0.0)) * dotLength
            let centerX = baseCenterX + anchorOffsetX * (1.0 - dotScale)
            samples.append(InterludeDotSample(
                centerX: centerX,
                centerY: anchorY,
                size: size,
                scale: dotScale,
                alpha: alpha
            ))
        }
        return samples
    }

    private func pushInstance(
        ptr: UnsafeMutablePointer<MetalGlyphInstance>,
        count: Int,
        x: Double, y: Double, w: Double, h: Double,
        u0: Double, v0: Double, u1: Double, v1: Double,
        sweepEnabled: Double, baseAlpha: Double, hiAlpha: Double, dofLevel: Double,
        sweepDistLeft: Double, sweepDistRight: Double, feather: Double, flags: Double,
        projectionX: Double = 0, projectionY: Double = 0, depthPx: Double = 0
    ) -> Int {
        guard count < Self.maxInstances else {
            droppedInstancesCount &+= 1
            return count
        }
        ptr[count] = MetalGlyphInstance(
            rect: SIMD4<Float>(Float(x), Float(y), Float(w), Float(h)),
            uvRect: SIMD4<Float>(Float(u0), Float(v0), Float(u1), Float(v1)),
            anim: SIMD4<Float>(Float(sweepEnabled), Float(baseAlpha), Float(hiAlpha), Float(dofLevel)),
            sweep: SIMD4<Float>(Float(sweepDistLeft), Float(sweepDistRight), Float(feather), Float(flags)),
            perspective: SIMD4<Float>(Float(projectionX), Float(projectionY), Float(depthPx), 0)
        )
        return count + 1
    }

    /// 将逻辑 pt 模糊半径精准分段映射到 3 级原生 MPS 高斯纹理（0pt→0, 2pt→1, 3pt→2, 4pt→3），消除半锐半糊重影
    static func dofLevelFromBlurPt(_ blurPt: Double) -> Double {
        guard blurPt.isFinite && blurPt > 0.0 else { return 0.0 }
        if blurPt <= 2.0 {
            return blurPt * 0.5
        }
        if blurPt <= 3.0 {
            return 1.0 + (blurPt - 2.0)
        }
        return min(3.0, 2.0 + (blurPt - 3.0))
    }

    /// 计算单行生效焦点权重与模糊半径（pt）（1:1 对齐原版 Apple Music）：
    /// - 已换行到焦点上方（i < activeLineIndex）或退居间奏点上方的已唱行：立即失焦并跟随 st.blur（3.0pt），绝不延迟变糊；
    /// - 尚未换行的行（i >= activeLineIndex）：未开唱保持原版即将到来景深模糊（2/3/4pt）；
    ///   一旦开唱，在真正换行前（即使已唱完等待上方超长拖音句收尾）始终保持 vocalFocus = 1.0（清晰 0pt + 纯白扫光高亮 + 1.0× 尺寸）。
    static func computeLineFocusAndBlur(
        lineIndex: Int,
        activeLineIndex: Int,
        interludePreviousLineIndex: Int?,
        stBlur: Double,
        vocalStartSec: Double,
        vocalEndSec: Double,
        nowSec: Double,
        pressFade: Double
    ) -> (vocalFocus: Double, effectiveBlur: Double) {
        let _ = vocalEndSec
        let isScrolledAboveFocus = (lineIndex < activeLineIndex)
            || (interludePreviousLineIndex.map { lineIndex <= $0 } ?? false)
        if isScrolledAboveFocus {
            return (0.0, stBlur * (1.0 - pressFade))
        }
        let startedT = min(1.0, max(0.0, 1.0 + (nowSec - vocalStartSec) / vocalFocusLeadSec))
        let vocalFocus = startedT * startedT * (3.0 - 2.0 * startedT)
        let effectiveBlur = stBlur * (1.0 - vocalFocus) * (1.0 - pressFade)
        return (vocalFocus, effectiveBlur)
    }

    private func emitGlyphQuad(
        ptr: UnsafeMutablePointer<MetalGlyphInstance>,
        count: Int,
        g: MetalGlyphMetric,
        penX: Double,
        baselineY: Double,
        scalePivotX: Double,
        scalePivotY: Double,
        glyphScale: Double,
        liftY: Double,
        linePivotX: Double,
        linePivotY: Double,
        lineScale: Double,
        pressPivotX: Double = 0,
        pressPivotY: Double = 0,
        pressScale: Double = 1.0,
        sweepFrontX: Double?,
        baseAlpha: Double,
        hiAlpha: Double,
        dofLevel: Double,
        feather: Double,
        flags: Double,
        sweepOffsetX: Double = 0,
        contourPx: Double = 0,
        glowStrength: Double = 0,
        depthPx: Double = 0,
        shiftX: Double = 0
    ) -> Int {
        let expandCss: Double = dofLevel <= 0.002 ? 1.5 : (dofLevel <= 1.0 ? 8.0 : (dofLevel <= 2.0 ? 12.0 : min(16.0, g.padCss)))
        let rawX = penX - g.bearingLeft - expandCss
        let rawY = baselineY - g.ascent - expandCss
        let rawW = g.inkWidth + expandCss * 2.0
        let rawH = g.inkHeight + expandCss * 2.0

        var x0 = scalePivotX + (rawX - scalePivotX) * glyphScale + shiftX
        var y0 = scalePivotY + (rawY - scalePivotY) * glyphScale + liftY
        var w = rawW * glyphScale
        var h = rawH * glyphScale
        var projectionX = scalePivotX + shiftX
        var projectionY = scalePivotY + liftY

        if abs(lineScale - 1.0) > 0.0005 {
            x0 = linePivotX + (x0 - linePivotX) * lineScale
            y0 = linePivotY + (y0 - linePivotY) * lineScale
            w *= lineScale
            h *= lineScale
            projectionX = linePivotX + (projectionX - linePivotX) * lineScale
            projectionY = linePivotY + (projectionY - linePivotY) * lineScale
        }

        if abs(pressScale - 1.0) > 0.0005 {
            x0 = pressPivotX + (x0 - pressPivotX) * pressScale
            y0 = pressPivotY + (y0 - pressPivotY) * pressScale
            w *= pressScale
            h *= pressScale
            projectionX = pressPivotX + (projectionX - pressPivotX) * pressScale
            projectionY = pressPivotY + (projectionY - pressPivotY) * pressScale
        }

        let u0 = max(g.cellU0, g.inkU0 - expandCss * g.uvPerCssX)
        let v0 = max(g.cellV0, g.inkV0 - expandCss * g.uvPerCssY)
        let u1 = min(g.cellU1, g.inkU1 + expandCss * g.uvPerCssX)
        let v1 = min(g.cellV1, g.inkV1 + expandCss * g.uvPerCssY)

        let sweepDistLeft = sweepFrontX.map { rawX + sweepOffsetX - $0 } ?? 0.0

        return pushInstance(
            ptr: ptr, count: count,
            x: x0, y: y0, w: w, h: h,
            u0: u0, v0: v0, u1: u1, v1: v1,
            sweepEnabled: sweepFrontX == nil ? 0.0 : (1.0 + glowStrength),
            baseAlpha: baseAlpha, hiAlpha: hiAlpha, dofLevel: dofLevel,
            sweepDistLeft: sweepDistLeft, sweepDistRight: sweepDistLeft + rawW,
            feather: feather,
            flags: flags + min(0.45, contourPx * lineScale * 0.5),
            projectionX: projectionX, projectionY: projectionY, depthPx: depthPx
        )
    }

    private func appendInterludeDots(
        ptr: UnsafeMutablePointer<MetalGlyphInstance>,
        count: Int,
        nowSec: Double,
        interlude: Interlude,
        states: [MetalLineSpringState],
        layerAlpha: Double = 1.0,
        layerOffsetY: Double = 0.0
    ) -> Int {
        guard let dot = atlas.dotMetric,
              interlude.nextLineIndex >= 0,
              interlude.nextLineIndex < states.count else { return count }
        let nextLine = states[interlude.nextLineIndex]
        let widescreen = stageLayout.widescreen
        let anchorY: Double
        if interlude.previousLineIndex >= 0 && interlude.previousLineIndex < states.count {
            anchorY = (states[interlude.previousLineIndex].y + laidOut[interlude.previousLineIndex].height + nextLine.y) * 0.5 + layerOffsetY
        } else {
            anchorY = nextLine.y - (widescreen ? 58.0 : 48.0) + layerOffsetY
        }

        let startX = contentLeftPx + paddingX
        let samples = Self.sampleInterludeDots(
            nowSec: nowSec,
            interlude: interlude,
            startX: startX,
            anchorY: anchorY,
            widescreen: widescreen,
            layerAlpha: layerAlpha
        )
        var c = count
        for sample in samples {
            c = pushInstance(
                ptr: ptr, count: c,
                x: sample.centerX - sample.size * 0.5, y: sample.centerY - sample.size * 0.5,
                w: sample.size, h: sample.size,
                u0: dot.inkU0, v0: dot.inkV0, u1: dot.inkU1, v1: dot.inkV1,
                sweepEnabled: 0, baseAlpha: sample.alpha, hiAlpha: sample.alpha, dofLevel: 0,
                sweepDistLeft: 0, sweepDistRight: 0, feather: 0, flags: 0
            )
        }
        return c
    }

    private func appendBrowseScrollbar(
        ptr: UnsafeMutablePointer<MetalGlyphInstance>,
        count: Int,
        scrollEngine: MetalCascadeSpringScrollEngine,
        edgeTopSolid: Double,
        edgeBotSolid: Double,
        indicatorAlpha: Double
    ) -> Int {
        guard indicatorAlpha > 0.005,
              let pill = atlas.pillMetric,
              contentWidthPx > 8 else { return count }

        let metrics = scrollEngine.scrollableMetrics
        let range = metrics.maxScroll - metrics.minScroll
        guard range >= 8.0 else { return count }

        let trackTop = max(144.0, edgeTopSolid * cssHeight)
        let trackBottom = max(trackTop + 90.0, min(cssHeight - 36.0, edgeBotSolid * cssHeight + 22.0))
        let trackHeight = trackBottom - trackTop

        let ratio = clamp01((metrics.offset - metrics.minScroll) / range)
        let visibleRatio = min(1.0, trackHeight / max(trackHeight, metrics.contentSpan))
        let thumbHeight = max(36.0, min(116.0, visibleRatio * trackHeight))
        let thumbY = trackTop + ratio * (trackHeight - thumbHeight)
        let alpha = 0.58 * clamp01(indicatorAlpha)

        return pushInstance(
            ptr: ptr, count: count,
            x: contentLeftPx + contentWidthPx - 7.5, y: thumbY,
            w: 3.0, h: thumbHeight,
            u0: pill.inkU0, v0: pill.inkV0, u1: pill.inkU1, v1: pill.inkV1,
            sweepEnabled: 0, baseAlpha: alpha, hiAlpha: alpha, dofLevel: 0,
            sweepDistLeft: 0, sweepDistRight: 1, feather: 0.3, flags: 2.0
        )
    }

    // MARK: - 120Hz 单帧 Metal 渲染管线

    /// F25: 记录因槽位繁忙或无可用 drawable 而跳过的帧计数，便于真机性能诊断
    private(set) var skippedInflightFrames: Int = 0
    private(set) var skippedDrawableFrames: Int = 0

    func renderFrame(
        in view: MTKView,
        nowSec: Double,
        rawAudioSec: Double? = nil,
        elapsedPerfSec: Double,
        dtSec: Double,
        activeLineIndex: Int,
        scrollEngine: MetalCascadeSpringScrollEngine,
        config: EngineConfigModel,
        scrollIndicatorAlpha: Double = 0,
        showLyricsLayer: Bool = true,
        isPlayingBackdrop: Bool = true,
        isReduceMotion: Bool = false
    ) {
        let frameMetric = StagePerformance.begin("Frame CPU")
        defer { StagePerformance.end("Frame CPU", frameMetric) }

        // F25: 先做有界槽位等待并完成实例构建与离屏 Pass，最后提交主屏 Pass 前再获取 currentDrawable，
        // 避免 GPU 繁忙时主线程过早长时间占用 CAMetalDrawable
        let waitMetric = StagePerformance.begin("Inflight Wait")
        let waitResult = inflightSemaphore.wait(timeout: .now() + .milliseconds(50))
        StagePerformance.end("Inflight Wait", waitMetric)
        guard waitResult == .success else {
            skippedInflightFrames &+= 1
            return
        }
        let ringIdx = bufferRingIndex
        bufferRingIndex = (bufferRingIndex + 1) % 3

        guard let cmd = commandQueue.makeCommandBuffer() else {
            inflightSemaphore.signal()
            return
        }

        let samplePerformance = StagePerformance.enabled && elapsedPerfSec - lastMemorySampleSec >= 1
        if StagePerformance.enabled {
            cmd.label = "Glow Music Lyric Frame"
            if let previous = prevPerformanceFrameSec {
                StagePerformance.recordFrameInterval((elapsedPerfSec - previous) * 1000)
            }
            prevPerformanceFrameSec = elapsedPerfSec
        }
        if samplePerformance {
            lastMemorySampleSec = elapsedPerfSec
            StagePerformance.recordMemory(device: device)
        }

        // 0. 推进封面⇄歌词非对称交错转场、背景模式过渡（0.8s）、切歌封面 crossfade（0.8s）与背景呼吸时间
        let safeDt = min(0.05, max(0.001, dtSec))
        if !lyricsTransitionInitialized {
            lyricsTransitionInitialized = true
            targetLyricsLayerVisible = showLyricsLayer
            lyricsLayerAlpha = showLyricsLayer ? 1.0 : 0.0
            lyricsLayerOffsetY = 0.0
            lyricsTransitionElapsed = 1.0
            backdropLyricsMode = showLyricsLayer ? 1.0 : 0.0
            backdropLyricsModeElapsed = Self.backdropModeDurationSec
        } else {
            if targetLyricsLayerVisible != showLyricsLayer {
                targetLyricsLayerVisible = showLyricsLayer
                lyricsTransitionStartAlpha = Double(lyricsLayerAlpha)
                if showLyricsLayer && lyricsLayerAlpha <= 0.004 {
                    lyricsTransitionStartOffsetY = Self.lyricsEnterInitialOffsetY
                } else {
                    lyricsTransitionStartOffsetY = lyricsLayerOffsetY
                }
                lyricsTransitionElapsed = 0.0
                backdropLyricsModeStart = Double(backdropLyricsMode)
                backdropLyricsModeElapsed = 0.0
            }
            lyricsTransitionElapsed += safeDt
            let sampled = Self.sampleLyricsLayerTransition(
                entering: targetLyricsLayerVisible,
                elapsed: lyricsTransitionElapsed,
                startAlpha: lyricsTransitionStartAlpha,
                startOffsetY: lyricsTransitionStartOffsetY
            )
            lyricsLayerAlpha = Float(sampled.alpha)
            lyricsLayerOffsetY = sampled.offsetY
            if targetLyricsLayerVisible && lyricsTransitionElapsed >= max(Self.lyricsEnterDelaySec + Self.lyricsEnterFadeDurationSec, Self.lyricsEnterOffsetDurationSec) {
                lyricsLayerAlpha = 1.0
                lyricsLayerOffsetY = 0.0
            } else if !targetLyricsLayerVisible && lyricsTransitionElapsed >= Self.lyricsExitFadeDurationSec {
                lyricsLayerAlpha = 0.0
                lyricsLayerOffsetY = 0.0
            }

            backdropLyricsModeElapsed = min(Self.backdropModeDurationSec, backdropLyricsModeElapsed + safeDt)
            let modeU = backdropLyricsModeElapsed / Self.backdropModeDurationSec
            let modeEase = Self.evalCubicBezier(x1: 0.42, y1: 0.0, x2: 0.58, y2: 1.0, t: modeU)
            let modeTarget: Double = targetLyricsLayerVisible ? 1.0 : 0.0
            backdropLyricsMode = Float(backdropLyricsModeStart + (modeTarget - backdropLyricsModeStart) * modeEase)
        }

        if artworkTransitionMix < 1.0 {
            // 0.80s 切歌 crossfade，配合 cubic-bezier(0.0, 0.0, 0.3, 1.0) 强缓出曲线
            artworkTransitionMix = min(1.0, artworkTransitionMix + Float(safeDt / Self.backdropCrossfadeDurationSec))
            fluidDirty = true
        }
        // 减弱动态效果自动降速 10×（dt/10），否则播放 1.0× 丝绸流淌、暂停 0.22× 轻柔呼吸
        let backdropTimeRate: Double = isReduceMotion ? 0.10 : (isPlayingBackdrop ? 1.0 : 0.22)
        backdropTimeSec += safeDt * backdropTimeRate

        let isLandscapeViewport = cssWidth > cssHeight * 1.05
        let envTargets = Self.backdropEnvironmentTargets(
            isLandscape: isLandscapeViewport,
            lyricsMode: Double(backdropLyricsMode)
        )
        if !hasInitializedBackdropBlur {
            currentBackdropBlurRadius = envTargets.blurRadius
            hasInitializedBackdropBlur = true
        } else {
            // 每 1/60s 帧平滑步进 ±1.0 逼近目标 blurRadius，横竖屏与封面/歌词切换零跳变
            let maxBlurStep = 60.0 * safeDt
            let blurDiff = envTargets.blurRadius - currentBackdropBlurRadius
            if abs(blurDiff) <= maxBlurStep {
                currentBackdropBlurRadius = envTargets.blurRadius
            } else {
                currentBackdropBlurRadius += (blurDiff > 0 ? maxBlurStep : -maxBlurStep)
            }
        }

        let drawLyrics = lyricsLayerAlpha > 0.002
        // 仅在需要绘制歌词层时才在前台活动帧烘焙字形景深模糊，封面模式零字形 GPU 开销
        let bakedAtlasBlur = drawLyrics ? atlas.encodeBlurBakeIfNeeded(cmd: cmd) : false
        // F25: 强持有局部 semaphore 引用，确保即使渲染器在 GPU 回调前被释放也能归还计数，杜绝 DispatchSemaphore 析构崩溃
        let sem = inflightSemaphore
        cmd.addCompletedHandler { [weak self, sem] completedBuffer in
            if samplePerformance { StagePerformance.recordGPUFrame(completedBuffer) }
            if bakedAtlasBlur && completedBuffer.status != .completed {
                DispatchQueue.main.async {
                    self?.atlas.markBlurBakeFailed()
                }
            }
            sem.signal()
        }

        // 1. 调色板平滑交叉渐变（供无封面回退背景与长音染色高光使用）
        let palAlpha = Float(1.0 - exp(-3.4 * safeDt))
        for i in 0..<6 {
            currentColors[i] += (targetColors[i] - currentColors[i]) * palAlpha
        }
        currentHighlight += (targetHighlight - currentHighlight) * palAlpha

        // 2. 构建当前帧实例数据（封面模式完全跳过，零 CPU/GPU 冗余开销）
        let mainBuf = mainInstanceBuffers[ringIdx]
        let emissiveBuf = emissiveInstanceBuffers[ringIdx]
        let edgeTopStart = min(1.0 - Self.minEdgeFadeSpan, clamp01(stageLayout.edgeTopStart ?? min(0.13, 92.0 / cssHeight)))
        let edgeTopSolid = max(edgeTopStart + Self.minEdgeFadeSpan, clamp01(stageLayout.edgeTopSolid ?? min(0.22, 158.0 / cssHeight)))
        let edgeBotEnd = max(Self.minEdgeFadeSpan, clamp01(stageLayout.edgeBotEnd ?? max(0.93, 1.0 - 50.0 / cssHeight)))
        let edgeBotSolid = min(edgeBotEnd - Self.minEdgeFadeSpan, clamp01(stageLayout.edgeBotSolid ?? max(0.79, 1.0 - 146.0 / cssHeight)))

        var mainCount = 0
        var emissiveCount = 0
        let bloomEnabled = drawLyrics && config.bloomIntensity > 0.005
        let wordSpringTuning = MetalWordSpring.Tuning(config: config)
        let layerAlphaScale = Double(lyricsLayerAlpha)

        if drawLyrics {
            let mainPtr = mainBuf.contents().bindMemory(to: MetalGlyphInstance.self, capacity: Self.maxInstances)
            let emissivePtr = emissiveBuf.contents().bindMemory(to: MetalGlyphInstance.self, capacity: Self.maxInstances)

            let states = scrollEngine.states
            let isBrowsing = scrollEngine.isBrowsing

            let lineCount = contentWidthPx > 0 ? min(laidOut.count, states.count) : 0
            let padX = paddingX
            let leadX = contentLeftPx + padX
            let backingX = contentLeftPx + contentWidthPx - padX
            let transOpacity = stageLayout.widescreen ? 0.50 : 0.52

            let playbackLayout = getPlaybackLayout(nowSec: nowSec)
            let lyricShiftY = lyricsLayerOffsetY
            if let interlude = playbackLayout.interlude {
                mainCount = appendInterludeDots(
                    ptr: mainPtr, count: mainCount, nowSec: nowSec,
                    interlude: interlude, states: states, layerAlpha: layerAlphaScale, layerOffsetY: lyricShiftY
                )
            }

            for i in 0..<lineCount {
                let item = laidOut[i]
                let st = states[i]
                let lineTopY = st.y + lyricShiftY
                let isOffscreen = (lineTopY + item.height < -90 || lineTopY > cssHeight + 100)

                // 已唱字抬起后保持抬起位（-settledLiftPx），整行唱完失焦/进间奏时不再回落；仅在进度回退至起唱前或点击跳转时回落至 0pt
                stepOrdinaryLiftUnits(for: item, nowSec: nowSec, dtSec: dtSec, isOffscreen: isOffscreen)

                if isOffscreen { continue }

                let linePivotX = item.isRightAligned ? backingX : leadX
                let lineCenterY = lineTopY + item.height * 0.5
                let pressScale = st.pressScale
                let pressFade = st.pressFade
                let bgMarginX = min(16.0, max(6.0, padX - 12.0))
                let bgRawLeft = max(contentLeftPx + 8.0, leadX - bgMarginX)
                let bgRawRight = min(contentLeftPx + contentWidthPx - 8.0, backingX + bgMarginX)
                let bgRawW = max(16.0, bgRawRight - bgRawLeft)
                let bgRawH = item.height + 24.0
                let pressPivotX = bgRawLeft + bgRawW * 0.5
                let pressPivotY = lineCenterY

                if pressFade > 0.002 {
                    let scaledW = bgRawW * pressScale
                    let scaledH = bgRawH * pressScale
                    let bgX = pressPivotX - scaledW * 0.5
                    let bgY = pressPivotY - scaledH * 0.5
                    let bgAlpha = 0.08 * pressFade * layerAlphaScale
                    mainCount = pushInstance(
                        ptr: mainPtr, count: mainCount,
                        x: bgX, y: bgY, w: scaledW, h: scaledH,
                        u0: -scaledW * 0.5, v0: -scaledH * 0.5, u1: scaledW * 0.5, v1: scaledH * 0.5,
                        sweepEnabled: 0, baseAlpha: bgAlpha, hiAlpha: bgAlpha, dofLevel: 0,
                        sweepDistLeft: 0, sweepDistRight: 0, feather: 16.0 * pressScale, flags: 3.0
                    )
                }

                // 只有已换行到焦点上方（或间奏点上方）的歌词才进入已唱模糊；
                // 只要尚未换行（i >= activeLineIndex），已开唱的歌词即使唱完也保持清晰不模糊，彻底杜绝夹心模糊
                let (vocalFocus, effectiveBlur) = Self.computeLineFocusAndBlur(
                    lineIndex: i,
                    activeLineIndex: activeLineIndex,
                    interludePreviousLineIndex: playbackLayout.interlude?.previousLineIndex,
                    stBlur: st.blur,
                    vocalStartSec: item.vocalStartSec,
                    vocalEndSec: item.vocalEndSec,
                    nowSec: nowSec,
                    pressFade: pressFade
                )
                let dofLevel = Self.dofLevelFromBlurPt(effectiveBlur)

                let releaseWindow = max(1.8, config.releaseTailSec * 2.4)
                let isLineNearPlayback = (i == activeLineIndex)
                    || (nowSec >= item.vocalStartSec - 0.3 && nowSec <= item.vocalEndSec + releaseWindow)
                let pressAlphaMult = 1.0 - 0.15 * pressFade
                let lineAlpha = (st.opacity + (1.0 - st.opacity) * vocalFocus) * pressAlphaMult
                let lineScale = st.scale + (1.0 - st.scale) * vocalFocus
                let showGlow = bloomEnabled && (isLineNearPlayback || isBrowsing || st.blur < Self.dofPxPerLevel * 0.25)

                let baseAlpha = min(0.52 * lineAlpha, 0.175 + 0.175 * lineAlpha) * layerAlphaScale
                let releaseFade = smoothstep01((nowSec - item.vocalEndSec) / releaseWindow)
                let focusHold = clamp01((lineAlpha - 0.76) / 0.24)
                let sweepWeight = 1.0 - releaseFade * (1.0 - focusHold)
                let showSweep = nowSec >= item.sweep.startTime && sweepWeight > 0
                if showSweep { item.sweep.update(nowSec: nowSec) }
                let hiAlpha = (baseAlpha + (1.0 * lineAlpha * layerAlphaScale - baseAlpha) * sweepWeight)

                for s in item.syllables {
                    let baseBaselineY = lineTopY + s.rowY
                    for ch in s.chars {
                        guard let g = atlas.metric(at: ch.glyphIndex) else { continue }
                        let charPenX = s.x + ch.offsetX
                        let runIdx = item.sweep.glyphRuns[s.sweepGlyphOffset + ch.indexInSyllable]
                        let sweepRun = item.sweep.runs[runIdx]
                        let runFrontX = sweepRun.frontX
                        let sweepFrontX: Double? = (showSweep && nowSec >= sweepRun.startTime) ? runFrontX : nil

                        var glyphScale = 1.0
                        var shiftX = 0.0
                        var liftY = 0.0
                        var glow = 0.0
                        if let effect = ch.longNote {
                            let age = nowSec - effect.startTime
                            if age > 0 {
                                let pose = MetalWordSpring.sampleGlyph(
                                    timing: effect.timing,
                                    age: age,
                                    index: effect.index,
                                    tuning: wordSpringTuning,
                                    emphasisFactor: effect.emphasisFactor
                                )
                                glyphScale += wordSpringTuning.scaleGain * pose.expansion
                                shiftX = effect.stretchOffset * wordSpringTuning.shiftGain * pose.expansion
                                // 长音膨胀结束后自然收敛到 -settledLiftPx，与同句普通已唱字严格齐平且不再回落
                                liftY = pose.liftY
                            }
                            if showGlow {
                                glow = MetalWordSpring.sampleGlow(
                                    timing: effect.timing,
                                    age: age,
                                    tuning: wordSpringTuning,
                                    emphasisFactor: effect.emphasisFactor
                                )
                            }
                        } else {
                            let uIdx = ch.ordinaryLiftUnitIndex
                            if uIdx >= 0 && uIdx < item.ordinaryLiftUnits.count {
                                let liftProgress = item.ordinaryLiftUnits[uIdx].spring.value
                                if liftProgress > 1e-4 {
                                    liftY = -MetalWordSpring.settledLiftPx * liftProgress
                                }
                            }
                        }

                        let bounds = g.textBounds
                        let anchorX = charPenX + (bounds.map { ($0.left + $0.right) * 0.5 } ?? (ch.advance * 0.5))
                        let anchorY = baseBaselineY + (bounds?.bottom ?? 0.0)
                        mainCount = emitGlyphQuad(
                            ptr: mainPtr, count: mainCount, g: g,
                            penX: charPenX, baselineY: baseBaselineY,
                            scalePivotX: anchorX, scalePivotY: anchorY,
                            glyphScale: glyphScale, liftY: liftY,
                            linePivotX: linePivotX, linePivotY: lineCenterY, lineScale: lineScale,
                            pressPivotX: pressPivotX, pressPivotY: pressPivotY, pressScale: pressScale,
                            sweepFrontX: sweepFrontX, baseAlpha: baseAlpha, hiAlpha: hiAlpha, dofLevel: dofLevel,
                            feather: item.sweep.feather, flags: 0.0,
                            sweepOffsetX: s.sweepOffsetX, shiftX: shiftX
                        )

                        if glow > 0.002 {
                            emissiveCount = emitGlyphQuad(
                                ptr: emissivePtr, count: emissiveCount, g: g,
                                penX: charPenX, baselineY: baseBaselineY,
                                scalePivotX: anchorX, scalePivotY: anchorY,
                                glyphScale: glyphScale, liftY: liftY,
                                linePivotX: linePivotX, linePivotY: lineCenterY, lineScale: lineScale,
                                pressPivotX: pressPivotX, pressPivotY: pressPivotY, pressScale: pressScale,
                                sweepFrontX: sweepFrontX, baseAlpha: baseAlpha * glow, hiAlpha: hiAlpha * glow, dofLevel: 0.0,
                                feather: item.sweep.feather, flags: 1.0,
                                sweepOffsetX: s.sweepOffsetX, shiftX: shiftX
                            )
                        }
                    }
                }

                if !item.transChars.isEmpty {
                    let transAlpha = transOpacity * lineAlpha * layerAlphaScale
                    for tc in item.transChars {
                        guard let g = atlas.metric(at: tc.glyphIndex) else { continue }
                        let ty = lineTopY + tc.y
                        mainCount = emitGlyphQuad(
                            ptr: mainPtr, count: mainCount, g: g,
                            penX: tc.x, baselineY: ty,
                            scalePivotX: tc.x + g.inkWidth * 0.5, scalePivotY: ty - 5.0,
                            glyphScale: 1.0, liftY: 0,
                            linePivotX: linePivotX, linePivotY: lineCenterY, lineScale: lineScale,
                            pressPivotX: pressPivotX, pressPivotY: pressPivotY, pressScale: pressScale,
                            sweepFrontX: nil, baseAlpha: transAlpha, hiAlpha: transAlpha, dofLevel: dofLevel,
                            feather: 0, flags: 0.0
                        )
                    }
                }
            }

            if scrollIndicatorAlpha > 0.005 && lineCount > 0 {
                mainCount = appendBrowseScrollbar(
                    ptr: mainPtr,
                    count: mainCount,
                    scrollEngine: scrollEngine,
                    edgeTopSolid: edgeTopSolid,
                    edgeBotSolid: edgeBotSolid,
                    indicatorAlpha: scrollIndicatorAlpha * layerAlphaScale
                )
            }
        }

        let edgeMaskVec = SIMD4<Float>(Float(edgeTopStart), Float(edgeTopSolid), Float(edgeBotSolid), Float(edgeBotEnd))
        // 背景律动严格对齐纯音频时钟 rawAudioSec（不受 +0.10s 歌词提前量与用户手动歌词偏移影响）
        let beatBands = AudioBeatAnalyzer.shared.sampleFrame(
            dtSec: safeDt,
            timeSec: backdropTimeSec,
            playbackTimeSec: rawAudioSec ?? nowSec,
            sectionEnergy: 1.0,
            isPlaying: isPlayingBackdrop
        )
        let backdropUniforms = makeFluidUniforms(
            config: config,
            beatBands: beatBands,
            envSatScale: envTargets.satScale,
            isLandscape: isLandscapeViewport
        )

        // =====================================================================
        // PASS 0: 真实封面 3 层父子嵌套公转旋转（三频段任一活跃时升至 60Hz，静默/待机回落 30Hz）+ 4 级 Dual-Kawase 重度模糊缓存
        // =====================================================================
        let beatMoved = beatBands.isLive
            && (abs(beatBands.bass - lastFluidBass) > 0.005
                || abs(beatBands.mid - lastFluidMid) > 0.008
                || abs(beatBands.hi - lastFluidHi) > 0.008
                || beatBands.bass > 0.015
                || beatBands.mid > 0.06)
        isBeatBackdropActive = beatMoved
        if fluidTarget == nil || fluidBlurPyr.count < 4 { resizeFluidTarget() }
        if let fTarget = fluidTarget {
            let fluidInterval = beatMoved ? Self.beatActiveFluidInterval : Self.mobileFluidInterval
            let needsFluidUpdate = fluidDirty
                || elapsedPerfSec < lastFluidTime
                || (elapsedPerfSec - lastFluidTime >= fluidInterval - 0.0001)
                || abs(artworkTransitionMix - lastFluidMix) > 0.0005
                || abs(backdropLyricsMode - lastFluidLyricsMode) > 0.001
                || abs(currentBackdropBlurRadius - lastFluidBlurRadius) > 0.25
                || isLandscapeViewport != lastFluidLandscape
                || config.scrimStrength != lastFluidScrim
                || config.bgSaturation != lastFluidSaturation
                || config.bgDepthContrast != lastFluidContrast
            if needsFluidUpdate {
                let blurOffsetScale = Float(0.72 + max(0.0, min(1.0, (currentBackdropBlurRadius - 85.0) / 115.0)) * 0.46)
                encodeFluidPass(cmd: cmd, target: fTarget, uniforms: backdropUniforms, blurOffsetScale: blurOffsetScale)
                fluidDirty = false
                lastFluidTime = elapsedPerfSec
                lastFluidMix = artworkTransitionMix
                lastFluidLyricsMode = backdropLyricsMode
                lastFluidBlurRadius = currentBackdropBlurRadius
                lastFluidLandscape = isLandscapeViewport
                lastFluidScrim = config.scrimStrength
                lastFluidSaturation = config.bgSaturation
                lastFluidContrast = config.bgDepthContrast
                lastFluidBass = beatBands.bass
                lastFluidMid = beatBands.mid
                lastFluidHi = beatBands.hi
            }
        }

        // =====================================================================
        // PASS 1: Apple 轮廓外光 2-Pass 可分离高斯模糊（封面模式/无长音发光时完全跳过零开销；退后台释放后按需懒重建）
        // =====================================================================
        if emissiveCount > 0 && bloomEnabled && (emissiveTarget == nil || glowBlurTempTarget == nil || glowBlurTarget == nil) {
            rebuildBloomTargets(
                emW: max(4, Int(round(cssWidth * Self.bloomEmissiveScale))),
                emH: max(4, Int(round(cssHeight * Self.bloomEmissiveScale)))
            )
        }
        let bloomSkipped = (emissiveCount == 0) || !bloomEnabled
            || emissiveTarget == nil || glowBlurTempTarget == nil || glowBlurTarget == nil
        if !bloomSkipped,
           let emTarget = emissiveTarget,
           let blurTemp = glowBlurTempTarget,
           let blurFinal = glowBlurTarget {
            encodeEmissiveAndGlowBlurPasses(
                cmd: cmd,
                emissiveTarget: emTarget,
                blurTempTarget: blurTemp,
                blurFinalTarget: blurFinal,
                emissiveBuffer: emissiveBuf,
                emissiveCount: emissiveCount,
                edgeMask: edgeMaskVec,
                glowRadiusPt: wordSpringTuning.glowRadiusPt
            )
        }

        // =====================================================================
        // PASS 2: 延后到此处再获取 currentDrawable，最小化主屏目标占用窗口 (F25)
        // =====================================================================
        let drawableMetric = StagePerformance.begin("Drawable Acquire")
        let currentDrawable = view.currentDrawable
        let currentPass = currentDrawable == nil ? nil : view.currentRenderPassDescriptor
        StagePerformance.end("Drawable Acquire", drawableMetric)
        guard let drawable = currentDrawable, let screenPassDesc = currentPass else {
            skippedDrawableFrames &+= 1
            // 无论是否已编码离屏模糊/流体 Pass，统一 commit 让 completedHandler 安全归还 inflightSemaphore 且不丢烘焙结果
            cmd.commit()
            return
        }

        screenPassDesc.colorAttachments[0].loadAction = .dontCare
        screenPassDesc.colorAttachments[0].storeAction = .store
        if let enc = cmd.makeRenderCommandEncoder(descriptor: screenPassDesc) {
            // 2a. 原版风格 Pinch 流动扭曲 + 色彩分级 + 梯度抖动合成
            if let fTarget = fluidTarget {
                enc.setRenderPipelineState(fluidCompositePipeline)
                var compFluidU = backdropUniforms
                enc.setFragmentBytes(&compFluidU, length: MemoryLayout<MetalFluidUniforms>.stride, index: 0)
                enc.setFragmentTexture(fTarget, index: 0)
                enc.setFragmentSamplerState(linearSampler, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }

            // 2b. Apple 5pt 轮廓高光合成（Additive 光学叠亮，随歌词层平滑淡入淡出）
            if !bloomSkipped, let glowTex = glowBlurTarget {
                enc.setRenderPipelineState(bloomCompositePipeline)
                enc.setFragmentTexture(glowTex, index: 0)
                enc.setFragmentSamplerState(linearSampler, index: 0)
                var compU = MetalBloomCompositeUniforms(
                    edgeMask: edgeMaskVec,
                    highlightColor: SIMD4<Float>(currentHighlight, 1.0),
                    intensity: Float(wordSpringTuning.glowOpacityMax) * lyricsLayerAlpha,
                    tintMix: Float(config.bloomTintMix)
                )
                enc.setFragmentBytes(&compU, length: MemoryLayout<MetalBloomCompositeUniforms>.stride, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }

            // 2c. 单次 Instanced Draw Call 绘出全部歌词、翻译、景深与间奏点
            if mainCount > 0, let tex0 = atlas.textures[0] {
                enc.setRenderPipelineState(glyphMainPipeline)
                var glyphU = MetalGlyphUniforms(
                    viewport: SIMD2<Float>(Float(cssWidth), Float(cssHeight)),
                    perspectiveDistance: Float(Self.glyphPerspectiveDistance),
                    edgeMask: edgeMaskVec
                )
                enc.setVertexBuffer(mainBuf, offset: 0, index: 0)
                enc.setVertexBytes(&glyphU, length: MemoryLayout<MetalGlyphUniforms>.stride, index: 1)
                enc.setFragmentBytes(&glyphU, length: MemoryLayout<MetalGlyphUniforms>.stride, index: 0)
                enc.setFragmentTexture(tex0, index: 0)
                enc.setFragmentTexture(atlas.textures[1] ?? tex0, index: 1)
                enc.setFragmentTexture(atlas.textures[2] ?? tex0, index: 2)
                enc.setFragmentTexture(atlas.textures[3] ?? tex0, index: 3)
                enc.setFragmentSamplerState(sharpAtlasSampler, index: 0)
                enc.setFragmentSamplerState(linearSampler, index: 1)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: mainCount)
            }

            enc.endEncoding()
        }

        let submitMetric = StagePerformance.begin("Frame Submit")
        cmd.present(drawable)
        cmd.commit()
        StagePerformance.end("Frame Submit", submitMetric)
    }

    private func makeFluidUniforms(
        config: EngineConfigModel,
        beatBands: AudioBeatAnalyzer.Bands,
        envSatScale: Double,
        isLandscape: Bool
    ) -> MetalFluidUniforms {
        // 切歌 Crossfade 强缓出曲线 cubic-bezier(0.0, 0.0, 0.3, 1.0)
        let t = max(0.0, min(1.0, Double(artworkTransitionMix)))
        let crossfadeMix = Float(Self.evalCubicBezier(x1: 0.0, y1: 0.0, x2: 0.3, y2: 1.0, t: t))
        // 形态扭曲节拍 warpMix = (sin(t / 3.5) + 1) * 0.5（完整周期 ≈ 22.0s）
        let warpMix = Float((sin(backdropTimeSec / Self.backdropWarpTimingSpeed) + 1.0) * 0.5)
        // 模糊前饱和度：按 2×2 环境精确传参（竖屏封面 2.4 / 竖屏歌词 2.0 / 横屏封面 2.9 / 横屏歌词 2.4）× 用户滑块
        let effectiveSaturation = Float(config.bgSaturation * 2.4 * envSatScale)
        return MetalFluidUniforms(
            fb0: SIMD4<Float>(currentColors[0], 1.0),
            fb1: SIMD4<Float>(currentColors[1], 1.0),
            fb2: SIMD4<Float>(currentColors[2], 1.0),
            fb3: SIMD4<Float>(currentColors[3], 1.0),
            resolution: SIMD2<Float>(Float(fbWidth), Float(fbHeight)),
            time: Float(backdropTimeSec),
            transitionMix: crossfadeMix,
            scrimStrength: Float(config.scrimStrength),
            bgSaturation: effectiveSaturation,
            bgContrast: Float(config.bgDepthContrast),
            hasArtwork: hasArtworkTexture ? 1.0 : 0.0,
            lyricsMode: backdropLyricsMode,
            audioBass: beatBands.bass,
            audioMid: beatBands.mid,
            audioHi: beatBands.hi,
            whiteScrimAlpha: Self.backdropWhiteScrimAlpha,
            warpMix: warpMix,
            isLandscape: isLandscape ? 1.0 : 0.0
        )
    }

    private func encodeFluidPass(
        cmd: MTLCommandBuffer,
        target: MTLTexture,
        uniforms: MetalFluidUniforms,
        blurOffsetScale: Float
    ) {
        // 0a. 3 层真实封面（含父子嵌套公转）渲染到 RGBA16Float target (~168x336)
        rotPassDesc.colorAttachments[0].texture = target
        if let enc = cmd.makeRenderCommandEncoder(descriptor: rotPassDesc) {
            enc.setRenderPipelineState(fluidPipeline)
            var u = uniforms
            enc.setFragmentBytes(&u, length: MemoryLayout<MetalFluidUniforms>.stride, index: 0)
            enc.setFragmentTexture(sourceArtworkTex ?? destArtworkTex ?? fallbackArtTex, index: 0)
            enc.setFragmentTexture(destArtworkTex ?? fallbackArtTex, index: 1)
            enc.setFragmentSamplerState(linearSampler, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
        }

        // 0b. 4 级 Dual-Kawase 重度模糊金字塔（随 2×2 环境 blurRadius 平滑步进缩放）
        guard fluidBlurPyr.count == 4 else { return }
        let blurMetric = StagePerformance.begin("Backdrop Blur Encode")
        defer { StagePerformance.end("Backdrop Blur Encode", blurMetric) }
        var src: MTLTexture = target
        for level in 0..<4 {
            let dst = fluidBlurPyr[level]
            encodeBackdropKawase(
                cmd: cmd,
                pipeline: kawaseDownPipeline,
                src: src,
                dst: dst,
                offset: Self.backdropKawaseDownOffsets[level] * blurOffsetScale
            )
            src = dst
        }
        for idx in (0..<4).reversed() {
            let dst: MTLTexture = (idx == 0) ? target : fluidBlurPyr[idx - 1]
            encodeBackdropKawase(
                cmd: cmd,
                pipeline: kawaseUpPipeline,
                src: src,
                dst: dst,
                offset: Self.backdropKawaseUpOffsets[3 - idx] * blurOffsetScale
            )
            src = dst
        }
    }

    private func encodeBackdropKawase(
        cmd: MTLCommandBuffer,
        pipeline: MTLRenderPipelineState,
        src: MTLTexture,
        dst: MTLTexture,
        offset: Float
    ) {
        kawasePassDesc.colorAttachments[0].texture = dst
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: kawasePassDesc) else { return }
        if StagePerformance.enabled { enc.label = "Backdrop Blur" }
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentTexture(src, index: 0)
        enc.setFragmentSamplerState(linearSampler, index: 0)
        var u = MetalBackdropKawaseUniforms(
            halfPixel: SIMD2<Float>(0.5 / Float(max(1, dst.width)), 0.5 / Float(max(1, dst.height))),
            offset: offset
        )
        enc.setFragmentBytes(&u, length: MemoryLayout<MetalBackdropKawaseUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private func encodeEmissiveAndGlowBlurPasses(
        cmd: MTLCommandBuffer,
        emissiveTarget: MTLTexture,
        blurTempTarget: MTLTexture,
        blurFinalTarget: MTLTexture,
        emissiveBuffer: MTLBuffer,
        emissiveCount: Int,
        edgeMask: SIMD4<Float>,
        glowRadiusPt: Double
    ) {
        guard let tex0 = atlas.textures[0] else { return }

        // 1a. Emissive silhouette pass (.max 混合防止相邻字形框交叠处叠加亮条)
        emissivePassDesc.colorAttachments[0].texture = emissiveTarget
        if let enc = cmd.makeRenderCommandEncoder(descriptor: emissivePassDesc) {
            enc.setRenderPipelineState(glyphEmissivePipeline)
            var glyphU = MetalGlyphUniforms(
                viewport: SIMD2<Float>(Float(cssWidth), Float(cssHeight)),
                perspectiveDistance: Float(Self.glyphPerspectiveDistance),
                edgeMask: edgeMask
            )
            enc.setVertexBuffer(emissiveBuffer, offset: 0, index: 0)
            enc.setVertexBytes(&glyphU, length: MemoryLayout<MetalGlyphUniforms>.stride, index: 1)
            enc.setFragmentBytes(&glyphU, length: MemoryLayout<MetalGlyphUniforms>.stride, index: 0)
            enc.setFragmentTexture(tex0, index: 0)
            enc.setFragmentTexture(atlas.textures[1] ?? tex0, index: 1)
            enc.setFragmentTexture(atlas.textures[2] ?? tex0, index: 2)
            enc.setFragmentTexture(atlas.textures[3] ?? tex0, index: 3)
            enc.setFragmentSamplerState(sharpAtlasSampler, index: 0)
            enc.setFragmentSamplerState(linearSampler, index: 1)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: emissiveCount)
            enc.endEncoding()
        }

        let blurMetric = StagePerformance.begin("Glow Blur Encode")
        defer { StagePerformance.end("Glow Blur Encode", blurMetric) }
        // 1b & 1c. 可分离 1D 高斯模糊：sigma = 0.68 * shadowRadius，覆盖 ±2.4σ (14 步)，贴边核心对齐真机 CALayer.shadowRadius
        let sigmaPt = 0.68 * glowRadiusPt
        let stepPt = (2.4 * sigmaPt) / 14.0
        let stepUvX = Float(stepPt / max(1.0, cssWidth))
        let stepUvY = Float(stepPt / max(1.0, cssHeight))

        encodeGlowBlurPass(
            cmd: cmd,
            src: emissiveTarget,
            dst: blurTempTarget,
            stepUv: SIMD2<Float>(stepUvX, 0)
        )
        encodeGlowBlurPass(
            cmd: cmd,
            src: blurTempTarget,
            dst: blurFinalTarget,
            stepUv: SIMD2<Float>(0, stepUvY)
        )
    }

    private func encodeGlowBlurPass(
        cmd: MTLCommandBuffer,
        src: MTLTexture,
        dst: MTLTexture,
        stepUv: SIMD2<Float>
    ) {
        glowBlurPassDesc.colorAttachments[0].texture = dst
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: glowBlurPassDesc) else { return }
        if StagePerformance.enabled { enc.label = "Glow Blur" }
        enc.setRenderPipelineState(glowBlurPipeline)
        enc.setFragmentTexture(src, index: 0)
        enc.setFragmentSamplerState(linearSampler, index: 0)
        var u = MetalGlowBlurUniforms(stepUv: stepUv)
        enc.setFragmentBytes(&u, length: MemoryLayout<MetalGlowBlurUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}
