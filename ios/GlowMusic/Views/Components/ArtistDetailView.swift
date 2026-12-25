import SwiftUI
import UIKit

/// 沉浸式艺人主页（对照原版设计：全出血顶部人物头图渐隐融入动态色底、i/播放/收藏圆钮、最新发布、歌曲排行、代表专辑、专辑、单曲与 EP）
struct ArtistDetailView: View {
    let backend: String
    let artistId: String
    let artistName: String
    let initialArtworkUrl: String

    @Environment(PlayerStore.self) private var player
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var profile: ArtistProfile?
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?
    @State private var themeColor: Color = Color(red: 0.34, green: 0.22, blue: 0.14)
    @State private var hasInitializedTheme: Bool = false
    @State private var showBioSheet: Bool = false
    @State private var songsRouteID = UUID()
    @State private var isArtistStarred: Bool = false

    private var isRegularWidth: Bool { horizontalSizeClass == .regular }
    private var horizontalPad: CGFloat { isRegularWidth ? 32 : 20 }

    private var favoriteArtistStorageKey: String {
        "glowmusic.starredArtist.\(backend).\(artistId.isEmpty ? artistName.lowercased() : artistId)"
    }

    private var activeProfile: ArtistProfile? {
        profile ?? player.cachedArtistProfile(backend: backend, id: artistId, name: artistName)
    }

    private var displayName: String {
        let n = activeProfile?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return n.isEmpty ? artistName : n
    }

    private var displayArtworkUrl: String {
        let p = activeProfile?.artworkUrl.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return p.isEmpty ? initialArtworkUrl : p
    }

    var body: some View {
        ZStack {
            // 温润连贯的动态主色背景（与原版一致：保持饱满温暖的主题色，不发黑死暗）
            LinearGradient(
                stops: [
                    .init(color: themeColor, location: 0.0),
                    .init(color: themeColor.opacity(0.92), location: 0.55),
                    .init(color: themeColor.opacity(0.76), location: 0.85),
                    .init(color: Color.black.opacity(0.86), location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .background(themeColor)
            .ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    heroHeader

                    if isLoading && activeProfile == nil {
                        ProgressView("正在加载艺人资料…")
                            .tint(.white)
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(maxWidth: .infinity)
                            .padding(.top, 24)
                    } else if let errorMessage, activeProfile == nil {
                        VStack(spacing: 14) {
                            Image(systemName: "person.crop.circle.badge.exclamationmark")
                                .font(.largeTitle)
                                .foregroundStyle(.white.opacity(0.7))
                            Text(errorMessage)
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.75))
                                .multilineTextAlignment(.center)
                            GlassCapsuleActionButton(title: "重新加载", systemImage: "arrow.clockwise", foreground: .white) {
                                Task { await loadProfile(force: true) }
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 24)
                    } else if let p = activeProfile {
                        if let latest = p.latestRelease {
                            latestReleaseCard(latest)
                        }

                        if !p.topSongs.isEmpty {
                            topSongsSection(p.topSongs)
                        }

                        if !p.essentialAlbums.isEmpty {
                            essentialAlbumsSection(p.essentialAlbums)
                        }

                        if !p.albums.isEmpty {
                            horizontalAlbumShelf(title: "专辑", items: p.albums)
                        }

                        if !p.singlesAndEPs.isEmpty {
                            horizontalAlbumShelf(title: "单曲与 EP", items: p.singlesAndEPs)
                        }
                    }
                }
                .frame(maxWidth: isRegularWidth ? 980 : .infinity, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.bottom, 130)
            }
            .ignoresSafeArea(edges: .top)
        }
        // 严禁在 NavigationStack 子页使用 .preferredColorScheme(.dark)，避免退出返回浅色主页时全屏卡黑
        .toolbarColorScheme(.dark, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .sheet(isPresented: $showBioSheet) {
            if let p = activeProfile {
                ArtistBioSheetView(profile: p, themeColor: themeColor)
                    .environment(player)
                    .preferredColorScheme(.dark)
            }
        }
        .onAppear {
            if !hasInitializedTheme, let palColor = player.albumPalette.colors.first {
                themeColor = palColor
                hasInitializedTheme = true
            }
        }
        .task(id: "\(backend)|\(artistId)|\(artistName)") {
            isArtistStarred = UserDefaults.standard.bool(forKey: favoriteArtistStorageKey)
            await loadProfile(force: false)
        }
        .task(id: displayArtworkUrl) {
            await updateThemeColor(from: displayArtworkUrl)
        }
    }

    // MARK: - 顶部全出血人物头图（带真实底部透明羽化遮罩，无缝消融融入主题色底）

    private var heroHeader: some View {
        let heroHeight: CGFloat = isRegularWidth ? 500 : 486
        return ZStack(alignment: .bottom) {
            // 人物头图本身使用垂直 alpha 羽化遮罩，底部完全透明消融到下层 themeColor，彻底消除硬切边线
            ArtworkImageView(
                urlString: displayArtworkUrl,
                cornerRadius: 0,
                bridgeBaseURL: player.bridgeBaseURL,
                maxPixelSize: 900
            )
            .frame(maxWidth: .infinity)
            .frame(height: heroHeight)
            .clipped()
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0.0),
                        .init(color: .black, location: 0.50),
                        .init(color: .black.opacity(0.75), location: 0.66),
                        .init(color: .black.opacity(0.28), location: 0.82),
                        .init(color: .clear, location: 0.96),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .allowsHitTesting(false)

            // 艺人名与三联圆钮舒展居于羽化柔雾区下方
            VStack(spacing: 18) {
                Text(displayName)
                    .font(.system(size: isRegularWidth ? 42 : 35, weight: .bold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .shadow(color: .black.opacity(0.28), radius: 12, y: 3)
                    .padding(.horizontal, 24)

                HStack(spacing: 24) {
                    // 简介按钮 i（简洁哑光普通圆钮，对齐原版）
                    Button {
                        showBioSheet = true
                    } label: {
                        Image(systemName: "info")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 46, height: 46)
                            .background(Circle().fill(Color.white.opacity(0.14)))
                    }
                    .buttonStyle(AppleMusicPressScaleStyle())
                    .opacity((activeProfile?.hasBioInfo ?? false) ? 1.0 : 0.45)
                    .disabled(!(activeProfile?.hasBioInfo ?? false))
                    .accessibilityLabel("查看艺人简介")

                    // 大号白色主播放按钮
                    Button {
                        if let tracks = activeProfile?.topSongs, !tracks.isEmpty {
                            player.playTrack(tracks[0], inQueue: tracks, openFullPlayer: true)
                        }
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.system(size: 26, weight: .bold))
                            .foregroundStyle(themeColor.opacity(0.95))
                            .offset(x: 2)
                            .frame(width: 66, height: 66)
                            .background(Circle().fill(Color.white))
                            .shadow(color: .black.opacity(0.24), radius: 14, y: 6)
                    }
                    .buttonStyle(AppleMusicPressScaleStyle())
                    .disabled(activeProfile?.topSongs.isEmpty ?? true)
                    .accessibilityLabel("播放艺人热门歌曲")

                    // 收藏艺人星标按钮（简洁哑光普通圆钮，对齐原版）
                    Button {
                        isArtistStarred.toggle()
                        UserDefaults.standard.set(isArtistStarred, forKey: favoriteArtistStorageKey)
                        HapticsManager.shared.favoriteToggled(isActive: isArtistStarred)
                    } label: {
                        Image(systemName: isArtistStarred ? "star.fill" : "star")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(isArtistStarred ? Color.yellow : .white)
                            .frame(width: 46, height: 46)
                            .background(Circle().fill(Color.white.opacity(0.14)))
                    }
                    .buttonStyle(AppleMusicPressScaleStyle())
                    .accessibilityLabel(isArtistStarred ? "取消收藏艺人" : "收藏艺人")
                }
            }
            .padding(.bottom, 6)
        }
    }

    // MARK: - 最新发布卡片（图 2）

    private func latestReleaseCard(_ album: CatalogCard) -> some View {
        NavigationLink(value: CatalogRouteTarget.album(
            backend: album.backend,
            id: album.id,
            title: album.title,
            artist: displayName,
            artworkUrl: album.artworkUrl
        )) {
            HStack(spacing: 14) {
                ArtworkImageView(
                    urlString: album.artworkUrl,
                    cornerRadius: 12,
                    bridgeBaseURL: player.bridgeBaseURL,
                    maxPixelSize: 360
                )
                .frame(width: 88, height: 88)
                .shadow(color: .black.opacity(0.26), radius: 8, y: 4)

                VStack(alignment: .leading, spacing: 4) {
                    if let date = album.releaseDate ?? album.releaseYear, !date.isEmpty {
                        Text(date)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.68))
                    } else {
                        Text("最新发布")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.68))
                    }
                    Text(album.title)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    if let cnt = album.trackCount, cnt > 0 {
                        Text("\(cnt) 首歌曲")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.68))
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Color.white.opacity(0.14)))
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color.white.opacity(0.10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .stroke(Color.white.opacity(0.16), lineWidth: 0.7)
                    )
            )
            .padding(.horizontal, horizontalPad)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 歌曲排行（图 2 & 图 3）

    private func topSongsSection(_ songs: [TrackItem]) -> some View {
        let previewSongs = Array(songs.prefix(isRegularWidth ? 8 : 5))
        return VStack(alignment: .leading, spacing: 12) {
            NavigationLink(value: ArtistSongsRoute(id: songsRouteID, artistName: activeProfile?.name ?? artistName, tracks: songs, theme: themeColor)) {
                HStack(spacing: 4) {
                    Text("歌曲排行")
                        .font(.title2.bold())
                        .foregroundStyle(.white)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.white.opacity(0.58))
                    Spacer()
                }
                .padding(.horizontal, horizontalPad)
            }
            .buttonStyle(.plain)

            VStack(spacing: 0) {
                ForEach(Array(previewSongs.enumerated()), id: \.offset) { idx, track in
                    artistSongRow(track: track, index: idx, allTracks: songs)
                    if idx < previewSongs.count - 1 {
                        Divider()
                            .overlay(Color.white.opacity(0.12))
                            .padding(.leading, horizontalPad + 64)
                            .padding(.trailing, horizontalPad)
                    }
                }
            }
        }
    }

    private func cleanTrackSubtitle(_ track: TrackItem) -> String {
        let raw = track.album.trimmingCharacters(in: .whitespacesAndNewlines)
        let isNoisyPromo = raw.isEmpty
            || raw.contains("勋章")
            || raw.contains("上线")
            || raw.contains("主题曲")
            || raw.contains("国语版")
            || raw.contains("叫一个")
        return isNoisyPromo ? track.artist : raw
    }

    private func artistSongRow(track: TrackItem, index: Int, allTracks: [TrackItem]) -> some View {
        let isCurrent = player.currentTrack?.canonicalKey == track.canonicalKey
        let liked = player.isTrackFavorite(track)

        return HStack(spacing: 12) {
            Button {
                player.playTrack(track, inQueue: allTracks, at: index, openFullPlayer: true)
            } label: {
                HStack(spacing: 12) {
                    ArtworkImageView(
                        urlString: track.artworkUrl,
                        cornerRadius: 8,
                        bridgeBaseURL: player.bridgeBaseURL,
                        maxPixelSize: 200
                    )
                    .frame(width: 48, height: 48)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.title)
                            .font(.body.weight(isCurrent ? .semibold : .medium))
                            .foregroundStyle(isCurrent ? Color.accentColor : .white)
                            .lineLimit(1)
                        Text(cleanTrackSubtitle(track))
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.64))
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                LocalLibraryAction(track: track)
                Button {
                    _ = player.toggleTrackFavorite(track)
                } label: {
                    Label(liked ? "取消喜欢" : "喜欢", systemImage: liked ? "star.slash" : "star.fill")
                }
                if !track.album.isEmpty {
                    Button {
                        player.navigateToAlbum(from: track)
                    } label: {
                        Label("前往专辑", systemImage: "square.stack")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.72))
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, horizontalPad)
        .padding(.vertical, 9)
    }

    // MARK: - 代表专辑（图 3）

    private func essentialAlbumsSection(_ albums: [CatalogCard]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("代表专辑")
                .font(.title2.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, horizontalPad)

            VStack(spacing: 0) {
                ForEach(Array(albums.enumerated()), id: \.element.compositeKey) { idx, album in
                    NavigationLink(value: CatalogRouteTarget.album(
                        backend: album.backend,
                        id: album.id,
                        title: album.title,
                        artist: displayName,
                        artworkUrl: album.artworkUrl
                    )) {
                        HStack(spacing: 16) {
                            ArtworkImageView(
                                urlString: album.artworkUrl,
                                cornerRadius: 12,
                                bridgeBaseURL: player.bridgeBaseURL,
                                maxPixelSize: 320
                            )
                            .frame(width: 84, height: 84)
                            .shadow(color: .black.opacity(0.25), radius: 8, y: 4)

                            VStack(alignment: .leading, spacing: 4) {
                                Text(album.title)
                                    .font(.headline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(2)
                                if let year = album.releaseYear, !year.isEmpty {
                                    Text("\(year)年")
                                        .font(.subheadline)
                                        .foregroundStyle(.white.opacity(0.64))
                                } else if let count = album.trackCount, count > 0 {
                                    Text("\(count) 首歌曲")
                                        .font(.subheadline)
                                        .foregroundStyle(.white.opacity(0.64))
                                }
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.45))
                        }
                        .padding(.horizontal, horizontalPad)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if idx < albums.count - 1 {
                        Divider()
                            .overlay(Color.white.opacity(0.12))
                            .padding(.leading, horizontalPad + 100)
                            .padding(.trailing, horizontalPad)
                    }
                }
            }
        }
    }

    // MARK: - 专辑 / 单曲与 EP 横向卡片栏（纯值驱动路由，彻底避免与 NavigationStack(path:) 冲突导致点开专辑跳回）

    private func horizontalAlbumShelf(title: String, items: [CatalogCard]) -> some View {
        let cardSide: CGFloat = isRegularWidth ? 182 : 158
        return VStack(alignment: .leading, spacing: 14) {
            NavigationLink(value: CatalogRouteTarget.artistAlbumGrid(
                title: title,
                artistName: displayName,
                albums: items
            )) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.title2.bold())
                        .foregroundStyle(.white)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.white.opacity(0.62))
                    Spacer()
                }
                .padding(.horizontal, horizontalPad)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(items) { album in
                        NavigationLink(value: CatalogRouteTarget.album(
                            backend: album.backend,
                            id: album.id,
                            title: album.title,
                            artist: displayName,
                            artworkUrl: album.artworkUrl
                        )) {
                            VStack(alignment: .leading, spacing: 7) {
                                ArtworkImageView(
                                    urlString: album.artworkUrl,
                                    cornerRadius: 12,
                                    bridgeBaseURL: player.bridgeBaseURL,
                                    maxPixelSize: 400
                                )
                                .frame(width: cardSide, height: cardSide)
                                .shadow(color: .black.opacity(0.24), radius: 8, y: 4)

                                Text(album.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)

                                if let year = album.releaseYear, !year.isEmpty {
                                    Text("\(year)年")
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.64))
                                        .lineLimit(1)
                                }
                            }
                            .frame(width: cardSide, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, horizontalPad)
            }
        }
    }

    // MARK: - Data & Palette Loading

    private func loadProfile(force: Bool) async {
        let expectedIdentity = "\(backend)|\(artistId)|\(artistName)"
        if !force, let cached = player.cachedArtistProfile(backend: backend, id: artistId, name: artistName) {
            profile = cached
            triggerBackgroundEnrichment(for: cached, expectedIdentity: expectedIdentity)
            return
        }
        isLoading = true
        errorMessage = nil
        do {
            // 直接拉取主平台艺人正文，绝不在正文返回前阻塞等待封面取色或外部流派补全
            let fetched = try await player.fetchArtistProfile(
                backend: backend,
                id: artistId,
                nameHint: artistName,
                forceRefresh: force
            )
            guard !Task.isCancelled, "\(backend)|\(artistId)|\(artistName)" == expectedIdentity else { return }
            profile = fetched
            isLoading = false
            triggerBackgroundEnrichment(for: fetched, expectedIdentity: expectedIdentity)
        } catch {
            guard !Task.isCancelled else { return }
            // 强制刷新失败时保留已展示的旧资料，仅在尚无可用资料时显示错误重试页
            if activeProfile == nil {
                errorMessage = error.localizedDescription
            }
            isLoading = false
        }
    }

    private func triggerBackgroundEnrichment(for base: ArtistProfile, expectedIdentity: String) {
        guard base.backend.lowercased() != "itunes", (base.genre == nil || base.artworkUrl.isEmpty) else {
            return
        }
        Task {
            if let enriched = await player.enrichArtistProfileIfNeeded(base, idHint: artistId, nameHint: artistName) {
                guard !Task.isCancelled, "\(backend)|\(artistId)|\(artistName)" == expectedIdentity else { return }
                profile = enriched
            }
        }
    }

    private func updateThemeColor(from url: String) async {
        let target = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        let res = await ArtworkCacheActor.shared.loadArtwork(
            urlString: target,
            bridgeBaseURL: player.bridgeBaseURL,
            includeDataUrl: false,
            maxPixelSize: 320,
            includePalette: true
        )
        guard !Task.isCancelled, displayArtworkUrl.trimmingCharacters(in: .whitespacesAndNewlines) == target else { return }
        if let first = res.palette.colors.first {
            withAnimation(.easeInOut(duration: 0.4)) {
                themeColor = first
            }
        }
    }
}

// MARK: - 艺人简介弹窗（图 5）

struct ArtistBioSheetView: View {
    let profile: ArtistProfile
    let themeColor: Color

    @Environment(PlayerStore.self) private var player
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .topLeading) {
            LinearGradient(
                colors: [themeColor.opacity(0.95), themeColor.opacity(0.84), Color.black.opacity(0.94)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ZStack(alignment: .bottomLeading) {
                        ArtworkImageView(
                            urlString: profile.artworkUrl,
                            cornerRadius: 0,
                            bridgeBaseURL: player.bridgeBaseURL,
                            maxPixelSize: 900
                        )
                        .frame(height: 380)
                        .frame(maxWidth: .infinity)
                        .clipped()
                        .mask(
                            LinearGradient(
                                stops: [
                                    .init(color: .black, location: 0.0),
                                    .init(color: .black, location: 0.52),
                                    .init(color: .black.opacity(0.65), location: 0.72),
                                    .init(color: .clear, location: 0.96),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )

                        Text(profile.name)
                            .font(.system(size: 32, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 22)
                            .padding(.bottom, 10)
                    }

                    // 元信息栏（来自 / 出生日期 / 类型）
                    let hasMeta = !(profile.originPlace ?? "").isEmpty
                        || !(profile.birthDate ?? "").isEmpty
                        || !(profile.genre ?? "").isEmpty
                    if hasMeta {
                        LazyVGrid(
                            columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
                            alignment: .leading,
                            spacing: 16
                        ) {
                            if let place = profile.originPlace, !place.isEmpty {
                                metaField(label: "来自", value: place)
                            }
                            if let birth = profile.birthDate, !birth.isEmpty {
                                metaField(label: "出生日期", value: birth)
                            }
                            if let genre = profile.genre, !genre.isEmpty {
                                metaField(label: "类型", value: genre)
                            }
                        }
                        .padding(.horizontal, 22)
                    }

                    if let bio = profile.biography?.trimmingCharacters(in: .whitespacesAndNewlines), !bio.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("简介")
                                .font(.title3.bold())
                                .foregroundStyle(.white)
                            Text(bio)
                                .font(.body)
                                .lineSpacing(6)
                                .foregroundStyle(.white.opacity(0.88))
                        }
                        .padding(.horizontal, 22)
                    }
                }
                .padding(.bottom, 44)
            }
            .ignoresSafeArea(edges: .top)

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(Color.black.opacity(0.28)))
            }
            .buttonStyle(.plain)
            .glassEffect(.clear.interactive(), in: .circle)
            .padding(.top, 16)
            .padding(.leading, 18)
            .accessibilityLabel("关闭艺人简介")
        }
    }

    private func metaField(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.60))
            Text(value)
                .font(.headline.weight(.medium))
                .foregroundStyle(.white)
        }
    }
}

// MARK: - 艺人全部热门歌曲页

private struct ArtistAllSongsView: View {
    let artistName: String
    let tracks: [TrackItem]
    let themeColor: Color

    @Environment(PlayerStore.self) private var player

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [themeColor.opacity(0.92), Color.black.opacity(0.94)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                        let isCurrent = player.currentTrack?.canonicalKey == track.canonicalKey
                        let liked = player.isTrackFavorite(track)
                        HStack(spacing: 12) {
                            Button {
                                player.playTrack(track, inQueue: tracks, at: index, openFullPlayer: true)
                            } label: {
                                HStack(spacing: 12) {
                                    Text("\(index + 1)")
                                        .font(.subheadline.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(isCurrent ? Color.accentColor : .white.opacity(0.55))
                                        .frame(width: 24)
                                    ArtworkImageView(urlString: track.artworkUrl, cornerRadius: 8, bridgeBaseURL: player.bridgeBaseURL)
                                        .frame(width: 48, height: 48)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(track.title)
                                            .font(.body.weight(isCurrent ? .semibold : .regular))
                                            .foregroundStyle(isCurrent ? Color.accentColor : .white)
                                            .lineLimit(1)
                                        Text(track.album.isEmpty ? track.artist : track.album)
                                            .font(.caption)
                                            .foregroundStyle(.white.opacity(0.62))
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            LocalLibraryAction(track: track, compact: true)
                            Button {
                                _ = player.toggleTrackFavorite(track)
                            } label: {
                                Image(systemName: liked ? "star.fill" : "star")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(liked ? Color.accentColor : .white.opacity(0.55))
                                    .frame(width: 34, height: 34)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 6)
                    }
                }
                .padding(.top, 10)
                .padding(.bottom, 120)
            }
        }
        .navigationTitle("\(artistName) · 歌曲排行")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
    }
}

// MARK: - 艺人「专辑 / 单曲与 EP」双列全集网格页（点击 > 进入，跟随系统主题，纯值驱动防栈错乱）

struct ArtistAlbumGridView: View {
    let sectionTitle: String
    let artistName: String
    let albums: [CatalogCard]

    @Environment(PlayerStore.self) private var player
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var isRegularWidth: Bool { horizontalSizeClass == .regular }
    private var horizontalPad: CGFloat { isRegularWidth ? 28 : 18 }

    private var gridColumns: [GridItem] {
        if isRegularWidth {
            return [GridItem(.adaptive(minimum: 170, maximum: 220), spacing: 20)]
        }
        return [
            GridItem(.flexible(), spacing: 16),
            GridItem(.flexible(), spacing: 16),
        ]
    }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: gridColumns, spacing: 22) {
                ForEach(albums) { album in
                    NavigationLink(value: CatalogRouteTarget.album(
                        backend: album.backend,
                        id: album.id,
                        title: album.title,
                        artist: artistName,
                        artworkUrl: album.artworkUrl
                    )) {
                        VStack(alignment: .leading, spacing: 7) {
                            ArtworkImageView(
                                urlString: album.artworkUrl,
                                cornerRadius: 12,
                                bridgeBaseURL: player.bridgeBaseURL,
                                maxPixelSize: 480
                            )
                            .aspectRatio(1, contentMode: .fit)
                            .shadow(color: .black.opacity(0.14), radius: 8, y: 4)

                            Text(album.title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            if let year = album.releaseYear, !year.isEmpty {
                                Text("\(year)年")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.lift)
                }
            }
            .padding(.horizontal, horizontalPad)
            .padding(.top, 12)
            .padding(.bottom, 130)
        }
        .navigationTitle(sectionTitle)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// 使用每次导航的独立标识，避免栈内嵌套不同艺人时读取到外层艺人的数据。
private struct ArtistSongsRoute: Hashable {
    let id: UUID
    let artistName: String
    let tracks: [TrackItem]
    let theme: Color
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

extension View {
    func navigationDestinationForArtistSongs() -> some View {
        navigationDestination(for: ArtistSongsRoute.self) { route in
            ArtistAllSongsView(artistName: route.artistName, tracks: route.tracks, themeColor: route.theme)
        }
    }
}
