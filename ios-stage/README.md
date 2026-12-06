# iOS 歌词舞台

在仓库根目录安装项目依赖后运行 `node ios-stage/build.mjs`。把生成的 `ios-stage/dist/stage-ios.html` 加入 App Bundle 的 Copy Bundle Resources。页面内含脚本和着色器，可离线加载。

在加载前把 `WKScriptMessageHandler` 注册为 `amBridge`，按最终界面布局关闭 WebView 自身的滚动。用 `loadFileURL(url, allowingReadAccessTo: url)` 加载页面。收到 `ready` 后，可用 `callAsyncJavaScript` 传入参数字典。例如，执行 `window.__AM_STAGE__.loadTrack(payload)`，把 `payload` 放在 `arguments` 字典里。[Apple WebKit 文档](https://developer.apple.com/documentation/webkit/wkwebview)

## Swift 发给歌词舞台

| 方法 | 参数与用法 |
| --- | --- |
| `loadTrack(payload)` | 传 `id`、`title`、`artist`、`durationSec`、`lyricFormat`（`ttml`、`yrc` 或 `lrc`）和 `lyricContent`。可传 `coverDataUrl`（建议图片 data URL）、`translationLrc`、`album` 与 `manualGlowTrackKey`。等待词源时可传空的 `lyricContent` 清空上一首歌词。用同一 `id` 补发歌词会保留播放时钟。 |
| `syncClock(payload)` | 传 `trackKey`（与 `loadTrack.id` 一致）、`positionSec`、`durationSec`、`isPlaying`、`timelineSeq` 和 `positionCalibrated`。对同一 WebView 的所有曲目保持 `timelineSeq` 严格递增。拖动完成和恢复前台时主动采样并传 `discontinuity: true`。播放、暂停、缓冲和中断要及时发快照。稳定播放时可约每 1.5 秒校准一次，页面自行逐帧推进。 |
| `updateOptions(payload)` | 所有字段可选，包括 `showTranslation`、`lyricOffsetSec`、`topInsetPx`、`bottomInsetPx`、`leftInsetPx`、`rightInsetPx`、`config`、`pausedVisual` 和 `manualGlowBackup`。正偏移会让歌词提前。由原生覆盖在舞台上方的区域以舞台内的 CSS 像素传入，已经通过布局避让的区域传 0。离开歌词页可传 `pausedVisual: true`，重新展示时先发权威时钟，再解除暂停。 |

`manualGlowBackup` 接收已解析的 Windows 手动特效备份对象。由原生保存用户导入的 JSON，并在 WebView 发出 `ready` 后传入。按 Windows 的曲目键查找标记，默认用 `id`。原生曲目 ID 不同时，显式传原来的 `manualGlowTrackKey`。本地曲目的旧键可用 `JSON.stringify(['local', title, artist])` 生成。在线曲目沿用原平台键。

## 歌词舞台发给 Swift

| `type` | 字段与用法 |
| --- | --- |
| `ready` | WebGL 初始化完成，可以发送选项、曲目和首个时钟快照。 |
| `seek` | 带 `trackKey` 和原始 `positionSec`。仍为当前歌曲时，由原生执行跳转，完成后回传权威快照。 |
| `palette` | 带 `highlightHex` 和六项 `colors`，可供原生播放器取色。 |
| `browsingChanged` | 带 `isBrowsing`，手动滚动结束并回到播放位置时恢复为 `false`。 |
| `error` | `code` 为 `webgl-unavailable` 或 `lyrics-unavailable`。原生播放器可据此显示对应状态。 |
