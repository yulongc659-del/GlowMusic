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

    @State private var loadedImage: UIImage?

    var body: some View {
        Color.clear
            .overlay {
                if let img = preloadedImage ?? loadedImage {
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
                // F30: 纳入 bridgeBaseURL / preloadedImage / maxPixelSize 状态；切 URL 立即清旧图，并在每次 await 后校验取消避免高速滚动闪图
                guard preloadedImage == nil else {
                    loadedImage = nil
                    return
                }
                let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    loadedImage = nil
                    return
                }
                if let cached = await ArtworkCacheActor.shared.cachedImage(for: trimmed, minPixelSize: maxPixelSize) {
                    guard !Task.isCancelled else { return }
                    loadedImage = cached
                    return
                }
                guard !Task.isCancelled else { return }
                loadedImage = nil
                let result = await ArtworkCacheActor.shared.loadArtwork(
                    urlString: trimmed,
                    bridgeBaseURL: bridgeBaseURL,
                    includeDataUrl: false,
                    maxPixelSize: maxPixelSize,
                    includePalette: false
                )
                guard !Task.isCancelled else { return }
                loadedImage = result.image
            }
    }
}
