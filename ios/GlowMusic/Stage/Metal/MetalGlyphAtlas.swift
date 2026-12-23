import CoreGraphics
import CoreText
import Foundation
import Metal
import MetalPerformanceShaders
import UIKit
import simd

// MARK: - CoreText 排版度量 + Metal 高清字形图集与全分辨率 MPS 精确高斯 3 级景深模糊

struct MetalGlyphTextBounds {
    let left: Double
    let right: Double
    let top: Double
    let bottom: Double
}

struct MetalGlyphMetric {
    let key: String
    let bearingLeft: Double
    let ascent: Double
    let inkWidth: Double
    let inkHeight: Double
    let textBounds: MetalGlyphTextBounds?
    let padCss: Double
    let inkU0: Double
    let inkV0: Double
    let inkU1: Double
    let inkV1: Double
    let cellU0: Double
    let cellV0: Double
    let cellU1: Double
    let cellV1: Double
    let uvPerCssX: Double
    let uvPerCssY: Double
}

struct MetalGlyphRequest {
    let char: String
    let fontSize: Double
    let fontWeight: Int
}

struct MetalTextMeasurement {
    let width: Double
    let actualBoundingBoxLeft: Double
    let actualBoundingBoxRight: Double
    let actualBoundingBoxAscent: Double
    let actualBoundingBoxDescent: Double
}

struct MetalKawaseUniforms {
    var halfPixel: SIMD2<Float>
    var offset: Float
    var pad: Float = 0
}

/// CoreText 精确文字度量辅助器（等价 CanvasRenderingContext2D.measureText，且缓存 UIFont/CTFont 零重复开销）
final class MetalTextMeasurer {
    private var fontCache: [String: UIFont] = [:]
    private var widthCache: [String: Double] = [:]
    private var measureCache: [String: MetalTextMeasurement] = [:]

    func font(size: Double, weight: Int) -> UIFont {
        let key = "\(weight):\(Int(round(size * 10)))"
        if let cached = fontCache[key] { return cached }
        let uiWeight: UIFont.Weight = weight >= 700 ? .bold : .semibold
        let f = UIFont.systemFont(ofSize: CGFloat(size), weight: uiWeight)
        fontCache[key] = f
        return f
    }

    /// 纯排版前进宽度测量（仅调用 CTLineGetTypographicBounds，不构建矢量 CGPath，带上限缓存）
    func measureWidth(_ text: String, fontSize: Double, fontWeight: Int) -> Double {
        guard !text.isEmpty else { return 0 }
        let cacheKey = "\(fontWeight):\(Int(round(fontSize * 10))):\(text)"
        if let cached = widthCache[cacheKey] { return cached }
        let f = font(size: fontSize, weight: fontWeight)
        let attr = NSAttributedString(string: text, attributes: [.font: f])
        let line = CTLineCreateWithAttributedString(attr)
        let advance = CTLineGetTypographicBounds(line, nil, nil, nil)
        if widthCache.count >= 8192 { widthCache.removeAll(keepingCapacity: true) }
        widthCache[cacheKey] = advance
        return advance
    }

    /// 单 CTLine O(N) 测量整串每个字素（Character）的前缀起始 X 偏移与总宽，彻底消除切歌主线程 O(N²) 矢量路径重测
    func measureGraphemeOffsets(_ text: String, fontSize: Double, fontWeight: Int) -> (totalWidth: Double, offsets: [Double]) {
        guard !text.isEmpty else { return (0, []) }
        let f = font(size: fontSize, weight: fontWeight)
        let attr = NSAttributedString(string: text, attributes: [.font: f])
        let line = CTLineCreateWithAttributedString(attr)
        let totalWidth = CTLineGetTypographicBounds(line, nil, nil, nil)
        var offsets: [Double] = []
        offsets.reserveCapacity(text.count)
        let utf16 = text.utf16
        var idx = text.startIndex
        while idx < text.endIndex {
            let utf16Off = utf16.distance(from: text.startIndex, to: idx)
            let x = Double(CTLineGetOffsetForStringIndex(line, utf16Off, nil))
            offsets.append(x)
            idx = text.index(after: idx)
        }
        return (totalWidth, offsets)
    }

    func measure(_ text: String, fontSize: Double, fontWeight: Int) -> MetalTextMeasurement {
        let cacheKey = "\(fontWeight):\(Int(round(fontSize * 10))):\(text)"
        if let cached = measureCache[cacheKey] { return cached }
        let f = font(size: fontSize, weight: fontWeight)
        let attr = NSAttributedString(string: text, attributes: [.font: f])
        let line = CTLineCreateWithAttributedString(attr)
        let advance = CTLineGetTypographicBounds(line, nil, nil, nil)
        let bounds = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
        let result: MetalTextMeasurement
        if bounds.isNull || bounds.isEmpty {
            result = MetalTextMeasurement(
                width: advance,
                actualBoundingBoxLeft: 0,
                actualBoundingBoxRight: advance,
                actualBoundingBoxAscent: fontSize * 0.85,
                actualBoundingBoxDescent: fontSize * 0.22
            )
        } else {
            result = MetalTextMeasurement(
                width: advance,
                actualBoundingBoxLeft: Double(-bounds.minX),
                actualBoundingBoxRight: Double(bounds.maxX),
                actualBoundingBoxAscent: Double(bounds.maxY),
                actualBoundingBoxDescent: Double(-bounds.minY)
            )
        }
        if measureCache.count >= 4096 { measureCache.removeAll(keepingCapacity: true) }
        measureCache[cacheKey] = result
        return result
    }
}

final class MetalGlyphAtlas {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let downPipeline: MTLRenderPipelineState
    private let upPipeline: MTLRenderPipelineState
    private let linearSampler: MTLSamplerState
    private let measurer: MetalTextMeasurer

    /// 后台预烘焙快照：所有 CoreText 光栅化、墨迹像素边界扫描与 `.shared` 主纹理上传均在后台线程一次性完成，
    /// 回到主线程仅做 O(1) 原子交换，切歌与切繁简零主线程卡顿 (F24 原子交换 + 异步切歌)
    struct BakedSnapshot: @unchecked Sendable {
        let glyphTable: [MetalGlyphMetric]
        let glyphIndexByKey: [String: Int]
        let dotGlyphIndex: Int
        let pillGlyphIndex: Int
        let atlasWidth: Int
        let atlasHeight: Int
        let atlasScale: Double
        let mobileTypography: Bool
        let sharpTexture: MTLTexture
        let droppedGlyphCount: Int
        let requestedKeys: Set<String>
    }

    /// 连续数组存储已烘焙字形度量，供 120Hz 渲染循环通过整数下标 O(1) 直读（零字符串构造与哈希查表）
    private(set) var glyphTable: [MetalGlyphMetric] = []
    private var glyphIndexByKey: [String: Int] = [:]
    private(set) var dotGlyphIndex: Int = -1
    private(set) var pillGlyphIndex: Int = -1
    /// [sharpTex, blur1, blur2, blur3]
    private(set) var textures: [MTLTexture?] = [nil, nil, nil, nil]
    private var atlasWidth: Int = 0
    private var atlasHeight: Int = 0
    private var atlasScale: Double = 2.5
    private var mobileTypography: Bool = true
    /// 景深 3 级模糊纹理与 Mipmap 延迟到前台渲染帧的同一 CommandBuffer 内烘焙，
    /// 彻底杜绝后台切歌/退后台瞬间触发 MTLCommandBufferError.notPermitted 导致模糊行变成未初始化显存马赛克
    private(set) var needsBlurBake: Bool = false
    /// F24: 极端内存压力下模糊纹理分配失败退避计数，达到上限后优雅降级锐利纹理，避免 120Hz 死循环重试
    private var blurBakeFailureCount: Int = 0
    private static let maxBlurBakeRetries = 3
    /// 缓存不同 sigma 的 MPSImageGaussianBlur 内核，避免切歌重复编译
    private var gaussianKernelCache: [Int: MPSImageGaussianBlur] = [:]

    init(
        device: MTLDevice,
        commandQueue: MTLCommandQueue,
        downPipeline: MTLRenderPipelineState,
        upPipeline: MTLRenderPipelineState,
        linearSampler: MTLSamplerState,
        measurer: MetalTextMeasurer
    ) {
        self.device = device
        self.commandQueue = commandQueue
        self.downPipeline = downPipeline
        self.upPipeline = upPipeline
        self.linearSampler = linearSampler
        self.measurer = measurer
    }

    static func keyOf(char: String, fontSize: Double, fontWeight: Int) -> String {
        "\(fontWeight):\(Int(round(fontSize * 10))):\(char)"
    }

    func indexOf(char: String, fontSize: Double, fontWeight: Int) -> Int {
        glyphIndexByKey[Self.keyOf(char: char, fontSize: fontSize, fontWeight: fontWeight)] ?? -1
    }

    @inline(__always)
    func metric(at index: Int) -> MetalGlyphMetric? {
        guard index >= 0 && index < glyphTable.count else { return nil }
        return glyphTable[index]
    }

    @inline(__always)
    var dotMetric: MetalGlyphMetric? {
        metric(at: dotGlyphIndex)
    }

    @inline(__always)
    var pillMetric: MetalGlyphMetric? {
        metric(at: pillGlyphIndex)
    }

    func get(char: String, fontSize: Double, fontWeight: Int) -> MetalGlyphMetric? {
        metric(at: indexOf(char: char, fontSize: fontSize, fontWeight: fontWeight))
    }

    func getSpecial(_ name: String) -> MetalGlyphMetric? {
        guard let idx = glyphIndexByKey[name] else { return nil }
        return metric(at: idx)
    }

    /// 校验后台预烘焙快照是否与当前排版字形请求及排版风格完全一致（防止后台计算期间视口缩放或溢出后错配）
    func canReuseSnapshot(
        _ snapshot: BakedSnapshot,
        for requests: [MetalGlyphRequest],
        mobileTypography: Bool
    ) -> Bool {
        guard snapshot.mobileTypography == mobileTypography else { return false }
        for r in requests {
            if r.char.isEmpty || MetalUnicode.isWhitespaceOnly(r.char) { continue }
            let k = Self.keyOf(char: r.char, fontSize: r.fontSize, fontWeight: r.fontWeight)
            if snapshot.glyphIndexByKey[k] == nil {
                // F24 溢出降级快照仅允许在请求签名严格命中原烘焙集合时复用，防止字号/译文变更后误复用导致空白歌词
                if snapshot.droppedGlyphCount > 0 && snapshot.requestedKeys.contains(k) { continue }
                return false
            }
        }
        return true
    }

    /// 原子提交已烘焙图集快照（O(1) 指针交换，绝不混用新旧曲目字形）
    func commitSnapshot(_ snapshot: BakedSnapshot) {
        glyphTable = snapshot.glyphTable
        glyphIndexByKey = snapshot.glyphIndexByKey
        dotGlyphIndex = snapshot.dotGlyphIndex
        pillGlyphIndex = snapshot.pillGlyphIndex
        atlasWidth = snapshot.atlasWidth
        atlasHeight = snapshot.atlasHeight
        atlasScale = snapshot.atlasScale
        mobileTypography = snapshot.mobileTypography
        textures = [snapshot.sharpTexture, snapshot.sharpTexture, snapshot.sharpTexture, snapshot.sharpTexture]
        needsBlurBake = true
        blurBakeFailureCount = 0
    }

    /// 纯 CPU 测量 + 装箱（含 F24 多档低倍率降级与溢出保底）+ CoreText 光栅化 + `.shared` 纹理上传。
    /// 可安全在后台线程运行，绝不修改任何实例状态。
    static func bakeSnapshot(
        device: MTLDevice,
        requests: [MetalGlyphRequest],
        mobileTypography: Bool = true,
        measurer: MetalTextMeasurer? = nil,
        maxTexSize: Int = 4096
    ) -> BakedSnapshot? {
        let metric = StagePerformance.begin("Atlas Build")
        defer { StagePerformance.end("Atlas Build", metric) }

        var uniqueMap: [String: MetalGlyphRequest] = [:]
        var orderedKeys: [String] = []
        for r in requests {
            if r.char.isEmpty || MetalUnicode.isWhitespaceOnly(r.char) { continue }
            let k = Self.keyOf(char: r.char, fontSize: r.fontSize, fontWeight: r.fontWeight)
            if uniqueMap[k] == nil {
                uniqueMap[k] = r
                orderedKeys.append(k)
            }
        }
        guard !orderedKeys.isEmpty else { return nil }

        let localMeasurer = measurer ?? MetalTextMeasurer()
        let clampedMaxTex = max(256, min(4096, maxTexSize))
        let padCss: Double = 24

        struct MeasuredGlyph {
            let key: String
            let special: String?
            let req: MetalGlyphRequest?
            let order: Int
            let bearingLeft: Double
            let ascent: Double
            let inkWidth: Double
            let inkHeight: Double
            let textBounds: MetalGlyphTextBounds?
            var cellW: Int = 0
            var cellH: Int = 0
            var x: Int = 0
            var y: Int = 0
            var packed: Bool = false
        }

        var measured: [MeasuredGlyph] = [
            MeasuredGlyph(
                key: "__DOT__",
                special: "__DOT__",
                req: nil,
                order: -2,
                bearingLeft: 14,
                ascent: 14,
                inkWidth: 28,
                inkHeight: 28,
                textBounds: nil
            ),
            MeasuredGlyph(
                key: "__PILL__",
                special: "__PILL__",
                req: nil,
                order: -1,
                bearingLeft: 0,
                ascent: 0,
                inkWidth: 16,
                inkHeight: 16,
                textBounds: nil
            ),
        ]
        measured.reserveCapacity(orderedKeys.count + 2)

        for (orderIdx, key) in orderedKeys.enumerated() {
            guard let req = uniqueMap[key] else { continue }
            let tm = localMeasurer.measure(req.char, fontSize: req.fontSize, fontWeight: req.fontWeight)
            let left = max(0, ceil(tm.actualBoundingBoxLeft)) + 1.5
            let right = max(tm.width, ceil(tm.actualBoundingBoxRight)) + 1.5
            let ascent = max(req.fontSize * 0.85, ceil(tm.actualBoundingBoxAscent)) + 2.0
            let descent = max(req.fontSize * 0.25, ceil(tm.actualBoundingBoxDescent)) + 2.0

            measured.append(MeasuredGlyph(
                key: key,
                special: nil,
                req: req,
                order: orderIdx,
                bearingLeft: left,
                ascent: ascent,
                inkWidth: max(2.0, left + right),
                inkHeight: max(2.0, ascent + descent),
                textBounds: MetalGlyphTextBounds(
                    left: -tm.actualBoundingBoxLeft,
                    right: tm.actualBoundingBoxRight,
                    top: -tm.actualBoundingBoxAscent,
                    bottom: tm.actualBoundingBoxDescent
                )
            ))
        }

        measured.sort { $0.inkHeight > $1.inkHeight }

        func tryPack(texW: Int, texH: Int, scale: Double) -> Bool {
            var curX = 2
            var curY = 2
            var shelfH = 0
            for i in measured.indices {
                let cw = Int(ceil((measured[i].inkWidth + padCss * 2.0) * scale))
                let ch = Int(ceil((measured[i].inkHeight + padCss * 2.0) * scale))
                if cw + 4 > texW { return false }
                if curX + cw + 2 > texW {
                    curX = 2
                    curY += shelfH + 2
                    shelfH = 0
                }
                if curY + ch + 2 > texH { return false }
                measured[i].cellW = cw
                measured[i].cellH = ch
                measured[i].x = curX
                measured[i].y = curY
                measured[i].packed = true
                curX += cw + 2
                if ch > shelfH { shelfH = ch }
            }
            return true
        }

        /// F24 极端超长串烧兜底：即便最低倍率 0.40 仍装不下全部不重复字形，优先保证特殊图元与靠前正文完整装箱，绝不残留旧歌图集
        func packBestEffort(texW: Int, texH: Int, scale: Double) -> Int {
            measured.sort { $0.order < $1.order }
            var curX = 2
            var curY = 2
            var shelfH = 0
            var dropped = 0
            for i in measured.indices {
                let cw = Int(ceil((measured[i].inkWidth + padCss * 2.0) * scale))
                let ch = Int(ceil((measured[i].inkHeight + padCss * 2.0) * scale))
                if cw + 4 > texW || ch + 4 > texH {
                    measured[i].packed = false
                    dropped += 1
                    continue
                }
                if curX + cw + 2 > texW {
                    curX = 2
                    curY += shelfH + 2
                    shelfH = 0
                }
                if curY + ch + 2 > texH {
                    measured[i].packed = false
                    dropped += 1
                    continue
                }
                measured[i].cellW = cw
                measured[i].cellH = ch
                measured[i].x = curX
                measured[i].y = curY
                measured[i].packed = true
                curX += cw + 2
                if ch > shelfH { shelfH = ch }
            }
            return dropped
        }

        let rawSizes: [(Int, Int)] = [(2048, 1024), (2048, 2048), (4096, 2048), (clampedMaxTex, clampedMaxTex)]
        var candidateSizes: [(Int, Int)] = []
        for sz in rawSizes where sz.0 <= clampedMaxTex && sz.1 <= clampedMaxTex {
            if !candidateSizes.contains(where: { $0.0 == sz.0 && $0.1 == sz.1 }) {
                candidateSizes.append(sz)
            }
        }
        if candidateSizes.isEmpty {
            candidateSizes = [(clampedMaxTex, clampedMaxTex)]
        }

        let candidateScales: [Double] = [2.5, 2.25, 2.0, 1.75, 1.5, 1.25, 1.0, 0.75, 0.60, 0.50, 0.40]
        var chosenSize: (Int, Int)?
        var atlasScale: Double = 2.5
        var droppedGlyphCount = 0
        for scale in candidateScales {
            if let size = candidateSizes.first(where: { tryPack(texW: $0.0, texH: $0.1, scale: scale) }) {
                chosenSize = size
                atlasScale = scale
                break
            }
        }
        if chosenSize == nil {
            let fallbackSize = (clampedMaxTex, clampedMaxTex)
            atlasScale = 0.40
            droppedGlyphCount = packBestEffort(texW: fallbackSize.0, texH: fallbackSize.1, scale: atlasScale)
            chosenSize = fallbackSize
        }
        guard let (chosenW, chosenH) = chosenSize else { return nil }

        // 创建单通道 8-bit 灰度离屏位图上下文（显存较 RGBA8 降低 75%，row 0 即图像顶部，与 Metal 纹理 v=0 完全对齐）
        let bytesPerRow = chosenW
        var pixelBuffer = [UInt8](repeating: 0, count: bytesPerRow * chosenH)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let bitmapInfo = CGImageAlphaInfo.none.rawValue

        pixelBuffer.withUnsafeMutableBytes { rawBuf in
            guard let baseAddress = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: baseAddress,
                    width: chosenW,
                    height: chosenH,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else { return }

            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.setAllowsFontSmoothing(true)
            ctx.setShouldSmoothFonts(true)
            ctx.setAllowsFontSubpixelPositioning(true)
            ctx.setShouldSubpixelPositionFonts(true)
            ctx.setFillColor(CGColor(gray: 1.0, alpha: 1.0))

            let padPx = padCss * atlasScale

            for g in measured where g.packed {
                let inkPxX = Double(g.x) + padPx
                let inkPxY = Double(g.y) + padPx
                let inkPxW = g.inkWidth * atlasScale
                let inkPxH = g.inkHeight * atlasScale

                if g.special == "__DOT__" {
                    let cx = inkPxX + inkPxW * 0.5
                    let cgCy = Double(chosenH) - (inkPxY + inkPxH * 0.5)
                    let r = (g.inkWidth * 0.45) * atlasScale
                    ctx.fillEllipse(in: CGRect(x: cx - r, y: cgCy - r, width: r * 2, height: r * 2))
                } else if g.special == "__PILL__" {
                    let cgY = Double(chosenH) - (inkPxY + inkPxH)
                    let rect = CGRect(x: inkPxX, y: cgY, width: inkPxW, height: inkPxH)
                    let path = CGPath(roundedRect: rect, cornerWidth: 4.0 * atlasScale, cornerHeight: 4.0 * atlasScale, transform: nil)
                    ctx.addPath(path)
                    ctx.fillPath()
                } else if let req = g.req {
                    let scaledFont = localMeasurer.font(size: req.fontSize * atlasScale, weight: req.fontWeight)
                    let attr = NSAttributedString(
                        string: req.char,
                        attributes: [
                            .font: scaledFont,
                            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1.0, alpha: 1.0),
                        ]
                    )
                    let ctLine = CTLineCreateWithAttributedString(attr)
                    let penX = inkPxX + g.bearingLeft * atlasScale
                    let topBaselineY = inkPxY + g.ascent * atlasScale
                    let cgBaselineY = Double(chosenH) - topBaselineY
                    ctx.saveGState()
                    ctx.textMatrix = .identity
                    ctx.textPosition = CGPoint(x: penX, y: cgBaselineY)
                    CTLineDraw(ctLine, ctx)
                    ctx.restoreGState()
                }
            }
        }

        // 扫描真实墨迹像素边界并构建新快照数组（原子提交前完全隔离，零副作用）
        let padPx = padCss * atlasScale
        let invW = 1.0 / Double(chosenW)
        let invH = 1.0 / Double(chosenH)

        var newTable: [MetalGlyphMetric] = []
        newTable.reserveCapacity(measured.count)
        var newIndexByKey: [String: Int] = [:]
        newIndexByKey.reserveCapacity(measured.count)
        var newDotIdx = -1
        var newPillIdx = -1

        for g in measured where g.packed {
            let inkPxX = Double(g.x) + padPx
            let inkPxY = Double(g.y) + padPx
            let inkPxW = g.inkWidth * atlasScale
            let inkPxH = g.inkHeight * atlasScale

            var textBounds = g.textBounds
            if mobileTypography, let req = g.req, req.fontWeight >= 700, MetalUnicode.containsHan(req.char) {
                if let raster = readRasterInkBounds(
                    pixels: pixelBuffer,
                    texW: chosenW,
                    texH: chosenH,
                    x: inkPxX,
                    y: inkPxY,
                    width: inkPxW,
                    height: inkPxH
                ) {
                    let penX = inkPxX + g.bearingLeft * atlasScale
                    let baselineY = inkPxY + g.ascent * atlasScale
                    textBounds = MetalGlyphTextBounds(
                        left: (raster.left - penX) / atlasScale,
                        right: (raster.right - penX) / atlasScale,
                        top: (raster.top - baselineY) / atlasScale,
                        bottom: (raster.bottom - baselineY) / atlasScale
                    )
                }
            }

            let idx = newTable.count
            newTable.append(MetalGlyphMetric(
                key: g.key,
                bearingLeft: g.bearingLeft,
                ascent: g.ascent,
                inkWidth: g.inkWidth,
                inkHeight: g.inkHeight,
                textBounds: textBounds,
                padCss: padCss,
                inkU0: inkPxX * invW,
                inkV0: inkPxY * invH,
                inkU1: (inkPxX + inkPxW) * invW,
                inkV1: (inkPxY + inkPxH) * invH,
                cellU0: Double(g.x) * invW,
                cellV0: Double(g.y) * invH,
                cellU1: Double(g.x + g.cellW) * invW,
                cellV1: Double(g.y + g.cellH) * invH,
                uvPerCssX: atlasScale * invW,
                uvPerCssY: atlasScale * invH
            ))
            newIndexByKey[g.key] = idx
            if g.special == "__DOT__" {
                newDotIdx = idx
            } else if g.special == "__PILL__" {
                newPillIdx = idx
            }
        }

        // 创建锐利单通道 R8 主图集纹理（仅保留 3 级 Mipmap，满足缩放抗锯齿同时省去冗余 Mip 显存与生成开销）
        let fullMipCount = Int(floor(log2(Double(max(chosenW, chosenH))))) + 1
        let mipCount = min(3, max(1, fullMipCount))
        let sharpDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: chosenW,
            height: chosenH,
            mipmapped: true
        )
        sharpDesc.mipmapLevelCount = mipCount
        sharpDesc.usage = [.shaderRead]
        sharpDesc.storageMode = .shared
        guard let sharpTex = device.makeTexture(descriptor: sharpDesc) else { return nil }
        sharpTex.replace(
            region: MTLRegionMake2D(0, 0, chosenW, chosenH),
            mipmapLevel: 0,
            withBytes: pixelBuffer,
            bytesPerRow: bytesPerRow
        )

        var requestedKeys = Set<String>()
        requestedKeys.reserveCapacity(requests.count)
        for r in requests {
            if r.char.isEmpty || MetalUnicode.isWhitespaceOnly(r.char) { continue }
            requestedKeys.insert(Self.keyOf(char: r.char, fontSize: r.fontSize, fontWeight: r.fontWeight))
        }

        return BakedSnapshot(
            glyphTable: newTable,
            glyphIndexByKey: newIndexByKey,
            dotGlyphIndex: newDotIdx,
            pillGlyphIndex: newPillIdx,
            atlasWidth: chosenW,
            atlasHeight: chosenH,
            atlasScale: atlasScale,
            mobileTypography: mobileTypography,
            sharpTexture: sharpTex,
            droppedGlyphCount: droppedGlyphCount,
            requestedKeys: requestedKeys
        )
    }

    /// 每次切歌或视口字号变化时执行一次（同步回退路径；异步切歌直接通过 `commitSnapshot` O(1) 交换）
    func build(requests: [MetalGlyphRequest], mobileTypography: Bool = true) {
        var uniqueKeys: Set<String> = []
        for r in requests {
            if r.char.isEmpty || MetalUnicode.isWhitespaceOnly(r.char) { continue }
            uniqueKeys.insert(Self.keyOf(char: r.char, fontSize: r.fontSize, fontWeight: r.fontWeight))
        }

        if uniqueKeys.isEmpty {
            releaseTextures()
            glyphTable.removeAll()
            glyphIndexByKey.removeAll()
            dotGlyphIndex = -1
            pillGlyphIndex = -1
            return
        }

        if textures[0] != nil,
           self.mobileTypography == mobileTypography,
           glyphIndexByKey.count == uniqueKeys.count + 2,
           uniqueKeys.allSatisfy({ glyphIndexByKey[$0] != nil }) {
            return
        }

        if let snapshot = Self.bakeSnapshot(
            device: device,
            requests: requests,
            mobileTypography: mobileTypography,
            measurer: measurer
        ) {
            commitSnapshot(snapshot)
        } else {
            // F24: 极端分配失败时彻底清空而非残留上一首歌的旧图集
            releaseTextures()
            glyphTable.removeAll()
            glyphIndexByKey.removeAll()
            dotGlyphIndex = -1
            pillGlyphIndex = -1
        }
    }

    /// 回到前台时强制标记重新烘焙景深模糊纹理，防止后台期间系统回收或异常状态污染 .private 模糊切片
    func invalidateBlurTextures() {
        guard let sharpTex = textures[0] else { return }
        textures = [sharpTex, sharpTex, sharpTex, sharpTex]
        needsBlurBake = true
        blurBakeFailureCount = 0
    }

    /// 若后台切换边界导致 CommandBuffer 未正常完成，回退清晰图集并在下一前台活动帧自动重试烘焙
    func markBlurBakeFailed() {
        guard let sharpTex = textures[0] else { return }
        textures = [sharpTex, sharpTex, sharpTex, sharpTex]
        blurBakeFailureCount += 1
        needsBlurBake = (blurBakeFailureCount < Self.maxBlurBakeRetries)
    }

    /// 退后台或收到系统内存警告时主动释放 3 级景深离屏纹理（保留锐利主图集，回前台自动懒重建），显著降低后台听歌 Jetsam 风险
    func releaseBlurTexturesForBackground() {
        guard let sharpTex = textures[0] else { return }
        textures = [sharpTex, sharpTex, sharpTex, sharpTex]
        needsBlurBake = true
        blurBakeFailureCount = 0
    }

    private func gaussianKernel(sigmaPx: Float) -> MPSImageGaussianBlur {
        let clamped = max(0.5, sigmaPx)
        let key = Int(round(clamped * 20.0))
        if let cached = gaussianKernelCache[key] {
            return cached
        }
        let kernel = MPSImageGaussianBlur(device: device, sigma: clamped)
        kernel.edgeMode = .zero
        gaussianKernelCache[key] = kernel
        return kernel
    }

    /// 在前台活动渲染帧的同一 MTLCommandBuffer 内，使用 Apple 硬件级 MPSImageGaussianBlur
    /// 级联烘焙 3 级精确连续高斯景深图集（b1 全分辨率保证 +1 行近景锐润，b2/b3 重度散景半分辨率省 50% 模糊显存与 ~2/3 耗时，零串字）
    @discardableResult
    func encodeBlurBakeIfNeeded(cmd: MTLCommandBuffer) -> Bool {
        guard needsBlurBake, let sharpTex = textures[0], atlasWidth > 0, atlasHeight > 0 else {
            return false
        }
        let halfW = max(2, atlasWidth / 2)
        let halfH = max(2, atlasHeight / 2)
        guard let b1 = makeBlurTexture(width: atlasWidth, height: atlasHeight),
              let b2 = makeBlurTexture(width: halfW, height: halfH),
              let b3 = makeBlurTexture(width: halfW, height: halfH) else {
            textures = [sharpTex, sharpTex, sharpTex, sharpTex]
            blurBakeFailureCount += 1
            needsBlurBake = (blurBakeFailureCount < Self.maxBlurBakeRetries)
            return false
        }

        // Level 1: 2.00pt 全分辨率纯高斯（+1 行）
        // Level 2: 3.00pt 半分辨率（先由 b1 双线性降采样到 b3 作临时半尺寸源，再施加级联增量 sqrt(5) * 0.5）
        // Level 3: 4.00pt 半分辨率（由 b2 施加级联增量 sqrt(7) * 0.5 输出到 b3）
        // 3σ_max = 12.0pt < padCss 24pt，归一化 UV 采样无缝对接且 100% 零串字
        let scale = Float(atlasScale)
        let k1 = gaussianKernel(sigmaPx: 2.00 * scale)
        let k2 = gaussianKernel(sigmaPx: 2.236068 * scale * 0.5)
        let k3 = gaussianKernel(sigmaPx: 2.645751 * scale * 0.5)
        let downScaler = MPSImageBilinearScale(device: device)

        let metric = StagePerformance.begin("Atlas Blur Encode")
        defer { StagePerformance.end("Atlas Blur Encode", metric) }
        k1.encode(commandBuffer: cmd, sourceTexture: sharpTex, destinationTexture: b1)
        downScaler.encode(commandBuffer: cmd, sourceTexture: b1, destinationTexture: b3)
        k2.encode(commandBuffer: cmd, sourceTexture: b3, destinationTexture: b2)
        k3.encode(commandBuffer: cmd, sourceTexture: b2, destinationTexture: b3)

        if let blit = cmd.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: sharpTex)
            blit.endEncoding()
        }

        textures = [sharpTex, b1, b2, b3]
        needsBlurBake = false
        return true
    }

    private static func readRasterInkBounds(
        pixels: [UInt8],
        texW: Int,
        texH: Int,
        x: Double,
        y: Double,
        width: Double,
        height: Double
    ) -> MetalGlyphTextBounds? {
        let x0 = max(0, Int(floor(x)))
        let y0 = max(0, Int(floor(y)))
        let x1 = min(texW, Int(ceil(x + width)))
        let y1 = min(texH, Int(ceil(y + height)))
        guard x1 > x0, y1 > y0 else { return nil }

        var left = x1
        var right = x0
        var top = y1
        var bottom = y0

        for row in y0..<y1 {
            let rowOffset = row * texW
            for col in x0..<x1 {
                if pixels[rowOffset + col] < 32 { continue }
                if col < left { left = col }
                if col + 1 > right { right = col + 1 }
                if row < top { top = row }
                if row + 1 > bottom { bottom = row + 1 }
            }
        }
        guard right > left else { return nil }
        return MetalGlyphTextBounds(
            left: Double(left),
            right: Double(right),
            top: Double(top),
            bottom: Double(bottom)
        )
    }

    private func makeBlurTexture(width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: max(2, width),
            height: max(2, height),
            mipmapped: false
        )
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        return device.makeTexture(descriptor: desc)
    }

    func releaseTextures() {
        textures = [nil, nil, nil, nil]
        needsBlurBake = false
    }
}
