import SwiftUI
import UniformTypeIdentifiers

/// 右上角「…」呼出的当前歌曲手动长音特效编辑器：
/// 支持搜索当前歌曲歌词行（合并重复句并标出次数）、一键整行发光或指定片段词、删除标记以及导入/导出备份 JSON。
struct ManualGlowEditorSheet: View {
    @Environment(PlayerStore.self) private var player
    @Environment(\.dismiss) private var dismiss

    @State private var searchText: String = ""
    @State private var selectedChoice: PlayerStore.ManualGlowLineChoice? = nil
    @State private var phraseInput: String = ""
    @State private var phraseError: String? = nil
    @State private var showImportPicker = false
    @State private var showExportSheet = false
    @State private var exportDoc: LibraryJSONDocument?
    @State private var feedbackText: String?
    @State private var cachedLineChoices: [PlayerStore.ManualGlowLineChoice] = []
    @State private var cachedDisplayTextByLineKey: [String: String] = [:]

    private var trackKey: String {
        player.currentManualGlowKey
    }

    private var currentMarks: [ManualGlowMark] {
        player.manualGlowBackup[trackKey] ?? []
    }

    private func reloadLineChoices() {
        let choices = player.currentParsedLyricLineGroups()
        cachedLineChoices = choices
        cachedDisplayTextByLineKey = Dictionary(uniqueKeysWithValues: choices.map { ($0.lineKey, $0.displayText) })
    }

    private func simplifiedText(_ text: String) -> String {
        NativeLyricsCrypto.convertChineseScript(text, mode: .simplified, protectJapanese: true)
    }

    private func simplifiedNorm(_ text: String) -> String {
        PlayerStore.normalizeManualGlowText(simplifiedText(text))
    }

    private var filteredLines: [PlayerStore.ManualGlowLineChoice] {
        let qNorm = simplifiedNorm(searchText).lowercased()
        guard !qNorm.isEmpty else { return cachedLineChoices }
        return cachedLineChoices.filter { choice in
            simplifiedNorm(choice.displayText).lowercased().contains(qNorm)
                || choice.displayText.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                // 1. 当前歌曲已添加的手动长音标记
                Section {
                    if currentMarks.isEmpty {
                        Text("当前歌曲还没有手动标记；在下方点选任意歌词行即可一键触发长音辉光与膨胀。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(currentMarks) { mark in
                            let readableLine = cachedDisplayTextByLineKey[mark.lineKey] ?? simplifiedText(mark.displayLineText)
                            let readablePhrase = simplifiedText(mark.phrase)
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(readableLine)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(2)
                                    Text(readablePhrase.isEmpty ? "整行特效（全曲重复句同步生效）" : "片段发光：\(readablePhrase)")
                                        .font(.caption)
                                        .foregroundStyle(Color.accentColor)
                                }
                                Spacer()
                                GlassCircleIconButton(
                                    systemImage: "trash",
                                    size: 32,
                                    iconFont: .system(size: 13, weight: .semibold),
                                    foreground: .red
                                ) {
                                    player.removeManualGlowMark(trackKey: trackKey, mark: mark)
                                    showFeedback("已移除该条手动长音特效")
                                }
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("已生效标记 (\(currentMarks.count))")
                        Spacer()
                        if let track = player.currentTrack {
                            Text(track.title)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }

                // 2. 搜索并从当前歌曲歌词行中直接选取
                Section("选择当前歌曲歌词行（重复句标一次全曲生效）") {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        TextField("搜索本曲歌词...", text: $searchText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    if filteredLines.isEmpty {
                        Text(cachedLineChoices.isEmpty ? "当前歌曲尚未加载歌词，请等待歌词匹配后再标记。" : "没有搜索到匹配的歌词句")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(filteredLines) { item in
                            let alreadyMarked = currentMarks.contains { $0.lineKey == item.lineKey }
                            let isSelected = selectedChoice?.lineKey == item.lineKey
                            Button {
                                withAnimation(.spring(response: 0.30, dampingFraction: 0.85)) {
                                    selectedChoice = item
                                    phraseInput = ""
                                    phraseError = nil
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.displayText)
                                            .font(.body)
                                            .foregroundStyle(isSelected ? Color.accentColor : .primary)
                                            .multilineTextAlignment(.leading)
                                    }
                                    Spacer()
                                    if item.count > 1 {
                                        Text("×\(item.count)")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 3)
                                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                                    }
                                    if alreadyMarked {
                                        Image(systemName: "sparkles")
                                            .font(.subheadline)
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                // 3. 备份导入/导出（与 Windows localStorage JSON 互通）
                Section("手动特效备份 (Win / Mac / iOS 互通)") {
                    GlassEffectContainer(spacing: 10) {
                        HStack(spacing: 10) {
                            GlassCapsuleActionButton(
                                title: "导入 JSON",
                                systemImage: "square.and.arrow.down",
                                fullWidth: true
                            ) {
                                showImportPicker = true
                            }
                            GlassCapsuleActionButton(
                                title: "导出 JSON",
                                systemImage: "square.and.arrow.up",
                                fullWidth: true
                            ) {
                                if let data = try? player.exportManualGlowData() {
                                    exportDoc = LibraryJSONDocument(data: data)
                                    showExportSheet = true
                                }
                            }
                        }
                    }

                    if let feedbackText {
                        Label(feedbackText, systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .safeAreaInset(edge: .bottom) {
                if let choice = selectedChoice {
                    selectedLineActionBar(choice: choice)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .navigationTitle("手动长音特效")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                reloadLineChoices()
            }
            .onChange(of: trackKey) { _, _ in
                reloadLineChoices()
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                    }
                    .accessibilityLabel("关闭")
                }
            }
            .fileImporter(isPresented: $showImportPicker, allowedContentTypes: [.json]) { result in
                if case .success(let url) = result {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url),
                       let added = try? player.importManualGlowJSON(data) {
                        showFeedback("已导入 \(added) 条手动长音标记")
                    } else {
                        showFeedback("JSON 解析失败，请检查备份文件")
                    }
                }
            }
            .fileExporter(
                isPresented: $showExportSheet,
                document: exportDoc,
                contentType: .json,
                defaultFilename: "manual-glow-backup"
            ) { result in
                if case .success = result {
                    showFeedback("已导出手动长音标记备份")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        // 强制 Sheet 底层 UIKit 容器与 SwiftUI 内容统一锁定深色，根治系统浅色模式下弹出/拖拽时白底与黑底闪变
        .preferredColorScheme(.dark)
    }

    /// 底部常驻选中行编辑栏：列表滚到任意位置点选歌词都能立刻操作，无需滚回顶部
    private func selectedLineActionBar(choice: PlayerStore.ManualGlowLineChoice) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("已选歌词")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(choice.displayText)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                }
                Spacer()
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        selectedChoice = nil
                        phraseInput = ""
                        phraseError = nil
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            TextField("指定发光片段（留空则整行发光）", text: $phraseInput)
                .textFieldStyle(.roundedBorder)
                .onChange(of: phraseInput) { _, _ in
                    phraseError = nil
                }

            if let phraseError {
                Text(phraseError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            GlassCapsuleActionButton(
                title: phraseInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "标记整行发光" : "标记该片段发光",
                systemImage: "sparkles",
                tint: .accentColor,
                prominent: true,
                fullWidth: true
            ) {
                let normPhrase = simplifiedNorm(phraseInput)
                let normLine = simplifiedNorm(choice.displayText)
                if !normPhrase.isEmpty && !normLine.lowercased().contains(normPhrase.lowercased()) {
                    phraseError = "这一行没有这段文字，请按歌词内容输入。"
                    return
                }
                player.addManualGlowMark(
                    trackKey: trackKey,
                    lineText: choice.lineKey,
                    phrase: normPhrase
                )
                showFeedback(normPhrase.isEmpty ? "已标记整行长音发光（立即生效）" : "已标记片段「\(normPhrase)」长音发光")
                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                    phraseInput = ""
                    phraseError = nil
                    selectedChoice = nil
                }
            }
        }
        .padding(14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    private func showFeedback(_ msg: String) {
        withAnimation { feedbackText = msg }
    }
}
