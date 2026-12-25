import AVFoundation
import SwiftUI

/// 全屏沉浸式播放页（像素级对齐原版 Apple Music 比例与三段录屏动效）：
/// 1) 色彩：100% 跟随当前专辑封面 6 色动态提取背景与高光
/// 2) 录屏 1 动效：点击迷你条展开，顶部/封面区跟手下拉缩放变圆角透出背后主页并流体缩回底部迷你条
/// 3) 录屏 2 动效：单一常驻封面 + 标题实例纯 GPU 缩放平移，居中大封面 ⇄ 左上角 76pt 小封面丝滑切换（零重影、零抽搐）
/// 4) 录屏 3 动效：歌词模式下播放约 4 秒后自动平滑隐藏底部播控区（歌词下延铺满全屏），轻点屏幕/滑动歌词/暂停立即丝滑唤出；点任意歌词自动跳转并开始播放
/// 5) 控件：去掉多余圆形白边，还原原版干净图标比例；保留歌词左下原生液态玻璃翻译圆钮，右上角「…」集成手动长音特效编辑器
struct NowPlayingSheetView: View {
    @Environment(PlayerStore.self) private var player
    @Environment(LibraryStore.self) private var library

    let onDismiss: () -> Void

    @State private var isScrubbing: Bool = false
    @State private var showQueueSheet: Bool = false
    @State private var showManualGlowSheet: Bool = false
    @State private var showTrackJumpPopover: Bool = false
    @State private var bottomControlsHeight: CGFloat = 290
    @State private var lyricOverlayHeight: CGFloat = 60
    @State private var currentSafeTop: CGFloat = 59
    @State private var currentSafeBottom: CGFloat = 34
    @State private var currentStageSize: CGSize = .zero

    // 歌词沉浸模式：播放 4.0s 后自动平滑隐藏底部播控界面（1:1 对齐 Apple Music iOS 26.1 双弹簧与四层视差）
    @State private var areLyricControlsHidden: Bool = false
    @State private var autoHideTask: Task<Void, Never>?
    // 歌词浮层（翻译玻璃圆钮 / 词源胶囊）独立显隐与延迟卸载：收起立刻 Spring B 淡出并卸载 .glassEffect，展开延迟 0.15s Spring A 淡入
    @State private var isLyricOverlayMounted: Bool = true
    @State private var lyricOverlayAlpha: Double = 1.0
    @State private var overlayUnmountTask: Task<Void, Never>?
    // 展开入场柔性阻尼落位：承接 Zoom 转场初段，消除展开过快与生硬感
    @State private var hasSettledEntrance: Bool = false

    /// 原版 Apple Music Spring A（0x1001bb8c0 / 0x10029acc0）：位移、展开淡入、布局重排（mass=1, stiffness=300, damping=40，过阻尼零回弹）
    private static let appleControlsSpringA = Animation.interpolatingSpring(mass: 1.0, stiffness: 300.0, damping: 40.0)
    /// 原版 Apple Music Spring B（0x1001bb900 / 0x10029ad04）：收起快速淡出（mass=1, stiffness=986, damping=62，临界阻尼干净消隐）
    private static let appleControlsSpringB = Animation.interpolatingSpring(mass: 1.0, stiffness: 986.0, damping: 62.0)

    private var isSplitLandscape: Bool {
        PlayerLayout.tabletSplit(currentStageSize) || PlayerLayout.shortLandscape(currentStageSize)
    }

    private var isRegularPortrait: Bool {
        !isSplitLandscape && currentStageSize.width >= 620
    }

    private var controlsCurrentlyHidden: Bool {
        !isSplitLandscape && player.showLyrics && areLyricControlsHidden
    }

    /// 原版 `d8 = mainContainerView.safeArea.maxY - timeControl.frame.maxY`（进度条底边至底部安全区距离）
    private var controlsCollapseTravelY: CGFloat {
        max(140, bottomControlsHeight - 40)
    }

    private let compactArtSide: CGFloat = 76
    private let compactArtLeft: CGFloat = 26
    private let compactArtTopOffset: CGFloat = 21

    private var compactHeaderInsetBottom: CGFloat {
        currentSafeTop + compactArtTopOffset + compactArtSide + 4
    }

    var body: some View {
        GeometryReader { safeGeo in
            let safeTop = safeGeo.safeAreaInsets.top
            let safeBottom = safeGeo.safeAreaInsets.bottom

            Color.clear
                .ignoresSafeArea()
                .overlay {
                    GeometryReader { fullGeo in
                        let screenW = max(1, fullGeo.size.width)
                        let screenH = max(1, fullGeo.size.height)
                        let splitLandscape = PlayerLayout.tabletSplit(fullGeo.size)
                        let regularPortrait = !splitLandscape && screenW >= 620
                        let portraitColW = regularPortrait ? min(560, screenW - 96) : max(120, screenW - 56)
                        let portraitSidePad = regularPortrait ? max(28, (screenW - portraitColW) * 0.5) : 28.0

                        // 精确计算封面模式与歌词模式的确定性几何坐标（单一常驻视图纯 GPU 矩阵过渡，杜绝 matchedGeometryEffect 越界抽搐与双标题重影）
                        let controlsBottomPad = max(12, safeBottom + 4)
                        let controlsTopY = screenH - controlsBottomPad - bottomControlsHeight
                        let expandedMetaH: CGFloat = 54
                        let expandedMetaY = controlsTopY - 18 - expandedMetaH
                        let expandedMetaCenterY = expandedMetaY + expandedMetaH * 0.5

                        let coverTopLimit = safeTop + 26
                        let coverBottomLimit = expandedMetaY - 18
                        let availableCoverH = max(180, coverBottomLimit - coverTopLimit)
                        let maxCoverCap: CGFloat = regularPortrait ? 430 : 350
                        let largeArtSide = min(portraitColW, min(maxCoverCap, availableCoverH - 12))
                        let largeCenterX = screenW * 0.5
                        let largeCenterY = coverTopLimit + availableCoverH * 0.5

                        let compactArtLeftResolved: CGFloat = regularPortrait ? portraitSidePad : compactArtLeft
                        let compactArtY = safeTop + compactArtTopOffset
                        let compactCenterX = compactArtLeftResolved + compactArtSide * 0.5
                        let compactCenterY = compactArtY + compactArtSide * 0.5
                        let compactScale = compactArtSide / max(1, largeArtSide)
                        let artScale: CGFloat = player.showLyrics ? compactScale : (player.isPlaying ? 1.0 : 0.85)
                        let artCornerRadius: CGFloat = player.showLyrics ? (11.0 / max(0.1, compactScale)) : 12.0

                        let compactMetaX = compactArtLeftResolved + compactArtSide + 14
                        let compactMetaW = max(120, (regularPortrait ? (portraitSidePad + portraitColW) : (screenW - 20)) - compactMetaX)
                        let expandedMetaX: CGFloat = portraitSidePad
                        let expandedMetaW = portraitColW
                        let metaW = player.showLyrics ? compactMetaW : expandedMetaW
                        let metaCenterX = (player.showLyrics ? compactMetaX : expandedMetaX) + metaW * 0.5
                        let metaCenterY = player.showLyrics ? compactCenterY : expandedMetaCenterY
                        let topBarHitHeight = compactArtY + compactArtSide + 8

                        ZStack {
                            // 隐蔽常驻原生 MPVolumeView 桥接器：保持窗口附着且零可见像素，双向驱动真实系统硬件音量并接管实体键反馈
                            SystemVolumeBridgeView(controller: player.systemVolume)
                                .frame(width: 1, height: 1)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)

                            // WebGL2 兼容模式兜底封面背景；原生 Metal 模式下封面与歌词完全共用同一层真实封面流体背景（零跳变、省双倍 GPU）
                            if player.stageRendererBackend != .metal {
                                FluidAlbumBackgroundView(
                                    palette: player.albumPalette,
                                    artworkImage: player.currentArtworkImage,
                                    isAnimating: !player.showLyrics && player.isPlaying && player.isAppForeground
                                )
                            }

                            // 统一全屏舞台：
                            // - Metal 模式：常驻 1.0 不透明承担原版真实封面流体背景（封面模式 30fps 跳过字形，歌词模式 120Hz 平滑淡入歌词）
                            // - WebGL2 模式：仅在歌词模式淡入显示
                            LyricStageWebView(controller: player.stage, backend: player.stageRendererBackend)
                                .frame(width: screenW, height: screenH)
                                .opacity((player.stageRendererBackend == .metal || player.showLyrics) ? 1.0 : 0.0)
                                .allowsHitTesting(player.showLyrics)
                                .animation(.easeInOut(duration: 0.28), value: player.showLyrics)

                            if PlayerLayout.shortLandscape(fullGeo.size) {
                                shortLandscapeChrome(size: fullGeo.size, safeBottom: safeBottom)
                            } else if splitLandscape {
                                // iPad 横屏 / 宽窗口左右分栏播放页（单画布全景色块流光背景 + 左栏常驻封面与完整播控 + 右栏全高 48pt 宽屏歌词）
                                ipadSplitLandscapeChrome(
                                    screenW: screenW,
                                    screenH: screenH,
                                    safeTop: safeTop,
                                    safeBottom: safeBottom
                                )
                            } else {
                                // 前景层（iPhone 与 iPad 竖屏居中可读列）：顶部抓手 + 底部固定播控 + 单一常驻封面与抬头几何层
                                ZStack(alignment: .topLeading) {
                                    // 顶部抬头空白区：沉浸隐藏态轻点可唤出播控，向下划直接走系统原生 Zoom 收起
                                    Color.clear
                                        .frame(width: screenW, height: topBarHitHeight)
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            if controlsCurrentlyHidden {
                                                revealControlsAndResetTimer()
                                            }
                                        }

                                    // 底部固定 chrome：歌词左下翻译玻璃圆钮 / 词源胶囊 + 持久播控面板（切换封面↔歌词时纹丝不动）
                                    // 对整个可见播控区添加 .contentShape(Rectangle()) 与空点按承接，杜绝空白区域穿透误触底层歌词跳转
                                    VStack(spacing: 0) {
                                        Spacer(minLength: 0)

                                        VStack(spacing: 0) {
                                            // 仅在挂载期渲染液态玻璃翻译圆钮；收起时 0.0s Spring B (986/62) 极速淡出并卸载 .glassEffect，
                                            // 展开时延迟 0.15s Spring A (300/40) 柔和淡入（精确对齐 0x10029ac48）
                                            if player.showLyrics && isLyricOverlayMounted {
                                                lyricOverlayChrome(horizontalPad: regularPortrait ? portraitSidePad : 26)
                                                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                                                        if abs(h - lyricOverlayHeight) >= 2 {
                                                            lyricOverlayHeight = h
                                                            syncStageLayoutInsets()
                                                        }
                                                    }
                                                    .offset(y: hasSettledEntrance ? 0 : 24)
                                                    .opacity(hasSettledEntrance ? lyricOverlayAlpha : 0.0)
                                                    .allowsHitTesting(!controlsCurrentlyHidden)
                                                    .animation(.spring(duration: 0.56, bounce: 0.05), value: hasSettledEntrance)
                                            }

                                            bottomControlsPanel
                                                .frame(maxWidth: regularPortrait ? portraitColW : .infinity)
                                                .padding(.horizontal, regularPortrait ? 0 : 28)
                                                .padding(.bottom, controlsBottomPad)
                                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                                                    if abs(h - bottomControlsHeight) >= 2 {
                                                        bottomControlsHeight = h
                                                        syncStageLayoutInsets()
                                                    }
                                                }
                                                .offset(y: hasSettledEntrance ? 0 : 34)
                                                .opacity(hasSettledEntrance ? 1.0 : 0.0)
                                                .allowsHitTesting(!controlsCurrentlyHidden)
                                                .animation(.spring(duration: 0.58, bounce: 0.05), value: hasSettledEntrance)
                                        }
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            if !controlsCurrentlyHidden {
                                                revealControlsAndResetTimer()
                                            }
                                        }
                                        .allowsHitTesting(!controlsCurrentlyHidden)
                                    }
                                    .frame(width: screenW, height: screenH)

                                    // 单一常驻专辑封面：居中大封面 ⇄ 左上角 76pt（纯 GPU scale + position 过渡，零重影零抽搐；
                                    // 轻点切换封面/歌词，向下滑动不拦截、直接触发系统原生 Zoom 缩回底部液态玻璃条）
                                    if let track = player.currentTrack {
                                        ArtworkImageView(
                                            urlString: track.artworkUrl,
                                            preloadedImage: player.currentArtworkImage,
                                            cornerRadius: 0,
                                            bridgeBaseURL: player.bridgeBaseURL,
                                            maxPixelSize: regularPortrait ? 1024 : 640
                                        )
                                        .frame(width: largeArtSide, height: largeArtSide)
                                        .clipShape(RoundedRectangle(cornerRadius: artCornerRadius, style: .continuous))
                                        // 将阴影挂在底层几何形状上走硬件 shadowPath，避免在 1050×1050 裁剪图上触发高开销离屏阴影光栅化
                                        .background(
                                            RoundedRectangle(cornerRadius: artCornerRadius, style: .continuous)
                                                .fill(Color.black.opacity(0.24))
                                                .shadow(
                                                    color: Color.black.opacity(player.showLyrics ? 0.28 : (player.isPlaying ? 0.42 : 0.22)),
                                                    radius: player.showLyrics ? 14 : (player.isPlaying ? 22 : 14),
                                                    y: player.showLyrics ? 6 : (player.isPlaying ? 12 : 5)
                                                )
                                        )
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            HapticsManager.shared.toggleSwitch()
                                            withAnimation(.spring(duration: 0.44, bounce: 0.04)) {
                                                player.showLyrics.toggle()
                                            }
                                        }
                                        .scaleEffect(artScale * (hasSettledEntrance ? 1.0 : 0.90), anchor: .center)
                                        .opacity(hasSettledEntrance ? 1.0 : 0.72)
                                        .position(
                                            x: player.showLyrics ? compactCenterX : largeCenterX,
                                            y: (player.showLyrics ? compactCenterY : largeCenterY) + (hasSettledEntrance ? 0 : 28)
                                        )
                                        .animation(.spring(duration: 0.44, bounce: 0.04), value: player.showLyrics)
                                        .animation(.spring(duration: 0.42, bounce: 0.14), value: player.isPlaying)
                                        .animation(.spring(duration: 0.58, bounce: 0.07), value: hasSettledEntrance)

                                        // 单一常驻歌名 + 歌手 + ★ / … 抬头行（轻点歌名/艺人弹出原版「前往艺人 / 前往专辑」液态玻璃菜单）
                                        HStack(alignment: .center, spacing: 8) {
                                            trackTitleArtistMenu(track: track, artistFontSize: 17)
                                                .scaleEffect(player.showLyrics ? 0.86 : 1.0, anchor: .leading)
                                                .frame(maxWidth: .infinity, alignment: .leading)

                                            headerAccessoryButtons(track: track)
                                        }
                                        .frame(width: metaW, height: expandedMetaH)
                                        .opacity(hasSettledEntrance ? 1.0 : 0.0)
                                        .position(x: metaCenterX, y: metaCenterY + (hasSettledEntrance ? 0 : 22))
                                        .animation(.spring(duration: 0.44, bounce: 0.04), value: player.showLyrics)
                                        .animation(.spring(duration: 0.56, bounce: 0.05), value: hasSettledEntrance)
                                    }
                                    // 顶部横条抓手置顶最前层，放大命中区（140×28pt）且不受底层手势拦截，轻点即刻平滑收回播放页
                                    topGrabberBar
                                        .position(x: screenW * 0.5, y: safeTop + 9)
                                        .zIndex(20)
                                }
                                .frame(width: screenW, height: screenH)
                            }

                            // 原版同款独立液态玻璃浮层：点击歌名/艺人时原文字纹丝不动，凭空弹出「前往艺人 / 前往专辑」浮层
                            if showTrackJumpPopover, let track = player.currentTrack {
                                let hasAlbum = !track.album.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                let popW: CGFloat = 246
                                let popH: CGFloat = hasAlbum ? 126 : 64
                                let anchorLeft: CGFloat = splitLandscape
                                    ? min(68.0, max(36.0, screenW * 0.052))
                                    : (player.showLyrics ? (compactArtLeft + compactArtSide + 14) : portraitSidePad)
                                let clampedX = min(max(16, anchorLeft), screenW - popW - 16)
                                let anchorY: CGFloat = {
                                    if splitLandscape {
                                        return min(screenH - popH - 36, max(safeTop + 80, screenH * 0.56))
                                    }
                                    if player.showLyrics {
                                        return compactHeaderInsetBottom + 8
                                    }
                                    // 封面模式：优先弹在歌名正下方，若靠底则自动翻到歌名正上方
                                    let belowY = expandedMetaY + expandedMetaH + 10
                                    if belowY + popH < screenH - safeBottom - 20 {
                                        return belowY
                                    }
                                    return max(safeTop + 44, expandedMetaY - popH - 10)
                                }()

                                ZStack(alignment: .topLeading) {
                                    Color.black.opacity(0.001)
                                        .ignoresSafeArea()
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                                                showTrackJumpPopover = false
                                            }
                                            refreshAutoHideState()
                                        }

                                    trackJumpPopoverCard(track: track)
                                        .frame(width: popW)
                                        .offset(x: clampedX, y: anchorY)
                                        .transition(.opacity.combined(with: .scale(scale: 0.86, anchor: .topLeading)))
                                }
                                .frame(width: screenW, height: screenH)
                                .zIndex(40)
                            }

                            // 临时轻提示胶囊
                            if let banner = player.statusBanner {
                                VStack {
                                    Text(banner)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 8)
                                        .glassEffect(.regular, in: .capsule)
                                        .padding(.top, safeTop + 44)
                                    Spacer()
                                }
                                .transition(.move(edge: .top).combined(with: .opacity))
                                .allowsHitTesting(false)
                            }
                        }
                        .frame(width: screenW, height: screenH)
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
                            if abs(newSize.width - currentStageSize.width) >= 1 || abs(newSize.height - currentStageSize.height) >= 1 {
                                currentStageSize = newSize
                                if isSplitLandscape {
                                    cancelAutoHideTask()
                                    areLyricControlsHidden = false
                                }
                                syncStageLayoutInsets()
                            }
                        }
                    }
                    .ignoresSafeArea()
                }
                .onAppear {
                    currentSafeTop = safeTop
                    currentSafeBottom = safeBottom
                    areLyricControlsHidden = false
                    isLyricOverlayMounted = true
                    lyricOverlayAlpha = 1.0
                    hasSettledEntrance = false
                    wireCanvasTapInteraction()
                    player.stage.setLyricsLayerVisible(player.showLyrics)
                    player.setStageVisualVisible(player.shouldStageVisualBeActive)
                    syncStageLayoutInsets()
                    refreshAutoHideState()
                    withAnimation(.spring(duration: 0.58, bounce: 0.06)) {
                        hasSettledEntrance = true
                    }
                    // 避免在 Zoom 展开动画第 1 帧查询音频路由引起掉帧
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(180))
                        guard player.isPlayerExpanded else { return }
                        player.refreshSystemVolume()
                        syncStageLayoutInsets()
                    }
                }
                .onDisappear {
                    player.setStageVisualVisible(false)
                    cancelAutoHideTask()
                    overlayUnmountTask?.cancel()
                    overlayUnmountTask = nil
                    areLyricControlsHidden = false
                    isLyricOverlayMounted = true
                    lyricOverlayAlpha = 1.0
                    hasSettledEntrance = false
                }
                .onChange(of: safeTop) { _, newTop in
                    if abs(newTop - currentSafeTop) >= 1 {
                        currentSafeTop = newTop
                        syncStageLayoutInsets()
                    }
                }
                .onChange(of: safeBottom) { _, newBot in
                    if abs(newBot - currentSafeBottom) >= 1 {
                        currentSafeBottom = newBot
                        syncStageLayoutInsets()
                    }
                }
                .onChange(of: player.showLyrics) { _, lyricsOn in
                    player.setStageVisualVisible(player.shouldStageVisualBeActive)
                    if !lyricsOn {
                        cancelAutoHideTask()
                        overlayUnmountTask?.cancel()
                        overlayUnmountTask = nil
                        areLyricControlsHidden = false
                        isLyricOverlayMounted = true
                        lyricOverlayAlpha = 1.0
                    } else {
                        revealControlsAndResetTimer()
                    }
                    syncStageLayoutInsets()
                }
                .onChange(of: player.isPlaying) { _, playing in
                    if !playing {
                        // 原版暂停立即唤出播控并取消收起计时器（0x1005c47fc）
                        revealControlsAndPauseAutoHide()
                    } else {
                        refreshAutoHideState()
                    }
                }
                .onChange(of: player.isBrowsingLyrics) { _, browsing in
                    if !browsing {
                        refreshAutoHideState()
                    }
                }
                .onChange(of: showQueueSheet) { _, open in
                    if open { revealControlsAndPauseAutoHide() } else { refreshAutoHideState() }
                }
                .onChange(of: showManualGlowSheet) { _, open in
                    if open { revealControlsAndPauseAutoHide() } else { refreshAutoHideState() }
                }
                .onChange(of: areLyricControlsHidden) { _, _ in
                    syncStageLayoutInsets()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.voiceOverStatusDidChangeNotification)) { _ in
                    // 原版 VoiceOver 守卫（0x1005c5388）：旁白开启时永不隐藏播控
                    if UIAccessibility.isVoiceOverRunning {
                        revealControlsAndPauseAutoHide()
                    } else {
                        refreshAutoHideState()
                    }
                }
                .sheet(isPresented: $showQueueSheet) {
                    QueueSheetView()
                        .preferredColorScheme(.dark)
                }
                .sheet(isPresented: $showManualGlowSheet) {
                    ManualGlowEditorSheet()
                        .preferredColorScheme(.dark)
                }
        }
        // 在独立 fullScreenCover 内显式锁定暗色，既不影响底层浅色 TabView，又让顶部时间/电量/信号状态栏图标自动呈清晰纯白色
        .preferredColorScheme(.dark)
    }

    // MARK: - 顶部下拉抓手（原版紧贴状态栏下方）

    private var topGrabberBar: some View {
        Button {
            HapticsManager.shared.sheetDismiss()
            dismissWithFluidAnimation()
        } label: {
            Capsule()
                .fill(Color.white.opacity(0.42))
                .frame(width: 38, height: 4.5)
                .frame(width: 140, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(AppleMusicPressScaleStyle())
        .accessibilityLabel("收回播放页")
    }

    // MARK: - iPad 横屏 / 宽窗口左右分栏播放页（单画布全景色块流光背景 + 左栏常驻播控 + 右栏全高宽屏歌词）

    private func shortLandscapeChrome(size: CGSize, safeBottom: CGFloat) -> some View {
        let start = PlayerLayout.lyricStart(size)
        let width = PlayerLayout.controlsWidth(size.width)
        let pad = min(62, size.width * 0.07)
        let art = max(1, min(size.height - 74, size.width - start - pad))
        return ZStack(alignment: .topLeading) {
            topGrabberBar
                .position(x: size.width / 2, y: 16)
            VStack(spacing: 8) {
                if let track = player.currentTrack {
                    HStack(spacing: 4) {
                        trackTitleArtistMenu(track: track, artistFontSize: 14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        headerAccessoryButtons(track: track)
                    }
                }
                bottomControlsPanel
            }
            .frame(width: width)
            .position(x: pad + width / 2, y: (size.height + 28 - safeBottom) / 2)
            if !player.showLyrics, let track = player.currentTrack {
                ArtworkImageView(urlString: track.artworkUrl, preloadedImage: player.currentArtworkImage,
                                 cornerRadius: 12, bridgeBaseURL: player.bridgeBaseURL, maxPixelSize: 640)
                    .frame(width: art, height: art)
                    .position(x: (start + size.width - pad) / 2, y: size.height / 2)
                    .onTapGesture { player.showLyrics = true }
            }
        }
        .frame(width: size.width, height: size.height)
    }

    @ViewBuilder
    private func ipadSplitLandscapeChrome(
        screenW: CGFloat,
        screenH: CGFloat,
        safeTop: CGFloat,
        safeBottom: CGFloat
    ) -> some View {
        let leftMargin = min(68.0, max(36.0, screenW * 0.052))
        let colW = min(430.0, max(330.0, screenW * 0.365))
        let coverOnlyColW = min(460.0, max(360.0, screenW * 0.40))
        let activeColW = player.showLyrics ? colW : coverOnlyColW
        let verticalBudget = screenH - safeTop - safeBottom - 54.0
        let artSide = min(activeColW, max(1.0, verticalBudget - 300.0))
        let artScale: CGFloat = player.isPlaying ? 1.0 : 0.90
        let leftColCenterX = player.showLyrics ? (leftMargin + colW * 0.5) : (screenW * 0.5)
        let colCenterY = safeTop + 26.0 + (screenH - safeTop - safeBottom - 36.0) * 0.5

        ZStack(alignment: .topLeading) {
            // 顶部居中收起抓手
            topGrabberBar
                .position(x: screenW * 0.5, y: max(18, safeTop + 12))
                .zIndex(20)

            // 左侧（纯封面模式自动平滑居中）：大封面 + 歌名歌手 + 进度条 + 完整 5 键播控 + 音量条 + AirPlay 路由
            VStack(spacing: 0) {
                if let track = player.currentTrack {
                    ArtworkImageView(
                        urlString: track.artworkUrl,
                        preloadedImage: player.currentArtworkImage,
                        cornerRadius: 0,
                        bridgeBaseURL: player.bridgeBaseURL,
                        maxPixelSize: 1024
                    )
                    .frame(width: artSide, height: artSide)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.black.opacity(0.24))
                            .shadow(
                                color: Color.black.opacity(player.isPlaying ? 0.42 : 0.24),
                                radius: player.isPlaying ? 26 : 16,
                                y: player.isPlaying ? 14 : 6
                            )
                    )
                    .scaleEffect(artScale * (hasSettledEntrance ? 1.0 : 0.92), anchor: .center)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        HapticsManager.shared.toggleSwitch()
                        withAnimation(.spring(duration: 0.46, bounce: 0.05)) {
                            player.showLyrics.toggle()
                        }
                    }
                    .animation(.spring(duration: 0.42, bounce: 0.14), value: player.isPlaying)

                    HStack(alignment: .center, spacing: 10) {
                        trackTitleArtistMenu(track: track, artistFontSize: 16.5)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        headerAccessoryButtons(track: track)
                    }
                    .padding(.top, 22)
                }

                NowPlayingProgressScrubber(
                    isScrubbing: $isScrubbing,
                    isVisible: true,
                    onInteractionBegan: {},
                    onInteractionEnded: {}
                )
                .padding(.top, 14)

                // iPad 宽屏完整 5 键播控：随机 / 上一首 / 播放暂停 / 下一首 / 循环
                HStack(spacing: 0) {
                    AppleMusicCleanIconButton(
                        systemImage: "shuffle",
                        iconFont: .system(size: 17, weight: .semibold),
                        foreground: player.isShuffled ? .white : .white.opacity(0.56),
                        hitSize: 40,
                        isSolidPillActive: player.isShuffled
                    ) {
                        HapticsManager.shared.transportTap(isPrimary: false)
                        player.toggleShuffle()
                    }
                    .accessibilityLabel(player.isShuffled ? "关闭随机播放" : "开启随机播放")

                    Spacer(minLength: 8)

                    AppleMusicCleanIconButton(
                        systemImage: "backward.fill",
                        iconFont: .system(size: 28, weight: .semibold),
                        foreground: .white,
                        hitSize: 50
                    ) {
                        HapticsManager.shared.transportTap(isPrimary: false)
                        player.previousTrack()
                    }
                    .accessibilityLabel("上一首")

                    Spacer(minLength: 8)

                    AppleMusicCleanIconButton(
                        systemImage: player.isPlaying ? "pause.fill" : "play.fill",
                        iconFont: .system(size: 38, weight: .bold),
                        foreground: .white,
                        hitSize: 60
                    ) {
                        HapticsManager.shared.transportTap(isPrimary: true)
                        player.togglePlayPause()
                    }
                    .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

                    Spacer(minLength: 8)

                    AppleMusicCleanIconButton(
                        systemImage: "forward.fill",
                        iconFont: .system(size: 28, weight: .semibold),
                        foreground: .white,
                        hitSize: 50
                    ) {
                        HapticsManager.shared.transportTap(isPrimary: false)
                        player.nextTrack()
                    }
                    .accessibilityLabel("下一首")

                    Spacer(minLength: 8)

                    AppleMusicCleanIconButton(
                        systemImage: player.repeatMode == .one ? "repeat.1" : "repeat",
                        iconFont: .system(size: 17, weight: .semibold),
                        foreground: player.repeatMode == .off ? .white.opacity(0.56) : .white,
                        hitSize: 40,
                        isSolidPillActive: player.repeatMode != .off
                    ) {
                        HapticsManager.shared.transportTap(isPrimary: false)
                        player.cycleRepeatMode()
                    }
                    .accessibilityLabel("切换循环模式")
                }
                .padding(.top, 18)

                volumeControlBar
                    .padding(.top, 20)

                // 左下角 AirPlay 音频输出路由行
                HStack(spacing: 8) {
                    AirPlayCleanButton(hitSize: 34)
                    Text(player.audioRouteName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.top, 14)
            }
            .frame(width: activeColW)
            .background(Color.clear.contentShape(Rectangle()))
            .opacity(hasSettledEntrance ? 1.0 : 0.0)
            .position(x: leftColCenterX, y: colCenterY + (hasSettledEntrance ? 0 : 20))
            .animation(.spring(duration: 0.46, bounce: 0.05), value: player.showLyrics)
            .animation(.spring(duration: 0.56, bounce: 0.06), value: hasSettledEntrance)

            // 右上角悬浮圆形快捷按钮（歌词模式：仅保留简洁译文开关，更多选项统一收纳在封面下方「…」菜单）
            if player.showLyrics {
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                        player.toggleTranslation()
                    }
                } label: {
                    ZStack {
                        if player.showTranslation {
                            Circle()
                                .fill(Color.white.opacity(0.92))
                        }
                        Image(systemName: "translate")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(player.showTranslation ? Color.black.opacity(0.76) : Color.white)
                    }
                    .frame(width: 42, height: 42)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.clear.interactive(), in: .circle)
                .hoverEffect(.highlight)
                .accessibilityLabel("切换歌词翻译")
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(.top, max(32, safeTop + 28))
                .padding(.trailing, 32)
                .opacity(hasSettledEntrance ? 1.0 : 0.0)
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
                .animation(.spring(duration: 0.36, bounce: 0.04), value: player.showLyrics)
            }

            // 右下角悬浮功能键（词源标识 + 歌词开关 + 待播队列）
            HStack(spacing: 14) {
                if player.showLyrics, !player.lyricSourceLabel.isEmpty {
                    Text(player.lyricSourceLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.72))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            Capsule()
                                .fill(Color.white.opacity(0.12))
                                .overlay(
                                    Capsule()
                                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                                )
                        )
                }

                AppleMusicCleanIconButton(
                    systemImage: "quote.bubble.fill",
                    iconFont: .system(size: 19, weight: .medium),
                    foreground: .white.opacity(0.86),
                    hitSize: 44,
                    isSolidPillActive: player.showLyrics
                ) {
                    HapticsManager.shared.toggleSwitch()
                    withAnimation(.spring(duration: 0.46, bounce: 0.05)) {
                        player.showLyrics.toggle()
                    }
                }
                .hoverEffect(.highlight)
                .accessibilityLabel(player.showLyrics ? "隐藏歌词" : "显示歌词")

                AppleMusicCleanIconButton(
                    systemImage: "list.bullet",
                    iconFont: .system(size: 20, weight: .medium),
                    foreground: .white.opacity(0.86),
                    hitSize: 44,
                    badgeImage: player.isShuffled ? "shuffle" : nil
                ) {
                    HapticsManager.shared.toggleSwitch()
                    showQueueSheet = true
                }
                .hoverEffect(.highlight)
                .accessibilityLabel("待播队列")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            .padding(.trailing, 32)
            .padding(.bottom, max(24, safeBottom + 18))
            .opacity(hasSettledEntrance ? 1.0 : 0.0)
            .animation(.spring(duration: 0.56, bounce: 0.05), value: hasSettledEntrance)
        }
        .frame(width: screenW, height: screenH)
    }

    // MARK: - 歌词区左下角悬浮原生液态玻璃翻译开关（保留原版图 1 液态玻璃圆钮，自动隐藏时同步淡出）

    private func lyricOverlayChrome(horizontalPad: CGFloat) -> some View {
        VStack(spacing: 8) {
            if let err = player.stageErrorCode {
                Text("歌词舞台异常：\(err)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .glassEffect(.regular.tint(.orange.opacity(0.55)), in: .capsule)
            }
            HStack {
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                        player.toggleTranslation()
                    }
                    revealControlsAndResetTimer()
                } label: {
                    ZStack {
                        if player.showTranslation {
                            Circle()
                                .fill(Color.white.opacity(0.90))
                        }
                        Image(systemName: "translate")
                            .font(.system(size: 16.5, weight: .medium))
                            .foregroundStyle(player.showTranslation ? Color.black.opacity(0.74) : Color.white)
                    }
                    .frame(width: 38, height: 38)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.clear.interactive(), in: .circle)
                .accessibilityLabel("切换歌词翻译")

                Spacer()

                if !player.lyricSourceLabel.isEmpty {
                    Text(player.lyricSourceLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.78))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            Capsule()
                                .fill(Color.white.opacity(0.13))
                                .overlay(
                                    Capsule()
                                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                                )
                        )
                }
            }
            .padding(.horizontal, horizontalPad)
            .padding(.bottom, 22)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 顶部右侧 ☆ 收藏 & … 菜单（干净无圈图标，菜单内置「手动长音特效」）

    @ViewBuilder
    private func trackOptionsMenuContent(track: TrackItem) -> some View {
        let scriptAction = player.chineseScriptToggleAction(for: track)
        let activeSourcePref = player.lyricSourcePref(for: track)

        Section {
            LocalLibraryAction(track: track)
            Button {
                showManualGlowSheet = true
            } label: {
                Label("手动长音特效...", systemImage: "sparkles")
            }

            if let scriptAction {
                Button {
                    player.setChineseScriptMode(scriptAction.targetMode, for: track)
                    revealControlsAndResetTimer()
                } label: {
                    Label(scriptAction.title, systemImage: "character.textbox")
                }
            }
        }

        Section {
            Picker(
                selection: Binding(
                    get: { activeSourcePref },
                    set: { player.setLyricSourcePref($0, for: track) }
                )
            ) {
                ForEach(LyricSourcePref.allCases) { pref in
                    Text(pref.label).tag(pref)
                }
            } label: {
                Label("本曲词源（\(activeSourcePref.shortLabel)）", systemImage: "text.quote")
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

        Section {
            Button {
                jumpToArtistAndDismiss(track, fromSystemMenu: true)
            } label: {
                Label("前往艺人 · \(player.displayArtist(for: track))", systemImage: "music.mic")
            }

            if !track.album.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button {
                    jumpToAlbumAndDismiss(track, fromSystemMenu: true)
                } label: {
                    Label("前往专辑 · \(track.album)", systemImage: "square.stack")
                }
            }
        }

        Section {
            Button {
                dismissWithFluidAnimation()
            } label: {
                Label("收起到主界面", systemImage: "chevron.down")
            }
        }
    }

    /// 立刻把目标艺人页加入预取队列并平滑收起播放页，收起瞬间无缝推入艺人页
    private func jumpToArtistAndDismiss(_ track: TrackItem, fromSystemMenu: Bool = false) {
        showTrackJumpPopover = false
        if fromSystemMenu {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(90))
                guard !Task.isCancelled, player.isPlayerExpanded else { return }
                player.navigateToArtist(from: track)
                dismissWithFluidAnimation()
            }
        } else {
            player.navigateToArtist(from: track)
            dismissWithFluidAnimation()
        }
    }

    /// 立刻把目标专辑页加入预取队列并平滑收起播放页，收起瞬间无缝推入专辑页
    private func jumpToAlbumAndDismiss(_ track: TrackItem, fromSystemMenu: Bool = false) {
        showTrackJumpPopover = false
        if fromSystemMenu {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(90))
                guard !Task.isCancelled, player.isPlayerExpanded else { return }
                player.navigateToAlbum(from: track)
                dismissWithFluidAnimation()
            }
        } else {
            player.navigateToAlbum(from: track)
            dismissWithFluidAnimation()
        }
    }

    /// 原版同款：点击歌名 / 艺人时原文字保持原地不动，凭空在下方弹出液态玻璃浮层（对照录屏 2）
    private func trackTitleArtistMenu(track: TrackItem, artistFontSize: CGFloat) -> some View {
        let titleText = player.displayTitle(for: track)
        let artistText = player.displayArtist(for: track)

        return Button {
            HapticsManager.shared.toggleSwitch()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                showTrackJumpPopover.toggle()
            }
            if showTrackJumpPopover {
                revealControlsAndPauseAutoHide()
            } else {
                refreshAutoHideState()
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(titleText)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(artistText)
                    .font(.system(size: artistFontSize))
                    .foregroundStyle(.white.opacity(0.70))
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 凭空弹出的独立液态玻璃卡片（含副标题艺人名 / 专辑名）
    private func trackJumpPopoverCard(track: TrackItem) -> some View {
        let artistText = player.displayArtist(for: track)
        let albumText = track.album.trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(spacing: 0) {
            Button {
                jumpToArtistAndDismiss(track)
            } label: {
                HStack(spacing: 14) {
                    Image(systemName: "music.mic")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("前往艺人")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(.white)
                        Text(artistText)
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.62))
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !albumText.isEmpty {
                Divider()
                    .overlay(Color.white.opacity(0.14))
                    .padding(.leading, 56)

                Button {
                    jumpToAlbumAndDismiss(track)
                } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "square.stack")
                            .font(.system(size: 19, weight: .medium))
                            .foregroundStyle(.white.opacity(0.92))
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("前往专辑")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(.white)
                            Text(albumText)
                                .font(.system(size: 13))
                                .foregroundStyle(.white.opacity(0.62))
                                .lineLimit(1)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .fill(Color.black.opacity(0.26))
        )
        .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(Color.white.opacity(0.20), lineWidth: 0.7)
        )
        .shadow(color: .black.opacity(0.32), radius: 22, y: 12)
    }

    private func headerAccessoryButtons(track: TrackItem) -> some View {
        let fav = player.isTrackFavorite(track)
        return HStack(spacing: 4) {
            AppleMusicCleanIconButton(
                systemImage: fav ? "star.fill" : "star",
                iconFont: .system(size: 19, weight: .medium),
                foreground: fav ? .white : .white.opacity(0.86),
                hitSize: 38
            ) {
                _ = player.toggleTrackFavorite(track)
                revealControlsAndResetTimer()
            }
            .accessibilityLabel(fav ? "取消喜欢" : "喜欢")

            Menu {
                trackOptionsMenuContent(track: track)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.88))
                    .frame(width: 38, height: 38)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("更多选项")
        }
    }

    // MARK: - 底部播控区（严格对齐原版比例与 4 层视差瀑布显隐动画：1.0× / 0.6× / 0.4× / 0.2×）

    private var bottomControlsPanel: some View {
        let compact = PlayerLayout.shortLandscape(currentStageSize)
        let hidden = controlsCurrentlyHidden
        let travelY = controlsCollapseTravelY
        let alphaSpring = hidden ? Self.appleControlsSpringB : Self.appleControlsSpringA

        return VStack(spacing: 0) {
            // Tier 1 (1.0× ΔY): 独立子视图进度条（像素级对齐原版 Apple Music 纵向比例：进度条居中 ~64% 屏高）
            NowPlayingProgressScrubber(
                isScrubbing: $isScrubbing,
                isVisible: !hidden,
                onInteractionBegan: { cancelAutoHideTask() },
                onInteractionEnded: { refreshAutoHideState() }
            )
            .offset(y: hidden ? travelY * 1.0 : 0)
            .animation(Self.appleControlsSpringA, value: hidden)
            .opacity(hidden ? 0.0 : 1.0)
            .animation(alphaSpring, value: hidden)

            // Tier 2 (0.6× ΔY): 上一首 / 播放暂停 / 下一首（原版干净白色大图标，上下留足呼吸间距）
            HStack(spacing: compact ? 32 : 52) {
                AppleMusicCleanIconButton(
                    systemImage: "backward.fill",
                    iconFont: .system(size: 29, weight: .semibold),
                    foreground: .white,
                    hitSize: 54
                ) {
                    HapticsManager.shared.transportTap(isPrimary: false)
                    player.previousTrack()
                    revealControlsAndResetTimer()
                }
                .accessibilityLabel("上一首")

                AppleMusicCleanIconButton(
                    systemImage: player.isPlaying ? "pause.fill" : "play.fill",
                    iconFont: .system(size: 40, weight: .bold),
                    foreground: .white,
                    hitSize: 64
                ) {
                    HapticsManager.shared.transportTap(isPrimary: true)
                    player.togglePlayPause()
                    revealControlsAndResetTimer()
                }
                .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

                AppleMusicCleanIconButton(
                    systemImage: "forward.fill",
                    iconFont: .system(size: 29, weight: .semibold),
                    foreground: .white,
                    hitSize: 54
                ) {
                    HapticsManager.shared.transportTap(isPrimary: false)
                    player.nextTrack()
                    revealControlsAndResetTimer()
                }
                .accessibilityLabel("下一首")
            }
            .padding(.top, compact ? 4 : 22)
            .offset(y: hidden ? travelY * 0.6 : 0)
            .animation(Self.appleControlsSpringA, value: hidden)
            .opacity(hidden ? 0.0 : 1.0)
            .animation(alphaSpring, value: hidden)

            // Tier 3 (0.4× ΔY): 音量条
            volumeControlBar
                .padding(.top, compact ? 4 : 30)
                .offset(y: hidden ? travelY * 0.4 : 0)
                .animation(Self.appleControlsSpringA, value: hidden)
                .opacity(hidden ? 0.0 : 1.0)
                .animation(alphaSpring, value: hidden)

            // Tier 4 (0.2× ΔY): 底部三功能键：歌词开关 / AirPlay / 待播队列（干净无白边，歌词激活态采用原版白底反色圆点）
            VStack(spacing: 3) {
                HStack {
                    AppleMusicCleanIconButton(
                        systemImage: "quote.bubble.fill",
                        iconFont: .system(size: 19, weight: .medium),
                        foreground: .white.opacity(0.82),
                        hitSize: 44,
                        isSolidPillActive: player.showLyrics
                    ) {
                        HapticsManager.shared.toggleSwitch()
                        withAnimation(.spring(duration: 0.44, bounce: 0.04)) {
                            player.showLyrics.toggle()
                        }
                    }
                    .accessibilityLabel(player.showLyrics ? "隐藏歌词" : "显示歌词")

                    Spacer()

                    AirPlayCleanButton(hitSize: 44)

                    Spacer()

                    AppleMusicCleanIconButton(
                        systemImage: "list.bullet",
                        iconFont: .system(size: 20, weight: .medium),
                        foreground: .white.opacity(0.84),
                        hitSize: 44,
                        badgeImage: player.isShuffled ? "shuffle" : nil
                    ) {
                        HapticsManager.shared.toggleSwitch()
                        showQueueSheet = true
                    }
                    .accessibilityLabel("待播队列")
                }
                .padding(.horizontal, 18)

                Text(player.audioRouteName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.56))
                    .lineLimit(1)
            }
            .padding(.top, compact ? 4 : 16)
            .offset(y: hidden ? travelY * 0.2 : 0)
            .animation(Self.appleControlsSpringA, value: hidden)
            .opacity(hidden ? 0.0 : 1.0)
            .animation(alphaSpring, value: hidden)
        }
    }

    private var volumeControlBar: some View {
        NowPlayingVolumeSlider(
            onInteractionBegan: { cancelAutoHideTask() },
            onInteractionEnded: { refreshAutoHideState() }
        )
    }

    // MARK: - 自动隐藏 / 全屏底部热区唤出 / 松手速度显隐（1:1 复刻 Apple Music iOS 26.1）

    private func wireCanvasTapInteraction() {
        // WebGL2 兼容回调（Metal 模式下优先走下方的 onBottomTapRevealControls 与 onWindowInteraction）
        player.stage.onCanvasTap = {
            if controlsCurrentlyHidden {
                revealControlsAndResetTimer()
            } else if player.showLyrics && player.isPlaying {
                refreshAutoHideState()
            }
        }
        // 原版全屏底部播控原占位热区轻点（0x9819cc）：仅唤出播控并重启 4.0s 倒计时，绝不误触底下歌词
        player.stage.onBottomTapRevealControls = {
            revealControlsAndResetTimer()
        }
        // 原版全局窗口触屏顺延（WindowDidReceiveEvent 0x1005d5950）：仅在播控可见态顺延 4.0s 倒计时
        player.stage.onWindowInteraction = {
            if player.showLyrics && !controlsCurrentlyHidden && player.isPlaying {
                refreshAutoHideState()
            }
        }
        // 原版松手滚动速度触发显隐（scrollViewWillEndDragging 0x997d28）：上滑收起 / 下滑唤出 / 慢拖停稳不变
        // iPad 横屏左右分栏下左栏常驻播控，无需跟随右侧歌词滚动显隐
        player.stage.onScrollControlsVisibilityChanged = { shouldHide in
            guard player.isPlayerExpanded, player.showLyrics, !isSplitLandscape else { return }
            if shouldHide {
                hideControlsForLyrics()
            } else {
                revealControlsAndResetTimer()
            }
        }
    }

    private func setLyricControlsHidden(_ hidden: Bool) {
        if hidden && UIAccessibility.isVoiceOverRunning { return }
        guard areLyricControlsHidden != hidden else { return }

        overlayUnmountTask?.cancel()
        overlayUnmountTask = nil

        areLyricControlsHidden = hidden
        if hidden {
            // 收起时翻译玻璃圆钮与词源胶囊 0.0s 沿 Spring B (986/62) 极速淡出，220ms 后卸载视图停止 .glassEffect 背景回读
            withAnimation(Self.appleControlsSpringB) {
                lyricOverlayAlpha = 0.0
            }
            overlayUnmountTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled, areLyricControlsHidden else { return }
                isLyricOverlayMounted = false
            }
        } else {
            // 展开时先挂载于 alpha=0，再严格延迟 0.15s 沿 Spring A (300/40) 柔和淡入（0x10029ad74），避免同帧合批跳过淡入
            if !isLyricOverlayMounted {
                lyricOverlayAlpha = 0.0
                isLyricOverlayMounted = true
                overlayUnmountTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled, !areLyricControlsHidden else { return }
                    withAnimation(Self.appleControlsSpringA) {
                        lyricOverlayAlpha = 1.0
                    }
                }
            } else {
                withAnimation(Self.appleControlsSpringA.delay(0.15)) {
                    lyricOverlayAlpha = 1.0
                }
            }
        }
        syncStageLayoutInsets()
    }

    private func hideControlsForLyrics() {
        cancelAutoHideTask()
        setLyricControlsHidden(true)
    }

    private func revealControlsAndResetTimer() {
        cancelAutoHideTask()
        setLyricControlsHidden(false)
        refreshAutoHideState()
    }

    private func revealControlsAndPauseAutoHide() {
        cancelAutoHideTask()
        setLyricControlsHidden(false)
    }

    private func refreshAutoHideState() {
        cancelAutoHideTask()
        guard !isSplitLandscape,
              player.isPlayerExpanded,
              player.showLyrics,
              player.isPlaying,
              !isScrubbing,
              !player.isBrowsingLyrics,
              !showQueueSheet,
              !showManualGlowSheet,
              !UIAccessibility.isVoiceOverRunning else {
            return
        }

        autoHideTask = Task {
            try? await Task.sleep(for: .seconds(4.0))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard player.isPlayerExpanded,
                      player.showLyrics,
                      player.isPlaying,
                      !isScrubbing,
                      !player.isBrowsingLyrics,
                      !showQueueSheet,
                      !showManualGlowSheet,
                      !UIAccessibility.isVoiceOverRunning else { return }
                setLyricControlsHidden(true)
            }
        }
    }

    private func cancelAutoHideTask() {
        autoHideTask?.cancel()
        autoHideTask = nil
    }

    private func dismissWithFluidAnimation() {
        cancelAutoHideTask()
        overlayUnmountTask?.cancel()
        overlayUnmountTask = nil
        // 直接交由 iOS 26 原生 .navigationTransition(.zoom) 执行 120Hz 液态玻璃卡片缩回动画
        onDismiss()
    }

    private func syncStageLayoutInsets() {
        if isSplitLandscape {
            let screenW = currentStageSize.width
            let compact = PlayerLayout.shortLandscape(currentStageSize)
            let rightMargin = compact ? min(62, screenW * 0.07) : min(104, max(78, screenW * 0.075))
            let leftInset = PlayerLayout.lyricStart(currentStageSize)
            let topInset = max(36.0, currentSafeTop + 22.0)
            let bottomInset = max(62.0, currentSafeBottom + 48.0)
            player.updateStageInsets(
                top: topInset,
                bottom: bottomInset,
                left: leftInset,
                right: rightMargin,
                widescreen: !compact
            )
            player.stage.updateFullscreenControlsState(
                isHidden: false,
                bottomTapAreaHeight: 0
            )
            return
        }

        // 顶部严格对齐确定性的 76×76 紧凑抬头下缘（永不因模式切换或播控显隐跳变导致歌词锚点乱跳）；
        // 底部边罩在 Metal 侧沿 Spring A (300/40) 120Hz 平滑过渡（收起延迟 0.10s / 展开 0.0s）
        let topInset = max(120, compactHeaderInsetBottom)
        let controlsPad = max(12, currentSafeBottom + 4)
        let overlayH = (player.showLyrics && isLyricOverlayMounted) ? lyricOverlayHeight : 0
        let protectedBottomHeight = bottomControlsHeight + overlayH
        let bottomInset: CGFloat = controlsCurrentlyHidden
            ? max(24, currentSafeBottom + 16)
            : max(290, protectedBottomHeight + 6)
        let sideInset: CGFloat = isRegularPortrait
            ? max(24.0, (currentStageSize.width - min(620.0, currentStageSize.width - 96.0)) * 0.5)
            : 0.0
        player.updateStageInsets(
            top: topInset,
            bottom: bottomInset,
            left: sideInset,
            right: sideInset,
            widescreen: isRegularPortrait
        )
        // 同步底部播控保护区 / 全屏唤出热区高度：可见态完整覆盖翻译圆钮、词源胶囊与全部播控空白区，杜绝点击穿透
        player.stage.updateFullscreenControlsState(
            isHidden: controlsCurrentlyHidden,
            bottomTapAreaHeight: Double(controlsCurrentlyHidden ? (bottomControlsHeight + controlsPad) : protectedBottomHeight)
        )
    }
}

/// 实时双向同步系统硬件音量的原生手感滑块：
/// - 显示值严格对齐 `AVAudioSession.outputVolume`，硬件音量键 / 控制中心 / AirPods 调节时平滑跟随；
/// - 横向拖动时展开加粗轨道、触达 0% / 100% 端点触发系统同款 `.light` 轻震；
/// - 轻点左右喇叭图标可按步进微调系统音量。
private struct NowPlayingVolumeSlider: View {
    @Environment(PlayerStore.self) private var player

    let onInteractionBegan: () -> Void
    let onInteractionEnded: () -> Void

    @State private var isDragging: Bool = false
    @State private var dragVolume: Float = 0.5
    @State private var hasRejectedCurrentDrag: Bool = false
    @State private var hasHitBoundaryHaptic: Bool = false

    var body: some View {
        let shownVolume = isDragging ? dragVolume : player.volume
        let ratio = CGFloat(min(1, max(0, shownVolume)))
        let barHeight: CGFloat = isDragging ? 11.0 : 6.0

        HStack(spacing: 10) {
            Button {
                let updated = player.stepVolume(delta: -0.08)
                if updated <= 0.001 {
                    HapticsManager.shared.sliderBoundary()
                } else {
                    HapticsManager.shared.sliderEngage()
                }
                onInteractionEnded()
            } label: {
                Image(systemName: "speaker.fill")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(isDragging && shownVolume <= 0.01 ? 0.96 : 0.62))
                    .frame(width: 22, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("减小音量")

            GeometryReader { volGeo in
                let w = max(1, volGeo.size.width)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(isDragging ? 0.28 : 0.24))
                        .frame(height: barHeight)
                    Capsule()
                        .fill(Color.white.opacity(isDragging ? 0.98 : 0.84))
                        .frame(width: max(0, w * ratio), height: barHeight)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .animation(isDragging ? nil : .spring(response: 0.22, dampingFraction: 0.86), value: ratio)
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        .onChanged { val in
                            if hasRejectedCurrentDrag { return }
                            if !isDragging {
                                let absX = abs(val.translation.width)
                                let absY = abs(val.translation.height)
                                // 明显纵向滑动让位给系统下拉收起播放页，绝不误改音量
                                if absY > 10 && absY > absX * 1.35 {
                                    hasRejectedCurrentDrag = true
                                    return
                                }
                                // 横向移动超过 4pt 进入跟手滑块展开态；极短轻点留到 onEnded 一次提交
                                guard absX >= 4 else { return }
                                isDragging = true
                                hasHitBoundaryHaptic = false
                                onInteractionBegan()
                                player.beginVolumeDrag()
                                HapticsManager.shared.sliderEngage()
                            }
                            let r = Float(min(1, max(0, val.location.x / w)))
                            dragVolume = r
                            if r <= 0.004 || r >= 0.996 {
                                if !hasHitBoundaryHaptic {
                                    hasHitBoundaryHaptic = true
                                    HapticsManager.shared.sliderBoundary()
                                }
                            } else if r > 0.025 && r < 0.975 {
                                hasHitBoundaryHaptic = false
                            }
                            player.updateVolume(r)
                        }
                        .onEnded { val in
                            if hasRejectedCurrentDrag {
                                hasRejectedCurrentDrag = false
                                return
                            }
                            let finalVal = Float(min(1, max(0, val.location.x / w)))
                            if isDragging {
                                dragVolume = finalVal
                                isDragging = false
                                hasHitBoundaryHaptic = false
                                player.endVolumeDrag(finalVal)
                            } else if hypot(val.translation.width, val.translation.height) < 10 {
                                // 单点音量条直接平滑定位并触发轻震
                                dragVolume = finalVal
                                player.beginVolumeDrag()
                                player.endVolumeDrag(finalVal)
                                if finalVal <= 0.004 || finalVal >= 0.996 {
                                    HapticsManager.shared.sliderBoundary()
                                } else {
                                    HapticsManager.shared.sliderEngage()
                                }
                            }
                            onInteractionEnded()
                        }
                )
            }
            .frame(height: 24)
            .animation(.spring(response: 0.24, dampingFraction: 0.80), value: isDragging)

            Button {
                let updated = player.stepVolume(delta: 0.08)
                if updated >= 0.999 {
                    HapticsManager.shared.sliderBoundary()
                } else {
                    HapticsManager.shared.sliderEngage()
                }
                onInteractionEnded()
            } label: {
                Image(systemName: "speaker.wave.3.fill")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(isDragging && shownVolume >= 0.99 ? 0.96 : 0.62))
                    .frame(width: 22, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("增大音量")
        }
        .onDisappear {
            if isDragging {
                isDragging = false
                player.endVolumeDrag(dragVolume)
            }
            hasRejectedCurrentDrag = false
            hasHitBoundaryHaptic = false
        }
    }
}

/// 独立播放进度条子视图：
/// - 仅支持横向相对拖动，彻底去掉单点跳转，避免听歌时误触进度条跳歌；
/// - 拖动期间实时同步逐字歌词高亮与滚动锚点，松手才真正提交音频 seek；
/// - 播放中由局部 `TimelineView(.animation(minimumInterval: 1/60))` 依据单调时钟锚点丝滑推进，
///   彻底消除周期轮询导致的进度条卡顿与秒数忽快忽慢；暂停、隐藏或退后台时自动休眠零开销。
private struct NowPlayingProgressScrubber: View {
    @Environment(PlayerStore.self) private var player

    @Binding var isScrubbing: Bool
    let isVisible: Bool
    let onInteractionBegan: () -> Void
    let onInteractionEnded: () -> Void

    @State private var scrubPositionSec: Double = 0
    @State private var scrubStartSec: Double = 0
    @State private var scrubStartTranslationX: CGFloat = 0
    @State private var hasRejectedCurrentDrag: Bool = false
    @State private var hasHitBoundaryHaptic: Bool = false
    @State private var frozenTimeSec: Double = 0

    var body: some View {
        let anchor = player.progressAnchor
        let shouldAnimateSmoothly = isVisible && !isScrubbing && anchor.isAdvancing && player.isAppForeground

        TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: !shouldAnimateSmoothly)) { _ in
            let dur = max(1.0, max(player.durationSec, anchor.durationSec))
            let hostNow = CACurrentMediaTime()
            let liveSec: Double = isVisible ? anchor.interpolatedTime(at: hostNow) : frozenTimeSec
            let shown = isScrubbing ? scrubPositionSec : liveSec
            let progress = min(1.0, max(0.0, shown / dur))
            let timeParts = PlaybackProgressAnchor.displayTimeComponents(positionSec: shown, durationSec: dur)

            VStack(spacing: 5) {
                GeometryReader { barGeo in
                    let w = max(1, barGeo.size.width)
                    let barHeight: CGFloat = isScrubbing ? 12.5 : 7.0
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(isScrubbing ? 0.28 : 0.22))
                            .frame(height: barHeight)
                        Capsule()
                            .fill(Color.white.opacity(isScrubbing ? 0.98 : 0.80))
                            .frame(width: max(0, w * progress), height: barHeight)
                    }
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 6, coordinateSpace: .local)
                            .onChanged { val in
                                if hasRejectedCurrentDrag { return }

                                if !isScrubbing {
                                    let absX = abs(val.translation.width)
                                    let absY = abs(val.translation.height)
                                    // 纵向擦碰直接忽略，只有明确横向拖动才进入进度条拖控
                                    if absY > absX * 1.35 {
                                        hasRejectedCurrentDrag = true
                                        return
                                    }
                                    let startSec = player.progressAnchor.interpolatedTime(at: CACurrentMediaTime())
                                    isScrubbing = true
                                    scrubStartSec = startSec
                                    scrubStartTranslationX = val.translation.width
                                    scrubPositionSec = startSec
                                    hasHitBoundaryHaptic = false
                                    onInteractionBegan()
                                    player.beginProgressScrubbing(initialSeconds: startSec)
                                    HapticsManager.shared.sliderEngage()
                                }

                                let deltaX = val.translation.width - scrubStartTranslationX
                                let rawTarget = scrubStartSec + Double(deltaX / w) * dur
                                let clamped = min(dur, max(0, rawTarget))

                                // 拖到 0:00 或曲尾边界后自动重锚，反方向回拉零死区并给轻触反馈
                                if rawTarget <= 0 {
                                    scrubStartSec = 0
                                    scrubStartTranslationX = val.translation.width
                                    if !hasHitBoundaryHaptic {
                                        hasHitBoundaryHaptic = true
                                        HapticsManager.shared.sliderBoundary()
                                    }
                                } else if rawTarget >= dur {
                                    scrubStartSec = dur
                                    scrubStartTranslationX = val.translation.width
                                    if !hasHitBoundaryHaptic {
                                        hasHitBoundaryHaptic = true
                                        HapticsManager.shared.sliderBoundary()
                                    }
                                } else {
                                    hasHitBoundaryHaptic = false
                                }

                                scrubPositionSec = clamped
                                player.previewProgressScrub(to: clamped)
                            }
                            .onEnded { val in
                                if hasRejectedCurrentDrag {
                                    hasRejectedCurrentDrag = false
                                    return
                                }
                                guard isScrubbing else { return }

                                let deltaX = val.translation.width - scrubStartTranslationX
                                let target = min(dur, max(0, scrubStartSec + Double(deltaX / w) * dur))
                                scrubPositionSec = target
                                frozenTimeSec = target
                                isScrubbing = false
                                hasHitBoundaryHaptic = false
                                player.endProgressScrubbing(commitSeconds: target)
                                onInteractionEnded()
                            }
                    )
                }
                .frame(height: 26)
                .animation(.spring(response: 0.25, dampingFraction: 0.80), value: isScrubbing)

                HStack {
                    Text(formatWholeSeconds(timeParts.elapsedSec))
                    Spacer()
                    if !player.qualityBadge.isEmpty {
                        Text(player.qualityBadge)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.72))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.white.opacity(0.14)))
                    }
                    Spacer()
                    Text("-\(formatWholeSeconds(timeParts.remainingSec))")
                }
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(isScrubbing ? 0.90 : 0.62))
                .offset(y: isScrubbing ? 1.5 : 0)
                .animation(.spring(response: 0.25, dampingFraction: 0.80), value: isScrubbing)
            }
        }
        .onChange(of: isVisible) { _, visible in
            if !visible {
                frozenTimeSec = player.progressAnchor.interpolatedTime(at: CACurrentMediaTime())
            }
        }
        .onDisappear {
            hasRejectedCurrentDrag = false
            hasHitBoundaryHaptic = false
            if isScrubbing {
                isScrubbing = false
                player.endProgressScrubbing(commitSeconds: nil)
                onInteractionEnded()
            }
        }
    }
}
