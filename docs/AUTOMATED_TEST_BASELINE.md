# Glow Music v3.1 自动化验收记录

基准为 `e6fc31f143051b53a59ca8b0bd71205aaba7515d`。在本地分支 `test/v3.1-regression-baseline` 上按 Web/Node、共享数值夹具、XCTest、CI 与可观测性四阶段分别提交。动画参数、分辨率、刷新率和双后端保留原值。审计缺陷继续留在预期失败套件。

## 已通过

| 验证项 | 实跑结果 |
| --- | --- |
| Node.js 24.17.0 / npm 11.13.0 | 锁文件在新临时目录完成 `npm ci`；Web 与 Node 绿色套件 26 项 |
| TypeScript/Vite | 桌面构建通过。Vite 仍报告主 chunk 大于默认 500 kB 的构建提示 |
| iOS 离线舞台 | 正常产出 `ios-stage/dist/stage-ios.html`，Xcode 工程通过 `plutil -lint` |
| iPhoneOS 26.5 SDK | 真机目标编译通过，含 MediaPlayer 正式分支；未签名打包 |
| XCTest | Xcode 26.6、iPhone 17 Pro / iOS 26.5 模拟器实跑 18 项。9 项通过、9 项预期失败、0 项跳过、0 项意外失败 |
| Chrome 离线舞台 | 关闭采样时记录为 0。开启后得到解析、排版、图集及景深模糊提交、外光、背景模糊、WebGL 内存估算和帧提交样本 |
| CI 配置 | YAML 和 shell 命令语法在本地校验通过。Web Job 无条件运行，macOS Job 会在缺少 SDK 或模拟器时输出具体原因 |

Swift 与 TypeScript 读取同一夹具。30、60、120 Hz 的普通抬升、单字/多字中文和英文长音均对齐冻结值，容差为 `1e-9`。扫光覆盖短停驻留、折行分段、长停重启。样本 05 的独立 U+200B token 存在跨端现行差异，Web 89、Swift 88 音节，两端均输出 15 行。具体输入和阈值见 [夹具说明](../tests/fixtures/README.md)。

## 预期失败与遗留问题

Web/Node 识别到 **28 个预期失败用例**。Swift 识别到 **9 个预期失败方法**，其中部分方法覆盖同一缺陷的多个时序或输入。`test:all` 合并 Web/Node 共 54 个用例。Vitest 会将预期结果记为一次通过，日志用 `EXPECTED FAILURE` 标注。断言意外通过、试验准备失败或抛出非断言异常会导致套件失败。Swift 使用严格的 `XCTExpectFailure`。

| 审计编号 | 已复现的待修行为 |
| --- | --- |
| F02 | 桌面备份导入丢失酷狗及 Apple Music 来源字段、合并同名异版、120 条历史只保留 80 条 |
| F03 | Node 补译后直接正文消失，Swift 对同类行级 TTML 也丢原文 |
| F04 | 旧音频的 metadata、error 或 4 s 超时可改写新音频的时长 |
| F05 | Swift WebView 热更新多叠加 100 ms；初次 ready 和 JS 收到原始值时的偏移行为通过 |
| F06 | 注入替身后可重放旧系统音源在授权、准备及补偿等待中跨越新会话；真实 MediaPlayer 交互另列 |
| F07 | Swift 队尾在关闭循环时回到第一首；桌面曲库队列 off/all 的现行语义通过 |
| F08 | 取消的旧搜词任务可以误改 Swift 桥接健康状态 |
| F09 | 桌面旧音源解析和旧搜索结果迟到可覆盖新选择；旧歌词响应已受现行请求顺序保护 |
| F14 | 未计时 span 落到零点、同级和声 ID 冲突。Web 漏掉前缀段落，Swift 前缀样本通过 |
| F15 | YRC 字面括号丢失、增强 LRC 首标前缀丢失、跨入口 offset 不一致 |
| F16 | 同一最近邻译文被两个歌词行消费 |
| F17 | 中文 char 模式仍受原语段七字上限拦截 |
| F18 | 延迟封面或译文以整曲重发时重置锚点；跨曲旧封面取色被现行版本保护 |
| F23 | 跨过 1.8 的 Web 外光半径出现跳变 |
| F31 | 桌面同名跨平台收藏互相覆盖 |
| F32 | 写盘失败改内存、截断 JSON 被正常保存覆盖 |
| F34 | Web 对唱样本译文为 11/19，修复目标为 19/19。非空行内 L3 译文优先的独立用例已通过；Swift 样本已达 19/19 |
| F38 | 非有限步长污染 Web 普通抬升弹簧，后续有效帧无法恢复 |

审计中其余编号本轮未建立针对性的复现，包括 F01、F10–F13、F19–F22、F24–F30、F33、F35–F37、F39。全部留待对应问题的维护轮次核验。

## 环境受限未执行

- Windows 原生联动需要单独验证。自动化用例通过离线替身和隔离存储运行。
- GitHub 托管 runner 尚无实际执行结果。本地已执行对应的构建和测试，托管 SDK 检测及无 SDK 的摘要由工作流处理。
- 本地 Chrome 冒烟见到 GPU timer 扩展，样本窗口内未收到可用 GPU 耗时。非阻塞读取和 disjoint 丢弃行为由 Vitest 的 GPU 替身覆盖。
- 真机 Instruments 采样、60 Hz 与 ProMotion 呈现间隔、真实 GPU 执行、功耗与温度未实测。真机 Apple Music 账号路径未执行。复测方法见 [真机性能测试方案](PERFORMANCE_BENCHMARK_PLAN.md)。

## 精确复跑命令

依赖安装可能需要网络。后续构建和测试使用本地依赖及数据。

```bash
npm ci
npm run build
npm run build:stage
node ios-stage/build.mjs
npm run test:unit
npm run test:known-bugs
npm run test:all
plutil -lint ios/GlowMusic.xcodeproj/project.pbxproj
```

以下 UUID 为本次使用的模拟器。可通过 `xcrun simctl list devices available` 查找本机同版本的设备。

```bash
xcodebuild test -project ios/GlowMusic.xcodeproj -scheme GlowMusic \
  -sdk iphonesimulator \
  -destination 'platform=iOS Simulator,id=174B2530-3DB4-485E-B469-31FDBD24A5C3' \
  -derivedDataPath /tmp/glow-v31-derived \
  -resultBundlePath /tmp/glow-v31-stage4.xcresult \
  -parallel-testing-enabled NO -test-timeouts-enabled YES \
  -default-test-execution-time-allowance 60 CODE_SIGNING_ALLOWED=NO

xcrun xcresulttool get test-results summary --path /tmp/glow-v31-stage4.xcresult --format json

xcodebuild build -project ios/GlowMusic.xcodeproj -scheme GlowMusic \
  -sdk iphoneos -destination 'generic/platform=iOS' \
  -derivedDataPath /tmp/glow-v31-device-check CODE_SIGNING_ALLOWED=NO

CHROME_BIN='/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' \
  node tests/stage-performance-smoke.mjs
```

重复执行 XCTest 时请选一个尚未存在的 `.xcresult` 路径。Web 和 Native 的正常运行都默认关闭性能记录。XCTest 使用无 App 宿主的独立测试包，直接编译生产源，持久化使用每个用例自己的临时目录和 `UserDefaults` suite。涉及 Swift WebView 协议的测试用传输替身记录参数，真实 JS 入口由 Web 测试和离线舞台冒烟验证。

## v3.1.1 修复与体验对齐更新（分支 `fix/v3.1.1`）

本轮已修复全部 18 项已复现审计缺陷（F02、F03、F04、F05、F06、F07、F08、F09、F14、F15、F16、F17、F18、F23、F31、F32、F34、F38）以及 F01（安全启动脚本端口清理）、F20（并行搜词首包提速）、F26（GLSL/MSL 4 处反向 `smoothstep`），并完成 3 项 iOS 26.1 原版对齐体验优化（播控空白区点击隔离、原版 `0 / 2.0 / 3.0 / 4.0 pt` 歌词景深模糊对齐、音频三频段实时 FFT + LFO 四角节奏律动）：

- **Web / Node 绿色回归套件**：`npm run test:unit` / `npm run test:all` **56 / 56 通过**（原 28 项预期失败全部晋级为绿色回归用例 + 新增 2 项体验优化单测；`npm run test:known-bugs` 0 项遗留退出 0）。
- **iOS 26.5 模拟器 XCTest**：**21 / 21 通过**（0 失败、0 预期失败、0 跳过；原 9 项 `XCTExpectFailure` 全部转正 + 新增 3 项体验优化单测）。
- **真机编译与离线舞台**：`iPhoneOS 26.5 arm64` 零 Swift 警告编译通过；`npm run build`、`node ios-stage/build.mjs`、Chrome WebGL2 离线舞台冒烟全通。
