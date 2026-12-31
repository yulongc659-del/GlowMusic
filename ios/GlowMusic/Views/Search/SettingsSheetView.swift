import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// 完整播放器设置页（由搜索页右上角原生液态玻璃设置按钮呼出），收录桌面播放器设置页全部配置项
struct SettingsSheetView: View {
    @Environment(PlayerStore.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss

    @State private var bridgeInput: String = ""
    @State private var neteaseCookieInput: String = ""
    @State private var qqCookieInput: String = ""
    @State private var kugouCredInput: String = ""
    @State private var qrImage: UIImage?
    @State private var qrTitle: String = ""
    @State private var qrStatusText: String = ""
    @State private var qrRawUrl: String?
    @State private var showQRSheet: Bool = false
    @State private var qrSavedHint: String?
    @State private var qrPollTask: Task<Void, Never>?
    /// F30: 扫码登录单飞会话令牌，任何切平台/重开/离场立即递增，屏蔽迟到网络回调改写新页面状态
    @State private var qrSessionToken: UInt64 = 0

    @State private var showLibraryImport = false
    @State private var showLibraryExport = false
    @State private var libraryExportDoc: LibraryJSONDocument?
    @State private var showManualGlowImport = false
    @State private var alertMessage: String?
    @State private var nativeCacheSummary: String = "统计中..."

    var body: some View {
        NavigationStack {
            List {
                // 1. Bridge 服务连接（可选，不连电脑手机也能全功能原生直连）
                Section {
                    HStack {
                        Label(
                            player.bridgeOnline ? "已连接电脑 Bridge" : "独立运行中（未连电脑 Bridge）",
                            systemImage: player.bridgeOnline ? "checkmark.circle.fill" : "iphone.radiowaves.left.and.right"
                        )
                        .foregroundStyle(player.bridgeOnline ? .green : .secondary)
                        Spacer()
                        GlassCapsuleActionButton(title: "检测", systemImage: "arrow.clockwise") {
                            Task { await player.bootstrap() }
                        }
                    }

                    TextField("http://192.168.x.x:5174", text: $bridgeInput)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    GlassCapsuleActionButton(
                        title: "保存并重新连接",
                        systemImage: "network",
                        tint: .accentColor,
                        prominent: true,
                        fullWidth: true
                    ) {
                        player.setBridgeBaseURL(bridgeInput)
                        alertMessage = "已更新 Bridge 地址并重新检测连接"
                    }
                } header: {
                    Text("电脑桥接服务 (Bridge · 可选)")
                } footer: {
                    Text("不连接电脑时，全平台搜歌、官方榜单、网易云/QQ 扫码登录、无损播歌与逐字歌词均由手机原生直连完成。")
                }

                // 1.5 性能与温控（默认原生 Metal 120Hz，可一键切换 WebGL2 对比；热生效不中断播放）
                Section {
                    Picker("歌词渲染引擎", selection: Binding(
                        get: { player.stageRendererBackend },
                        set: { newVal in
                            player.setStageRendererBackend(newVal)
                        }
                    )) {
                        ForEach(StageRendererBackend.allCases) { backend in
                            Text(backend.label).tag(backend)
                        }
                    }

                    Picker("歌词舞台渲染模式", selection: Binding(
                        get: { player.stageRenderProfile },
                        set: { newVal in
                            player.setStageRenderProfile(newVal)
                        }
                    )) {
                        ForEach(StageRenderProfile.allCases) { profile in
                            Text(profile.label).tag(profile)
                        }
                    }

                    Toggle("看歌词时屏幕常亮", isOn: Binding(
                        get: { player.keepScreenAwakeOnLyrics },
                        set: { newVal in
                            player.setKeepScreenAwakeOnLyrics(newVal)
                        }
                    ))

                    Picker("触感反馈", selection: Binding(
                        get: { HapticsManager.shared.mode },
                        set: { newMode in
                            HapticsManager.shared.mode = newMode
                            if newMode != .off {
                                HapticsManager.shared.toggleSwitch()
                            }
                        }
                    )) {
                        ForEach(HapticFeedbackMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                } header: {
                    Text("体验与性能")
                } footer: {
                    Text("\(player.stageRendererBackend.summary)\n\(player.stageRenderProfile.summary)\n\(HapticsManager.shared.mode.summary)\n看歌词常亮仅修改系统防息屏标志（零额外发热）；暂停、切回封面或收起后自动恢复息屏。")
                }

                // 2. 音源、地区与歌词策略
                Section {
                    Picker("搜词引擎模式", selection: Binding(
                        get: { player.lyricEngineMode },
                        set: { newVal in
                            player.setLyricEngineMode(newVal)
                        }
                    )) {
                        ForEach(LyricEngineMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }

                    if player.bridgeOnline {
                        Picker("电脑端默认播放模式", selection: Binding(
                            get: { player.bridgeSettings.activeBackend },
                            set: { newVal in
                                player.bridgeSettings.activeBackend = newVal
                                Task { await player.updateBridgeSettings(["activeBackend": newVal.rawValue]) }
                            }
                        )) {
                            ForEach(MusicBackend.allCases) { b in
                                Text(b.displayName).tag(b)
                            }
                        }
                    }

                    Picker("Apple Music 账号地区", selection: Binding(
                        get: { player.bridgeSettings.storefront },
                        set: { newVal in
                            player.bridgeSettings.storefront = newVal
                            player.saveLocalLyricPreferences()
                            Task { await player.updateBridgeSettings(["storefront": newVal.rawValue]) }
                        }
                    )) {
                        ForEach(StorefrontCode.allCases) { sf in
                            Text(sf.label).tag(sf)
                        }
                    }

                    Picker("默认逐字词源", selection: Binding(
                        get: { player.bridgeSettings.lyricSourcePref },
                        set: { newVal in
                            player.bridgeSettings.lyricSourcePref = newVal
                            player.saveLocalLyricPreferences()
                            Task { await player.updateBridgeSettings(["lyricSourcePref": newVal.rawValue]) }
                        }
                    )) {
                        ForEach(LyricSourcePref.allCases) { pref in
                            Text(pref.label).tag(pref)
                        }
                    }

                    Toggle("自动跨源补全中文翻译", isOn: Binding(
                        get: { player.bridgeSettings.autoBackfillTranslation },
                        set: { newVal in
                            player.bridgeSettings.autoBackfillTranslation = newVal
                            player.saveLocalLyricPreferences()
                            Task { await player.updateBridgeSettings(["autoBackfillTranslation": newVal]) }
                        }
                    ))

                    Picker("网易云首选音质", selection: Binding(
                        get: { player.bridgeSettings.neteaseQuality },
                        set: { newVal in
                            player.bridgeSettings.neteaseQuality = newVal
                            player.saveLocalLyricPreferences()
                            Task { await player.updateBridgeSettings(["neteaseQuality": newVal.rawValue]) }
                        }
                    )) {
                        ForEach(NetEaseQuality.allCases) { q in
                            Text(q.label).tag(q)
                        }
                    }

                    Picker("QQ 音乐首选音质", selection: Binding(
                        get: { player.bridgeSettings.qqQuality },
                        set: { newVal in
                            player.bridgeSettings.qqQuality = newVal
                            player.saveLocalLyricPreferences()
                            Task { await player.updateBridgeSettings(["qqQuality": newVal.rawValue]) }
                        }
                    )) {
                        ForEach(QQQuality.allCases) { q in
                            Text(q.label).tag(q)
                        }
                    }

                    Picker("酷狗概念版首选音质", selection: Binding(
                        get: { player.kugouQuality },
                        set: { newVal in
                            player.kugouQuality = newVal
                            player.saveLocalLyricPreferences()
                        }
                    )) {
                        ForEach(KugouQuality.allCases) { q in
                            Text(q.label).tag(q)
                        }
                    }

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("原生歌词本地缓存")
                                .font(.subheadline)
                            Text(nativeCacheSummary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        GlassCapsuleActionButton(title: "清理缓存", systemImage: "trash", foreground: .red) {
                            Task {
                                await NativeLyricsService.shared.clearDiskCache(includeIndexes: false)
                                await refreshNativeCacheStats()
                                alertMessage = "已清空本地歌词缓存（保留 TTML 词库索引以省流量）"
                            }
                        }
                    }
                } header: {
                    Text("播放源与多源歌词 v5")
                } footer: {
                    Text("手机内置纯 Swift 原生多源搜词引擎（TTML 精校 / QQ QRC / 酷狗 KRC / 网易云 YRC / 汽水 / LRCLIB + 跨源中文翻译），出门不连电脑也能直接匹配逐字歌词。")
                }

                // 3. 系统 Apple Music 资料库与网易云 / QQ / 酷狗账号登录
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(player.appleMusicLibraryAuth.isAuthorized ? "已授权系统音乐资料库" : "未授权")
                                .font(.headline)
                            Text(appleMusicLibraryStatusSummary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if player.appleMusicLibraryAuth.isAuthorized {
                            GlassCapsuleActionButton(title: "立即同步", systemImage: "arrow.clockwise") {
                                Task {
                                    await player.mirrorStore.refresh(platform: .appleMusic, force: true)
                                    let count = player.mirrorStore.snapshot(for: .appleMusic)?.likedTracks.count ?? 0
                                    alertMessage = "已同步 Apple Music 资料库（\(count) 首曲目）"
                                }
                            }
                        } else if player.appleMusicLibraryAuth == .denied || player.appleMusicLibraryAuth == .restricted {
                            GlassCapsuleActionButton(title: "前往设置", systemImage: "gearshape") {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    UIApplication.shared.open(url)
                                }
                            }
                        } else {
                            GlassCapsuleActionButton(title: "立即授权", systemImage: "music.quarternote.3", tint: Color(hex: "#FA243C"), prominent: true) {
                                Task {
                                    let state = await player.requestAppleMusicLibraryAccess()
                                    if state.isAuthorized {
                                        let count = player.mirrorStore.snapshot(for: .appleMusic)?.likedTracks.count ?? 0
                                        alertMessage = "Apple Music 资料库授权成功，已同步 \(count) 首曲目"
                                    } else if state == .denied || state == .restricted {
                                        alertMessage = "未获得媒体资料库权限，可在系统设置 → Glow Music 中手动开启"
                                    }
                                }
                            }
                        }
                    }
                } header: {
                    Text("Apple Music 资料库")
                } footer: {
                    Text("通过系统 MediaPlayer 读取「音乐」App 里的喜爱歌曲与歌单（单向只读同步），点击曲目直接原生无损播放。")
                }

                Section("网易云音乐账号") {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(player.accounts.netease.loggedIn ? player.accounts.netease.nickname : "未登录")
                                .font(.headline)
                            Text(player.accounts.netease.loggedIn ? player.accounts.netease.vipLabel : player.accounts.netease.message)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        GlassEffectContainer(spacing: 8) {
                            HStack(spacing: 8) {
                                GlassCapsuleActionButton(title: "扫码登录", systemImage: "qrcode") {
                                    startNeteaseQRLogin()
                                }
                                if player.accounts.netease.loggedIn {
                                    GlassCapsuleActionButton(title: "退出", foreground: .red) {
                                        Task {
                                            await player.logoutNetease()
                                            alertMessage = "已退出网易云音乐账号"
                                        }
                                    }
                                }
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        TextField("粘贴 MUSIC_U Cookie", text: $neteaseCookieInput)
                            .textFieldStyle(.roundedBorder)
                            .textInputAutocapitalization(.never)
                        GlassCapsuleActionButton(title: "绑定") {
                            let c = neteaseCookieInput
                            Task {
                                let info = await player.saveNeteaseCookie(c)
                                neteaseCookieInput = ""
                                alertMessage = info.loggedIn ? "网易云登录成功：\(info.nickname)（\(info.vipLabel)）" : info.message
                            }
                        }
                    }

                    if player.accounts.netease.loggedIn {
                        Toggle("点喜欢自动同步到网易云音乐", isOn: Binding(
                            get: { player.favoriteCoordinator.isSyncEnabled(for: .netease) },
                            set: { player.favoriteCoordinator.setSyncEnabled($0, for: .netease) }
                        ))
                    }
                }

                Section("QQ 音乐账号") {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(player.accounts.qq.loggedIn ? player.accounts.qq.nickname : "未登录")
                                .font(.headline)
                            Text(player.accounts.qq.message)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if player.accounts.qq.loggedIn {
                            GlassCapsuleActionButton(title: "退出", foreground: .red) {
                                Task {
                                    await player.logoutQq()
                                    alertMessage = "已退出 QQ 音乐账号"
                                }
                            }
                        }
                    }

                    GlassEffectContainer(spacing: 10) {
                        HStack(spacing: 10) {
                            GlassCapsuleActionButton(title: "手机 QQ 扫码", systemImage: "qrcode", fullWidth: true) {
                                startQqQRLogin(mode: "qq")
                            }
                            GlassCapsuleActionButton(title: "微信扫码", systemImage: "qrcode.viewfinder", fullWidth: true) {
                                startQqQRLogin(mode: "wx")
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        TextField("粘贴 QQ 音乐 Cookie（需含 qm_keyst）", text: $qqCookieInput)
                            .textFieldStyle(.roundedBorder)
                            .textInputAutocapitalization(.never)
                        GlassCapsuleActionButton(title: "绑定") {
                            let c = qqCookieInput
                            Task {
                                let info = await player.saveQqCookie(c)
                                qqCookieInput = ""
                                alertMessage = info.loggedIn ? "QQ 音乐登录成功：\(info.nickname)" : info.message
                            }
                        }
                    }

                    if player.accounts.qq.loggedIn {
                        Toggle("点喜欢自动同步到 QQ 音乐", isOn: Binding(
                            get: { player.favoriteCoordinator.isSyncEnabled(for: .qq) },
                            set: { player.favoriteCoordinator.setSyncEnabled($0, for: .qq) }
                        ))
                    }
                }

                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(player.accounts.kugou.loggedIn ? player.accounts.kugou.nickname : "未登录")
                                .font(.headline)
                            Text(player.accounts.kugou.loggedIn ? player.accounts.kugou.vipLabel : player.accounts.kugou.message)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        GlassEffectContainer(spacing: 8) {
                            HStack(spacing: 8) {
                                GlassCapsuleActionButton(title: "扫码登录", systemImage: "qrcode") {
                                    startKugouQRLogin()
                                }
                                if player.accounts.kugou.loggedIn {
                                    GlassCapsuleActionButton(title: "退出", foreground: .red) {
                                        Task {
                                            await player.logoutKugou()
                                            alertMessage = "已退出酷狗概念版账号"
                                        }
                                    }
                                }
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        TextField("粘贴 token=...; userid=...", text: $kugouCredInput)
                            .textFieldStyle(.roundedBorder)
                            .textInputAutocapitalization(.never)
                        GlassCapsuleActionButton(title: "绑定") {
                            let c = kugouCredInput
                            Task {
                                let info = await player.saveKugouCredentials(c)
                                kugouCredInput = ""
                                alertMessage = info.loggedIn ? "酷狗概念版登录成功：\(info.nickname)" : info.message
                            }
                        }
                    }

                    if player.accounts.kugou.loggedIn {
                        Toggle("点喜欢自动同步到酷狗概念版", isOn: Binding(
                            get: { player.favoriteCoordinator.isSyncEnabled(for: .kugou) },
                            set: { player.favoriteCoordinator.setSyncEnabled($0, for: .kugou) }
                        ))
                    }
                } header: {
                    Text("酷狗概念版账号")
                } footer: {
                    Text("扫码登录酷狗概念版后，搜索与跨平台兜底将自动支持酷狗无损 / 高品直连音源，并可在资料库中直接播放「我喜欢」与同步红心。")
                }

                // 4. 资料库与手动长音特效 JSON 迁移
                Section("个人资料库与手动特效备份 (Win / Mac / iOS 互通)") {
                    GlassEffectContainer(spacing: 10) {
                        HStack(spacing: 10) {
                            GlassCapsuleActionButton(title: "导入收藏备份", systemImage: "square.and.arrow.down", fullWidth: true) {
                                showLibraryImport = true
                            }
                            GlassCapsuleActionButton(title: "导出收藏备份", systemImage: "square.and.arrow.up", fullWidth: true) {
                                if let data = try? library.exportBackupData() {
                                    libraryExportDoc = LibraryJSONDocument(data: data)
                                    showLibraryExport = true
                                }
                            }
                        }
                    }

                    GlassCapsuleActionButton(
                        title: "导入 Windows 手动歌词特效备份 (.json)",
                        systemImage: "sparkles",
                        fullWidth: true
                    ) {
                        showManualGlowImport = true
                    }

                    Text("当前本地独立资料库：\(library.favorites.count) 首收藏、\(library.recent.count) 条播放记录；手动特效曲目：\(player.manualGlowBackup.count) 首。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let alertMessage {
                    Section {
                        Label(alertMessage, systemImage: "info.circle.fill")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        cancelQR()
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                    }
                    .accessibilityLabel("关闭")
                }
            }
            .onAppear {
                bridgeInput = player.bridgeBaseURL
                Task { await refreshNativeCacheStats() }
            }
            .onDisappear {
                cancelQR()
            }
            .fileImporter(isPresented: $showLibraryImport, allowedContentTypes: [.json]) { result in
                if case .success(let url) = result {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url),
                       let stats = try? library.importBackupData(data, replace: false) {
                        alertMessage = "导入成功：新增 \(stats.addedFavorites) 首收藏，\(stats.addedRecent) 条历史"
                    } else {
                        alertMessage = "导入失败：JSON 格式不匹配"
                    }
                }
            }
            .fileExporter(
                isPresented: $showLibraryExport,
                document: libraryExportDoc,
                contentType: .json,
                defaultFilename: "am-lyric-library-backup"
            ) { result in
                if case .success = result {
                    alertMessage = "资料库备份导出成功"
                }
            }
            .fileImporter(isPresented: $showManualGlowImport, allowedContentTypes: [.json]) { result in
                if case .success(let url) = result {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url),
                       let added = try? player.importManualGlowJSON(data) {
                        alertMessage = "已导入 \(added) 条手动长音光效标记并推送至歌词引擎"
                    } else {
                        alertMessage = "手动特效备份 JSON 解析失败"
                    }
                }
            }
            .sheet(isPresented: $showQRSheet, onDismiss: {
                cancelQR()
            }) {
                qrLoginSheetContent
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .onDisappear {
                cancelQR()
            }
        }
    }

    private var qrLoginSheetContent: some View {
        NavigationStack {
            VStack(spacing: 18) {
                if let img = qrImage {
                    Image(uiImage: img)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 210, height: 210)
                        .padding(12)
                        .background(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .fill(Color.white)
                                .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
                        )
                } else {
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.large)
                        Text("正在向官方服务器获取二维码...")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(width: 210, height: 210)
                }

                Text(qrStatusText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)

                if let qrSavedHint {
                    Text(qrSavedHint)
                        .font(.caption)
                        .foregroundStyle(.green)
                }

                if let img = qrImage {
                    GlassEffectContainer(spacing: 10) {
                        HStack(spacing: 10) {
                            GlassCapsuleActionButton(title: "保存二维码到相册", systemImage: "square.and.arrow.down", tint: .accentColor, prominent: true) {
                                UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
                                qrSavedHint = "已保存到相册，可去对应 App 点「扫一扫 → 相册」扫码"
                            }
                            if let rawUrl = qrRawUrl, !rawUrl.isEmpty {
                                GlassCapsuleActionButton(title: "复制链接", systemImage: "doc.on.doc") {
                                    UIPasteboard.general.string = rawUrl
                                    qrSavedHint = "登录链接已复制"
                                }
                            }
                        }
                    }
                }

                Spacer()
            }
            .padding(.top, 20)
            .navigationTitle(qrTitle.isEmpty ? "扫码登录" : qrTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showQRSheet = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                    }
                    .accessibilityLabel("关闭")
                }
            }
        }
    }

    private func refreshNativeCacheStats() async {
        let stats = await NativeLyricsService.shared.cacheStatistics()
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB]
        formatter.countStyle = .file
        let sizeStr = formatter.string(fromByteCount: stats.totalBytes)
        nativeCacheSummary = "已缓存 \(stats.lyricCount) 首歌词 · 共占用 \(sizeStr)"
    }

    private func startNeteaseQRLogin() {
        cancelQR()
        let token = qrSessionToken
        qrTitle = "网易云音乐 App 扫码"
        qrStatusText = "正在生成二维码..."
        qrSavedHint = nil
        qrRawUrl = nil
        showQRSheet = true
        qrPollTask = Task {
            do {
                let start = try await player.startNeteaseQR()
                guard !Task.isCancelled, qrSessionToken == token else { return }
                guard start.ok, let key = start.unikey, let dataUrl = start.qrDataUrl,
                      let img = decodeBase64Image(dataUrl) else {
                    qrStatusText = start.error ?? "生成二维码失败，请检查网络连接"
                    return
                }
                qrImage = img
                qrRawUrl = start.qrUrl
                qrStatusText = start.message ?? "请使用网易云音乐 App 扫描二维码（可保存相册扫码）"
                for _ in 0..<120 {
                    try? await Task.sleep(for: .milliseconds(1500))
                    guard !Task.isCancelled, qrSessionToken == token else { return }
                    // 切到外部 App 从相册扫码时后台网络可能短暂中断，忽略瞬时网络异常继续轮询
                    guard let poll = try? await player.pollNeteaseQR(key: key) else { continue }
                    guard !Task.isCancelled, qrSessionToken == token else { return }
                    qrStatusText = poll.message ?? "等待扫码..."
                    if poll.code == 800 { return }
                    if poll.loggedIn == true {
                        showQRSheet = false
                        alertMessage = "网易云账号扫码登录成功"
                        return
                    }
                }
                if !Task.isCancelled && qrSessionToken == token {
                    qrStatusText = "二维码已超时，请重新生成"
                }
            } catch {
                guard !Task.isCancelled, qrSessionToken == token else { return }
                qrStatusText = "获取二维码失败：\(error.localizedDescription)"
            }
        }
    }

    private func startQqQRLogin(mode: String) {
        cancelQR()
        let token = qrSessionToken
        qrTitle = mode == "wx" ? "微信扫码登录 QQ 音乐" : "手机 QQ 扫码登录 QQ 音乐"
        qrStatusText = "正在生成二维码..."
        qrSavedHint = nil
        qrRawUrl = nil
        showQRSheet = true
        qrPollTask = Task {
            do {
                let start = try await player.startQqQR(mode: mode)
                guard !Task.isCancelled, qrSessionToken == token else { return }
                guard start.ok, let key = start.key, let dataUrl = start.qrDataUrl,
                      let img = decodeBase64Image(dataUrl) else {
                    qrStatusText = start.error ?? "生成二维码失败，请检查网络连接"
                    return
                }
                qrImage = img
                qrStatusText = start.message ?? (mode == "wx" ? "请用微信扫描二维码" : "请用手机 QQ 扫描二维码")
                for _ in 0..<120 {
                    try? await Task.sleep(for: .milliseconds(1500))
                    guard !Task.isCancelled, qrSessionToken == token else { return }
                    guard let poll = try? await player.pollQqQR(key: key) else { continue }
                    guard !Task.isCancelled, qrSessionToken == token else { return }
                    qrStatusText = poll.message ?? "等待确认..."
                    if poll.code == 800 { return }
                    if poll.loggedIn == true {
                        showQRSheet = false
                        alertMessage = "QQ 音乐账号扫码登录成功"
                        return
                    }
                }
                if !Task.isCancelled && qrSessionToken == token {
                    qrStatusText = "二维码已超时，请重新生成"
                }
            } catch {
                guard !Task.isCancelled, qrSessionToken == token else { return }
                qrStatusText = "获取二维码失败：\(error.localizedDescription)"
            }
        }
    }

    private func startKugouQRLogin() {
        cancelQR()
        let token = qrSessionToken
        qrTitle = "酷狗概念版 App 扫码"
        qrStatusText = "正在生成酷狗概念版二维码..."
        qrSavedHint = nil
        qrRawUrl = nil
        showQRSheet = true
        qrPollTask = Task {
            do {
                let start = try await player.startKugouQR()
                guard !Task.isCancelled, qrSessionToken == token else { return }
                guard start.ok, let key = start.key, let dataUrl = start.qrDataUrl,
                      let img = decodeBase64Image(dataUrl) else {
                    qrStatusText = start.error ?? "生成二维码失败，请检查网络连接"
                    return
                }
                qrImage = img
                qrRawUrl = start.qrUrl
                qrStatusText = start.message ?? "请使用「酷狗概念版」App 扫一扫登录"
                for _ in 0..<120 {
                    try? await Task.sleep(for: .milliseconds(1500))
                    guard !Task.isCancelled, qrSessionToken == token else { return }
                    guard let poll = try? await player.pollKugouQR(key: key) else { continue }
                    guard !Task.isCancelled, qrSessionToken == token else { return }
                    qrStatusText = poll.message ?? "等待酷狗概念版扫码..."
                    if poll.code == 800 { return }
                    if poll.loggedIn == true {
                        showQRSheet = false
                        alertMessage = "酷狗概念版扫码登录成功"
                        return
                    }
                }
                if !Task.isCancelled && qrSessionToken == token {
                    qrStatusText = "二维码已超时，请重新生成"
                }
            } catch {
                guard !Task.isCancelled, qrSessionToken == token else { return }
                qrStatusText = "获取二维码失败：\(error.localizedDescription)"
            }
        }
    }

    private func cancelQR() {
        qrSessionToken &+= 1
        qrPollTask?.cancel()
        qrPollTask = nil
        qrImage = nil
        qrRawUrl = nil
        qrSavedHint = nil
        qrStatusText = ""
    }

    private var appleMusicLibraryStatusSummary: String {
        switch player.appleMusicLibraryAuth {
        case .authorized:
            let snap = player.mirrorStore.snapshot(for: .appleMusic)
            let songCount = snap?.likedTracks.count ?? 0
            let plCount = (snap?.createdPlaylists.count ?? 0) + (snap?.collectedPlaylists.count ?? 0)
            if snap != nil {
                return "已同步 \(songCount) 首歌曲 · \(plCount) 个歌单（单向只读）"
            }
            return "已授权 · 点击立即同步系统喜爱歌曲与歌单"
        case .notDetermined:
            return "授权后即可在「平台收藏」与「平台歌单」浏览并播放 Apple Music 曲库"
        case .denied, .restricted:
            return "未开启权限，请在系统设置 → Glow Music 允许访问「媒体与 Apple Music」"
        case .unavailable:
            return "当前环境不支持读取系统音乐资料库"
        }
    }

    private func decodeBase64Image(_ dataUrl: String) -> UIImage? {
        guard let comma = dataUrl.firstIndex(of: ",") else { return nil }
        let b64 = String(dataUrl[dataUrl.index(after: comma)...])
        guard let data = Data(base64Encoded: b64) else { return nil }
        return UIImage(data: data)
    }
}
