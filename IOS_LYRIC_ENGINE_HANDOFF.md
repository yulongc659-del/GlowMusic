# iOS 歌词引擎交接

- 更新于 2026-12-02
- 主项目 `apple-music-lyric-lab`
- Windows 源目录 `C:\Users\ASUS\.gemini\antigravity\scratch\apple-music-lyric-lab`

这份交接面向在 Mac 上接手歌词模块的人，覆盖歌词输入、播放时钟、渲染、手动标记和真机验收。开发基线使用当前工作目录中的源码，早期独立副本和旧报告可用来查动画演变。

macOS 桌面联动、收藏和最近播放迁移见 Gemini 的整项目交接。[整项目迁移指南](IOS_MIGRATION_GUIDE.md)

## 1. 在 Mac 上先跑通什么

1. **跑通当前 Web 版。** 在复制过去的项目根目录执行 `npm ci`、`npm run build` 和 `npm run dev`，按终端显示的端口打开 `/?mode=lab`。实验室包含内置测试曲和本地拖入功能，可用本地音频和 TTML 完成歌词验收。在线匹配和桌面播放联动需要对应服务。
2. **建立 iOS 歌词入口。** 用 SwiftUI 承载原生播放器控件，底部工具栏和按钮通过 `glassEffect`、`GlassEffectContainer` 接入 Liquid Glass。歌词区可先用 `WKWebView` 加载单独的歌词页面，复用 TypeScript 和 WebGL2。首轮在兼容 iOS 26 SDK 的 Xcode 环境下，以 iOS 26 或更新系统的真机验收 Liquid Glass。
3. **接通一份真实播放时钟。** 首轮用 `AVPlayer` 播本地音频，导入对应 TTML，验证播放、暂停、前后拖动和重新进前台。接 Apple Music 时，把 MusicKit 播放进度接到同一入口，歌词仍由本项目的歌词输入与匹配流程提供。
4. **验证离线启动和布局。** 当前 Vite 页面以 Web 服务入口运行，生产资源通常从 `/assets/` 引用。制作 iOS 包内页面时应配置资源路径和加载方式，关闭网络后检查脚本模块、样式和 shader 是否仍可加载。旋转或切换安全区后更新画布尺寸，并在实际字体下重排。网页保留高精度歌词布局，原生控件和网页之间通过时间、曲目与设置数据衔接。

官方资料：[Xcode SDK 兼容表](https://developer.apple.com/xcode/system-requirements) · [SwiftUI Liquid Glass](https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views) · [WKWebView](https://developer.apple.com/documentation/webkit/wkwebview) · [AVPlayer 播放进度观察](https://developer.apple.com/documentation/avfoundation/monitoring-playback-progress-in-your-app) · [MusicKit 播放时间](https://developer.apple.com/documentation/musickit/musicplayer/playbacktime)。

## 2. 从输入到画面的文件索引

| 路径 | 接手时要看的内容 |
| --- | --- |
| [歌词结构](src/core/lyrics/types.ts) | `LyricTrack`、`LyricLine`、`LyricSyllable`。行和逐字区间均以秒为单位。 |
| [歌词解析](src/core/lyrics/parser.ts) | `parseLyricsAuto` 支持 TTML、YRC、LRC 和增强 LRC。处理翻译、演唱者、空格及逐字时间。 |
| [播放时钟](src/core/clock.ts) | `PlaybackClock` 的 `mock`、`audio`、`external` 三种模式。原始时间、歌词偏移和外部时间校准在这里收口。 |
| [舞台接线](src/components/PhoneStage.tsx) | 布局尺寸、转场、封面色、`requestAnimationFrame`、逐帧驱动和点击歌词跳转。`syncExternalClock` 是现有外部播放入口。 |
| [逐字扫光](src/renderer/lyricSweep.ts) | `buildLyricSweep`、`updateLyricSweep`、`sweepCrossingTime`，负责连续扫光和按视觉坐标反查唱点。 |
| [长音判定与曲线](src/core/engine/longNote.ts) | 中英文分段计数、时长阈值、英文词波、中英文发光包络和诊断项。 |
| [GPU 歌词渲染](src/renderer/LyricEngineGL.ts) | 字形排版、按英文词换行、手动标记附着、演唱重叠、间奏三点、实例化绘制。 |
| [字形图集](src/renderer/GlyphAtlasGL.ts) 与 [着色器](src/renderer/shaders/) | 高分屏字形、预烘焙景深层、扫光羽化、光晕合成、流体背景。 |
| [滚屏物理](src/core/engine/physics.ts) | 滚屏弹簧、焦点、景深渐变、手动滚动和回归播放。 |
| [默认参数](src/core/config.ts) 与 [实验室](src/components/ControlLab.tsx) | 统一维护默认值、触发诊断、手动选词、参数重置及 Swift 迁移参数导出。 |
| [手动歌词标记](src/core/lyrics/manualGlow.ts) 与 [应用接线](src/App.tsx) | 文本匹配、全曲重复句合并、每曲目标记索引、浏览器持久化。 |
| [前端联动](src/core/liveSync.ts) 与 [多源词库](server/lyricsFetcher.mjs) | 播放快照、歌词请求、精校 TTML 和平台词源选择、缓存及翻译。 |

### 歌词与词源约定

- 使用 `parseLyricsAuto(content, filename)`。TTML 保留 `<p>` 的行时间与 `<span>` 的唱点，YRC 毫秒转为秒，LRC 没有行内时间时使用行内插值。把逐字与逐行的来源精度带到诊断信息里，便于解释不同词源的同步差异。
- `LyricLine` 保存 `role`、可选 `alignment`、翻译和原始 `syllables`。每个 `LyricSyllable` 的 `id`、时间和 `hasTrailingSpace` 用在长音分段、逐字扫光和手动标记。画面换行时保留这些数据及字形在原音节内的索引。移植到 Swift 时注意，原索引按 JavaScript `Array.from` 的字符位置建立，长度诊断则可按 Unicode 字素计数，两者需要分别对应。
- TTML 的 `ttm:agent="v2"` 是右对齐的主唱行，使用与左侧主唱相同的字号。真正的 `x-bg` 或背景演唱标记按伴唱显示，字号较小。以《飞云之下》为例，精校 TTML 有左右主唱标记，QQ 逐字来源可能把「男：」「女：」「合：」写成歌词正文，并把演唱者统一写为 `v1`。查问题时同时核对 `sourceId`、`source` 与文件内容。
- 现有歌词接口为 `/api/lyrics`。前端可传曲名、歌手、专辑、时长、来源偏好、曲目 ID 以及是否强制刷新。自动模式可能优先命中网易云或 QQ 的精确曲目 ID。选 `TTML` 时进入精校来源链，包括 LunaBeat、Zennmn/am-lyrics、AMLL TTML DB。后端也可能把平台逐字歌词转换成 TTML，所以 `format: "ttml"` 只描述容器，来源信息以 `sourceId` 和 `source` 为准。
- `server/.lyrics-cache/` 是本机词源缓存。需要离线验证的歌词建议用明确选好的本地测试文件。当前源码交接应包含 `src/`、必要的 `server/` 源文件和 lockfile，本机账号设置及资料库数据按整项目迁移方案私下处理。

## 3. 播放同步接口与移植顺序

### 已有时钟路径

页面每帧取得 `rawSec` 和 `lyricSec`。播放条、显示时长及跳转使用原始播放秒数，歌词渲染使用 `max(0, rawSec + lyricOffsetSec)`。正偏移让歌词提前。持续播放阶段用单调本地时钟加小幅速率校正，暂停、明确拖动、换歌时按最新有效位置更新。

桌面联动的 `App.tsx` 在播放中可按服务端采样时间补入传输耗时，再调用 `PhoneStage.syncExternalClock(positionSec, playing, durationSec, meta)`。`meta` 包含 `trackKey`、`timelineSeq`、`positionCalibrated`。窗口内的旧快照由序号和拖动保护处理。桌面播放源的偏移补偿由对应适配层承担，iOS 用原生播放位置建立自己的时间锚点，并以用户歌词偏移作为一次独立校正。

### 建议的 iOS 消息格式

以下是原生壳拟采用的桥接合同，字段与现有 `syncExternalClock` 对齐。先在单独的歌词 Web 入口实现，再接入播放器。

```json
{
  "trackKey": "local:demo",
  "positionSec": 12.43,
  "durationSec": 105.0,
  "isPlaying": true,
  "timelineSeq": 104,
  "positionCalibrated": true
}
```

- Swift 端负责采集播放器真实位置，在换歌、暂停、播放、拖动完成以及恢复前台时即时发送权威快照，播放中可按适度间隔校准。每个新快照分配有效的序号。`positionCalibrated` 表示位置来自已校准的播放时间。
- JS 接收同曲快照后在自己的 `performance.now()` 时间基上更新锚点。网页每帧用本地时钟推进。清除过期曲目的请求和帧状态，避免切歌时歌词短暂回到上一首。
- `AVPlayer` 的周期观察需在释放播放器或观察器时移除。前后台切换、耳机中断、缓冲和拖动要按实际播放状态冻结或重定位。拖动一次应在原生播放器生效，再把确认位置回传给网页。
- 当 SwiftUI 接管播放控件时，保留点击歌词行的跳转回调。`hitTestLine` 使用当前滚屏坐标，点击后取对应原始 `LyricLine.startTime` 发出跳转请求，避免把歌词偏移重复写到播放器位置。

现有帧顺序可直接作为 iOS 歌词入口的对照。

```ts
const rawSec = clock.getRawTime(nowMs);
const lyricSec = clock.getTime(nowMs);
const activeLineIndex = engine.findActiveLineIndex(lyricSec);
const layout = engine.getPlaybackLayout(lyricSec);
scrollEngine.step(dtSec, elapsedPerfSec, activeLineIndex, layout.lineYs, config, layout.focus);
engine.renderFrame({
  nowSec: lyricSec,
  elapsedPerfSec,
  dtSec,
  activeLineIndex,
  scrollEngine,
  config,
  manualGlowGlyphs,
});
```

## 4. 视觉规则与当前默认值

### 自动长音

- 有空格的歌词先分段，每段按语言分别计数。中文上限 **6 字**，英文上限 **7 个字母**，其他语言沿用 6 字。字数在上限以内时，演唱时长还须达到触发阈值。中文默认阈值为 `1.20 + (N − 1) × 0.60` 秒，4 字需 3.00 秒，6 字需 4.20 秒。英文完整单词默认需 1.00 秒。可用 `Beyond Seven` 中的 `Tonight` 和 `Remember` 做 7／8 字母对照。
- 中文长音提供「整段连续、语义词块、单字独立」三种候选单元划分方式，默认整段连续。英文相邻的原始音节可合为一个词块，保留各段唱点。时长判定、字符上限和换行以各自的规则运行，手动选词可让超长或偏短段落复用同一套特效。
- 普通歌词按字扫光，并按该字的时长做轻微上浮。抬升是渐进曲线，唱过后保留轻抬，幅度由字号与 1.2 CSS px 上限共同约束。开唱前的底色和聚焦平滑过渡，重叠演唱时各行自身的有效时间仍用于扫光和形变。
- 中文长音用连续逐字膨胀、独立轮廓和扫光驱动的聚光。字形中心横向固定，扩张量按相邻字形间隙限制。英文长音用词内连续波峰、轻抬和柔和余势，词尾使用阻尼衰减回落。两种语言都走同一套可定位的播放时间输入。
- 当前英文曲线用固定标定值把面板参数映射到实际运动。基础膨胀 1.40 秒对应英文内部上升约 1.326 秒，基础收回 2.00 秒对应英文阻尼时间参数约 1.419 秒。移植时复用 `getEnglishLongNoteMotion` 或等价公式，保留 `0.95`、`1.55` 的标定分母。

### 换行、间奏和光学渲染

- 英文排版可跨多个 TTML span 把同一个词组合成一个换行单位。比如《还是会想你》的 `night`、`ma`、`re` 作为一个 `nightmare` 换到下一行，各自的唱点保持。单词自身超过整列宽度时才采用字母级折行。换行仍有一个连续的阅读坐标，右对齐也走同一套扫光。
- 前奏至少 4 秒、句间静默至少 5 秒时可出现间奏三个点。间奏开始后才增加临时行距，横屏额外 40 CSS px、竖屏额外 32 CSS px。三个点依次淡入和按间奏进度点亮，退出前收回行距。动画时间来自播放位置，暂停、拖动和恢复时能按当前时间求值。
- WebGL2 按字形图集和浮点坐标实例化绘制。景深有预烘焙层，Bloom 使用同一 GPU 上下文内的发光缓冲、4 级 Dual-Kawase 下采样与上采样、柔和亮度压限。没有发光实例时跳过 Bloom。视觉调优时分别检查字形本体、扫光遮罩和光晕，尤其是关掉 Bloom 后的连续运动。
- 当前画布设备像素比上限为 2.5，字形图集按设备支持尺寸并限制在 4096。iPhone 上把字形图集建立在换歌、字号或布局规格变化时，长音判定应缓存并随配置变更更新。真机测量帧耗时、掉帧和热状态，桌面实验室读数仅用于本机调试。

### 参数基线

| 参数 | 默认 |
| --- | --- |
| 中文基础时长 `zhBaseDurationSec` | 1.20 s |
| 中文逐字递增 `zhStepDurationSec` | 0.60 s／字 |
| 英文单词阈值 `enWordDurationSec` | 1.00 s |
| 长音峰值膨胀 `longNoteScale` | 1.120× |
| 基础膨胀 `longNoteRiseSec` | 1.40 s |
| 基础收回 `longNoteRecoverySec` | 2.00 s |
| 行末高亮淡出 `releaseTailSec` | 1.25 s |
| 发光强度 `bloomIntensity` | 1.10 |
| 聚光宽度 `lensSigma` | 2.00 字符 |
| 唱后发光余韵 `unitReleaseSec` | 0.60 s |
| 扩散半径 `bloomRadius` | 0.40× |
| 封面高光色调融合 `bloomTintMix` | 100% |
| 滚屏弹簧刚度／阻尼／级联延迟 | 175／26.2／22 ms |
| 最大景深模糊 `maxDofBlurPx` | 5.5 CSS px |
| 背景暗化／饱和度／深度对比 | 0.54／0.72／1.06 |

实验室右下角「导出参数 JSON」生成 `apple-music-lyric-engine-v2-params.json`，schema 为 `apple-music-lyric-engine/v2.1-silk-wave`。Swift 端读取各语种上限时优先使用 `longNote.maxPhraseCharactersByLanguage`，其中 `zh=6、en=7、other=6`。旧字段 `maxLyricLineCharacters` 保留为中文的兼容值。歌词参数 JSON 与手动标记备份是两份独立数据。

## 5. 手动特效与个人数据

- 实验室「手动长音特效」支持深色歌词搜索、选整行或输入片段。按全文匹配重复句，列表标记出现次数。标记一次会在曲内所有相同歌词行上生效，片段标记只覆盖选中的字。中文汉字之间的排版空白会归一化，英文单词之间的边界仍有效。
- 所选字词在播放扫到对应位置时复用扫光、上浮、膨胀、发光和回落。引擎优先使用已分配的自动长音单元，手动实例使用自动字形扩张之后剩余的空间。右侧诊断仍显示自动判定，所以手动标记的超长段落可同时保留「超长」的自动诊断。
- 手动标记保存在当前网页来源的 `localStorage` 键 `lyric-lab.manual-glow`。数据用「曲目键 → 标记列表」组织。在线曲目键含平台和现有曲目 ID，本地曲目键由 `["local", title, artist]` 序列化生成，联动曲目使用项目给出的曲目 ID。换 iOS 曲目命名时要建立映射或沿用稳定 ID。
- `lineKey` 以 `text:` 开头，`phrase` 为空表示整行。旧「第几次出现」格式会在读取时升级并去重。跨浏览器、端口、设备或 WebView 存储容器时应单独带过这份 JSON；收藏和最近播放由 `server/libraryStore.mjs` 单独管理。

需要保留现有标记时，可在 Windows 原来使用的网页地址打开浏览器开发者工具，在 Console 导出以下这一项，把文本保存为 JSON。导入到 iOS 时可以由原生本地存储管理，或通过持久化的 WebView 存储导入同一个键。

```js
copy(localStorage.getItem('lyric-lab.manual-glow') ?? '{}')
```

结构示例中的 `demo:track` 是示意曲目键。

```json
{
  "demo:track": [
    { "lineKey": "text:示例歌词", "phrase": "示例" },
    { "lineKey": "text:另一句歌词", "phrase": "" }
  ]
}
```

## 6. 最小 TTML 验收文件

把下面内容另存为 `lyric-handoff-test.ttml`，导入实验室，或从原生壳传给 `parseLyricsAuto`。它可以同时检查中文长音、跨 span 的英文词、对唱对齐和间奏。验证暂停和计时时可配合同长度本地音频，或先用实验室虚拟时钟。

```xml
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
    </div>
  </body>
</tt>
```

第一句六字唱 4.50 秒，可触发；第二句右对齐、和左侧同字号，`Tonight` 合词后达到英文门槛；9–15 秒之间应出现三个点。第三句和第一句相同但只唱 2.00 秒，可以用来确认「只标一次」在两个位置都生效，其中第一处继续使用自动曲线。

## 7. 验收清单

| 检查项 | 参考场景 | 预期 |
| --- | --- | --- |
| 时钟与逐字 | 上述测试文件；播放、暂停、前后跳转、切歌 | 播放时稳定前推，暂停停止推进，拖动后立刻看到正确歌词进度。 |
| 开唱交接与重叠 | 歌词前后句紧接的录音，或本地两行时间重叠的文件 | 预读进入时亮度平滑；上一句还在唱时仍能继续扫光。 |
| 中文上限与普通微浮 | `夜色长鸣` 或自制 6／7 字同长度测试 | 达时长的 6 字触发，7 字走普通扫光；普通快歌词保持轻微连续上浮。 |
| 英文判定与回落 | `Beyond Seven` 对比 `Tonight` 和 `Remember` | 7 字母可按时长触发，8 字母自动禁用；英文波峰随词推进、词尾渐收。 |
| 英文整词换行 | 《还是会想你》歌词约 0:59 的 `nightmare` | 窄屏和横屏行尾空间不足时整词换行，`night / ma / re` 的唱点保持。 |
| 对唱与和声 | 《飞云之下》精校 TTML 约 0:38–0:47，以及 `星河回响` 的和声 | 左右主唱同字号，和声用小字号。 |
| 前奏与间奏 | 上述测试文件，或《最长的电影》约 1:52 至「朦胧的时间」前 | 平时正常行距，间奏才展开，点淡出后行距收回。 |
| 手动完整特效 | 用测试文件的重复句。标记整行、标记片段、移除、重开 | 两处命中，选中词有逐字、膨胀、浮起、发光及回落。移除后恢复自动判定，同一行原有特效保持一致。 |
| 参数与布局 | 调一个滑块后「重置」，再次启动并导出 JSON；旋转、切换翻译 | 复原本页默认参数，字号、行距、对齐和翻译重排正常。 |
| 真机表现 | iOS 26 真机，分别记录普通播放、Bloom 活跃和横竖屏切换 | 歌词无异常闪烁、重影或裁切，控件的系统 Liquid Glass 在真机显示，帧耗时和温升可测。 |

编写本交接时，Windows 当前工作目录使用 Node.js v24.17.0 和 npm 11.13.0，通过了 TypeScript 检查与 Vite 生产构建。本文件中的 TTML 样例已在 Chromium 验证中英文触发、对唱排版、三点间距和重复句手动标记，并通过 WebGL 绘制检查。此前也分别验证过默认参数、英文断词、中英文上限、对唱字号与和声。Mac 开发环境、Xcode 工程、iOS 真机播放同步与帧表现进入下一阶段验收。
