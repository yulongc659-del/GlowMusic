import SwiftUI

/// 主页：Apple Music 风格大标题 + 离线 TTML 验收演示 + 最近播放 + 平台精选
struct HomeView: View {
    @Environment(PlayerStore.self) private var player
    @Environment(LibraryStore.self) private var library

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    demoVerificationSection

                    if !library.recent.isEmpty {
                        recentPlaysSection
                    }

                    curatedCatalogSection
                }
                .padding(.top, 8)
                .padding(.bottom, 130)
            }
            .navigationTitle("主页")
            .navigationDestination(for: CatalogCard.self) { card in
                CatalogDetailView(card: card)
            }
            .refreshable {
                await player.bootstrap()
            }
        }
    }

    // MARK: - 离线 TTML 验收演示

    private var demoVerificationSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("逐字引擎快速验收")
                    .font(.title3.bold())
                Spacer()
                Text("离线可用")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(BuiltInDemoTracks.all) { track in
                        Button {
                            player.showLyrics = true
                            player.playTrack(track, inQueue: BuiltInDemoTracks.all, openFullPlayer: true)
                        } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                ZStack(alignment: .bottomTrailing) {
                                    ArtworkImageView(
                                        urlString: track.artworkUrl,
                                        cornerRadius: 14,
                                        bridgeBaseURL: player.bridgeBaseURL
                                    )
                                    .frame(width: 164, height: 164)

                                    Image(systemName: "play.fill")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(.white)
                                        .frame(width: 34, height: 34)
                                        .glassEffect(.regular.interactive(), in: .circle)
                                        .padding(10)
                                }

                                Text(track.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(track.album)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(width: 164, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    // MARK: - 最近播放

    private var recentPlaysSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("最近播放")
                .font(.title3.bold())
                .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(Array(library.recent.prefix(12))) { track in
                        Button {
                            player.playTrack(track, inQueue: library.recent, openFullPlayer: true)
                        } label: {
                            VStack(alignment: .leading, spacing: 7) {
                                ArtworkImageView(
                                    urlString: track.artworkUrl,
                                    cornerRadius: 12,
                                    bridgeBaseURL: player.bridgeBaseURL
                                )
                                .frame(width: 136, height: 136)
                                Text(track.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(track.artist)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(width: 136, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    // MARK: - 精选推荐（来自 Bridge）

    private var curatedCatalogSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("为你推荐")
                    .font(.title3.bold())
                Spacer()
                HStack(spacing: 10) {
                    GlassFilterChip(title: "网易云", isSelected: player.catalogBackend == "netease") {
                        player.switchHomeCatalogBackend("netease")
                    }
                    GlassFilterChip(title: "QQ 音乐", isSelected: player.catalogBackend == "qq") {
                        player.switchHomeCatalogBackend("qq")
                    }
                }
            }
            .padding(.horizontal, 16)

            if player.isLoadingCatalog && player.homeShelves.isEmpty {
                HStack {
                    Spacer()
                    ProgressView("正在同步精选曲库...")
                    Spacer()
                }
                .padding(.vertical, 24)
            } else if player.homeShelves.isEmpty {
                VStack(spacing: 12) {
                    Text("暂未加载到精选推荐，请检查手机网络后重试")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    GlassCapsuleActionButton(title: "重新加载", systemImage: "arrow.clockwise") {
                        Task { await player.loadCatalogAndCharts() }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
                .padding(.horizontal, 16)
            } else {
                ForEach(player.homeShelves) { shelf in
                    shelfView(shelf)
                }
            }
        }
    }

    @ViewBuilder
    private func shelfView(_ shelf: CatalogShelf) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(shelf.title)
                    .font(.headline)
                if let sub = shelf.subtitle, !sub.isEmpty {
                    Text(sub)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)

            if let items = shelf.items, !items.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        ForEach(items) { card in
                            NavigationLink(value: card) {
                                VStack(alignment: .leading, spacing: 7) {
                                    ArtworkImageView(
                                        urlString: card.artworkUrl,
                                        cornerRadius: 12,
                                        bridgeBaseURL: player.bridgeBaseURL
                                    )
                                    .frame(width: 148, height: 148)
                                    Text(card.title)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(card.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .frame(width: 148, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                }
            } else if let tracks = shelf.tracks, !tracks.isEmpty {
                VStack(spacing: 4) {
                    ForEach(Array(tracks.prefix(6))) { track in
                        HStack(spacing: 12) {
                            Button {
                                player.playTrack(track, inQueue: tracks, openFullPlayer: true)
                            } label: {
                                HStack(spacing: 12) {
                                    ArtworkImageView(
                                        urlString: track.artworkUrl,
                                        cornerRadius: 8,
                                        bridgeBaseURL: player.bridgeBaseURL
                                    )
                                    .frame(width: 48, height: 48)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(track.title)
                                            .font(.body)
                                            .foregroundStyle(.primary)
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

                            let fav = library.isFavorite(track)
                            GlassCircleIconButton(
                                systemImage: fav ? "star.fill" : "star",
                                size: 34,
                                iconFont: .system(size: 13, weight: .semibold),
                                foreground: fav ? Color.accentColor : .secondary,
                                isActive: fav,
                                activeTint: Color.accentColor.opacity(0.18)
                            ) {
                                library.toggleFavorite(track)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 4)
                    }
                }
            }
        }
    }
}
