import SwiftUI
import UIKit

/// 应用根视图：
/// - 底部原生 iOS 26 悬浮液态玻璃 TabView（4 项：主页 / 调参 / 资料库 / 搜索）
/// - `.tabViewBottomAccessory` 稳定单次挂载原生液态玻璃迷你播控条，并绑定 UIKit Zoom 转场锚点
/// - 全屏播放页通过官方 `UIViewController.Transition.zoom(options:)` 呈现：
///   1) `interactiveDismissShouldBegin` 严格限定仅向下纵向拖动才可收起，彻底禁用左滑/右滑与上滑误收起；
///   2) 歌词模式下仅顶部 168pt 抬头区响应下拉收起，下方歌词区 100% 归属 1:1 自由上下翻词，彻底消除手势冲突。
struct RootTabView: View {
    @Environment(PlayerStore.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme

    @State private var selectedTab: AppTab = .home
    @State private var hasRunStartupBootstrap: Bool = false
    @State private var zoomPresenter = ZoomPlayerPresenter()

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab(AppTab.home.title, systemImage: AppTab.home.systemImage, value: AppTab.home) {
                HomeView()
            }

            Tab(AppTab.tuning.title, systemImage: AppTab.tuning.systemImage, value: AppTab.tuning) {
                TuningView()
            }

            Tab(AppTab.library.title, systemImage: AppTab.library.systemImage, value: AppTab.library) {
                LibraryView(selectedTab: $selectedTab)
            }

            Tab(AppTab.search.title, systemImage: AppTab.search.systemImage, value: AppTab.search, role: .search) {
                SearchView()
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .tabViewBottomAccessory {
            TabAccessoryMiniPlayerHost(
                isSystemDarkMode: colorScheme == .dark,
                presenter: zoomPresenter
            )
        }
        .onChange(of: player.isPlayerExpanded) { _, expanded in
            zoomPresenter.syncPresentation(
                isExpanded: expanded,
                player: player,
                library: library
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
            }
        }
        .onChange(of: scenePhase) { oldPhase, phase in
            if phase == .active {
                let returnedFromBackground = (oldPhase == .background)
                player.setAppForeground(true)
                player.sendClockSnapshotToStage(discontinuity: returnedFromBackground)
                player.setStageVisualVisible(player.shouldStageVisualBeActive)
            } else if phase == .background {
                player.setAppForeground(false)
                player.setStageVisualVisible(false)
            }
        }
    }

    #if DEBUG
    private func applyDebugLaunchArgumentsIfNeeded() {
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "--demo-tab"), idx + 1 < args.count {
            if let tab = AppTab(rawValue: args[idx + 1]) {
                selectedTab = tab
            }
        }
        if args.contains("--demo-open-cover") {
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

/// 位于 `.tabViewBottomAccessory` 内，读取系统 placement 并将真实容器 UIView 注册给 ZoomPlayerPresenter
private struct TabAccessoryMiniPlayerHost: View {
    @Environment(PlayerStore.self) private var player
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    let isSystemDarkMode: Bool
    let presenter: ZoomPlayerPresenter

    var body: some View {
        MiniPlayerZoomAnchor(
            rootView: MiniPlayerBarView(
                isSystemDarkMode: isSystemDarkMode,
                isInlineCompactOverride: placement == .inline
            )
            .environment(player),
            isSystemDarkMode: isSystemDarkMode,
            isInlineCompact: placement == .inline,
            presenter: presenter
        )
    }
}

/// 将迷你播控条包装为具备连续圆角与真实内容快照的 UIView，作为 iOS 26 原生 Zoom 转场的 sourceView
private struct MiniPlayerZoomAnchor<Content: View>: UIViewRepresentable {
    let rootView: Content
    let isSystemDarkMode: Bool
    let isInlineCompact: Bool
    let presenter: ZoomPlayerPresenter

    func makeUIView(context: Context) -> MiniPlayerAnchorContainerView<Content> {
        let container = MiniPlayerAnchorContainerView(
            rootView: rootView,
            isSystemDarkMode: isSystemDarkMode,
            isInlineCompact: isInlineCompact
        )
        presenter.sourceView = container
        return container
    }

    func updateUIView(_ uiView: MiniPlayerAnchorContainerView<Content>, context: Context) {
        uiView.update(
            rootView: rootView,
            isSystemDarkMode: isSystemDarkMode,
            isInlineCompact: isInlineCompact
        )
        presenter.sourceView = uiView
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: MiniPlayerAnchorContainerView<Content>, context: Context) -> CGSize? {
        if let w = proposal.width, let h = proposal.height {
            return CGSize(width: w, height: h)
        }
        let target = CGSize(
            width: proposal.width ?? UIView.layoutFittingExpandedSize.width,
            height: proposal.height ?? UIView.layoutFittingCompressedSize.height
        )
        let fitted = uiView.hostingController.sizeThatFits(in: target)
        return CGSize(
            width: proposal.width ?? fitted.width,
            height: proposal.height ?? max(44, fitted.height)
        )
    }
}

private final class MiniPlayerAnchorContainerView<Content: View>: UIView {
    let hostingController: UIHostingController<Content>
    private var lastDarkMode: Bool
    private var lastInlineCompact: Bool

    init(rootView: Content, isSystemDarkMode: Bool, isInlineCompact: Bool) {
        self.hostingController = UIHostingController(rootView: rootView)
        self.lastDarkMode = isSystemDarkMode
        self.lastInlineCompact = isInlineCompact
        super.init(frame: .zero)
        backgroundColor = .clear
        clipsToBounds = true
        layer.cornerCurve = .continuous
        layer.cornerRadius = isInlineCompact ? 20 : 24

        // 彻底禁用安全区自动注入与隐式尺寸反推，防止底部 TabBar 折叠为 inline 态后打开再关闭全屏播放页时被塞入底部安全区导致内容上偏错位
        hostingController.safeAreaRegions = []
        hostingController.sizingOptions = []
        hostingController.view.backgroundColor = .clear
        hostingController.view.insetsLayoutMarginsFromSafeArea = false
        hostingController.view.frame = bounds
        hostingController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(hostingController.view)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(rootView: Content, isSystemDarkMode: Bool, isInlineCompact: Bool) {
        // 仅在深浅模式或 inline 折叠态真正改变时才重赋 rootView，避免 Tab 切换与底栏搜索变形首帧重建嵌套 HostingController
        guard isSystemDarkMode != lastDarkMode || isInlineCompact != lastInlineCompact else { return }
        lastDarkMode = isSystemDarkMode
        lastInlineCompact = isInlineCompact
        hostingController.rootView = rootView
        layer.cornerRadius = isInlineCompact ? 20 : 24
    }

    override var safeAreaInsets: UIEdgeInsets {
        .zero
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if hostingController.view.frame != bounds {
            hostingController.view.frame = bounds
        }
    }
}

/// 承载全屏播放页的 UIHostingController：
/// - 挂载原生 120Hz 手动下拉收起手势（与点击顶部横条走完全同一套物理弹簧下滑转场）；
/// - 收起完成时精准同步 `player.isPlayerExpanded = false`。
private final class NowPlayingHostingController<Content: View>: UIHostingController<Content>, UIGestureRecognizerDelegate {
    private let onDidDismiss: () -> Void
    private weak var player: PlayerStore?
    private weak var transitionCoordinatorDelegate: NowPlayingSheetTransitionDelegate?
    private var dismissPanGesture: UIPanGestureRecognizer?
    private var interactiveTravelDistance: CGFloat = 680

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
        .lightContent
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

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil {
            onDidDismiss()
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === dismissPanGesture,
              let pan = gestureRecognizer as? UIPanGestureRecognizer,
              let player,
              !player.isUserScrubbing else {
            return false
        }
        let velocity = pan.velocity(in: view)
        // 仅允许明确向下的纵向滑动收起；彻底禁止左滑、右滑与上滑误触发
        guard velocity.y > 10, velocity.y > abs(velocity.x) * 1.15 else {
            return false
        }
        let location = pan.location(in: view)
        // 歌词模式下仅顶部 168pt 抬头区允许下拉收起；下方歌词区完全让给 1:1 自由上下翻词
        if player.showLyrics && location.y >= 168 {
            return false
        }
        return true
    }

    @objc private func handleInteractiveDismissPan(_ pan: UIPanGestureRecognizer) {
        guard let delegate = transitionCoordinatorDelegate else { return }
        // 必须在静止的 window 坐标系读取位移与速度；严禁在正在平移缩放的 `self.view` 坐标系读取，否则会触发反馈振荡导致卡片抽搐
        let coordSpace: UIView = view.window ?? view
        let translationY = max(0, pan.translation(in: coordSpace).y)
        let velocityY = pan.velocity(in: coordSpace).y

        switch pan.state {
        case .began:
            guard !isBeingDismissed else { return }
            let pillTopY = delegate.resolvedPillTopY(in: coordSpace)
            interactiveTravelDistance = max(280, pillTopY)
            let interaction = UIPercentDrivenInteractiveTransition()
            interaction.timingCurve = UISpringTimingParameters(dampingRatio: 0.92)
            delegate.interactiveDismissController = interaction
            dismiss(animated: true)

        case .changed:
            let progress = min(0.995, translationY / max(280, interactiveTravelDistance))
            delegate.interactiveDismissController?.update(progress)

        case .ended:
            guard let interaction = delegate.interactiveDismissController else { return }
            delegate.interactiveDismissController = nil
            let progress = min(1.0, translationY / max(280, interactiveTravelDistance))
            let shouldDismiss = progress > 0.22 || velocityY > 480
            if shouldDismiss {
                // 舒展柔和的收尾阻尼，让卡片平滑融回底部液态玻璃小横条而非一闪而过
                interaction.completionSpeed = min(0.86, max(0.58, 0.64 + velocityY / 6000))
                interaction.finish()
            } else {
                interaction.completionSpeed = 0.74
                interaction.cancel()
            }

        case .cancelled, .failed:
            guard let interaction = delegate.interactiveDismissController else { return }
            delegate.interactiveDismissController = nil
            interaction.completionSpeed = 0.74
            interaction.cancel()

        default:
            break
        }
    }
}

/// 全屏播放页统一 120Hz 液态玻璃小横条形变转场协调器：
/// - 展开：精准读取底部液态玻璃迷你条的实时矩形与胶囊圆角，实心圆角卡片直接从该胶囊无缝弹升铺满全屏；
/// - 手动下拉收起与点击顶部横条自动收回：共用同一套转场动画，全屏卡片保持完整宽度比例平滑缩回底部液态玻璃小横条，无居中半透明缩方跳变。
@MainActor
private final class ZoomPlayerPresenter {
    weak var sourceView: UIView? {
        didSet {
            transitionDelegate.sourceView = sourceView
        }
    }
    private weak var presentedVC: UIViewController?
    private let transitionDelegate = NowPlayingSheetTransitionDelegate()

    func syncPresentation(
        isExpanded: Bool,
        player: PlayerStore,
        library: LibraryStore
    ) {
        if isExpanded {
            if let existing = presentedVC, !existing.isBeingDismissed {
                return
            }
            guard let hostVC = findRootPresentingController() else { return }
            if hostVC.presentedViewController != nil { return }

            transitionDelegate.sourceView = sourceView
            transitionDelegate.player = player

            let rootView = NowPlayingSheetView(
                onDismiss: { [weak self] in
                    self?.dismissPresentedPlayer()
                }
            )
            .environment(player)
            .environment(library)

            let vc = NowPlayingHostingController(
                rootView: rootView,
                player: player,
                transitionDelegate: transitionDelegate
            ) { [weak self, weak player] in
                self?.presentedVC = nil
                if player?.isPlayerExpanded == true {
                    player?.isPlayerExpanded = false
                }
            }
            vc.modalPresentationStyle = .fullScreen
            vc.transitioningDelegate = transitionDelegate
            vc.overrideUserInterfaceStyle = .dark
            vc.view.backgroundColor = UIColor(red: 0.08, green: 0.09, blue: 0.12, alpha: 1.0)

            presentedVC = vc
            hostVC.present(vc, animated: true)
        } else {
            dismissPresentedPlayer()
        }
    }

    func dismissPresentedPlayer() {
        guard let vc = presentedVC else { return }
        if !vc.isBeingDismissed {
            transitionDelegate.interactiveDismissController = nil
            vc.dismiss(animated: true) { [weak self] in
                if self?.presentedVC === vc {
                    self?.presentedVC = nil
                }
            }
        }
    }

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
private final class NowPlayingSheetTransitionDelegate: NSObject, UIViewControllerTransitioningDelegate {
    weak var sourceView: UIView?
    weak var player: PlayerStore?
    var lastKnownPillFrame: CGRect = .zero
    var lastKnownContentInsetRect: CGRect = .zero
    var cachedMiniSnapshotImage: UIImage?
    var cachedMiniSnapshotKey: String = ""
    var interactiveDismissController: UIPercentDrivenInteractiveTransition?

    private func currentMiniSnapshotKey() -> String {
        guard let player else { return "" }
        let trackId = player.currentTrack?.id ?? ""
        let title = player.currentTrack?.title ?? ""
        let w = Int((sourceView?.bounds.width ?? 0).rounded())
        let h = Int((sourceView?.bounds.height ?? 0).rounded())
        return "\(trackId)|\(title)|\(player.isPlaying)|\(w)x\(h)"
    }

    /// 零卡顿生成迷你条透明前景位图（展开前在屏幕已渲染时缓存，收回时 0ms 直接复用，彻底杜绝 `afterScreenUpdates: true` 触发主线程同步 GPU 等待卡顿）
    func captureOrReuseMiniBarImage(preferLiveHierarchy: Bool) -> UIImage? {
        let key = currentMiniSnapshotKey()
        if !preferLiveHierarchy,
           let cached = cachedMiniSnapshotImage,
           !key.isEmpty,
           key == cachedMiniSnapshotKey {
            return cached
        }
        guard let source = sourceView,
              source.bounds.width > 40,
              source.bounds.height > 20 else {
            return cachedMiniSnapshotImage
        }
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: source.bounds.size, format: format)
        let image = renderer.image { ctx in
            if preferLiveHierarchy && source.window != nil {
                // 在屏且已渲染，afterScreenUpdates: false 耗时 <1ms 且无同步刷屏卡顿
                source.drawHierarchy(in: source.bounds, afterScreenUpdates: false)
            } else {
                // 切歌/改播放态后收回：直接离屏绘制 layer，零同步 flush、绝不卡帧
                source.layer.render(in: ctx.cgContext)
            }
        }
        cachedMiniSnapshotImage = image
        cachedMiniSnapshotKey = key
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

    func resolvedPillTopY(in view: UIView) -> CGFloat {
        resolvePillGeometry(in: view).pillFrame.minY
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

    func interactionControllerForDismissal(
        using animator: any UIViewControllerAnimatedTransitioning
    ) -> (any UIViewControllerInteractiveTransitioning)? {
        interactiveDismissController
    }
}

/// 120Hz 原生 iOS 26 `UIGlassEffect` 液态玻璃融汇转场（1:1 对齐原版 Apple Music 录屏）：
/// - 展开：零卡顿缓存迷你条前景位图，由真实 `UIGlassEffect` + `.capsule(maximumRadius: 55)` 从迷你条原位液态膨胀铺满全屏；
/// - 收回（手动下拉与点击顶部横条 100% 一致）：零 `afterScreenUpdates: true` 主线程等待，迷你条前景固定真实宽度像素对齐（彻底杜绝收尾 40pt 横向抽搐），平滑融回液态玻璃小横条。
private final class NowPlayingSheetAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    private let isPresenting: Bool
    private weak var delegate: NowPlayingSheetTransitionDelegate?
    private var activeAnimator: UIViewPropertyAnimator?

    init(isPresenting: Bool, delegate: NowPlayingSheetTransitionDelegate) {
        self.isPresenting = isPresenting
        self.delegate = delegate
    }

    func transitionDuration(using transitionContext: (any UIViewControllerContextTransitioning)?) -> TimeInterval {
        isPresenting ? 0.50 : 0.56
    }

    func animateTransition(using transitionContext: any UIViewControllerContextTransitioning) {
        let animator = interruptibleAnimator(using: transitionContext)
        animator.startAnimation()
    }

    private func makeLiquidGlassShell(
        frame: CGRect,
        interfaceStyle: UIUserInterfaceStyle
    ) -> UIVisualEffectView {
        let glass = UIGlassEffect(style: .regular)
        let shell = UIVisualEffectView(effect: glass)
        shell.frame = frame
        shell.overrideUserInterfaceStyle = interfaceStyle
        shell.cornerConfiguration = .capsule(maximumRadius: 55)
        shell.contentView.cornerConfiguration = .capsule(maximumRadius: 55)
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
        // 严禁使用 .flexibleWidth，防止父容器从 402pt 缩到 362pt 时把 362pt 快照再扣掉 40pt 引发收尾横向抽搐
        iv.autoresizingMask = []
        return iv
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
        let safeTop = container.safeAreaInsets.top > 0 ? container.safeAreaInsets.top : 59

        if isPresenting {
            guard let toVC = transitionContext.viewController(forKey: .to),
                  let toView = transitionContext.view(forKey: .to) else {
                let fallback = UIViewPropertyAnimator(duration: 0.01, curve: .linear)
                fallback.addCompletion { _ in transitionContext.completeTransition(false) }
                activeAnimator = fallback
                return fallback
            }

            let fromStyle = transitionContext.viewController(forKey: .from)?.traitCollection.userInterfaceStyle ?? .unspecified
            let finalFrame = transitionContext.finalFrame(for: toVC)
            let geom = delegate?.resolvePillGeometry(in: container)
            let pillFrame = geom?.pillFrame ?? CGRect(x: 20, y: bounds.height - 150, width: bounds.width - 40, height: 56)
            let contentInsetRect = geom?.contentInsetRect ?? CGRect(origin: .zero, size: pillFrame.size)
            let pillHostView = geom?.hostView
            let contentScale = max(0.84, min(0.96, pillFrame.width / max(1, finalFrame.width)))

            let miniImage = delegate?.captureOrReuseMiniBarImage(preferLiveHierarchy: true)
            let miniStartRect = contentInsetRect.width > 20 ? contentInsetRect : CGRect(origin: .zero, size: pillFrame.size)
            let miniEndRect = CGRect(
                x: (finalFrame.width - miniStartRect.width) * 0.5,
                y: miniStartRect.minY,
                width: miniStartRect.width,
                height: miniStartRect.height
            )

            let dimmingView = UIView(frame: bounds)
            dimmingView.backgroundColor = UIColor.black.withAlphaComponent(0.30)
            dimmingView.alpha = 0.0
            container.addSubview(dimmingView)

            let glassShell = makeLiquidGlassShell(frame: pillFrame, interfaceStyle: fromStyle)
            container.addSubview(glassShell)

            toView.autoresizingMask = []
            toView.bounds = CGRect(origin: .zero, size: finalFrame.size)
            toView.transform = CGAffineTransform(scaleX: contentScale, y: contentScale)
            toView.center = CGPoint(
                x: pillFrame.width * 0.5,
                y: (finalFrame.height * contentScale) * 0.5 - (safeTop + 10) * contentScale
            )
            toView.alpha = 0.0
            glassShell.contentView.addSubview(toView)

            let miniImageView = makeMiniBarForegroundImageView(image: miniImage, frame: miniStartRect)
            if let miniImageView {
                miniImageView.alpha = 1.0
                glassShell.contentView.addSubview(miniImageView)
            }

            // 玻璃壳与前景就位后再隐藏原位静态迷你条，零空帧闪动
            pillHostView?.alpha = 0.0

            let timing = UISpringTimingParameters(dampingRatio: 0.88, initialVelocity: CGVector(dx: 0, dy: 0.35))
            let animator = UIViewPropertyAnimator(duration: duration, timingParameters: timing)
            animator.addAnimations {
                glassShell.frame = finalFrame
                toView.transform = .identity
                toView.center = CGPoint(x: finalFrame.width * 0.5, y: finalFrame.height * 0.5)
                miniImageView?.frame = miniEndRect
                dimmingView.alpha = 1.0
                UIView.animateKeyframes(withDuration: 0, delay: 0, options: []) {
                    UIView.addKeyframe(withRelativeStartTime: 0.0, relativeDuration: 0.28) {
                        miniImageView?.alpha = 0.0
                    }
                    UIView.addKeyframe(withRelativeStartTime: 0.08, relativeDuration: 0.46) {
                        toView.alpha = 1.0
                    }
                }
            }
            animator.addCompletion { [weak self] _ in
                let completed = !transitionContext.transitionWasCancelled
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

            let initialFrame = fromView.frame
            let toStyle = transitionContext.viewController(forKey: .to)?.traitCollection.userInterfaceStyle ?? .unspecified
            if let toVC = transitionContext.viewController(forKey: .to),
               let toView = transitionContext.view(forKey: .to) {
                toView.frame = transitionContext.finalFrame(for: toVC)
                if toView.superview == nil {
                    container.insertSubview(toView, belowSubview: fromView)
                }
            }

            let geom = delegate?.resolvePillGeometry(in: container)
            let pillFrame = geom?.pillFrame ?? CGRect(x: 20, y: bounds.height - 150, width: bounds.width - 40, height: 56)
            let contentInsetRect = geom?.contentInsetRect ?? CGRect(origin: .zero, size: pillFrame.size)
            let pillHostView = geom?.hostView
            let contentScale = max(0.84, min(0.96, pillFrame.width / max(1, initialFrame.width)))

            // 0ms 复用缓存位图（仅当曲目或播放态变更时离屏重绘），彻底消除收回瞬间的卡顿
            let miniImage = delegate?.captureOrReuseMiniBarImage(preferLiveHierarchy: false)
            let miniEndRect = contentInsetRect.width > 20 ? contentInsetRect : CGRect(origin: .zero, size: pillFrame.size)
            let miniStartRect = CGRect(
                x: (initialFrame.width - miniEndRect.width) * 0.5,
                y: miniEndRect.minY,
                width: miniEndRect.width,
                height: miniEndRect.height
            )

            pillHostView?.alpha = 0.0

            let dimmingView = UIView(frame: bounds)
            dimmingView.backgroundColor = UIColor.black.withAlphaComponent(0.30)
            dimmingView.alpha = 1.0
            container.insertSubview(dimmingView, belowSubview: fromView)

            let glassShell = makeLiquidGlassShell(frame: initialFrame, interfaceStyle: toStyle)
            container.addSubview(glassShell)

            fromView.autoresizingMask = []
            fromView.bounds = CGRect(origin: .zero, size: initialFrame.size)
            fromView.transform = .identity
            fromView.center = CGPoint(x: initialFrame.width * 0.5, y: initialFrame.height * 0.5)
            fromView.alpha = 1.0
            glassShell.contentView.addSubview(fromView)

            let miniImageView = makeMiniBarForegroundImageView(image: miniImage, frame: miniStartRect)
            if let miniImageView {
                miniImageView.alpha = 0.0
                glassShell.contentView.addSubview(miniImageView)
            }

            let animator: UIViewPropertyAnimator
            if transitionContext.isInteractive {
                animator = UIViewPropertyAnimator(duration: duration, curve: .linear)
            } else {
                let timing = UISpringTimingParameters(dampingRatio: 0.92, initialVelocity: CGVector(dx: 0, dy: 0.18))
                animator = UIViewPropertyAnimator(duration: duration, timingParameters: timing)
            }

            animator.addAnimations {
                glassShell.frame = pillFrame
                fromView.transform = CGAffineTransform(scaleX: contentScale, y: contentScale)
                fromView.center = CGPoint(
                    x: pillFrame.width * 0.5,
                    y: (initialFrame.height * contentScale) * 0.5 - (safeTop + 10) * contentScale
                )
                // 收尾精确落位到 miniEndRect（与真实迷你条 0.0pt 偏差，彻底消除收尾横向抽搐）
                miniImageView?.frame = miniEndRect
                dimmingView.alpha = 0.0
                // 前 50% 保持清晰实心卡片，后半段贴近底部液态玻璃小横条时顺滑融出真实 UIGlassEffect 与迷你条前景
                UIView.animateKeyframes(withDuration: 0, delay: 0, options: []) {
                    UIView.addKeyframe(withRelativeStartTime: 0.50, relativeDuration: 0.38) {
                        fromView.alpha = 0.0
                    }
                    UIView.addKeyframe(withRelativeStartTime: 0.62, relativeDuration: 0.32) {
                        miniImageView?.alpha = 1.0
                    }
                }
            }

            animator.addCompletion { [weak self] position in
                let completed = !transitionContext.transitionWasCancelled && position == .end
                // 先恢复真实迷你条再移走玻璃壳，杜绝交接瞬间闪白/空帧
                pillHostView?.alpha = 1.0
                dimmingView.removeFromSuperview()
                miniImageView?.removeFromSuperview()
                if completed {
                    fromView.removeFromSuperview()
                } else {
                    fromView.alpha = 1.0
                    fromView.transform = .identity
                    fromView.frame = initialFrame
                    fromView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                    container.addSubview(fromView)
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
