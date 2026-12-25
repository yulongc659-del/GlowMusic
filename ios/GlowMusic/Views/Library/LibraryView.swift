import SwiftUI
import UniformTypeIdentifiers

/// 资料库内部二级页面路由
private enum LibraryHubRoute: Hashable {
    case local, recent
    case platformLikedHub
    case platformPlaylistsHub
}

/// 资料库 Tab：
/// - 顶部保持原版极简列表：本地收藏 / 最近播放 / 平台我喜欢 / 平台歌单（不再在首页冗长展开）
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
                VStack(alignment: .leading, spacing: 18) {
                    // 原版齐平顶部栏：「资料库」大标题与右上角双按钮胶囊水平居中齐平，零多余顶部空行
                    HStack(alignment: .center) {
                        if !isRegularWidth {
                            Text("资料库")
                                .font(.system(size: 34, weight: .bold))
                                .foregroundStyle(.primary)
                        }

                        Spacer()

                        HStack(spacing: 18) {
                            Button {
                                showImportPicker = true
                            } label: {
                                Image(systemName: "square.and.arrow.down")
                                    .font(.system(size: 17, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .frame(width: 28, height: 28)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("导入收藏备份")

                            Button {
                                if let data = try? library.exportBackupData() {
                                    exportDocument = LibraryJSONDocument(data: data)
                                    showExportSheet = true
                                }
                            } label: {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.system(size: 17, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .frame(width: 28, height: 28)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("导出收藏备份")
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .padding(.horizontal, horizontalPad)
                    .padding(.top, 6)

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

                    // 顶部极简 4 项入口（对齐原版清爽无框通栏列表：本地收藏 / 最近播放 / 平台收藏 / 平台歌单）
                    VStack(spacing: 0) {
                        NavigationLink(value: LibraryHubRoute.local) {
                            libraryQuickRow(
                                icon: "rectangle.stack.fill",
                                iconColor: .accentColor,
                                title: "本地收藏",
                                subtitle: nil,
                                trailingText: library.favorites.count > 0 ? "\(library.favorites.count)" : nil,
                                isLoading: false
                            )
                        }
                        .buttonStyle(.plain)

                        Divider().padding(.leading, horizontalPad + 42)

                        NavigationLink(value: LibraryHubRoute.recent) {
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

                        Divider().padding(.leading, horizontalPad + 42)

                        NavigationLink(value: LibraryHubRoute.platformLikedHub) {
                            libraryQuickRow(
                                icon: "heart.text.square.fill",
                                iconColor: .accentColor,
                                title: "平台收藏",
                                subtitle: loggedInPlatformCount > 0 ? "网易云 · QQ 音乐 · 酷狗" : "点击登录同步各平台收藏列表",
                                trailingText: loggedInPlatformCount > 0 ? "\(loggedInPlatformCount)/3" : nil,
                                isLoading: !player.mirrorStore.loadingPlatforms.isEmpty
                            )
                        }
                        .buttonStyle(.plain)

                        Divider().padding(.leading, horizontalPad + 42)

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

                        Divider().padding(.leading, horizontalPad + 42)
                    }

                    // 下方紧接原版清爽「最近添加」封面网格
                    VStack(alignment: .leading, spacing: 14) {
                        Text("最近添加")
                            .font(.title3.bold())
                            .padding(.horizontal, horizontalPad)

                        if library.favorites.isEmpty {
                            emptyLibraryCard
                        } else {
                            LazyVGrid(columns: columns, spacing: 20) {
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
                                        LocalLibraryAction(track: track)
                                        Button(player.isTrackFavorite(track) ? "取消喜欢" : "喜欢", systemImage: "star") {
                                            _ = player.toggleTrackFavorite(track)
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, horizontalPad)
                        }
                    }
                }
                .padding(.bottom, 130)
            }
            .navigationTitle(isRegularWidth ? "资料库" : "")
            .toolbar(isRegularWidth ? .visible : .hidden, for: .navigationBar)
            .navigationDestination(for: LibraryHubRoute.self) { route in
                switch route {
                case .local:
                    LibraryTrackListView(title: "本地收藏", showsRecent: false, emptyText: "点＋或在歌曲菜单中选择「添加到资料库」。")
                case .recent:
                    LibraryTrackListView(title: "最近播放", showsRecent: true, emptyText: "播放过的歌曲会记录在这里。")
                case .platformLikedHub:
                    PlatformLikedHubView(showSettingsSheet: $showSettingsSheet)
                case .platformPlaylistsHub:
                    PlatformPlaylistsHubView(showSettingsSheet: $showSettingsSheet)
                }
            }
            .navigationDestinationForArtistSongs()
            .navigationDestination(for: CatalogCard.self) { card in
                CatalogCardDestinationView(card: card)
            }
            .navigationDestination(for: CatalogRouteTarget.self) { target in
                CatalogRouteDestinationView(target: target)
            }
            .navigationDestination(for: SyncPlatform.self) { platform in
                PlatformLikedTracksView(platform: platform)
            }
            .onAppear {
                // 仅当存在已登录但尚未载入快照的平台时才静默拉取，避免从二级页右滑返回时反复重刷
                let missing = SyncPlatform.allCases.filter { isLoggedIn($0) && player.mirrorStore.snapshot(for: $0) == nil }
                if !missing.isEmpty {
                    Task {
                        for p in missing {
                            await player.mirrorStore.refresh(platform: p, force: false)
                        }
                    }
                }
            }
            .refreshable {
                await player.mirrorStore.refreshAllLoggedIn(force: true)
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
        .padding(.horizontal, horizontalPad)
        .padding(.vertical, 12)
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

            Text("在平台收藏点 ＋，或在歌曲菜单选择「添加到资料库」。移出资料库会保留星标和平台红心。")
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
        let isRefreshing = !player.mirrorStore.loadingPlatforms.isEmpty
        List {
            Section {
                Text("平台收藏")
                    .font(.system(size: 34, weight: .bold))
                    .foregroundStyle(.primary)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 0, trailing: 0))
                    .listRowBackground(Color.clear)
            }
            .listSectionSpacing(6)

            Section {
                ForEach(SyncPlatform.allCases) { platform in
                    platformRow(platform)
                }
            } footer: {
                Text("＋ 只添加到本地资料库。开启对应平台同步后，星标会同步到该平台的喜欢列表。")
            }
        }
        .listStyle(.insetGrouped)
        .contentMargins(.top, 0, for: .scrollContent)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await player.mirrorStore.refreshAllLoggedIn(force: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .opacity(isRefreshing ? 0.35 : 1.0)
                }
                .disabled(isRefreshing)
                .accessibilityLabel("刷新三平台收藏列表")
            }
        }
        .refreshable {
            await player.mirrorStore.refreshAllLoggedIn(force: true)
        }
        .task {
            let missing = SyncPlatform.allCases.filter { isLoggedIn($0) && player.mirrorStore.snapshot(for: $0) == nil }
            for p in missing {
                await player.mirrorStore.refresh(platform: p, force: false)
            }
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
        let isRefreshing = !player.mirrorStore.loadingPlatforms.isEmpty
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
                    Section {
                        Text("平台歌单")
                            .font(.system(size: 34, weight: .bold))
                            .foregroundStyle(.primary)
                            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 0, trailing: 0))
                            .listRowBackground(Color.clear)
                    }
                    .listSectionSpacing(6)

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
                .contentMargins(.top, 0, for: .scrollContent)
                .safeAreaPadding(.bottom, 110)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await player.mirrorStore.refreshAllLoggedIn(force: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .opacity(isRefreshing ? 0.35 : 1.0)
                }
                .disabled(isRefreshing)
                .accessibilityLabel("刷新平台歌单")
            }
        }
        .refreshable {
            await player.mirrorStore.refreshAllLoggedIn(force: true)
        }
        .task {
            let missing = SyncPlatform.allCases.filter { isLoggedIn($0) && player.mirrorStore.snapshot(for: $0) == nil }
            for p in missing {
                await player.mirrorStore.refresh(platform: p, force: false)
            }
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
        let tracks = self.tracks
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
                        Text(platform.likedListTitle)
                            .font(.system(size: 34, weight: .bold))
                            .foregroundStyle(.primary)
                            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 0, trailing: 0))
                            .listRowBackground(Color.clear)
                    }
                    .listSectionSpacing(6)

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
                            let sync = player.favoriteCoordinator.isSyncEnabled(for: platform)
                            Text("\(tracks.count) 首歌曲 · \(sync ? "星标同步已开启" : "星标仅保存在本机")")
                            if snapshot?.coverage == .capped || snapshot?.coverage == .partial {
                                Text("仅显示部分曲目").foregroundStyle(.secondary)
                            }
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
                        ForEach(tracks.indices, id: \.self) { index in
                            let track = tracks[index]
                            let isCurrent = player.currentTrack?.canonicalKey == track.canonicalKey
                            let liked = player.isTrackFavorite(track)

                            HStack(spacing: 12) {
                                Button {
                                    player.playTrack(track, inQueue: tracks, at: index, openFullPlayer: true)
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
                                    if !track.album.isEmpty {
                                        Button {
                                            player.navigateToAlbum(from: track)
                                        } label: {
                                            Label("前往专辑", systemImage: "square.stack")
                                        }
                                    }
                                }

                                LocalLibraryAction(track: track, compact: true)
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
                                .accessibilityLabel(liked ? "取消喜欢" : "喜欢")
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .contentMargins(.top, 0, for: .scrollContent)
                .safeAreaPadding(.bottom, 110)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await player.mirrorStore.refresh(platform: platform, force: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .opacity(isLoading ? 0.35 : 1.0)
                }
                .disabled(isLoading)
                .accessibilityLabel("刷新\(platform.displayName)喜欢列表")
            }
        }
        .refreshable {
            await player.mirrorStore.refresh(platform: platform, force: true)
        }
        .task {
            if snapshot == nil {
                await player.mirrorStore.refresh(platform: platform, force: false)
            }
        }
    }
}

struct LibraryTrackListView: View {
    let title: String
    let showsRecent: Bool
    let emptyText: String

    @Environment(PlayerStore.self) private var player
    @Environment(LibraryStore.self) private var library

    var body: some View {
        let tracks = showsRecent ? library.recent : library.favorites
        Group {
            if tracks.isEmpty {
                ContentUnavailableView(title, systemImage: "music.note", description: Text(emptyText))
            } else {
                List {
                    Section {
                        Text(title)
                            .font(.system(size: 34, weight: .bold))
                            .foregroundStyle(.primary)
                            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 0, trailing: 0))
                            .listRowBackground(Color.clear)
                    }
                    .listSectionSpacing(6)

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
                        ForEach(tracks.indices, id: \.self) { index in
                            let track = tracks[index]
                            HStack(spacing: 12) {
                                Button {
                                    player.playTrack(track, inQueue: tracks, at: index, openFullPlayer: true)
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
                                    LocalLibraryAction(track: track)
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

                                if showsRecent {
                                    LocalLibraryAction(track: track, compact: true)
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
                .contentMargins(.top, 0, for: .scrollContent)
                .safeAreaPadding(.bottom, 110)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - iPad 侧边栏专属一级视图（最近添加 / 最近播放 / 喜爱歌曲 / 平台歌单分平台页）

/// iPad 侧边栏「资料库 -> 最近添加」：大标题与全站齐平，右侧提供备份导入/导出，下方展示宽屏封面墙
struct IPadRecentlyAddedView: View {
    var isSelectedTab: Bool
    var onOpenSearch: () -> Void

    @Environment(PlayerStore.self) private var player
    @Environment(LibraryStore.self) private var library

    @State private var navPath = NavigationPath()
    @State private var showImportPicker = false
    @State private var showExportSheet = false
    @State private var exportDocument: LibraryJSONDocument?
    @State private var toastMessage: String?

    private let columns = [GridItem(.adaptive(minimum: 164, maximum: 220), spacing: 20)]

    var body: some View {
        NavigationStack(path: $navPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(alignment: .center) {
                        Text("最近添加")
                            .font(.system(size: 34, weight: .bold))
                            .foregroundStyle(.primary)

                        Spacer()

                        HStack(spacing: 18) {
                            Button {
                                showImportPicker = true
                            } label: {
                                Image(systemName: "square.and.arrow.down")
                                    .font(.system(size: 17, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .frame(width: 28, height: 28)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("导入收藏备份")

                            Button {
                                if let data = try? library.exportBackupData() {
                                    exportDocument = LibraryJSONDocument(data: data)
                                    showExportSheet = true
                                }
                            } label: {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.system(size: 17, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .frame(width: 28, height: 28)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("导出收藏备份")
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .padding(.horizontal, 28)
                    .padding(.top, 4)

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
                        .padding(.horizontal, 28)
                    }

                    if library.favorites.isEmpty {
                        VStack(spacing: 14) {
                            Image(systemName: "music.note.house.fill")
                                .font(.system(size: 42))
                                .foregroundStyle(Color.accentColor.opacity(0.85))
                            Text("最近添加还是空的")
                                .font(.headline)
                            Text("在平台收藏点 ＋，或在歌曲菜单选择「添加到资料库」。")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            GlassCapsuleActionButton(
                                title: "去搜索添加",
                                systemImage: "magnifyingglass",
                                tint: .accentColor,
                                prominent: true
                            ) {
                                onOpenSearch()
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 56)
                    } else {
                        LazyVGrid(columns: columns, spacing: 22) {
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
                                    LocalLibraryAction(track: track)
                                    Button(player.isTrackFavorite(track) ? "取消喜欢" : "喜欢", systemImage: "star") {
                                        _ = player.toggleTrackFavorite(track)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 28)
                    }
                }
                .padding(.bottom, 130)
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestinationForArtistSongs()
            .navigationDestination(for: CatalogCard.self) { card in
                CatalogCardDestinationView(card: card)
            }
            .navigationDestination(for: CatalogRouteTarget.self) { target in
                CatalogRouteDestinationView(target: target)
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

    private func showToast(_ text: String) {
        withAnimation { toastMessage = text }
        Task {
            try? await Task.sleep(for: .seconds(3))
            if toastMessage == text { toastMessage = nil }
        }
    }
}

/// iPad 侧边栏「资料库 -> 最近播放 / 喜爱歌曲」独立根页（自带 NavigationStack 与全站齐平 34pt 大标题）
struct IPadLibraryTrackListRootView: View {
    let title: String
    let showsRecent: Bool
    let emptyText: String
    var isSelectedTab: Bool

    @Environment(PlayerStore.self) private var player
    @State private var navPath = NavigationPath()

    var body: some View {
        NavigationStack(path: $navPath) {
            LibraryTrackListView(title: title, showsRecent: showsRecent, emptyText: emptyText)
                .navigationDestinationForArtistSongs()
                .navigationDestination(for: CatalogCard.self) { card in
                    CatalogCardDestinationView(card: card)
                }
                .navigationDestination(for: CatalogRouteTarget.self) { target in
                    CatalogRouteDestinationView(target: target)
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
}

/// iPad 侧边栏「平台歌单 -> 网易云 / QQ 音乐 / 酷狗」专属整合页：
/// 顶部展示与全站齐平的平台大标题，内置「我喜欢」直达卡片与该平台全部自建/收藏歌单宽屏宫格
struct IPadPlatformPlaylistHubView: View {
    let platform: SyncPlatform
    var isSelectedTab: Bool

    @Environment(PlayerStore.self) private var player
    @State private var navPath = NavigationPath()
    @State private var showSettingsSheet = false

    private let gridColumns = [GridItem(.adaptive(minimum: 168, maximum: 224), spacing: 20)]

    private var isLoggedIn: Bool {
        switch platform {
        case .netease: return player.accounts.netease.loggedIn
        case .qq: return player.accounts.qq.loggedIn
        case .kugou: return player.accounts.kugou.loggedIn
        }
    }

    private var nickname: String {
        switch platform {
        case .netease: return player.accounts.netease.nickname
        case .qq: return player.accounts.qq.nickname
        case .kugou: return player.accounts.kugou.nickname
        }
    }

    private var accentColor: Color {
        switch platform {
        case .netease: return Color(hex: "#E60026")
        case .qq: return Color(hex: "#12B76A")
        case .kugou: return Color(hex: "#2589FF")
        }
    }

    var body: some View {
        let snapshot = player.mirrorStore.snapshot(for: platform)
        let likedTracks = snapshot?.likedTracks ?? []
        let created = snapshot?.createdPlaylists ?? []
        let collected = snapshot?.collectedPlaylists ?? []
        let isLoading = player.mirrorStore.isLoading(platform)
        let err = player.mirrorStore.errorMessage(for: platform)

        NavigationStack(path: $navPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    HStack(alignment: .center) {
                        Text(platform.shortName)
                            .font(.system(size: 34, weight: .bold))
                            .foregroundStyle(.primary)

                        Spacer()

                        if isLoggedIn {
                            Button {
                                Task { await player.mirrorStore.refresh(platform: platform, force: true) }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .opacity(isLoading ? 0.35 : 1.0)
                                    .frame(width: 40, height: 40)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .disabled(isLoading)
                            .glassEffect(.regular.interactive(), in: .circle)
                            .accessibilityLabel("刷新\(platform.displayName)")
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.top, 4)

                    if !isLoggedIn {
                        VStack(spacing: 14) {
                            Image(systemName: platform.systemIcon)
                                .font(.system(size: 44))
                                .foregroundStyle(accentColor)
                            Text("尚未登录\(platform.displayName)")
                                .font(.headline)
                            Text("扫码或绑定账号后，即可在此直接浏览并播放\(platform.displayName)的「我喜欢」与个人歌单。")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            GlassCapsuleActionButton(
                                title: "前往登录",
                                systemImage: "qrcode",
                                tint: .accentColor,
                                prominent: true
                            ) {
                                showSettingsSheet = true
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 56)
                        .padding(.horizontal, 28)
                    } else {
                        // 1) 「我喜欢」入口卡片（点击进入完整曲目列表，也可直接点播）
                        HStack(spacing: 16) {
                            NavigationLink(value: platform) {
                                HStack(spacing: 16) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .fill(accentColor.gradient)
                                            .frame(width: 68, height: 68)
                                        Image(systemName: "heart.fill")
                                            .font(.title.weight(.semibold))
                                            .foregroundStyle(.white)
                                    }

                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(platform.likedListTitle)
                                            .font(.title3.bold())
                                            .foregroundStyle(.primary)
                                        Text(err ?? (nickname.isEmpty ? "\(likedTracks.count) 首歌曲" : "\(nickname) · \(likedTracks.count) 首歌曲"))
                                            .font(.subheadline)
                                            .foregroundStyle(err == nil ? Color.secondary : Color.orange)
                                            .lineLimit(1)
                                    }

                                    Spacer()

                                    Image(systemName: "chevron.right")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if !likedTracks.isEmpty {
                                GlassCapsuleActionButton(
                                    title: "播放",
                                    systemImage: "play.fill",
                                    tint: .accentColor,
                                    prominent: true
                                ) {
                                    player.playTrack(likedTracks[0], inQueue: likedTracks, openFullPlayer: true)
                                }
                            }
                        }
                        .padding(16)
                        .background(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .fill(Color(.secondarySystemGroupedBackground))
                        )
                        .padding(.horizontal, 28)

                        // 2) 自建歌单
                        if !created.isEmpty {
                            playlistGridSection(title: "自建歌单（\(created.count)）", cards: created)
                        }

                        // 3) 收藏歌单
                        if !collected.isEmpty {
                            playlistGridSection(title: "收藏歌单（\(collected.count)）", cards: collected)
                        }

                        if created.isEmpty && collected.isEmpty && !isLoading {
                            Text("暂无自建或收藏歌单")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 28)
                        }
                    }
                }
                .padding(.bottom, 130)
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestinationForArtistSongs()
            .navigationDestination(for: SyncPlatform.self) { targetPlatform in
                PlatformLikedTracksView(platform: targetPlatform)
            }
            .navigationDestination(for: CatalogCard.self) { card in
                CatalogCardDestinationView(card: card)
            }
            .navigationDestination(for: CatalogRouteTarget.self) { target in
                CatalogRouteDestinationView(target: target)
            }
            .refreshable {
                if isLoggedIn {
                    await player.mirrorStore.refresh(platform: platform, force: true)
                }
            }
            .task(id: platform) {
                if isLoggedIn && player.mirrorStore.snapshot(for: platform) == nil {
                    await player.mirrorStore.refresh(platform: platform, force: false)
                }
            }
            .sheet(isPresented: $showSettingsSheet) {
                SettingsSheetView()
            }
        }
        .onChange(of: player.pendingRouteTarget, initial: true) { _, target in
            consumePendingRouteIfActive(target)
        }
        .onChange(of: isSelectedTab) { _, selected in
            if selected { consumePendingRouteIfActive(player.pendingRouteTarget) }
        }
    }

    private func playlistGridSection(title: String, cards: [CatalogCard]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.title3.bold())
                .padding(.horizontal, 28)

            LazyVGrid(columns: gridColumns, spacing: 20) {
                ForEach(cards) { card in
                    NavigationLink(value: card) {
                        VStack(alignment: .leading, spacing: 7) {
                            ArtworkImageView(
                                urlString: card.artworkUrl,
                                cornerRadius: 12,
                                bridgeBaseURL: player.bridgeBaseURL
                            )
                            .aspectRatio(1, contentMode: .fit)
                            Text(card.title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(card.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.lift)
                }
            }
            .padding(.horizontal, 28)
        }
    }

    private func consumePendingRouteIfActive(_ target: CatalogRouteTarget?) {
        guard isSelectedTab, let target, player.pendingRouteTarget == target else { return }
        player.pendingRouteTarget = nil
        navPath.append(target)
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
