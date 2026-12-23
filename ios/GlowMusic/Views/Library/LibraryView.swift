import SwiftUI
import UniformTypeIdentifiers

/// 资料库 Tab（参考原版 Apple Music 截图 1）：
/// 完全独立于系统其他音乐 App，默认干净空白，仅保存用户在 Glow Music 收藏的歌曲，并支持 Windows/Mac JSON 备份互通。
struct LibraryView: View {
    @Environment(PlayerStore.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @Binding var selectedTab: AppTab

    @State private var showImportPicker = false
    @State private var showExportSheet = false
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

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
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
                        .padding(.horizontal, 16)
                    }

                    // 顶部快捷分组列表（Apple Music 经典结构）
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
                                count: library.favorites.count
                            )
                        }
                        .buttonStyle(.plain)

                        Divider().padding(.leading, 56)

                        NavigationLink {
                            LibraryTrackListView(
                                title: "最近播放",
                                tracks: library.recent,
                                emptyText: "播放过的歌曲会记录在这里，与系统其他音乐 App 完全隔离。"
                            )
                        } label: {
                            libraryQuickRow(
                                icon: "clock.arrow.circlepath",
                                iconColor: .accentColor,
                                title: "最近播放",
                                count: library.recent.count
                            )
                        }
                        .buttonStyle(.plain)
                    }
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color(.secondarySystemGroupedBackground))
                    )
                    .padding(.horizontal, horizontalPad)

                    // 专辑网格区域（iPhone 双列 / iPad 自适应 3–5 列）
                    VStack(alignment: .leading, spacing: 14) {
                        Text("最近添加")
                            .font(.title3.bold())
                            .padding(.horizontal, horizontalPad)

                        if library.favorites.isEmpty {
                            emptyLibraryCard
                        } else {
                            LazyVGrid(columns: columns, spacing: 20) {
                                // Apple Music 同款红星「喜爱歌曲」入口卡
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
                                        Button("取消收藏", systemImage: "star.slash", role: .destructive) {
                                            library.removeFavorite(track)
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
            .toolbar {
                // 使用原生 ToolbarItemGroup 让系统自动合并为单层液态玻璃双按钮胶囊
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

    private func libraryQuickRow(icon: String, iconColor: Color, title: String, count: Int) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(iconColor)
                .frame(width: 28)
            Text(title)
                .font(.body)
                .foregroundStyle(.primary)
            Spacer()
            if count > 0 {
                Text("\(count)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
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

            Text("资料库还是空的")
                .font(.headline)

            Text("这里只存放你在 Glow Music 里自己收藏的歌曲，与其他音乐 App 完全隔离。")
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

                                let fav = library.isFavorite(track)
                                ListRowCircleIconButton(
                                    systemImage: fav ? "star.fill" : "star",
                                    size: 34,
                                    iconFont: .system(size: 13, weight: .semibold),
                                    foreground: fav ? Color.accentColor : .secondary,
                                    isActive: fav,
                                    activeTint: Color.accentColor.opacity(0.16)
                                ) {
                                    library.toggleFavorite(track)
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
