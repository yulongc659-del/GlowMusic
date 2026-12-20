import SwiftUI

/// 官方排行榜 / 歌单 / 专辑详情页，全部操作按钮均采用原生 iOS 26 Liquid Glass
struct CatalogDetailView: View {
    let card: CatalogCard
    @Environment(PlayerStore.self) private var player
    @Environment(LibraryStore.self) private var library

    @State private var detail: CatalogDetail?
    @State private var isLoading = true
    @State private var errorMessage: String?

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                headerSection

                if isLoading {
                    ProgressView("正在加载曲目列表...")
                        .padding(.top, 32)
                } else if let errorMessage {
                    VStack(spacing: 14) {
                        Image(systemName: "wifi.exclamationmark")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        GlassCapsuleActionButton(title: "重新加载", systemImage: "arrow.clockwise") {
                            Task { await loadDetail() }
                        }
                    }
                    .padding(.top, 28)
                } else if let tracks = detail?.tracks, !tracks.isEmpty {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(tracks.enumerated()), id: \.element.canonicalKey) { index, track in
                            trackRow(track: track, index: index, allTracks: tracks)
                        }
                    }
                    .padding(.horizontal, 16)
                } else {
                    Text("该榜单暂未返回曲目")
                        .foregroundStyle(.secondary)
                        .padding(.top, 32)
                }
            }
            .padding(.bottom, 120)
        }
        .navigationTitle(card.title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: card.compositeKey) {
            await loadDetail()
        }
    }

    private var headerSection: some View {
        VStack(spacing: 14) {
            ArtworkImageView(
                urlString: detail?.artworkUrl.isEmpty == false ? (detail?.artworkUrl ?? card.artworkUrl) : card.artworkUrl,
                cornerRadius: 18,
                bridgeBaseURL: player.bridgeBaseURL
            )
            .frame(width: 210, height: 210)
            .shadow(color: .black.opacity(0.22), radius: 20, y: 10)

            VStack(spacing: 4) {
                Text(detail?.title.isEmpty == false ? (detail?.title ?? card.title) : card.title)
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                Text(detail?.subtitle.isEmpty == false ? (detail?.subtitle ?? card.subtitle) : card.subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 24)

            if let tracks = detail?.tracks, !tracks.isEmpty {
                GlassEffectContainer(spacing: 14) {
                    HStack(spacing: 14) {
                        GlassCapsuleActionButton(
                            title: "播放",
                            systemImage: "play.fill",
                            tint: .accentColor,
                            prominent: true,
                            fullWidth: true
                        ) {
                            player.playTrack(tracks[0], inQueue: tracks, openFullPlayer: true)
                        }

                        GlassCapsuleActionButton(
                            title: "随机播放",
                            systemImage: "shuffle",
                            foreground: .accentColor,
                            fullWidth: true
                        ) {
                            let shuffled = tracks.shuffled()
                            player.isShuffled = true
                            player.playTrack(shuffled[0], inQueue: shuffled, openFullPlayer: true)
                        }
                    }
                }
                .padding(.horizontal, 20)
            }
        }
        .padding(.top, 12)
    }

    private func trackRow(track: TrackItem, index: Int, allTracks: [TrackItem]) -> some View {
        let isCurrent = player.currentTrack?.canonicalKey == track.canonicalKey
        let fav = library.isFavorite(track)

        return HStack(spacing: 12) {
            Button {
                player.playTrack(track, inQueue: allTracks, openFullPlayer: true)
            } label: {
                HStack(spacing: 12) {
                    Text("\(index + 1)")
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(isCurrent ? Color.accentColor : .secondary)
                        .frame(width: 24, alignment: .center)

                    ArtworkImageView(urlString: track.artworkUrl, cornerRadius: 8, bridgeBaseURL: player.bridgeBaseURL)
                        .frame(width: 48, height: 48)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.title)
                            .font(.body.weight(isCurrent ? .semibold : .regular))
                            .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                            .lineLimit(1)
                        Text(track.artist)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            ListRowCircleIconButton(
                systemImage: fav ? "star.fill" : "star",
                size: 34,
                iconFont: .system(size: 14, weight: .semibold),
                foreground: fav ? Color.accentColor : .secondary,
                isActive: fav,
                activeTint: Color.accentColor.opacity(0.16)
            ) {
                library.toggleFavorite(track)
            }
        }
        .padding(.vertical, 6)
    }

    private func loadDetail() async {
        isLoading = true
        errorMessage = nil
        do {
            detail = try await player.fetchCatalogDetail(
                backend: card.backend,
                kind: card.kind,
                id: card.id,
                title: card.title
            )
        } catch {
            errorMessage = "无法加载该榜单详情，请检查网络后重试。"
        }
        isLoading = false
    }
}
