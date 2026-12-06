import CoreGraphics
import CoreText
import Foundation
import Metal
import UIKit
import simd

// MARK: - CoreText 排版度量 + Metal 高清字形图集与 GPU 预烘焙 3 级景深模糊（1:1 翻译自 GlyphAtlasGL.ts）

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

    func font(size: Double, weight: Int) -> UIFont {
        let key = "\(weight):\(Int(round(size * 10)))"
        if let cached = fontCache[key] { return cached }
        let uiWeight: UIFont.Weight = weight >= 700 ? .bold : .semibold
        let f = UIFont.systemFont(ofSize: CGFloat(size), weight: uiWeight)
        fontCache[key] = f
        return f
    }

    func measure(_ text: String, fontSize: Double, fontWeight: Int) -> MetalTextMeasurement {
        let f = font(size: fontSize, weight: fontWeight)
        let attr = NSAttributedString(string: text, attributes: [.font: f])
        let line = CTLineCreateWithAttributedString(attr)
        let advance = CTLineGetTypographicBounds(line, nil, nil, nil)
        let bounds = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
        if bounds.isNull || bounds.isEmpty {
            return MetalTextMeasurement(
                width: advance,
                actualBoundingBoxLeft: 0,
                actualBoundingBoxRight: advance,
                actualBoundingBoxAscent: fontSize * 0.85,
                actualBoundingBoxDescent: fontSize * 0.22
            )
        }
        return MetalTextMeasurement(
            width: advance,
            actualBoundingBoxLeft: Double(-bounds.minX),
            actualBoundingBoxRight: Double(bounds.maxX),
            actualBoundingBoxAscent: Double(bounds.maxY),
            actualBoundingBoxDescent: Double(-bounds.minY)
        )
    }
}

final class MetalGlyphAtlas {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let downPipeline: MTLRenderPipelineState
    private let upPipeline: MTLRenderPipelineState
    private let linearSampler: MTLSamplerState
    private let measurer: MetalTextMeasurer

    private var glyphs: [String: MetalGlyphMetric] = [:]
    /// [sharpTex, blur1, blur2, blur3]
    private(set) var textures: [MTLTexture?] = [nil, nil, nil, nil]
    private var atlasWidth: Int = 0
    private var atlasHeight: Int = 0
    private var mobileTypography: Bool = true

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

    func get(char: String, fontSize: Double, fontWeight: Int) -> MetalGlyphMetric? {
        glyphs[Self.keyOf(char: char, fontSize: fontSize, fontWeight: fontWeight)]
    }

    func getSpecial(_ name: String) -> MetalGlyphMetric? {
        glyphs[name]
    }

    /// 每次切歌或视口字号变化时执行一次（绝不在逐帧渲染中调用）：
    /// CoreText 高清 2.5× 光栅化 + 真实像素墨迹包络测量 + GPU Dual-Kawase 3 级景深模糊预烘焙 + Mipmap 生成
    func build(requests: [MetalGlyphRequest], mobileTypography: Bool = true) {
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

        if orderedKeys.isEmpty {
            releaseTextures()
            glyphs.removeAll()
            return
        }

        if textures[0] != nil,
           self.mobileTypography == mobileTypography,
           glyphs.count == orderedKeys.count + 2,
           orderedKeys.allSatisfy({ glyphs[$0] != nil }) {
            return
        }

        let maxTexSize = 4096
        let padCss: Double = 24

        struct MeasuredGlyph {
            let key: String
            let special: String?
            let req: MetalGlyphRequest?
            let bearingLeft: Double
            let ascent: Double
            let inkWidth: Double
            let inkHeight: Double
            let textBounds: MetalGlyphTextBounds?
            var cellW: Int = 0
            var cellH: Int = 0
            var x: Int = 0
            var y: Int = 0
        }

        var measured: [MeasuredGlyph] = [
            MeasuredGlyph(
                key: "__DOT__",
                special: "__DOT__",
                req: nil,
                bearingLeft: 10,
                ascent: 10,
                inkWidth: 20,
                inkHeight: 20,
                textBounds: nil
            ),
            MeasuredGlyph(
                key: "__PILL__",
                special: "__PILL__",
                req: nil,
                bearingLeft: 0,
                ascent: 0,
                inkWidth: 16,
                inkHeight: 16,
                textBounds: nil
            ),
        ]
        measured.reserveCapacity(orderedKeys.count + 2)

        for key in orderedKeys {
            guard let req = uniqueMap[key] else { continue }
            let tm = measurer.measure(req.char, fontSize: req.fontSize, fontWeight: req.fontWeight)
            let left = max(0, ceil(tm.actualBoundingBoxLeft)) + 1.5
            let right = max(tm.width, ceil(tm.actualBoundingBoxRight)) + 1.5
            let ascent = max(req.fontSize * 0.85, ceil(tm.actualBoundingBoxAscent)) + 2.0
            let descent = max(req.fontSize * 0.25, ceil(tm.actualBoundingBoxDescent)) + 2.0

            measured.append(MeasuredGlyph(
                key: key,
                special: nil,
                req: req,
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
                curX += cw + 2
                if ch > shelfH { shelfH = ch }
            }
            return true
        }

        let candidateSizes: [(Int, Int)] = [(2048, 1024), (2048, 2048), (4096, 2048), (maxTexSize, maxTexSize)]
        let candidateScales: [Double] = [2.5, 2.25, 2.0, 1.75, 1.5, 1.25, 1.0, 0.75]
        var chosenSize: (Int, Int)?
        var atlasScale: Double = 2.5
        for scale in candidateScales {
            if let size = candidateSizes.first(where: { tryPack(texW: $0.0, texH: $0.1, scale: scale) }) {
                chosenSize = size
                atlasScale = scale
                break
            }
        }
        guard let (chosenW, chosenH) = chosenSize else { return }

        releaseTextures()
        glyphs.removeAll(keepingCapacity: true)
        atlasWidth = chosenW
        atlasHeight = chosenH

        // 创建预乘 RGBA8 离屏位图上下文（原始内存 row 0 即图像顶部，与 Metal 纹理 v=0 完全对齐）
        let bytesPerRow = chosenW * 4
        var pixelBuffer = [UInt8](repeating: 0, count: bytesPerRow * chosenH)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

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
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))

            let padPx = padCss * atlasScale

            for g in measured {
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
                    let scaledFont = measurer.font(size: req.fontSize * atlasScale, weight: req.fontWeight)
                    let attr = NSAttributedString(
                        string: req.char,
                        attributes: [
                            .font: scaledFont,
                            .foregroundColor: UIColor.white,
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

        // 扫描真实墨迹像素边界（汉字长音动画依赖精确侧边留白）并写入 GlyphMetric 字典
        let padPx = padCss * atlasScale
        let invW = 1.0 / Double(chosenW)
        let invH = 1.0 / Double(chosenH)

        for g in measured {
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

            glyphs[g.key] = MetalGlyphMetric(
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
            )
        }

        // 创建锐利主图集纹理（带 Mipmap，供近距/缩小时三线性抗锯齿）
        let mipCount = Int(floor(log2(Double(max(chosenW, chosenH))))) + 1
        let sharpDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: chosenW,
            height: chosenH,
            mipmapped: true
        )
        sharpDesc.mipmapLevelCount = mipCount
        sharpDesc.usage = [.shaderRead]
        sharpDesc.storageMode = .shared
        guard let sharpTex = device.makeTexture(descriptor: sharpDesc) else { return }
        sharpTex.replace(
            region: MTLRegionMake2D(0, 0, chosenW, chosenH),
            mipmapLevel: 0,
            withBytes: pixelBuffer,
            bytesPerRow: bytesPerRow
        )

        // 先基于未生成 mip 的基础清晰纹理在单次 CommandBuffer 内完成 3 级 Dual-Kawase 景深模糊预烘焙，再生成 Mipmap
        guard let cmd = commandQueue.makeCommandBuffer() else {
            textures = [sharpTex, sharpTex, sharpTex, sharpTex]
            self.mobileTypography = mobileTypography
            return
        }

        let offsetScale = Float(atlasScale / 2.5)
        let blur1 = bakeKawaseBlur(
            cmd: cmd, srcTex: sharpTex, fullW: chosenW, fullH: chosenH,
            downOffsets: [1.8], upOffsets: [3.5], offsetScale: offsetScale
        )
        let blur2 = bakeKawaseBlur(
            cmd: cmd, srcTex: sharpTex, fullW: chosenW, fullH: chosenH,
            downOffsets: [1.8, 2.0], upOffsets: [3.3, 2.5], offsetScale: offsetScale
        )
        let blur3: MTLTexture? = atlasScale >= 2.0
            ? bakeKawaseBlur(
                cmd: cmd, srcTex: sharpTex, fullW: chosenW, fullH: chosenH,
                downOffsets: [1.8, 2.0, 1.8], upOffsets: [2.6, 1.9, 1.7], offsetScale: offsetScale
            )
            : bakeKawaseBlur(
                cmd: cmd, srcTex: sharpTex, fullW: chosenW, fullH: chosenH,
                downOffsets: [1.8, 2.0], upOffsets: [5.5, 3.6], offsetScale: offsetScale
            )

        if let blit = cmd.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: sharpTex)
            blit.endEncoding()
        }
        cmd.commit()

        textures = [sharpTex, blur1 ?? sharpTex, blur2 ?? sharpTex, blur3 ?? sharpTex]
        self.mobileTypography = mobileTypography
    }

    private func readRasterInkBounds(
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
            let rowOffset = row * texW * 4
            for col in x0..<x1 {
                if pixels[rowOffset + col * 4 + 3] < 32 { continue }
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

    private func makeRenderTargetTexture(width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: max(2, width),
            height: max(2, height),
            mipmapped: false
        )
        desc.usage = [.shaderRead, .renderTarget]
        desc.storageMode = .private
        return device.makeTexture(descriptor: desc)
    }

    private func bakeKawaseBlur(
        cmd: MTLCommandBuffer,
        srcTex: MTLTexture,
        fullW: Int,
        fullH: Int,
        downOffsets: [Float],
        upOffsets: [Float],
        offsetScale: Float
    ) -> MTLTexture? {
        var downChain: [MTLTexture] = []
        var w = fullW
        var h = fullH
        for _ in downOffsets {
            w = max(4, w / 2)
            h = max(4, h / 2)
            guard let t = makeRenderTargetTexture(width: w, height: h) else { return nil }
            downChain.append(t)
        }

        var upChain: [MTLTexture] = []
        for i in 0..<upOffsets.count {
            let level = downChain[max(0, downChain.count - 2 - i)]
            guard let t = makeRenderTargetTexture(width: level.width, height: level.height) else { return nil }
            upChain.append(t)
        }
        guard let finalTarget = upChain.last else { return nil }

        // Downsample passes
        var prevTex = srcTex
        var prevW = fullW
        var prevH = fullH
        for i in 0..<downChain.count {
            let dst = downChain[i]
            encodeFullscreenBlurPass(
                cmd: cmd,
                pipeline: downPipeline,
                src: prevTex,
                dst: dst,
                halfPixel: SIMD2<Float>(0.5 / Float(prevW), 0.5 / Float(prevH)),
                offset: downOffsets[i] * offsetScale
            )
            prevTex = dst
            prevW = dst.width
            prevH = dst.height
        }

        // Upsample passes
        for i in 0..<upChain.count {
            let dst = upChain[i]
            encodeFullscreenBlurPass(
                cmd: cmd,
                pipeline: upPipeline,
                src: prevTex,
                dst: dst,
                halfPixel: SIMD2<Float>(0.5 / Float(prevW), 0.5 / Float(prevH)),
                offset: upOffsets[i] * offsetScale
            )
            prevTex = dst
            prevW = dst.width
            prevH = dst.height
        }

        return finalTarget
    }

    private func encodeFullscreenBlurPass(
        cmd: MTLCommandBuffer,
        pipeline: MTLRenderPipelineState,
        src: MTLTexture,
        dst: MTLTexture,
        halfPixel: SIMD2<Float>,
        offset: Float
    ) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store

        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentTexture(src, index: 0)
        enc.setFragmentSamplerState(linearSampler, index: 0)
        var uniforms = MetalKawaseUniforms(halfPixel: halfPixel, offset: offset)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<MetalKawaseUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    func releaseTextures() {
        textures = [nil, nil, nil, nil]
    }
}
