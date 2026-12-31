import AVFoundation
import MediaPlayer
import Observation
import SwiftUI
import UIKit

/// 系统音量双向实时统一控制器：
/// - 读取侧：KVO 实时监听 `AVAudioSession.sharedInstance().outputVolume` + 路由变化 / 回到前台刷新，
///   实体音量键、控制中心、AirPods 触控滑动或切换音频输出设备时，播放页音量条实时精准对齐系统真实音量；
/// - 写入侧：通过附着于播放页窗口的隐蔽 `MPVolumeView` 内部 `UISlider` 直接驱动系统真实音量，
///   使直连流（AVPlayer）与 Apple Music 联动曲目完全统一于系统音量，并消除播控页内重复系统侧边音量 HUD；
/// - 抗抖动：用户拖动期间及松手后 0.30s 稳定窗内屏蔽自身写入引发的滞后 KVO 回弹，保证 120Hz 跟手零跳动。
@Observable
@MainActor
final class SystemVolumeController {
    static let shared = SystemVolumeController()

    private(set) var volume: Float
    private(set) var routeName: String

    @ObservationIgnored var onVolumeChanged: ((Float) -> Void)?
    @ObservationIgnored var onRouteChanged: ((String) -> Void)?

    @ObservationIgnored private var outputVolumeObservation: NSKeyValueObservation?
    @ObservationIgnored private var routeChangeObserver: NSObjectProtocol?
    @ObservationIgnored private var activeObserver: NSObjectProtocol?
    @ObservationIgnored private weak var boundVolumeView: MPVolumeView?
    @ObservationIgnored private weak var boundSlider: UISlider?

    @ObservationIgnored private var isUserDragging: Bool = false
    @ObservationIgnored private var suppressExternalUntil: CFTimeInterval = 0
    @ObservationIgnored private var lastWrittenValue: Float = -1
    @ObservationIgnored private var lastWriteTimestamp: CFTimeInterval = 0
    @ObservationIgnored private var postSettleSyncTask: Task<Void, Never>?

    @ObservationIgnored private let nowProvider: () -> CFTimeInterval
    @ObservationIgnored private let systemWriterOverride: ((Float) -> Void)?
    @ObservationIgnored private let systemReaderOverride: (() -> Float)?
    @ObservationIgnored private let postSettleDelayMs: UInt64
    @ObservationIgnored private let observeSystemSession: Bool

    init(
        initialVolume: Float? = nil,
        initialRouteName: String? = nil,
        observeSystemSession: Bool = true,
        nowProvider: @escaping () -> CFTimeInterval = { CACurrentMediaTime() },
        systemWriter: ((Float) -> Void)? = nil,
        systemReader: (() -> Float)? = nil,
        postSettleDelayMs: UInt64 = 320
    ) {
        self.observeSystemSession = observeSystemSession
        self.nowProvider = nowProvider
        self.systemWriterOverride = systemWriter
        self.systemReaderOverride = systemReader
        self.postSettleDelayMs = postSettleDelayMs
        let initial = initialVolume ?? systemReader?() ?? Self.readAudioSessionVolume()
        self.volume = Self.clampVolume(initial)
        self.routeName = initialRouteName ?? Self.readCurrentAudioRouteName()

        if observeSystemSession {
            startObservingSystemSession()
        }
    }

    deinit {
        postSettleSyncTask?.cancel()
        outputVolumeObservation?.invalidate()
        if let routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
        }
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
        }
    }

    // MARK: - MPVolumeView Host Binding

    func attachVolumeView(_ view: MPVolumeView) {
        boundVolumeView = view
        boundSlider = Self.findSlider(in: view)
    }

    func detachVolumeView(_ view: MPVolumeView) {
        if boundVolumeView === view {
            boundVolumeView = nil
            boundSlider = nil
        }
    }

    // MARK: - User Interactions

    func beginUserDrag() {
        isUserDragging = true
        postSettleSyncTask?.cancel()
        postSettleSyncTask = nil
    }

    func setUserVolume(_ newValue: Float, forceCommit: Bool = false) {
        let clamped = Self.clampVolume(newValue)
        let now = nowProvider()
        volume = clamped
        onVolumeChanged?(clamped)
        suppressExternalUntil = now + 0.30

        let isBoundary = clamped <= 0.001 || clamped >= 0.999
        let movedEnough = abs(clamped - lastWrittenValue) >= 0.008
        let intervalElapsed = (now - lastWriteTimestamp) >= 0.018
        if forceCommit || isBoundary || (movedEnough && intervalElapsed) || lastWrittenValue < 0 {
            commitToSystem(clamped, at: now)
        }
    }

    func endUserDrag(finalValue: Float) {
        let clamped = Self.clampVolume(finalValue)
        let now = nowProvider()
        volume = clamped
        onVolumeChanged?(clamped)
        commitToSystem(clamped, at: now)
        isUserDragging = false
        suppressExternalUntil = now + 0.30
        schedulePostSettleReconcile()
    }

    /// 点按左右喇叭图标做微调或边界直达
    @discardableResult
    func stepUserVolume(delta: Float) -> Float {
        let target = Self.clampVolume(volume + delta)
        let now = nowProvider()
        volume = target
        onVolumeChanged?(target)
        commitToSystem(target, at: now)
        suppressExternalUntil = now + 0.30
        schedulePostSettleReconcile()
        return target
    }

    /// 300ms 防回弹稳定窗结束后补一次真实系统音量读取，确保窗口期间按下的实体音量键最终仍 100% 同步到滑块
    private func schedulePostSettleReconcile() {
        postSettleSyncTask?.cancel()
        let delayMs = postSettleDelayMs
        postSettleSyncTask = Task { @MainActor [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard let self, !Task.isCancelled, !self.isUserDragging else { return }
            self.reconcileWithSystemAfterSettle()
        }
    }

    func reconcileWithSystemAfterSettle() {
        guard !isUserDragging else { return }
        if let reader = systemReaderOverride {
            handleExternalSystemVolume(reader(), force: true)
            return
        }
        guard observeSystemSession else { return }
        handleExternalSystemVolume(Self.readAudioSessionVolume(), force: true)
    }

    // MARK: - System Sync

    func refreshFromSystem() {
        guard observeSystemSession else { return }
        let updatedRoute = Self.readCurrentAudioRouteName()
        if updatedRoute != routeName {
            routeName = updatedRoute
            onRouteChanged?(updatedRoute)
        }
        handleExternalSystemVolume(Self.readAudioSessionVolume())
    }

    /// 收到来自硬件音量键 / 控制中心 / 蓝牙耳机 / 路由切换的真实系统音量（公开供单测注入验证）
    func handleExternalSystemVolume(_ rawValue: Float, force: Bool = false) {
        let clamped = Self.clampVolume(rawValue)
        if !force {
            guard !isUserDragging else { return }
            guard nowProvider() >= suppressExternalUntil else { return }
        }
        guard abs(clamped - volume) >= 0.001 else { return }
        volume = clamped
        lastWrittenValue = clamped
        onVolumeChanged?(clamped)
    }

    private func commitToSystem(_ value: Float, at now: CFTimeInterval) {
        lastWrittenValue = value
        lastWriteTimestamp = now
        if let systemWriterOverride {
            systemWriterOverride(value)
            return
        }
        if boundSlider == nil, let view = boundVolumeView {
            boundSlider = Self.findSlider(in: view)
        }
        guard let slider = boundSlider else { return }
        if abs(slider.value - value) >= 0.0005 || value <= 0.001 || value >= 0.999 {
            slider.setValue(value, animated: false)
            slider.sendActions(for: .valueChanged)
        }
    }

    private func startObservingSystemSession() {
        let session = AVAudioSession.sharedInstance()
        outputVolumeObservation = session.observe(\.outputVolume, options: [.initial, .new]) { [weak self] observedSession, _ in
            let current = observedSession.outputVolume
            Task { @MainActor in
                self?.handleExternalSystemVolume(current)
            }
        }

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let updatedRoute = Self.readCurrentAudioRouteName()
                if updatedRoute != self.routeName {
                    self.routeName = updatedRoute
                    self.onRouteChanged?(updatedRoute)
                }
                // 切换外放 / AirPods / 蓝牙音箱后系统会切换到对应设备记忆音量，立即强制对齐
                self.handleExternalSystemVolume(Self.readAudioSessionVolume(), force: !self.isUserDragging)
            }
        }

        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshFromSystem()
            }
        }
    }

    private static func clampVolume(_ value: Float) -> Float {
        guard value.isFinite else { return 0.5 }
        return max(0.0, min(1.0, value))
    }

    static func readAudioSessionVolume() -> Float {
        let v = AVAudioSession.sharedInstance().outputVolume
        return clampVolume(v)
    }

    static func readCurrentAudioRouteName() -> String {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        if let first = outputs.first, !first.portName.isEmpty {
            return first.portName
        }
        return UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
    }

    private static func findSlider(in root: UIView) -> UISlider? {
        for subview in root.subviews {
            if let slider = subview as? UISlider {
                return slider
            }
            if let nested = findSlider(in: subview) {
                return nested
            }
        }
        return nil
    }
}

/// 挂载到播放页视图树中的隐蔽原生 `MPVolumeView` 桥接器：
/// 必须保持 `isHidden = false` 且 `alpha > 0`（0.01）并位于活动窗口内，
/// 才能稳定驱动真实系统音量并在播放页内接管硬件音量键反馈。
struct SystemVolumeBridgeView: UIViewRepresentable {
    var controller: SystemVolumeController = .shared

    func makeUIView(context: Context) -> SystemVolumeHostUIView {
        let host = SystemVolumeHostUIView(controller: controller)
        return host
    }

    func updateUIView(_ uiView: SystemVolumeHostUIView, context: Context) {
        uiView.syncAttachment()
    }

    static func dismantleUIView(_ uiView: SystemVolumeHostUIView, coordinator: ()) {
        uiView.detach()
    }
}

final class SystemVolumeHostUIView: UIView {
    private let volumeView = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    private weak var controller: SystemVolumeController?

    init(controller: SystemVolumeController) {
        self.controller = controller
        super.init(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        backgroundColor = .clear
        isUserInteractionEnabled = false
        clipsToBounds = true
        alpha = 0.01

        volumeView.isUserInteractionEnabled = false
        volumeView.showsVolumeSlider = true
        volumeView.setMinimumVolumeSliderImage(UIImage(), for: .normal)
        volumeView.setMaximumVolumeSliderImage(UIImage(), for: .normal)
        volumeView.setVolumeThumbImage(UIImage(), for: .normal)
        volumeView.alpha = 0.01
        addSubview(volumeView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            syncAttachment()
        } else {
            detach()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        volumeView.frame = bounds
        if window != nil {
            syncAttachment()
        }
    }

    func syncAttachment() {
        controller?.attachVolumeView(volumeView)
    }

    func detach() {
        controller?.detachVolumeView(volumeView)
    }
}
