import SwiftUI

/// 全屏播放页动态专辑色彩流体背景（iOS 26 硬件加速 MeshGradient）：
/// 100% 跟随当前曲目专辑封面提取的 6 色调色板缓慢流淌，
/// 在展开/收起转场、封面模式及歌词加载间隙提供零闪烁、零色偏的沉浸氛围。
struct FluidAlbumBackgroundView: View {
    let palette: AlbumPalette
    let isAnimating: Bool

    var body: some View {
        // 柔和缓慢流淌 15fps 与 30fps 肉眼无差，较 20fps 再降 25% 封面模式 GPU 像素填充率；
        // 歌词模式、暂停播放、收起或退后台自动暂停 TimelineView（0 GPU 消耗），且不套 .drawingGroup() 避免每帧全屏离屏纹理拷贝
        TimelineView(.animation(minimumInterval: 1.0 / 15.0, paused: !isAnimating)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate * 0.22
            let c = paddedColors
            let points = animatedPoints(t: t)

            ZStack {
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

                // 极轻柔暗角，既完整呈现封面通透色块与冷暖层次，又保证底部白色播控按钮清晰可读
                LinearGradient(
                    colors: [
                        Color.black.opacity(0.07),
                        Color.black.opacity(0.03),
                        Color.black.opacity(0.20),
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
