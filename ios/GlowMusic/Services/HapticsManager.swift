import Foundation
import Observation
import UIKit

/// 全局触感反馈档位（持久化于 UserDefaults）：
/// - `off`：关闭全部交互震动
/// - `standard`（默认）：贴合原生克制节奏（歌词点按跳转、滑块起拖与触边、收藏/入库、收起播放页、队列排序与功能开关）
/// - `rich`：在适中基础上补充播放/暂停、上/下一首、随机/循环、底部标签与选歌轻触反馈
enum HapticFeedbackMode: String, CaseIterable, Identifiable {
    case off = "off"
    case standard = "standard"
    case rich = "rich"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return "关闭"
        case .standard: return "适中"
        case .rich: return "丰富"
        }
    }

    var summary: String {
        switch self {
        case .off:
            return "全局关闭点按与交互触感反馈。"
        case .standard:
            return "克制精准：点按歌词跳转、进度/音量条触边、收藏与入库、面板收起、队列排序及功能开关时触发轻震。"
        case .rich:
            return "全交互轻震：在「适中」基础上，为播放/暂停、切歌、随机/循环、底部标签切换与选歌补充柔和轻触。"
        }
    }
}

/// 统一语义化触感反馈引擎：
/// 1) 长期复用预热的 `UIFeedbackGenerator` 实例，消除首次触发冷启动延迟；
/// 2) 自动校验前台活跃态，杜绝锁屏/耳机线控/后台异步回调在口袋里误震；
/// 3) 兼容无 Taptic Engine 的 iPad 机型（安全无副作用）。
@Observable
@MainActor
final class HapticsManager {
    static let shared = HapticsManager()
    static let storageKey = "glowmusic.hapticFeedbackMode.v1"

    enum Event: Equatable {
        // 标准档（standard + rich 生效）
        case lyricTap
        case sliderEngage
        case sliderBoundary
        case toggleSwitch
        case sheetDismiss
        case sheetCancelBounce
        case favoriteAdded
        case favoriteRemoved
        case queueReordered
        case actionSuccess
        case actionWarning
        case actionError

        // 丰富档（仅 rich 生效）
        case transportPrimary
        case transportSecondary
        case tabSwitch
        case trackSelect
    }

    var mode: HapticFeedbackMode {
        didSet {
            if mode != oldValue {
                defaults.set(mode.rawValue, forKey: Self.storageKey)
            }
        }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let isForegroundProvider: @MainActor () -> Bool
    @ObservationIgnored private let eventSinkOverride: ((Event) -> Void)?

    @ObservationIgnored private let selectionGenerator = UISelectionFeedbackGenerator()
    @ObservationIgnored private let lightImpact = UIImpactFeedbackGenerator(style: .light)
    @ObservationIgnored private let softImpact = UIImpactFeedbackGenerator(style: .soft)
    @ObservationIgnored private let mediumImpact = UIImpactFeedbackGenerator(style: .medium)
    @ObservationIgnored private let rigidImpact = UIImpactFeedbackGenerator(style: .rigid)
    @ObservationIgnored private let notificationGenerator = UINotificationFeedbackGenerator()

    init(
        defaults: UserDefaults = .standard,
        isForegroundProvider: (@MainActor () -> Bool)? = nil,
        eventSink: ((Event) -> Void)? = nil
    ) {
        self.defaults = defaults
        self.isForegroundProvider = isForegroundProvider ?? { UIApplication.shared.applicationState == .active }
        self.eventSinkOverride = eventSink
        if let raw = defaults.string(forKey: Self.storageKey),
           let saved = HapticFeedbackMode(rawValue: raw) {
            self.mode = saved
        } else {
            self.mode = .standard
        }
    }

    static func shouldTrigger(_ event: Event, in mode: HapticFeedbackMode) -> Bool {
        switch mode {
        case .off:
            return false
        case .standard:
            switch event {
            case .lyricTap, .sliderEngage, .sliderBoundary, .toggleSwitch,
                 .sheetDismiss, .sheetCancelBounce, .favoriteAdded, .favoriteRemoved,
                 .queueReordered, .actionSuccess, .actionWarning, .actionError:
                return true
            case .transportPrimary, .transportSecondary, .tabSwitch, .trackSelect:
                return false
            }
        case .rich:
            return true
        }
    }

    func prepare(_ event: Event) {
        guard Self.shouldTrigger(event, in: mode), isForegroundProvider() else { return }
        guard eventSinkOverride == nil else { return }
        switch event {
        case .lyricTap, .queueReordered, .tabSwitch:
            selectionGenerator.prepare()
        case .sliderEngage, .sliderBoundary, .favoriteAdded, .transportSecondary, .trackSelect:
            lightImpact.prepare()
        case .toggleSwitch, .favoriteRemoved:
            softImpact.prepare()
        case .sheetDismiss, .transportPrimary:
            mediumImpact.prepare()
        case .sheetCancelBounce:
            rigidImpact.prepare()
        case .actionSuccess, .actionWarning, .actionError:
            notificationGenerator.prepare()
        }
    }

    @discardableResult
    func trigger(_ event: Event) -> Bool {
        guard Self.shouldTrigger(event, in: mode), isForegroundProvider() else { return false }
        if let sink = eventSinkOverride {
            sink(event)
            return true
        }
        switch event {
        case .lyricTap:
            selectionGenerator.selectionChanged()
        case .sliderEngage:
            lightImpact.impactOccurred(intensity: 0.62)
        case .sliderBoundary:
            lightImpact.impactOccurred(intensity: 0.88)
        case .toggleSwitch:
            softImpact.impactOccurred(intensity: 0.72)
        case .sheetDismiss:
            mediumImpact.impactOccurred(intensity: 0.50)
        case .sheetCancelBounce:
            rigidImpact.impactOccurred(intensity: 0.90)
        case .favoriteAdded:
            lightImpact.impactOccurred(intensity: 0.84)
        case .favoriteRemoved:
            softImpact.impactOccurred(intensity: 0.50)
        case .queueReordered:
            selectionGenerator.selectionChanged()
        case .actionSuccess:
            notificationGenerator.notificationOccurred(.success)
        case .actionWarning:
            notificationGenerator.notificationOccurred(.warning)
        case .actionError:
            notificationGenerator.notificationOccurred(.error)
        case .transportPrimary:
            mediumImpact.impactOccurred(intensity: 0.55)
        case .transportSecondary:
            lightImpact.impactOccurred(intensity: 0.58)
        case .tabSwitch:
            selectionGenerator.selectionChanged()
        case .trackSelect:
            lightImpact.impactOccurred(intensity: 0.48)
        }
        return true
    }

    // MARK: - 语义化快捷调用

    func prepareLyricTap() { prepare(.lyricTap) }
    func lyricLineTapped() { trigger(.lyricTap) }
    func prepareSlider() { prepare(.sliderEngage) }
    func sliderEngage() { trigger(.sliderEngage) }
    func sliderBoundary() { trigger(.sliderBoundary) }
    func toggleSwitch() { trigger(.toggleSwitch) }
    func sheetDismiss() { trigger(.sheetDismiss) }
    func favoriteToggled(isActive: Bool) { trigger(isActive ? .favoriteAdded : .favoriteRemoved) }
    func queueReordered() { trigger(.queueReordered) }
    func actionSuccess() { trigger(.actionSuccess) }
    func actionError() { trigger(.actionError) }
    func transportTap(isPrimary: Bool = false) { trigger(isPrimary ? .transportPrimary : .transportSecondary) }
    func tabChanged() { trigger(.tabSwitch) }
    func trackSelected() { trigger(.trackSelect) }
}
