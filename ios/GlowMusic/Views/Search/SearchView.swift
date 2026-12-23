import SwiftUI
import UIKit

/// 搜索 Tab：
/// - 使用系统原生 `.searchable` 与 `Tab(role: .search)` 联动：点击右下角搜索圆钮后，左侧底栏自动收起为上一页圆钮，
///   右侧自然展开为底部液态玻璃搜索条；先进入搜索浏览页，再次点击底部搜索条才聚焦键盘开始输入
/// - 未输入关键词时：支持按平台筛选（全部 / 网易云 / QQ 音乐 / 酷狗）浏览精选歌单与官方排行榜
/// - 输入关键词时：全平台聚合搜索（最佳结果卡 + 匹配歌单横栏 + 单列曲目 + 平台筛选胶囊）
struct SearchView: View {
    var isSelectedTab: Bool = false
    @Environment(PlayerStore.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var navPath = NavigationPath()

    private var isRegularWidth: Bool {
        horizontalSizeClass == .regular
    }

    private var horizontalPad: CGFloat {
        isRegularWidth ? 28 : 16
    }

    @State private var query: String = ""
    @State private var browsePlatform: BrowsePlatformFilter = .all
    @State private var sourceFilter: SearchSourceFilter = .all
    @State private var searchResult: CatalogSearchResult?
    @State private var isSearching: Bool = false
    @State private var searchError: String?
    @State private var showSettingsSheet: Bool = false
    @State private var searchTask: Task<Void, Never>?
    @State private var skipNextDebouncedSearch: Bool = false
    @State private var completedQuery: String = ""
    @State private var inFlightQuery: String = ""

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

    private var chartGridColumns: [GridItem] {
        if isRegularWidth {
            return [GridItem(.adaptive(minimum: 200, maximum: 280), spacing: 14)]
        }
        return [
            GridItem(.flexible(), spacing: 12),
            GridItem(.flexible(), spacing: 12),
        ]
    }

    private var regularSongColumns: [GridItem] {
        [
            GridItem(.flexible(), spacing: 20),
            GridItem(.flexible(), spacing: 20),
        ]
    }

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
        NavigationStack(path: $navPath) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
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
                .padding(.top, 8)
                .padding(.bottom, 130)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("搜索")
            .navigationDestination(for: CatalogCard.self) { card in
                CatalogCardDestinationView(card: card)
            }
            .navigationDestination(for: CatalogRouteTarget.self) { target in
                CatalogRouteDestinationView(target: target)
            }
            .onChange(of: player.pendingRouteTarget) { _, target in
                consumePendingRouteIfActive(target)
            }
            .onAppear {
                consumePendingRouteIfActive(player.pendingRouteTarget)
            }
            .searchable(text: $query, prompt: "歌曲、艺人、歌单")
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .onSubmit(of: .search) {
                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                player.recordSearchHistory(trimmed)
                dismissKeyboard()
                // 若当前关键词已搜出结果（或同关键词正在请求中），直接收起键盘展示结果，不再重复发请求闪烁重刷
                if trimmed == completedQuery && searchResult != nil && searchError == nil {
                    return
                }
                if isSearching && trimmed == inFlightQuery {
                    return
                }
                triggerSearch(immediate: true, force: searchError != nil)
            }
            .onChange(of: query) { _, _ in
                if skipNextDebouncedSearch {
                    skipNextDebouncedSearch = false
                    return
                }
                triggerSearch(immediate: false)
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
            .onDisappear {
                searchTask?.cancel()
                searchTask = nil
                inFlightQuery = ""
                isSearching = false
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

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func consumePendingRouteIfActive(_ target: CatalogRouteTarget?) {
        guard isSelectedTab, let target else { return }
        player.pendingRouteTarget = nil
        navPath.append(target)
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
            .padding(.horizontal, horizontalPad)
            .padding(.vertical, 2)
        }
        .scrollClipDisabled()
    }

    private var recommendedPlaylistsSection: some View {
        let cardSide: CGFloat = isRegularWidth ? 168 : 142
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("精选歌单")
                    .font(.title3.bold())
                Spacer()
                Text(browsePlatform == .all ? "网易云 · QQ · 酷狗" : browsePlatform.label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, horizontalPad)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: isRegularWidth ? 18 : 14) {
                    ForEach(Array(displayedRecommendedPlaylists.prefix(16))) { card in
                        NavigationLink(value: card) {
                            VStack(alignment: .leading, spacing: 7) {
                                ZStack(alignment: .topLeading) {
                                    ArtworkImageView(
                                        urlString: card.artworkUrl,
                                        cornerRadius: 12,
                                        bridgeBaseURL: player.bridgeBaseURL
                                    )
                                    .frame(width: cardSide, height: cardSide)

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
                LazyHStack(spacing: 8) {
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
                        .background(
                            Capsule()
                                .fill(Color(.secondarySystemFill))
                        )
                        .overlay {
                            Capsule()
                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.65)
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
        dismissKeyboard()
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
            .padding(.horizontal, horizontalPad)

            LazyVGrid(columns: chartGridColumns, spacing: isRegularWidth ? 14 : 12) {
                ForEach(Array(displayedCharts.enumerated()), id: \.element.compositeKey) { idx, chart in
                    NavigationLink(value: chart) {
                        officialChartTile(chart: chart, index: idx)
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.lift)
                }
            }
            .padding(.horizontal, horizontalPad)
        }
    }

    private func officialChartTile(chart: CatalogCard, index: Int) -> some View {
        let colors = chartGradients[index % chartGradients.count]
        return Color.clear
            .frame(height: isRegularWidth ? 128 : 112)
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
                        .opacity(0.26)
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
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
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
                        triggerSearch(immediate: true, force: true)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 24)
            } else {
                let songs = filteredSongs
                let artists = filteredArtists
                let albums = filteredAlbums
                let playlists = filteredPlaylists
                if let topSong = songs.first {
                    topResultCard(song: topSong, queue: songs)
                }

                if !artists.isEmpty {
                    searchArtistsSection(artists)
                }

                if !albums.isEmpty {
                    searchAlbumsSection(albums)
                }

                if !playlists.isEmpty {
                    searchPlaylistsSection(playlists)
                }

                if !songs.isEmpty {
                    if isRegularWidth {
                        LazyVGrid(columns: regularSongColumns, spacing: 8) {
                            ForEach(songs) { track in
                                searchTrackRow(track: track, allSongs: songs)
                            }
                        }
                        .padding(.horizontal, horizontalPad)
                    } else {
                        LazyVStack(spacing: 4) {
                            ForEach(songs) { track in
                                searchTrackRow(track: track, allSongs: songs)
                            }
                        }
                        .padding(.horizontal, horizontalPad)
                    }
                } else if playlists.isEmpty && artists.isEmpty && albums.isEmpty {
                    Text("没有找到匹配的歌曲、艺人、专辑或歌单")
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

    private var filteredArtists: [CatalogCard] {
        guard let res = searchResult else { return [] }
        switch sourceFilter {
        case .all: return res.artists
        case .netease: return res.byPlatform?.netease?.artists ?? res.artists.filter { $0.backend == "netease" }
        case .qq: return res.byPlatform?.qq?.artists ?? res.artists.filter { $0.backend == "qq" }
        case .kugou: return res.byPlatform?.kugou?.artists ?? res.artists.filter { $0.backend == "kugou" }
        case .itunes: return res.byPlatform?.itunes?.artists ?? res.artists.filter { $0.backend == "itunes" }
        }
    }

    private var filteredAlbums: [CatalogCard] {
        guard let res = searchResult else { return [] }
        switch sourceFilter {
        case .all: return res.albums
        case .netease: return res.byPlatform?.netease?.albums ?? res.albums.filter { $0.backend == "netease" }
        case .qq: return res.byPlatform?.qq?.albums ?? res.albums.filter { $0.backend == "qq" }
        case .kugou: return res.byPlatform?.kugou?.albums ?? res.albums.filter { $0.backend == "kugou" }
        case .itunes: return res.byPlatform?.itunes?.albums ?? res.albums.filter { $0.backend == "itunes" }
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

    private func searchArtistsSection(_ artists: [CatalogCard]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("艺人")
                .font(.headline)
                .padding(.horizontal, horizontalPad)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(Array(artists.prefix(10))) { card in
                        NavigationLink(value: card) {
                            VStack(spacing: 6) {
                                ArtworkImageView(
                                    urlString: card.artworkUrl,
                                    cornerRadius: 42,
                                    bridgeBaseURL: player.bridgeBaseURL
                                )
                                .frame(width: 84, height: 84)
                                .clipShape(Circle())

                                Text(card.title)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(card.backend == "netease" ? "网易云" : (card.backend == "qq" ? "QQ 音乐" : "Apple Music"))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(width: 90)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, horizontalPad)
            }
        }
    }

    private func searchAlbumsSection(_ albums: [CatalogCard]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("专辑")
                .font(.headline)
                .padding(.horizontal, horizontalPad)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(Array(albums.prefix(12))) { card in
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
                .padding(.horizontal, horizontalPad)
            }
        }
    }

    private func searchPlaylistsSection(_ playlists: [CatalogCard]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("相关歌单")
                .font(.headline)
                .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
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
            dismissKeyboard()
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
                    .background(Circle().fill(Color.accentColor))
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
        let fav = player.isTrackFavorite(track)
        return HStack(spacing: 12) {
            Button {
                dismissKeyboard()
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
            .contextMenu {
                Button {
                    _ = player.toggleTrackFavorite(track)
                } label: {
                    Label(fav ? "取消喜欢" : "喜爱歌曲", systemImage: fav ? "star.slash" : "star.fill")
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
                iconFont: .system(size: 13, weight: .semibold),
                foreground: fav ? Color.accentColor : .secondary,
                isActive: fav,
                activeTint: Color.accentColor.opacity(0.16)
            ) {
                _ = player.toggleTrackFavorite(track)
            }
        }
        .padding(.vertical, 5)
    }

    private func triggerSearch(immediate: Bool, force: Bool = false) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchTask?.cancel()
            searchTask = nil
            searchResult = nil
            searchError = nil
            completedQuery = ""
            inFlightQuery = ""
            isSearching = false
            return
        }

        if !force {
            if trimmed == completedQuery && searchResult != nil && searchError == nil {
                // 快速退格回到已完成关键词时立即取消在途旧请求，防止晚到结果反向覆盖当前列表
                searchTask?.cancel()
                searchTask = nil
                inFlightQuery = ""
                isSearching = false
                return
            }
            if isSearching && trimmed == inFlightQuery {
                return
            }
        }

        searchTask?.cancel()
        searchTask = Task {
            if !immediate {
                try? await Task.sleep(for: .milliseconds(350))
            }
            guard !Task.isCancelled else { return }
            inFlightQuery = trimmed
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
                completedQuery = trimmed
            } catch {
                guard !Task.isCancelled else { return }
                searchError = "搜索请求超时，请检查手机网络后重试。"
            }
            if inFlightQuery == trimmed {
                inFlightQuery = ""
            }
            isSearching = false
        }
    }
}
