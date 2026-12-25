import SwiftUI

/// 主页：大标题 + 最近播放 + 多平台精选推荐（网易云 / QQ 音乐 / 酷狗）
struct HomeView: View {
    var isSelectedTab: Bool = true
    @Environment(PlayerStore.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var navPath = NavigationPath()

    private var isRegularWidth: Bool {
        horizontalSizeClass == .regular && verticalSizeClass == .regular
    }

    private var horizontalPad: CGFloat {
        isRegularWidth ? 28 : 16
    }

    private var regularTrackColumns: [GridItem] {
        [
            GridItem(.flexible(), spacing: 20),
            GridItem(.flexible(), spacing: 20),
        ]
    }

    var body: some View {
        NavigationStack(path: $navPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    // iPhone 紧凑宽保留内容区顶部大标题；iPad 宽屏将大标题直接放入顶栏与左侧收起侧边栏按钮齐平，内容整体上移
                    if !isRegularWidth {
                        Text("主页")
                            .font(.system(size: 34, weight: .bold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, horizontalPad)
                            .padding(.top, 6)
                    }

                    if !library.recent.isEmpty {
                        recentPlaysSection
                    }

                    curatedCatalogSection
                }
                .padding(.top, isRegularWidth ? 10 : 0)
                .padding(.bottom, 130)
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(isRegularWidth ? .visible : .hidden, for: .navigationBar)
            .toolbar {
                if isRegularWidth {
                    ToolbarItem(placement: .topBarLeading) {
                        Text("主页")
                            .font(.system(size: 32, weight: .bold))
                            .foregroundStyle(.primary)
                            .fixedSize()
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
            }
            .navigationDestinationForArtistSongs()
            .navigationDestination(for: CatalogCard.self) { card in
                CatalogCardDestinationView(card: card)
            }
            .navigationDestination(for: CatalogRouteTarget.self) { target in
                CatalogRouteDestinationView(target: target)
            }
            .refreshable {
                await player.bootstrap()
            }
        }
        .onChange(of: player.pendingRouteTarget, initial: true) { _, target in
            consumePendingRouteIfActive(target)
        }
        .onChange(of: isSelectedTab) { _, selected in
            if selected { consumePendingRouteIfActive(player.pendingRouteTarget) }
        }
    }

    private func consumePendingRouteIfActive(_ target: CatalogRouteTarget?) {
        guard isSelectedTab, let target, player.pendingRouteTarget == target else { return }
        player.pendingRouteTarget = nil
        navPath.append(target)
    }

    // MARK: - 最近播放

    private var recentPlaysSection: some View {
        let cardSide: CGFloat = isRegularWidth ? 164 : 136
        return VStack(alignment: .leading, spacing: 12) {
            Text("最近播放")
                .font(.title3.bold())
                .padding(.horizontal, horizontalPad)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: isRegularWidth ? 18 : 14) {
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
                                .frame(width: cardSide, height: cardSide)
                                Text(track.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(track.artist)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(width: cardSide, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.lift)
                    }
                }
                .padding(.horizontal, horizontalPad)
            }
        }
    }

    // MARK: - 精选推荐（网易云 / QQ 音乐 / 酷狗）

    private var curatedCatalogSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                Text("为你推荐")
                    .font(.title3.bold())
                    .padding(.horizontal, horizontalPad)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        GlassFilterChip(title: "网易云", isSelected: player.catalogBackend == "netease") {
                            player.switchHomeCatalogBackend("netease")
                        }
                        GlassFilterChip(title: "QQ 音乐", isSelected: player.catalogBackend == "qq") {
                            player.switchHomeCatalogBackend("qq")
                        }
                        GlassFilterChip(title: "酷狗", isSelected: player.catalogBackend == "kugou") {
                            player.switchHomeCatalogBackend("kugou")
                        }
                    }
                    .padding(.horizontal, horizontalPad)
                    .padding(.vertical, 2)
                }
                .scrollClipDisabled()
            }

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
        let cardSide: CGFloat = isRegularWidth ? 176 : 148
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
            .padding(.horizontal, horizontalPad)

            if let items = shelf.items, !items.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: isRegularWidth ? 18 : 14) {
                        ForEach(items) { card in
                            NavigationLink(value: card) {
                                VStack(alignment: .leading, spacing: 7) {
                                    ArtworkImageView(
                                        urlString: card.artworkUrl,
                                        cornerRadius: 12,
                                        bridgeBaseURL: player.bridgeBaseURL
                                    )
                                    .frame(width: cardSide, height: cardSide)
                                    Text(card.title)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(card.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .frame(width: cardSide, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                            .hoverEffect(.lift)
                        }
                    }
                    .padding(.horizontal, horizontalPad)
                }
            } else if let tracks = shelf.tracks, !tracks.isEmpty {
                if isRegularWidth {
                    LazyVGrid(columns: regularTrackColumns, spacing: 8) {
                        ForEach(tracks.prefix(8).indices, id: \.self) { index in
                            homeTrackRow(track: tracks[index], queue: tracks, index: index)
                        }
                    }
                    .padding(.horizontal, horizontalPad)
                } else {
                    VStack(spacing: 4) {
                        ForEach(tracks.prefix(6).indices, id: \.self) { index in
                            homeTrackRow(track: tracks[index], queue: tracks, index: index)
                                .padding(.horizontal, horizontalPad)
                        }
                    }
                }
            }
        }
    }

    private func homeTrackRow(track: TrackItem, queue: [TrackItem], index: Int) -> some View {
        HStack(spacing: 12) {
            Button {
                player.playTrack(track, inQueue: queue, at: index, openFullPlayer: true)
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

            LocalLibraryAction(track: track, compact: true)
            let fav = player.isTrackFavorite(track)
            ListRowCircleIconButton(
                systemImage: fav ? "star.fill" : "star",
                size: 34,
                iconFont: .system(size: 13, weight: .semibold),
                foreground: fav ? Color.accentColor : .secondary,
                isActive: fav,
                activeTint: Color.accentColor.opacity(0.16)
            ) {
                _ = player.toggleTrackFavorite(track)
            }
        }
        .padding(.vertical, 4)
    }
}
