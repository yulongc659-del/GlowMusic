import SwiftUI
import UniformTypeIdentifiers

/// 调参 Tab：原生 SwiftUI 歌词物理/光学/长音/手动光效调参台，实时同步给 Codex 歌词舞台
struct TuningView: View {
    @Environment(PlayerStore.self) private var player
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var showManualImportPicker = false
    @State private var newLineText = ""
    @State private var newPhraseText = ""
    @State private var feedbackMessage: String?

    private var isRegularWidth: Bool {
        horizontalSizeClass == .regular && verticalSizeClass == .regular
    }

    var body: some View {
        @Bindable var player = player

        NavigationStack {
            List {
                // iPhone 紧凑宽保留首节大标题；iPad 宽屏大标题放入导航顶栏与左侧收起侧边栏按钮齐平，内容整体上移
                if !isRegularWidth {
                    Section {
                        Text("调参")
                            .font(.system(size: 34, weight: .bold))
                            .foregroundStyle(.primary)
                            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 0, trailing: 0))
                            .listRowBackground(Color.clear)
                    }
                    .listSectionSpacing(6)
                }

                // 快捷操作与诊断状态
                Section {
                    HStack(spacing: 10) {
                        GlassCapsuleActionButton(
                            title: "实时看歌词效果",
                            systemImage: "sparkles",
                            tint: .accentColor,
                            prominent: true,
                            fullWidth: true
                        ) {
                            player.showLyrics = true
                            withAnimation(.spring(response: 0.48, dampingFraction: 0.86)) {
                                player.isPlayerExpanded = true
                            }
                        }

                        GlassCapsuleActionButton(
                            title: "重置默认",
                            systemImage: "arrow.counterclockwise",
                            foreground: .primary
                        ) {
                            player.resetEngineConfig()
                            feedbackMessage = "已恢复引擎全部默认参数"
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                    .listRowBackground(Color.clear)

                    if let err = player.stageErrorCode {
                        Label("舞台报告异常：\(err)", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else if let msg = feedbackMessage {
                        Label(msg, systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }

                // 歌词同步与翻译
                Section("同步与翻译") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("歌词时间偏移")
                            Spacer()
                            Text(String(format: "%+.2f s", player.lyricOffsetSec))
                                .font(.subheadline.monospacedDigit().weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                        Slider(
                            value: Binding(
                                get: { player.lyricOffsetSec },
                                set: { player.setLyricOffset($0) }
                            ),
                            in: -1.5...1.5,
                            step: 0.05
                        )
                        GlassEffectContainer(spacing: 8) {
                            HStack(spacing: 8) {
                                GlassCapsuleActionButton(title: "-0.10s") {
                                    player.setLyricOffset(max(-1.5, player.lyricOffsetSec - 0.10))
                                }
                                GlassCapsuleActionButton(title: "归零") {
                                    player.setLyricOffset(0)
                                }
                                GlassCapsuleActionButton(title: "+0.10s") {
                                    player.setLyricOffset(min(1.5, player.lyricOffsetSec + 0.10))
                                }
                            }
                        }
                    }

                    Toggle("显示双语歌词翻译", isOn: Binding(
                        get: { player.showTranslation },
                        set: { _ in player.toggleTranslation() }
                    ))
                }

                // 背景氛围预设
                Section("专辑流光背景") {
                    GlassEffectContainer(spacing: 8) {
                        HStack(spacing: 8) {
                            ForEach(FluidVelvetPreset.all) { preset in
                                let selected = abs(player.engineConfig.scrimStrength - preset.scrimStrength) < 0.02
                                GlassFilterChip(title: preset.label, isSelected: selected) {
                                    player.applyVelvetPreset(preset)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)

                    tuningSlider(
                        title: "暗化遮罩 (Scrim)",
                        value: $player.engineConfig.scrimStrength,
                        range: 0.0...0.85,
                        format: "%.2f"
                    )
                    tuningSlider(
                        title: "背景饱和度",
                        value: $player.engineConfig.bgSaturation,
                        range: 0.20...1.60,
                        format: "%.2f"
                    )
                    tuningSlider(
                        title: "深度对比度",
                        value: $player.engineConfig.bgDepthContrast,
                        range: 0.50...1.50,
                        format: "%.2f"
                    )
                }

                // 中英文长音判定与动效曲线
                Section("长音判定与动效曲线") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("中文长音分组方式")
                            .font(.subheadline)
                        GlassEffectContainer(spacing: 8) {
                            HStack(spacing: 8) {
                                ForEach(ZhTriggerMode.allCases) { mode in
                                    GlassFilterChip(
                                        title: mode.label,
                                        isSelected: player.engineConfig.zhTriggerMode == mode
                                    ) {
                                        player.engineConfig.zhTriggerMode = mode
                                        player.applyEngineConfig()
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)

                    tuningSlider(
                        title: "中文基础阈值",
                        value: $player.engineConfig.zhBaseDurationSec,
                        range: 0.50...1.80,
                        format: "%.2f s"
                    )
                    tuningSlider(
                        title: "中文逐字递增",
                        value: $player.engineConfig.zhStepDurationSec,
                        range: 0.20...0.80,
                        format: "%.2f s"
                    )
                    tuningSlider(
                        title: "英文单词阈值",
                        value: $player.engineConfig.enWordDurationSec,
                        range: 0.50...2.00,
                        format: "%.2f s"
                    )
                    tuningSlider(
                        title: "最大强调缩放",
                        value: $player.engineConfig.longNoteScale,
                        range: 1.02...1.24,
                        format: "%.2f×"
                    )
                    tuningSlider(
                        title: "弹簧响应上限",
                        value: $player.engineConfig.longNoteRiseSec,
                        range: 1.00...4.00,
                        format: "%.2f s"
                    )
                    tuningSlider(
                        title: "回落余韵倍率",
                        value: $player.engineConfig.longNoteRecoverySec,
                        range: 0.50...2.00,
                        format: "%.2f×"
                    )
                    tuningSlider(
                        title: "膨胀幅度",
                        value: $player.engineConfig.longNoteExpansionStrength,
                        range: 0.00...1.50,
                        format: "%.2f×"
                    )
                    tuningSlider(
                        title: "抬起幅度",
                        value: $player.engineConfig.longNoteLiftStrength,
                        range: 0.00...2.00,
                        format: "%.2f×"
                    )
                    tuningSlider(
                        title: "推移幅度",
                        value: $player.engineConfig.longNoteShiftStrength,
                        range: 0.00...1.50,
                        format: "%.2f×"
                    )
                    tuningSlider(
                        title: "行末高亮淡出",
                        value: $player.engineConfig.releaseTailSec,
                        range: 0.30...2.00,
                        format: "%.2f s"
                    )
                }

                // 轮廓高光（Apple 5pt 紧致高斯轮廓 + 通透高光叠亮）
                Section("轮廓高光 (Apple 5pt Glow)") {
                    tuningSlider(
                        title: "轮廓高光强度",
                        value: $player.engineConfig.bloomIntensity,
                        range: 0.00...1.20,
                        format: "%.0f%%",
                        displayScale: 100
                    )
                    tuningSlider(
                        title: "外光半径",
                        value: $player.engineConfig.bloomRadius,
                        range: 1.0...12.0,
                        format: "%.1f pt"
                    )
                    tuningSlider(
                        title: "唱后退光余韵",
                        value: $player.engineConfig.unitReleaseSec,
                        range: 0.40...2.00,
                        format: "%.2f×"
                    )
                    tuningSlider(
                        title: "封面色调融合",
                        value: $player.engineConfig.bloomTintMix,
                        range: 0.0...1.0,
                        format: "%.0f%%",
                        displayScale: 100
                    )
                }

                // 滚屏物理与景深
                Section("滚屏物理与景深 (ζ = \(String(format: "%.2f", player.engineConfig.dampingRatioZeta)))") {
                    tuningSlider(
                        title: "弹簧刚度",
                        value: $player.engineConfig.springStiffness,
                        range: 60...360,
                        format: "%.0f"
                    )
                    tuningSlider(
                        title: "弹簧阻尼",
                        value: $player.engineConfig.springDamping,
                        range: 10...45,
                        format: "%.1f"
                    )
                    tuningSlider(
                        title: "行级联延迟",
                        value: $player.engineConfig.lineCascadeDelayMs,
                        range: 0...80,
                        format: "%.0f ms"
                    )
                    tuningSlider(
                        title: "最大景深模糊",
                        value: $player.engineConfig.maxDofBlurPx,
                        range: 0...12,
                        format: "%.1f px"
                    )
                }

                // 手动长音特效标记（兼容 Windows localStorage JSON）
                Section("手动长音特效标记") {
                    let currentKey = player.currentManualGlowKey
                    let marks = player.manualGlowBackup[currentKey] ?? []

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("已导入曲目数：\(player.manualGlowBackup.count)")
                                .font(.subheadline.weight(.medium))
                            Text("当前曲目键：\(currentKey.isEmpty ? "无" : currentKey)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        GlassCapsuleActionButton(title: "导入 JSON", systemImage: "square.and.arrow.down") {
                            showManualImportPicker = true
                        }
                    }

                    if !currentKey.isEmpty {
                        VStack(spacing: 8) {
                            TextField("输入要标记的整句歌词（如：微光慢慢靠近）", text: $newLineText)
                                .textFieldStyle(.roundedBorder)
                            HStack(spacing: 8) {
                                TextField("片段词（留空则整行发光）", text: $newPhraseText)
                                    .textFieldStyle(.roundedBorder)
                                GlassCapsuleActionButton(
                                    title: "添加",
                                    systemImage: "plus",
                                    tint: .accentColor,
                                    prominent: true
                                ) {
                                    player.addManualGlowMark(
                                        trackKey: currentKey,
                                        lineText: newLineText,
                                        phrase: newPhraseText
                                    )
                                    newLineText = ""
                                    newPhraseText = ""
                                    feedbackMessage = "已添加手动长音标记并同步到歌词舞台"
                                }
                            }
                        }
                        .padding(.vertical, 4)

                        ForEach(marks) { mark in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(mark.displayLineText)
                                        .font(.subheadline)
                                    Text(mark.phrase.isEmpty ? "整行特效" : "片段：\(mark.phrase)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                GlassCircleIconButton(
                                    systemImage: "trash",
                                    size: 32,
                                    iconFont: .system(size: 13, weight: .semibold),
                                    foreground: .red
                                ) {
                                    player.removeManualGlowMark(trackKey: currentKey, mark: mark)
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .contentMargins(.top, isRegularWidth ? 8 : 0, for: .scrollContent)
            .scrollContentBackground(isRegularWidth ? .hidden : .automatic)
            .frame(maxWidth: isRegularWidth ? 740 : .infinity)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .safeAreaPadding(.bottom, 110)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(isRegularWidth ? .visible : .hidden, for: .navigationBar)
            .toolbar {
                if isRegularWidth {
                    ToolbarItem(placement: .topBarLeading) {
                        Text("调参")
                            .font(.system(size: 32, weight: .bold))
                            .foregroundStyle(.primary)
                            .fixedSize()
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
            }
            .fileImporter(
                isPresented: $showManualImportPicker,
                allowedContentTypes: [.json]
            ) { result in
                switch result {
                case .success(let url):
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url),
                       let added = try? player.importManualGlowJSON(data) {
                        feedbackMessage = "已导入 \(added) 条手动长音标记"
                    } else {
                        feedbackMessage = "手动标记 JSON 解析失败，请检查文件格式"
                    }
                case .failure(let err):
                    feedbackMessage = "导入取消：\(err.localizedDescription)"
                }
            }
        }
    }

    private func tuningSlider(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        format: String,
        displayScale: Double = 1.0
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.subheadline)
                Spacer()
                Text(String(format: format, value.wrappedValue * displayScale))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(
                value: Binding(
                    get: { min(range.upperBound, max(range.lowerBound, value.wrappedValue)) },
                    set: { newVal in
                        value.wrappedValue = newVal
                        player.stage.updateEngineConfig(player.engineConfig)
                    }
                ),
                in: range,
                onEditingChanged: { editing in
                    if !editing {
                        player.applyEngineConfig()
                    }
                }
            )
        }
    }
}
