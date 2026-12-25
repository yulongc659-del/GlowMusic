import SwiftUI

/// 官方排行榜 / 歌单 / 专辑详情页，全部操作按钮均采用原生 iOS 26 Liquid Glass
struct CatalogDetailView: View {
    let card: CatalogCard
    @Environment(PlayerStore.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var detail: CatalogDetail?
    @State private var loadedKey: String = ""
    @State private var isLoading = false
    @State private var errorMessage: String?

    private var isRegularWidth: Bool {
        horizontalSizeClass == .regular
    }

    var body: some View {
        let activeDetail = detail ?? player.cachedCatalogDetail(for: card)
        ScrollView {
            VStack(spacing: 20) {
                headerSection(activeDetail: activeDetail)

                if isLoading && (activeDetail?.tracks.isEmpty ?? true) {
                    ProgressView("正在加载曲目列表...")
                        .padding(.top, 32)
                } else if let errorMessage, (activeDetail?.tracks.isEmpty ?? true) {
                    VStack(spacing: 14) {
                        Image(systemName: "wifi.exclamationmark")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        GlassCapsuleActionButton(title: "重新加载", systemImage: "arrow.clockwise") {
                            Task { await loadDetail(force: true) }
                        }
                    }
                    .padding(.top, 28)
                } else if let tracks = activeDetail?.tracks, !tracks.isEmpty {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                            trackRow(track: track, index: index, allTracks: tracks)
                        }
                    }
                    .padding(.horizontal, isRegularWidth ? 28 : 16)
                } else if loadedKey == card.compositeKey {
                    Text("该榜单暂未返回曲目")
                        .foregroundStyle(.secondary)
                        .padding(.top, 32)
                } else {
                    ProgressView("正在加载曲目列表...")
                        .padding(.top, 32)
                }
            }
            .frame(maxWidth: isRegularWidth ? 1040 : .infinity)
            .frame(maxWidth: .infinity)
            .padding(.bottom, 120)
        }
        .navigationTitle(card.title)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await loadDetail(force: true)
        }
        .task(id: card.compositeKey) {
            await loadDetail(force: false)
        }
    }

    @ViewBuilder
    private func headerSection(activeDetail: CatalogDetail?) -> some View {
        let artUrl = activeDetail?.artworkUrl.isEmpty == false ? (activeDetail?.artworkUrl ?? card.artworkUrl) : card.artworkUrl
        let titleText = activeDetail?.title.isEmpty == false ? (activeDetail?.title ?? card.title) : card.title
        let subtitleText = activeDetail?.subtitle.isEmpty == false ? (activeDetail?.subtitle ?? card.subtitle) : card.subtitle

        if isRegularWidth {
            HStack(alignment: .bottom, spacing: 28) {
                ArtworkImageView(
                    urlString: artUrl,
                    cornerRadius: 18,
                    bridgeBaseURL: player.bridgeBaseURL,
                    maxPixelSize: 800
                )
                .frame(width: 224, height: 224)
                .shadow(color: .black.opacity(0.22), radius: 22, y: 10)

                VStack(alignment: .leading, spacing: 10) {
                    Text(titleText)
                        .font(.largeTitle.bold())
                        .lineLimit(2)
                    Text(subtitleText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)

                    if let tracks = activeDetail?.tracks, !tracks.isEmpty {
                        GlassEffectContainer(spacing: 12) {
                            HStack(spacing: 12) {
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
                        .frame(maxWidth: 320)
                        .padding(.top, 8)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 6)
            }
            .padding(.horizontal, 28)
            .padding(.top, 18)
        } else {
            VStack(spacing: 14) {
                ArtworkImageView(
                    urlString: artUrl,
                    cornerRadius: 18,
                    bridgeBaseURL: player.bridgeBaseURL,
                    maxPixelSize: 640
                )
                .frame(width: 210, height: 210)
                .shadow(color: .black.opacity(0.22), radius: 20, y: 10)

                VStack(spacing: 4) {
                    Text(titleText)
                        .font(.title2.bold())
                        .multilineTextAlignment(.center)
                    Text(subtitleText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 24)

                if let tracks = activeDetail?.tracks, !tracks.isEmpty {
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
    }

    private func trackRow(track: TrackItem, index: Int, allTracks: [TrackItem]) -> some View {
        let isCurrent = player.currentTrack?.canonicalKey == track.canonicalKey
        let fav = player.isTrackFavorite(track)

        return HStack(spacing: 12) {
            Button {
                player.playTrack(track, inQueue: allTracks, at: index, openFullPlayer: true)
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
            .contextMenu {
                LocalLibraryAction(track: track)
                Button {
                    _ = player.toggleTrackFavorite(track)
                } label: {
                    Label(fav ? "取消喜欢" : "喜欢", systemImage: fav ? "star.slash" : "star.fill")
                }
                Button {
                    player.navigateToArtist(from: track)
                } label: {
                    Label("前往艺人", systemImage: "music.mic")
                }
                if !track.album.isEmpty {
                    Button {
                        player.navigateToAlbum(from: track)
                    } label: {
                        Label("前往专辑", systemImage: "square.stack")
                    }
                }
            }

            ListRowCircleIconButton(
                systemImage: fav ? "star.fill" : "star",
                size: 34,
                iconFont: .system(size: 14, weight: .semibold),
                foreground: fav ? Color.accentColor : .secondary,
                isActive: fav,
                activeTint: Color.accentColor.opacity(0.16)
            ) {
                _ = player.toggleTrackFavorite(track)
            }
        }
        .padding(.vertical, 6)
    }

    private func loadDetail(force: Bool) async {
        let key = card.compositeKey
        if !force {
            if loadedKey == key, let existing = detail, !existing.tracks.isEmpty {
                return
            }
            if let cached = player.cachedCatalogDetail(for: card), !cached.tracks.isEmpty {
                detail = cached
                loadedKey = key
                errorMessage = nil
                isLoading = false
                return
            }
        }
        let hadTracks = !(detail?.tracks.isEmpty ?? true)
        if !hadTracks {
            isLoading = true
        }
        errorMessage = nil
        do {
            let fetched = try await player.fetchCatalogDetail(
                backend: card.backend,
                kind: card.kind,
                id: card.id,
                title: card.title,
                forceRefresh: force
            )
            guard !Task.isCancelled else { return }
            detail = fetched
            loadedKey = key
        } catch {
            guard !Task.isCancelled else { return }
            if !hadTracks {
                errorMessage = "无法加载该榜单详情，请检查网络后重试。"
            }
        }
        isLoading = false
    }
}

/// 统一路由分发器：将 `CatalogCard` 自动分发至沉浸式艺人主页、沉浸式专辑详情页或通用歌单/榜单详情页
struct CatalogCardDestinationView: View {
    let card: CatalogCard

    var body: some View {
        let lowerKind = card.kind.lowercased()
        if lowerKind.contains("artist") {
            ArtistDetailView(
                backend: card.backend,
                artistId: card.id,
                artistName: card.title,
                initialArtworkUrl: card.artworkUrl
            )
        } else if lowerKind.contains("album") {
            AlbumDetailView(
                backend: card.backend,
                albumId: card.id,
                albumTitle: card.title,
                artistName: card.subtitle,
                initialArtworkUrl: card.artworkUrl
            )
        } else {
            CatalogDetailView(card: card)
        }
    }
}

/// 统一跨页路由分发器（供播放页「前往艺人 / 前往专辑」及详情页互跳使用）
struct CatalogRouteDestinationView: View {
    let target: CatalogRouteTarget

    var body: some View {
        switch target {
        case .artist(let backend, let id, let name, let artworkUrl):
            ArtistDetailView(
                backend: backend,
                artistId: id,
                artistName: name,
                initialArtworkUrl: artworkUrl
            )
        case .album(let backend, let id, let title, let artist, let artworkUrl):
            AlbumDetailView(
                backend: backend,
                albumId: id,
                albumTitle: title,
                artistName: artist,
                initialArtworkUrl: artworkUrl
            )
        case .artistAlbumGrid(let title, let artistName, let albums):
            ArtistAlbumGridView(
                sectionTitle: title,
                artistName: artistName,
                albums: albums
            )
        case .catalog(let card):
            CatalogCardDestinationView(card: card)
        }
    }
}
