import SwiftUI

/// 沉浸式专辑详情页（对照图 6：封面动态取色深底、居中大封面、可点艺人名、流派·年份·无损标、随机/白底播放/+ 按钮、支持多碟曲号的列表）
struct AlbumDetailView: View {
    let backend: String
    let albumId: String
    let albumTitle: String
    let artistName: String
    let initialArtworkUrl: String

    @Environment(PlayerStore.self) private var player
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var profile: AlbumProfile?
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?
    @State private var themeColor: Color = Color(red: 0.20, green: 0.14, blue: 0.12)
    @State private var hasInitializedTheme: Bool = false

    private var isRegularWidth: Bool { horizontalSizeClass == .regular }
    private var horizontalPad: CGFloat { isRegularWidth ? 32 : 20 }

    private var activeProfile: AlbumProfile? {
        profile ?? player.cachedAlbumProfile(backend: backend, id: albumId, title: albumTitle)
    }

    private var displayTitle: String {
        let t = activeProfile?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? albumTitle : t
    }

    private var displayArtist: String {
        let a = activeProfile?.artist.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return a.isEmpty ? artistName : a
    }

    private var displayArtworkUrl: String {
        let u = activeProfile?.artworkUrl.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return u.isEmpty ? initialArtworkUrl : u
    }

    /// 按光盘号分组（仅当多于一张光盘时展示光盘头，严格保持原序）
    private var discSections: [(disc: Int, tracks: [TrackItem])] {
        let tracks = activeProfile?.tracks ?? []
        guard !tracks.isEmpty else { return [] }
        let distinctDiscs = Set(tracks.compactMap(\.discNumber))
        if distinctDiscs.count <= 1 {
            return [(disc: 1, tracks: tracks)]
        }
        var grouped: [(disc: Int, tracks: [TrackItem])] = []
        for t in tracks {
            let d = t.discNumber ?? 1
            if let last = grouped.last, last.disc == d {
                grouped[grouped.count - 1].tracks.append(t)
            } else {
                grouped.append((disc: d, tracks: [t]))
            }
        }
        return grouped
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    themeColor.opacity(0.95),
                    themeColor.opacity(0.84),
                    Color.black.opacity(0.94),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            ScrollView {
                VStack(spacing: 22) {
                    albumHeaderSection

                    if isLoading && (activeProfile?.tracks.isEmpty ?? true) {
                        ProgressView("正在加载专辑曲目…")
                            .tint(.white)
                            .foregroundStyle(.white.opacity(0.8))
                            .padding(.top, 24)
                    } else if let errorMessage, (activeProfile?.tracks.isEmpty ?? true) {
                        VStack(spacing: 14) {
                            Image(systemName: "opticaldisc")
                                .font(.largeTitle)
                                .foregroundStyle(.white.opacity(0.65))
                            Text(errorMessage)
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.75))
                                .multilineTextAlignment(.center)
                            GlassCapsuleActionButton(title: "重新加载", systemImage: "arrow.clockwise", foreground: .white) {
                                Task { await loadProfile(force: true) }
                            }
                        }
                        .padding(.top, 24)
                    } else if let p = activeProfile, !p.tracks.isEmpty {
                        trackListSection(allTracks: p.tracks)
                        albumFooterSection(p)
                    }
                }
                .frame(maxWidth: isRegularWidth ? 960 : .infinity)
                .frame(maxWidth: .infinity)
                .padding(.top, 12)
                .padding(.bottom, 130)
            }
        }
        .preferredColorScheme(.dark)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .refreshable {
            await loadProfile(force: true)
        }
        .onAppear {
            if !hasInitializedTheme, let palColor = player.albumPalette.colors.first {
                themeColor = palColor
                hasInitializedTheme = true
            }
        }
        .task(id: "\(backend)|\(albumId)|\(albumTitle)") {
            await loadProfile(force: false)
        }
    }

    // MARK: - 专辑头部区（iPhone 居中大图 / iPad 宽屏横排）

    @ViewBuilder
    private var albumHeaderSection: some View {
        let tracks = activeProfile?.tracks ?? []

        if isRegularWidth {
            HStack(alignment: .bottom, spacing: 28) {
                ArtworkImageView(
                    urlString: displayArtworkUrl,
                    cornerRadius: 16,
                    bridgeBaseURL: player.bridgeBaseURL,
                    maxPixelSize: 800
                )
                .frame(width: 244, height: 244)
                .shadow(color: .black.opacity(0.42), radius: 26, y: 12)

                VStack(alignment: .leading, spacing: 10) {
                    Text(displayTitle)
                        .font(.system(size: 32, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(2)

                    artistJumpButton

                    metadataBadgeLine

                    if !tracks.isEmpty {
                        actionButtonsRow(tracks: tracks)
                            .frame(maxWidth: 340)
                            .padding(.top, 8)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 4)
            }
            .padding(.horizontal, horizontalPad)
        } else {
            VStack(spacing: 14) {
                ArtworkImageView(
                    urlString: displayArtworkUrl,
                    cornerRadius: 16,
                    bridgeBaseURL: player.bridgeBaseURL,
                    maxPixelSize: 800
                )
                .frame(width: 248, height: 248)
                .shadow(color: .black.opacity(0.45), radius: 24, y: 12)

                VStack(spacing: 5) {
                    Text(displayTitle)
                        .font(.title2.bold())
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)

                    artistJumpButton

                    metadataBadgeLine
                }
                .padding(.horizontal, 24)

                if !tracks.isEmpty {
                    actionButtonsRow(tracks: tracks)
                        .padding(.horizontal, 28)
                        .padding(.top, 4)
                }
            }
        }
    }

    private var artistJumpButton: some View {
        NavigationLink(value: CatalogRouteTarget.artist(
            backend: activeProfile?.backend ?? backend,
            id: activeProfile?.artistId ?? "",
            name: displayArtist,
            artworkUrl: displayArtworkUrl
        )) {
            Text(displayArtist)
                .font(.title3.weight(.medium))
                .foregroundStyle(.white.opacity(0.88))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var metadataBadgeLine: some View {
        let genre = activeProfile?.genre
        let year = activeProfile?.releaseYear
        let isLossless = activeProfile?.isLossless ?? false
        let isHiRes = activeProfile?.isHiRes ?? false

        HStack(spacing: 6) {
            if let genre, !genre.isEmpty {
                Text(genre)
            }
            if let year, !year.isEmpty {
                if genre != nil { Text("·") }
                Text("\(year)年")
            }
            if isHiRes || isLossless {
                if genre != nil || year != nil { Text("·") }
                HStack(spacing: 3) {
                    Image(systemName: "waveform")
                        .font(.system(size: 11, weight: .semibold))
                    Text(isHiRes ? "高解析度无损" : "无损")
                }
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.white.opacity(0.62))
    }

    /// 图 6 同款三联按钮：随机圆钮 / 纯白宽胶囊播放 / + 圆钮
    private func actionButtonsRow(tracks: [TrackItem]) -> some View {
        HStack(spacing: 14) {
            Button {
                let shuffled = tracks.shuffled()
                player.isShuffled = true
                player.playTrack(shuffled[0], inQueue: shuffled, openFullPlayer: true)
            } label: {
                Image(systemName: "shuffle")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .background(Circle().fill(Color.white.opacity(0.16)))
            }
            .buttonStyle(.plain)
            .glassEffect(.clear.interactive(), in: .circle)
            .accessibilityLabel("随机播放专辑")

            Button {
                player.playTrack(tracks[0], inQueue: tracks, openFullPlayer: true)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 16, weight: .bold))
                    Text("播放")
                        .font(.headline.weight(.bold))
                }
                .foregroundStyle(.black)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(Capsule().fill(Color.white))
                .shadow(color: .black.opacity(0.24), radius: 10, y: 4)
            }
            .buttonStyle(AppleMusicPressScaleStyle())
            .accessibilityLabel("顺序播放专辑")

            Button {
                // 将整张专辑追加至待播队列
                if player.queue.isEmpty {
                    player.playTrack(tracks[0], inQueue: tracks, openFullPlayer: false)
                } else {
                    player.queue.append(contentsOf: tracks)
                }
                player.showTransientBanner("已将《\(displayTitle)》\(tracks.count) 首加入待播列表")
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .background(Circle().fill(Color.white.opacity(0.16)))
            }
            .buttonStyle(.plain)
            .glassEffect(.clear.interactive(), in: .circle)
            .accessibilityLabel("加入待播列表")
        }
    }

    // MARK: - 曲目列表（编号 + 多碟分组 + 播放指示点 + 星标同步）

    private func trackListSection(allTracks: [TrackItem]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(discSections, id: \.disc) { section in
                if discSections.count > 1 {
                    Text("光盘 \(section.disc)")
                        .font(.subheadline.bold())
                        .foregroundStyle(.white.opacity(0.62))
                        .padding(.horizontal, horizontalPad)
                        .padding(.top, 14)
                        .padding(.bottom, 6)
                }

                ForEach(Array(section.tracks.enumerated()), id: \.offset) { idx, track in
                    let isCurrent = player.currentTrack?.canonicalKey == track.canonicalKey
                    let liked = player.isTrackFavorite(track)
                    let displayNum = track.trackNumber ?? (idx + 1)
                    let unplayable = (track.isPlayable == false)

                    HStack(spacing: 12) {
                        Button {
                            guard !unplayable else { return }
                            player.playTrack(track, inQueue: allTracks, openFullPlayer: true)
                        } label: {
                            HStack(spacing: 10) {
                                HStack(spacing: 4) {
                                    Circle()
                                        .fill(isCurrent ? Color.white : Color.clear)
                                        .frame(width: 5, height: 5)
                                    Text("\(displayNum)")
                                        .font(.subheadline.monospacedDigit())
                                        .foregroundStyle(isCurrent ? .white : .white.opacity(0.55))
                                        .frame(width: 24, alignment: .trailing)
                                }

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(track.title)
                                        .font(.body.weight(isCurrent ? .semibold : .regular))
                                        .foregroundStyle(unplayable ? .white.opacity(0.35) : .white)
                                        .lineLimit(1)
                                    if track.artist.caseInsensitiveCompare(displayArtist) != .orderedSame {
                                        Text(track.artist)
                                            .font(.caption)
                                            .foregroundStyle(.white.opacity(0.58))
                                            .lineLimit(1)
                                    }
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
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(liked ? Color.accentColor : .white.opacity(0.50))
                                .frame(width: 32, height: 32)
                        }
                        .buttonStyle(.plain)

                        Menu {
                            Button {
                                _ = player.toggleTrackFavorite(track)
                            } label: {
                                Label(liked ? "取消喜欢" : "喜爱歌曲", systemImage: liked ? "star.slash" : "star.fill")
                            }
                            Button {
                                player.navigateToArtist(from: track)
                            } label: {
                                Label("前往艺人", systemImage: "music.mic")
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.68))
                                .frame(width: 30, height: 32)
                                .contentShape(Rectangle())
                        }
                    }
                    .padding(.horizontal, horizontalPad)
                    .padding(.vertical, 11)

                    if idx < section.tracks.count - 1 {
                        Divider()
                            .overlay(Color.white.opacity(0.11))
                            .padding(.leading, horizontalPad + 42)
                            .padding(.trailing, horizontalPad)
                    }
                }
            }
        }
    }

    private func albumFooterSection(_ p: AlbumProfile) -> some View {
        let totalSec = Int(p.tracks.reduce(0) { $0 + max(0, $1.durationSec) })
        let totalMin = max(1, totalSec / 60)

        return VStack(alignment: .leading, spacing: 6) {
            if let notes = p.editorialNotes, !notes.isEmpty {
                Text(notes)
                    .font(.footnote)
                    .lineSpacing(4)
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(5)
                    .padding(.bottom, 6)
            }
            if let date = p.releaseDate, !date.isEmpty {
                Text(date)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.54))
            }
            Text("\(p.tracks.count) 首歌曲 · \(totalMin) 分钟")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.54))
            if let cp = p.copyright, !cp.isEmpty {
                Text(cp)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.44))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, horizontalPad)
        .padding(.top, 12)
    }

    // MARK: - Data & Palette Loading

    private func loadProfile(force: Bool) async {
        if !force, let cached = player.cachedAlbumProfile(backend: backend, id: albumId, title: albumTitle) {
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
            let fetched = try await player.fetchAlbumProfile(
                backend: backend,
                id: albumId,
                titleHint: albumTitle,
                artistHint: artistName,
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
