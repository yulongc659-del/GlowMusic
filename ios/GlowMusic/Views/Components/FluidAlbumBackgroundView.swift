import SwiftUI
import UIKit

/// WebGL2 兼容模式及兜底用动态专辑背景（优先使用真实专辑封面旋转模糊 + 原版线性黑幕，无封面时回退至 MeshGradient）
struct FluidAlbumBackgroundView: View {
    let palette: AlbumPalette
    var artworkImage: UIImage? = nil
    let isAnimating: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 15.0, paused: !isAnimating)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate * 0.18
            ZStack {
                if let artworkImage {
                    GeometryReader { proxy in
                        let side = max(proxy.size.width, proxy.size.height) * 1.45
                        ZStack {
                            Image(uiImage: artworkImage)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: side, height: side)
                                .rotationEffect(.radians(t * 0.35))
                                .blur(radius: 68)
                                .saturation(1.42)

                            Image(uiImage: artworkImage)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: side * 0.72, height: side * 0.72)
                                .rotationEffect(.radians(-t * 0.52 + 1.2))
                                .offset(x: CGFloat(sin(t * 0.7) * 58), y: CGFloat(cos(t * 0.55) * 86))
                                .blur(radius: 76)
                                .saturation(1.55)
                                .opacity(0.62)
                        }
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                    }
                    // 对齐原版 Apple Music 线性黑色幕布（~33%）
                    Color.black.opacity(0.33)
                } else {
                    let c = paddedColors
                    let points = animatedPoints(t: t)
                    MeshGradient(
                        width: 3,
                        height: 3,
                        points: points,
                        colors: [
                            c[0], c[1], c[2],
                            c[3], c[4], c[5],
                            c[2], c[0], c[3],
                        ],
                        smoothsColors: true
                    )
                    .scaleEffect(1.06)
                }

                LinearGradient(
                    colors: [
                        Color.black.opacity(0.02),
                        Color.black.opacity(0.02),
                        Color.black.opacity(0.14),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .ignoresSafeArea()
        }
    }

    private var paddedColors: [Color] {
        var result = palette.colors
        while result.count < 6 {
            result.append(AlbumPalette.defaultDarkVelvet.colors[result.count % 6])
        }
        return result
    }

    private func animatedPoints(t: Double) -> [SIMD2<Float>] {
        let dx1 = Float(sin(t * 0.9) * 0.14)
        let dy1 = Float(cos(t * 0.7) * 0.12)
        let dx2 = Float(cos(t * 1.1) * 0.15)
        let dy2 = Float(sin(t * 0.85) * 0.13)
        return [
            SIMD2(0.0, 0.0), SIMD2(0.5 + dx1 * 0.5, 0.0), SIMD2(1.0, 0.0),
            SIMD2(0.0, 0.5 + dy1 * 0.6), SIMD2(0.5 + dx2, 0.5 + dy2), SIMD2(1.0, 0.5 - dy1 * 0.6),
            SIMD2(0.0, 1.0), SIMD2(0.5 - dx1 * 0.5, 1.0), SIMD2(1.0, 1.0),
        ]
    }
}
