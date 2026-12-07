# Glow Music

一款面向 iOS 26+ 的 **120Hz 原生 Metal 逐字歌词播放器与动效渲染引擎**，深度对齐 Apple Music（iOS 26.1）歌词物理运动学与视觉体系，并为中文长音补全了自然连贯的整词弹簧与轮廓外光特效。

> **开源说明**：本项目包含完整的 iOS 原生 Swift / Metal 工程源码（`ios/`）、WebGL2 实验舞台与本地桥接服务（`src/`、`server/`），并在 **Releases** 中提供可直接自签安装的真机 `arm64` IPA。

---

## 核心特性

- **120Hz 原生 Metal 渲染管线**（`ios/GlowMusic/Stage/Metal/`）
  - 三缓冲零拷贝实例绘制（Single Instanced Draw Call 绘出全部歌词、翻译、景深与间奏点），ProMotion 满帧运行。
  - 多级预模糊字体图集（4 级 DOF 景深阶梯）与边缘渐隐遮罩，兼顾清晰度与层次感。
- **物理级逐字动效与长音强调**
  - **普通逐字抬升与回落**：复现 `UISpringTimingParameters(mass: 1.0, stiffness: 14.0, damping: 7.0)` 欠阻尼解析弹簧，固定 `-2.0 pt` 抬升、与音节时长解耦；英文单词/音节作为刚体整体抬升；切行失焦、进入间奏或进度回退时沿同一物理弹簧平滑落回 `0 pt`。
  - **四档动态羽化扫光**：`30 pt` 线性渐进扫光，支持视觉行尾（`1.0`）、短词（`0.5`）、词内短音节（`0.25`）、长音节（`0.12`）四档动态 `featherFactor`、词间空格桥接、折行独立视觉行防渗漏与停顿驻留。
  - **中英文长音强调与轮廓外光**：中文支持整段连续 / 语义词块（`NLTokenizer`）/ 单字独立触发，时长越长强调幅度与亮度越饱满；配合可分离高斯模糊 `5 pt` 紧致轮廓外光（Additive 光学叠亮）与唱后阻尼退光余韵。
- **暗丝绒动态流光背景与原版规格排版**
  - 实时提取专辑封面 6 色暗丝绒调色板，保留真实暗部云团层次，切歌平滑交叉渐变。
  - 翻译排版对齐原版规格（主歌词翻译 `20 pt` Bold，和声翻译 `14 pt` Bold）。
  - 级联波浪弹簧滚屏、间奏三点呼吸过渡、滑动浏览 3 秒自动回弹、原版按压药丸高亮跳句与播控栏 4 级视差收起/展开。
- **实时调参 & 歌词能力**
  - 内置调参面板：长音阈值、膨胀/抬起/推移幅度、轮廓外光强度与半径、暗丝绒背景预设均可实时微调。
  - 支持手动指定单句/词语长音高光、AMLL TTML 及多格式逐字歌词（TTML / YRC / LRC）解析。

---

## 安装与运行

### 方式一：直接安装 Release 真机 IPA（推荐）
1. 前往本仓库 **Releases** 页面下载最新的 `GlowMusic-v2.6.6-iOS26-arm64.ipa`。
2. 使用 AltStore / SideStore / TrollStore / 爱思助手等工具完成自签并安装到 **iOS 26.0+** 真机。

### 方式二：使用 Xcode 从源码编译
1. 环境要求：macOS + Xcode 26+（含 iOS 26 SDK）。
2. 打开工程：`ios/GlowMusic.xcodeproj`。
3. 在 `Signing & Capabilities` 中选择你自己的 Apple Developer Team 与 Bundle Identifier，连接真机或模拟器点击 Run 即可。

### 可选：本地桌面端 WebGL2 实验舞台与桥接服务
```bash
npm install
npm run dev
```

---

## 目录结构

```text
.
├── ios/
│   ├── GlowMusic.xcodeproj      # iOS 26 原生 Xcode 工程
│   └── GlowMusic/
│       ├── Stage/Metal/         # 120Hz Metal 渲染器、着色器、扫光与长音物理引擎
│       ├── Services/            # 封面暗丝绒取色、音频引擎、逐字歌词匹配与播放状态
│       ├── Models/              # 默认引擎参数与数据模型
│       └── Views/               # SwiftUI 播放页、调参页、资料库与搜索视图
├── src/                         # WebGL2 实验舞台源码
├── server/                      # 可选本地桥接服务
└── ios-stage/                   # iOS 舞台资源构建脚本
```

---

## 免责声明

本项目仅用于 iOS Metal 图形渲染、弹簧物理动画与歌词排版技术的学习与交流。仓库中不包含任何受版权保护的音频文件、歌词数据或个人账号凭据，请遵守相关平台服务条款与法律法规。

## License

[MIT](./LICENSE)
