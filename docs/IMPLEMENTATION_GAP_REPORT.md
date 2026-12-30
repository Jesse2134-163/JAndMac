# JAndMac 当前实现进度与差距报告

**日期：** 2026-12-30  
**范围：** 对照 `AGENTS.md`、`SPEC.md`、`DEVELOPMENT_PLAN.md`、参考项目 `macextend` 与当前 JAndMac 源码，核查当前实现已经走到哪里、与计划/Spec 有哪些结构性差异、存在哪些缺口，以及哪些现有实现应保留。  
**关联文档：** [`REFERENCE_ANALYSIS.md`](REFERENCE_ANALYSIS.md)（M0-001 参考项目技术分析报告）。

> 判定口径：本报告区分“源码中已存在实现”与“已按计划完成验收”。源码阅读和本机自测不能替代真机端到端、性能与长时间稳定性验收。本次没有运行 M0-002 原版 MacExtend，也没有执行完整投屏会话。

---

## 1. 执行摘要

1. **当前不是“从零开始”的项目，而是一个已经实现到 M4/M5 功能范围的原型。** 协议 v3、客户端光标覆盖层、latest-frame-wins、客户端 vsync 渲染、GUI 设备管理、显示器排列、自动清理、自动码率与打包脚本都已存在，明显领先于 `DEVELOPMENT_PLAN.md` 的纸面进度。
2. **但按计划的正式门禁，项目仍停在 M0-002 之前。** M0-001 本次完成；M0-002 原版运行测试未执行（真机现已连接，处于 READY）；M0-003 架构确认与文档缺失；Git 尚未初始化；`SPEC.md`、`README.md`、`BUILDING.md` 与代码存在协议/版本漂移。
3. **当前实现是“功能范围超前的原型”，还不是“可按 V1.0 验收的产品”。** 主要差距已从“有没有功能”转为：协议一致性、旧 Host 兼容、失败恢复、安全边界、能力协商、自动化测试、性能/稳定性证据、文档与版本管理。
4. **发现一个明确的兼容性缺陷：** Android v3 客户端依据自身常量 `Protocol.VERSION >= 3` 解析所有 CONFIG，而不是依据协商后的对端版本。连接当前 v3 Host 正常；连接旧 v1/v2 Host 时会把参数集字节误当作 `ptW/ptH`，`docs/BUILDING.md` 所称“双向向后兼容”不成立（仅 Host 对旧客户端兼容）。详见 §5.1。
5. **最需要优先补齐的可靠性路径：** 采集流 `didStopWithError` 只打日志；虚拟显示器 `terminationHandler` 只打日志；编码器运行时创建失败没有 H.264 回退；连接端口无应用层认证。前三项让“流已经坏了但会话看起来正常”，第四项是输入控制面安全缺口。
6. **建议保留当前实现为主基线，不要退回 MacExtend 原架构。** 特别是 `FrameGate`、Android vsync 最新帧渲染与 HandlerThread/token 生命周期、客户端光标覆盖层、建屏耐心与 26.7.3 兼容修订、GUI 工作流，都是有价值且经过现场问题驱动的实现。
7. **下一步不是直接开 M1 重写，而是由用户确认文档后，决定 M0-002 验证范围和 M0-003 架构/协议决策。** 在协议和恢复策略定稿前，不应擅自大改协议头、认证、编解码协商或状态机。

---

## 2. 核查范围与证据

### 2.1 已检查内容

- 治理文档：`AGENTS.md`、`SPEC.md`、`DEVELOPMENT_PLAN.md`、`README.md`、`docs/BUILDING.md`、`LICENSE`。
- JAndMac 源码：`host-mac/Sources/JAndMacHost/*`、`host-mac/Sources/CGVirtualDisplayPrivate/*`、`gui-mac/Sources/JAndMacGUI/*`、`client-android/app/src/main/java/dev/jandmac/*`、脚本、Gradle/SwiftPM/Makefile 配置。
- MacExtend 参考基线：`macextend/` 下 Host/Android 源码、`docs/SPEC.md`、`README.md`、`CHANGELOG.md`、`LICENSE` 与脚本；`git status --short` 为空，`HEAD = 909a57c2ed9e1a8082e91e9c6ca7e799906b8d98`（`v1.0.0`）。
- 环境与设备：macOS 26.7.3（25G342）/ arm64 M1 Pro；Xcode 27.0；Swift 6.4；JDK 17；Android SDK `android-35`；adb 1.0.41 / 37.0.3。

### 2.2 本次实际执行的检查

| 检查 | 结果 |
|---|---|
| `./scripts/check-setup.sh` | 通过，0 warnings；Host/APK/GUI 产物存在；已连接设备被识别 |
| `jandmac doctor` | Screen Recording、Accessibility、硬件 HEVC/H.264 编码器、`CGVirtualDisplay` 均报告 OK（当前终端环境） |
| `jandmac selftest --synthetic` | 1920×1080 合成图：HEVC 与 H.264 均完成 编码 → Annex B → VideoToolbox 解码 → PNG，输出 `/tmp/jandmac-selftest.png`、`/tmp/jandmac-selftest-h264.png` |
| 设备属性 | 序列号 `585f1ce9`；制造商 `OnePlus`；型号 `OPD2413`；Android 16 / API 36；`wm size` 2400×3392；`wm density` 420；刷新率模式最高约 144 Hz |
| 设备上的 JAndMac APK | `dev.jandmac`，versionName 1.0 / versionCode 1，minSdk 31 / targetSdk 35；安装时间 2026-12-29 |
| 当前 `adb reverse` | 无映射（当前不是运行会话） |
| 代码规模 | Host 约 1,740 行 Swift；GUI 约 3,006 行 Swift；Android 约 956 行 Kotlin |
| 参考项目规模 | Host 约 1,285 行 Swift；Android 约 545 行 Kotlin |
| Git 状态 | JAndMac 根目录不是 Git 仓库；无根 `.gitignore`；`macextend/` 工作区干净 |

### 2.3 未执行或未验证

- 未构建原版 MacExtend，未创建原版虚拟显示器，未执行 M0-002。
- 未运行 JAndMac 完整 GUI 投屏会话；未复测旋转/折叠、镜像切换、扩展排列、触摸、重连、清理与 TCC 的 GUI 归属行为。
- 未执行干净重建（`build-all.sh`）；仅确认现有产物存在与自测通过。`check-setup` 与已有产物不等于本次完整编译验证。
- 未做 1/4/8 小时稳定性、P95 延迟、丢帧率、CPU/内存、温升、睡眠唤醒测试。
- 未在 macOS 14/15、Intel 或其它 Android 设备验证。

> 文档漂移：`README.md` 与 `docs/BUILDING.md` 记录的验证设备是“OPPO OPD2413，Android 15，3392×2400”，本次实机读到的是“OnePlus OPD2413，Android 16，2400×3392（竖屏）/ 420 dpi”。分辨率可能只是横竖屏方向差异，Android 版本与厂商字段则不一致。旧记录不能直接当作当前设备/系统上的复验结果。

---

## 3. 总体进度判定

### 3.1 两种进度要分开看

| 视角 | 判定 | 说明 |
|---|---|---|
| **功能实现度** | 约达到 M4 后期 / M5 原型范围 | 视频、USB、协议、触摸、旋转、重连宽限、GUI、排列、打包、清理都有实现；部分功能超过计划要求（如客户端光标、显示排列 GUI） |
| **计划验收度** | 仍在 M0-002 之前 | M0-002 未跑；M0-003 未完成；正式架构/协议/性能/安装/排错文档与 Git 基线缺失；多项验收未在实机记录 |
| **V1.0 产品就绪度** | 未达到 | 关键失败恢复、认证、能力协商、性能证据和长时间稳定性未闭环 |

**结论：** 不应把当前代码视为“还没开始 M1”，也不应把“功能已写出来”当成“M1–M5 已 DONE”。正确做法是以当前脚本/代码为原型基线，补齐研究与验收门禁，并按决策修复关键缺口。

### 3.2 里程碑对照

状态说明：`DONE` 仅表示有本次可核验证据；`PARTIAL` 表示有实现或部分材料但未满足全部任务/验收；`READY` 表示前置已满足但未执行；`NOT STARTED` 表示未发现对应实现或记录。

| 里程碑 | 状态 | 已有实现/证据 | 主要缺口 |
|---|---|---|---|
| **M0-001** 参考项目分析 | **DONE（本次交付）** | `docs/REFERENCE_ANALYSIS.md` 已完成，含依赖图、API 清单、风险、许可证、M0-002 建议 | 无（文档评审由用户确认） |
| **M0-002** 原版运行时测试 | **READY，未运行** | 真机已连接；原版参考目录干净 | 未构建/运行 MacExtend；无原版虚拟屏、端到端、触摸、性能记录 |
| **M0-003** 架构确认 | **NOT STARTED** | 当前实现隐含了一套架构选择 | `docs/ARCHITECTURE.md` 缺失；`SPEC.md` 与实现存在协议/架构/UI 冲突；未形成经用户确认的更新版 SPEC |
| **M1-001** 初始化仓库 | **PARTIAL** | 文档、Host/Android 工程、脚本、许可证齐全；项目可构建的产物存在 | 不是 Git 仓库；无根 `.gitignore`；`CHANGELOG.md` 等计划要求文件缺失 |
| **M1-002** 虚拟显示器 API 调研 | **PARTIAL** | `CGVirtualDisplay` 已隔离封装；有 26.2/26.7.3 现场经验注释；本次补做了 SDK/runtime 核查 | 缺 `docs/VIRTUAL_DISPLAY_RESEARCH.md`；私有 header 类型与运行时 ABI 不一致；无多 macOS 版本矩阵 |
| **M1-003** VirtualDisplayProvider | **PARTIAL** | `VirtualDisplay` 可创建、调整、等待、重建；`destroy()` 存在 | 未定义 `DisplayConfiguration`/`DisplayInfo`/`VirtualDisplayProvider`；无统一 Provider 边界；销毁依赖释放强引用 |
| **M1-004** 分辨率/HiDPI 测试 | **PARTIAL** | HiDPI、缩放、单方向模式、子进程切模式、`set-mode` 经验已进入代码 | 无计划规定尺寸/方向/刷新率测试记录，未验证 1920×1080、2560×1600、2800×2000 等矩阵 |
| **M1-005** 显示生命周期 | **PARTIAL** | 10 s 等待、首次失败重建、`ensureOnline`、停止清理、重连宽限 | 系统终止显示器只打日志；无睡眠唤醒/重复创建压力/失败清理测试记录 |
| **M2-001** ScreenCaptureKit 调研 | **PARTIAL** | `Capturer` 已按 displayID 过滤虚拟屏，NV12、`queueDepth=2`、`lastBuffer`、亮度采样 | 无正式调研记录；未验证虚拟屏实际采集与主屏隔离的本次运行证据 |
| **M2-002** CaptureEngine | **PARTIAL** | 启动/停止/重启、分辨率参数、`redeliverLast` | `didStopWithError` 仅日志，不通知 Session，不重建；缺运行指标 |
| **M2-003** VideoToolbox 编码 | **PARTIAL** | HEVC/H.264、硬件/低延迟、无 B 帧、GOP、码率、强制关键帧、资源释放；selftest 通过 | 运行时没有 H.264 fallback；失败仅请求关键帧；无目标分辨率能力检查 |
| **M2-004** 本地视频管线测试 | **PARTIAL** | `selftest --synthetic` 通过（合成图 1920×1080，两种编码） | 自测不覆盖虚拟显示器→SCK 实采；无编码延迟/帧率/队列实测记录 |
| **M2-005** 性能基线 | **NOT STARTED** | 日志有周期统计（pipeline/stats/fps/rtt） | `docs/PERFORMANCE.md` 缺失；无 CPU/内存/延迟/丢帧基线 |
| **M3-001** Android 工程 | **PARTIAL** | 原生 Kotlin、Gradle、MainActivity、全屏 SurfaceView、日志；APK 已安装 | 无独立 Diagnostics 模块；无自动化测试；本次未重新安装启动验证 |
| **M3-002** ADB USB 连接 | **PARTIAL** | GUI 检测设备、`adb reverse`、启动 Activity、断开检测、重连宽限；清理脚本 | 本次未复测；无断开后 5 秒内恢复/清理的验收记录 |
| **M3-003** 协议实现 | **PARTIAL** | 5 字节头、v1/v2/v3、长度上限 16 MiB、增量读/分帧、HELLO/CONFIG/FRAME/PING/BYE/CURSOR | 无协议测试向量；无畸形输入测试；旧 Host 兼容缺陷；与 SPEC 协议头不一致；缺 AUTH/ERROR/QUALITY |
| **M3-004** MediaCodec 解码 | **PARTIAL** | 硬件/低延迟优先、configure 回退、Surface、分辨率重配、错误重建请求关键帧、HandlerThread/token、vsync 最新帧 | 缺 profile/level/分辨率/帧率/码率能力探测；无 HEVC configure 失败时的运行时降级协商 |
| **M3-005** 端到端视频 | **PARTIAL** | Host/Android/GUI 全链路代码存在，历史文档记录过真机验证 | 本次未做端到端；无稳定帧率/端到端延迟/内存增长/断线清理复测 |
| **M3-006** 编解码/质量回退 | **PARTIAL** | 按 HELLO codecMask 优先 HEVC，否则 H.264；Android 低延迟 configure 失败回退 | 编码器创建失败不回退；无分辨率/帧率/能力协商；CONFIG 无 ACK/ERROR |
| **M4-001** 触摸协议 | **PARTIAL** | TOUCH 支持 down/move/up/cancel；`pointerId`、`pointerCount`、归一化 x/y | 缺计划中的 `timestamp`、`display dimensions`；无字段范围/长度测试 |
| **M4-002** Android TouchHandler | **PARTIAL（职责不同）** | `TouchSender` 采集 MotionEvent、中点、8 ms 限频；手势在 Host 识别 | 与计划“Android 识别手势”不同；当前设计可行，但文档和计划未同步 |
| **M4-003** Mac InputManager | **PARTIAL** | `InputInjector` 单击/双击/拖动/长按右键/双指滚动/取消/坐标映射；1.5 s 布局变更静音 | 本次未做真机注入复测；缺 HiDPI/多显示器边界/取消场景测试 |
| **M4-004** 旋转与分辨率 | **PARTIAL** | Android 300 ms 防抖发 RESIZE；Host 重建模式/流/CONFIG | 未在本次验证旋转/折叠恢复；强制 `maxFps` 与 10 s 建屏窗口交互需实机确认 |
| **M4-005** 连接恢复 | **PARTIAL** | 断线后停流、保留显示 10 s；重连 `ensureOnline`；客户端 1 s 重连；错误后请求关键帧 | 采集流停止、虚拟屏终止、编码器失败、睡眠唤醒无完整恢复；Android 解码失败只依赖关键帧/configure 重试 |
| **M5-001** macOS 控制界面 | **PARTIAL（形态不同）** | 独立 SwiftUI 窗口：设备/模式/画质/权限/日志/显示器排列/一键启停 | 不是计划中的菜单栏 UI；无运行中实时 FPS/码率/延迟展示；设置与排列 GUI 为额外功能 |
| **M5-002** Android UI | **PARTIAL** | 全屏 SurfaceView + 光标子窗口，无系统栏，保持亮屏 | 没有可见的连接中/等待/重连/错误/诊断界面；视觉上基本只有视频画面 |
| **M5-003** 权限与应用身份 | **PARTIAL** | 固定 Bundle ID、`JAndMac Local` 签名、嵌套 Host、权限探测与引导、自签打包 | 本次仅从终端验证 Host doctor；未验证 GUI 启动路径下 TCC 归属与权限持久化 |
| **M5-004** 安装与打包 | **PARTIAL** | `JAndMac.app` 内嵌 Host/APK/adb；构建/运行/停止脚本；README/BUILDING 操作说明 | 缺 `docs/INSTALLATION.md` 与独立 `TROUBLESHOOTING.md`；无公证/上架；APK 内无第三方 notices |
| **M5-005** 稳定性测试 | **NOT STARTED** | 有 5 秒统计日志和清理脚本 | 无 1/4/8 小时测试记录，无 FPS/延迟/CPU/内存/丢帧报告 |
| **M5-006** 文档 | **PARTIAL** | `README.md`、`docs/BUILDING.md` 较丰富；本次新增两份 M0-001 文档 | 缺 `ARCHITECTURE.md`、`PROTOCOL.md`、`INSTALLATION.md`、`TROUBLESHOOTING.md`、`PERFORMANCE.md`、`CHANGELOG.md` |
| **M6** Wi-Fi | **NOT STARTED** | 仅有 USB + ADB Reverse；自动码率是固定公式 | 无发现、配对、认证、Wi-Fi 传输、网络自适应质量 |
| **M7** 高级输入/多设备 | **NOT STARTED** | 无手写笔、键盘、剪贴板、多会话实现；GUI 支持多设备选择但一次只投一台 | 不应在 V1 稳定前启动 |

> `DEVELOPMENT_PLAN.md` 中部分状态示例/重复的 `M1-003` 段落（约 999 行）与当前实际不符；本报告未修改计划状态，建议在 M0-003/后续文档整理时统一更新。

---

## 4. 当前实现 vs MacExtend：主要差异

### 4.1 架构/代码组织

| 维度 | MacExtend 参考 | JAndMac 当前 | 评价 |
|---|---|---|---|
| 产品形态 | Host CLI（裸 `.app` 保权限）+ 简单全屏 Android | Host CLI + 完整 SwiftUI 控制中心 + Android 客户端 | 功能更强，也增加 GUI→Host/ADB/显示排列的状态协调面 |
| 代码规模 | Host ~1,285 Swift + Android ~545 Kotlin | Host ~1,740 + GUI ~3,006 Swift + Android ~956 Kotlin | GUI 是最大新增复杂度 |
| Host 私有 API | `VirtualDisplay.swift` 封装 | 同样隔离在 `CGVirtualDisplayPrivate` + `VirtualDisplay.swift` | 方向正确；但 GUI `DisplayArranger.swift` 重复硬编码显示器身份 |
| 抽象接口 | 无 Provider/Transport 协议 | 同样没有 `VirtualDisplayProvider`/`Transport` 接口 | 与 `SPEC.md`/`AGENTS.md` 目标结构有差距；属于重构项，不是当前功能阻塞 |
| 显示器创建 | `maxPixels == 最大模式像素`、4 s 等待、无首次重建 | `maxPixels` 2× 余量、10 s 等待、首次失败重建、`ensureOnline` | 当前版本是 macOS 26.7.3 兼容修订版，应保留 |
| 显示器身份 | `0x4D45/1/1` | `0x4A44/1/1`（Host 与 GUI 重复定义） | 应抽取共享常量 |
| 显示器销毁 | 释放强引用 | 同样释放强引用，置 `displayID=0` | 私有 API 无显式 destroy；沿用，但需清理/系统终止测试 |
| 模式切换 | 子进程 `set-mode` | 子进程 `jandmac set-mode` | 已验证经验，应保留 |
| 重连时显示复用 | 无 `ensureOnline` | 重连前验证活动列表+模式，否则等待/重建 | 重要稳定性改进 |
| Host 缓存/背压 | 3 帧队列 + 写队列 | `FrameGate` 单帧在途 + 单 pending 槽 | 当前实现更符合低延迟，应保留；控制消息队列仍无界 |
| 编码 | 低延迟优先、10 s GOP、启动时按 1920×1080 探测硬件 | 相同路线；2 s GOP、自动码率公式、无运行时 H.264 fallback | 2 s GOP/自动码率是产品选择；fallback 仍需补 |
| 采集 | `queueDepth=4`、光标烧入视频 | `queueDepth=2`、按能力关闭视频光标、亮度采样 | 保留；亮度 `queue.sync` 属热路径，需压力观察 |
| 光标 | 录进视频，快速移动有拖影 | 独立 `CURSOR` + Android `PopupWindow` 覆盖层 + 深浅自适应 + pt 缩放；v1 保留旧行为 | JAndMac 核心改进；但 v3 客户端兼容旧 Host 有 bug |
| Android 解码/渲染 | 收到输出立即上屏；队列 8/60；强制最高刷新率 | HandlerThread+token；Choreographer vsync 仅上屏最新帧；队列 3/30；`Surface.setFrameRate`；低延迟回退 | 明显更成熟，应保留 |
| 协议 | v1，5 字节头 | v1/v2/v3 扩展，5 字节头；Host 兼容旧客户端 | 演进方向合理，但缺正式规范、测试向量与双向兼容 |
| 输入 | Host 状态机手势 | 同类 Host 状态机 + 布局变化 1.5 s 静音 | 保留；需同步计划中“Android TouchHandler”的职责描述 |
| GUI/产品化 | 无控制中心，无排列画布 | 设备选择/自动安装/权限助手/运行日志/显示器排列/镜像切换/持久化/资源内嵌 | JAndMac 独有价值，不应按参考项目删减 |
| 安全 | 无认证，loopback | 相同：无认证，loopback | 原版和当前版本都未解决；USB 也需控制面授权 |

### 4.2 可以继续沿用的 MacExtend 经验

- `CGVirtualDisplay` 单独封装的工程结构、固定显示器身份以保留系统排列记忆、单方向模式、子进程切模式。
- SCK 按 `displayID` 过滤、NV12 直通编码、`lastBuffer` 重送、跳过非完整帧。
- VideoToolbox 硬件+低延迟优先、无 B 帧、Annex B 转换与参数集变化时重建 CONFIG。
- `adb reverse` + Activity 启动/停止流程、稳定的本机签名证书以保留 TCC 权限。
- `InputInjector` 的手势状态机、滚动亚像素余量、CGEvent 注入模式。
- `diagnose`/`selftest` 的诊断思路。

### 4.3 不应照搬或回退到的参考实现点

- 原版 `maxPixels` 等值构造与 4 s 无重试等待。
- 手机连接后全程 3 s 读超时（建屏期间会形成重连风暴）。
- 3 帧队列 + 立即上屏的渲染策略。
- 10 s GOP、光标烧进视频、强制最高刷新率。
- 仅看 MIME/硬件标志就认为可解码；把 localhost 连接视为天然可信。
- 原版只记录错误的 `terminationHandler` / `didStopWithError` 处理方式（当前 JAndMac 也仍未修复）。

---

## 5. 当前实现 vs SPEC / AGENTS / DEVELOPMENT_PLAN：差距

### 5.1 协议与兼容性

| 项目 | SPEC/计划 | 当前实现 | 差距/风险 |
|---|---|---|---|
| 消息头 | SPEC §7.2 提议 18 字节：Magic 4 + Version 2 + Type 2 + Flags 2 + Sequence 4 + Length 4 | 5 字节：`u8 type + u32 length`，无 Magic/Version/Flags/Sequence | 直接冲突；必须由 M0-003 决定“回写 SPEC”还是“升级协议” |
| 版本 | 计划中的版本化消息 | Host 接受 HELLO version 1/2/3，并按版本生成 CONFIG；Android `VERSION=3` | 代码注释仍写 v2；`README.md` 功能列表写“协议 v2”；`BUILDING.md` 故障排查仍写 `Protocol.VERSION=2` |
| 消息类型 | AUTH、STYLUS、QUALITY、ERROR + 现有消息 | 只有 HELLO/RESIZE/TOUCH/KEYFRAME_REQUEST/PING/CONFIG/FRAME/PONG/BYE/CURSOR；无 AUTH/STYLUS/QUALITY/ERROR | 缺认证、错误回传、质量协商；BYE 仅 Host 发送（SPEC 写双向） |
| 帧元数据 | 序列号、PTS、关键帧、codec、长度、配置 | FRAME：`u8 key + u64 pts + AU`；长度在头中；codec/参数集由 CONFIG 提供；无 sequence | 缺序号/丢帧检测；无单帧 codec 标识（由会话态隐含） |
| 长度/畸形校验 | 校验长度、类型、版本、拒绝畸形消息 | 16 MiB 上限；读取不足抛错；未知类型断开 | 未强制校验 CONFIG 版本布局；HELLO/RESIZE 尺寸范围未校验；TOUCH 字段范围/多余字节未校验；无测试向量 |
| 双向兼容 | `docs/BUILDING.md` 声称“双向向后兼容” | Host 按 HELLO 版本生成 CONFIG；Android 无条件按 v3 解析 | **不成立**；Android 连旧 v1/v2 Host 会错读 CONFIG；需修复或收缩兼容声明 |
| 握手/认证 | SPEC 有 AUTH；AGENTS 要求 USB 只接受已授权 ADB 会话 | HELLO 第一帧直接决定会话；无 token/握手 | 手机端任意 localhost 客户端、Mac 本地进程均可连端口并注入 TOUCH/触发 RESIZE；ADB 授权只保护 USB 调试，不限制 localhost |
| 读超时/保活 | SPEC 要求重连 <=5 s | Host `SO_RCVTIMEO=3 s`；Android 每 1 s 发 PING；CONFIG 前 30 s、之后 3 s 读超时 | 30 s 宽限合理；Host 3 s 依赖手机 PING 及时调度；需真机验证重连上限 |

**旧 Host 兼容缺陷的精确位置：**

- `client-android/app/src/main/java/dev/jandmac/Connection.kt:127`：`if (Protocol.VERSION >= 3 && payload.size >= 10)`。
- v2 CONFIG 的载荷是 `codec(1)+w(2)+h(2)+fps(1)+parameterSets`，参数集从偏移 6 开始；当总长 ≥10 时，客户端把参数集前 4 字节读成 `ptW/ptH`，并把 `psOffset` 设为 10，丢弃 4 字节参数集。
- v1 CONFIG 没有 fps 字节，偏移 5 已属于参数集；客户端仍读取“fps”并按 v3 分支处理。
- 根因是没有从 Host 获得协商后的版本/布局标识。修复涉及协议或兼容策略，应在 M0-003 由用户确认，不应临时猜测。

### 5.2 架构与模块边界

| SPEC/AGENTS 要求 | 当前状态 | 影响 |
|---|---|---|
| 私有 API 隔离，其他模块不得直接依赖 `CGVirtualDisplay` | 私有 API  isolate 在 `VirtualDisplay.swift`；但 `VirtualDisplay` 具体类被 `Session` 直接持有，无 `VirtualDisplayProvider` 接口/值类型 | 可测试性/替换性不足；不阻塞当前运行；后续如果做多显示器/多 Provider 会增加耦合 |
| 显示器身份共享 | Host `VirtualDisplay` 与 GUI `DisplayArranger` 各自硬编码 `0x4A44/1/1` | 改一处漏一处会让 GUI 找不到虚拟屏或排列失效；建议抽取共享常量/模块 |
| 责任分离：显示/采集/编码/传输/协议/会话/输入 | 已按文件/类拆分；`Session` 负责状态协调；`VirtualDisplay`/`Capturer`/`Encoder`/`Server`/`Protocol`/`InputInjector` 分离 | 基本符合；但 `Server` 自带统计与写队列，`Session` 内含编解码/光标/显示器编排，状态机仍是 happy-path 扩展 |
| `Transport` 抽象，协议不依赖 USB/Wi-Fi | 直接使用 POSIX TCP loopback；`adb reverse` 在 GUI/脚本侧编排 | V1 USB 可工作；Wi-Fi 前需抽取传输/会话边界，支持认证与连接生命周期 |
| 状态机显式化（初始化/运行/失败/恢复/清理） | `Session` 用 `connected`、`streamGeneration`、`removal`、`displayID` 等隐式状态 | 采集/显示器/编码器异步失败无法驱动统一状态迁移；这是可靠性的核心结构缺口 |
| 资源生命周期 | 正常停止/退出路径写得很细；GUI 清理 ADB/Activity/进程 | 异常路径（系统终止显示器、SCK 停止、编码器失效、睡眠唤醒、Host 崩溃）缺恢复/指示 |

### 5.3 安全与隐私

1. **无应用层认证**：`Server` 绑定 `127.0.0.1` 且只允许一个客户端，但任何本机进程或手机上有 INTERNET 权限的 App 都可连接 `adb reverse` 暴露的 localhost:27183，发送 HELLO/TOUCH/RESIZE。当前无 token、会话 ID、来源校验或用户确认。
2. **无消息完整性/加密**：USB loopback 风险低于 Wi-Fi，但协议没有可扩展的安全层；未来不得直接复用明文到 Wi-Fi。
3. **输入/参数校验不足**：HELLO/RESIZE 的 width/height/dpi 无合理范围约束（0、极端尺寸可能传入虚拟显示器/编码器）；TOUCH 的 action/坐标范围、CURSOR 的 shape 假设、CONFIG 的 codec 值等未做完整白名单校验。
4. **控制消息写队列无界**：`Server.send` 用 `writeQueue.async`，控制消息（PONG/CURSOR/CONFIG/BYE）不丢弃也不设上限；若视频写阻塞或客户端不读，控制消息会持续堆积，可能延迟断开/增加内存。
5. **日志隐私**：日志记录尺寸、码率、RTT、错误与设备信息，未发现记录屏幕像素内容；`selftest` 会在 `/tmp` 写 PNG（合成图或主屏捕获），需注意清理与提示。
6. **ADB 流程**：GUI 按序列号操作并在停止时清理 reverse/Activity，方向正确；但“设备已授权 ADB”不等于“连接端口的客户端就是 JAndMac App”。

### 5.4 失败恢复与可靠性

| 场景 | 当前行为 | 缺口 |
|---|---|---|
| 手机断开/重连 | 停流；保留虚拟屏 10 s；重连 `ensureOnline`；Android 1 s 重试 | 宽限期后移除显示器；无重连总次数/退避上限；本次未实测 <=5 s |
| SCK 流异常停止 | `stream(_:didStopWithError:)` 只 `Log.error` | 不通知 Session、不停止/重建编码器、不通知手机；表现为黑屏但连接仍在 |
| 系统终止虚拟显示器 | `terminationHandler` 只 `Log.info` | Session 仍以为 display 存在；可能继续向旧 displayID 发送或黑屏；需状态事件与重建/报错 |
| 编码器创建/运行失败 | 创建返回 nil → 当前 `fatal` 发 BYE/断客户端；`onFailure` 请求关键帧 | 无运行时 H.264 fallback；H.264 也失败时无明确用户错误；连续失败无退避 |
| 采集启动失败 | `capture failed` 后 `server.dropClient()` | 释放半启动的 capture/encoder/gate 的时序需核查；错误未反馈给手机/UI |
| Android 解码失败/队列满 | configure 失败尝试非低延迟；队列溢出丢弃到关键帧并请求关键帧；`onError` 重建请求关键帧 | 无 profile/level/分辨率能力探测；无向 Host 报错/请求降级；多次重建可能循环 |
| 睡眠/唤醒 | Host 无睡眠唤醒监听/恢复；GUI 轮询设备/显示器 | 唤醒后虚拟屏、SCK、socket、ADB reverse 可能失效，未验证恢复 |
| USB 拔出/adb server 重启 | GUI 扫描发现设备连续消失后停止并清理；未运行时不杀 adb 以免丢隧道 | 本次未实测；Host 独立运行时无 GUI 清理兜底若 adb reverse 丢失，只能等超时/断开 |
| 布局变化误触 | `muteAfterLayoutChange()` 静音 1.5 s | 依赖 GUI 显示重配置回调触发；需验证拖动排列时不会误注入 |
| 正常停止 | 发 BYE、停采集/编码、清 gate、释放显示器；GUI 额外清理 reverse/Activity | 依赖 `destroy()` 释放最后一个强引用；需重复创建/停止压力验证无残留 |

### 5.5 编解码与显示能力协商

- HELLO 只有 `maxFps` 与 `codecMask`，没有宽度/高度之外的分辨率上限、刷新率列表、decoder profile/level、最大 macroblock/码率、HDR/颜色能力。
- Host 选择 codec 只看 `codecMask` 与用户编码设置；`Encoder` 创建失败不会自动改选 H.264。
- Android 选择 decoder 只看 MIME、硬件标志、`FEATURE_LowLatency`；`MediaCodec.configure` 失败只回退“非低延迟”，不会通知 Host 请求更低分辨率/码率或切换 H.264。
- 没有 CONFIG ACK/ERROR，Host 不知道手机是否成功 configure；首帧/后续帧可能已经进入 socket。
- `maxFps` 只做 Host 上限；分辨率由手机 `wm size`/窗口尺寸决定，没有按带宽/解码能力降采样协商。GUI 提供缩放/HiDPI/码率手动设置，属于产品选项，不是自动能力协商。
- 计划 M3-006 的“自动选择支持编解码器且无需手改配置文件”当前只部分满足：默认 `auto` 能按 `codecMask` 选 HEVC/H.264，但目标分辨率下运行时失败不会自动降级。

### 5.6 UI 与产品化差异

- 计划 M5-001 是菜单栏 UI；当前是独立窗口 + 显示器排列画布。当前体验更丰富，但与计划文字不一致，应由 M0-003 更新 SPEC/计划或决定是否保留窗口形态。
- Android 目前是全屏视频 + 光标子窗口，没有等待 Host 建屏/重连/错误的可见状态页。屏幕黑或卡住时用户难以从手机端判断是“建屏中”“等待重连”还是“Host 拒绝/无信号”。
- GUI 在启动流程中负责多处编排（设备扫描、APK 安装、reverse、Host 启动、显示器排列、权限探测、日志），已超出简单 UI；需将这些流程的关键错误状态与退出清理路径作为产品逻辑测试对象。
- 文档漂移：README 顶部功能列表仍写“协议 v2”，BUILDING 故障排查仍写 `Protocol.VERSION=2`；设备验证记录日期/系统版本与当前实机不同；`DEVELOPMENT_PLAN.md` 存在重复/过期状态段落。

### 5.7 非功能目标

| 指标/要求 | 目标 | 当前证据 | 判定 |
|---|---|---|---|
| 帧率 | 60 FPS | 日志有周期 fps，但无实测基线；selftest 只证明编解码回环 | 未验证 |
| 端到端延迟 | P95 ≤ 80 ms | 无测量；PING/PONG 只测 socket RTT，不能替代显示延迟 | 未验证 |
| 稳定丢帧 | ≤1% | FrameGate 记录 coalesced；Server 记录写失败；无长期统计 | 未验证 |
| 重连 | ≤5 s | 有 10 s 显示保留和 1 s 客户端重试；无日志/测试记录 | 未验证 |
| 长时间稳定 | 8 小时 | 无 1/4/8 小时记录 | 未验证 |
| 内存 | 无持续增长 | 队列有界（视频/解码输入）；控制写队列无界；无堆/内存采样 | 未验证 |
| 屏幕录制/辅助功能 | 正确归属 `JAndMac Host` | 终端下 doctor 报告 OK；GUI 路径未本次验证 | 部分验证 |
| 无云/不上传 | 必须 | 代码仅 loopback/adb reverse；未发现外联 | 源码层符合 |

---

## 6. 源码级问题与缺口清单

优先级：**P0** 影响 V1 基本正确性/安全或兼容契约；**P1** 影响可靠性/可诊断性/验收；**P2** 维护性与文档。

| 优先级 | 问题 | 证据位置 | 影响 | 建议方向（待确认后实施） |
|---|---|---|---|---|
| **P0** | v3 客户端按自身版本解析 CONFIG，旧 v1/v2 Host 会被误解析 | `Connection.kt:127`；`Protocol.kt:7`；`BUILDING.md:132` | 声称的双向兼容不成立，旧 Host 下花屏/无法解码 | M0-003 明确兼容范围；增加协商版本/能力标识或移除旧 Host 兼容承诺；补 v1/v2/v3 测试向量 |
| **P0** | 无应用层认证，localhost 控制面可被任意本机/手机 App 访问 | `Server.swift` 绑定/接受循环；无 AUTH | 未授权鼠标/键盘注入、触发 RESIZE/显示重建 | 设计会话 token/授权握手；M6 Wi-Fi 前必须完成；保留仅 loopback 作为纵深防御而非唯一措施 |
| **P0** | SCK 流异常停止只记日志，不由 Session 处理 | `Capturer.swift:108` | 黑屏但会话状态仍“正常”，无自动恢复 | 将采集停止/失败事件送入 Session；决定重建流、重建会话或明确报错 |
| **P0** | 虚拟显示器系统终止只记日志 | `VirtualDisplay.swift:80` | displayID 可能已失效，流仍指向它 | 把终止事件送入 Session；标记显示器离线；重建或终止会话并通知客户端 |
| **P1** | 编码器运行时无 H.264 fallback；创建失败只能 BYE | `Session.swift` 创建/`Encoder.swift` | 设备/尺寸不支持 HEVC 时不能自动继续 | 明确 HEVC→H.264 运行时降级与 CONFIG 重发；失败有明确错误和退避 |
| **P1** | 控制消息入无界串行写队列，无优先级/上限 | `Server.swift:send/enqueue` | 慢客户端/写阻塞时队列可增长，断开/心跳控制被旧数据拖后 | 有界队列、合并冗余 CURSOR/PONG、区分帧与关键控制、写超时/断链策略 |
| **P1** | Android 解码器能力探测只到 MIME+硬件+低延迟，无 profile/level/分辨率/帧率上限 | `VideoDecoder.kt` 选择逻辑 | 高分辨率/特殊 profile 下 configure 失败，缺少降级依据 | HELLO 或能力查询上报 `CodecCapabilities` 摘要；CONFIG 失败回传 ERROR，Host 降级 |
| **P1** | HELLO/RESIZE/TOUCH/CURSOR/CONFIG 输入范围与字段约束不完整 | `Protocol.swift`、`InputInjector.swift`、`Connection.kt` | 畸形/恶意消息可能触发异常尺寸、无意义注入或解析歧义 | 定义每类消息长度/取值范围/未知字段策略；加协议单元测试/fuzz 目标 |
| **P1** | Host 3 s 读超时依赖手机 PING 调度；客户端 CONFIG 后同样 3 s | `Server.swift`、`Connection.kt:84,138` | 主线程/系统卡顿 >3 s 时误判断线，重连抖动 | 用可配置心跳宽限/应用层超时策略，结合实机延迟数据决定 |
| **P1** | 无睡眠唤醒、重复创建/销毁、长期运行证据 | Host/GUI 无睡眠通知处理；无 perf 文档 | 日常使用中最常见的系统级故障未覆盖 | M4-005/M5-005 测试矩阵；必要时监听睡眠/唤醒并校验显示器/SCK/socket |
| **P1** | GUI 的 ADB/启动/清理流程本次未实机验证；TCC 仅在终端上下文中验证 | `AppState.swift`、`HostProcess.swift`、`DeviceManager.swift` | 真实用户路径（从 `.app` 启动、嵌套 Host 权限）仍可能不同 | 按 BUILDING 清单在 `.app` 路径复测权限、启停、断线、清理 |
| **P2** | `VirtualDisplayProvider`/`DisplayConfiguration`/`DisplayInfo` 未实现 | `VirtualDisplay.swift` 是具体类；`Session` 直接持有 | 不满足目标架构，测试/替换不便 | M0-003 确定是否作为 V1 前置；先抽值类型与协议，不改变行为 |
| **P2** | 显示器身份 `0x4A44/1/1` 在 Host/GUI 重复硬编码 | `VirtualDisplay.swift:9`、`DisplayArranger.swift:20` | 维护时易不一致 | 抽共享常量/小模块；GUI 引用同一真源 |
| **P2** | 私有 header `width/height` 用 `NSUInteger`，运行时为 32 位 `I` | `CGVirtualDisplayPrivate.h`；runtime 自省 | ABI 类型不匹配，虽当前尺寸范围不易触发 | 改为 `uint32_t`/`unsigned int` 并增加 selector 检查 |
| **P2** | 无自动化测试与协议测试向量；`protocol/test-vectors` 不存在 | 工程内仅 `SelfTest` 合成回环；未发现测试 target/case | 回归风险高，协议 bug 无法自动捕获 | 先补 Protocol/CONFIG 编解码向量、Annex B、InputInjector 单元测试；再补 Android 单元测试 |
| **P2** | 文档/版本漂移与缺失文档 | README 仍写协议 v2；BUILDING 仍写 VERSION=2；设备记录为 Android 15；计划状态示例重复；缺多份文档与 CHANGELOG | 误导后续开发/验收 | M0-003 统一 SPEC/PROTOCOL/README/BUILDING；更新计划状态；M1-001 初始化 Git 并建立基线 |
| **P2** | 无 Git 仓库、无根 `.gitignore`；参考目录是独立 git clone | 本次检查 JAndMac 根无 `.git` | 无法追踪改动、回滚或审计基线 | 用户确认后初始化 Git；明确是否将 `macextend/` 作为只读参考（子模块/忽略/保留） |
| **P2** | `selftest` 默认写 `/tmp/jandmac-selftest*.png` | `SelfTest.swift` | 非合成模式会把主屏内容留在临时目录 | 诊断结束清理或明确提示；长期应改为不落盘或受控临时目录 |
| **P2** | APK 未随包提供 MIT/第三方 notices | 仅根 `LICENSE`；Android 资源未见 notices | 正式分发时有许可证合规缺口 | 发布前在应用“关于/许可”或随包文件补 notices；保留现有 LICENSE |

### 关于 MacExtend 特定 bug 的判定

- 原版 `maxPixels == 最大模式像素`、4 s 超时、3 s 全程读超时、立即上屏等属于**参考实现的问题/旧行为**；当前 JAndMac 多数已修订，不应在差异报告中把它们算作 JAndMac 当前缺口。
- 当前 JAndMac 仍保留的同类问题是 `didStopWithError`/`terminationHandler` 只记日志、无认证、无运行时编码 fallback、无正式能力协商，以及旧 Host 兼容解析缺陷。

---

## 7. 建议保留的现有实现

以下内容建议作为后续重构/补测试时的“不可回退基线”：

### 7.1 视频与显示链路

1. **`FrameGate` 单帧在途 + 单 pending 槽**：保证旧帧不排队，编码/写 socket 期间只保留最新帧；比原版 3 帧队列更符合低延迟目标。保留并补压力测试/指标。
2. **Android vsync 最新帧渲染**：`VideoDecoder` 用 `Choreographer` 在下一个 vsync 仅上屏最新 buffer，丢弃旧 pending buffer；解决 SurfaceFlinger 旧帧堆积。
3. **HandlerThread + token 生命周期**：codec 创建/停止/释放、回调和 `Choreographer` 集中在解码 looper，迟到回调通过实例 token 忽略，避免生命周期竞态；应保留并加单元/仪器测试。
4. **解码器选择与回退**：硬件解码优先、低延迟优先；`KEY_LOW_LATENCY` configure 失败回退标准模式；解码队列 3/30、溢出丢到下一个关键帧并请求关键帧。扩展能力探测时不要丢失这些行为。
5. **客户端光标覆盖层**：v2+ 能力位开启时，Host 不把指针烧进视频，`CURSOR` 传归一化坐标/形状，Android 用 `PopupWindow` 独立层绘制并穿透触摸；亮度自适应与 v3 pt 尺寸缩放解决了拖影/尺寸/深浅背景问题。保留 v1 降级路径。
6. **Android 侧 30 s 建屏宽限**：收到 CONFIG 前读超时 30 s、之后收紧到 3 s，直接解决“建屏慢导致重连循环”的现场问题；保留并文档化协议状态机。
7. **macOS 26.7.3 虚拟屏修订**：`maxPixels` 2× 余量、10 s 等待、首次失败重建、重连 `ensureOnline`、单方向模式、子进程 `set-mode`、固定身份记忆排列；这些是现场验证过的反直觉经验，必须保留并做版本矩阵回归。
8. **SCK 采集改进**：仅采目标 display、`queueDepth=2`、按能力控制 `showsCursor`、`lastBuffer` 重送、亮度采样；保留，同时把热路径同步采样纳入性能测试。
9. **Annex B 与编码参数**：硬件/低延迟优先、无 B 帧、参数集变化重发 CONFIG、强制关键帧、2 s GOP、自动码率公式；保留并补运行时 fallback 与能力检查。

### 7.2 输入与交互

10. **Host 侧手势状态机**：单击、双击点击计数、拖动阈值、长按 500 ms 右键、双指中点滚动、滚动亚像素余量、CANCEL 处理；当前分工与计划文字不同但实现合理，建议保留并同步计划/README，而不是为了贴合旧计划把逻辑迁回 Android。
11. **布局变化后 1.5 s 触摸静音**：避免在 GUI 排列显示器时手掌误触移动指针，是针对 JAndMac GUI 的必要补丁。
12. **Android TouchSender**：中点坐标、抬手排除离开手指、8 ms MOVE 限频、取消事件映射；保留并补多指/边界测试。

### 7.3 产品与工程流程

13. **GUI 全流程与资源自包含**：设备扫描/选择、按序列号操作 ADB、APK 安装、`adb reverse`、启动/清理 Activity、内嵌 Host/APK/adb、稳定签名证书、Host 权限探测与引导、日志面板与 `~/Library/Logs/JAndMac/host.log`。
14. **显示器排列画布**：扩展/镜像切换、吸附/拒绝重叠/贴合主屏、按序列号持久化、松手即应用；属于 JAndMac 超出参考项目的核心体验，应保留并补测试。
15. **GUI 的容错细节**：设备缺失连续两次才停止、运行中不杀 adb server、ADB 错误限频、启动 generation token 防陈旧回调、退出清理；这些反映真实 ADB/TCC 问题，不应简化掉。
16. **脚本与诊断**：`check-setup.sh`、`doctor`、`selftest`、`run/stop`、构建打包脚本、`JANDMAC_ROOT`/资源定位回退；保留并扩展协议测试/性能脚本。

---

## 8. 建议的后续顺序（待用户确认，不自动执行）

1. **用户评审并确认本报告与 `REFERENCE_ANALYSIS.md`**，正式关闭 M0-001。
2. **执行 M0-002 原版运行时测试**（设备已连接）：
   - 先做隔离副本/记录 `git status`，构建原版 Host + Android；
   - 验证原版在 macOS 26.7.3 的虚拟屏创建（预计 `maxPixels` 等值会失败，用 `--scale` 对照，不改原版源码后声称通过）；
   - 若原版可用，再跑 adb reverse/端到端/触摸/重连并记录日志、设备版本、性能与限制；
   - 无论如何将实际命令、结果、失败原文保存为独立运行记录（如 `docs/M0-002-RUNTIME.md`）。
3. **M0-003 架构与协议决策**（建议先处理与实现冲突最大的项）：
   - 协议基线：承认 5 字节头 + v3 并回写 `SPEC.md`/新增 `docs/PROTOCOL.md`，还是重新设计 18 字节头；
   - 旧 Host 兼容范围与修复方式（在 CONFIG 前获得版本/能力，或收缩兼容承诺）；
   - 应用层认证模型（token 如何由 GUI/ADB 传给 Activity、超时、失败反馈）；
   - 编解码能力协商与 HEVC→H.264 运行时 fallback；
   - 失败恢复状态机（SCK 停止、显示器终止、编码器失败、睡眠唤醒）；
   - UI 形态确认（窗口 vs 菜单栏；Android 是否补等待/错误界面）；
   - 支持矩阵（macOS 14/15/26.x、Intel 是否在 V1 范围）。
4. **先修 P0/P1 缺陷并补最小测试**，再进入大规模产品化：协议编解码测试向量、旧 Host 兼容回归、CONFIG 解析、路径/状态机测试。
5. **补齐工程基线**：初始化 Git、根 `.gitignore`、`ARCHITECTURE.md`、`PROTOCOL.md`、`PERFORMANCE.md`、`INSTALLATION.md`、`TROUBLESHOOTING.md`、`CHANGELOG.md`，统一 README/BUILDING/SPEC/计划状态。
6. **真机验收与性能测试**：按 BUILDING 清单复测旋转/镜像/排列/触摸/重连/清理/TCC；再做 1/4/8 小时、P95 延迟、丢帧、CPU/内存测试并记录实际值。

---

## 9. 本次交付验收对照

| 交付要求 | 结果 |
|---|---|
| 当前实现进度评估 | 已给出总体判定与 M0–M7 里程碑矩阵（§3） |
| 与 SPEC/DEVELOPMENT_PLAN 差异 | 已给出协议、架构、安全、恢复、编解码协商、UI、NFR 差异（§5） |
| 与 MacExtend 差异 | 已给出架构/实现对照与可复用/不可照搬清单（§4） |
| 源码级问题清单 | 已按 P0/P1/P2 列出问题、证据、影响与方向（§6） |
| 当前实现保留建议 | 已列出视频、输入、产品流程的保留基线（§7） |
| 后续建议 | 已给出 M0-002/M0-003 与修复顺序（§8） |
| 未越界实施 | 未修改任何源码、协议、架构或 `macextend/` 参考目录；仅新增两份文档 |

---

## 10. 已知限制

- 本报告基于源码阅读、已有现场注释/历史验证记录与有限本机检查；未重新运行完整投屏或原版 MacExtend。
- 对 GUI 行为、TCC 归属、真实端到端性能和恢复时间的判断，必须通过后续真机测试确认。
- 具体修复方案（协议版本协商、认证、状态机、Provider 抽象）尚未经用户决策，本报告只提出选项与影响，不代替 M0-003 架构确认。
- `DEVELOPMENT_PLAN.md` 状态未在本任务中修改，避免在未确认前改写项目计划；其重复/过期状态应在后续统一整理。

---

**报告结束。等待用户确认后再决定是否开始 M0-002、M0-003 或任何实现变更。**
