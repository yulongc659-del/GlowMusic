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
    @State private var showNotesSheet: Bool = false
    @State private var precomputedDiscSections: [(disc: Int, tracks: [TrackItem])] = []

    private var isRegularWidth: Bool { horizontalSizeClass == .regular }
    private var horizontalPad: CGFloat { isRegularWidth ? 32 : 20 }

    private var activeProfile: AlbumProfile? {
        profile ?? player.cachedAlbumProfile(backend: backend, id: albumId, title: albumTitle, artist: artistName)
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

    /// 预计算按光盘号分组（仅当多于一张光盘时展示光盘头，严格保持原序，避免长专辑每次重绘重复扫描）
    private static func buildDiscSections(from tracks: [TrackItem]) -> [(disc: Int, tracks: [TrackItem])] {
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

    private var discSections: [(disc: Int, tracks: [TrackItem])] {
        if !precomputedDiscSections.isEmpty {
            return precomputedDiscSections
        }
        return Self.buildDiscSections(from: activeProfile?.tracks ?? [])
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
                        // 原版同款：专辑简介放在播放键和第一首歌中间，2 行预览 + 右下角「更多」点击弹出完整 Sheet
                        if let notes = p.editorialNotes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                            editorialNotesPreview(notes)
                        }
                        trackListSection(allTracks: p.tracks)
                        albumFooterSection(p)
                    } else if !isLoading {
                        VStack(spacing: 14) {
                            Image(systemName: "opticaldisc")
                                .font(.largeTitle)
                                .foregroundStyle(.white.opacity(0.65))
                            Text("暂未加载到该专辑曲目")
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.75))
                            GlassCapsuleActionButton(title: "重新加载", systemImage: "arrow.clockwise", foreground: .white) {
                                Task { await loadProfile(force: true) }
                            }
                        }
                        .padding(.top, 24)
                    }
                }
                .frame(maxWidth: isRegularWidth ? 960 : .infinity)
                .frame(maxWidth: .infinity)
                .padding(.top, 12)
                .padding(.bottom, 130)
            }
        }
        // 严禁对 NavigationStack 子页设 .preferredColorScheme(.dark)，避免 pop 返回浅色主页时全窗卡黑；仅对导航栏指定暗色样式即可
        .toolbarColorScheme(.dark, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .sheet(isPresented: $showNotesSheet) {
            if let notes = activeProfile?.editorialNotes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                AlbumEditorialNotesSheet(title: displayTitle, notes: notes)
            }
        }
        .refreshable {
            await loadProfile(force: true)
        }
        .onAppear {
            if !hasInitializedTheme, let palColor = player.albumPalette.colors.first {
                themeColor = palColor
                hasInitializedTheme = true
            }
        }
        .task(id: "\(backend)|\(albumId)|\(albumTitle)|\(artistName)") {
            await loadProfile(force: false)
        }
        .task(id: displayArtworkUrl) {
            await updateThemeColor(from: displayArtworkUrl)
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

    /// 严格对齐原版图 4：左右简洁哑光半透明圆钮（非液态玻璃边框）+ 居中精炼纯白「▶ 播放」胶囊
    private func actionButtonsRow(tracks: [TrackItem]) -> some View {
        HStack(spacing: 16) {
            Button {
                let shuffled = tracks.shuffled()
                player.isShuffled = true
                player.playTrack(shuffled[0], inQueue: shuffled, openFullPlayer: true)
            } label: {
                Image(systemName: "shuffle")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 46, height: 46)
                    .background(Circle().fill(Color.white.opacity(0.14)))
            }
            .buttonStyle(AppleMusicPressScaleStyle())
            .accessibilityLabel("随机播放专辑")

            Button {
                player.playTrack(tracks[0], inQueue: tracks, openFullPlayer: true)
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 15, weight: .bold))
                    Text("播放")
                        .font(.headline.weight(.bold))
                }
                .foregroundStyle(.black)
                .frame(width: 174, height: 46)
                .background(Capsule().fill(Color.white))
            }
            .buttonStyle(AppleMusicPressScaleStyle())
            .accessibilityLabel("顺序播放专辑")

            Button {
                // 将整张专辑追加至待播队列
                if player.queue.isEmpty {
                    player.playTrack(tracks[0], inQueue: tracks, openFullPlayer: false)
                } else {
                    player.appendToQueue(tracks)
                }
                player.showTransientBanner("已将《\(displayTitle)》\(tracks.count) 首加入待播列表")
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 46, height: 46)
                    .background(Circle().fill(Color.white.opacity(0.14)))
            }
            .buttonStyle(AppleMusicPressScaleStyle())
            .accessibilityLabel("加入待播列表")
        }
        .frame(maxWidth: isRegularWidth ? nil : .infinity, alignment: isRegularWidth ? .leading : .center)
    }

    // MARK: - 曲目列表（严格对齐原版图 4：左侧圆点+数字与歌名留足 16pt 呼吸间距，细横线精准对齐歌名左缘）

    private func trackListSection(allTracks: [TrackItem]) -> some View {
        // 左侧紧凑布局：6pt 外边距 + 5pt 圆点 + 7pt 间距 + 20pt 右对齐曲号 + 16pt 歌名间距 = 54pt（横线与歌名左缘精确对齐）
        let rowLeadingPad: CGFloat = isRegularWidth ? 20 : 8
        let titleStartOffset: CGFloat = rowLeadingPad + 48
        let sections = discSections
        let showDiscHeader = sections.count > 1

        return LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(sections.enumerated()), id: \.offset) { sectionIndex, section in
                let start = sections.prefix(sectionIndex).reduce(0) { $0 + $1.tracks.count }
                if showDiscHeader {
                    Text("光盘 \(section.disc)")
                        .font(.subheadline.bold())
                        .foregroundStyle(.white.opacity(0.62))
                        .padding(.leading, titleStartOffset)
                        .padding(.trailing, horizontalPad)
                        .padding(.top, 14)
                        .padding(.bottom, 6)
                }

                // 第一首歌上方有一条对齐歌名起始线的细分隔线
                Divider()
                    .overlay(Color.white.opacity(0.14))
                    .padding(.leading, titleStartOffset)
                    .padding(.trailing, horizontalPad)

                ForEach(Array(section.tracks.enumerated()), id: \.offset) { idx, track in
                    AlbumTrackRowView(
                        track: track,
                        index: start + idx,
                        displayNum: track.trackNumber ?? (idx + 1),
                        albumArtist: displayArtist,
                        allTracks: allTracks,
                        rowLeadingPad: rowLeadingPad,
                        horizontalPad: horizontalPad,
                        titleStartOffset: titleStartOffset
                    )
                }
            }
        }
    }

    /// 原版同款：置于播放键和歌曲列表之间的 2 行简介预览 + 无底色无缝融合「更多」按钮（彻底消除纯色贴片）
    private func editorialNotesPreview(_ notes: String) -> some View {
        Button {
            showNotesSheet = true
        } label: {
            HStack(alignment: .bottom, spacing: 8) {
                Text(notes)
                    .font(.subheadline)
                    .lineSpacing(3.5)
                    .foregroundStyle(.white.opacity(0.78))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text("更多")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .fixedSize()
            }
            .padding(.horizontal, horizontalPad)
            .padding(.top, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func albumFooterSection(_ p: AlbumProfile) -> some View {
        let totalSec = Int(p.tracks.reduce(0) { $0 + max(0, $1.durationSec) })
        let totalMin = max(1, totalSec / 60)

        return VStack(alignment: .leading, spacing: 6) {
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
        let expectedIdentity = "\(backend)|\(albumId)|\(albumTitle)|\(artistName)"
        if !force, let cached = player.cachedAlbumProfile(backend: backend, id: albumId, title: albumTitle, artist: artistName) {
            profile = cached
            precomputedDiscSections = Self.buildDiscSections(from: cached.tracks)
            triggerBackgroundEnrichment(for: cached, expectedIdentity: expectedIdentity)
            return
        }
        isLoading = true
        errorMessage = nil
        do {
            // 直接拉取主平台专辑曲目正文，绝不在正文返回前阻塞等待封面取色或外部流派/日期补全
            let fetched = try await player.fetchAlbumProfile(
                backend: backend,
                id: albumId,
                titleHint: albumTitle,
                artistHint: artistName,
                forceRefresh: force
            )
            guard !Task.isCancelled, "\(backend)|\(albumId)|\(albumTitle)|\(artistName)" == expectedIdentity else { return }
            profile = fetched
            precomputedDiscSections = Self.buildDiscSections(from: fetched.tracks)
            isLoading = false
            triggerBackgroundEnrichment(for: fetched, expectedIdentity: expectedIdentity)
        } catch {
            guard !Task.isCancelled else { return }
            if activeProfile == nil {
                errorMessage = error.localizedDescription
            }
            isLoading = false
        }
    }

    private func triggerBackgroundEnrichment(for base: AlbumProfile, expectedIdentity: String) {
        guard base.backend.lowercased() != "itunes",
              (base.genre == nil || base.releaseDate == nil || base.artworkUrl.isEmpty) else {
            return
        }
        Task {
            if let enriched = await player.enrichAlbumProfileIfNeeded(
                base,
                idHint: albumId,
                titleHint: albumTitle,
                artistHint: artistName
            ) {
                guard !Task.isCancelled, "\(backend)|\(albumId)|\(albumTitle)|\(artistName)" == expectedIdentity else { return }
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

/// 独立专辑曲目行视图：配合 LazyVStack 缩减长专辑首屏布局和状态订阅范围
private struct AlbumTrackRowView: View {
    let track: TrackItem
    let index: Int
    let displayNum: Int
    let albumArtist: String
    let allTracks: [TrackItem]
    let rowLeadingPad: CGFloat
    let horizontalPad: CGFloat
    let titleStartOffset: CGFloat

    @Environment(PlayerStore.self) private var player

    var body: some View {
        let isCurrent = player.currentTrack?.canonicalKey == track.canonicalKey
        let liked = player.isTrackFavorite(track)
        let unplayable = (track.isPlayable == false)

        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    guard !unplayable else { return }
                    player.playTrack(track, inQueue: allTracks, at: index, openFullPlayer: true)
                } label: {
                    HStack(spacing: 0) {
                        Circle()
                            .fill(isCurrent ? Color.white.opacity(0.85) : Color.clear)
                            .frame(width: 5, height: 5)
                            .padding(.trailing, 7)

                        Text("\(displayNum)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(isCurrent ? .white : .white.opacity(0.55))
                            .frame(width: 20, alignment: .trailing)
                            .padding(.trailing, 16)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.title)
                                .font(.body.weight(isCurrent ? .semibold : .regular))
                                .foregroundStyle(unplayable ? .white.opacity(0.35) : .white)
                                .lineLimit(1)
                            if track.artist.caseInsensitiveCompare(albumArtist) != .orderedSame {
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

                Menu {
                    LocalLibraryAction(track: track)
                    Button {
                        _ = player.toggleTrackFavorite(track)
                    } label: {
                        Label(liked ? "取消喜欢" : "喜欢", systemImage: liked ? "star.slash" : "star.fill")
                    }
                    Button {
                        player.navigateToArtist(from: track)
                    } label: {
                        Label("前往艺人", systemImage: "music.mic")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
            }
            .padding(.leading, rowLeadingPad)
            .padding(.trailing, horizontalPad)
            .padding(.vertical, 12)

            Divider()
                .overlay(Color.white.opacity(0.14))
                .padding(.leading, titleStartOffset)
                .padding(.trailing, horizontalPad)
        }
    }
}

/// 原版同款专辑完整简介 Sheet（点「更多」自底部平滑滑出，跟随系统浅/深外观）
private struct AlbumEditorialNotesSheet: View {
    let title: String
    let notes: String

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(notes)
                    .font(.body)
                    .lineSpacing(7)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 16)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                    }
                    .accessibilityLabel("关闭简介")
                }
            }
        }
        .presentationDragIndicator(.hidden)
    }
}
