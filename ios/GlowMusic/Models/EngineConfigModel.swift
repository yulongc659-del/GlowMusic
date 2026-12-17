import Foundation

enum ZhTriggerMode: String, Codable, CaseIterable, Identifiable {
    case unit
    case phrase
    case char

    var id: String { rawValue }

    var label: String {
        switch self {
        case .unit: return "整段连续"
        case .phrase: return "语义词块"
        case .char: return "单字独立"
        }
    }
}

/// 1:1 对齐 Apple Music (iOS 26.1) 歌词动效参数，同时保留 WebGL2 桥接兼容键名
struct EngineConfig: Codable, Equatable {
    // 触发门槛：英文对齐 Apple (D > 1.0s, <= 7字)，中文保留实测最佳 (1.20 + (n-1)*0.60, <= 7字)
    var zhBaseDurationSec: Double = 1.20
    var zhStepDurationSec: Double = 0.60
    var enWordDurationSec: Double = 1.00

    var zhTriggerMode: ZhTriggerMode = .unit
    // 对齐 Apple Specs.emphasizingScaleRange = 1.00...1.14 (0x917c48)
    var longNoteScale: Double = 1.14
    // 对齐 Apple 整词弹簧响应上限 min(D, 3.0) (0x95c868)
    var longNoteRiseSec: Double = 3.00
    // 回落余韵倍率：1.00× = 与起势同弹簧响应 (0x9564f8)，唱完后自然余韵落回
    var longNoteRecoverySec: Double = 1.00
    var longNoteExpansionStrength: Double = 1.00
    var longNoteLiftStrength: Double = 1.70
    var longNoteShiftStrength: Double = 1.00
    // WebGL2 兼容字段（Metal 轮廓外光不再使用聚光宽度）
    var lensSigma: Double = 1.00
    var releaseTailSec: Double = 2.00
    // 唱后退光余韵倍率：1.00× = Apple deglowTask (mass=1, stiffness=14, damping=7, 0x95e8a8)
    var unitReleaseSec: Double = 1.00

    // Apple 5pt 紧致轮廓高光（glowRadius = 5.0 pt 对齐 0x91861c，默认强度 0.50 兼顾亮/暗背景通透感）
    var bloomIntensity: Double = 0.50
    var bloomRadius: Double = 5.00
    var bloomTintMix: Double = 0.00

    var springStiffness: Double = 175.0
    var springDamping: Double = 26.2
    // 对齐 Apple Music Specs.lineDelay = 0.05s (0x917b54)，配合原版提前预滚呈现丝滑逐行波浪
    var lineCascadeDelayMs: Double = 50.0

    var maxDofBlurPx: Double = 5.5
    var scrimStrength: Double = 0.22
    var bgSaturation: Double = 1.00
    var bgDepthContrast: Double = 1.04

    var synthAudioEnabled: Bool = false

    static let `default` = EngineConfig()

    init() {}

    /// 旧版持久化预设缺少新增字段时使用默认值，保留已有调参。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = EngineConfig()
        zhBaseDurationSec = try c.decodeIfPresent(Double.self, forKey: .zhBaseDurationSec) ?? d.zhBaseDurationSec
        zhStepDurationSec = try c.decodeIfPresent(Double.self, forKey: .zhStepDurationSec) ?? d.zhStepDurationSec
        enWordDurationSec = try c.decodeIfPresent(Double.self, forKey: .enWordDurationSec) ?? d.enWordDurationSec
        zhTriggerMode = try c.decodeIfPresent(ZhTriggerMode.self, forKey: .zhTriggerMode) ?? d.zhTriggerMode
        longNoteScale = try c.decodeIfPresent(Double.self, forKey: .longNoteScale) ?? d.longNoteScale
        longNoteRiseSec = try c.decodeIfPresent(Double.self, forKey: .longNoteRiseSec) ?? d.longNoteRiseSec
        longNoteRecoverySec = try c.decodeIfPresent(Double.self, forKey: .longNoteRecoverySec) ?? d.longNoteRecoverySec
        longNoteExpansionStrength = try c.decodeIfPresent(Double.self, forKey: .longNoteExpansionStrength) ?? d.longNoteExpansionStrength
        longNoteLiftStrength = try c.decodeIfPresent(Double.self, forKey: .longNoteLiftStrength) ?? d.longNoteLiftStrength
        longNoteShiftStrength = try c.decodeIfPresent(Double.self, forKey: .longNoteShiftStrength) ?? d.longNoteShiftStrength
        lensSigma = try c.decodeIfPresent(Double.self, forKey: .lensSigma) ?? d.lensSigma
        releaseTailSec = try c.decodeIfPresent(Double.self, forKey: .releaseTailSec) ?? d.releaseTailSec
        unitReleaseSec = try c.decodeIfPresent(Double.self, forKey: .unitReleaseSec) ?? d.unitReleaseSec
        bloomIntensity = try c.decodeIfPresent(Double.self, forKey: .bloomIntensity) ?? d.bloomIntensity
        bloomRadius = try c.decodeIfPresent(Double.self, forKey: .bloomRadius) ?? d.bloomRadius
        bloomTintMix = try c.decodeIfPresent(Double.self, forKey: .bloomTintMix) ?? d.bloomTintMix
        springStiffness = try c.decodeIfPresent(Double.self, forKey: .springStiffness) ?? d.springStiffness
        springDamping = try c.decodeIfPresent(Double.self, forKey: .springDamping) ?? d.springDamping
        lineCascadeDelayMs = try c.decodeIfPresent(Double.self, forKey: .lineCascadeDelayMs) ?? d.lineCascadeDelayMs
        maxDofBlurPx = try c.decodeIfPresent(Double.self, forKey: .maxDofBlurPx) ?? d.maxDofBlurPx
        scrimStrength = try c.decodeIfPresent(Double.self, forKey: .scrimStrength) ?? d.scrimStrength
        bgSaturation = try c.decodeIfPresent(Double.self, forKey: .bgSaturation) ?? d.bgSaturation
        bgDepthContrast = try c.decodeIfPresent(Double.self, forKey: .bgDepthContrast) ?? d.bgDepthContrast
        synthAudioEnabled = try c.decodeIfPresent(Bool.self, forKey: .synthAudioEnabled) ?? d.synthAudioEnabled
    }

    var dampingRatioZeta: Double {
        springDamping / (2.0 * sqrt(max(1.0, springStiffness)))
    }

    func toBridgeDictionary() -> [String: Any] {
        [
            "zhBaseDurationSec": zhBaseDurationSec,
            "zhStepDurationSec": zhStepDurationSec,
            "enWordDurationSec": enWordDurationSec,
            "zhTriggerMode": zhTriggerMode.rawValue,
            "longNoteScale": longNoteScale,
            "longNoteRiseSec": longNoteRiseSec,
            "longNoteRecoverySec": longNoteRecoverySec,
            "longNoteExpansionStrength": longNoteExpansionStrength,
            "longNoteLiftStrength": longNoteLiftStrength,
            "longNoteShiftStrength": longNoteShiftStrength,
            "lensSigma": lensSigma,
            "releaseTailSec": releaseTailSec,
            "unitReleaseSec": unitReleaseSec,
            "bloomIntensity": bloomIntensity,
            "bloomRadius": bloomRadius,
            "bloomTintMix": bloomTintMix,
            "springStiffness": springStiffness,
            "springDamping": springDamping,
            "lineCascadeDelayMs": lineCascadeDelayMs,
            "maxDofBlurPx": maxDofBlurPx,
            "scrimStrength": scrimStrength,
            "bgSaturation": bgSaturation,
            "bgDepthContrast": bgDepthContrast,
            "synthAudioEnabled": synthAudioEnabled,
        ]
    }
}

struct FluidVelvetPreset: Identifiable {
    let id: String
    let label: String
    let scrimStrength: Double
    let bgSaturation: Double
    let bgDepthContrast: Double

    static let all: [FluidVelvetPreset] = [
        FluidVelvetPreset(id: "velvet", label: "原版流光", scrimStrength: 0.22, bgSaturation: 1.00, bgDepthContrast: 1.04),
        FluidVelvetPreset(id: "vivid", label: "鲜活绚丽", scrimStrength: 0.06, bgSaturation: 1.22, bgDepthContrast: 0.94),
        FluidVelvetPreset(id: "midnight", label: "极夜暗丝绒", scrimStrength: 0.52, bgSaturation: 0.80, bgDepthContrast: 1.14),
    ]
}

/// 单条手动长音特效规则，与 Windows `localStorage['lyric-lab.manual-glow']` 完全兼容
struct ManualGlowMark: Codable, Identifiable, Hashable {
    var lineKey: String
    var phrase: String

    var id: String { "\(lineKey)||\(phrase)" }

    var displayLineText: String {
        if lineKey.hasPrefix("text:") {
            return String(lineKey.dropFirst(5))
        }
        return lineKey
    }
}

/// 内置验收演示曲（含交接文档最小 TTML 验收用例与中英文长音对比曲），方便在模拟器离线即刻测试
enum BuiltInDemoTracks {
    static let handoffTTML = """
<?xml version="1.0" encoding="UTF-8"?>
<tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata">
  <body>
    <div>
      <p begin="00:01.000" end="00:05.500" ttm:agent="v1">
        <span begin="00:01.000" end="00:05.500">微光慢慢靠近</span>
      </p>
      <p begin="00:06.000" end="00:09.000" ttm:agent="v2">
        <span begin="00:06.000" end="00:06.600">听见远处回响</span>
        <span begin="00:06.600" end="00:07.300">To</span><span begin="00:07.300" end="00:09.000">night</span>
      </p>
      <p begin="00:15.000" end="00:17.000" ttm:agent="v1">
        <span begin="00:15.000" end="00:17.000">微光慢慢靠近</span>
      </p>
      <p begin="00:18.200" end="00:23.000" ttm:agent="v1">
        <span begin="00:18.200" end="00:18.800">星</span><span begin="00:18.800" end="00:19.500">海</span><span begin="00:19.500" end="00:21.200">在</span><span begin="00:21.200" end="00:23.000">呼吸</span>
      </p>
      <p begin="00:23.800" end="00:28.500" ttm:agent="v2">
        <span begin="00:23.800" end="00:25.200">Under</span><span begin="00:25.200" end="00:26.400"> the </span><span begin="00:26.400" end="00:28.500">silver</span>
      </p>
      <p begin="00:29.200" end="00:34.200" ttm:agent="v1">
        <span begin="00:29.200" end="00:29.900">这</span><span begin="00:29.900" end="00:30.600">夜</span><span begin="00:30.600" end="00:32.200">色</span><span begin="00:32.200" end="00:34.200">长鸣</span>
      </p>
    </div>
  </body>
</tt>
"""

    static let handoffTranslation = """
[00:01.00]6字4.5秒长音 · 自动发光验收
[00:06.00]右对齐对唱 + Tonight 跨段英文长音
[00:15.00]9~15秒间奏三点 · 重复句手动光效验收
[00:18.20]逐字扫光与连续膨胀曲线
[00:23.80]右对齐英文长音词浪过渡
[00:29.20]长音余韵与景深滚屏验收
"""

    static let bilingualShowcaseTTML = """
<?xml version="1.0" encoding="UTF-8"?>
<tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata">
  <body>
    <div>
      <p begin="00:00.800" end="00:04.200" ttm:agent="v1">
        <span begin="00:00.800" end="00:01.300">风</span><span begin="00:01.300" end="00:01.800">穿</span><span begin="00:01.800" end="00:02.300">过</span><span begin="00:02.300" end="00:02.800">玻</span><span begin="00:02.800" end="00:03.300">璃</span><span begin="00:03.300" end="00:03.800">窗</span><span begin="00:03.800" end="00:04.200">棂</span>
      </p>
      <p begin="00:04.800" end="00:09.200" ttm:agent="v1">
        <span begin="00:04.800" end="00:05.900">星</span><span begin="00:05.900" end="00:07.100">河</span><span begin="00:07.100" end="00:08.100">回</span><span begin="00:08.100" end="00:09.200">响</span>
      </p>
      <p begin="00:09.800" end="00:13.800" ttm:agent="v2">
        <span begin="00:09.800" end="00:10.700">Hold </span><span begin="00:10.700" end="00:11.600">me </span><span begin="00:11.600" end="00:13.800">Tonight</span>
      </p>
      <p begin="00:14.400" end="00:18.600" ttm:agent="v1">
        <span begin="00:14.400" end="00:16.800">Remember</span><span begin="00:16.800" end="00:17.600"> the </span><span begin="00:17.600" end="00:18.600">glow</span>
      </p>
      <p begin="00:24.200" end="00:28.800" ttm:agent="v1">
        <span begin="00:24.200" end="00:25.200">光</span><span begin="00:25.200" end="00:26.400">影</span><span begin="00:26.400" end="00:27.600">慢</span><span begin="00:27.600" end="00:28.800">慢</span>
      </p>
      <p begin="00:29.200" end="00:34.000" ttm:agent="v2">
        <span begin="00:29.200" end="00:30.600">night</span><span begin="00:30.600" end="00:32.200">ma</span><span begin="00:32.200" end="00:34.000">re</span>
      </p>
    </div>
  </body>
</tt>
"""

    static let bilingualTranslation = """
[00:00.80]7字超限行 · 仅流畅扫光微浮
[00:04.80]4字4.4秒 · 完整中文长音辉光
[00:09.80]Tonight 7字母长音词浪
[00:14.40]Remember 8字母自动不触发长音
[00:24.20]间奏三点展开与自动收回
[00:29.20]跨 span 英文整词换行测试
"""

    static let all: [TrackItem] = [
        TrackItem(
            id: "local:handoff-ttml",
            rawId: "handoff-ttml",
            backend: "local",
            title: "微光靠近 · 引擎验收",
            artist: "Glow Music Lab",
            album: "TTML 逐字交接验收辑",
            durationSec: 36.0,
            artworkUrl: "demo://aurora",
            inlineLyricFormat: .ttml,
            inlineLyricContent: handoffTTML,
            inlineTranslationLrc: handoffTranslation,
            manualGlowTrackKey: "[\"local\",\"微光靠近 · 引擎验收\",\"Glow Music Lab\"]"
        ),
        TrackItem(
            id: "local:bilingual-wave",
            rawId: "bilingual-wave",
            backend: "local",
            title: "星河回响 · Beyond Seven",
            artist: "Glow Music Lab",
            album: "Silk Wave 2.1 双语长音测试",
            durationSec: 36.0,
            artworkUrl: "demo://crimson",
            inlineLyricFormat: .ttml,
            inlineLyricContent: bilingualShowcaseTTML,
            inlineTranslationLrc: bilingualTranslation,
            manualGlowTrackKey: "[\"local\",\"星河回响 · Beyond Seven\",\"Glow Music Lab\"]"
        ),
    ]
}
