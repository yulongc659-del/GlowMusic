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
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var navPath = NavigationPath()

    private var isRegularWidth: Bool {
        horizontalSizeClass == .regular && verticalSizeClass == .regular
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
    /// 统一请求代次：防抖等待与在途网络共享同一递增 ID，任何输入变化/退格/切区都会立即作废旧任务
    @State private var activeQueryID: UInt64 = 0
    /// 当前结果所属的「标准化关键词 + 商店地区」上下文键
    @State private var activeContextKey: String = ""
    @State private var loadedPlatforms: Set<SearchSourceFilter> = []
    @State private var failedPlatforms: Set<SearchSourceFilter> = []
    @State private var pendingPlatforms: Set<SearchSourceFilter> = []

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
                    // 顶部栏：
                    // - iPad 宽屏：去掉「搜索」大标题，左侧拉长液态玻璃搜索框，右侧放置设置按钮（与原版图 1 齐平）
                    // - iPhone 紧凑宽：顶部「搜索」34pt 大标题与右侧设置齿轮水平齐平
                    if isRegularWidth {
                        HStack(spacing: 12) {
                            HStack(spacing: 10) {
                                Image(systemName: "magnifyingglass")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(.secondary)
                                TextField("艺人、歌曲、歌单以及更多内容", text: $query)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .submitLabel(.search)
                                    .onSubmit {
                                        handleSearchSubmit()
                                    }
                                if !query.isEmpty {
                                    Button {
                                        query = ""
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.system(size: 16))
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("清除搜索词")
                                }
                            }
                            .padding(.horizontal, 16)
                            .frame(height: 44)
                            .frame(maxWidth: .infinity)
                            .glassEffect(.regular.interactive(), in: .capsule)

                            Button {
                                showSettingsSheet = true
                            } label: {
                                Image(systemName: "gearshape.fill")
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular.interactive(), in: .circle)
                            .accessibilityLabel("播放器设置")
                        }
                        .padding(.horizontal, horizontalPad)
                        .padding(.top, 4)
                    } else {
                        HStack(alignment: .center) {
                            Text("搜索")
                                .font(.system(size: 34, weight: .bold))
                                .foregroundStyle(.primary)
                            Spacer()
                            Button {
                                showSettingsSheet = true
                            } label: {
                                Image(systemName: "gearshape.fill")
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .frame(width: 40, height: 40)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular.interactive(), in: .circle)
                            .accessibilityLabel("播放器设置")
                        }
                        .padding(.horizontal, horizontalPad)
                        .padding(.top, 6)
                    }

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
                .padding(.top, 0)
                .padding(.bottom, 130)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(isRegularWidth ? .visible : .hidden, for: .navigationBar)
            .navigationDestinationForArtistSongs()
            .navigationDestination(for: CatalogCard.self) { card in
                CatalogCardDestinationView(card: card)
            }
            .navigationDestination(for: CatalogRouteTarget.self) { target in
                CatalogRouteDestinationView(target: target)
            }
            .modifier(CompactSearchableModifier(
                isEnabled: !isRegularWidth,
                query: $query,
                prompt: "歌曲、艺人、歌单",
                onSubmit: handleSearchSubmit
            ))
            .onChange(of: query) { _, _ in
                if skipNextDebouncedSearch {
                    skipNextDebouncedSearch = false
                    return
                }
                triggerSearch(immediate: false)
            }
            .onChange(of: player.bridgeSettings.storefront) { _, _ in
                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                triggerSearch(immediate: true, force: true)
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
        .onChange(of: player.pendingRouteTarget, initial: true) { _, target in
            consumePendingRouteIfActive(target)
        }
        .onChange(of: isSelectedTab) { _, selected in
            if selected {
                consumePendingRouteIfActive(player.pendingRouteTarget)
                if !query.isEmpty && !isSearching { triggerSearch(immediate: true) }
            }
        }
        .onDisappear {
            // 从搜索结果压入子页面时 NavigationStack 仍在，继续接收慢平台。
            activeQueryID &+= 1
            searchTask?.cancel()
            searchTask = nil
            pendingPlatforms.removeAll()
            isSearching = false
        }
    }

    private func handleSearchSubmit() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        player.recordSearchHistory(trimmed)
        dismissKeyboard()
        let ctxKey = currentSearchContextKey(for: trimmed)
        let needed = targetPlatforms(for: sourceFilter)
        // 若当前词+地区下目标平台均已成功或正在请求中，直接收起键盘展示结果，不再闪烁重刷
        if ctxKey == activeContextKey {
            let allLoaded = needed.allSatisfy { loadedPlatforms.contains($0) }
            if allLoaded && searchError == nil {
                return
            }
            let allInFlightOrLoaded = needed.allSatisfy { loadedPlatforms.contains($0) || pendingPlatforms.contains($0) }
            if isSearching && allInFlightOrLoaded {
                return
            }
        }
        triggerSearch(immediate: true)
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func consumePendingRouteIfActive(_ target: CatalogRouteTarget?) {
        guard isSelectedTab, let target, player.pendingRouteTarget == target else { return }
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
        let topArtists = curatedSearchArtists
        let songs = filteredSongs
        let hasVisibleContent = !topArtists.isEmpty || !songs.isEmpty
        let needed = Set(targetPlatforms(for: sourceFilter))
        let remainingPending = pendingPlatforms.intersection(needed)
        let failedForCurrent = failedPlatforms.intersection(needed)
        let succeededForCurrent = loadedPlatforms.intersection(needed)

        return VStack(alignment: .leading, spacing: 14) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(SearchSourceFilter.allCases) { filter in
                        GlassFilterChip(title: filter.label, isSelected: sourceFilter == filter) {
                            sourceFilter = filter
                            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                if searchResult != nil {
                                    player.recordSearchHistory(trimmed)
                                }
                                // 若目标平台尚未拉取，按需增量补查缺失来源；已拉取的来源本地零延迟秒切
                                let targetSet = targetPlatforms(for: filter)
                                let ctxKey = currentSearchContextKey(for: trimmed)
                                let needsFetch = (ctxKey != activeContextKey)
                                    || targetSet.contains(where: { !loadedPlatforms.contains($0) && !pendingPlatforms.contains($0) })
                                if needsFetch {
                                    triggerSearch(immediate: true, force: false)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 2)
            }
            .scrollClipDisabled()

            if hasVisibleContent {
                if !remainingPending.isEmpty || !failedForCurrent.isEmpty {
                    HStack(spacing: 8) {
                        if !remainingPending.isEmpty {
                            ProgressView()
                                .controlSize(.mini)
                            Text("正在加载其余平台…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else if !failedForCurrent.isEmpty {
                            Text("部分平台连接失败")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("重试失败平台") { triggerSearch(immediate: true) }
                                .font(.caption.weight(.medium))
                                .fixedSize()
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, horizontalPad)
                }

                LazyVStack(spacing: 0) {
                    // 极简竖排样式：最上方仅放最精准匹配的 1–2 位正牌艺人行
                    ForEach(topArtists, id: \.compositeKey) { artist in
                        searchArtistRow(artist)
                        Divider().padding(.leading, horizontalPad + 66)
                    }

                    // 紧接着干净的歌曲列表行（流式增量补齐时追加在尾部，保证首屏已展示行位置稳定防误点）
                    if isRegularWidth {
                        LazyVGrid(columns: regularSongColumns, spacing: 8) {
                            ForEach(Array(songs.enumerated()), id: \.offset) { idx, track in
                                searchTrackRow(track: track, index: idx, allSongs: songs)
                            }
                        }
                        .padding(.horizontal, horizontalPad)
                        .padding(.top, topArtists.isEmpty ? 0 : 8)
                    } else {
                        ForEach(Array(songs.enumerated()), id: \.offset) { idx, track in
                            searchTrackRow(track: track, index: idx, allSongs: songs)
                                .padding(.horizontal, horizontalPad)
                            if idx < songs.count - 1 {
                                Divider().padding(.leading, horizontalPad + 66)
                            }
                        }
                    }
                }
            } else if isSearching || !remainingPending.isEmpty {
                HStack {
                    Spacer()
                    ProgressView(sourceFilter == .all ? "正在搜索…" : "正在搜索 \(sourceFilter.label)…")
                    Spacer()
                }
                .padding(.top, 28)
            } else if !failedForCurrent.isEmpty && succeededForCurrent.isEmpty {
                VStack(spacing: 12) {
                    Text(searchError ?? "搜索请求失败，请检查网络后重试")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    GlassCapsuleActionButton(title: "重试搜索", systemImage: "arrow.clockwise") {
                        triggerSearch(immediate: true, force: true)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 24)
            } else if !failedForCurrent.isEmpty {
                VStack(spacing: 12) {
                    Text("部分平台连接失败，暂未找到匹配的艺人或歌曲")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    GlassCapsuleActionButton(title: "重试失败平台", systemImage: "arrow.clockwise") {
                        triggerSearch(immediate: true)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 24)
            } else {
                Text("没有找到匹配的艺人或歌曲")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 32)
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

    /// 精选最匹配的 1–2 位正牌艺人：按关键词精准匹配度优先，去重同名，过滤带奇怪符号的仿冒号（如 “周杰伦.”、“周杰伦👑”）
    private var curatedSearchArtists: [CatalogCard] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let raw = filteredArtists
        guard !raw.isEmpty else { return [] }

        let ranked = raw.sorted { a, b in
            let aName = a.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let bName = b.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let aExact = (aName == q)
            let bExact = (bName == q)
            if aExact != bExact { return aExact }
            let aHasArt = !a.artworkUrl.isEmpty
            let bHasArt = !b.artworkUrl.isEmpty
            if aHasArt != bHasArt { return aHasArt }
            return aName.count < bName.count
        }

        var result: [CatalogCard] = []
        var seenNames = Set<String>()
        for item in ranked {
            let norm = item.title
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: .punctuationCharacters.union(.symbols))
                .lowercased()
            guard !norm.isEmpty else { continue }
            // 若已有完全匹配的同名正牌艺人，跳过其余重名或加符号后缀的仿冒账号
            if seenNames.contains(norm) { continue }
            if !q.isEmpty, result.first?.title.lowercased() == q, norm != q {
                continue
            }
            seenNames.insert(norm)
            result.append(item)
            if result.count >= 2 { break }
        }
        return result
    }

    /// 原版同款极简艺人行：54×54 圆形头像 + 艺人名 + 「艺人」副标题 + 右箭头
    private func searchArtistRow(_ card: CatalogCard) -> some View {
        NavigationLink(value: card) {
            HStack(spacing: 14) {
                ArtworkImageView(
                    urlString: card.artworkUrl,
                    cornerRadius: 27,
                    bridgeBaseURL: player.bridgeBaseURL,
                    maxPixelSize: 200
                )
                .frame(width: 54, height: 54)
                .clipShape(Circle())

                VStack(alignment: .leading, spacing: 3) {
                    Text(card.title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("艺人")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, horizontalPad)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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

    private func searchTrackRow(track: TrackItem, index: Int, allSongs: [TrackItem]) -> some View {
        let fav = player.isTrackFavorite(track)
        return HStack(spacing: 14) {
            Button {
                dismissKeyboard()
                player.recordSearchHistory(query)
                player.playTrack(track, inQueue: allSongs, at: index, openFullPlayer: true)
            } label: {
                HStack(spacing: 14) {
                    ArtworkImageView(
                        urlString: track.artworkUrl,
                        cornerRadius: 8,
                        bridgeBaseURL: player.bridgeBaseURL
                    )
                    .frame(width: 54, height: 54)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.title)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        HStack(spacing: 5) {
                            Text("歌曲 · \(track.artist)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Text(track.backendBadge)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(Color.secondary.opacity(0.12)))
                        }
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
                size: 32,
                iconFont: .system(size: 13, weight: .semibold),
                foreground: fav ? Color.accentColor : .secondary,
                isActive: fav,
                activeTint: Color.accentColor.opacity(0.16)
            ) {
                _ = player.toggleTrackFavorite(track)
            }
        }
        .padding(.vertical, 9)
    }

    private func currentSearchContextKey(for trimmedQuery: String) -> String {
        "\(trimmedQuery.lowercased())|\(player.bridgeSettings.storefront.rawValue)"
    }

    private func targetPlatforms(for filter: SearchSourceFilter) -> [SearchSourceFilter] {
        filter == .all ? SearchSourceFilter.concretePlatforms : [filter]
    }

    private func applyProgressiveUpdate(_ update: CatalogSearchSourceUpdate) {
        pendingPlatforms.remove(update.platform)
        if update.succeeded {
            loadedPlatforms.insert(update.platform)
            failedPlatforms.remove(update.platform)
        } else {
            failedPlatforms.insert(update.platform)
            if searchError == nil, let msg = update.errorMessage, !msg.isEmpty {
                searchError = msg
            }
            return
        }

        var current = searchResult ?? CatalogSearchResult(
            backend: sourceFilter.rawValue,
            songs: [],
            playlists: [],
            albums: [],
            artists: [],
            byPlatform: CatalogSearchPlatformBuckets(netease: nil, qq: nil, kugou: nil, itunes: nil)
        )
        var buckets = current.byPlatform ?? CatalogSearchPlatformBuckets(netease: nil, qq: nil, kugou: nil, itunes: nil)
        switch update.platform {
        case .netease: buckets.netease = update.bucket
        case .qq: buckets.qq = update.bucket
        case .kugou: buckets.kugou = update.bucket
        case .itunes: buckets.itunes = update.bucket
        case .all: break
        }
        current.byPlatform = buckets

        // 增量追加曲目而非整表重排，保持首屏已展示条目位置稳定，防止慢平台插入导致误点
        let existingSongKeys = Set(current.songs.map(\.canonicalKey))
        var seenSongs = existingSongKeys
        for track in update.bucket.songs ?? [] {
            if seenSongs.insert(track.canonicalKey).inserted {
                current.songs.append(track)
            }
        }

        var seenArtists = Set(current.artists.map(\.compositeKey))
        for artist in update.bucket.artists ?? [] {
            if seenArtists.insert(artist.compositeKey).inserted {
                current.artists.append(artist)
            }
        }
        searchResult = current
        if update.succeeded {
            searchError = nil
        }
    }

    private func triggerSearch(immediate: Bool, force: Bool = false) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // 每次输入或切换立即递增唯一 queryID 并取消旧任务，彻底杜绝 A→AB→A 快速退格导致的旧结果回写竞态
        activeQueryID &+= 1
        let requestID = activeQueryID
        searchTask?.cancel()
        searchTask = nil

        guard !trimmed.isEmpty else {
            activeContextKey = ""
            searchResult = nil
            searchError = nil
            loadedPlatforms.removeAll()
            failedPlatforms.removeAll()
            pendingPlatforms.removeAll()
            isSearching = false
            return
        }

        let ctxKey = currentSearchContextKey(for: trimmed)
        let targetList = targetPlatforms(for: sourceFilter)
        let isSameContext = (ctxKey == activeContextKey)

        if !force && isSameContext {
            let missing = targetList.filter { !loadedPlatforms.contains($0) }
            if missing.isEmpty && failedPlatforms.intersection(targetList).isEmpty {
                pendingPlatforms.removeAll()
                isSearching = false
                return
            }
        }

        let platformsToFetch: [SearchSourceFilter]
        if force || !isSameContext {
            platformsToFetch = targetList
        } else {
            platformsToFetch = targetList.filter { !loadedPlatforms.contains($0) }
        }
        guard !platformsToFetch.isEmpty else {
            pendingPlatforms.removeAll()
            isSearching = false
            return
        }

        let storefront = player.bridgeSettings.storefront
        let shouldResetForNewContext = force || !isSameContext

        // 若是新关键词/新地区且立即发起，立刻清理旧上下文并展示加载态；防抖阶段先保留旧上下文直到真正发出前再切换
        if immediate {
            if shouldResetForNewContext {
                activeContextKey = ctxKey
                searchResult = nil
                searchError = nil
                loadedPlatforms.removeAll()
                failedPlatforms.removeAll()
            } else {
                searchError = nil
            }
            pendingPlatforms = Set(platformsToFetch)
            isSearching = true
        }

        searchTask = Task {
            if !immediate {
                try? await Task.sleep(for: .milliseconds(350))
            }
            guard !Task.isCancelled, activeQueryID == requestID else { return }

            if !immediate {
                if shouldResetForNewContext {
                    activeContextKey = ctxKey
                    searchResult = nil
                    searchError = nil
                    loadedPlatforms.removeAll()
                    failedPlatforms.removeAll()
                } else {
                    searchError = nil
                }
                pendingPlatforms = Set(platformsToFetch)
                isSearching = true
            }

            let stream = player.searchCatalogProgressive(
                platforms: platformsToFetch,
                query: trimmed,
                storefront: storefront,
                scope: .songsAndArtists
            )
            for await update in stream {
                guard !Task.isCancelled, activeQueryID == requestID else { return }
                applyProgressiveUpdate(update)
            }

            guard !Task.isCancelled, activeQueryID == requestID else { return }
            pendingPlatforms.subtract(platformsToFetch)
            if loadedPlatforms.intersection(targetList).isEmpty && !failedPlatforms.intersection(targetList).isEmpty {
                if searchError == nil {
                    searchError = "搜索请求失败，请检查手机网络后重试。"
                }
            }
            isSearching = !pendingPlatforms.isEmpty
        }
    }
}

/// 仅在紧凑宽（iPhone）挂载系统 `.searchable`（与底栏搜索胶囊联动）；iPad 宽屏使用顶部拉长搜索框 + 右侧设置按钮，避免搜索条缩到右上角
private struct CompactSearchableModifier: ViewModifier {
    let isEnabled: Bool
    @Binding var query: String
    let prompt: String
    let onSubmit: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content
                .searchable(text: $query, prompt: prompt)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onSubmit(of: .search) {
                    onSubmit()
                }
        } else {
            content
        }
    }
}
