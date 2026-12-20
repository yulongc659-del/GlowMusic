import SwiftUI
import UIKit

/// 搜索 Tab：
/// - 顶部搜索栏采用原生液态玻璃胶囊，点击底部液态玻璃搜索按钮同样可一键聚焦并搜索
/// - 未输入关键词时：支持按平台筛选（全部 / 网易云 / QQ 音乐 / 酷狗）浏览精选歌单与官方排行榜
/// - 输入关键词时：全平台聚合搜索（最佳结果卡 + 匹配歌单横栏 + 单列曲目 + 平台筛选胶囊）
struct SearchView: View {
    @Environment(PlayerStore.self) private var player
    @Environment(LibraryStore.self) private var library

    var searchFocusRequestID: Int = 0

    @State private var query: String = ""
    @State private var browsePlatform: BrowsePlatformFilter = .all
    @State private var sourceFilter: SearchSourceFilter = .all
    @State private var searchResult: CatalogSearchResult?
    @State private var isSearching: Bool = false
    @State private var searchError: String?
    @State private var showSettingsSheet: Bool = false
    @State private var searchTask: Task<Void, Never>?
    @State private var skipNextDebouncedSearch: Bool = false
    @State private var lastFocusActivationAt: CFTimeInterval = 0
    @State private var lastHandledFocusRequestID: Int = 0
    @FocusState private var isSearchFieldFocused: Bool

    private enum BrowsePlatformFilter: String, CaseIterable, Identifiable {
        case all, netease, qq, kugou
        var id: String { rawValue }
        var label: String {
            switch self {
            case .all: return "全部"
            case .netease: return "网易云"
            case .qq: return "QQ 音乐"
            case .kugou: return "酷狗"
            }
        }
    }

    private let gridColumns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    /// 截图 2 同款高饱和度双列视觉卡片配色板
    private let chartGradients: [[Color]] = [
        [Color(hex: "#E6B400"), Color(hex: "#C58D00")],
        [Color(hex: "#EC488B"), Color(hex: "#C72B6C")],
        [Color(hex: "#00B66B"), Color(hex: "#00874E")],
        [Color(hex: "#C8233C"), Color(hex: "#8F1429")],
        [Color(hex: "#4B86F7"), Color(hex: "#2B56C6")],
        [Color(hex: "#E68A12"), Color(hex: "#BA6106")],
        [Color(hex: "#EA5E28"), Color(hex: "#BE3D12")],
        [Color(hex: "#8B69D6"), Color(hex: "#5A3BA3")],
        [Color(hex: "#1E88E5"), Color(hex: "#12519E")],
        [Color(hex: "#263238"), Color(hex: "#10171B")],
    ]

    /// 当曲库尚未返回榜单时提供的三平台官方默认榜单卡片（点开直接手机直连拉取真实歌单）
    private var allCharts: [CatalogCard] {
        if !player.officialCharts.isEmpty {
            return player.officialCharts
        }
        return [
            CatalogCard(id: "19723756", kind: "ne-playlist", backend: "netease", title: "飙升榜", subtitle: "网易云官方 · 每日更新", badge: "网易云", artworkUrl: ""),
            CatalogCard(id: "26", kind: "qq-toplist", backend: "qq", title: "QQ 巅峰热歌榜", subtitle: "QQ 音乐官方 · 每日更新", badge: "QQ 音乐", artworkUrl: ""),
            CatalogCard(id: "8888", kind: "kg-toplist", backend: "kugou", title: "酷狗 TOP500", subtitle: "酷狗官方 · 每日更新", badge: "酷狗榜", artworkUrl: ""),
            CatalogCard(id: "3778678", kind: "ne-playlist", backend: "netease", title: "热歌榜", subtitle: "网易云官方 · 热门单曲", badge: "网易云", artworkUrl: ""),
            CatalogCard(id: "4", kind: "qq-toplist", backend: "qq", title: "流行指数榜", subtitle: "QQ 音乐官方 · 热度飙升", badge: "QQ 音乐", artworkUrl: ""),
            CatalogCard(id: "6666", kind: "kg-toplist", backend: "kugou", title: "酷狗 飙升榜", subtitle: "酷狗官方 · 实时蹿升", badge: "酷狗榜", artworkUrl: ""),
            CatalogCard(id: "3779629", kind: "ne-playlist", backend: "netease", title: "新歌榜", subtitle: "网易云官方 · 新歌速递", badge: "网易云", artworkUrl: ""),
            CatalogCard(id: "27", kind: "qq-toplist", backend: "qq", title: "QQ 巅峰新歌榜", subtitle: "QQ 音乐官方 · 新歌首发", badge: "QQ 音乐", artworkUrl: ""),
            CatalogCard(id: "31308", kind: "kg-toplist", backend: "kugou", title: "酷狗 内地榜", subtitle: "酷狗官方 · 华语热歌", badge: "酷狗榜", artworkUrl: ""),
            CatalogCard(id: "2884035", kind: "ne-playlist", backend: "netease", title: "原创榜", subtitle: "网易云官方 · 原创音乐", badge: "网易云", artworkUrl: ""),
        ]
    }

    private var displayedCharts: [CatalogCard] {
        switch browsePlatform {
        case .all: return allCharts
        case .netease: return allCharts.filter { $0.backend == "netease" }
        case .qq: return allCharts.filter { $0.backend == "qq" }
        case .kugou: return allCharts.filter { $0.backend == "kugou" }
        }
    }

    private var displayedRecommendedPlaylists: [CatalogCard] {
        switch browsePlatform {
        case .all: return player.recommendedPlaylists
        case .netease: return player.recommendedPlaylists.filter { $0.backend == "netease" }
        case .qq: return player.recommendedPlaylists.filter { $0.backend == "qq" }
        case .kugou: return player.recommendedPlaylists.filter { $0.backend == "kugou" }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        searchBarField
                            .id("search-bar-anchor")

                        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            if !player.searchHistory.isEmpty {
                                recentSearchesSection
                            }
                            browsePlatformFilterBar
                            if !displayedRecommendedPlaylists.isEmpty {
                                recommendedPlaylistsSection
                            }
                            officialChartsGrid
                        } else {
                            searchResultsSection
                        }
                    }
                    .padding(.top, 4)
                    .padding(.bottom, 130)
                }
                .scrollDismissesKeyboard(.interactively)
                .background(
                    SearchTabBarRetapObserver {
                        activateSearchFromBottomButton(scrollProxy: proxy)
                    }
                    .frame(width: 0, height: 0)
                )
                .onAppear {
                    if searchFocusRequestID > lastHandledFocusRequestID {
                        lastHandledFocusRequestID = searchFocusRequestID
                        activateSearchFromBottomButton(scrollProxy: proxy)
                    }
                }
                .onChange(of: searchFocusRequestID) { _, newValue in
                    guard newValue > lastHandledFocusRequestID else { return }
                    lastHandledFocusRequestID = newValue
                    activateSearchFromBottomButton(scrollProxy: proxy)
                }
            }
            .navigationTitle("搜索")
            .navigationDestination(for: CatalogCard.self) { card in
                CatalogDetailView(card: card)
            }
            .toolbar {
                // ToolbarItem 原生自带单层液态玻璃圆底，直接放纯图标 Button 避免双层叠玻璃
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettingsSheet = true
                    } label: {
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: 16, weight: .semibold))
                    }
                    .accessibilityLabel("播放器设置")
                }
            }
            .sheet(isPresented: $showSettingsSheet) {
                SettingsSheetView()
            }
            #if DEBUG
            .onAppear {
                let args = ProcessInfo.processInfo.arguments
                if query.isEmpty, let idx = args.firstIndex(of: "--demo-search"), idx + 1 < args.count {
                    query = args[idx + 1]
                    triggerSearch(immediate: true)
                }
            }
            #endif
        }
    }

    private func activateSearchFromBottomButton(scrollProxy: ScrollViewProxy) {
        let now = CACurrentMediaTime()
        guard now - lastFocusActivationAt > 0.18 else { return }
        lastFocusActivationAt = now

        withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
            scrollProxy.scrollTo("search-bar-anchor", anchor: .top)
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if isSearchFieldFocused && !trimmed.isEmpty {
            player.recordSearchHistory(trimmed)
            triggerSearch(immediate: true)
            return
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(60))
            isSearchFieldFocused = true
        }
    }

    // MARK: - 顶部液态玻璃搜索栏

    private var searchBarField: some View {
        let isActive = isSearchFieldFocused || !query.isEmpty
        return HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(isSearchFieldFocused ? Color.accentColor : .secondary)
                TextField("艺人、歌曲、歌单以及更多内容", text: $query)
                    .focused($isSearchFieldFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit {
                        player.recordSearchHistory(query)
                        triggerSearch(immediate: true)
                    }
                    .onChange(of: query) { _, _ in
                        if skipNextDebouncedSearch {
                            skipNextDebouncedSearch = false
                            return
                        }
                        triggerSearch(immediate: false)
                    }

                if !query.isEmpty {
                    GlassCircleIconButton(
                        systemImage: "xmark",
                        size: 24,
                        iconFont: .system(size: 10, weight: .bold),
                        foreground: .secondary
                    ) {
                        query = ""
                        searchResult = nil
                        searchError = nil
                    }
                }
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 12)
            .contentShape(Capsule())
            .onTapGesture {
                isSearchFieldFocused = true
            }
            .glassEffect(.regular.interactive(), in: .capsule)
            .overlay {
                Capsule()
                    .strokeBorder(
                        isSearchFieldFocused ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.08),
                        lineWidth: isSearchFieldFocused ? 1.0 : 0.75
                    )
                    .allowsHitTesting(false)
            }

            if isActive {
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        query = ""
                        searchResult = nil
                        searchError = nil
                        isSearchFieldFocused = false
                    }
                } label: {
                    Text("取消")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .capsule)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: isActive)
        .padding(.horizontal, 16)
    }

    // MARK: - 浏览区平台筛选 + 精选歌单（含酷狗歌单）

    private var browsePlatformFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(BrowsePlatformFilter.allCases) { item in
                    GlassFilterChip(title: item.label, isSelected: browsePlatform == item) {
                        browsePlatform = item
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
        .scrollClipDisabled()
    }

    private var recommendedPlaylistsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("精选歌单")
                    .font(.title3.bold())
                Spacer()
                Text(browsePlatform == .all ? "网易云 · QQ · 酷狗" : browsePlatform.label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(Array(displayedRecommendedPlaylists.prefix(16))) { card in
                        NavigationLink(value: card) {
                            VStack(alignment: .leading, spacing: 7) {
                                ZStack(alignment: .topLeading) {
                                    ArtworkImageView(
                                        urlString: card.artworkUrl,
                                        cornerRadius: 12,
                                        bridgeBaseURL: player.bridgeBaseURL
                                    )
                                    .frame(width: 142, height: 142)

                                    let platformTag = playlistPlatformTag(for: card)
                                    if !platformTag.isEmpty {
                                        Text(platformTag)
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 3)
                                            .background(Capsule().fill(Color.black.opacity(0.45)))
                                            .padding(8)
                                    }
                                }

                                Text(card.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(card.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(width: 142, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    // MARK: - 最近搜索历史（原生液态玻璃胶囊 + 单条/一键清除）

    private var recentSearchesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("最近搜索")
                    .font(.title3.bold())
                Spacer()
                Button {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.85)) {
                        player.clearSearchHistory()
                    }
                } label: {
                    Text("清除")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(player.searchHistory, id: \.self) { keyword in
                        HStack(spacing: 6) {
                            Button {
                                applyHistoryKeyword(keyword)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                    Text(keyword)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                }
                                .padding(.leading, 12)
                                .padding(.vertical, 8)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                                    player.removeSearchHistory(keyword)
                                }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.secondary.opacity(0.75))
                                    .frame(width: 22, height: 26)
                                    .padding(.trailing, 6)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("删除搜索历史 \(keyword)")
                        }
                        .glassEffect(.clear.interactive(), in: .capsule)
                        .overlay {
                            Capsule()
                                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                                .allowsHitTesting(false)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 2)
            }
            .scrollClipDisabled()
        }
    }

    private func applyHistoryKeyword(_ keyword: String) {
        isSearchFieldFocused = false
        skipNextDebouncedSearch = true
        query = keyword
        player.recordSearchHistory(keyword)
        triggerSearch(immediate: true)
    }

    private func playlistPlatformTag(for card: CatalogCard) -> String {
        switch card.backend {
        case "netease": return "网易云歌单"
        case "qq": return "QQ 歌单"
        case "kugou": return "酷狗歌单"
        default: return card.badge ?? ""
        }
    }

    // MARK: - 官方排行榜双列彩色视觉卡片网格

    private var officialChartsGrid: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("官方排行榜")
                    .font(.title3.bold())
                Spacer()
                Text("手机直连可播")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)

            LazyVGrid(columns: gridColumns, spacing: 12) {
                ForEach(Array(displayedCharts.enumerated()), id: \.element.compositeKey) { idx, chart in
                    NavigationLink(value: chart) {
                        officialChartTile(chart: chart, index: idx)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func officialChartTile(chart: CatalogCard, index: Int) -> some View {
        let colors = chartGradients[index % chartGradients.count]
        return Color.clear
            .frame(height: 112)
            .background(
                ZStack {
                    LinearGradient(
                        colors: colors,
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )

                    if !chart.artworkUrl.isEmpty {
                        ArtworkImageView(
                            urlString: chart.artworkUrl,
                            cornerRadius: 0,
                            bridgeBaseURL: player.bridgeBaseURL
                        )
                        .opacity(0.38)
                        .blendMode(.luminosity)
                    } else {
                        Image(systemName: index % 2 == 0 ? "chart.line.uptrend.xyaxis" : "music.note.list")
                            .font(.system(size: 52, weight: .bold))
                            .foregroundStyle(.white.opacity(0.18))
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                            .padding(10)
                    }

                    LinearGradient(
                        colors: [Color.clear, Color.black.opacity(0.55)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            )
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 2) {
                    if let badge = chart.badge, !badge.isEmpty {
                        Text(badge)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.82))
                    }
                    Text(chart.title)
                        .font(.headline.bold())
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                .padding(12)
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(color: colors[0].opacity(0.22), radius: 8, y: 4)
    }

    // MARK: - 聚合搜索结果

    private var searchResultsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(SearchSourceFilter.allCases) { filter in
                        GlassFilterChip(title: filter.label, isSelected: sourceFilter == filter) {
                            sourceFilter = filter
                            if searchResult != nil {
                                player.recordSearchHistory(query)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 2)
            }
            .scrollClipDisabled()

            if isSearching {
                HStack {
                    Spacer()
                    ProgressView("正在全平台聚合搜索...")
                    Spacer()
                }
                .padding(.top, 28)
            } else if let searchError {
                VStack(spacing: 12) {
                    Text(searchError)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    GlassCapsuleActionButton(title: "重试搜索", systemImage: "arrow.clockwise") {
                        triggerSearch(immediate: true)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 24)
            } else {
                let songs = filteredSongs
                let playlists = filteredPlaylists
                if let topSong = songs.first {
                    topResultCard(song: topSong, queue: songs)
                }

                if !playlists.isEmpty {
                    searchPlaylistsSection(playlists)
                }

                if !songs.isEmpty {
                    VStack(spacing: 4) {
                        ForEach(songs) { track in
                            searchTrackRow(track: track, allSongs: songs)
                        }
                    }
                    .padding(.horizontal, 16)
                } else if playlists.isEmpty {
                    Text("没有找到匹配的歌曲或歌单")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 32)
                }
            }
        }
    }

    private var filteredSongs: [TrackItem] {
        guard let res = searchResult else { return [] }
        switch sourceFilter {
        case .all: return res.songs
        case .netease: return res.byPlatform?.netease?.songs ?? res.songs.filter { $0.backend == "netease" }
        case .qq: return res.byPlatform?.qq?.songs ?? res.songs.filter { $0.backend == "qq" }
        case .kugou: return res.byPlatform?.kugou?.songs ?? res.songs.filter { $0.backend == "kugou" }
        case .itunes: return res.byPlatform?.itunes?.songs ?? res.songs.filter { $0.backend == "itunes" }
        }
    }

    private var filteredPlaylists: [CatalogCard] {
        guard let res = searchResult else { return [] }
        switch sourceFilter {
        case .all: return res.playlists
        case .netease: return res.byPlatform?.netease?.playlists ?? res.playlists.filter { $0.backend == "netease" }
        case .qq: return res.byPlatform?.qq?.playlists ?? res.playlists.filter { $0.backend == "qq" }
        case .kugou: return res.byPlatform?.kugou?.playlists ?? res.playlists.filter { $0.backend == "kugou" }
        case .itunes: return []
        }
    }

    private func searchPlaylistsSection(_ playlists: [CatalogCard]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("相关歌单")
                .font(.headline)
                .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(Array(playlists.prefix(12))) { card in
                        NavigationLink(value: card) {
                            VStack(alignment: .leading, spacing: 6) {
                                ArtworkImageView(
                                    urlString: card.artworkUrl,
                                    cornerRadius: 12,
                                    bridgeBaseURL: player.bridgeBaseURL
                                )
                                .frame(width: 124, height: 124)

                                Text(card.title)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(card.subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(width: 124, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func topResultCard(song: TrackItem, queue: [TrackItem]) -> some View {
        Button {
            isSearchFieldFocused = false
            player.recordSearchHistory(query)
            player.playTrack(song, inQueue: queue, openFullPlayer: true)
        } label: {
            HStack(spacing: 14) {
                ArtworkImageView(
                    urlString: song.artworkUrl,
                    cornerRadius: 12,
                    bridgeBaseURL: player.bridgeBaseURL
                )
                .frame(width: 72, height: 72)

                VStack(alignment: .leading, spacing: 4) {
                    Text("最佳结果 · \(song.backendBadge)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(song.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("\(song.artist)\(song.album.isEmpty ? "" : " · \(song.album)")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "play.fill")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .glassEffect(.regular.tint(Color.accentColor).interactive(), in: .circle)
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(.secondarySystemBackground))
            )
            .padding(.horizontal, 16)
        }
        .buttonStyle(.plain)
    }

    private func searchTrackRow(track: TrackItem, allSongs: [TrackItem]) -> some View {
        let fav = library.isFavorite(track)
        return HStack(spacing: 12) {
            Button {
                isSearchFieldFocused = false
                player.recordSearchHistory(query)
                player.playTrack(track, inQueue: allSongs, openFullPlayer: true)
            } label: {
                HStack(spacing: 12) {
                    ArtworkImageView(
                        urlString: track.artworkUrl,
                        cornerRadius: 8,
                        bridgeBaseURL: player.bridgeBaseURL
                    )
                    .frame(width: 48, height: 48)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.title)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        HStack(spacing: 6) {
                            Text(track.backendBadge)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.secondary.opacity(0.14)))
                            Text(track.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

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
        .padding(.vertical, 5)
    }

    private func triggerSearch(immediate: Bool) {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchResult = nil
            searchError = nil
            isSearching = false
            return
        }

        searchTask = Task {
            if !immediate {
                try? await Task.sleep(for: .milliseconds(350))
            }
            guard !Task.isCancelled else { return }
            isSearching = true
            searchError = nil
            do {
                let res = try await player.searchCatalog(
                    backend: .all,
                    query: trimmed,
                    storefront: player.bridgeSettings.storefront
                )
                guard !Task.isCancelled else { return }
                searchResult = res
            } catch {
                guard !Task.isCancelled else { return }
                searchError = "搜索请求超时，请检查手机网络后重试。"
            }
            isSearching = false
        }
    }
}

/// 监听已在搜索 Tab 状态下再次点按底部液态玻璃搜索按钮，无侵入触发搜索框聚焦与检索
private struct SearchTabBarRetapObserver: UIViewControllerRepresentable {
    let onRetapSearch: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onRetapSearch: onRetapSearch)
    }

    func makeUIViewController(context: Context) -> ObserverViewController {
        let vc = ObserverViewController()
        vc.onAttach = { tabBarController in
            context.coordinator.attach(to: tabBarController)
        }
        return vc
    }

    func updateUIViewController(_ uiViewController: ObserverViewController, context: Context) {
        context.coordinator.onRetapSearch = onRetapSearch
        if let tbc = uiViewController.tabBarController {
            context.coordinator.attach(to: tbc)
        }
    }

    final class ObserverViewController: UIViewController {
        var onAttach: ((UITabBarController) -> Void)?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            if let tbc = tabBarController {
                onAttach?(tbc)
            }
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onRetapSearch: () -> Void
        private weak var attachedView: UIView?
        private weak var tabBarController: UITabBarController?
        private var tapRecognizer: UITapGestureRecognizer?

        init(onRetapSearch: @escaping () -> Void) {
            self.onRetapSearch = onRetapSearch
        }

        func attach(to tbc: UITabBarController) {
            self.tabBarController = tbc
            guard let hostView = tbc.view else { return }
            if attachedView === hostView { return }
            if let oldView = attachedView, let oldTap = tapRecognizer {
                oldView.removeGestureRecognizer(oldTap)
            }
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTabBarTap(_:)))
            tap.cancelsTouchesInView = false
            tap.delaysTouchesBegan = false
            tap.delaysTouchesEnded = false
            tap.delegate = self
            hostView.addGestureRecognizer(tap)
            attachedView = hostView
            tapRecognizer = tap
        }

        @objc private func handleTabBarTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  let tbc = tabBarController,
                  tbc.selectedIndex == 3,
                  tbc.presentedViewController == nil,
                  let hostView = attachedView else { return }
            let loc = recognizer.location(in: hostView)
            let bounds = hostView.bounds
            // 底部液态玻璃独立搜索圆钮位于屏幕右下角 TabBar 区域
            if loc.x >= bounds.width - 104,
               loc.y >= bounds.height - 116,
               loc.y <= bounds.height - 10 {
                onRetapSearch()
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }
}
