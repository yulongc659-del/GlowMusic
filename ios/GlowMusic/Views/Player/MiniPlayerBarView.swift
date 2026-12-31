import SwiftUI

/// 底部悬浮液态玻璃迷你播控条：
/// - iPhone / 窄分屏：紧凑胶囊（封面 + 歌名歌手 + 播放/下一首）
/// - iPad 宽屏（isRegularWide）：居中桌面级悬浮胶囊（左：随机/上一首/播放/下一首/循环；中：封面+歌名歌手；右：歌词/待播队列）
/// - 浅色模式固定清晰深黑字与黑色图标，杜绝滚动经过深色封面时被系统误翻成白底白字
struct MiniPlayerBarView: View {
    @Environment(PlayerStore.self) private var player
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @Environment(\.displayScale) private var displayScale

    let isSystemDarkMode: Bool
    var isInlineCompactOverride: Bool? = nil
    var isRegularWide: Bool = false
    /// 供 ImageRenderer 离线截图使用：禁用原生 Menu（SwiftUI ImageRenderer 渲染 Menu 会绘制黄色禁止占位图标）
    var isSnapshotRender: Bool = false
    /// 转场借调封面飞行期间将快照中的封面槽位透明留空（保持占位尺寸 0.0pt 不变），彻底消除飞行封面与静态封面重影
    var hideArtworkSlot: Bool = false
    /// 暴露真实封面 UIView 与圆角给转场协调器，用于像素级精准对接封面飞行起止坐标
    var onArtworkAnchorChange: ((UIView?, CGFloat) -> Void)? = nil
    var onOpenQueue: (() -> Void)? = nil

    private var isInlineCompact: Bool {
        if isRegularWide { return false }
        return isInlineCompactOverride ?? (placement == .inline)
    }

    private var primaryInk: Color {
        isSystemDarkMode ? .white : Color.black.opacity(0.92)
    }

    private var secondaryInk: Color {
        isSystemDarkMode ? Color.white.opacity(0.68) : Color.black.opacity(0.56)
    }

    private var subtleInk: Color {
        isSystemDarkMode ? Color.white.opacity(0.42) : Color.black.opacity(0.36)
    }

    var body: some View {
        if isRegularWide {
            regularWideBody
        } else {
            compactBody
        }
    }

    // MARK: - iPad 宽屏居中悬浮迷你播控条（696 × 64 pt，与原版 iPad 比例一致）

    private var regularWideBody: some View {
        let hasTrack = player.currentTrack != nil
        return HStack(spacing: 16) {
            // 左侧完整播控：随机 / 上一首 / 播放暂停 / 下一首 / 循环
            HStack(spacing: 4) {
                AppleMusicCleanIconButton(
                    systemImage: "shuffle",
                    iconFont: .system(size: 17.5, weight: .semibold),
                    foreground: player.isShuffled ? Color.accentColor : (hasTrack ? secondaryInk : subtleInk),
                    hitSize: 38
                ) {
                    HapticsManager.shared.transportTap(isPrimary: false)
                    player.toggleShuffle()
                }
                .disabled(!hasTrack)
                .hoverEffect(.highlight)
                .accessibilityLabel("随机播放")

                AppleMusicCleanIconButton(
                    systemImage: "backward.fill",
                    iconFont: .system(size: 21, weight: .bold),
                    foreground: hasTrack ? primaryInk : subtleInk,
                    hitSize: 42
                ) {
                    HapticsManager.shared.transportTap(isPrimary: false)
                    player.previousTrack()
                }
                .disabled(!hasTrack)
                .hoverEffect(.highlight)
                .accessibilityLabel("上一首")

                AppleMusicCleanIconButton(
                    systemImage: player.isPlaying ? "pause.fill" : "play.fill",
                    iconFont: .system(size: 26, weight: .bold),
                    foreground: hasTrack ? primaryInk : subtleInk,
                    hitSize: 46
                ) {
                    HapticsManager.shared.transportTap(isPrimary: true)
                    player.togglePlayPause()
                }
                .disabled(!hasTrack)
                .hoverEffect(.highlight)
                .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

                AppleMusicCleanIconButton(
                    systemImage: "forward.fill",
                    iconFont: .system(size: 21, weight: .bold),
                    foreground: hasTrack ? primaryInk : subtleInk,
                    hitSize: 42
                ) {
                    HapticsManager.shared.transportTap(isPrimary: false)
                    player.nextTrack()
                }
                .disabled(!hasTrack)
                .hoverEffect(.highlight)
                .accessibilityLabel("下一首")

                AppleMusicCleanIconButton(
                    systemImage: player.repeatMode == .one ? "repeat.1" : "repeat",
                    iconFont: .system(size: 17.5, weight: .semibold),
                    foreground: player.repeatMode != .off ? Color.accentColor : (hasTrack ? secondaryInk : subtleInk),
                    hitSize: 38
                ) {
                    HapticsManager.shared.transportTap(isPrimary: false)
                    player.cycleRepeatMode()
                }
                .disabled(!hasTrack)
                .hoverEffect(.highlight)
                .accessibilityLabel("循环模式")
            }

            // 中间：46×46 封面 + 歌名歌手（轻点直接展开全屏播放页）
            if let track = player.currentTrack {
                Button {
                    player.isPlayerExpanded = true
                } label: {
                    HStack(spacing: 12) {
                        ArtworkImageView(
                            urlString: track.artworkUrl,
                            preloadedImage: player.currentArtworkImage,
                            cornerRadius: 7,
                            bridgeBaseURL: player.bridgeBaseURL
                        )
                        .frame(width: 46, height: 46)
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1.0 / max(1.0, displayScale))
                                .allowsHitTesting(false)
                        )
                        .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
                        .opacity(hideArtworkSlot ? 0.0 : 1.0)
                        .background {
                            if !isSnapshotRender, let onArtworkAnchorChange {
                                MiniPlayerArtworkAnchorProbe(cornerRadius: 7, onAttach: onArtworkAnchorChange)
                            }
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text(player.displayTitle(for: track))
                                .font(.system(size: 15.5, weight: .semibold))
                                .foregroundStyle(primaryInk)
                                .lineLimit(1)
                            Text(player.displayArtist(for: track))
                                .font(.system(size: 14))
                                .foregroundStyle(secondaryInk)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.lift)
            } else {
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(primaryInk.opacity(0.08))
                        .frame(width: 46, height: 46)
                        .overlay {
                            Image(systemName: "music.note")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(secondaryInk)
                        }
                    Text("未在播放")
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(secondaryInk)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                }
            }

            // 右侧快捷入口：更多菜单（…）/ 直达歌词 / 待播队列
            HStack(spacing: 6) {
                if !isSnapshotRender, let track = player.currentTrack {
                    let scriptAction = player.chineseScriptToggleAction(for: track)
                    let displayedSource = player.displayedLyricSource(for: track)
                    Menu {
                        Section {
                            if let scriptAction {
                                Button {
                                    player.setChineseScriptMode(scriptAction.targetMode, for: track)
                                } label: {
                                    Label(scriptAction.title, systemImage: "character.textbox")
                                }
                            }

                            Picker(
                                selection: Binding<LyricSourcePref?>(
                                    get: { displayedSource },
                                    set: { newPref in
                                        if let newPref {
                                            player.setLyricSourcePref(newPref, for: track)
                                        }
                                    }
                                )
                            ) {
                                ForEach(LyricSourcePref.manualCases) { pref in
                                    Text(pref.label).tag(Optional(pref))
                                }
                            } label: {
                                if let displayedSource {
                                    Label("本曲词源（\(displayedSource.shortLabel)）", systemImage: "text.quote")
                                } else {
                                    Label("本曲词源", systemImage: "text.quote")
                                }
                            }
                            .pickerStyle(.menu)

                            Button {
                                player.fetchLyricsForTrack(track, force: true)
                            } label: {
                                Label("重新强制匹配歌词", systemImage: "arrow.clockwise")
                            }

                            Button {
                                player.toggleTranslation()
                            } label: {
                                Label(player.showTranslation ? "隐藏歌词翻译" : "显示歌词翻译", systemImage: "translate")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 19, weight: .bold))
                            .foregroundStyle(primaryInk.opacity(0.86))
                            .frame(width: 40, height: 40)
                            .contentShape(Rectangle())
                    }
                    .hoverEffect(.highlight)
                    .accessibilityLabel("更多选项")
                } else {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(hasTrack ? primaryInk.opacity(0.86) : subtleInk)
                        .frame(width: 40, height: 40)
                }

                AppleMusicCleanIconButton(
                    systemImage: "quote.bubble",
                    iconFont: .system(size: 20.5, weight: .medium),
                    foreground: hasTrack ? primaryInk.opacity(0.88) : subtleInk,
                    hitSize: 42
                ) {
                    HapticsManager.shared.toggleSwitch()
                    player.showLyrics = true
                    player.isPlayerExpanded = true
                }
                .disabled(!hasTrack)
                .hoverEffect(.highlight)
                .accessibilityLabel("展开歌词")

                AppleMusicCleanIconButton(
                    systemImage: "list.bullet",
                    iconFont: .system(size: 21, weight: .medium),
                    foreground: hasTrack ? primaryInk.opacity(0.88) : subtleInk,
                    hitSize: 42
                ) {
                    HapticsManager.shared.toggleSwitch()
                    if let onOpenQueue {
                        onOpenQueue()
                    } else {
                        player.isPlayerExpanded = true
                    }
                }
                .disabled(!hasTrack)
                .hoverEffect(.highlight)
                .accessibilityLabel("待播队列")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    // MARK: - iPhone / 窄分屏紧凑胶囊

    @ViewBuilder
    private var compactBody: some View {
        let artSize: CGFloat = isInlineCompact ? 28 : 32
        let artCorner: CGFloat = isInlineCompact ? 6 : 7

        if let track = player.currentTrack {
            HStack(spacing: isInlineCompact ? 8 : 10) {
                Button {
                    // 直接交由原生 .navigationTransition(.zoom) 接管 120Hz 液态玻璃展开动画
                    player.isPlayerExpanded = true
                } label: {
                    HStack(spacing: isInlineCompact ? 8 : 10) {
                        ArtworkImageView(
                            urlString: track.artworkUrl,
                            preloadedImage: player.currentArtworkImage,
                            cornerRadius: artCorner,
                            bridgeBaseURL: player.bridgeBaseURL
                        )
                        .frame(width: artSize, height: artSize)
                        .overlay(
                            RoundedRectangle(cornerRadius: artCorner, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1.0 / max(1.0, displayScale))
                                .allowsHitTesting(false)
                        )
                        .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
                        .opacity(hideArtworkSlot ? 0.0 : 1.0)
                        .background {
                            if !isSnapshotRender, let onArtworkAnchorChange {
                                MiniPlayerArtworkAnchorProbe(cornerRadius: artCorner, onAttach: onArtworkAnchorChange)
                            }
                        }

                        VStack(alignment: .leading, spacing: 1) {
                            Text(player.displayTitle(for: track))
                                .font(.system(size: isInlineCompact ? 13 : 14, weight: .semibold))
                                .foregroundStyle(primaryInk)
                                .lineLimit(1)
                            Text(player.displayArtist(for: track))
                                .font(.system(size: isInlineCompact ? 11 : 12))
                                .foregroundStyle(secondaryInk)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                HStack(spacing: isInlineCompact ? 2 : 4) {
                    AppleMusicCleanIconButton(
                        systemImage: player.isPlaying ? "pause.fill" : "play.fill",
                        iconFont: .system(size: isInlineCompact ? 16 : 17, weight: .semibold),
                        foreground: primaryInk,
                        hitSize: isInlineCompact ? 32 : 36
                    ) {
                        HapticsManager.shared.transportTap(isPrimary: true)
                        player.togglePlayPause()
                    }
                    .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

                    AppleMusicCleanIconButton(
                        systemImage: "forward.fill",
                        iconFont: .system(size: isInlineCompact ? 15 : 16, weight: .semibold),
                        foreground: primaryInk,
                        hitSize: isInlineCompact ? 32 : 36
                    ) {
                        HapticsManager.shared.transportTap(isPrimary: false)
                        player.nextTrack()
                    }
                    .accessibilityLabel("下一首")
                }
            }
            .padding(.leading, isInlineCompact ? 10 : 12)
            .padding(.trailing, isInlineCompact ? 8 : 10)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        } else {
            HStack(spacing: isInlineCompact ? 8 : 10) {
                RoundedRectangle(cornerRadius: artCorner, style: .continuous)
                    .fill(primaryInk.opacity(0.08))
                    .frame(width: artSize, height: artSize)
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.system(size: isInlineCompact ? 13 : 15, weight: .semibold))
                            .foregroundStyle(secondaryInk)
                    }

                Text("未在播放")
                    .font(.system(size: isInlineCompact ? 13 : 14, weight: .semibold))
                    .foregroundStyle(secondaryInk)
                    .lineLimit(1)

                Spacer(minLength: 4)

                HStack(spacing: isInlineCompact ? 2 : 4) {
                    Image(systemName: "play.fill")
                        .font(.system(size: isInlineCompact ? 16 : 17, weight: .semibold))
                        .foregroundStyle(secondaryInk.opacity(0.45))
                        .frame(width: isInlineCompact ? 32 : 36, height: isInlineCompact ? 32 : 36)

                    Image(systemName: "forward.fill")
                        .font(.system(size: isInlineCompact ? 15 : 16, weight: .semibold))
                        .foregroundStyle(secondaryInk.opacity(0.45))
                        .frame(width: isInlineCompact ? 32 : 36, height: isInlineCompact ? 32 : 36)
                }
            }
            .padding(.leading, isInlineCompact ? 10 : 12)
            .padding(.trailing, isInlineCompact ? 8 : 10)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
    }
}

/// 零布局干扰的迷你条封面坐标探针：仅向转场协调器暴露封面缩略图的实时 UIView 与圆角，严禁影响点击与玻璃形变。
private struct MiniPlayerArtworkAnchorProbe: UIViewRepresentable {
    let cornerRadius: CGFloat
    let onAttach: (UIView?, CGFloat) -> Void

    func makeUIView(context: Context) -> MiniArtworkAnchorUIView {
        let view = MiniArtworkAnchorUIView()
        view.cornerRadius = cornerRadius
        view.onAttach = onAttach
        return view
    }

    func updateUIView(_ uiView: MiniArtworkAnchorUIView, context: Context) {
        uiView.cornerRadius = cornerRadius
        uiView.onAttach = onAttach
        uiView.reportIfReady()
    }
}

private final class MiniArtworkAnchorUIView: UIView {
    var cornerRadius: CGFloat = 7
    var onAttach: ((UIView?, CGFloat) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        reportIfReady()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        reportIfReady()
    }

    func reportIfReady() {
        guard window != nil, bounds.width > 16, bounds.height > 16 else { return }
        onAttach?(self, cornerRadius)
    }
}
