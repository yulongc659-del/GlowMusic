import SwiftUI
import UniformTypeIdentifiers

/// 资料库内部二级页面路由
private enum LibraryHubRoute: Hashable {
    case platformLikedHub
    case platformPlaylistsHub
}

/// 资料库 Tab：
/// - 顶部保持原版极简列表：喜爱歌曲 / 最近播放 / 平台我喜欢 / 平台歌单（不再在首页冗长展开）
/// - 点进「平台我喜欢」分开展示 网易云 / QQ 音乐 / 酷狗 三个独立喜欢列表
/// - 点进「平台歌单」按三平台分组展示各自的自建与收藏歌单
/// - 下方直接展示清爽的「最近添加」封面网格
struct LibraryView: View {
    @Environment(PlayerStore.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @Binding var selectedTab: AppTab
    var isSelectedTab: Bool = false

    @State private var navPath = NavigationPath()
    @State private var showImportPicker = false
    @State private var showExportSheet = false
    @State private var showSettingsSheet = false
    @State private var exportDocument: LibraryJSONDocument?
    @State private var toastMessage: String?

    private var isRegularWidth: Bool {
        horizontalSizeClass == .regular
    }

    private var horizontalPad: CGFloat {
        isRegularWidth ? 28 : 16
    }

    private var columns: [GridItem] {
        if isRegularWidth {
            return [GridItem(.adaptive(minimum: 168, maximum: 220), spacing: 20)]
        }
        return [
            GridItem(.flexible(), spacing: 16),
            GridItem(.flexible(), spacing: 16),
        ]
    }

    private var totalPlatformPlaylistsCount: Int {
        SyncPlatform.allCases.reduce(0) { acc, p in
            guard isLoggedIn(p), let snap = player.mirrorStore.snapshot(for: p) else { return acc }
            return acc + snap.createdPlaylists.count + snap.collectedPlaylists.count
        }
    }

    private var loggedInPlatformCount: Int {
        SyncPlatform.allCases.filter { isLoggedIn($0) }.count
    }

    var body: some View {
        NavigationStack(path: $navPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if let toastMessage {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Text(toastMessage)
                                .font(.caption.weight(.medium))
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .glassEffect(.regular, in: .capsule)
                        .padding(.horizontal, horizontalPad)
                    }

                    // 顶部极简 4 项入口：喜爱歌曲 / 最近播放 / 平台我喜欢（收起）/ 平台歌单（收起）
                    VStack(spacing: 0) {
                        NavigationLink {
                            LibraryTrackListView(
                                title: "喜爱歌曲",
                                tracks: library.favorites,
                                emptyText: "还没有收藏歌曲，去搜索或在播放页点亮星标即可加入。"
                            )
                        } label: {
                            libraryQuickRow(
                                icon: "star.fill",
                                iconColor: .accentColor,
                                title: "喜爱歌曲",
                                subtitle: nil,
                                trailingText: library.favorites.count > 0 ? "\(library.favorites.count)" : nil,
                                isLoading: false
                            )
                        }
                        .buttonStyle(.plain)

                        Divider().padding(.leading, 56)

                        NavigationLink {
                            LibraryTrackListView(
                                title: "最近播放",
                                tracks: library.recent,
                                emptyText: "播放过的歌曲会记录在这里。"
                            )
                        } label: {
                            libraryQuickRow(
                                icon: "clock.arrow.circlepath",
                                iconColor: .accentColor,
                                title: "最近播放",
                                subtitle: nil,
                                trailingText: library.recent.count > 0 ? "\(library.recent.count)" : nil,
                                isLoading: false
                            )
                        }
                        .buttonStyle(.plain)

                        Divider().padding(.leading, 56)

                        NavigationLink(value: LibraryHubRoute.platformLikedHub) {
                            libraryQuickRow(
                                icon: "heart.text.square.fill",
                                iconColor: .accentColor,
                                title: "平台我喜欢",
                                subtitle: loggedInPlatformCount > 0 ? "网易云 · QQ 音乐 · 酷狗" : "点击登录同步各平台喜欢列表",
                                trailingText: loggedInPlatformCount > 0 ? "\(loggedInPlatformCount)/3" : nil,
                                isLoading: !player.mirrorStore.loadingPlatforms.isEmpty
                            )
                        }
                        .buttonStyle(.plain)

                        Divider().padding(.leading, 56)

                        NavigationLink(value: LibraryHubRoute.platformPlaylistsHub) {
                            libraryQuickRow(
                                icon: "music.note.list",
                                iconColor: .accentColor,
                                title: "平台歌单",
                                subtitle: nil,
                                trailingText: totalPlatformPlaylistsCount > 0 ? "\(totalPlatformPlaylistsCount)" : nil,
                                isLoading: false
                            )
                        }
                        .buttonStyle(.plain)
                    }
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color(.secondarySystemGroupedBackground))
                    )
                    .padding(.horizontal, horizontalPad)

                    // 下方直接呈现原版清爽「最近添加」封面网格
                    VStack(alignment: .leading, spacing: 14) {
                        Text("最近添加")
                            .font(.title3.bold())
                            .padding(.horizontal, horizontalPad)

                        if library.favorites.isEmpty {
                            emptyLibraryCard
                        } else {
                            LazyVGrid(columns: columns, spacing: 20) {
                                NavigationLink {
                                    LibraryTrackListView(
                                        title: "喜爱歌曲",
                                        tracks: library.favorites,
                                        emptyText: "暂无收藏曲目"
                                    )
                                } label: {
                                    VStack(alignment: .leading, spacing: 6) {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .fill(Color(.secondarySystemGroupedBackground))
                                                .aspectRatio(1, contentMode: .fit)
                                            Image(systemName: "star.fill")
                                                .font(.system(size: 64))
                                                .foregroundStyle(Color.accentColor)
                                        }
                                        Text("喜爱歌曲")
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text("\(library.favorites.count) 首 · Glow Music")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                .buttonStyle(.plain)
                                .hoverEffect(.lift)

                                ForEach(library.favorites) { track in
                                    Button {
                                        player.playTrack(track, inQueue: library.favorites, openFullPlayer: true)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 6) {
                                            ArtworkImageView(
                                                urlString: track.artworkUrl,
                                                cornerRadius: 12,
                                                bridgeBaseURL: player.bridgeBaseURL
                                            )
                                            .aspectRatio(1, contentMode: .fit)
                                            Text(track.title)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text(track.artist)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .hoverEffect(.lift)
                                    .contextMenu {
                                        Button("立即播放", systemImage: "play.fill") {
                                            player.playTrack(track, inQueue: library.favorites, openFullPlayer: true)
                                        }
                                        Button("前往艺人", systemImage: "music.mic") {
                                            player.navigateToArtist(from: track)
                                        }
                                        if !track.album.isEmpty {
                                            Button("前往专辑", systemImage: "square.stack") {
                                                player.navigateToAlbum(from: track)
                                            }
                                        }
                                        Button("取消喜欢（同步原平台）", systemImage: "star.slash", role: .destructive) {
                                            let msg = player.favoriteCoordinator.setFavorite(false, for: track)
                                            showToast(msg)
                                        }
                                        Button("仅从本机移除", systemImage: "trash", role: .destructive) {
                                            player.removeLocalFavoriteOnly(track)
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, horizontalPad)
                        }
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 130)
            }
            .navigationTitle("资料库")
            .navigationDestination(for: LibraryHubRoute.self) { route in
                switch route {
                case .platformLikedHub:
                    PlatformLikedHubView(showSettingsSheet: $showSettingsSheet)
                case .platformPlaylistsHub:
                    PlatformPlaylistsHubView(showSettingsSheet: $showSettingsSheet)
                }
            }
            .navigationDestination(for: CatalogCard.self) { card in
                CatalogCardDestinationView(card: card)
            }
            .navigationDestination(for: CatalogRouteTarget.self) { target in
                CatalogRouteDestinationView(target: target)
            }
            .navigationDestination(for: SyncPlatform.self) { platform in
                PlatformLikedTracksView(platform: platform)
            }
            .onChange(of: player.pendingRouteTarget) { _, target in
                consumePendingRouteIfActive(target)
            }
            .onAppear {
                consumePendingRouteIfActive(player.pendingRouteTarget)
                Task { await player.mirrorStore.refreshAllLoggedIn(force: false) }
            }
            .refreshable {
                await player.mirrorStore.refreshAllLoggedIn(force: true)
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showImportPicker = true
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .accessibilityLabel("导入收藏备份")

                    Button {
                        if let data = try? library.exportBackupData() {
                            exportDocument = LibraryJSONDocument(data: data)
                            showExportSheet = true
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .accessibilityLabel("导出收藏备份")
                }
            }
            .sheet(isPresented: $showSettingsSheet) {
                SettingsSheetView()
            }
            .fileImporter(isPresented: $showImportPicker, allowedContentTypes: [.json]) { result in
                switch result {
                case .success(let url):
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url),
                       let stats = try? library.importBackupData(data, replace: false) {
                        showToast("已导入 \(stats.addedFavorites) 首收藏、\(stats.addedRecent) 条最近播放")
                    } else {
                        showToast("导入失败：请选择有效的 am-lyric-library-backup JSON 文件")
                    }
                case .failure:
                    break
                }
            }
            .fileExporter(
                isPresented: $showExportSheet,
                document: exportDocument,
                contentType: .json,
                defaultFilename: "am-lyric-library-backup"
            ) { result in
                if case .success = result {
                    showToast("收藏备份已导出")
                }
            }
        }
    }

    private func consumePendingRouteIfActive(_ target: CatalogRouteTarget?) {
        guard isSelectedTab, let target else { return }
        player.pendingRouteTarget = nil
        navPath.append(target)
    }

    private func isLoggedIn(_ platform: SyncPlatform) -> Bool {
        switch platform {
        case .netease: return player.accounts.netease.loggedIn
        case .qq: return player.accounts.qq.loggedIn
        case .kugou: return player.accounts.kugou.loggedIn
        }
    }

    private func libraryQuickRow(
        icon: String,
        iconColor: Color,
        title: String,
        subtitle: String?,
        trailingText: String?,
        isLoading: Bool
    ) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(iconColor)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            if isLoading {
                ProgressView()
                    .controlSize(.small)
            } else if let trailingText, !trailingText.isEmpty {
                Text(trailingText)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .contentShape(Rectangle())
    }

    private var emptyLibraryCard: some View {
        VStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color(.secondarySystemGroupedBackground))
                    .frame(width: 88, height: 88)
                Image(systemName: "star.fill")
                    .font(.system(size: 38))
                    .foregroundStyle(Color.accentColor.opacity(0.85))
            }

            Text("本地收藏还是空的")
                .font(.headline)

            Text("你可以从上方「平台我喜欢 / 平台歌单」直接听各平台歌单，或在播放页点星标收藏并同步到原平台。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)

            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    GlassCapsuleActionButton(
                        title: "去搜索收藏",
                        systemImage: "magnifyingglass",
                        tint: .accentColor,
                        prominent: true
                    ) {
                        selectedTab = .search
                    }

                    GlassCapsuleActionButton(
                        title: "导入备份",
                        systemImage: "square.and.arrow.down"
                    ) {
                        showImportPicker = true
                    }
                }
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .padding(.horizontal, 16)
    }

    private func showToast(_ text: String) {
        withAnimation { toastMessage = text }
        Task {
            try? await Task.sleep(for: .seconds(3))
            if toastMessage == text {
                withAnimation { toastMessage = nil }
            }
        }
    }
}

// MARK: - 二级页：平台我喜欢（三个平台的喜欢列表完全分开独立展示）

struct PlatformLikedHubView: View {
    @Environment(PlayerStore.self) private var player
    @Binding var showSettingsSheet: Bool

    var body: some View {
        List {
            Section {
                ForEach(SyncPlatform.allCases) { platform in
                    platformRow(platform)
                }
            } footer: {
                Text("三个平台的喜欢列表相互独立，互不混排；在任意歌曲上点亮或取消星标时，会自动同步回对应的原平台账号。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("平台我喜欢")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await player.mirrorStore.refreshAllLoggedIn(force: true) }
                } label: {
                    if !player.mirrorStore.loadingPlatforms.isEmpty {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .accessibilityLabel("刷新三平台喜欢列表")
            }
        }
        .refreshable {
            await player.mirrorStore.refreshAllLoggedIn(force: true)
        }
        .task {
            await player.mirrorStore.refreshAllLoggedIn(force: false)
        }
    }

    @ViewBuilder
    private func platformRow(_ platform: SyncPlatform) -> some View {
        let loggedIn = isLoggedIn(platform)
        let snap = player.mirrorStore.snapshot(for: platform)
        let loading = player.mirrorStore.isLoading(platform)
        let err = player.mirrorStore.errorMessage(for: platform)
        let count = snap?.likedTracks.count ?? 0

        if loggedIn {
            NavigationLink(value: platform) {
                HStack(spacing: 14) {
                    Image(systemName: platform.systemIcon)
                        .font(.title2)
                        .foregroundStyle(platformAccentColor(platform))
                        .frame(width: 30)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(platform.likedListTitle)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                        Text(err ?? nickname(for: platform))
                            .font(.caption)
                            .foregroundStyle(err == nil ? Color.secondary : Color.orange)
                            .lineLimit(1)
                    }

                    Spacer()

                    if loading {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("\(count) 首")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }
        } else {
            Button {
                showSettingsSheet = true
            } label: {
                HStack(spacing: 14) {
                    Image(systemName: platform.systemIcon)
                        .font(.title2)
                        .foregroundStyle(platformAccentColor(platform).opacity(0.5))
                        .frame(width: 30)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(platform.likedListTitle)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                        Text("未登录 · 点击前往扫码绑定")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Text("去登录")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                }
                .padding(.vertical, 4)
            }
            .buttonStyle(.plain)
        }
    }

    private func isLoggedIn(_ platform: SyncPlatform) -> Bool {
        switch platform {
        case .netease: return player.accounts.netease.loggedIn
        case .qq: return player.accounts.qq.loggedIn
        case .kugou: return player.accounts.kugou.loggedIn
        }
    }

    private func nickname(for platform: SyncPlatform) -> String {
        switch platform {
        case .netease: return player.accounts.netease.nickname
        case .qq: return player.accounts.qq.nickname
        case .kugou: return player.accounts.kugou.nickname
        }
    }

    private func platformAccentColor(_ platform: SyncPlatform) -> Color {
        switch platform {
        case .netease: return Color(hex: "#E60026")
        case .qq: return Color(hex: "#12B76A")
        case .kugou: return Color(hex: "#2589FF")
        }
    }
}

// MARK: - 二级页：平台歌单（按网易云 / QQ 音乐 / 酷狗分组展示全部自建与收藏歌单）

struct PlatformPlaylistsHubView: View {
    @Environment(PlayerStore.self) private var player
    @Binding var showSettingsSheet: Bool

    private var hasAnyLoggedIn: Bool {
        SyncPlatform.allCases.contains { isLoggedIn($0) }
    }

    var body: some View {
        Group {
            if !hasAnyLoggedIn {
                ContentUnavailableView {
                    Label("未登录音乐平台", systemImage: "music.note.list")
                } description: {
                    Text("登录后即可在此浏览并直接播放网易云、QQ 音乐、酷狗概念版的自建与收藏歌单。")
                } actions: {
                    GlassCapsuleActionButton(title: "前往登录", systemImage: "qrcode", tint: .accentColor, prominent: true) {
                        showSettingsSheet = true
                    }
                }
            } else {
                List {
                    ForEach(SyncPlatform.allCases) { platform in
                        if isLoggedIn(platform) {
                            let snap = player.mirrorStore.snapshot(for: platform)
                            let playlists = (snap?.createdPlaylists ?? []) + (snap?.collectedPlaylists ?? [])
                            Section {
                                if player.mirrorStore.isLoading(platform) && playlists.isEmpty {
                                    HStack(spacing: 10) {
                                        ProgressView().controlSize(.small)
                                        Text("正在同步\(platform.displayName)歌单…")
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                    }
                                } else if playlists.isEmpty {
                                    Text("暂无自建或收藏歌单")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                } else {
                                    ForEach(playlists) { card in
                                        NavigationLink(value: card) {
                                            HStack(spacing: 12) {
                                                ArtworkImageView(
                                                    urlString: card.artworkUrl,
                                                    cornerRadius: 8,
                                                    bridgeBaseURL: player.bridgeBaseURL
                                                )
                                                .frame(width: 52, height: 52)
                                                VStack(alignment: .leading, spacing: 3) {
                                                    Text(card.title)
                                                        .font(.body.weight(.medium))
                                                        .foregroundStyle(.primary)
                                                        .lineLimit(1)
                                                    Text(card.subtitle)
                                                        .font(.caption)
                                                        .foregroundStyle(.secondary)
                                                        .lineLimit(1)
                                                }
                                            }
                                            .padding(.vertical, 2)
                                        }
                                    }
                                }
                            } header: {
                                Text("\(platform.displayName)（\(playlists.count)）")
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .safeAreaPadding(.bottom, 110)
            }
        }
        .navigationTitle("平台歌单")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await player.mirrorStore.refreshAllLoggedIn(force: true) }
                } label: {
                    if !player.mirrorStore.loadingPlatforms.isEmpty {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .accessibilityLabel("刷新平台歌单")
            }
        }
        .refreshable {
            await player.mirrorStore.refreshAllLoggedIn(force: true)
        }
        .task {
            await player.mirrorStore.refreshAllLoggedIn(force: false)
        }
    }

    private func isLoggedIn(_ platform: SyncPlatform) -> Bool {
        switch platform {
        case .netease: return player.accounts.netease.loggedIn
        case .qq: return player.accounts.qq.loggedIn
        case .kugou: return player.accounts.kugou.loggedIn
        }
    }
}

// MARK: - 单平台「我喜欢」完整曲目页（独立分开展示、保留原序与重复项、支持直接播放与下拉同步）

struct PlatformLikedTracksView: View {
    let platform: SyncPlatform
    @Environment(PlayerStore.self) private var player

    private var snapshot: PlatformLibrarySnapshot? {
        player.mirrorStore.snapshot(for: platform)
    }

    private var tracks: [TrackItem] {
        snapshot?.likedTracks ?? []
    }

    private var isLoading: Bool {
        player.mirrorStore.isLoading(platform)
    }

    private var errorMsg: String? {
        player.mirrorStore.errorMessage(for: platform)
    }

    var body: some View {
        Group {
            if isLoading && tracks.isEmpty {
                ProgressView("正在同步\(platform.displayName)「我喜欢」…")
            } else if tracks.isEmpty {
                ContentUnavailableView {
                    Label(platform.likedListTitle, systemImage: platform.systemIcon)
                } description: {
                    Text(errorMsg ?? "该账号下暂未读取到喜欢的歌曲，可下拉刷新重试。")
                } actions: {
                    GlassCapsuleActionButton(title: "重新同步", systemImage: "arrow.clockwise") {
                        Task { await player.mirrorStore.refresh(platform: platform, force: true) }
                    }
                }
            } else {
                List {
                    Section {
                        GlassEffectContainer(spacing: 12) {
                            HStack(spacing: 12) {
                                GlassCapsuleActionButton(
                                    title: "播放全部",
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
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                    } header: {
                        HStack {
                            Text("\(tracks.count) 首歌曲 · 与\(platform.displayName)同步")
                            if let err = errorMsg {
                                Spacer()
                                Text(err)
                                    .foregroundStyle(.orange)
                            }
                        }
                        .font(.caption)
                    }

                    Section {
                        // 使用偏移量索引作为 ForEach ID，完整保留原平台歌单顺序与重复条目
                        ForEach(Array(tracks.enumerated()), id: \.offset) { _, track in
                            let isCurrent = player.currentTrack?.canonicalKey == track.canonicalKey
                            let liked = player.isTrackFavorite(track)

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
                                    if !track.album.isEmpty {
                                        Button {
                                            player.navigateToAlbum(from: track)
                                        } label: {
                                            Label("前往专辑", systemImage: "square.stack")
                                        }
                                    }
                                }

                                ListRowCircleIconButton(
                                    systemImage: liked ? "star.fill" : "star",
                                    size: 34,
                                    iconFont: .system(size: 13, weight: .semibold),
                                    foreground: liked ? Color.accentColor : .secondary,
                                    isActive: liked,
                                    activeTint: Color.accentColor.opacity(0.16)
                                ) {
                                    _ = player.toggleTrackFavorite(track)
                                }
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .safeAreaPadding(.bottom, 110)
            }
        }
        .navigationTitle(platform.likedListTitle)
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await player.mirrorStore.refresh(platform: platform, force: true) }
                } label: {
                    if isLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .accessibilityLabel("刷新\(platform.displayName)喜欢列表")
            }
        }
        .refreshable {
            await player.mirrorStore.refresh(platform: platform, force: true)
        }
        .task {
            await player.mirrorStore.refresh(platform: platform, force: false)
        }
    }
}

struct LibraryTrackListView: View {
    let title: String
    let tracks: [TrackItem]
    let emptyText: String

    @Environment(PlayerStore.self) private var player
    @Environment(LibraryStore.self) private var library

    var body: some View {
        Group {
            if tracks.isEmpty {
                ContentUnavailableView(title, systemImage: "music.note", description: Text(emptyText))
            } else {
                List {
                    Section {
                        GlassEffectContainer(spacing: 12) {
                            HStack(spacing: 12) {
                                GlassCapsuleActionButton(
                                    title: "播放全部",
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
                                    let list = tracks.shuffled()
                                    player.isShuffled = true
                                    player.playTrack(list[0], inQueue: list, openFullPlayer: true)
                                }
                            }
                        }
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                    }

                    Section {
                        ForEach(tracks) { track in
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
                                .contextMenu {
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
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .safeAreaPadding(.bottom, 110)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.large)
    }
}

struct LibraryJSONDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
