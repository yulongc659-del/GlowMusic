import SwiftUI
import UIKit

/// 带内存缓存与演示封面支持的专辑图视图：
/// 使用 Color.clear + overlay + clipped 严格约束在父级给定尺寸内，杜绝宽屏/竖屏远程封面溢出相邻卡片。
struct ArtworkImageView: View {
    let urlString: String
    var preloadedImage: UIImage? = nil
    var cornerRadius: CGFloat = 10
    var bridgeBaseURL: String = BridgeAPIClient.defaultBaseURL
    var maxPixelSize: Int = 320

    @State private var loadedArt: (url: String, image: UIImage)?

    var body: some View {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchedLoaded = (loadedArt?.url == trimmed) ? loadedArt?.image : nil
        let syncCached = (preloadedImage == nil && matchedLoaded == nil && !trimmed.isEmpty)
            ? ArtworkCacheActor.shared.bestAvailableCachedImageSync(for: trimmed, targetPixelSize: maxPixelSize)?.image
            : nil
        let resolvedImage = preloadedImage ?? matchedLoaded ?? syncCached

        Color.clear
            .overlay {
                if let img = resolvedImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                } else {
                    ZStack {
                        LinearGradient(
                            colors: [
                                Color.secondary.opacity(0.22),
                                Color.secondary.opacity(0.10),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        Image(systemName: "music.note")
                            .font(.title3.weight(.medium))
                            .foregroundStyle(.secondary.opacity(0.65))
                    }
                }
            }
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .task(id: "\(urlString)|\(bridgeBaseURL)|\(preloadedImage != nil)|\(maxPixelSize)") {
                // F30: 纳入 bridgeBaseURL / preloadedImage / maxPixelSize 状态；
                // 已命中同 URL 内存缩略图时保留当前可见图并后台无感升高清，仅切到未缓存新 URL 时清除旧图
                guard preloadedImage == nil else {
                    loadedArt = nil
                    return
                }
                let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    loadedArt = nil
                    return
                }
                if let syncHit = ArtworkCacheActor.shared.bestAvailableCachedImageSync(for: trimmed, targetPixelSize: maxPixelSize) {
                    loadedArt = (trimmed, syncHit.image)
                    if syncHit.meetsTarget {
                        return
                    }
                } else if loadedArt?.url != trimmed {
                    loadedArt = nil
                }
                if let cached = await ArtworkCacheActor.shared.cachedImage(for: trimmed, minPixelSize: maxPixelSize) {
                    guard !Task.isCancelled else { return }
                    loadedArt = (trimmed, cached)
                    return
                }
                guard !Task.isCancelled else { return }
                let result = await ArtworkCacheActor.shared.loadArtwork(
                    urlString: trimmed,
                    bridgeBaseURL: bridgeBaseURL,
                    includeDataUrl: false,
                    maxPixelSize: maxPixelSize,
                    includePalette: false
                )
                guard !Task.isCancelled else { return }
                if let img = result.image {
                    loadedArt = (trimmed, img)
                } else if loadedArt?.url != trimmed {
                    loadedArt = nil
                }
            }
    }
}
