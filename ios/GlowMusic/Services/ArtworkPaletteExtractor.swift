import CryptoKit
import Foundation
import SwiftUI
import UIKit

/// 封面下载缓存、内置演示封面生成、以及基于专辑封面的 6 色暗丝绒调色板提取器
actor ArtworkCacheActor {
    static let shared = ArtworkCacheActor()

    private var imageCache: [String: UIImage] = [:]
    private var dataUrlCache: [String: String] = [:]
    private var paletteCache: [String: AlbumPalette] = [:]

    func cachedImage(for key: String) -> UIImage? {
        imageCache[key]
    }

    func cachedPalette(for key: String) -> AlbumPalette? {
        paletteCache[key]
    }

    func loadArtwork(
        urlString: String,
        bridgeBaseURL: String
    ) async -> (image: UIImage?, dataUrl: String?, palette: AlbumPalette) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (nil, nil, .defaultDarkVelvet)
        }

        if let img = imageCache[trimmed], let pal = paletteCache[trimmed] {
            return (img, dataUrlCache[trimmed], pal)
        }

        if trimmed.hasPrefix("demo://") {
            let img = Self.renderDemoArtwork(scheme: trimmed)
            let pal = Self.extractPalette(from: img)
            let dataUrl = Self.encodeDataUrl(img)
            imageCache[trimmed] = img
            paletteCache[trimmed] = pal
            if let dataUrl { dataUrlCache[trimmed] = dataUrl }
            return (img, dataUrl, pal)
        }

        if trimmed.hasPrefix("data:image/"),
           let commaIdx = trimmed.firstIndex(of: ",") {
            let b64 = String(trimmed[trimmed.index(after: commaIdx)...])
            if let data = Data(base64Encoded: b64), let img = UIImage(data: data) {
                let pal = Self.extractPalette(from: img)
                imageCache[trimmed] = img
                paletteCache[trimmed] = pal
                dataUrlCache[trimmed] = trimmed
                return (img, trimmed, pal)
            }
        }

        // 1) 永久沙盒无关本地封面路径：local-art://art-<hash>.jpg（覆盖安装 IPA 更换沙盒 UUID 后仍 100% 有效）
        if trimmed.hasPrefix("local-art://"),
           let fileURL = Self.resolveLocalArtworkURL(for: trimmed),
           let data = try? Data(contentsOf: fileURL),
           let img = UIImage(data: data) {
            let pal = Self.extractPalette(from: img)
            let dataUrl = Self.encodeDataUrl(img)
            imageCache[trimmed] = img
            paletteCache[trimmed] = pal
            if let dataUrl { dataUrlCache[trimmed] = dataUrl }
            return (img, dataUrl, pal)
        }

        // 2) 兼容历史旧版绝对 file:// 路径：若旧沙盒 UUID 已失效，自动按文件名重定向到当前沙盒 artwork-cache 目录
        if trimmed.hasPrefix("file://") {
            let candidateURL = URL(string: trimmed)
            let fallbackURL = Self.resolveLocalArtworkURL(for: trimmed)
            let data = candidateURL.flatMap { try? Data(contentsOf: $0) }
                ?? fallbackURL.flatMap { try? Data(contentsOf: $0) }
            if let data, let img = UIImage(data: data) {
                let pal = Self.extractPalette(from: img)
                let dataUrl = Self.encodeDataUrl(img)
                imageCache[trimmed] = img
                paletteCache[trimmed] = pal
                if let dataUrl { dataUrlCache[trimmed] = dataUrl }
                return (img, dataUrl, pal)
            }
            return (nil, nil, .defaultDarkVelvet)
        }

        let resolvedURL: URL?
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            resolvedURL = URL(string: trimmed)
        } else if trimmed.hasPrefix("/") {
            let base = bridgeBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            resolvedURL = URL(string: base + trimmed)
        } else {
            resolvedURL = URL(string: trimmed)
        }

        guard let url = resolvedURL else {
            return (nil, nil, .defaultDarkVelvet)
        }

        do {
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.cachePolicy = .returnCacheDataElseLoad
            let host = (url.host ?? "").lowercased()
            if host.contains("qq.com") || host.contains("gtimg.cn") || host.contains("qpic.cn") {
                req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
            } else if host.contains("126.net") || host.contains("163.com") {
                req.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
            }
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let img = UIImage(data: data) else {
                return (nil, nil, .defaultDarkVelvet)
            }
            let pal = Self.extractPalette(from: img)
            let dataUrl = Self.encodeDataUrl(img)
            imageCache[trimmed] = img
            paletteCache[trimmed] = pal
            if let dataUrl { dataUrlCache[trimmed] = dataUrl }
            return (img, dataUrl, pal)
        } catch {
            return (nil, nil, .defaultDarkVelvet)
        }
    }

    func registerNativeImage(_ image: UIImage, key: String) -> (dataUrl: String?, palette: AlbumPalette, fileUrl: String?) {
        let pal = Self.extractPalette(from: image)
        let dataUrl = Self.encodeDataUrl(image)
        imageCache[key] = image
        paletteCache[key] = pal
        if let dataUrl { dataUrlCache[key] = dataUrl }

        // 将系统 Apple Music 封面落盘缓存，供主页「最近播放」与资料库直接展示高清封面
        let fileUrl = saveImageToDisk(image, key: key)
        if let fileUrl {
            imageCache[fileUrl] = image
            paletteCache[fileUrl] = pal
            if let dataUrl { dataUrlCache[fileUrl] = dataUrl }
        }
        return (dataUrl, pal, fileUrl)
    }

    nonisolated static var artworkCacheDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("GlowMusic/artwork-cache", isDirectory: true)
    }

    /// 将 `local-art://<name>` 或历史旧版 `file://.../artwork-cache/<name>` 解析为当前沙盒内的真实本地文件 URL
    nonisolated static func resolveLocalArtworkURL(for rawUrl: String) -> URL? {
        let trimmed = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("local-art://") {
            let name = String(trimmed.dropFirst("local-art://".count))
            guard !name.isEmpty, !name.contains("/") else { return nil }
            return artworkCacheDirectory.appendingPathComponent(name)
        }
        if trimmed.hasPrefix("file://"), let url = URL(string: trimmed) {
            let name = url.lastPathComponent
            if name.hasPrefix("art-") && name.hasSuffix(".jpg") {
                return artworkCacheDirectory.appendingPathComponent(name)
            }
        }
        return nil
    }

    /// 检测本地缓存封面文件是否存在，并返回规范化的沙盒无关 `local-art://` 路径
    nonisolated static func migratedLocalArtworkSchemeIfPresent(for rawUrl: String) -> String? {
        guard let fileURL = resolveLocalArtworkURL(for: rawUrl),
              FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }
        return "local-art://\(fileURL.lastPathComponent)"
    }

    private func saveImageToDisk(_ image: UIImage, key: String) -> String? {
        let dir = Self.artworkCacheDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let hash = SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        let fileName = "art-\(hash).jpg"
        let file = dir.appendingPathComponent(fileName)
        guard let jpeg = image.jpegData(compressionQuality: 0.85) else { return nil }
        do {
            try jpeg.write(to: file, options: .atomic)
            // 使用沙盒无关的相对 scheme，彻底解决覆盖安装 IPA 后容器 UUID 变化导致收藏封面丢失的问题
            return "local-art://\(fileName)"
        } catch {
            return nil
        }
    }

    nonisolated static func encodeDataUrl(_ image: UIImage) -> String? {
        // 压缩至 256px 供 WebGL2 调色板快速提取，减少桥接负载
        let target = CGSize(width: 256, height: 256)
        let renderer = UIGraphicsImageRenderer(size: target)
        let scaled = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        guard let jpeg = scaled.jpegData(compressionQuality: 0.78) else { return nil }
        return "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
    }

    nonisolated static func renderDemoArtwork(scheme: String) -> UIImage {
        let size = CGSize(width: 512, height: 512)
        let renderer = UIGraphicsImageRenderer(size: size)
        let isCrimson = scheme.contains("crimson")
        let colors: [UIColor] = isCrimson
            ? [
                UIColor(red: 0.56, green: 0.13, blue: 0.25, alpha: 1),
                UIColor(red: 0.24, green: 0.10, blue: 0.34, alpha: 1),
                UIColor(red: 0.88, green: 0.36, blue: 0.28, alpha: 1),
                UIColor(red: 0.14, green: 0.12, blue: 0.26, alpha: 1),
            ]
            : [
                UIColor(red: 0.12, green: 0.34, blue: 0.52, alpha: 1),
                UIColor(red: 0.28, green: 0.16, blue: 0.48, alpha: 1),
                UIColor(red: 0.16, green: 0.58, blue: 0.56, alpha: 1),
                UIColor(red: 0.62, green: 0.26, blue: 0.44, alpha: 1),
            ]

        return renderer.image { ctx in
            let cg = ctx.cgContext
            let space = CGColorSpaceCreateDeviceRGB()
            if let grad = CGGradient(
                colorsSpace: space,
                colors: [colors[0].cgColor, colors[1].cgColor, colors[3].cgColor] as CFArray,
                locations: [0.0, 0.55, 1.0]
            ) {
                cg.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 512, y: 512), options: [])
            }

            let orbs: [(CGPoint, CGFloat, UIColor, CGFloat)] = [
                (CGPoint(x: 130, y: 150), 270, colors[2], 0.82),
                (CGPoint(x: 390, y: 360), 290, colors[0], 0.72),
                (CGPoint(x: 365, y: 120), 210, UIColor.white, 0.22),
                (CGPoint(x: 165, y: 400), 230, colors[3], 0.58),
            ]
            for (center, radius, color, alpha) in orbs {
                if let rad = CGGradient(
                    colorsSpace: space,
                    colors: [color.withAlphaComponent(alpha).cgColor, color.withAlphaComponent(0).cgColor] as CFArray,
                    locations: [0.0, 1.0]
                ) {
                    cg.drawRadialGradient(rad, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
                }
            }

            cg.setStrokeColor(UIColor.white.withAlphaComponent(0.18).cgColor)
            cg.setLineWidth(2.0)
            for r in stride(from: CGFloat(86), through: 200, by: 38) {
                cg.strokeEllipse(in: CGRect(x: 256 - r, y: 236 - r, width: r * 2, height: r * 2))
            }

            let title = isCrimson ? "WAVE" : "GLOW"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 76, weight: .bold),
                .foregroundColor: UIColor.white.withAlphaComponent(0.92),
            ]
            let attrStr = NSAttributedString(string: title, attributes: attrs)
            let strSize = attrStr.size()
            attrStr.draw(at: CGPoint(x: (512 - strSize.width) / 2, y: 236 - strSize.height / 2))

            let sub = isCrimson ? "SILK WAVE 2.1" : "APPLE MUSIC LYRIC"
            let subAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 22, weight: .semibold),
                .foregroundColor: UIColor.white.withAlphaComponent(0.72),
            ]
            let subStr = NSAttributedString(string: sub, attributes: subAttrs)
            let subSize = subStr.size()
            subStr.draw(at: CGPoint(x: (512 - subSize.width) / 2, y: 432))
        }
    }

    /// 确定性提取专辑封面的 6 色暗丝绒背景色与高光主色（镜像 src/core/colorExtractor.ts）
    nonisolated static func extractPalette(from image: UIImage) -> AlbumPalette {
        guard let cgImage = image.cgImage else { return .defaultDarkVelvet }
        let sampleW = 24
        let sampleH = 24
        var pixels = [UInt8](repeating: 0, count: sampleW * sampleH * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: sampleW,
            height: sampleH,
            bitsPerComponent: 8,
            bytesPerRow: sampleW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return .defaultDarkVelvet
        }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        struct BucketColor {
            var r: Double
            var g: Double
            var b: Double
            var weight: Double
        }

        // 将封面切分为 3x2 区域并按饱和度加权，保证覆盖封面上下左右所有主色块
        var regionBuckets = [BucketColor](repeating: BucketColor(r: 0, g: 0, b: 0, weight: 0), count: 6)
        var bestHighlight: (r: Double, g: Double, b: Double, score: Double) = (0.98, 0.35, 0.47, 0)

        for y in 0..<sampleH {
            for x in 0..<sampleW {
                let offset = (y * sampleW + x) * 4
                let r = Double(pixels[offset]) / 255.0
                let g = Double(pixels[offset + 1]) / 255.0
                let b = Double(pixels[offset + 2]) / 255.0
                let maxC = max(r, max(g, b))
                let minC = min(r, min(g, b))
                let l = (maxC + minC) * 0.5
                let d = maxC - minC
                let s = d == 0 ? 0 : d / (1 - abs(2 * l - 1))

                let col = min(2, x * 3 / sampleW)
                let row = min(1, y * 2 / sampleH)
                let idx = row * 3 + col

                // 保留封面真实暗部比例与冷暖层次，避免高饱和亮色过度淹没深色区块
                let weight = 0.70 + s * 0.65 + (1.0 - abs(l - 0.42)) * 0.25
                regionBuckets[idx].r += r * weight
                regionBuckets[idx].g += g * weight
                regionBuckets[idx].b += b * weight
                regionBuckets[idx].weight += weight

                let hlScore = s * 2.2 + (1.0 - abs(l - 0.56)) * 1.1
                if hlScore > bestHighlight.score {
                    bestHighlight = (r, g, b, hlScore)
                }
            }
        }

        // 暗丝绒色彩分级：保留封面鲜明色相，同时把亮度约束在保证白色歌词清晰可读的暗丝绒区间
        var graded: [Color] = []
        for bucket in regionBuckets {
            let w = max(0.001, bucket.weight)
            let rgb = gradeVelvetRGB(r: bucket.r / w, g: bucket.g / w, b: bucket.b / w)
            graded.append(Color(red: rgb.r, green: rgb.g, blue: rgb.b))
        }

        let hlRgb = gradeHighlightRGB(r: bestHighlight.r, g: bestHighlight.g, b: bestHighlight.b)
        let hlHex = String(
            format: "#%02X%02X%02X",
            Int(round(hlRgb.r * 255)),
            Int(round(hlRgb.g * 255)),
            Int(round(hlRgb.b * 255))
        )

        return AlbumPalette(
            colors: graded,
            highlight: Color(red: hlRgb.r, green: hlRgb.g, blue: hlRgb.b),
            highlightHex: hlHex
        )
    }

    private nonisolated static func rgbToHsl(r: Double, g: Double, b: Double) -> (h: Double, s: Double, l: Double) {
        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        let l = (maxC + minC) * 0.5
        let d = maxC - minC
        guard d > 0.0001 else { return (0, 0, l) }
        let s = d / (1.0 - abs(2.0 * l - 1.0))
        var h: Double
        if maxC == r {
            h = ((g - b) / d).truncatingRemainder(dividingBy: 6.0)
        } else if maxC == g {
            h = (b - r) / d + 2.0
        } else {
            h = (r - g) / d + 4.0
        }
        h /= 6.0
        if h < 0 { h += 1.0 }
        return (h, s, l)
    }

    private nonisolated static func hslToRgb(h: Double, s: Double, l: Double) -> (r: Double, g: Double, b: Double) {
        if s <= 0.0001 { return (l, l, l) }
        let q = l < 0.5 ? l * (1.0 + s) : l + s - l * s
        let p = 2.0 * l - q
        func hue2rgb(_ tIn: Double) -> Double {
            var t = tIn
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1.0 / 6.0 { return p + (q - p) * 6.0 * t }
            if t < 1.0 / 2.0 { return q }
            if t < 2.0 / 3.0 { return p + (q - p) * (2.0 / 3.0 - t) * 6.0 }
            return p
        }
        return (hue2rgb(h + 1.0 / 3.0), hue2rgb(h), hue2rgb(h - 1.0 / 3.0))
    }

    private nonisolated static func gradeVelvetRGB(r: Double, g: Double, b: Double) -> (r: Double, g: Double, b: Double) {
        let hsl = rgbToHsl(r: r, g: g, b: b)
        // 对齐原版 Apple Music 色彩分级原则：
        // 1) 严格保护低彩度中性色（纯白/米白/浅灰封面不强拉饱和度，彻底杜绝发绿变泥巴）；
        // 2) 中高饱和度温和收敛，避免纯红/纯蓝刺眼溢色；
        // 3) 保留宽广亮度层次 (0.14..0.54)，亮封面保持清透感而非硬压成一坨暗色。
        let s: Double
        if hsl.s < 0.10 {
            s = hsl.s * 0.90
        } else {
            s = min(0.68, hsl.s * 0.88)
        }
        let l = min(0.54, max(0.14, hsl.l * 0.62 + 0.04))
        return hslToRgb(h: hsl.h, s: s, l: l)
    }

    private nonisolated static func gradeHighlightRGB(r: Double, g: Double, b: Double) -> (r: Double, g: Double, b: Double) {
        let hsl = rgbToHsl(r: r, g: g, b: b)
        let s = min(0.88, max(0.45, hsl.s))
        let l = min(0.76, max(0.56, hsl.l))
        return hslToRgb(h: hsl.h, s: s, l: l)
    }
}
