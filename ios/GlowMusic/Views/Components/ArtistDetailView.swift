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
    @State private var themeColor: Color = Color(red: 0.24, green: 0.16, blue: 0.12)
    @State private var showBioSheet: Bool = false
    @State private var showAllTopSongs: Bool = false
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
            // 动态提取的沉浸深色主题底色
            LinearGradient(
                colors: [
                    themeColor.opacity(0.95),
                    themeColor.opacity(0.86),
                    Color.black.opacity(0.92),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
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
        .preferredColorScheme(.dark)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .sheet(isPresented: $showBioSheet) {
            if let p = activeProfile {
                ArtistBioSheetView(profile: p, themeColor: themeColor)
                    .environment(player)
                    .preferredColorScheme(.dark)
            }
        }
        .navigationDestination(isPresented: $showAllTopSongs) {
            if let p = activeProfile {
                ArtistAllSongsView(
                    artistName: p.name,
                    tracks: p.topSongs,
                    themeColor: themeColor
                )
            }
        }
        .task(id: "\(backend)|\(artistId)|\(artistName)") {
            isArtistStarred = UserDefaults.standard.bool(forKey: favoriteArtistStorageKey)
            await loadProfile(force: false)
        }
    }

    // MARK: - 顶部全出血人物头图 + 艺人名 + i / 播放 / ☆ 三联圆钮

    private var heroHeader: some View {
        let heroHeight: CGFloat = isRegularWidth ? 440 : 410
        return ZStack(alignment: .bottom) {
            // 头图铺满顶部区域
            GeometryReader { geo in
                let minY = geo.frame(in: .named("scroll")).minY
                let stretch = max(0, minY)
                ArtworkImageView(
                    urlString: displayArtworkUrl,
                    cornerRadius: 0,
                    bridgeBaseURL: player.bridgeBaseURL,
                    maxPixelSize: 900
                )
                .frame(width: geo.size.width, height: heroHeight + stretch)
                .clipped()
                .offset(y: -stretch)
            }
            .frame(height: heroHeight)

            // 底部柔和羽化融入主色底，避免生硬切线
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: themeColor.opacity(0.18), location: 0.45),
                    .init(color: themeColor.opacity(0.78), location: 0.78),
                    .init(color: themeColor.opacity(0.98), location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: heroHeight)
            .allowsHitTesting(false)

            // 艺人名与三联圆钮
            VStack(spacing: 16) {
                Text(displayName)
                    .font(.system(size: isRegularWidth ? 42 : 34, weight: .bold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .shadow(color: .black.opacity(0.35), radius: 10, y: 3)
                    .padding(.horizontal, 24)

                HStack(spacing: 22) {
                    // 简介按钮 i
                    Button {
                        showBioSheet = true
                    } label: {
                        Image(systemName: "info")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 46, height: 46)
                            .background(Circle().fill(Color.white.opacity(0.18)))
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.clear.interactive(), in: .circle)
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
                            .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
                    }
                    .buttonStyle(AppleMusicPressScaleStyle())
                    .disabled(activeProfile?.topSongs.isEmpty ?? true)
                    .accessibilityLabel("播放艺人热门歌曲")

                    // 收藏艺人星标按钮
                    Button {
                        isArtistStarred.toggle()
                        UserDefaults.standard.set(isArtistStarred, forKey: favoriteArtistStorageKey)
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    } label: {
                        Image(systemName: isArtistStarred ? "star.fill" : "star")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(isArtistStarred ? Color.yellow : .white)
                            .frame(width: 46, height: 46)
                            .background(Circle().fill(Color.white.opacity(0.18)))
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.clear.interactive(), in: .circle)
                    .accessibilityLabel(isArtistStarred ? "取消收藏艺人" : "收藏艺人")
                }
            }
            .padding(.bottom, 16)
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
            Button {
                showAllTopSongs = true
            } label: {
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
                ForEach(Array(previewSongs.enumerated()), id: \.element.canonicalKey) { idx, track in
                    artistSongRow(track: track, allTracks: songs)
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

    private func artistSongRow(track: TrackItem, allTracks: [TrackItem]) -> some View {
        let isCurrent = player.currentTrack?.canonicalKey == track.canonicalKey
        let liked = player.isTrackFavorite(track)

        return HStack(spacing: 12) {
            Button {
                player.playTrack(track, inQueue: allTracks, openFullPlayer: true)
            } label: {
                HStack(spacing: 12) {
                    ArtworkImageView(
                        urlString: track.artworkUrl,
                        cornerRadius: 8,
                        bridgeBaseURL: player.bridgeBaseURL,
                        maxPixelSize: 200
                    )
                    .frame(width: 50, height: 50)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.title)
                            .font(.body.weight(isCurrent ? .semibold : .medium))
                            .foregroundStyle(isCurrent ? Color.accentColor : .white)
                            .lineLimit(1)
                        Text(track.album.isEmpty ? track.artist : track.album)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.62))
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                Button {
                    _ = player.toggleTrackFavorite(track)
                } label: {
                    Label(liked ? "取消喜欢" : "喜爱歌曲", systemImage: liked ? "star.slash" : "star.fill")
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
        .padding(.vertical, 8)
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

    // MARK: - 专辑 / 单曲与 EP 横向卡片栏（图 4）

    private func horizontalAlbumShelf(title: String, items: [CatalogCard]) -> some View {
        let cardSide: CGFloat = isRegularWidth ? 182 : 158
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.title2.bold())
                    .foregroundStyle(.white)
                Image(systemName: "chevron.right")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white.opacity(0.55))
                Spacer()
            }
            .padding(.horizontal, horizontalPad)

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
        if !force, let cached = player.cachedArtistProfile(backend: backend, id: artistId, name: artistName) {
            profile = cached
            await updateThemeColor(from: cached.artworkUrl)
            return
        }
        isLoading = true
        errorMessage = nil
        if !initialArtworkUrl.isEmpty {
            await updateThemeColor(from: initialArtworkUrl)
        }
        do {
            let fetched = try await player.fetchArtistProfile(
                backend: backend,
                id: artistId,
                nameHint: artistName,
                forceRefresh: force
            )
            profile = fetched
            isLoading = false
            await updateThemeColor(from: fetched.artworkUrl)
        } catch {
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }

    private func updateThemeColor(from url: String) async {
        guard !url.isEmpty else { return }
        let res = await ArtworkCacheActor.shared.loadArtwork(
            urlString: url,
            bridgeBaseURL: player.bridgeBaseURL,
            includeDataUrl: false,
            maxPixelSize: 320,
            includePalette: true
        )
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
                        .frame(height: 360)
                        .frame(maxWidth: .infinity)
                        .clipped()

                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(color: themeColor.opacity(0.65), location: 0.72),
                                .init(color: themeColor.opacity(0.98), location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 360)

                        Text(profile.name)
                            .font(.system(size: 32, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 22)
                            .padding(.bottom, 12)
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
                    ForEach(Array(tracks.enumerated()), id: \.element.canonicalKey) { index, track in
                        let isCurrent = player.currentTrack?.canonicalKey == track.canonicalKey
                        let liked = player.isTrackFavorite(track)
                        HStack(spacing: 12) {
                            Button {
                                player.playTrack(track, inQueue: tracks, openFullPlayer: true)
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
        .preferredColorScheme(.dark)
    }
}
