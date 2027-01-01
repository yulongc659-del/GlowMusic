import SwiftUI
import UIKit

/// iPad 侧边栏导航项：
/// - 顶部主入口：搜索 / 主页 / 调参
/// - 可折叠「资料库」分组：最近添加 / 最近播放 / 喜爱歌曲
/// - 可折叠「平台歌单」分组：网易云 / QQ 音乐 / 酷狗
private enum IPadSidebarItem: Hashable {
    case search
    case home
    case tuning
    case recentlyAdded
    case recentlyPlayed
    case favorites
    case platform(SyncPlatform)
}

/// 应用根视图：
/// - iPhone 紧凑宽：底部原生悬浮液态玻璃 TabView（主页 / 调参 / 资料库 / 搜索）+ 底部迷你播控条
/// - iPad 宽屏：原生可折叠侧边栏（搜索 / 主页 / 调参 + 可折叠「资料库」与「平台歌单」分区）+ 底部居中悬浮液态玻璃迷你播控栏
struct RootTabView: View {
    @Environment(PlayerStore.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var selectedTab: AppTab = .home
    @State private var selectedSidebarItem: IPadSidebarItem = .home
    @State private var hasRunStartupBootstrap: Bool = false
    @State private var zoomPresenter = ZoomPlayerPresenter()
    @State private var showMiniQueueSheet: Bool = false

    private var isRegularWidth: Bool {
        horizontalSizeClass == .regular && verticalSizeClass == .regular
    }

    private var miniSnapshotPrewarmToken: String {
        let track = player.currentTrack
        let id = track?.id ?? ""
        let hasArt = player.currentArtworkImage != nil
        return "\(id)|\(hasArt)|\(player.isPlaying)|\(player.isShuffled)|\(player.repeatMode.rawValue)|\(colorScheme == .dark)|\(isRegularWidth)"
    }

    var body: some View {
        Group {
            if isRegularWidth {
                iPadSidebarTabView
            } else {
                compactPhoneTabView
            }
        }
        .overlay(alignment: .top) {
            if !player.isPlayerExpanded, let notice = player.statusBanner {
                Text(notice)
                    .font(.callout)
                    .padding(12)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.horizontal)
                    .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $showMiniQueueSheet) {
            QueueSheetView()
                .preferredColorScheme(.dark)
        }
        .onChange(of: player.pendingRouteTarget) { _, target in
            guard target != nil else { return }
            if isRegularWidth {
                if selectedSidebarItem == .tuning {
                    selectedSidebarItem = .home
                }
            } else if selectedTab == .tuning {
                selectedTab = .home
            }
        }
        .onChange(of: selectedTab) { _, _ in
            HapticsManager.shared.tabChanged()
        }
        .onChange(of: selectedSidebarItem) { _, _ in
            HapticsManager.shared.tabChanged()
        }
        .onChange(of: player.isPlayerExpanded) { _, expanded in
            zoomPresenter.syncPresentation(
                isExpanded: expanded,
                player: player,
                library: library
            )
            // 展开与收起后都在空闲窗口预热同尺寸迷你条快照，保证下拉松手帧 0ms 内存命中不触发同步 ImageRenderer
            zoomPresenter.scheduleMiniSnapshotPrewarm(
                player: player,
                isDarkMode: colorScheme == .dark,
                delayMs: expanded ? 480 : 180
            )
        }
        .onChange(of: miniSnapshotPrewarmToken) { _, _ in
            zoomPresenter.scheduleMiniSnapshotPrewarm(
                player: player,
                isDarkMode: colorScheme == .dark,
                delayMs: 180
            )
        }
        .task {
            guard !hasRunStartupBootstrap else { return }
            hasRunStartupBootstrap = true
            player.stage.prewarmIfNeeded()
            #if DEBUG
            applyDebugLaunchArgumentsIfNeeded()
            #endif
            await player.bootstrap()
            if player.isPlayerExpanded {
                zoomPresenter.syncPresentation(
                    isExpanded: true,
                    player: player,
                    library: library
                )
            } else {
                zoomPresenter.scheduleMiniSnapshotPrewarm(
                    player: player,
                    isDarkMode: colorScheme == .dark
                )
            }
        }
        .onChange(of: scenePhase) { oldPhase, phase in
            if phase == .active {
                let returnedFromBackground = (oldPhase == .background)
                player.setAppForeground(true)
                player.sendClockSnapshotToStage(discontinuity: returnedFromBackground)
                player.setStageVisualVisible(player.shouldStageVisualBeActive)
                player.refreshAppleMusicLibraryAuthState(triggerRefresh: returnedFromBackground)
            } else if phase == .background {
                player.setAppForeground(false)
                player.setStageVisualVisible(false)
            }
        }
    }

    // MARK: - iPhone 紧凑底栏

    private var compactPhoneTabView: some View {
        TabView(selection: $selectedTab) {
            Tab(AppTab.home.title, systemImage: AppTab.home.systemImage, value: AppTab.home) {
                HomeView(isSelectedTab: selectedTab == .home)
            }

            Tab(AppTab.tuning.title, systemImage: AppTab.tuning.systemImage, value: AppTab.tuning) {
                TuningView()
            }

            Tab(AppTab.library.title, systemImage: AppTab.library.systemImage, value: AppTab.library) {
                LibraryView(selectedTab: $selectedTab, isSelectedTab: selectedTab == .library)
            }

            Tab(AppTab.search.title, systemImage: AppTab.search.systemImage, value: AppTab.search, role: .search) {
                SearchView(isSelectedTab: selectedTab == .search)
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .tabBarMinimizeBehavior(.onScrollDown)
        .modifier(CompactBottomAccessoryModifier(
            isEnabled: true,
            isDarkMode: colorScheme == .dark,
            presenter: zoomPresenter
        ))
    }

    // MARK: - iPad 原生可折叠侧边栏（搜索 / 主页 / 调参 + 可折叠资料库 + 可折叠平台歌单）

    private var iPadSidebarTabView: some View {
        TabView(selection: $selectedSidebarItem) {
            Tab("搜索", systemImage: "magnifyingglass", value: IPadSidebarItem.search) {
                SearchView(isSelectedTab: selectedSidebarItem == .search)
                    .modifier(iPadFloatingMiniPlayerModifier(
                        isEnabled: selectedSidebarItem == .search,
                        isDarkMode: colorScheme == .dark,
                        presenter: zoomPresenter,
                        onOpenQueue: { showMiniQueueSheet = true }
                    ))
            }

            Tab("主页", systemImage: "house", value: IPadSidebarItem.home) {
                HomeView(isSelectedTab: selectedSidebarItem == .home)
                    .modifier(iPadFloatingMiniPlayerModifier(
                        isEnabled: selectedSidebarItem == .home,
                        isDarkMode: colorScheme == .dark,
                        presenter: zoomPresenter,
                        onOpenQueue: { showMiniQueueSheet = true }
                    ))
            }

            Tab("调参", systemImage: "slider.horizontal.3", value: IPadSidebarItem.tuning) {
                TuningView()
                    .modifier(iPadFloatingMiniPlayerModifier(
                        isEnabled: selectedSidebarItem == .tuning,
                        isDarkMode: colorScheme == .dark,
                        presenter: zoomPresenter,
                        onOpenQueue: { showMiniQueueSheet = true }
                    ))
            }

            TabSection("资料库") {
                Tab("最近添加", systemImage: "clock", value: IPadSidebarItem.recentlyAdded) {
                    IPadRecentlyAddedView(
                        isSelectedTab: selectedSidebarItem == .recentlyAdded,
                        onOpenSearch: { selectedSidebarItem = .search }
                    )
                    .modifier(iPadFloatingMiniPlayerModifier(
                        isEnabled: selectedSidebarItem == .recentlyAdded,
                        isDarkMode: colorScheme == .dark,
                        presenter: zoomPresenter,
                        onOpenQueue: { showMiniQueueSheet = true }
                    ))
                }

                Tab("最近播放", systemImage: "clock.arrow.circlepath", value: IPadSidebarItem.recentlyPlayed) {
                    IPadLibraryTrackListRootView(
                        title: "最近播放",
                        showsRecent: true,
                        emptyText: "播放过的歌曲会记录在这里。",
                        isSelectedTab: selectedSidebarItem == .recentlyPlayed
                    )
                    .modifier(iPadFloatingMiniPlayerModifier(
                        isEnabled: selectedSidebarItem == .recentlyPlayed,
                        isDarkMode: colorScheme == .dark,
                        presenter: zoomPresenter,
                        onOpenQueue: { showMiniQueueSheet = true }
                    ))
                }

                Tab("本地收藏", systemImage: "rectangle.stack.fill", value: IPadSidebarItem.favorites) {
                    IPadLibraryTrackListRootView(
                        title: "本地收藏",
                        showsRecent: false,
                        emptyText: "点＋或在歌曲菜单中选择「添加到资料库」。",
                        isSelectedTab: selectedSidebarItem == .favorites
                    )
                    .modifier(iPadFloatingMiniPlayerModifier(
                        isEnabled: selectedSidebarItem == .favorites,
                        isDarkMode: colorScheme == .dark,
                        presenter: zoomPresenter,
                        onOpenQueue: { showMiniQueueSheet = true }
                    ))
                }
            }

            TabSection("平台歌单") {
                Tab("Apple Music", systemImage: SyncPlatform.appleMusic.systemIcon, value: IPadSidebarItem.platform(.appleMusic)) {
                    IPadPlatformPlaylistHubView(
                        platform: .appleMusic,
                        isSelectedTab: selectedSidebarItem == .platform(.appleMusic)
                    )
                    .modifier(iPadFloatingMiniPlayerModifier(
                        isEnabled: selectedSidebarItem == .platform(.appleMusic),
                        isDarkMode: colorScheme == .dark,
                        presenter: zoomPresenter,
                        onOpenQueue: { showMiniQueueSheet = true }
                    ))
                }

                Tab("网易云", systemImage: SyncPlatform.netease.systemIcon, value: IPadSidebarItem.platform(.netease)) {
                    IPadPlatformPlaylistHubView(
                        platform: .netease,
                        isSelectedTab: selectedSidebarItem == .platform(.netease)
                    )
                    .modifier(iPadFloatingMiniPlayerModifier(
                        isEnabled: selectedSidebarItem == .platform(.netease),
                        isDarkMode: colorScheme == .dark,
                        presenter: zoomPresenter,
                        onOpenQueue: { showMiniQueueSheet = true }
                    ))
                }

                Tab("QQ 音乐", systemImage: SyncPlatform.qq.systemIcon, value: IPadSidebarItem.platform(.qq)) {
                    IPadPlatformPlaylistHubView(
                        platform: .qq,
                        isSelectedTab: selectedSidebarItem == .platform(.qq)
                    )
                    .modifier(iPadFloatingMiniPlayerModifier(
                        isEnabled: selectedSidebarItem == .platform(.qq),
                        isDarkMode: colorScheme == .dark,
                        presenter: zoomPresenter,
                        onOpenQueue: { showMiniQueueSheet = true }
                    ))
                }

                Tab("酷狗", systemImage: SyncPlatform.kugou.systemIcon, value: IPadSidebarItem.platform(.kugou)) {
                    IPadPlatformPlaylistHubView(
                        platform: .kugou,
                        isSelectedTab: selectedSidebarItem == .platform(.kugou)
                    )
                    .modifier(iPadFloatingMiniPlayerModifier(
                        isEnabled: selectedSidebarItem == .platform(.kugou),
                        isDarkMode: colorScheme == .dark,
                        presenter: zoomPresenter,
                        onOpenQueue: { showMiniQueueSheet = true }
                    ))
                }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
    }

    #if DEBUG
    private func applyDebugLaunchArgumentsIfNeeded() {
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "--demo-tab"), idx + 1 < args.count {
            if let tab = AppTab(rawValue: args[idx + 1]) {
                selectedTab = tab
                switch tab {
                case .home: selectedSidebarItem = .home
                case .tuning: selectedSidebarItem = .tuning
                case .library: selectedSidebarItem = .recentlyAdded
                case .search: selectedSidebarItem = .search
                }
            }
        }
        if args.contains("--demo-manual-drag") {
            if let first = BuiltInDemoTracks.all.first {
                player.playTrack(first, inQueue: BuiltInDemoTracks.all, openFullPlayer: false)
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(1200))
                    player.showLyrics = true
                    player.isPlayerExpanded = true
                    try? await Task.sleep(for: .milliseconds(1000))
                    await zoomPresenter.runDebugSimulatedManualDrag(targetY: 360, durationMs: 650, releaseVelocityY: 520)
                }
            }
        } else if args.contains("--demo-transition-cycle") {
            if let first = BuiltInDemoTracks.all.first {
                player.playTrack(first, inQueue: BuiltInDemoTracks.all, openFullPlayer: false)
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(1300))
                    player.showLyrics = true
                    player.isPlayerExpanded = true
                    try? await Task.sleep(for: .milliseconds(1000))
                    player.isPlayerExpanded = false
                    try? await Task.sleep(for: .milliseconds(1000))
                    player.showLyrics = false
                    player.isPlayerExpanded = true
                    try? await Task.sleep(for: .milliseconds(1000))
                    player.isPlayerExpanded = false
                }
            }
        } else if args.contains("--demo-open-cover") {
            player.showLyrics = false
            player.isPlayerExpanded = true
        } else if args.contains("--demo-open-lyrics") {
            player.showLyrics = true
            player.isPlayerExpanded = true
            if let first = BuiltInDemoTracks.all.first {
                player.playTrack(first, inQueue: BuiltInDemoTracks.all, openFullPlayer: true)
            }
        }
    }
    #endif
}

/// 仅在紧凑宽度（iPhone / 分屏窄窗）启用原生 `.tabViewBottomAccessory`，兼容 iOS 26.0 与 iOS 26.1+
private struct CompactBottomAccessoryModifier: ViewModifier {
    let isEnabled: Bool
    let isDarkMode: Bool
    let presenter: ZoomPlayerPresenter

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: isEnabled) {
                MiniPlayerBarView(
                    isSystemDarkMode: isDarkMode,
                    onArtworkAnchorChange: { [weak presenter] view, corner in
                        presenter?.updateMiniArtworkAnchor(view: view, cornerRadius: corner)
                    }
                )
                .background(MiniPlayerSourceViewProbe(presenter: presenter))
            }
        } else if isEnabled {
            content.tabViewBottomAccessory {
                MiniPlayerBarView(
                    isSystemDarkMode: isDarkMode,
                    onArtworkAnchorChange: { [weak presenter] view, corner in
                        presenter?.updateMiniArtworkAnchor(view: view, cornerRadius: corner)
                    }
                )
                .background(MiniPlayerSourceViewProbe(presenter: presenter))
            }
        } else {
            content
        }
    }
}

/// iPad 宽屏专属：在内容区底部居中悬浮 64pt × 696pt 液态玻璃播控胶囊（侧边栏展开/收起时自动居中于内容区，比例对齐原版）
private struct iPadFloatingMiniPlayerModifier: ViewModifier {
    let isEnabled: Bool
    let isDarkMode: Bool
    let presenter: ZoomPlayerPresenter
    let onOpenQueue: () -> Void

    @State private var barWidth: CGFloat = 0

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if isEnabled {
                MiniPlayerBarView(
                    isSystemDarkMode: isDarkMode,
                    isRegularWide: barWidth >= PlayerLayout.wideBarMinimum,
                    onArtworkAnchorChange: { [weak presenter] view, corner in
                        presenter?.updateMiniArtworkAnchor(view: view, cornerRadius: corner)
                    },
                    onOpenQueue: onOpenQueue
                )
                .frame(height: 64)
                .frame(maxWidth: 696)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { barWidth = $0 }
                .glassEffect(.regular.interactive(), in: .capsule)
                .background(MiniPlayerSourceViewProbe(presenter: presenter))
                .padding(.horizontal, 24)
                .padding(.bottom, 10)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }
}

/// 零布局干扰的透明 UIView 探针：仅向 `ZoomPlayerPresenter` 暴露原生 `.tabViewBottomAccessory` 容器视图，
/// 不包裹子 `UIHostingController`、不覆写 `safeAreaInsets`，确保 iOS 26 液态玻璃底栏与搜索条形变 100% 由系统原生驱动。
private struct MiniPlayerSourceViewProbe: UIViewRepresentable {
    let presenter: ZoomPlayerPresenter

    func makeUIView(context: Context) -> MiniPlayerProbeView {
        let view = MiniPlayerProbeView()
        view.onAttach = { [weak presenter] host in
            presenter?.sourceView = host
        }
        return view
    }

    func updateUIView(_ uiView: MiniPlayerProbeView, context: Context) {
        uiView.onAttach = { [weak presenter] host in
            presenter?.sourceView = host
        }
        uiView.reportHostIfReady()
    }
}

private final class MiniPlayerProbeView: UIView {
    var onAttach: ((UIView) -> Void)?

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
        reportHostIfReady()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        reportHostIfReady()
    }

    func reportHostIfReady() {
        guard window != nil, bounds.width > 40, bounds.height > 20 else { return }
        if let parent = superview,
           parent.bounds.width <= bounds.width + 48,
           parent.bounds.height <= bounds.height + 36,
           !(parent is UIWindow) {
            onAttach?(parent)
        } else {
            onAttach?(self)
        }
    }
}

#if DEBUG
@MainActor
private protocol DebugManualDragRunnable: AnyObject {
    func runSimulatedManualDrag(targetY: CGFloat, durationMs: Int, releaseVelocityY: CGFloat) async
}
#endif

/// 承载全屏播放页的 UIHostingController：
/// - 1:1 复刻原生 Apple Music iOS 26 二段式手动下拉收起：
///   1) 拖动期：整张全宽实心卡片 1:1 跟手垂直下滑并呈现顶部圆角，透出背后实时底层页面与轻柔暗幕，绝不提前缩窄变玻璃；
///   2) 松手期：未达阈值或回甩时按原生弹簧无缝回弹（支持中途截断再拖）；达到阈值或轻甩时从当前拖动坐标直接无缝接力液态玻璃融汇 + 封面飞行动画。
private final class NowPlayingHostingController<Content: View>: UIHostingController<Content>, UIGestureRecognizerDelegate {
    private let onDidDismiss: () -> Void
    private weak var player: PlayerStore?
    private weak var transitionCoordinatorDelegate: NowPlayingSheetTransitionDelegate?
    private var dismissPanGesture: UIPanGestureRecognizer?

    private var isInteractivelyDragging: Bool = false
    private var dragStartOffsetY: CGFloat = 0
    private var currentDragOffsetY: CGFloat = 0
    private var cachedFullScreenCornerRadius: CGFloat = 53
    private var cachedMaxFreeDragY: CGFloat = 680
    private var usesDarkStatusBarDuringDrag: Bool = false
    private weak var dragScrimView: UIView?
    private weak var hiddenDragPillHostView: UIView?
    private var cachedDragPillGeometry: (pillFrame: CGRect, contentInsetRect: CGRect, hostView: UIView?)?
    private var snapBackAnimator: UIViewPropertyAnimator?

    init(
        rootView: Content,
        player: PlayerStore,
        transitionDelegate: NowPlayingSheetTransitionDelegate,
        onDidDismiss: @escaping () -> Void
    ) {
        self.player = player
        self.transitionCoordinatorDelegate = transitionDelegate
        self.onDidDismiss = onDidDismiss
        super.init(rootView: rootView)
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        usesDarkStatusBarDuringDrag ? .default : .lightContent
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleInteractiveDismissPan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = true
        pan.delaysTouchesBegan = false
        pan.delegate = self
        view.addGestureRecognizer(pan)
        dismissPanGesture = pan
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        refreshLockedSafeAreaFromWindow()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        if !isInteractivelyDragging && snapBackAnimator == nil && !isBeingDismissed && !isBeingPresented {
            refreshLockedSafeAreaFromWindow()
        }
    }

    private func refreshLockedSafeAreaFromWindow() {
        guard let insets = view.window?.safeAreaInsets else { return }
        transitionCoordinatorDelegate?.artworkBridge.lockedSafeAreaInsets = insets
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil {
            cleanupResidualDragState(restorePillHost: true)
            onDidDismiss()
        }
    }

    private func cleanupResidualDragState(restorePillHost: Bool) {
        snapBackAnimator?.stopAnimation(true)
        snapBackAnimator = nil
        dragScrimView?.removeFromSuperview()
        dragScrimView = nil
        if restorePillHost {
            hiddenDragPillHostView?.alpha = 1.0
        }
        hiddenDragPillHostView = nil
        isInteractivelyDragging = false
        currentDragOffsetY = 0
        cachedDragPillGeometry = nil
        player?.stage.setTransitionFrozen(false)
        transitionCoordinatorDelegate?.isInteractivelyDraggingSheet = false
        transitionCoordinatorDelegate?.artworkBridge.unlockSafeArea()
        if usesDarkStatusBarDuringDrag {
            usesDarkStatusBarDuringDrag = false
            setNeedsStatusBarAppearanceUpdate()
        }
    }

    private func resolveHardwareCornerRadius(in container: UIView) -> CGFloat {
        let probe = UIView(frame: container.bounds)
        probe.isHidden = true
        probe.cornerConfiguration = .uniformCorners(radius: .containerConcentric())
        container.addSubview(probe)
        probe.layoutIfNeeded()
        let detected = probe.effectiveRadius(corner: .topLeft)
        probe.removeFromSuperview()
        if detected > 0.5 {
            return detected
        }
        if container.safeAreaInsets.bottom > 0 {
            return UIDevice.current.userInterfaceIdiom == .pad ? 18.0 : 53.0
        }
        return 0.0
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === dismissPanGesture,
              let pan = gestureRecognizer as? UIPanGestureRecognizer,
              let player,
              !player.isUserScrubbing,
              !isBeingDismissed else {
            return false
        }
        let velocity = pan.velocity(in: view)
        // 若正在回弹过程中被手指再次接住，允许任意向下拖动无缝接管；静止态严禁左右滑与上滑误触发
        if snapBackAnimator != nil {
            return velocity.y > -20 && abs(velocity.y) >= abs(velocity.x)
        }
        guard velocity.y > 10, velocity.y > abs(velocity.x) * 1.15 else {
            return false
        }
        let location = pan.location(in: view)
        let lyricStart = PlayerLayout.lyricStart(view.bounds.size)
        if lyricStart > 0 {
            // iPad 横屏分栏：左侧封面/播控栏与顶部抓手区允许下拉收起；右侧歌词栏完全让给 1:1 自由上下翻词
            if player.showLyrics && location.x >= lyricStart && location.y >= max(36, view.safeAreaInsets.top + 22) {
                return false
            }
        } else {
            // iPhone / 竖屏：歌词模式下仅顶部 168pt 抬头区允许下拉收起；下方歌词区完全让给 1:1 自由上下翻词
            if player.showLyrics && location.y >= 168 {
                return false
            }
        }
        return true
    }

    private func applyDraggedSheetGeometry(offsetY: CGFloat, container: UIView) {
        currentDragOffsetY = offsetY
        // 使用纯 GPU 平移 transform（严禁改 frame.origin.y）：
        // 1) 避免触发 UIKit 重算 safeAreaInsets 导致顶部抓手与封面在离开灵动岛时突然上跳 59pt；
        // 2) 全程零 SwiftUI 重排版，120Hz 绝对跟手。
        view.transform = CGAffineTransform(translationX: 0, y: offsetY)

        // 原版实心卡片下滑圆角：从屏幕硬件圆角柔和过渡到 38pt（iPad 20pt）并保持整卡实心全宽
        let targetDragCorner: CGFloat = UIDevice.current.userInterfaceIdiom == .pad ? 20.0 : 38.0
        let cornerProgress = min(1.0, max(0.0, offsetY / 28.0))
        let cornerRadius = cachedFullScreenCornerRadius + (targetDragCorner - cachedFullScreenCornerRadius) * cornerProgress
        view.layer.cornerRadius = cornerRadius

        // 背后轻柔暗幕随下拉自然消散，透出明亮干净的底层 Tab 页面
        let scrimAlpha = 0.20 * max(0.0, 1.0 - offsetY / 320.0)
        dragScrimView?.alpha = scrimAlpha

        // 卡片顶边刚开始下拉离开顶部即切换状态栏前景色，避免白色时间文字在浅色底层页上隐身
        let shouldUseDarkStatusBar = offsetY > 8.0
        if shouldUseDarkStatusBar != usesDarkStatusBarDuringDrag {
            usesDarkStatusBarDuringDrag = shouldUseDarkStatusBar
            setNeedsStatusBarAppearanceUpdate()
        }
    }

    @objc private func handleInteractiveDismissPan(_ pan: UIPanGestureRecognizer) {
        guard let delegate = transitionCoordinatorDelegate,
              let container = view.superview else { return }
        // 必须在静止的 container / window 坐标系读取位移与速度，彻底杜绝坐标系反馈振荡
        let coordSpace: UIView = view.window ?? container
        let translationY = pan.translation(in: coordSpace).y
        let velocityY = pan.velocity(in: coordSpace).y

        switch pan.state {
        case .began:
            guard !isBeingDismissed else { return }
            if let runningSnapBack = snapBackAnimator {
                // 必须在 stopAnimation(true) 清除展示层之前先采样当前位置、圆角与暗幕透明度，
                // 随后立刻写回模型层，杜绝回弹中途重新接手时瞬间跳回顶部 y = 0
                let sampledY = max(0, view.layer.presentation()?.affineTransform().ty ?? view.transform.ty)
                let sampledCorner = view.layer.presentation()?.cornerRadius ?? view.layer.cornerRadius
                let sampledScrimOpacity = dragScrimView?.layer.presentation()?.opacity ?? Float(dragScrimView?.alpha ?? 0)
                runningSnapBack.stopAnimation(true)
                snapBackAnimator = nil
                dragStartOffsetY = sampledY
                currentDragOffsetY = sampledY
                view.transform = CGAffineTransform(translationX: 0, y: sampledY)
                view.layer.cornerRadius = sampledCorner
                dragScrimView?.alpha = CGFloat(sampledScrimOpacity)
            } else {
                dragStartOffsetY = 0
                let stableInsets = view.window?.safeAreaInsets ?? container.safeAreaInsets
                delegate.artworkBridge.lockSafeArea(using: stableInsets)
                // 手指刚落下开始下拉时立即冻结 Metal 后台重绘（保留最后一帧清晰画面），让出全部 GPU 给 120Hz 跟手拖拽与底层液态玻璃合成
                player?.stage.setTransitionFrozen(true)
                cachedFullScreenCornerRadius = delegate.resolveFullScreenCornerRadius(in: container, frame: container.bounds)
                let pillGeom = delegate.resolvePillGeometry(in: container)
                cachedDragPillGeometry = pillGeom
                cachedMaxFreeDragY = max(240, pillGeom.pillFrame.minY - 24)
                hiddenDragPillHostView = pillGeom.hostView
                hiddenDragPillHostView?.alpha = 0.0

                let scrim = UIView(frame: container.bounds)
                scrim.backgroundColor = .black
                scrim.alpha = 0.20
                scrim.isUserInteractionEnabled = false
                container.insertSubview(scrim, belowSubview: view)
                dragScrimView = scrim
            }

            isInteractivelyDragging = true
            delegate.isInteractivelyDraggingSheet = true
            view.clipsToBounds = true
            view.layer.cornerCurve = .continuous
            if dragStartOffsetY == 0 {
                view.layer.cornerRadius = cachedFullScreenCornerRadius
            }

        case .changed:
            guard isInteractivelyDragging else { return }
            let rawY = dragStartOffsetY + translationY
            let dampedY: CGFloat
            if rawY <= 0 {
                dampedY = 0
            } else if rawY <= cachedMaxFreeDragY {
                dampedY = rawY
            } else {
                let excess = rawY - cachedMaxFreeDragY
                dampedY = cachedMaxFreeDragY + excess * 0.24
            }
            applyDraggedSheetGeometry(offsetY: dampedY, container: container)

        case .ended, .cancelled, .failed:
            guard isInteractivelyDragging else { return }
            let offsetY = currentDragOffsetY
            let isCancelledGesture = (pan.state == .cancelled || pan.state == .failed)
            let isFlickingBackUp = velocityY < -180
            let shouldDismiss = !isCancelledGesture
                && !isFlickingBackUp
                && (offsetY > 115 || (velocityY > 420 && offsetY > 18))

            if shouldDismiss {
                isInteractivelyDragging = false
                delegate.isInteractivelyDraggingSheet = false
                // 把当前拖拽位置、圆角、暗幕视图、已缓存迷你条几何与手指松手速度无缝移交给二段式液态玻璃融汇转场
                delegate.pendingDragDismissOffsetY = offsetY
                delegate.pendingDragDismissCornerRadius = view.layer.cornerRadius
                delegate.pendingDragDismissVelocityY = max(0, velocityY)
                delegate.pendingDragScrimView = dragScrimView
                delegate.pendingDragPillGeometry = cachedDragPillGeometry
                dragScrimView = nil
                cachedDragPillGeometry = nil
                // pillHostView 由转场 Animator 接管，落地后再恢复显示
                hiddenDragPillHostView = nil
                dismiss(animated: true)
            } else {
                isInteractivelyDragging = false
                let remainingUp = max(80, offsetY)
                let upVelocity = min(3.0, max(0.0, (-velocityY) / remainingUp))
                let timing = NowPlayingSheetAnimator.makeAppleSheetSpring(
                    highSpeed: false,
                    initialVelocityY: upVelocity
                )
                let animator = UIViewPropertyAnimator(duration: 0.42, timingParameters: timing)
                animator.addAnimations { [weak self] in
                    guard let self else { return }
                    self.view.transform = .identity
                    self.view.layer.cornerRadius = self.cachedFullScreenCornerRadius
                    self.dragScrimView?.alpha = 0.20
                }
                animator.addCompletion { [weak self] position in
                    guard let self, position == .end else { return }
                    self.snapBackAnimator = nil
                    self.dragScrimView?.removeFromSuperview()
                    self.dragScrimView = nil
                    self.hiddenDragPillHostView?.alpha = 1.0
                    self.hiddenDragPillHostView = nil
                    self.cachedDragPillGeometry = nil
                    self.currentDragOffsetY = 0
                    self.view.transform = .identity
                    self.view.layer.cornerRadius = 0
                    self.view.clipsToBounds = false
                    self.transitionCoordinatorDelegate?.isInteractivelyDraggingSheet = false
                    self.transitionCoordinatorDelegate?.artworkBridge.unlockSafeArea()
                    // 取消下拉回弹归位后立即恢复 Metal 渲染与权威歌词时钟锁相
                    self.player?.stage.setTransitionFrozen(false)
                    self.player?.sendClockSnapshotToStage(discontinuity: true)
                    if self.usesDarkStatusBarDuringDrag {
                        self.usesDarkStatusBarDuringDrag = false
                        self.setNeedsStatusBarAppearanceUpdate()
                    }
                }
                snapBackAnimator = animator
                animator.startAnimation()
            }

        default:
            break
        }
    }

    #if DEBUG
    func runSimulatedManualDrag(targetY: CGFloat, durationMs: Int, releaseVelocityY: CGFloat) async {
        guard let delegate = transitionCoordinatorDelegate,
              let container = view.superview,
              !isBeingDismissed else { return }
        dragStartOffsetY = 0
        let stableInsets = view.window?.safeAreaInsets ?? container.safeAreaInsets
        delegate.artworkBridge.lockSafeArea(using: stableInsets)
        cachedFullScreenCornerRadius = resolveHardwareCornerRadius(in: container)
        let pillGeom = delegate.resolvePillGeometry(in: container)
        cachedMaxFreeDragY = max(240, pillGeom.pillFrame.minY - 24)
        hiddenDragPillHostView = pillGeom.hostView
        hiddenDragPillHostView?.alpha = 0.0

        let scrim = UIView(frame: container.bounds)
        scrim.backgroundColor = .black
        scrim.alpha = 0.20
        scrim.isUserInteractionEnabled = false
        container.insertSubview(scrim, belowSubview: view)
        dragScrimView = scrim

        isInteractivelyDragging = true
        delegate.isInteractivelyDraggingSheet = true
        view.clipsToBounds = true
        view.layer.cornerCurve = .continuous
        view.layer.cornerRadius = cachedFullScreenCornerRadius

        let steps = max(12, durationMs / 16)
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            applyDraggedSheetGeometry(offsetY: targetY * t, container: container)
            try? await Task.sleep(for: .milliseconds(16))
        }

        isInteractivelyDragging = false
        delegate.isInteractivelyDraggingSheet = false
        delegate.pendingDragDismissOffsetY = currentDragOffsetY
        delegate.pendingDragDismissCornerRadius = view.layer.cornerRadius
        delegate.pendingDragDismissVelocityY = releaseVelocityY
        delegate.pendingDragScrimView = dragScrimView
        dragScrimView = nil
        hiddenDragPillHostView = nil
        dismiss(animated: true)
    }
    #endif
}

#if DEBUG
extension NowPlayingHostingController: DebugManualDragRunnable {}
#endif

/// 保持底层 Tab 页面常驻可见的自定义全屏 PresentationController：
/// - `shouldRemovePresentersView = false` 让手动下拉卡片的第 1 像素就自然透出背后真实的资料库/主页，零黑底闪跳；
/// - 拖拽期跳过自动重置 `presentedView.frame`，避免布局刷新打断 1:1 跟手位移。
private final class NowPlayingPresentationController: UIPresentationController {
    weak var transitionCoordinatorDelegate: NowPlayingSheetTransitionDelegate?

    override var shouldRemovePresentersView: Bool {
        false
    }

    override var shouldPresentInFullscreen: Bool {
        true
    }

    override var frameOfPresentedViewInContainerView: CGRect {
        containerView?.bounds ?? .zero
    }

    override func containerViewWillLayoutSubviews() {
        super.containerViewWillLayoutSubviews()
        guard let presentedView,
              let containerView,
              transitionCoordinatorDelegate?.isInteractivelyDraggingSheet != true,
              !presentedViewController.isBeingDismissed,
              !presentedViewController.isBeingPresented else {
            return
        }
        presentedView.frame = containerView.bounds
    }
}

/// 全屏播放页统一 120Hz 液态玻璃小横条形变转场协调器：
/// - 展开：精准读取底部液态玻璃迷你条与封面缩略图的实时矩形，真 `UIGlassEffect` 胶囊弹升铺满全屏，同时借调专辑封面平滑飞升归位；
/// - 手动下拉收起与点击顶部横条自动收回：共用同一套 Apple 原生弹簧物理与前半段液态玻璃交叉淡化，封面无重影飞回底部迷你条槽位。
@MainActor
private final class ZoomPlayerPresenter {
    weak var sourceView: UIView? {
        didSet {
            transitionDelegate.sourceView = sourceView
        }
    }
    private weak var presentedVC: UIViewController?
    private let artworkBridge = NowPlayingArtworkBridge()
    private let transitionDelegate: NowPlayingSheetTransitionDelegate

    init() {
        transitionDelegate = NowPlayingSheetTransitionDelegate(artworkBridge: artworkBridge)
    }

    func updateMiniArtworkAnchor(view: UIView?, cornerRadius: CGFloat) {
        transitionDelegate.miniArtworkView = view
        transitionDelegate.miniArtworkCornerRadius = cornerRadius
    }

    func syncPresentation(
        isExpanded: Bool,
        player: PlayerStore,
        library: LibraryStore
    ) {
        if isExpanded {
            if let existing = presentedVC, !existing.isBeingDismissed {
                return
            }
            guard let hostVC = findRootPresentingController() else {
                player.isPlayerExpanded = false
                return
            }
            if hostVC.presentedViewController != nil {
                player.isPlayerExpanded = false
                return
            }

            transitionDelegate.sourceView = sourceView
            transitionDelegate.player = player

            let rootView = NowPlayingSheetView(
                onDismiss: { [weak self] in
                    self?.dismissPresentedPlayer()
                },
                artworkBridge: artworkBridge
            )
            .environment(player)
            .environment(library)

            let vc = NowPlayingHostingController(
                rootView: rootView,
                player: player,
                transitionDelegate: transitionDelegate
            ) { [weak self, weak player] in
                self?.presentedVC = nil
                self?.artworkBridge.setSheetArtworkDonated(false)
                if player?.isPlayerExpanded == true {
                    player?.isPlayerExpanded = false
                }
                player?.flushDeferredRouteAfterDismiss()
            }
            vc.modalPresentationStyle = .custom
            vc.modalPresentationCapturesStatusBarAppearance = true
            vc.transitioningDelegate = transitionDelegate
            vc.overrideUserInterfaceStyle = .dark
            vc.view.backgroundColor = UIColor(red: 0.08, green: 0.09, blue: 0.12, alpha: 1.0)

            presentedVC = vc
            hostVC.present(vc, animated: true)
        } else {
            dismissPresentedPlayer(player: player)
        }
    }

    func scheduleMiniSnapshotPrewarm(player: PlayerStore, isDarkMode: Bool, delayMs: Int = 180) {
        transitionDelegate.player = player
        transitionDelegate.sourceView = sourceView
        transitionDelegate.scheduleMiniSnapshotPrewarm(isDarkMode: isDarkMode, delayMs: delayMs)
    }

    func dismissPresentedPlayer(player: PlayerStore? = nil) {
        guard let vc = presentedVC else {
            player?.flushDeferredRouteAfterDismiss()
            return
        }
        if !vc.isBeingDismissed {
            transitionDelegate.clearPendingDragHandoff(removeScrim: true)
            vc.dismiss(animated: true) { [weak self, weak player] in
                if self?.presentedVC === vc {
                    self?.presentedVC = nil
                }
                self?.artworkBridge.setSheetArtworkDonated(false)
                (player ?? self?.transitionDelegate.player)?.flushDeferredRouteAfterDismiss()
            }
        }
    }

    #if DEBUG
    func runDebugSimulatedManualDrag(targetY: CGFloat, durationMs: Int, releaseVelocityY: CGFloat) async {
        if let runnable = presentedVC as? any DebugManualDragRunnable {
            await runnable.runSimulatedManualDrag(targetY: targetY, durationMs: durationMs, releaseVelocityY: releaseVelocityY)
        }
    }
    #endif

    private func findRootPresentingController() -> UIViewController? {
        if let root = sourceView?.window?.rootViewController {
            return root
        }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes where scene.activationState == .foregroundActive {
            if let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController {
                return root
            }
        }
        return scenes.first?.windows.first?.rootViewController
    }
}

/// 统一的播放页展开 / 收回液态玻璃胶囊转场代理（交互下拉与点击顶部横条复用同一个 Animator）
@MainActor
private final class NowPlayingSheetTransitionDelegate: NSObject, UIViewControllerTransitioningDelegate {
    let artworkBridge: NowPlayingArtworkBridge
    weak var sourceView: UIView?
    weak var miniArtworkView: UIView?
    var miniArtworkCornerRadius: CGFloat = 7
    weak var player: PlayerStore?
    var lastKnownPillFrame: CGRect = .zero
    var lastKnownContentInsetRect: CGRect = .zero
    var lastKnownMiniArtworkRelativeRect: CGRect = .zero
    var lastKnownMiniArtworkCornerRadius: CGFloat = 7
    var cachedMiniSnapshotImage: UIImage?
    var cachedMiniSnapshotKey: String = ""
    weak var cachedMiniSnapshotArtwork: UIImage?
    private var miniSnapshotPrewarmTask: Task<Void, Never>?
    private var miniSnapshotPrewarmGeneration: UInt64 = 0
    private var cachedFullScreenCornerKey: String = ""
    private var cachedFullScreenCornerRadius: CGFloat = 53

    /// 二段式手动下拉收起状态交接（Stage 1 拖动态 → Stage 2 松手液态玻璃融汇态）
    var isInteractivelyDraggingSheet: Bool = false
    var pendingDragDismissOffsetY: CGFloat = 0
    var pendingDragDismissCornerRadius: CGFloat? = nil
    var pendingDragDismissVelocityY: CGFloat = 0
    var pendingDragScrimView: UIView? = nil
    var pendingDragPillGeometry: (pillFrame: CGRect, contentInsetRect: CGRect, hostView: UIView?)? = nil

    func clearPendingDragHandoff(removeScrim: Bool) {
        pendingDragDismissOffsetY = 0
        pendingDragDismissCornerRadius = nil
        pendingDragDismissVelocityY = 0
        pendingDragPillGeometry = nil
        if removeScrim {
            pendingDragScrimView?.removeFromSuperview()
        }
        pendingDragScrimView = nil
    }

    /// 按窗口尺寸与安全区缓存硬件屏幕圆角，避免每次展开/收起都临时挂卸探针视图
    func resolveFullScreenCornerRadius(in container: UIView, frame: CGRect) -> CGFloat {
        let key = "\(Int(frame.width.rounded()))x\(Int(frame.height.rounded()))|\(Int(container.safeAreaInsets.top.rounded()))|\(Int(container.safeAreaInsets.bottom.rounded()))"
        if key == cachedFullScreenCornerKey {
            return cachedFullScreenCornerRadius
        }
        let probe = UIView(frame: frame)
        probe.isHidden = true
        probe.cornerConfiguration = .uniformCorners(radius: .containerConcentric())
        container.addSubview(probe)
        probe.layoutIfNeeded()
        let detected = probe.effectiveRadius(corner: .topLeft)
        probe.removeFromSuperview()
        let resolved: CGFloat
        if detected > 0.5 {
            resolved = detected
        } else if container.safeAreaInsets.bottom > 0 {
            resolved = UIDevice.current.userInterfaceIdiom == .pad ? 18.0 : 53.0
        } else {
            resolved = 0.0
        }
        cachedFullScreenCornerKey = key
        cachedFullScreenCornerRadius = resolved
        return resolved
    }

    /// 在迷你条状态稳定后，再延后至主 RunLoop 处于 `.default` 空闲模式（避开列表滑动/手势跟踪 `.tracking` 窗口）才执行离屏快照预热；
    /// 展开播放页期间同步追踪播放/暂停、切歌与浅深色变化，确保下拉收起松手帧 0ms 命中缓存而不在主线程同步执行 ImageRenderer。
    func scheduleMiniSnapshotPrewarm(isDarkMode: Bool, delayMs: Int = 180) {
        miniSnapshotPrewarmTask?.cancel()
        miniSnapshotPrewarmGeneration &+= 1
        let gen = miniSnapshotPrewarmGeneration
        let waitMs = max(60, delayMs)
        miniSnapshotPrewarmTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(waitMs))
            guard let self,
                  !Task.isCancelled,
                  self.miniSnapshotPrewarmGeneration == gen else { return }
            RunLoop.main.perform(inModes: [.default]) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.miniSnapshotPrewarmGeneration == gen,
                          !self.isInteractivelyDraggingSheet,
                          let player = self.player,
                          !player.isUserScrubbing else { return }
                    let targetSize: CGSize = {
                        if let source = self.sourceView,
                           source.window != nil,
                           source.bounds.width > 40,
                           source.bounds.height > 20 {
                            return source.bounds.size
                        }
                        if self.lastKnownContentInsetRect.width > 40,
                           self.lastKnownContentInsetRect.height > 20 {
                            return self.lastKnownContentInsetRect.size
                        }
                        return .zero
                    }()
                    guard targetSize.width > 40, targetSize.height > 20 else { return }
                    _ = self.captureOrReuseMiniBarImage(
                        targetSize: targetSize,
                        isDarkMode: isDarkMode,
                        hideArtworkSlot: player.currentTrack != nil
                    )
                }
            }
        }
    }

    init(artworkBridge: NowPlayingArtworkBridge) {
        self.artworkBridge = artworkBridge
        super.init()
    }

    private func currentMiniSnapshotKey(
        size: CGSize,
        isDarkMode: Bool,
        isInlineCompact: Bool,
        isRegularWide: Bool,
        hideArtworkSlot: Bool
    ) -> String {
        guard let player else { return "" }
        let track = player.currentTrack
        let trackId = track?.id ?? ""
        let title = track.map { player.displayTitle(for: $0) } ?? ""
        let artist = track.map { player.displayArtist(for: $0) } ?? ""
        let hasArt = player.currentArtworkImage != nil
        let w = Int(size.width.rounded())
        let h = Int(size.height.rounded())
        return "\(trackId)|\(title)|\(artist)|\(hasArt)|\(player.isPlaying)|\(player.isShuffled)|\(player.repeatMode.rawValue)|\(isDarkMode)|\(isInlineCompact)|\(isRegularWide)|\(hideArtworkSlot)|\(w)x\(h)"
    }

    /// 使用 SwiftUI 原生 ImageRenderer 零卡顿离屏渲染当前迷你条前景（透明底，直接呈现最新歌名/播控状态）；
    /// 当封面由借调飞行视图承载时开启 `hideArtworkSlot` 精准留空封面槽位，确保飞行落位零重影。
    func captureOrReuseMiniBarImage(
        targetSize: CGSize,
        isDarkMode: Bool,
        hideArtworkSlot: Bool
    ) -> UIImage? {
        guard let player, targetSize.width > 40, targetSize.height > 20 else {
            return cachedMiniSnapshotImage
        }
        let isRegularWide = targetSize.width >= PlayerLayout.wideBarMinimum && targetSize.height >= 63
        let isInlineCompact = !isRegularWide && targetSize.width < 290
        let key = currentMiniSnapshotKey(
            size: targetSize,
            isDarkMode: isDarkMode,
            isInlineCompact: isInlineCompact,
            isRegularWide: isRegularWide,
            hideArtworkSlot: hideArtworkSlot
        )
        if let cached = cachedMiniSnapshotImage,
           !key.isEmpty,
           key == cachedMiniSnapshotKey,
           cachedMiniSnapshotArtwork === player.currentArtworkImage {
            return cached
        }
        let content = MiniPlayerBarView(
            isSystemDarkMode: isDarkMode,
            isInlineCompactOverride: isInlineCompact,
            isRegularWide: isRegularWide,
            isSnapshotRender: true,
            hideArtworkSlot: hideArtworkSlot
        )
        .environment(player)
        .frame(width: targetSize.width, height: targetSize.height)

        let renderer = ImageRenderer(content: content)
        renderer.scale = sourceView?.window?.screen.scale ?? 3.0
        renderer.isOpaque = false
        guard let image = renderer.uiImage else {
            return cachedMiniSnapshotImage
        }
        cachedMiniSnapshotImage = image
        cachedMiniSnapshotKey = key
        cachedMiniSnapshotArtwork = player.currentArtworkImage
        return image
    }

    /// 向上查找 `.tabViewBottomAccessory` 的真实液态玻璃外框容器（严格限定在迷你条尺寸容差内，绝不误伤 TabBar 或整页）
    func resolveAccessoryPillHost(from source: UIView) -> UIView {
        let baseSize = source.bounds.size
        guard baseSize.width > 40, baseSize.height > 20 else { return source }
        var best: UIView = source
        var cursor: UIView? = source.superview
        var depth = 0
        while let view = cursor, depth < 6 {
            let s = view.bounds.size
            if s.width > baseSize.width + 48 || s.height > baseSize.height + 36 || view is UIWindow {
                break
            }
            if s.width >= baseSize.width - 1 && s.height >= baseSize.height - 1 {
                best = view
            }
            cursor = view.superview
            depth += 1
        }
        return best
    }

    func resolvePillGeometry(in container: UIView) -> (pillFrame: CGRect, contentInsetRect: CGRect, hostView: UIView?) {
        if let source = sourceView, source.window != nil, source.bounds.width > 40, source.bounds.height > 20 {
            let host = resolveAccessoryPillHost(from: source)
            let converted = host.convert(host.bounds, to: container)
            if converted.width > 40, converted.height > 20, converted.minY > container.bounds.height * 0.4 {
                let insetRect = source.convert(source.bounds, to: host)
                lastKnownPillFrame = converted
                lastKnownContentInsetRect = insetRect
                return (converted, insetRect, host)
            }
        }
        if lastKnownPillFrame.width > 40, lastKnownPillFrame.height > 20 {
            let inset = lastKnownContentInsetRect.width > 20
                ? lastKnownContentInsetRect
                : CGRect(origin: .zero, size: lastKnownPillFrame.size)
            return (lastKnownPillFrame, inset, nil)
        }
        let safeBottom = container.safeAreaInsets.bottom
        let pillH: CGFloat = 56
        let pillW = max(200, container.bounds.width - 40)
        let fallback = CGRect(
            x: (container.bounds.width - pillW) * 0.5,
            y: container.bounds.height - safeBottom - 62 - pillH,
            width: pillW,
            height: pillH
        )
        return (fallback, CGRect(origin: .zero, size: fallback.size), nil)
    }

    /// 精确读取底部迷你条封面的实时屏幕矩形与圆角（兼容 iPhone 标准/滚动内联胶囊与 iPad 居中宽胶囊）
    func resolveMiniArtworkGeometry(
        in container: UIView,
        pillFrame: CGRect,
        contentInsetRect: CGRect
    ) -> (frame: CGRect, cornerRadius: CGFloat) {
        if let artView = miniArtworkView,
           artView.window != nil,
           artView.bounds.width > 16,
           artView.bounds.height > 16 {
            let converted = artView.convert(artView.bounds, to: container)
            if converted.width > 16,
               converted.height > 16,
               converted.intersects(pillFrame.insetBy(dx: -8, dy: -8)) {
                let relative = CGRect(
                    x: converted.minX - pillFrame.minX,
                    y: converted.minY - pillFrame.minY,
                    width: converted.width,
                    height: converted.height
                )
                lastKnownMiniArtworkRelativeRect = relative
                lastKnownMiniArtworkCornerRadius = miniArtworkCornerRadius
                return (converted, miniArtworkCornerRadius)
            }
        }
        if lastKnownMiniArtworkRelativeRect.width > 16, lastKnownMiniArtworkRelativeRect.height > 16 {
            let restored = CGRect(
                x: pillFrame.minX + lastKnownMiniArtworkRelativeRect.minX,
                y: pillFrame.minY + lastKnownMiniArtworkRelativeRect.minY,
                width: lastKnownMiniArtworkRelativeRect.width,
                height: lastKnownMiniArtworkRelativeRect.height
            )
            if restored.intersects(pillFrame.insetBy(dx: -8, dy: -8)) {
                return (restored, lastKnownMiniArtworkCornerRadius)
            }
        }
        let isInlineCompact = contentInsetRect.width < 290
        let side: CGFloat = isInlineCompact ? 28 : 32
        let leadingPad: CGFloat = isInlineCompact ? 10 : 12
        let corner: CGFloat = isInlineCompact ? 6 : 7
        let frame = CGRect(
            x: pillFrame.minX + contentInsetRect.minX + leadingPad,
            y: pillFrame.minY + contentInsetRect.minY + (contentInsetRect.height - side) * 0.5,
            width: side,
            height: side
        )
        return (frame, corner)
    }

    /// 读取播放页真实专辑封面坐标；若展开首帧 SwiftUI 尚未完成首次提交，按与 `NowPlayingSheetView` 100% 一致的公式确定性计算。
    func resolveSheetArtworkGeometry(
        in referenceView: UIView,
        finalFrame: CGRect,
        safeInsets: UIEdgeInsets
    ) -> (frame: CGRect, style: ArtworkVisualStyle)? {
        guard let player, player.currentTrack != nil else { return nil }

        if let artView = artworkBridge.sheetArtworkView,
           artView.window != nil,
           artView.bounds.width > 20,
           artView.bounds.height > 20 {
            let converted = artView.convert(artView.bounds, to: referenceView)
            if converted.width > 24,
               converted.height > 24,
               converted.width <= finalFrame.width + 8,
               converted.height <= finalFrame.height + 8 {
                let containerFrame = converted.offsetBy(dx: finalFrame.minX, dy: finalFrame.minY)
                return (containerFrame, artworkBridge.sheetVisualStyle)
            }
        }

        let size = finalFrame.size
        guard size.width > 120, size.height > 200 else { return nil }
        let safeTop = safeInsets.top > 0 ? safeInsets.top : (size.width >= 620 ? 24 : 59)
        let safeBottom = safeInsets.bottom
        let showLyrics = player.showLyrics
        let isPlaying = player.isPlaying

        if PlayerLayout.shortLandscape(size) {
            guard !showLyrics else { return nil }
            let start = PlayerLayout.lyricStart(size)
            let pad = min(62, size.width * 0.07)
            let art = max(1, min(size.height - 74, size.width - start - pad))
            let scale: CGFloat = isPlaying ? 1.0 : 0.73
            let side = art * scale
            let cx = (start + size.width - pad) * 0.5
            let cy = size.height * 0.5
            let rect = CGRect(x: finalFrame.minX + cx - side * 0.5, y: finalFrame.minY + cy - side * 0.5, width: side, height: side)
            return (
                rect,
                ArtworkVisualStyle(
                    cornerRadius: 10 * scale,
                    shadowOpacity: isPlaying ? 0.45 : 0.15,
                    shadowRadius: isPlaying ? 24 : 6,
                    shadowOffsetY: isPlaying ? 10 : 1
                )
            )
        }

        if PlayerLayout.tabletSplit(size) {
            let leftMargin = min(68.0, max(36.0, size.width * 0.052))
            let colW = min(430.0, max(330.0, size.width * 0.365))
            let coverOnlyColW = min(460.0, max(360.0, size.width * 0.40))
            let activeColW = showLyrics ? colW : coverOnlyColW
            let verticalBudget = size.height - safeTop - safeBottom - 54.0
            let artSide = min(activeColW, max(1.0, verticalBudget - 300.0))
            let scale: CGFloat = isPlaying ? 1.0 : 0.73
            let side = artSide * scale
            let leftColCenterX = showLyrics ? (leftMargin + colW * 0.5) : (size.width * 0.5)
            let colCenterY = safeTop + 26.0 + (size.height - safeTop - safeBottom - 36.0) * 0.5
            let approxControlsBelowArt: CGFloat = 290.0
            let artCenterY = colCenterY - approxControlsBelowArt * 0.5
            let rect = CGRect(
                x: finalFrame.minX + leftColCenterX - side * 0.5,
                y: finalFrame.minY + artCenterY - side * 0.5,
                width: side,
                height: side
            )
            return (
                rect,
                ArtworkVisualStyle(
                    cornerRadius: 12 * scale,
                    shadowOpacity: isPlaying ? 0.45 : 0.15,
                    shadowRadius: isPlaying ? 24 : 6,
                    shadowOffsetY: isPlaying ? 10 : 1
                )
            )
        }

        let regularPortrait = size.width >= 620
        let portraitColW = regularPortrait ? min(560, size.width - 96) : max(120, size.width - 56)
        let portraitSidePad = regularPortrait ? max(28, (size.width - portraitColW) * 0.5) : 28.0

        if showLyrics {
            let compactSide: CGFloat = 76
            let compactLeft: CGFloat = regularPortrait ? portraitSidePad : 26
            let compactY = safeTop + 21
            let rect = CGRect(
                x: finalFrame.minX + compactLeft,
                y: finalFrame.minY + compactY,
                width: compactSide,
                height: compactSide
            )
            return (
                rect,
                ArtworkVisualStyle(cornerRadius: 8, shadowOpacity: 0.30, shadowRadius: 8, shadowOffsetY: 2)
            )
        } else {
            let controlsBottomPad = max(12, safeBottom + 4)
            let controlsTopY = size.height - controlsBottomPad - 290
            let expandedMetaY = controlsTopY - 18 - 54
            let coverTopLimit = safeTop + 26
            let coverBottomLimit = expandedMetaY - 18
            let availableCoverH = max(180, coverBottomLimit - coverTopLimit)
            let maxCoverCap: CGFloat = regularPortrait ? 430 : 350
            let largeArtSide = min(portraitColW, min(maxCoverCap, availableCoverH - 12))
            let scale: CGFloat = isPlaying ? 1.0 : 0.73
            let side = largeArtSide * scale
            let cx = size.width * 0.5
            let cy = coverTopLimit + availableCoverH * 0.5
            let rect = CGRect(
                x: finalFrame.minX + cx - side * 0.5,
                y: finalFrame.minY + cy - side * 0.5,
                width: side,
                height: side
            )
            return (
                rect,
                ArtworkVisualStyle(
                    cornerRadius: (regularPortrait ? 12.0 : 10.0) * scale,
                    shadowOpacity: isPlaying ? 0.45 : 0.15,
                    shadowRadius: isPlaying ? 32 : 8,
                    shadowOffsetY: isPlaying ? 16 : 4
                )
            )
        }
    }

    func resolvedPillTopY(in view: UIView) -> CGFloat {
        resolvePillGeometry(in: view).pillFrame.minY
    }

    func presentationController(
        forPresented presented: UIViewController,
        presenting: UIViewController?,
        source: UIViewController
    ) -> UIPresentationController? {
        let pc = NowPlayingPresentationController(presentedViewController: presented, presenting: presenting)
        pc.transitionCoordinatorDelegate = self
        return pc
    }

    func animationController(
        forPresented presented: UIViewController,
        presenting: UIViewController,
        source: UIViewController
    ) -> (any UIViewControllerAnimatedTransitioning)? {
        NowPlayingSheetAnimator(isPresenting: true, delegate: self)
    }

    func animationController(forDismissed dismissed: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        NowPlayingSheetAnimator(isPresenting: false, delegate: self)
    }
}

/// 转场期间的借调飞行专辑封面（独立悬浮于液态玻璃壳上方，连续插值几何尺寸、持续圆角与显式 shadowPath 硬件投影，
/// 与 `DonatableArtworkUIView` 100% 样式对齐，彻底消除展开期间投影消失与落位瞬间突跳）
private final class DonatedFlyingArtworkView: UIView {
    private let shadowBackdrop = UIView()
    private let clipView = UIView()
    private let imageView = UIImageView()
    private let placeholderContainer = UIView()
    private let placeholderGradient = CAGradientLayer()
    private let placeholderIcon = UIImageView()

    init(frame: CGRect, image: UIImage?, initialStyle: ArtworkVisualStyle, displayScale: CGFloat) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = false
        isUserInteractionEnabled = false

        let safeCorner = max(0.5, initialStyle.cornerRadius)
        shadowBackdrop.frame = bounds
        shadowBackdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // 显式 shadowPath + 透明底：按 100% 真实 shadowOpacity 硬件直出投影（避免无 shadowPath 时叠加底色 alpha 导致阴影仅剩 ~5% 且逐帧离屏重算）
        shadowBackdrop.backgroundColor = .clear
        shadowBackdrop.layer.cornerCurve = .continuous
        shadowBackdrop.layer.cornerRadius = safeCorner
        shadowBackdrop.layer.shadowColor = UIColor.black.cgColor
        shadowBackdrop.layer.shadowOpacity = initialStyle.shadowOpacity
        shadowBackdrop.layer.shadowRadius = initialStyle.shadowRadius
        shadowBackdrop.layer.shadowOffset = CGSize(width: 0, height: initialStyle.shadowOffsetY)
        if bounds.width > 1, bounds.height > 1 {
            shadowBackdrop.layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: safeCorner).cgPath
        }
        addSubview(shadowBackdrop)

        clipView.frame = bounds
        clipView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        clipView.clipsToBounds = true
        clipView.layer.cornerCurve = .continuous
        clipView.layer.cornerRadius = safeCorner
        clipView.layer.borderColor = UIColor.white.withAlphaComponent(0.08).cgColor
        clipView.layer.borderWidth = 1.0 / max(1.0, displayScale)
        addSubview(clipView)

        placeholderContainer.frame = clipView.bounds
        placeholderContainer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        placeholderGradient.colors = [
            UIColor.white.withAlphaComponent(0.18).cgColor,
            UIColor.white.withAlphaComponent(0.08).cgColor,
        ]
        placeholderGradient.startPoint = CGPoint(x: 0, y: 0)
        placeholderGradient.endPoint = CGPoint(x: 1, y: 1)
        placeholderContainer.layer.addSublayer(placeholderGradient)

        let cfg = UIImage.SymbolConfiguration(pointSize: 20, weight: .medium)
        placeholderIcon.image = UIImage(systemName: "music.note", withConfiguration: cfg)
        placeholderIcon.tintColor = UIColor.white.withAlphaComponent(0.60)
        placeholderIcon.contentMode = .center
        placeholderIcon.frame = placeholderContainer.bounds
        placeholderIcon.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        placeholderContainer.addSubview(placeholderIcon)
        clipView.addSubview(placeholderContainer)

        imageView.contentMode = .scaleAspectFill
        imageView.frame = clipView.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        clipView.addSubview(imageView)

        if let image {
            imageView.image = image
            imageView.isHidden = false
            placeholderContainer.isHidden = true
        } else {
            imageView.isHidden = true
            placeholderContainer.isHidden = false
        }
    }

    func updateImage(_ image: UIImage) {
        guard imageView.image !== image else { return }
        imageView.image = image
        imageView.isHidden = false
        placeholderContainer.isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        placeholderGradient.frame = placeholderContainer.bounds
        CATransaction.commit()
    }

    /// 以与 `UIViewPropertyAnimator` 完全一致的弹簧物理同步过渡圆角、shadowPath 与三项阴影参数（零离屏 Alpha Mask、落地零阴影突跳）
    func animateStyleTransition(
        toSize targetSize: CGSize,
        targetStyle: ArtworkVisualStyle,
        stiffness: CGFloat,
        damping: CGFloat
    ) {
        let fromBounds = CGRect(origin: .zero, size: bounds.size)
        let toBounds = CGRect(origin: .zero, size: targetSize)
        let fromCorner = max(0.5, clipView.layer.presentation()?.cornerRadius ?? clipView.layer.cornerRadius)
        let toCorner = max(0.5, targetStyle.cornerRadius)
        let fromShadowOpacity = shadowBackdrop.layer.presentation()?.shadowOpacity ?? shadowBackdrop.layer.shadowOpacity
        let fromShadowRadius = shadowBackdrop.layer.presentation()?.shadowRadius ?? shadowBackdrop.layer.shadowRadius
        let fromShadowOffset = shadowBackdrop.layer.presentation()?.shadowOffset ?? shadowBackdrop.layer.shadowOffset
        let fromShadowPath = shadowBackdrop.layer.presentation()?.shadowPath
            ?? shadowBackdrop.layer.shadowPath
            ?? UIBezierPath(roundedRect: fromBounds, cornerRadius: fromCorner).cgPath
        let toShadowPath = UIBezierPath(roundedRect: toBounds, cornerRadius: toCorner).cgPath

        let spring = CASpringAnimation()
        spring.mass = 1.0
        spring.stiffness = stiffness
        spring.damping = damping
        spring.initialVelocity = 0.0
        spring.duration = spring.settlingDuration

        let addSpring: (CALayer, String, Any?, Any?) -> Void = { layer, keyPath, fromVal, toVal in
            guard let anim = spring.copy() as? CASpringAnimation else { return }
            anim.keyPath = keyPath
            anim.fromValue = fromVal
            anim.toValue = toVal
            layer.add(anim, forKey: keyPath)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clipView.layer.cornerRadius = toCorner
        shadowBackdrop.layer.cornerRadius = toCorner
        shadowBackdrop.layer.shadowOpacity = targetStyle.shadowOpacity
        shadowBackdrop.layer.shadowRadius = targetStyle.shadowRadius
        shadowBackdrop.layer.shadowOffset = CGSize(width: 0, height: targetStyle.shadowOffsetY)
        shadowBackdrop.layer.shadowPath = toShadowPath
        CATransaction.commit()

        addSpring(clipView.layer, "cornerRadius", fromCorner, toCorner)
        addSpring(shadowBackdrop.layer, "cornerRadius", fromCorner, toCorner)
        addSpring(shadowBackdrop.layer, "shadowOpacity", fromShadowOpacity, targetStyle.shadowOpacity)
        addSpring(shadowBackdrop.layer, "shadowRadius", fromShadowRadius, targetStyle.shadowRadius)
        addSpring(
            shadowBackdrop.layer,
            "shadowOffset",
            NSValue(cgSize: fromShadowOffset),
            NSValue(cgSize: CGSize(width: 0, height: targetStyle.shadowOffsetY))
        )
        addSpring(shadowBackdrop.layer, "shadowPath", fromShadowPath, toShadowPath)
    }
}

/// 120Hz 原生 iOS 26 `UIGlassEffect` 液态玻璃融汇 + 借调封面飞行转场（1:1 复刻原生 Apple Music iOS 26 收起/展开物理与视觉节奏）：
/// 1) 精确对齐 `UIKitCore` Sheet 弹簧参数（response = 0.344144s, dampingRatio = 1.0 / 高速轻甩 0.84）；
/// 2) 液态玻璃壳圆角在硬件屏幕圆角 ↔ 迷你条半高圆角之间连续平滑过渡（杜绝 55pt 阶跃折断）；
/// 3) 前半段（空间位移 10%~85%）主动将整页融透为实时折射底层页面的液态玻璃并提前浮现顶部迷你条前景；
/// 4) 专辑封面独立借调飞行（覆盖竖屏大封面、歌词左上小封面、iPad 分栏封面与横屏封面），与原位零重影、零 1 帧白闪无缝交接。
@MainActor
private final class NowPlayingSheetAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    /// 原生 iOS 26 Sheet 弹簧物理常量：
    /// - 点击展开 / 点击小横条收起：response = 0.344144s → stiffness ≈ 333.33, damping ≈ 36.51（临界阻尼）
    /// - 手动下拉松手融汇：response ≈ 0.40s → stiffness = 245.0, damping = 31.30（柔和顺滑减速，与原版录屏一致）
    private static let appleSheetStiffness: CGFloat = 333.33
    private static let appleSheetCriticalDamping: CGFloat = 36.51
    private static let appleSheetHighSpeedDamping: CGFloat = 30.67
    private static let manualReleaseStiffness: CGFloat = 245.0
    private static let manualReleaseDamping: CGFloat = 31.30

    static func makeAppleSheetSpring(highSpeed: Bool, initialVelocityY: CGFloat) -> UISpringTimingParameters {
        UISpringTimingParameters(
            mass: 1.0,
            stiffness: appleSheetStiffness,
            damping: highSpeed ? appleSheetHighSpeedDamping : appleSheetCriticalDamping,
            initialVelocity: CGVector(dx: 0, dy: initialVelocityY)
        )
    }

    static func makeManualReleaseSpring(initialVelocityY: CGFloat) -> UISpringTimingParameters {
        UISpringTimingParameters(
            mass: 1.0,
            stiffness: manualReleaseStiffness,
            damping: manualReleaseDamping,
            initialVelocity: CGVector(dx: 0, dy: initialVelocityY)
        )
    }

    private let isPresenting: Bool
    private weak var delegate: NowPlayingSheetTransitionDelegate?
    private var activeAnimator: UIViewPropertyAnimator?

    init(isPresenting: Bool, delegate: NowPlayingSheetTransitionDelegate) {
        self.isPresenting = isPresenting
        self.delegate = delegate
    }

    func transitionDuration(using transitionContext: (any UIViewControllerContextTransitioning)?) -> TimeInterval {
        0.46
    }

    func animateTransition(using transitionContext: any UIViewControllerContextTransitioning) {
        let animator = interruptibleAnimator(using: transitionContext)
        animator.startAnimation()
    }

    private func resolveFullScreenCornerRadius(in container: UIView, frame: CGRect) -> CGFloat {
        if let delegate {
            return delegate.resolveFullScreenCornerRadius(in: container, frame: frame)
        }
        if container.safeAreaInsets.bottom > 0 {
            return UIDevice.current.userInterfaceIdiom == .pad ? 18.0 : 53.0
        }
        return 0.0
    }

    private func makeLiquidGlassShell(
        frame: CGRect,
        cornerRadius: CGFloat,
        interfaceStyle: UIUserInterfaceStyle
    ) -> UIVisualEffectView {
        let glass = UIGlassEffect(style: .regular)
        let shell = UIVisualEffectView(effect: glass)
        shell.frame = frame
        shell.overrideUserInterfaceStyle = interfaceStyle
        let cornerConfig = UICornerConfiguration.uniformCorners(radius: .fixed(cornerRadius))
        shell.cornerConfiguration = cornerConfig
        shell.contentView.cornerConfiguration = cornerConfig
        shell.contentView.clipsToBounds = true
        return shell
    }

    private func makeMiniBarForegroundImageView(
        image: UIImage?,
        frame: CGRect
    ) -> UIImageView? {
        guard let image else { return nil }
        let iv = UIImageView(image: image)
        iv.frame = frame
        iv.contentMode = .scaleToFill
        // 严禁使用 .flexibleWidth，防止父容器宽度形变时拉伸迷你条文字与图标
        iv.autoresizingMask = []
        return iv
    }

    /// 计算迷你条前景在全屏宽度 `fullFrame` 内的顶部对齐矩形，保证与目标 `pillFrame` 在屏幕 X 轴 0.0pt 水平零漂移
    /// （兼容 iPhone 标准底栏、滚动内联胶囊与 iPad 侧边栏展开态偏心居中）。
    private func alignedMiniRectInFullFrame(
        fullFrame: CGRect,
        pillFrame: CGRect,
        miniPillInsetRect: CGRect
    ) -> CGRect {
        let rawX = pillFrame.minX + miniPillInsetRect.minX - fullFrame.minX
        let maxX = max(0, fullFrame.width - miniPillInsetRect.width)
        let clampedX = min(max(0, rawX), maxX)
        return CGRect(
            x: clampedX,
            y: miniPillInsetRect.minY,
            width: miniPillInsetRect.width,
            height: miniPillInsetRect.height
        )
    }

    func interruptibleAnimator(
        using transitionContext: any UIViewControllerContextTransitioning
    ) -> any UIViewImplicitlyAnimating {
        if let existing = activeAnimator {
            return existing
        }

        let container = transitionContext.containerView
        let bounds = container.bounds
        let duration = transitionDuration(using: transitionContext)
        let displayScale = container.window?.screen.scale ?? 3.0

        if isPresenting {
            guard let toVC = transitionContext.viewController(forKey: .to),
                  let toView = transitionContext.view(forKey: .to) else {
                let fallback = UIViewPropertyAnimator(duration: 0.01, curve: .linear)
                fallback.addCompletion { _ in transitionContext.completeTransition(false) }
                activeAnimator = fallback
                return fallback
            }

            let finalFrame = transitionContext.finalFrame(for: toVC)
            // 系统开启「减弱动态效果」时采用简洁短淡入替代大幅弹簧形变与封面飞行，兼顾可访问性与常规体验
            if UIAccessibility.isReduceMotionEnabled {
                toView.frame = finalFrame
                toView.alpha = 0.0
                toView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                container.addSubview(toView)
                let reduceAnimator = UIViewPropertyAnimator(duration: 0.22, curve: .easeInOut) {
                    toView.alpha = 1.0
                }
                reduceAnimator.addCompletion { [weak self] _ in
                    let completed = !transitionContext.transitionWasCancelled
                    if !completed {
                        toView.removeFromSuperview()
                    }
                    self?.activeAnimator = nil
                    transitionContext.completeTransition(completed)
                }
                activeAnimator = reduceAnimator
                return reduceAnimator
            }

            delegate?.player?.stage.setTransitionFrozen(false)
            let fromStyle = transitionContext.viewController(forKey: .from)?.traitCollection.userInterfaceStyle ?? .unspecified
            let geom = delegate?.resolvePillGeometry(in: container)
            let pillFrame = geom?.pillFrame ?? CGRect(x: 20, y: bounds.height - 150, width: bounds.width - 40, height: 56)
            let contentInsetRect = geom?.contentInsetRect ?? CGRect(origin: .zero, size: pillFrame.size)
            let pillHostView = geom?.hostView
            let contentScale = max(0.84, min(0.96, pillFrame.width / max(1, finalFrame.width)))
            let fullScreenRadius = resolveFullScreenCornerRadius(in: container, frame: finalFrame)
            let pillRadius = pillFrame.height * 0.5
            let stableWindowInsets = container.window?.safeAreaInsets ?? container.safeAreaInsets
            delegate?.artworkBridge.lockSafeArea(using: stableWindowInsets)

            // 先静默预排版 toView 以获取播放页目标封面坐标（首帧若尚未提交则自动回退到同源精确几何公式）
            toView.autoresizingMask = []
            toView.alpha = 0.0
            toView.frame = finalFrame
            container.addSubview(toView)
            toView.layoutIfNeeded()

            let miniArtGeom = delegate?.resolveMiniArtworkGeometry(
                in: container,
                pillFrame: pillFrame,
                contentInsetRect: contentInsetRect
            )
            let sheetArtGeom = delegate?.resolveSheetArtworkGeometry(
                in: toView,
                finalFrame: finalFrame,
                safeInsets: container.safeAreaInsets
            )
            let canDonateArtwork = (miniArtGeom != nil && sheetArtGeom != nil)

            let miniStartRect = contentInsetRect.width > 20 ? contentInsetRect : CGRect(origin: .zero, size: pillFrame.size)
            let miniImage = delegate?.captureOrReuseMiniBarImage(
                targetSize: miniStartRect.size,
                isDarkMode: fromStyle == .dark,
                hideArtworkSlot: canDonateArtwork
            )
            let miniEndRect = alignedMiniRectInFullFrame(
                fullFrame: finalFrame,
                pillFrame: pillFrame,
                miniPillInsetRect: miniStartRect
            )

            let dimmingView = UIView(frame: bounds)
            dimmingView.backgroundColor = UIColor.black.withAlphaComponent(0.28)
            dimmingView.alpha = 0.0
            container.addSubview(dimmingView)

            let glassShell = makeLiquidGlassShell(
                frame: pillFrame,
                cornerRadius: pillRadius,
                interfaceStyle: fromStyle
            )
            container.addSubview(glassShell)

            toView.bounds = CGRect(origin: .zero, size: finalFrame.size)
            toView.transform = CGAffineTransform(scaleX: contentScale, y: contentScale)
            toView.center = CGPoint(
                x: pillFrame.width * 0.5,
                y: (finalFrame.height * contentScale) * 0.5
            )
            toView.alpha = 0.0
            glassShell.contentView.addSubview(toView)

            let miniImageView = makeMiniBarForegroundImageView(image: miniImage, frame: miniStartRect)
            if let miniImageView {
                miniImageView.alpha = 1.0
                glassShell.contentView.addSubview(miniImageView)
            }

            let flyingArtwork: DonatedFlyingArtworkView?
            if canDonateArtwork, let miniArt = miniArtGeom {
                delegate?.artworkBridge.setSheetArtworkDonated(true)
                let activeTrack = delegate?.player?.currentTrack
                let syncArt = activeTrack.flatMap {
                    ArtworkCacheActor.shared.bestAvailableCachedImageSync(for: $0.artworkUrl)?.image
                }
                let bridgeArt: UIImage? = {
                    guard let bridge = delegate?.artworkBridge,
                          let activeId = activeTrack?.id,
                          bridge.sheetArtworkTrackId == activeId else { return nil }
                    return bridge.sheetArtworkImage
                }()
                let artImage = delegate?.player?.currentArtworkImage ?? syncArt ?? bridgeArt
                let miniStyle = ArtworkVisualStyle(
                    cornerRadius: miniArt.cornerRadius,
                    shadowOpacity: 0.16,
                    shadowRadius: 4,
                    shadowOffsetY: 2
                )
                let flying = DonatedFlyingArtworkView(
                    frame: miniArt.frame,
                    image: artImage,
                    initialStyle: miniStyle,
                    displayScale: displayScale
                )
                delegate?.artworkBridge.onFlyingArtworkImageUpdated = { [weak flying] img in
                    flying?.updateImage(img)
                }
                container.addSubview(flying)
                flyingArtwork = flying
            } else {
                flyingArtwork = nil
            }

            // 玻璃壳、迷你条前景与借调封面全部就位后再隐藏原位静态迷你条，零空帧闪动
            pillHostView?.alpha = 0.0

            let timing = Self.makeAppleSheetSpring(highSpeed: false, initialVelocityY: 0.22)
            let animator = UIViewPropertyAnimator(duration: duration, timingParameters: timing)
            animator.addAnimations {
                glassShell.frame = finalFrame
                let targetCorner = UICornerConfiguration.uniformCorners(radius: .fixed(fullScreenRadius))
                glassShell.cornerConfiguration = targetCorner
                glassShell.contentView.cornerConfiguration = targetCorner

                toView.transform = .identity
                toView.center = CGPoint(x: finalFrame.width * 0.5, y: finalFrame.height * 0.5)
                miniImageView?.frame = miniEndRect
                if let flyingArtwork, let sheetArt = sheetArtGeom {
                    flyingArtwork.animateStyleTransition(
                        toSize: sheetArt.frame.size,
                        targetStyle: sheetArt.style,
                        stiffness: Self.appleSheetStiffness,
                        damping: Self.appleSheetCriticalDamping
                    )
                    flyingArtwork.frame = sheetArt.frame
                }
                dimmingView.alpha = 1.0

                // 弹簧初段空间行进最快（settlingDuration ≈ 0.68s）：前 11% (~75ms) 迅速淡出迷你条前景，
                // 3%~25% (~20ms..170ms) 顺滑显现播放页内容，避免大封面展开初期与浅色迷你条文字重叠
                UIView.animateKeyframes(withDuration: 0, delay: 0, options: []) {
                    UIView.addKeyframe(withRelativeStartTime: 0.0, relativeDuration: 0.11) {
                        miniImageView?.alpha = 0.0
                    }
                    UIView.addKeyframe(withRelativeStartTime: 0.03, relativeDuration: 0.22) {
                        toView.alpha = 1.0
                    }
                }
            }
            animator.addCompletion { [weak self] _ in
                let completed = !transitionContext.transitionWasCancelled
                // 先在同一次渲染提交内同步恢复真实播放页封面，再移走飞行封面，彻底杜绝落地 1 帧白闪
                self?.delegate?.artworkBridge.onFlyingArtworkImageUpdated = nil
                self?.delegate?.artworkBridge.setSheetArtworkDonated(false)
                self?.delegate?.artworkBridge.unlockSafeArea()
                flyingArtwork?.removeFromSuperview()
                pillHostView?.alpha = 1.0
                dimmingView.removeFromSuperview()
                miniImageView?.removeFromSuperview()
                if completed {
                    toView.alpha = 1.0
                    toView.transform = .identity
                    toView.frame = finalFrame
                    toView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                    container.addSubview(toView)
                } else {
                    toView.removeFromSuperview()
                }
                glassShell.removeFromSuperview()
                self?.activeAnimator = nil
                transitionContext.completeTransition(completed)
            }
            activeAnimator = animator
            return animator
        } else {
            guard let fromView = transitionContext.view(forKey: .from) else {
                let fallback = UIViewPropertyAnimator(duration: 0.01, curve: .linear)
                fallback.addCompletion { _ in transitionContext.completeTransition(false) }
                activeAnimator = fallback
                return fallback
            }

            // 读取并消费手动下拉阶段交接的实时位移、圆角、暗幕、迷你条几何与松手速度（点击顶部横条时 dragOffsetY == 0）
            let dragOffsetY = max(0, delegate?.pendingDragDismissOffsetY ?? 0)
            let dragCornerRadius = delegate?.pendingDragDismissCornerRadius
            let releaseVelocityY = max(0, delegate?.pendingDragDismissVelocityY ?? 0)
            let inheritedScrim = delegate?.pendingDragScrimView
            let cachedDragGeom = delegate?.pendingDragPillGeometry
            delegate?.clearPendingDragHandoff(removeScrim: false)
            let isFromManualDrag = dragOffsetY > 0.5

            // 收起转场全程冻结 Metal 重绘（保留最后一帧清晰画面），消除与系统 iOS 26 实时 UIGlassEffect 折射的 GPU 竞争掉帧
            delegate?.player?.stage.setTransitionFrozen(true)

            // 系统开启「减弱动态效果」且非手动拖拽释放时采用轻量淡出收起
            if UIAccessibility.isReduceMotionEnabled && !isFromManualDrag {
                let geom = cachedDragGeom ?? delegate?.resolvePillGeometry(in: container)
                geom?.hostView?.alpha = 1.0
                let reduceAnimator = UIViewPropertyAnimator(duration: 0.20, curve: .easeInOut) {
                    fromView.alpha = 0.0
                    inheritedScrim?.alpha = 0.0
                }
                reduceAnimator.addCompletion { [weak self] position in
                    let completed = !transitionContext.transitionWasCancelled && position == .end
                    inheritedScrim?.removeFromSuperview()
                    self?.delegate?.artworkBridge.setSheetArtworkDonated(false)
                    self?.delegate?.artworkBridge.unlockSafeArea()
                    if completed {
                        self?.delegate?.player?.setStageVisualVisible(false)
                        self?.delegate?.player?.stage.setTransitionFrozen(false)
                        fromView.removeFromSuperview()
                    } else {
                        fromView.alpha = 1.0
                        self?.delegate?.player?.stage.setTransitionFrozen(false)
                        self?.delegate?.player?.sendClockSnapshotToStage(discontinuity: true)
                    }
                    self?.activeAnimator = nil
                    transitionContext.completeTransition(completed)
                }
                activeAnimator = reduceAnimator
                return reduceAnimator
            }

            let fullFrame = CGRect(origin: .zero, size: bounds.size)
            let toStyle = transitionContext.viewController(forKey: .to)?.traitCollection.userInterfaceStyle ?? .unspecified
            if let toVC = transitionContext.viewController(forKey: .to),
               let toView = transitionContext.view(forKey: .to) {
                let targetToFrame = transitionContext.finalFrame(for: toVC)
                // shouldRemovePresentersView == false 时底层 Tab 页常驻容器且已完成布局，避免在松手首帧触发整树 layoutIfNeeded 卡顿
                if toView.superview == nil {
                    toView.frame = targetToFrame
                    container.insertSubview(toView, belowSubview: fromView)
                    toView.layoutIfNeeded()
                } else if toView.frame != targetToFrame {
                    toView.frame = targetToFrame
                    toView.layoutIfNeeded()
                }
            }

            let geom = cachedDragGeom ?? delegate?.resolvePillGeometry(in: container)
            let pillFrame = geom?.pillFrame ?? CGRect(x: 20, y: bounds.height - 150, width: bounds.width - 40, height: 56)
            let contentInsetRect = geom?.contentInsetRect ?? CGRect(origin: .zero, size: pillFrame.size)
            let pillHostView = geom?.hostView
            let contentScale = max(0.84, min(0.96, pillFrame.width / max(1, fullFrame.width)))
            let fullScreenRadius = resolveFullScreenCornerRadius(in: container, frame: fullFrame)
            let pillRadius = pillFrame.height * 0.5
            let stableWindowInsets = container.window?.safeAreaInsets ?? container.safeAreaInsets
            delegate?.artworkBridge.lockSafeArea(using: stableWindowInsets)

            // 玻璃壳起跳框严格无缝承接用户手指松开瞬间卡片在屏幕上的可见矩形（0.0px 跳变）
            let startShellFrame: CGRect
            let startShellCornerRadius: CGFloat
            if isFromManualDrag {
                let visibleHeight = max(pillFrame.height, bounds.height - dragOffsetY)
                startShellFrame = CGRect(x: 0, y: dragOffsetY, width: bounds.width, height: visibleHeight)
                startShellCornerRadius = dragCornerRadius ?? (UIDevice.current.userInterfaceIdiom == .pad ? 20.0 : 38.0)
            } else {
                startShellFrame = fullFrame
                startShellCornerRadius = fullScreenRadius
            }

            // 在搬移 fromView 进玻璃壳前先采样当前实时视觉封面矩形（已自动包含 dragOffsetY、暂停 0.73× 与歌词 76pt 紧凑态）
            let sheetArtGeom = delegate?.resolveSheetArtworkGeometry(
                in: fromView,
                finalFrame: CGRect(x: 0, y: dragOffsetY, width: fullFrame.width, height: fullFrame.height),
                safeInsets: container.safeAreaInsets
            )
            let miniArtGeom = delegate?.resolveMiniArtworkGeometry(
                in: container,
                pillFrame: pillFrame,
                contentInsetRect: contentInsetRect
            )
            let canDonateArtwork = (sheetArtGeom != nil && miniArtGeom != nil)

            let miniEndRect = contentInsetRect.width > 20 ? contentInsetRect : CGRect(origin: .zero, size: pillFrame.size)
            let miniImage = delegate?.captureOrReuseMiniBarImage(
                targetSize: miniEndRect.size,
                isDarkMode: toStyle == .dark,
                hideArtworkSlot: canDonateArtwork
            )
            let miniStartRect = alignedMiniRectInFullFrame(
                fullFrame: startShellFrame,
                pillFrame: pillFrame,
                miniPillInsetRect: miniEndRect
            )

            pillHostView?.alpha = 0.0

            let dimmingView: UIView
            if let inheritedScrim {
                dimmingView = inheritedScrim
                if dimmingView.superview !== container {
                    dimmingView.frame = bounds
                    container.insertSubview(dimmingView, belowSubview: fromView)
                }
            } else {
                let created = UIView(frame: bounds)
                created.backgroundColor = UIColor.black.withAlphaComponent(0.26)
                created.alpha = 1.0
                container.insertSubview(created, belowSubview: fromView)
                dimmingView = created
            }

            let glassShell = makeLiquidGlassShell(
                frame: startShellFrame,
                cornerRadius: startShellCornerRadius,
                interfaceStyle: toStyle
            )
            container.addSubview(glassShell)

            fromView.layer.cornerRadius = 0
            fromView.clipsToBounds = false
            fromView.autoresizingMask = []
            fromView.bounds = CGRect(origin: .zero, size: fullFrame.size)
            fromView.transform = .identity
            fromView.center = CGPoint(x: fullFrame.width * 0.5, y: fullFrame.height * 0.5)
            fromView.alpha = 1.0
            glassShell.contentView.addSubview(fromView)

            let miniImageView = makeMiniBarForegroundImageView(image: miniImage, frame: miniStartRect)
            if let miniImageView {
                miniImageView.alpha = 0.0
                glassShell.contentView.addSubview(miniImageView)
            }

            let flyingArtwork: DonatedFlyingArtworkView?
            if canDonateArtwork, let sheetArt = sheetArtGeom {
                delegate?.artworkBridge.setSheetArtworkDonated(true)
                let activeTrack = delegate?.player?.currentTrack
                let syncArt = activeTrack.flatMap {
                    ArtworkCacheActor.shared.bestAvailableCachedImageSync(for: $0.artworkUrl)?.image
                }
                let artImage = delegate?.player?.currentArtworkImage ?? syncArt ?? delegate?.artworkBridge.sheetArtworkImage
                let flying = DonatedFlyingArtworkView(
                    frame: sheetArt.frame,
                    image: artImage,
                    initialStyle: sheetArt.style,
                    displayScale: displayScale
                )
                container.addSubview(flying)
                flyingArtwork = flying
            } else {
                flyingArtwork = nil
            }

            let timing: UISpringTimingParameters
            let dismissStiffness: CGFloat
            let dismissDamping: CGFloat
            if isFromManualDrag {
                // 柔和承接手指下滑惯性但严格限幅，复刻原版松手后约 420ms 的从容缓落质感，彻底告别生硬猛砸
                let remainingTravel = max(140.0, abs(pillFrame.minY - dragOffsetY))
                let smoothInitialVelocity = min(1.55, max(0.0, releaseVelocityY / max(420.0, remainingTravel * 1.55)))
                timing = Self.makeManualReleaseSpring(initialVelocityY: smoothInitialVelocity)
                dismissStiffness = Self.manualReleaseStiffness
                dismissDamping = Self.manualReleaseDamping
            } else {
                timing = Self.makeAppleSheetSpring(highSpeed: false, initialVelocityY: 0.14)
                dismissStiffness = Self.appleSheetStiffness
                dismissDamping = Self.appleSheetCriticalDamping
            }
            let animator = UIViewPropertyAnimator(duration: duration, timingParameters: timing)

            animator.addAnimations {
                glassShell.frame = pillFrame
                let targetCorner = UICornerConfiguration.uniformCorners(radius: .fixed(pillRadius))
                glassShell.cornerConfiguration = targetCorner
                glassShell.contentView.cornerConfiguration = targetCorner

                fromView.transform = CGAffineTransform(scaleX: contentScale, y: contentScale)
                fromView.center = CGPoint(
                    x: pillFrame.width * 0.5,
                    y: (fullFrame.height * contentScale) * 0.5
                )
                miniImageView?.frame = miniEndRect
                if let flyingArtwork, let miniArt = miniArtGeom {
                    let miniStyle = ArtworkVisualStyle(
                        cornerRadius: miniArt.cornerRadius,
                        shadowOpacity: 0.14,
                        shadowRadius: 4,
                        shadowOffsetY: 2
                    )
                    flyingArtwork.animateStyleTransition(
                        toSize: miniArt.frame.size,
                        targetStyle: miniStyle,
                        stiffness: dismissStiffness,
                        damping: dismissDamping
                    )
                    flyingArtwork.frame = miniArt.frame
                }
                dimmingView.alpha = 0.0

                // 对齐原版 Apple Music 松手融透节奏：
                // - 点击顶部横条收起（stiffness=333.33, settling ≈ 0.68s）：0%~20% 融透原页，5%~25% 浮现迷你条
                // - 手动下拉松手融汇（stiffness=245.0, settling ≈ 0.78s）：0%~17% (~0..135ms) 顺滑融透原页，3%~20% (~24..156ms) 浮现迷你条
                let fadeOutDuration: Double = isFromManualDrag ? 0.17 : 0.20
                let miniInStart: Double = isFromManualDrag ? 0.03 : 0.05
                let miniInDuration: Double = isFromManualDrag ? 0.17 : 0.20

                UIView.animateKeyframes(withDuration: 0, delay: 0, options: []) {
                    UIView.addKeyframe(withRelativeStartTime: 0.0, relativeDuration: fadeOutDuration) {
                        fromView.alpha = 0.0
                    }
                    UIView.addKeyframe(withRelativeStartTime: miniInStart, relativeDuration: miniInDuration) {
                        miniImageView?.alpha = 1.0
                    }
                }
            }

            animator.addCompletion { [weak self] position in
                let completed = !transitionContext.transitionWasCancelled && position == .end
                // 先恢复底部真实迷你条与播放页封面可见性，再移走玻璃壳与飞行封面，杜绝交接空帧
                pillHostView?.alpha = 1.0
                self?.delegate?.artworkBridge.setSheetArtworkDonated(false)
                self?.delegate?.artworkBridge.unlockSafeArea()
                flyingArtwork?.removeFromSuperview()
                dimmingView.removeFromSuperview()
                miniImageView?.removeFromSuperview()
                if completed {
                    // 先暂停视觉再解除转场冻结，避免收起瞬间 MTKView 闪醒 1 帧
                    self?.delegate?.player?.setStageVisualVisible(false)
                    self?.delegate?.player?.stage.setTransitionFrozen(false)
                    fromView.removeFromSuperview()
                } else {
                    fromView.alpha = 1.0
                    fromView.transform = .identity
                    fromView.frame = fullFrame
                    fromView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                    container.addSubview(fromView)
                    self?.delegate?.player?.stage.setTransitionFrozen(false)
                    self?.delegate?.player?.sendClockSnapshotToStage(discontinuity: true)
                }
                glassShell.removeFromSuperview()
                self?.activeAnimator = nil
                transitionContext.completeTransition(completed)
            }

            activeAnimator = animator
            return animator
        }
    }
}
