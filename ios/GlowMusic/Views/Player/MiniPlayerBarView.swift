import SwiftUI

/// 底部悬浮液态玻璃迷你播控条：
/// - 浅色模式固定清晰深黑字与黑色图标，杜绝滚动经过深色封面时被系统误翻成白底白字
/// - 封面缩小为 32×32（折叠 inline 态 30×30）、圆角 7pt，与外层液态玻璃胶囊弧度协调同心
struct MiniPlayerBarView: View {
    @Environment(PlayerStore.self) private var player
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    let isSystemDarkMode: Bool
    var isInlineCompactOverride: Bool? = nil

    private var isInlineCompact: Bool {
        isInlineCompactOverride ?? (placement == .inline)
    }

    private var primaryInk: Color {
        isSystemDarkMode ? .white : Color.black.opacity(0.92)
    }

    private var secondaryInk: Color {
        isSystemDarkMode ? Color.white.opacity(0.68) : Color.black.opacity(0.56)
    }

    var body: some View {
        if let track = player.currentTrack {
            let artSize: CGFloat = isInlineCompact ? 28 : 32
            let artCorner: CGFloat = isInlineCompact ? 6 : 7

            HStack(spacing: isInlineCompact ? 8 : 10) {
                Button {
                    // 直接交由 iOS 26 原生 .navigationTransition(.zoom) 接管 120Hz 液态玻璃展开动画
                    player.isPlayerExpanded = true
                } label: {
                    HStack(spacing: isInlineCompact ? 8 : 10) {
                        ArtworkImageView(
                            urlString: track.artworkUrl,
                            preloadedImage: player.currentArtworkImage,
                            cornerRadius: artCorner,
                            bridgeBaseURL: player.bridgeBaseURL
                        )
                        .frame(width: artSize, height: artSize)
                        .shadow(color: .black.opacity(0.10), radius: 2, y: 1)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(player.displayTitle(for: track))
                                .font(.system(size: isInlineCompact ? 13 : 14, weight: .semibold))
                                .foregroundStyle(primaryInk)
                                .lineLimit(1)
                            Text(player.displayArtist(for: track))
                                .font(.system(size: isInlineCompact ? 11 : 12))
                                .foregroundStyle(secondaryInk)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                HStack(spacing: isInlineCompact ? 2 : 4) {
                    AppleMusicCleanIconButton(
                        systemImage: player.isPlaying ? "pause.fill" : "play.fill",
                        iconFont: .system(size: isInlineCompact ? 16 : 17, weight: .semibold),
                        foreground: primaryInk,
                        hitSize: isInlineCompact ? 32 : 36
                    ) {
                        player.togglePlayPause()
                    }
                    .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

                    AppleMusicCleanIconButton(
                        systemImage: "forward.fill",
                        iconFont: .system(size: isInlineCompact ? 15 : 16, weight: .semibold),
                        foreground: primaryInk,
                        hitSize: isInlineCompact ? 32 : 36
                    ) {
                        player.nextTrack()
                    }
                    .accessibilityLabel("下一首")
                }
            }
            .padding(.leading, isInlineCompact ? 10 : 12)
            .padding(.trailing, isInlineCompact ? 8 : 10)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
    }
}
