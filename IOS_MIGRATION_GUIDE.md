# Apple Music Next-Gen Lyric Studio — Mac 迁移 & iOS 26 原生 Liquid Glass 交接指南

> **文档版本**：2026-12 里程碑交接版（对应 Windows 桌面播放器 + macOS 兼容 + WebGL2 逐字歌词引擎完整版）  
> **配套文档**：请与仓库根目录的 **`IOS_LYRIC_ENGINE_HANDOFF.md`**（歌词引擎专项交接：含逐字长音视觉规则、对唱/间奏/断词验收用例、手动光效 `localStorage` 导出与最小 TTML 验收文件）一并阅读——两份文档互补，零重叠、零遗漏。  
> **目标读者**：项目作者本人（Mac + Xcode 26 + iPhone 自签/续签环境）及 Mac 端接手开发的 AI 助手（Antigravity / Codex / Claude）。  
> **核心目标**：
> 1. 将现有项目从 Windows 无痛迁移至 macOS，保留全部个人收藏与播放记录，并直接联动 macOS 原生 `Music.app`。
> 2. 基于现有 **WebGL2 逐字歌词内核 + 多源歌词 v5 + 多平台音源架构**，在 Mac 上使用 **Xcode 26 + SwiftUI** 构建具备真正 **iOS 26 原生 Liquid Glass（`.glassEffect()` / `GlassEffectContainer`）** 质感的自用 iOS App。

---

## 1. 项目全景与当前里程碑状态

本项目是一个个人自用的 **Apple Music 风格桌面音乐播放器 + 次世代 GPU 逐字歌词渲染引擎**。截至本次交接提交，以下能力均已完成并通过构建/实机验证：

| 模块 | 当前状态 | 核心说明 |
| :--- | :---: | :--- |
| **WebGL2 逐字歌词与物理引擎** | ✅ 已完成 | 单次 Instanced GPU 字形图集、4 级预烘焙 DOF 景深模糊、Dual-Kawase 4 层光学辉光（R=面纱/G=透镜双通道）、6 色暗丝绒流体背景、240Hz 半隐式欧拉级联弹簧滚动、中英文动态长音识别与手动光效标注 |
| **桌面播放器 UI Shell** | ✅ 已完成 | 左侧可折叠导航栏、主页/新发现/资料库/歌单详情/设置页、顶部最佳结果卡 + 全宽单列搜索表、悬浮液态玻璃 `MiniPlayerPill`、全屏双栏/竖屏流畅手势展开与下拉收起、待播队列抽屉、引擎调参抽屉 |
| **多源逐字歌词引擎 v5** | ✅ 已完成 | 瀑布流择优：`TTML 精校 (LunaBeat / Zennmn / AMLL DB) → QQ QRC → 酷狗 KRC → 网易云 YRC → 汽水 → LRCLIB`，内置 `O(L+T)` 单调时间轴跨源中文翻译自动补全、繁简归一与版本标签防误配 |
| **多平台聚合检索与播控** | ✅ 已完成 | QQ 音乐 + 网易云 + Apple Music 并发聚合搜索；网易云扫码/Cookie 登录；QQ 音乐支持 **手机 QQ 扫码 + 微信扫码 + Cookie**；防盗版/防翻唱跨平台智能替补选源；Range 流媒体代理（防 FLAC 20s 断流） |
| **Apple Music 桌面联动** | ✅ Win + macOS | Windows 端采用 WinRT SMTC + Core Audio + 原生 COM UIA3 (`CUIAutomation8`) 双向控制；macOS 端新增原生 `server/macosMusicWorker.mjs`（`osascript` 联动 `Music.app` 浮点精度进度、播控、音量、随机、循环、喜爱、封面与 `open music://` 跳转） |
| **个人资料库跨设备迁移** | ✅ 已完成 | `server/.library-state.json` 持久化本地收藏与最近播放；设置页内置 **一键导出 `.json` / 一键合并导入 `.json`**（不含任何 Cookie/Token，可安全隔空投送到 Mac / iPhone） |

### 个人环境与账号备忘（重要上下文）
- **Apple Music 账号地区**：美区（`storefront: "us"`），但常听华语歌曲。因此 `server/bridge.mjs` 的 `searchItunesCatalog` 针对中文查询会自动优先在 `hk → tw` 检索官方华语曲目并拿到全球通用的 `trackId`，再将 `music://` 深链重写为用户设置的 `storefront`（如 `/us/`）。
- **个人收藏数据**：当前 Windows 机器的 `server/.library-state.json` 中已保存测试阶段喜欢的曲目与播放历史（Git 已忽略该文件，迁移方式见第 3 节）。
- **协作分工边界（若后续仍与 Codex 协作请遵守）**：
  - **渲染与核心物理层（Codex 主导）**：`src/renderer/*`、`src/core/engine/*`、`src/core/config.ts`、`src/core/lyrics/manualGlow.ts`
  - **播放器外壳与服务端桥接（Antigravity 主导）**：`src/App.tsx`、`src/components/*`（`ControlLab.tsx` 除外）、`src/styles/studio.css`、`src/core/clock.ts`、`src/core/liveSync.ts`、`src/core/musicPlatformApi.ts`、`src/core/colorExtractor.ts`、`server/*`、`start-live.cmd`、`start-mac.command`

---

## 2. 仓库完整目录与核心文件地图

```text
apple-music-lyric-lab/
├── package.json                       # Vite 6.3 + React 19 + TS 5.8 + lucide-react + opencc-js + qrcode
├── vite.config.ts                     # 前端开发服 :5173，/api 反向代理到 http://127.0.0.1:5174
├── start-live.cmd                     # Windows 一键启动（清端口 5173/5174 + 启 bridge + 启 Vite）
├── start-mac.command                  # macOS 一键启动脚本（双击或在终端运行，见第 3 节）
├── IOS_MIGRATION_GUIDE.md             # 本文档
│
├── server/                            # 纯 Node.js ESM 本地桥接服务 (:5174)，零 C++ 原生编译依赖
│   ├── bridge.mjs                     # HTTP/SSE 总网关（路由、跨平台选源、流代理、封面 CORS 代理、跨系统 worker 调度）
│   ├── macosMusicWorker.mjs           # macOS 原生 Music.app 同步与双向控制（osascript，浮点进度 + 封面导出）
│   ├── smtc-worker.ps1                # Windows 原生 WinRT SMTC + CoreAudio + COM UIA3 Worker（仅 win32 启用）
│   ├── lyricsFetcher.mjs              # v5 多源逐字歌词引擎 + 磁盘缓存 (.lyrics-cache/) + 翻译自动补全
│   ├── providers/
│   │   ├── platformProviders.mjs      # QQ QRC / 酷狗 KRC / 网易云 YRC / 汽水 / LRCLIB 抓取与解密
│   │   ├── qqQrc.mjs                  # QQ 音乐 QRC 三重 DES + zlib 解密器
│   │   ├── tcrrryMatch.mjs            # 繁简转换 (opencc-js)、标题归一、版本标签校验、iTunes 查询、候选打分
│   │   └── fallbackParser.mjs         # TTML/YRC/QRC/KRC/LRC 解析与 O(L+T) 单调时间轴翻译对齐
│   ├── neteaseService.mjs             # 网易云 Web/EAPI（扫码登录、Cookie 鉴权、主页/歌单/搜索/流解析/红心同步）
│   ├── qqService.mjs                  # QQ 音乐（手机 QQ 扫码 + 微信扫码 + Cookie 鉴权、主页/歌单/搜索/vkey 流解析）
│   ├── libraryStore.mjs               # 本地收藏/最近播放持久化 + JSON 备份导出与去重合并导入
│   └── settingsStore.mjs              # 应用设置与本机 Cookie 存储 (.app-settings.json，已 gitignore)
│
└── src/                               # 前端 SPA + WebGL2 逐字歌词舞台
    ├── main.tsx / App.tsx             # 顶层状态协调、播放器 Shell ↔ 全屏 Sheet 动画、SSE 订阅、播控路由
    ├── styles/studio.css              # 全局暗色视觉样式、悬浮药丸、双栏布局与响应式排版
    ├── core/
    │   ├── config.ts                  # EngineConfig 全套默认值、暗丝绒预设、buildSwiftMigrationExport() Swift 导出 Schema
    │   ├── clock.ts                   # PlaybackClock：120Hz+ 单调 PLL 锁相环（支持 audio / external / mock 三模式）
    │   ├── liveSync.ts                # SmtcSnapshot 类型契约、SSE 订阅、歌词与控制请求客户端
    │   ├── musicPlatformApi.ts        # 全部 /api/* 强类型封装（账号、目录、搜索、流解析、收藏、备份导出/导入）
    │   ├── colorExtractor.ts          # 封面图 6 色饱和度加权 K-Means 提取 + 暗丝绒色彩分级 + 高光色生成
    │   ├── engine/
    │   │   ├── physics.ts             # CascadeSpringScrollEngine（240Hz Semi-Implicit Euler 弹簧 + 非对称景深曲线）
    │   │   └── longNote.ts            # 中英文动态长音分组、连续膨胀包络、英文词浪、三点阻尼透镜游标
    │   └── lyrics/
    │       ├── types.ts               # LyricTrack / LyricLine / LyricSyllable / ExtractedPalette
    │       ├── parser.ts              # 前端 TTML / YRC / LRC 解析器（供本地拖入歌词与后端响应统一消费）
    │       ├── manualGlow.ts          # 逐词手动指定长音发光标记（localStorage 持久化）
    │       └── mockTracks.ts          # 内置演示曲目与矢量封面生成器
    ├── renderer/
    │   ├── LyricEngineGL.ts           # WebGL2 总渲染管线（排版换行、逐帧动画计算、4-Pass GPU 绘制、点击命中检测）
    │   ├── GlyphAtlasGL.ts            # 动态字形图集 + GPU 预烘焙 4 级 DOF 模糊 Mip (uAtlas0..uAtlas3)
    │   ├── lyricSweep.ts              # 逐字平滑扫光进度与过零时间计算
    │   └── shaders/
    │       ├── fullscreen.vert.glsl   # 全屏三角形顶点着色器
    │       ├── fluid.frag.glsl        # 6 锚点 Lissajous + 2-Octave Simplex 域扭曲暗丝绒流体背景
    │       ├── glyph.vert.glsl        # Instanced 字形顶点着色器（浮像素坐标、扫光距离插值、轮廓扩展 UV）
    │       ├── glyph.frag.glsl        # 4 级 DOF 插值采样、扫光羽化遮罩、双通道发光输出 (R=Veil, G=Lens)
    │       ├── kawaseDown.frag.glsl   # Dual-Kawase 5-tap 下采样
    │       ├── kawaseUp.frag.glsl     # Dual-Kawase 8-tap 帐篷上采样
    │       └── bloomComposite.frag.glsl # 紧/宽双级辉光合成 + 专辑高光染色 + Soft-Knee 压缩 + 边缘遮罩
    └── components/
        ├── PlayerShell.tsx            # 桌面播放器主框架（侧边栏 + 主内容区 + MiniPlayerPill）
        ├── CatalogBrowser.tsx         # 主页、新发现、资料库、歌单详情、Top Result + 单列搜索结果页
        ├── MiniPlayerPill.tsx         # 底部悬浮液态玻璃播控条（60fps DOM 直刷进度条，零 React 重渲染）
        ├── PhoneStage.tsx             # 承载 WebGL2 Canvas 的双栏/竖屏/实验室舞台容器 + 手势下滑关闭
        ├── GlassControls.tsx          # 全屏歌词页左侧专辑信息、进度条、播控按钮、音质/歌词源切换条
        ├── QueueDrawer.tsx            # 右侧滑出待播列表与最近播放抽屉
        ├── ControlLab.tsx             # 物理/辉光/背景/长音/手动光效实时调参实验室
        └── SettingsView.tsx           # 后端切换、地区、歌词源策略、网易云/QQ(含微信)扫码登录、资料库 JSON 备份导入导出
```

---

## 3. Windows → Mac 无痛迁移全流程

### 3.1 哪些文件走 Git，哪些文件属于本机隐私数据？
`.gitignore` 已严格排除以下本机文件，**绝对不会也不应该上传到 Git**：
- `server/.app-settings.json`：含网易云 / QQ 音乐个人登录 Cookie 与当前地区/音质偏好。
- `server/.library-state.json`：含你测试期间收藏的歌和最近播放记录。
- `server/.lyrics-cache/`：已下载的歌词缓存（Mac 端会自动按需重建）。
- `server/Interop.UIAutomationClient.dll`：Windows 专属 COM UIA3 互操作 DLL。

### 3.2 在 Windows 端导出你的收藏备份（推荐 10 秒完成）
有两种方式把你 Windows 上收藏的 5 首歌 + 58 条历史带到 Mac（以及未来的 iPhone）：
1. **方式 A（推荐，UI 一键导出）**：
   - 打开本软件 → 左侧左下角进入 **设置** → 滚到最底部 **「资料库与收藏备份（Windows / Mac / iOS 迁移）」**。
   - 点击 **「导出备份 (.json)」**，会下载 `am-lyric-library-backup-YYYY-MM-DD.json`。
   - 该文件**不含任何 Cookie 或隐私令牌**，可直接微信文件传输 / AirDrop / iCloud Drive 传到 Mac 和 iPhone。
2. **方式 B（直接拷文件）**：
   - 直接把 Windows 下的 `server/.library-state.json` 复制到 Mac 仓库的同名位置 `server/.library-state.json` 即可完全还原。
   - （可选）若不想在 Mac 上重新扫网易云二维码，也可私下拷贝 `server/.app-settings.json` 到 Mac 同路径（勿上传网盘公开链接）。

### 3.3 在 Mac 端一键拉起运行
1. **环境前置**：确保 Mac 已安装 Node.js 20+（推荐 `brew install node`）和 Xcode 26（开发 iOS 用）。
2. **克隆代码并赋予启动脚本权限**：
   ```bash
   git clone <你的仓库地址> apple-music-lyric-lab
   cd apple-music-lyric-lab
   npm install
   chmod +x start-mac.command
   ```
3. **启动桌面版**：
   - 双击 Finder 里的 `start-mac.command`，或在终端运行 `./start-mac.command`。
   - 终端会清理旧的 `5173`/`5174` 端口，启动 `node server/bridge.mjs`（自动识别 `process.platform === 'darwin'` 并启用 `macosMusicWorker.mjs`），然后打开 `http://localhost:5173/`。
4. **首次授权 macOS Automation 权限**：
   - 在 Mac 上打开自带的 **音乐 (Music.app)** 并播放任意歌曲。
   - 首次触发 `osascript` 时，macOS 会弹窗询问「终端 / Node 想要控制“音乐”」，点击 **允许**（之后可在「系统设置 → 隐私与安全性 → 自动化」确认）。
5. **恢复你的收藏记录**：
   - 打开设置页底部 → 点击 **「导入合并 (.json)」**，选中从 Windows 导出的 `am-lyric-library-backup-*.json`，收藏与历史会无重复自动合并恢复。

### 3.4 macOS 联动 vs Windows 联动技术对比
| 能力 | Windows (`smtc-worker.ps1`) | macOS (`macosMusicWorker.mjs`) |
| :--- | :--- | :--- |
| **进度精度** | WinRT SMTC 经常给整秒，需前端/Worker 做整秒相位校准 | `Music.app` 原生 `player position` 直接返回**亚秒级浮点数**（`isWholeSecond: false`，丝滑度更高！） |
| **播放/暂停/切歌/拖动** | WinRT SMTC + COM UIA3 滑块 | `osascript` 原生 `playpause` / `next track` / `previous track` / `set player position`（**无需保持窗口展开！**） |
| **音量 / 静音 / 随机 / 循环** | CoreAudio + COM UIA3 | `osascript` 原生 `sound volume` / `mute` / `shuffle enabled` / `song repeat` |
| **封面获取** | SMTC 缩略图流 | 优先提取 `raw data of artwork 1 of current track`；云端流媒体若无内嵌图，自动 fallback 到 iTunes Search 500px 封面 |
| **Apple Music 曲目跳转** | `rundll32.exe url.dll,FileProtocolHandler music://...` | `open music://...` |

---

## 4. Node.js Bridge (`:5174`) 后端 API 完整契约

无论是 Mac 端浏览器，还是 **iOS Phase 1 调试期直连局域网 Mac 服务**，或是 **iOS Phase 2 用 Swift 原生重写服务端逻辑**，全部契约均以此表为准：

### 4.1 实时系统播放器同步（SMTC / macOS Music.app）
| 方法 & 路径 | 说明 | 关键参数 / 返回结构 |
| :--- | :--- | :--- |
| `GET /api/health` | 健康检查 | `{ ok, platform, smtcRunning, hasSession, isAppleMusic }` |
| `GET /api/smtc/state` | 拉取当前播放快照（带服务端时间外推） | 返回 `SmtcSnapshot`（见 `src/core/liveSync.ts`） |
| `GET /api/smtc/stream` | **SSE 实时推送流** | `data: <SmtcSnapshot>\n\n`；切歌时携带 `coverChanged: true` 与 `coverDataUrl` |
| `POST /api/smtc/control` | 双向播控指令 | Body: `{ action: 'toggle'\|'play'\|'pause'\|'next'\|'prev'\|'seek'\|'volume'\|'mute'\|'shuffle'\|'repeat'\|'favorite', positionSec?, volume?, muted?, shuffle?, repeatMode? }` |
| `POST /api/apple-music/open` | 唤起官方 Apple Music 定位曲目 | Body: `{ url?, trackId?, title, artist?, album?, durationSec?, storefront?, autoPlay? }`；严格校验仅允许 `music.apple.com` 域名 |

### 4.2 多源逐字歌词引擎 v5
| 方法 & 路径 | 说明 | 关键参数 / 返回结构 |
| :--- | :--- | :--- |
| `GET /api/lyrics` | 多源歌词匹配 + 翻译补全 + 缓存 | Query: `title`, `artist`, `album`, `duration`, `source` (`auto\|ttml\|qq\|kugou\|netease\|soda\|lrclib`), `storefront`, `trackId`, `qqSongId`, `backfill` (`1\|0`), `force` (`1\|0`)<br>返回 `AutoLyricsResponse`: `{ found, fromCache, source, sourceId, format: 'ttml'\|'yrc'\|'lrc', syllableSynced, translationBackfilled, instrumental, content, translationLrc, matchedTitle, matchedArtist }` |

> **关键设计细节**：
> - `lyricsFetcher.mjs` 会先对 `artist` 做 `"歌手 — 专辑"` 切分（Windows Apple Music SMTC 常见格式）。
> - `tcrrryMatch.mjs` 强制执行版本标签一致性校验（Live / Remix / Acoustic / 伴奏 / DJ / 纯音乐绝不会错配原版）。
> - 当外语 TTML/QRC/KRC/LRCLIB 缺少中文翻译且 `backfill=1` 时，`fallbackParser.mjs` 会用 `O(L+T)` 单调双指针时间对齐从网易云补全中文翻译并注入结果。

### 4.3 曲库浏览、聚合搜索、流解析与代理
| 方法 & 路径 | 说明 | 关键参数 / 返回结构 |
| :--- | :--- | :--- |
| `GET /api/catalog/home` | 平台主页精选货架 | Query: `backend=netease\|qq` → `{ backend, shelves: CatalogShelf[] }` |
| `GET /api/catalog/playlists` | 已登录用户歌单 | Query: `backend=all\|netease\|qq` → `{ netease: CatalogCard[], qq: CatalogCard[] }` |
| `GET /api/catalog/detail` | 歌单/专辑/榜单曲目详情 | Query: `backend`, `kind`, `id`, `title` → `CatalogDetail` |
| `GET /api/catalog/search` | **全平台并发聚合搜索** | Query: `backend=all\|netease\|qq\|itunes`, `q`, `storefront`<br>`backend=all` 返回交错合并列表 + `byPlatform: { netease, qq, itunes }`，供前端 0ms 切 Tab |
| `GET /api/stream/resolve` | 解析可播放音频流 + 智能跨源替补 | Query: `backend`, `id`, `mediaMid?`, `title`, `artist`, `album`, `duration`, `fallback` (`1\|0`)<br>返回 `{ ok, audioUrl: '/api/stream/audio?...', qualityLabel, bitrateKbps, ext, isTrial, fallbackUsed, resolvedBackend, fallbackReason }` |
| `GET /api/stream/audio` | **HTTP Range 流式代理** | 透传 `Range`、`Referer`、`Cookie`，403/410 自动刷新签名直链一次。<br>**⚠️ 关键避坑**：只对建立连接设 15s 超时，**绝不对响应体流设总超时**，否则 40MB+ 无损 FLAC 会在播放到 20s 时断流卡死！ |
| `GET /api/artwork` | CORS 安全封面代理 | Query: `url`（域名白名单限制在网易云/QQ/Apple CDN），供 WebGL2 Canvas `extractPaletteFromImage()` 像素读取无跨域污染 |

### 4.4 账号、设置与资料库备份
| 方法 & 路径 | 说明 |
| :--- | :--- |
| `GET / POST /api/settings` | 读取/保存公开设置（`activeBackend`, `storefront`, `lyricSourcePref`, `autoBackfillTranslation`, `smtcLyricOffsetSec`, `playbackVolume`, `playbackMuted`, `neteaseQuality`, `qqQuality`） |
| `GET /api/account/status` | 校验并返回网易云与 QQ 音乐登录状态（`?force=1` 强刷） |
| `POST /api/account/netease/qr/start` & `GET .../qr/poll?key=` | 网易云官方 App 扫码登录 |
| `POST /api/account/netease/cookie` & `POST .../logout` | 网易云手动 Cookie 绑定与退出 |
| `POST /api/account/qq/qr/start` (`{ mode: 'qq'\|'wx' }`) & `GET .../qr/poll?key=` | **QQ 音乐双通道扫码登录**（手机 QQ `ptlogin2` + 微信 `open.weixin.qq.com` `wx48db31d50e334801`） |
| `POST /api/account/qq/cookie` & `POST .../logout` | QQ 音乐手动 Cookie 绑定与退出 |
| `GET /api/library/state` | 获取本地收藏、最近播放及网易云云端红心 ID 集合 |
| `POST /api/library/favorite` & `POST /api/library/recent` | 切换收藏（网易云自动同步云端红心，SMTC/Mac 同步 Apple Music 喜爱）与记录最近播放 |
| `GET /api/library/export` | 导出 `{ version: 1, app, exportedAt, favorites, recent }` 备份 JSON（加 `?download=1` 附带附件头） |
| `POST /api/library/import` | 导入备份 JSON，支持 `mode: 'merge' \| 'replace'`，按 `key` / `id` / 规范化 `title\|artist` 自动去重（支持最大 4MB Body） |

---

## 5. WebGL2 逐字歌词内核与物理引擎深度拆解（附 Metal 对照）

本项目的灵魂在于 `src/renderer/` 与 `src/core/engine/` 共同组成的逐字渲染管线。`src/core/config.ts` 中已预置了 `buildSwiftMigrationExport(config)`（Schema: `apple-music-lyric-engine/v2.1-silk-wave`），可直接导出 1:1 对应的 SwiftUI + Metal 参数 JSON。

### 5.1 4-Pass GPU 渲染管线全景

```text
┌─────────────────────────────────────────────────────────────────────────┐
│ Pass 1: Dark-Velvet Fluid Background (fluid.frag.glsl)                  │
│   输入: uTime, uResolution, uColors[6], uScrimStrength, uBgSaturation,  │
│         uBgContrast                                                     │
│   算法: 2-Octave 2D Simplex 域扭曲 + 6 Lissajous 漂移锚点线性混合         │
│         + 暗丝绒暗角 + 软肩亮度限制 + 1.5 LSB 三角抖动去 8-bit 色彩断层    │
└─────────────────────────────────────────────────────────────────────────┘
                                    ↓
┌─────────────────────────────────────────────────────────────────────────┐
│ Pass 2: Emissive Pass → Offscreen FBO (glyph.vert + glyph.frag, flag=1) │
│   仅绘制触发了长音/手动光效的字形，输出双通道发光能量：                     │
│     R = Veil（柔和底纱光晕）  G = Lens（聚焦透镜光束）                     │
│   ↓ 4 级 Dual-Kawase 模糊金字塔 (kawaseDown.frag + kawaseUp.frag)       │
│     生成 uBloomTight (较紧光晕) 与 uBloomWide (广域漫反射)                │
└─────────────────────────────────────────────────────────────────────────┘
                                    ↓
┌─────────────────────────────────────────────────────────────────────────┐
│ Pass 3: Additive Bloom Composite (bloomComposite.frag.glsl)             │
│   混合模式: GL_ONE, GL_ONE（加法叠加到主帧缓冲）                           │
│   energy = (tight.r*0.82 + wide.r*0.42 + tight.g*0.93 + wide.g*0.07)    │
│            * uIntensity * topFade * botFade                             │
│   soft   = 1.0 - exp(-energy * tint * 1.4)  // 软肩高光防过曝            │
└─────────────────────────────────────────────────────────────────────────┘
                                    ↓
┌─────────────────────────────────────────────────────────────────────────┐
│ Pass 4: Crisp + DOF Instanced Glyphs (glyph.vert + glyph.frag, flag=0)  │
│   混合模式: Premultiplied Alpha (GL_ONE, GL_ONE_MINUS_SRC_ALPHA)        │
│   一次 Instanced Draw 绘制整屏可见歌词 + 翻译：                           │
│     - 4 张 GPU 预烘焙模糊图集 uAtlas0..uAtlas3 连续三线性插值实现零开销景深  │
│     - 逐像素平滑扫光: wipe = 1 - smoothstep(-feather, feather, dist)     │
│     - 轮廓微膨胀采样 (vContourUv) 模拟长音字重微增                       │
│     - 上下边缘渐隐遮罩 uEdgeMask                                         │
└─────────────────────────────────────────────────────────────────────────┘
```

### 5.2 Per-Instance GPU 顶点布局（`glyph.vert.glsl` → Metal `struct GlyphInstance`）
如果要迁移到 Metal，单字实例缓冲区完全可以 1:1 映射为 64 字节对齐的 `SIMD4<Float>` 结构：

```swift
// Metal / Swift 1:1 对应 src/renderer/shaders/glyph.vert.glsl
struct GlyphInstance {
    var rect: SIMD4<Float>   // (x, y, w, h) 逻辑浮点 pt（绝不取整，杜绝 120Hz 亚像素抖动）
    var uvRect: SIMD4<Float> // (u0, v0, u1, v1) 图集 UV 矩形
    var anim: SIMD4<Float>   // (sweepEnabled, baseAlpha, highlightAlpha, dofLevel[0..3])
    var sweep: SIMD4<Float>  // (distLeft, distRight, featherRadius, flags + halfContourPx)
}
```

### 5.3 核心算法迁移要点
1. **120Hz 单调锁相时钟（`src/core/clock.ts`）**：
   - 无论外部音源来自 Windows SMTC、macOS `Music.app` 还是 iOS `MPMusicPlayerController.systemMusicPlayer`，都不要直接用轮询时间戳硬赋给渲染器！
   - 保持 `PlaybackClock` 的 **严格单调 PLL 速率微调策略**：误差在 `±0.025s..1.85s` 内仅用 `[0.84x .. 1.22x]` 变速平滑追赶，**绝不向后跳帧**（杜绝逐字扫光抽搐）；超过 `1.85s` 才判定为用户真实拖动并立即硬跳转；用户主动 Seek 后开启 `2.2s` 乐观 Seek Guard 屏蔽滞后旧快照。
2. **240Hz 级联弹簧滚动与非对称景深（`src/core/engine/physics.ts`）**：
   - 默认参数：`springStiffness = 175`、`springDamping = 26.2`（阻尼比 $\zeta \approx 0.99$ 临界阻尼零回弹）、`lineCascadeDelayMs = 22`、`anchorViewportYRatio = 0.25`。
   - 半隐式欧拉固定子步长 `<= 1/240s`；未唱行（`UPCOMING_LYRIC_FOCUS`）保持较高可读性，已唱行（`SUNG_LYRIC_FOCUS`）更快柔和溶入散景。
3. **中英文长音物理模型（`src/core/engine/longNote.ts`）**：
   - 中文动态阈值：$T_{\min}(N) = T_{\text{base}} + (N - 1) \cdot T_{\text{step}}$（默认 `1.20s + (N-1) * 0.60s`，短语上限 6 字防整行滥亮）。
   - 英文独立词阈值：`enWordDurationSec = 1.0s`（上限 7 字符），走 `sampleEnglishLongNoteWave` 行进词浪模型（带前导 `leadSec = 0.14s`、尾波衰减与临界阻尼释放）。
   - 长音发光聚焦游标：`buildLongNoteLensPath` 生成单调三次样条，`sampleDampedLensCursor` 用三点高斯求积逼近临界阻尼脉冲响应，无状态可任意 Seek 复现。
4. **6 色封面调色板提取（`src/core/colorExtractor.ts`）**：
   - 对封面下采样后做确定性饱和度加权 K-Means 聚类，再经 `gradeVelvetColor` 压缩过高饱和度与亮度（`minL=0.12, maxL=0.40, maxS=0.58`），保证亮色封面也不会把白色歌词冲淡；同时生成 `highlightColor` 用于 Bloom 染色。

---

## 6. iOS 26 原生 Liquid Glass App 架构蓝图（Xcode 26 + SwiftUI）

既然你已有 **Mac + iPhone 续签工具**，最推荐采用 **「两阶段演进路线」**：先在 1–2 周内做出完整可用、质感拉满的 iOS 26 原生 Liquid Glass App（Phase 1），后续再按需把 WebGL2 歌词画布升级为纯 Metal（Phase 2）。

### 6.1 Phase 1（推荐首发）：SwiftUI iOS 26 Liquid Glass 原生壳 + 透明 `WKWebView` 歌词舞台

```text
┌─────────────────────────────────────────────────────────────┐
│                   iOS 26 SwiftUI Native App                 │
│  ┌───────────────────────────────────────────────────────┐  │
│  │  原生 SwiftUI Liquid Glass 界面层                      │  │
│  │  • 原生悬浮 TabBar (主页 / 新发现 / 搜索 / 资料库)       │  │
│  │  • 底部悬浮 MiniPlayerPill (.glassEffect + morphing)   │  │
│  │  • 全屏 Now Playing Sheet (原生液态玻璃按钮 / 滑块 / 队列)│  │
│  │  • 设置页 (账号登录 / 音质 / 歌词源 / JSON 备份导入)     │  │
│  └──────────────────────────┬────────────────────────────┘  │
│                             │ 展开全屏歌词时底层承载          │
│  ┌──────────────────────────▼────────────────────────────┐  │
│  │  LyricStageWebView (全屏 WKWebView, 120Hz WebGL2)      │  │
│  │  直接复用本项目 Vite 打包后的纯歌词舞台 bundle           │  │
│  │  • Fluid 暗丝绒流体背景 + 逐字扫光 + 长音光晕 + 景深     │  │
│  │  • 通过 WKScriptMessageHandler 与 Swift 双向通信        │  │
│  │  • 收起歌词页时发 pauseVisual=true → 0% GPU 省电待机    │  │
│  └──────────────────────────┬────────────────────────────┘  │
│                             │                               │
│  ┌──────────────────────────▼────────────────────────────┐  │
│  │  iOS 原生音频与数据引擎层 (Swift)                       │  │
│  │  • SystemAppleMusicBridge (MPMusicPlayerController)   │  │
│  │  • StreamAudioEngine (AVPlayer + AVAudioSession)      │  │
│  │  • LyricsService & CatalogService (直连或原生移植)      │  │
│  │  • LibraryStore (SwiftData / JSON 兼容桌面备份格式)     │  │
│  └───────────────────────────────────────────────────────┘  │
└─────────────────────────────────────────────────────────────┘
```

**为什么 Phase 1 是性价比最高的方案？**
1. **100% 真·iOS 26 原生 Liquid Glass**：TabBar、悬浮迷你播控药丸、展开 Now Playing 的流体形变、播控按钮、音量/进度胶囊、待播队列 Sheet 全部由 SwiftUI iOS 26 原生 API 渲染，拥有系统级的实时背景折射、镜面高光与触控压感形变，这是任何 Web CSS `backdrop-filter` 都无法模拟的。
2. **零妥协保留全部调校好的逐字歌词动效**：iOS Safari / `WKWebView` 完整支持 WebGL2 和 120Hz ProMotion `requestAnimationFrame`，现有 `LyricEngineGL.ts` + 7 个 GLSL Shader 直接复用，连 `ControlLab` 的每一项参数都能无缝生效！
3. **架构彻底解耦**：只要把 `LyricStageView` 抽象成 Swift Protocol（接收时间锚点、曲目歌词、调色板、配置；回传 Seek 和点击事件），Phase 2 换成 `MTKView` + Metal 时，外层所有 SwiftUI Liquid Glass UI 和音频代码**一行都不用改**！

### 6.2 iOS 26 原生 Liquid Glass SwiftUI 组件映射清单

在 Xcode 26（Deployment Target: `iOS 26.0`）中，将现有桌面端组件 1:1 映射为原生 Liquid Glass 组件：

| 原桌面端组件 | iOS 26 原生 SwiftUI 实现方案 | 关键 API / 设计要点 |
| :--- | :--- | :--- |
| 左侧侧边栏 (`PlayerShell`) | 原生 `TabView` + 底部悬浮液态玻璃 TabBar | iOS 26 默认提供悬浮 Liquid Glass TabBar；配合 `.tabBarMinimizeBehavior(.onScrollDown)` 与独立 `Tab(role: .search)` 实现 Apple Music 26 同款滚动收缩与独立搜索玻璃圆钮 |
| 悬浮播控条 (`MiniPlayerPill`) | `.tabViewBottomAccessory` + `GlassEffectContainer` | 直接挂载在 iOS 26 TabBar 上方！用 `.glassEffect(.regular.interactive(), in: .capsule)` 赋予触控按压液态形变，并绑定 `@Namespace` + `.glassEffectID("miniPlayer", in: ns)` |
| 全屏歌词展开/下拉收起 (`PhoneStage`) | `.fullScreenCover` / 自定义 Interactive Transition | 结合 `matchedTransitionSource` / `glassEffectID` 实现从底部胶囊直接流体融合成全屏沉浸页，支持下拉手势实时缩放并透出背后主页 |
| 播放控制按钮 (`GlassControls`) | `GlassEffectContainer(spacing: 16)` 包裹按钮组 | 多个按钮放入同一个 `GlassEffectContainer`，靠近或形态变化时自动呈现 iOS 26 标志性的液态融合（Gooey Glass Morphing）；按钮使用 `.buttonStyle(.glass)` / `.buttonStyle(.glassProminent)` |
| 歌词源切换 / 队列 / 调参抽屉 | `.sheet` + `.presentationDetents([.medium, .large])` | iOS 26 原生 Sheet 自动带 Liquid Glass 材质与弹性阻尼 |
| 背景流体 + 歌词 (`LyricEngineGL`) | 置于 `ZStack` 最底层 `.ignoresSafeArea()` | 让上方所有 SwiftUI 原生 Liquid Glass 控件实时折射底层 6 色流动的暗丝绒流体光影——视觉效果直接对标甚至超越系统自带 Apple Music！ |

#### 示例：iOS 26 Liquid Glass 悬浮播控药丸与控制组骨架（SwiftUI）
```swift
import SwiftUI

struct NowPlayingGlassControls: View {
    @ObservedObject var player: UnifiedPlayerStore
    @Namespace private var glassNS

    var body: some View {
        GlassEffectContainer(spacing: 20) {
            HStack(spacing: 18) {
                Button { player.previousTrack() } label: {
                    Image(systemName: "backward.fill")
                        .font(.title3)
                        .frame(width: 48, height: 48)
                }
                .glassEffect(.regular.interactive(), in: .circle)
                .glassEffectID("prev", in: glassNS)

                Button { player.togglePlayPause() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title2.weight(.semibold))
                        .frame(width: 64, height: 64)
                }
                .glassEffect(.regular.interactive(), in: .circle)
                .glassEffectID("play", in: glassNS)

                Button { player.nextTrack() } label: {
                    Image(systemName: "forward.fill")
                        .font(.title3)
                        .frame(width: 48, height: 48)
                }
                .glassEffect(.regular.interactive(), in: .circle)
                .glassEffectID("next", in: glassNS)
            }
        }
    }
}
```

### 6.3 `WKWebView` ↔ Swift 双向桥接协议规范（Phase 1 核心）

为了在 iOS 端把本项目前端裁剪成**极轻量的纯歌词舞台页面**（推荐新增入口如 `stage-ios.html` + `src/iosStageEntry.tsx`，只挂载 `LyricEngineGL` + `PlaybackClock` + `CascadeSpringScrollEngine` + `colorExtractor`，不渲染桌面端 HTML 控件）：

1. **`WKWebView` 关键配置**：
   - `webView.isOpaque = false`、`webView.backgroundColor = .clear`、`webView.scrollView.isScrollEnabled = false`（滚动手势由 `LyricEngineGL` 内部的 `CascadeSpringScrollEngine` 接管，支持自定义阻尼与点击任意行 Seek）。
   - 使用 `WKURLSchemeHandler`（如 `amstage://app/index.html`）加载打包进 App Bundle 的本地静态资源（`dist-ios/`），避免 `file://` 下的 ES Module / WebGL CORS 限制。
   - **重要**：iOS 端只给 `WKWebView` 传 `window.__AM_STAGE__` 桥接调用，**不要用 `evaluateJavaScript` 每帧推 120 次**！只推送**时间锚点**（切歌、播/停、Seek、每 1.5s 校时一次），由 JS 内的 `PlaybackClock` 120Hz 单调 PLL 自行外推，CPU 占用极低且丝滑无抖动。

2. **Swift → JS 调用接口（`window.__AM_STAGE__`）**：
   ```ts
   interface NativeToStageBridge {
     /** 切歌并加载解析好的歌词与封面（base64 或 amstage:// 代理 URL） */
     loadTrack(payload: {
       id: string;
       title: string;
       artist: string;
       album: string;
       durationSec: number;
       coverDataUrl: string;
       lyricFormat: 'ttml' | 'yrc' | 'lrc';
       lyricContent: string;
       translationLrc?: string;
     }): void;

     /** 同步原生播放时钟锚点（由 JS PlaybackClock.syncExternal 120Hz 平滑外推） */
     syncClock(payload: {
       positionSec: number;
       isPlaying: boolean;
       durationSec: number;
       timelineSeq: number;
       positionCalibrated: boolean; // iOS AVPlayer / MPMusicPlayerController 均为 true
       trackKey: string;
     }): void;

     /** 更新显示配置（翻译开关、歌词偏移、EngineConfig、安全区内边距） */
     updateOptions(payload: {
       showTranslation?: boolean;
       lyricOffsetSec?: number;
       topInsetPx?: number;
       bottomInsetPx?: number;
       config?: Partial<EngineConfig>;
       pausedVisual?: boolean; // App 退后台或收起全屏歌词页时传 true，彻底停掉 rAF 省电
     }): void;
   }
   ```

3. **JS → Swift 消息回传（`window.webkit.messageHandlers.amBridge.postMessage(...)`）**：
   ```ts
   type StageToNativeMessage =
     | { type: 'ready' }
     | { type: 'seek'; positionSec: number }               // 用户点击歌词行跳转
     | { type: 'palette'; highlightHex: string; colors: string[] } // 通知 SwiftUI 主题染色
     | { type: 'browsingChanged'; isBrowsing: boolean }    // 用户正在手动上下滑浏览歌词
     | { type: 'telemetry'; fps: number; drawCalls: number };
   ```

### 6.4 iOS 音频与 Apple Music 集成矩阵（关键！区分自签 vs 付费开发者账号）

> **⚠️ 自签 / 续签软件（SideStore / AltStore / 个人免费 Apple ID）最关键的技术边界**：  
> Apple 的 **`MusicKit` Entitlement（`com.apple.developer.musickit`）** 仅向 **付费 Apple Developer Program（\$99/年）** 开放，免费 Apple ID 自签无法签入 `MusicKit` 权限。  
> **但好消息是**：`MediaPlayer` 框架中的 **`MPMusicPlayerController.systemMusicPlayer`** **完全不需要付费开发者账号**，只需在 `Info.plist` 声明 `NSAppleMusicUsageDescription` 即可使用！

| 能力场景 | 方案 A：免费 Apple ID + 续签软件（零成本，推荐立即起步） | 方案 B：付费开发者账号（\$99/年，终极体验） |
| :--- | :--- | :--- |
| **Apple Music 无损播放联动** | ✅ **`MPMusicPlayerController.systemMusicPlayer`**：实时读取 iPhone 上 Apple Music 正在播的无损曲目（歌名/歌手/专辑/高清封面 `MPMediaItemArtwork`/浮点进度 `currentPlaybackTime`），并支持 App 内直接播放/暂停/切歌/精准 Seek/切换随机与循环！ | ✅ **`MusicKit` (`ApplicationMusicPlayer`)**：完全在 App 内直接播放 Apple Music 无损音频，无需后台开系统音乐 App |
| **Apple Music 资料库曲目点播** | ✅ 用 `MPMediaQuery.songs()` 可直接读取并点播你 iPhone「资料库」里所有已添加的 Apple Music 歌曲，通过 `systemMusicPlayer.setQueue(with:)` 立即无损开播！ | ✅ `MusicLibraryRequest` + `MusicCatalogSearchRequest` 全曲库搜索并 App 内直接点播 |
| **Apple Music 未入库新歌点播** | ✅ 通过 iTunes Search API 搜出曲目 → `UIApplication.shared.open(musicURL)` 跳系统 Apple Music 播放，切回本 App 自动接管逐字歌词；或一键跨源播网易云/QQ 无损 | ✅ 直接 `ApplicationMusicPlayer.shared.queue = [song]` 原地无损开播 |
| **网易云 / QQ 音乐完整内播** | ✅ **原生 `AVPlayer` + `AVAudioSession(.playback)`**：支持 FLAC / 320k MP3 / M4A、后台熄屏连续播放、锁屏封面与进度控制 (`MPNowPlayingInfoCenter` + `MPRemoteCommandCenter`)、AirPlay / 灵动岛实时活动！ | ✅ 同左，完全一致 |

### 6.5 后端服务（歌词 + 网易云/QQ）在 iOS 端的两种落地策略
- **策略 1（联调最快，第 1 天就能跑起来）**：
  - 在 Mac 上运行 `node server/bridge.mjs`（若需手机连接，把 `bridge.mjs` 末尾 `server.listen(PORT, '127.0.0.1')` 改为 `'0.0.0.0'`，仅在家庭局域网或 Tailscale 私网使用）。
  - iOS App 设置页填 Mac 的局域网/Tailscale 地址（如 `http://192.168.1.x:5174`），立刻拥有完整的 v5 多源歌词、网易云/QQ 扫码登录、聚合搜索和 FLAC 流代理！
- **策略 2（完全脱离电脑独立运行，推荐第 2 周移植）**：
  - `server/lyricsFetcher.mjs`、`server/providers/*`、`server/neteaseService.mjs`、`server/qqService.mjs` 全部是标准 HTTPS 请求 + Crypto（AES/DES/MD5/zlib，iOS 原生 `CryptoKit` + `CommonCrypto` + `Compression` 全内置）。
  - 可逐步用纯 Swift `URLSession` + `actor` 移植为 iOS 本地 Service，彻底摆脱电脑依赖，出门在外用 5G 也能听歌 + 看全平台逐字歌词。
  - **注意**：`server/providers/qqQrc.mjs` 的 QRC 解密使用自定义 3DES + zlib 解压，移植到 Swift 时可直接对照 `qqQrc.mjs` 逐函数翻译（代码不到 180 行，无外部依赖）。

### 6.6 `Info.plist` 与后台/权限必备配置
```xml
<!-- 1. 后台音频持续播放（网易云/QQ AVPlayer 锁屏不断流） -->
<key>UIBackgroundModes</key>
<array>
    <string>audio</string>
</array>

<!-- 2. 访问系统 Apple Music 正在播放状态与本地资料库 -->
<key>NSAppleMusicUsageDescription</key>
<string>用于同步当前 Apple Music 播放进度、显示封面并匹配逐字歌词。</string>

<!-- 3. Phase 1 局域网连接 Mac 端 bridge.mjs 联调时（上线/独立版可移除） -->
<key>NSLocalNetworkUsageDescription</key>
<string>用于连接局域网内本机运行的歌词与曲库桥接服务。</string>
<key>NSAppTransportSecurity</key>
<dict>
    <key>NSAllowsLocalNetworking</key>
    <true/>
</dict>
```

### 6.7 Phase 2（未来可选）：纯 Metal 替代 `WKWebView` 路线图
当你想进一步把内存再降 80MB、做到 0 Web 进程启动时，按此顺序迁移 `src/renderer/` 到 Metal：
1. **Fluid Background**：直接将 `fluid.frag.glsl` 翻译为 `FluidBackground.metal`（仅把 `vec2/vec3/vec4` 改为 `float2/float3/float4`，`mix`/`fract`/`mod` 写法微调，代码顶部原注释已标明 `1:1 portable to Metal MSL`）。
2. **Glyph Atlas + 4-Level DOF**：使用 `CoreText`（`CTLineDraw`）渲染高分辨率字形到 `MTLTexture`（`.r8Unorm` / `.rgba8Unorm`），再用 `kawaseDown.metal` + `kawaseUp.metal` 预烘焙 3 级模糊纹理，得到与 `uAtlas0..uAtlas3` 完全等价的 4 张纹理。
3. **Instanced Glyphs + Dual-Kawase Bloom**：直接按第 5.2 节的 `GlyphInstance` 结构用 `drawPrimitives(..., instanceCount:)` 一次提交，合成 `bloomComposite.metal`（`MTLBlendOperation.add`）。
4. **物理与长音引擎**：把 `physics.ts`、`longNote.ts`、`lyricSweep.ts`、`clock.ts` 翻译为纯值类型 Swift（~1100 行代码，无第三方依赖），直接从 `buildSwiftMigrationExport()` 导出的 JSON 读取全部调校常量。

---

## 7. 关键踩坑记录与防回归红线（Lessons Learned）

接手开发的 AI 或开发者请务必保留以下已验证的架构决策，避免重踩旧坑：

1. **流媒体代理绝对不能给响应体加总超时**：
   - `server/bridge.mjs` 的 `/api/stream/audio` 只对连接建立阶段设置 `15s` `AbortController`，收到响应头立刻 `clearTimeout`；否则大体积 FLAC（30–60MB）在下载到第 20 秒时会被杀断，导致 `<audio>` / `AVPlayer` 卡死。
2. **禁止使用非公开 DLL Hook / 进程注入控制官方客户端**：
   - 严禁模仿第三方工具去 Hook/注入 `AppleMusic.exe` 或 `Music.app`。Windows 使用官方 WinRT SMTC + COM UIA3，macOS 使用官方 `osascript`，iOS 使用官方 `MPMusicPlayerController` / `MusicKit`。
3. **跨平台替补选源的防翻唱/防盗版规则**：
   - 网易云存在大量个人播客/伪官方翻唱（如标题带 `（正式版）`、歌手名末尾加点 `周杰伦.`）。`bridge.mjs` 中的 `scoreTrackCandidate` 已实现全平台联合排序、非官方标签惩罚（`-65`）、多挂名歌手惩罚（`-40/人`）与伪标点歌手惩罚（`-45`），移植到 Swift 时请一并保留。
4. **中文曲目在美区 Apple Music 的检索陷阱**：
   - `itunes.apple.com/search?country=cn` 已被苹果下线，而 `country=us` 对很多华语歌用英文译名索引。必须保留 `searchItunesCatalog` 的 `hk → tw → us` 级联检索，拿到全球通用 `trackId` 后再把 `music://` 路径重映射到用户 `storefront`。
5. **120Hz 渲染绝对不能用整数像素坐标或裸轮询时钟**：
   - 所有字形 `rect` 必须保持 `Float32` 亚像素精度（绝不 `Math.round` / `floor`），否则 120Hz 屏幕下弹簧收尾会出现肉眼可见的 1px 阶梯颤动；时间轴必须过单调 PLL 锁相环。
6. **收藏与历史 JSON 格式保持向后兼容**：
   - iOS 端导入/导出必须兼容以下 Schema，这样 Windows、Mac、iPhone 三端随时互通：
     ```json
     {
       "version": 1,
       "app": "apple-music-lyric-lab",
       "exportedAt": "2026-12-02T07:00:00.000Z",
       "favorites": [
         {
           "id": "ne:123456",
           "rawId": "123456",
           "mediaMid": "",
           "qqSongId": "",
           "backend": "netease",
           "title": "歌曲名",
           "artist": "歌手",
           "album": "专辑",
           "durationSec": 240,
           "artworkUrl": "https://...",
           "key": "ne:123456",
           "addedAt": 1796190000000
         }
       ],
       "recent": []
     }
     ```

---

## 8. Mac 端 AI 助手一键接手启动 Prompt（直接复制使用）

把项目克隆到 Mac 并用 Xcode 26 打开工作区后，直接把下面这段话发给 Mac 端的 AI 助手，即可零摩擦无缝开工：

> 请先完整阅读仓库根目录的两份交接文档：**`IOS_MIGRATION_GUIDE.md`**（整项目架构、macOS/iOS 迁移、Bridge API 与 iOS 26 Liquid Glass 蓝图）与 **`IOS_LYRIC_ENGINE_HANDOFF.md`**（逐字歌词引擎视觉规则、手动光效与验收清单），并查看 `src/core/config.ts`、`src/core/liveSync.ts`、`src/core/clock.ts`、`server/bridge.mjs`。  
> 我现在已经在 Mac 上（有 Xcode 26、iPhone 真机和自签/续签软件，美区 Apple Music 账号，个人自用）。  
> 请按 `IOS_MIGRATION_GUIDE.md` 第 6 节的 **Phase 1 架构**帮我推进：
> 1. 先帮我在前端新增一个极简 iOS 歌词舞台入口（`stage-ios.html` + `src/iosStageEntry.tsx`）和对应的 Vite 构建脚本（`npm run build:ios-stage`），打包出仅包含 WebGL2 逐字歌词舞台（`LyricEngineGL` + `PlaybackClock` + `CascadeSpringScrollEngine` + `colorExtractor`）的轻量静态 bundle，并暴露文档第 6.3 节定义的 `window.__AM_STAGE__` ↔ `WKScriptMessageHandler` 双向桥接协议。
> 2. 在仓库下新建 `ios/` 目录的 Xcode 26 SwiftUI 项目（最低系统 iOS 26.0），用真正的 iOS 26 原生 Liquid Glass API（`GlassEffectContainer`、`.glassEffect(.regular.interactive())`、`glassEffectID`、悬浮 TabBar + `.tabViewBottomAccessory` MiniPlayerPill）搭建主界面与沉浸式全屏 Now Playing 页面，底层通过 `WKURLSchemeHandler` 加载 `dist-ios` WebGL2 歌词舞台。
> 3. 音频层先采用免费自签即可 100% 跑通的方案 A：`MPMusicPlayerController.systemMusicPlayer`（直连 iPhone 系统 Apple Music 无损进度/封面/播控/资料库）+ `AVPlayer`（后台播放网易云/QQ 音频流 + 锁屏 `MPNowPlayingInfoCenter`），并支持直接导入我从 Windows 导出的 `am-lyric-library-backup-*.json` 收藏备份。
> 请先给出精简实施计划并逐模块落地验证。
