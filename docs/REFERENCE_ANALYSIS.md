# JAndMac 参考项目技术分析报告（M0-001）

**日期：** 2026-12-30  
**任务：** M0-001 — Repository Inspection / MacExtend Source Analysis  
**参考基线：** `parag/macextend`，commit `909a57c2ed9e1a8082e91e9c6ca7e799906b8d98`（tag `v1.0.0`，2026-11-30）  
**分析对象：** `macextend/` 原始源码、JAndMac 当前实现、macOS 26.7.3 运行时与已安装 SDK  
**结论性质：** 源码阅读、SDK 符号检查、Objective-C runtime 自省、环境检查。未运行原版 MacExtend 端到端会话；未重新执行虚拟显示器创建。M0-002 的运行结果需单独记录。

> 关联文档：当前实现与计划/Spec/MacExtend 的差异、进度和保留建议见 [`IMPLEMENTATION_GAP_REPORT.md`](IMPLEMENTATION_GAP_REPORT.md)。

---

## 1. 执行摘要

1. **MacExtend 是一个小而完整的参考实现。** Host 约 1,285 行 Swift，Android 约 545 行 Kotlin，只使用 Apple/Android 平台 SDK 与 Kotlin 标准库，无第三方运行时依赖。
2. **可直接参考的部分**：Host 侧的 `CGVirtualDisplay` 隔离方式与模式切换经验、ScreenCaptureKit 单显示器采集配置、VideoToolbox 硬件低延迟编码参数、Annex B 转换、`InputInjector` 手势状态机、`selftest`/`doctor` 诊断思路、`adb reverse` 启动流程；Android 侧的 MediaCodec Surface 输出结构、`TouchSender`、基本协议序列化。
3. **不能原样照搬的部分**：
   - 原版 `VirtualDisplay.swift` 在 macOS 26.7.3 上存在高概率注册失败风险：`maxPixelsWide/High` 与最大模式像素尺寸相等，按 JAndMac 现场记录（`docs/BUILDING.md`、`VirtualDisplay.swift` 注释），26.7.3 要求严格大于，否则注册可能一直不返回。
   - 原版虚拟显示器等待只有 4 秒且无重试；手机端进入会话后固定 3 秒读超时，会在建屏期间断开并重连。
   - 原版 Host 视频帧队列最多 3 帧，Android 端收到输出 buffer 立即 `releaseOutputBuffer(..., true)`，会产生旧帧堆积。
   - 原版把鼠标光标烧进视频，快速移动时存在拖影；Android 端强制 `preferredDisplayModeId = fastestMode()`。
   - 原版没有应用层认证、编解码 profile/level/分辨率能力协商，也没有采集流停止或系统终止虚拟显示器后的恢复路径。
4. **CGVirtualDisplay 的核心风险是行为随 macOS 版本变化，而不是符号缺失。** 已安装的 13.3 / 14.4 / 26.5 / 27.0 SDK 的 `CoreGraphics.tbd` 均导出 `CGVirtualDisplay` 相关 Objective-C 类；当前 macOS 26.7.3 运行时也能找到类和主要 selector。但 26.7.3 对 `maxPixels` 的要求与 26.2 不同，且私有 API 无公开文档、不能上架 Mac App Store。
5. **当前 JAndMac 已明显超出参考实现的原始范围。** 已有协议 v3、客户端光标覆盖层、latest-frame-wins、自动码率、GUI 与显示器排列。因此后续不应按“从零复刻 MacExtend”推进；应以现有实现为基线，补齐文档、测试、Git 版本管理和缺失的可靠性路径。
6. **M0-002 现在具备真机前提。** 本机已连接一台 OnePlus 平板（型号 `OPD2413`，Android 16 / API 36，物理分辨率 2400×3392，density 420），但本次任务未执行原版 MacExtend 的构建/运行测试；仍需按 §11 单独执行并保存日志。

---

## 2. 基线与环境

### 2.1 MacExtend 基线

| 项目 | 结果 |
|---|---|
| 仓库状态 | 本地 clone，`HEAD = 909a57c2ed9e1a8082e91e9c6ca7e799906b8d98`，`git status --short` 为空 |
| 版本 | `v1.0.0`（2026-11-30） |
| 代码规模 | Host Swift 约 1,285 行；Android Kotlin 约 545 行 |
| macOS 目标 | `Package.swift` 声明 macOS 14+ |
| Android 目标 | `minSdk 31`（Android 12）, `compileSdk/targetSdk 35` |
| Host 结构 | `main.swift` 作为命令入口（`run` / `display` / `selftest` / `doctor` / `set-mode`） |
| 第三方依赖 | 无 Swift Package、无 AndroidX、无外部 Kotlin 库 |
| 上游验证记录 | `CHANGELOG.md`：macOS 26.2 / M4 Pro、Android 15 模拟器；1.0.0 记录 OnePlus Open（Android 16）真机验证 |
| 许可证 | MIT，`Copyright (c) 2026 Parag Arora` |

### 2.2 当前开发环境

| 检查项 | 结果 |
|---|---|
| macOS | 26.7.3（Build 25G342） |
| 架构 | arm64，Apple M1 Pro |
| Xcode | 27.0（Build 27A266a） |
| Swift | Swift 6.4（swiftlang-6.4.0.34.1） |
| SDK | `MacOSX.sdk`（Xcode 27.0）；另安装 CommandLineTools 13.3 / 14.4 / 26.5 / 27.0 SDK |
| Java | `scripts/env.sh` 可定位 Temurin 17（`jdk-17.0.21.1+2/Contents/Home`） |
| Android SDK | `~/Library/Android/sdk`，已有 `platforms;android-35`、`build-tools;35.0.0`、`platform-tools` |
| ADB | 可用（`platform-tools/adb`，Homebrew `/opt/homebrew/bin/adb` 也存在） |
| 显示器 | 当前仅内置 Color LCD，无外接显示器 |
| 已连接 Android 设备 | `585f1ce9`，OnePlus `OPD2413`，Android 16（SDK 36），`wm size` 2400×3392，`wm density` 420，支持刷新率 30/48/50/60/90/120/144 Hz |
| 设备上 JAndMac 客户端 | `dev.jandmac` versionName 1.0 / versionCode 1，安装于 2026-12-29 20:09；当前无 `adb reverse` 映射 |
| JAndMac 权限自检 | 当前终端下 `jandmac doctor` 报告 Screen Recording、Accessibility、硬件 HEVC/H.264、`CGVirtualDisplay` 均 OK |
| 构建产物 | `host-mac/build/JAndMacHost.app`、`build/JAndMac.apk`、`gui-mac/build/JAndMac.app` 已存在 |
| 版本控制 | `JAndMac/` 不是 Git 仓库 |

> 说明：`README.md` / `docs/BUILDING.md` 中记录的验证设备为“OPPO OPD2413，Android 15，3392×2400”；本次实际读取到的是“OnePlus OPD2413，Android 16，2400×3392（竖屏）/ 420 dpi”。分辨率差异来自横竖屏读取方向，Android 版本记录与实机不一致，需在差异报告中跟踪。

### 2.3 JAndMac 当前状态摘要

- Host 约 1,740 行 Swift，GUI 约 3,006 行 Swift，Android 约 956 行 Kotlin。
- 已实现：`CGVirtualDisplay` 创建/调整/延迟重试、ScreenCaptureKit 采集、VideoToolbox 编解码、Annex B、协议 v1/v2/v3、ADB Reverse、MediaCodec Surface 解码、客户端光标覆盖层、触摸手势注入、旋转 RESIZE、连接重连宽限期、GUI 设备管理/显示器排列/镜像模式。
- 缺失或未闭环：M0-002 原版运行测试、M0-003 架构文档、Git 初始化、计划要求的多数文档、协议测试向量、自动化测试、性能与长期稳定性记录、若干故障恢复路径。
- 详细的进度与差异见 `IMPLEMENTATION_GAP_REPORT.md`。

---

## 3. MacExtend 架构

### 3.1 Host 模块依赖

```text
MacExtend (executable)
├── main.swift
│   ├── Config
│   ├── Session
│   └── SelfTest
├── Session
│   ├── Server
│   │   └── Protocol
│   ├── VirtualDisplay ──► CGVirtualDisplayPrivate
│   │                         └── CoreGraphics 私有 ObjC 类
│   ├── Capturer ─────────► ScreenCaptureKit + CoreMedia
│   ├── Encoder ──────────► VideoToolbox + CoreMedia
│   ├── AnnexB ───────────► CoreMedia
│   └── InputInjector ────► ApplicationServices / CoreGraphics
└── SelfTest
    ├── Encoder + AnnexB
    ├── ScreenCaptureKit
    ├── VideoToolbox
    └── ImageIO / UniformTypeIdentifiers
```

### 3.2 Android 模块依赖

```text
MainActivity
├── Connection
│   ├── Protocol
│   └── VideoDecoder
│       └── MediaCodec + Surface + HandlerThread
├── TouchSender ──► Protocol
└── SurfaceView / SurfaceHolder
```

JAndMac 当前额外增加：

```text
Connection ──► CursorState ──► MainActivity ──► CursorView（PopupWindow）
```

### 3.3 会话生命周期

```text
Host: listen 127.0.0.1:27183
        │
Phone: adb reverse tcp:27183 tcp:27183
        │
Phone: TCP connect + HELLO(version, width, height, dpi, maxFps, codecMask)
        │
Host: 选择 codec/fps
      → 创建/调整 CGVirtualDisplay
      → 启动 ScreenCaptureKit
      → 创建 VideoToolbox 编码器
      → 首个关键帧前发送 CONFIG
      → 持续发送 FRAME
        │
Phone: CONFIG → 创建/重配 MediaCodec → FRAME → SurfaceView
        │
Phone: TOUCH / KEYFRAME_REQUEST / PING / RESIZE
Host:  CGEvent / 强制关键帧 / PONG / 重建显示模式与流
        │
断开: Host 停止流，保留虚拟显示器 10 s 等待重连
退出: Host 发送 BYE → 停止采集/编码 → 释放虚拟显示器
```

### 3.4 线程与缓冲模型

| 位置 | MacExtend 做法 | 评价 |
|---|---|---|
| 监听/接收 | 独立线程阻塞 `recv`；`SO_RCVTIMEO = 3 s` | 简单；但虚拟显示器注册慢时无任何下行消息，会误判连接死亡（JAndMac 用客户端 30 s 握手宽限规避） |
| 写入 | 单一串行 `writeQueue` | 保证不交错；控制消息与视频帧共用队列，存在排队 |
| Host 视频队列 | 非关键帧上限 3 帧；关键帧可越限入队 | 有界但不严格（关键帧可增长），会阻塞在旧帧之后 |
| Session 状态 | 单一串行 queue | 清晰，适合参考 |
| 采集 | 串行 capture queue；编码器在该队列执行 | 简单；遇到编码阻塞会反压采集 |
| Android 解码 | 单 `HandlerThread` + MediaCodec 异步回调；队列 8（启动阶段 60） | 队列有界；输出 buffer 立即上屏，容易在 SurfaceFlinger 堆积 |
| Android 网络 | reader 线程 + 单线程 writer | 直接；每帧创建新 `ByteArray` |

---

## 4. 视频链路逐段分析

### 4.1 虚拟显示器（`VirtualDisplay.swift`）

原版关键流程：

1. 检查 `NSClassFromString("CGVirtualDisplay") != nil`。
2. 构造 `CGVirtualDisplayDescriptor`：
   - `setDispatchQueue(queue)`
   - `name`
   - `maxPixelsWide/High = longSide`，其中 `longSide = hiDPI ? 2 × ceil(max(w,h) / scale) : max(w,h)`
   - `sizeInMillimeters = 像素 × 25.4 / dpi`
   - 固定身份：`vendorID = 0x4D45`、`productID = 1`、`serialNum = 1`
   - `terminationHandler` 仅打印日志
3. `CGVirtualDisplay(descriptor:)` 创建对象。
4. 构造 `CGVirtualDisplaySettings`：
   - `hiDPI = 1/0`
   - 只列出一个模式 `CGVirtualDisplayMode(width: height: refreshRate: 60)`
5. `applySettings`。
6. `waitUntilOnline`：最多约 4 秒（80 × 50 ms），轮询 `CGGetActiveDisplayList`；若当前模式不匹配，则启动子进程 `macextend set-mode`，由子进程调用 `CGConfigureDisplayWithDisplayMode` 并 `CGCompleteDisplayConfiguration(.permanently)`。
7. 重新创建/调整时再次 `applySettings`；失败则销毁重建。

**已从源码/现场记录确认的语义：**

- `hiDPI = 1` 时 `CGVirtualDisplayMode` 的宽高是**点**，实际 backing 为 `points × 2` 像素。
- macOS 会为同一模式列出 1× 重复项，并可能默认选中 1×；必须显式选择 `pixelWidth == width × factor` 的精确模式。
- 同时提供横竖两种模式会导致旋转长期返回 `CGError 1001`；每次只提供一个方向。
- 在主进程中调用 `CGConfigureDisplayWithDisplayMode` 会让该进程的 CoreGraphics 视图缓存变旧；因此切换模式必须放到短命子进程。
- 固定 vendor/product/serial 让 macOS 记住显示器排列与模式。
- **macOS 26.7.3 现场结论：** `maxPixelsWide/High` 必须严格大于最大模式像素；相等会令注册挂起。JAndMac 因此改为 2× 余量、等待 10 s、失败重建一次，并增加重连时的 `ensureOnline` 校验。原版未包含这些修订。

**风险判断：** 原版默认 `--hidpi --scale 2.0` 时 `maxPixels` 恰好等于最大模式像素。在 macOS 26.7.3 上预计（需 M0-002 实测确认）会超时失败。这是参考实现与当前系统的版本差异，不应视为 JAndMac 的缺陷。

原版的其余缺口：

- `terminationHandler` 只打印日志，不通知 Session；系统若终止显示器，流不会停止或重建。
- `destroy()` 只把 `display` 引用置 nil，无显式销毁 API；依赖最后一个强引用释放。
- `resize` 失败后销毁重建，没有“等待重连保留对象”的在线校验（JAndMac 已加）。

### 4.2 ScreenCaptureKit（`Capturer.swift`）

原版配置：

```swift
SCContentFilter(display: display, excludingWindows: [])
cfg.width / cfg.height = 采集像素尺寸
cfg.minimumFrameInterval = CMTime(value: 1, timescale: fps)
cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
cfg.queueDepth = 4
cfg.showsCursor = true
cfg.capturesAudio = false
```

- 通过 `SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)` 按 `displayID` 找 `SCDisplay`，最多重试 20 次、每次 100 ms。
- 只处理 `type == .screen`、有效 sample buffer 且附件状态为 `SCFrameStatus.complete` 的帧；跳过 `.idle` 等状态。
- 保存 `lastBuffer`，供手机 `KEYFRAME_REQUEST` 时在屏幕静止场景下重送图像。
- 停止时 `stopCapture()` 并清空 `lastBuffer`。
- `SCStreamDelegate.stream(_:didStopWithError:)` **仅记录错误日志**，不会通知 Session、重建 stream 或通知手机。
- 无音频采集。

**评价：**

- 直接过滤目标虚拟显示器，不会误采主屏；NV12 直接进入 VideoToolbox，避免 CPU 转换，应保留。
- `queueDepth = 4` 偏保守；JAndMac 改为 2 并配合 latest-frame-wins 更符合低延迟目标。
- 最大生产缺口是**采集流异常停止无恢复**（原版和 JAndMac 目前都只有日志）。
- `lastBuffer` 为 IOSurface 引用，长时间持有占用一个采集 buffer；应在停止/重建时释放（当前已清空）。
- JAndMac 新增的 `luminance(nx:ny:)` 在 capture queue 上 `queue.sync` 读取 Y 平面；调用频率约 16 Hz，当前负载很小，但属于采集热路径同步操作，应在真机验证时观察对采集帧率的影响。

### 4.3 VideoToolbox 与 Annex B（`Encoder.swift` / `AnnexB.swift`）

原版关键配置：

- `VTCompressionSessionCreate`
- `kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder = true`
- 优先 `kVTVideoEncoderSpecification_EnableLowLatencyRateControl = true`；创建失败则去掉该项重试
- `RealTime = true`
- `AllowFrameReordering = false`（禁用 B 帧）
- `ExpectedFrameRate = fps`
- `AverageBitRate = bitrate`
- `DataRateLimits = [bitrate × 1.5 / 8, 1.0]`
- `MaxKeyFrameInterval = fps × 10`（约 10 秒 GOP）
- Profile：HEVC `kVTProfileLevel_HEVC_Main_AutoLevel`；H.264 `kVTProfileLevel_H264_High_AutoLevel`
- 通过 `kVTEncodeFrameOptionKey_ForceKeyFrame` 强制关键帧

`AnnexB`：

- 从 `CMSampleBuffer` 的 format description 提取 HEVC 的 VPS/SPS/PPS 或 H.264 的 SPS/PPS。
- 将 AVCC/HVCC 长度前缀 NAL 转为 `00 00 00 01` 起始码 Annex B。
- 关键帧且参数集变化时触发 CONFIG 重建。
- PTS 从 sample buffer 的 `presentationTimeStamp` 转微秒。
- `isKeyframe` 在缺少 `NotSync` 附件时默认 `true`（异常 sample 可能误判）。

**评价：**

- 硬件编码、低延迟、无 B 帧、Annex B 方向正确，可直接复用。
- `hardwareAvailable` 仅用 1920×1080 查询编码器，不代表目标分辨率/帧率/码率一定能创建；需要在真实分辨率上运行时验证，并在创建失败时考虑 H.264 fallback（原版和 JAndMac 当前都未在运行时回退）。
- 原版 10 秒 GOP 与 SPEC 的“约 1 秒”目标不符；JAndMac 改为 2 秒是折中。
- 原版日志较完整，JAndMac 延续并增加了码率来源/低延迟状态。

### 4.4 Android MediaCodec 与渲染（`VideoDecoder.kt` / `MainActivity.kt`）

原版：

- 异步 `MediaCodec` 回调，输出到 `Surface`。
- `MediaFormat`：
  - H.264：`csd-0` = SPS、`csd-1` = PPS
  - HEVC：`csd-0` = Annex B 参数集整体
  - `KEY_LOW_LATENCY = 1`、`KEY_PRIORITY = 0`、`KEY_OPERATING_RATE = Short.MAX_VALUE`
- 帧队列上限 8；首帧输出前放宽到 60。
- 队列溢出清空队列，丢弃到下一个关键帧，并请求关键帧。
- `onError` 重建 codec 并请求关键帧。
- `onOutputBufferAvailable` 直接 `releaseOutputBuffer(index, true)`，没有 vsync 节奏控制。
- `MediaCodec.createDecoderByType` 由系统选择 codec。
- 未读取 `CodecCapabilities` 的宽高、帧率、码率、profile/level 上限。
- `MainActivity` 通过 `preferredDisplayModeId = fastestMode()` 强制最高刷新率。

**评价：**

- 只适合作为最小功能参考，不应照搬渲染策略。
- “立即上屏”会在 SurfaceFlinger 堆积旧帧；JAndMac 用 `Choreographer` 在下一个 vsync 只上屏最新 buffer，并在新帧到达时丢弃旧 pending buffer，是正确方向。
- JAndMac 将 codec 生命周期（create/stop/release）、回调和 `Choreographer` 移到独立 `HandlerThread`，通过 token 过滤迟到回调，避免锁竞争和生命周期竞态，应保留。
- JAndMac 优先选择硬件且声明 `FEATURE_LowLatency` 的 codec，并在 `KEY_LOW_LATENCY` configure 失败时回退到标准模式，比原版稳健。
- 仅检查 MIME 与硬件标志，不足以证明某分辨率/帧率/profile 可解码；需后续补充能力探测与运行时失败回退。
- 强制最高刷新率改为 `Surface.setFrameRate(fps, FRAME_RATE_COMPATIBILITY_FIXED_SOURCE)` 更合理，但仍需目标设备验证。

### 4.5 视频链路风险汇总

| 风险 | 原版表现 | 影响 | JAndMac 当前状态/建议 |
|---|---|---|---|
| 虚拟显示器注册失败 | `maxPixels` 与模式像素相等；4 s 超时 | 会话无法开始 | JAndMac 已加 2× 余量、10 s 等待、重建 + `ensureOnline`；仍需多 macOS 版本回归 |
| 建屏期间读超时 | 手机 3 s 无数据即断开重连 | 重连循环，永不收敛 | JAndMac 手机端收到 CONFIG 前 30 s、之后 3 s；应写入协议/状态机文档 |
| 采集流异常停止 | delegate 仅打日志 | 黑屏但流状态看似仍在 | **未修复**，需 Session 监听并重建/报错 |
| 编码器创建失败 | 直接失败/BYE | 无法降级 | **未修复**，建议运行时 H.264 fallback |
| Android 解码能力不足 | 只查 MIME + 硬件标志 | 高分辨率/码率下 configure 失败 | 部分改善（硬件+低延迟优先、低延迟回退）；缺 profile/level/分辨率能力探测 |
| 旧帧堆积 | Host 3 帧队列 + Android 立即上屏 | 端到端延迟累积 | JAndMac 已改为 FrameGate（单帧在途）+ vsync 最新帧；待压力测试 |
| 关键帧恢复 | 有 KEYFRAME_REQUEST，但依赖采集/编码正常 | 损坏后花屏时间较长 | JAndMac 补了 `lastBuffer` 重送、写失败/编码失败请求关键帧；缺超时重建 |
| 光标拖影 | 光标烧进视频 | 快速移动时出现多个残影 | JAndMac v2+ 独立 `CURSOR` 覆盖层；v1 保留旧行为 |
| 无应用层认证 | 任何能连 localhost:27183 的进程可发 HELLO/TOUCH | 未授权输入或伪造会话 | **未修复**，见 §5.4 |

---

## 5. 传输、ADB Reverse 与协议

### 5.1 ADB Reverse

参考脚本流程：

```bash
adb reverse tcp:27183 tcp:27183
adb shell am start -n local.macextend/.MainActivity --ei port 27183
# 停止
adb reverse --remove tcp:27183
adb shell am force-stop local.macextend
```

- `adb reverse tcp:27183 tcp:27183` 在 Android 设备的 `127.0.0.1:27183` 监听，通过 ADB USB 通道转发到 Mac 的 `127.0.0.1:27183`。
- Host 只绑定 `127.0.0.1`，不暴露局域网端口。
- 反向映射存在于 adb server 进程内；拔线、设备重启、adb server 重启、`adb reverse --remove` 都会失效。
- 多设备时必须用 `-s <serial>` 指定；原版 `scripts/env.sh` 的 `require_phone` 只接受恰好一台已授权设备。JAndMac GUI 已支持设备下拉选择与按序列号操作。
- USB 调试授权只证明电脑被允许调试设备，不证明连接 localhost 端口的 Android App 是 JAndMac 客户端。

### 5.2 MacExtend 协议 v1

所有整数大端。消息帧：

```text
+--------+-----------------+---------------------+
| type   | length          | payload             |
| u8     | u32             | length bytes        |
+--------+-----------------+---------------------+
```

最大普通消息 16 MiB；未知类型断开连接。没有 Magic、Flags、Sequence、Checksum 或应用层认证。

| 方向 | Type | 名称 | Payload |
|---|---|---|---|
| Phone → Mac | `0x01` | HELLO | `u16 version=1, u16 width, u16 height, u16 dpi, u8 maxFps, u8 codecMask`（10 B） |
| Phone → Mac | `0x02` | RESIZE | `u16 width, u16 height, u16 dpi`（6 B） |
| Phone → Mac | `0x03` | TOUCH | `u8 action, u8 pointerId, u8 pointerCount, u16 x, u16 y`（7 B） |
| Phone → Mac | `0x04` | KEYFRAME_REQUEST | 空 |
| Phone → Mac | `0x05` | PING | `u64 monotonicMicros`（8 B） |
| Mac → Phone | `0x81` | CONFIG | `u8 codec, u16 width, u16 height, Annex B 参数集` |
| Mac → Phone | `0x82` | FRAME | `u8 key, u64 ptsMicros, Annex B access unit` |
| Mac → Phone | `0x85` | PONG | `u64 echoedMicros`（8 B） |
| Mac → Phone | `0x86` | BYE | 空 |

约定：`codecMask` bit0 = H.264，bit1 = HEVC；`codec` 1 = H.264，2 = HEVC；`TOUCH` 的 x/y 归一化到 `0..65535`。

### 5.3 JAndMac 协议 v2 / v3 增量（以当前源码为准）

| 变化 | 内容 | 位置 |
|---|---|---|
| HELLO 扩展 | 在 v1 的 10 字节后增加 `u8 capabilities`；bit0 = cursor overlay，v2/v3 为 11 字节 | `host-mac/.../Protocol.swift:51-56`、`client-android/.../Protocol.kt:39-42` |
| CONFIG v2 | 在尺寸后增加 `u8 fps` | `Protocol.swift:85-98` |
| CONFIG v3 | 再增加 `u16 displayWpt, u16 displayHpt`（虚拟显示器点尺寸） | 同上 |
| CURSOR | 新增 `0x87`：`u8 visible, u8 shape, u16 x, u16 y`，坐标相对视频矩形归一化；shape 0 深色箭头 / 1 浅色箭头 | `Protocol.swift:114-122`、`Protocol.kt:67-73` |
| 兼容性 | Host 接受 HELLO version 1/2/3；按上报 version 构造 CONFIG；v1 手机仍走 `showsCursor=true` 且不发送 CURSOR | `Session.swift:174-204` |
| Android 客户端 | `Protocol.VERSION = 3`，始终按 v3 解析 CONFIG | `Protocol.kt:7`、`Connection.kt:116-139` |

**已发现的问题（需在 M0-003/后续修复决策）：**

- Android 客户端 `Connection.kt` 在解析 CONFIG 时使用全局 `Protocol.VERSION >= 3` 判断是否读取 `ptW/ptH`，而不是根据对端版本或协商结果；因此**新客户端连接旧 v1/v2 Host 时会错误解析 CONFIG**，`docs/BUILDING.md` 所称“双向向后兼容”不成立（仅 Host 兼容旧客户端）。
- `Protocol.swift` 顶部注释仍写“Wire protocol v2”，`Protocol.kt` 顶部注释写“Wire protocol v2”，但实际版本为 3。
- SPEC §7.2 提议的 18 字节头（Magic/Version/Type/Flags/Sequence/Length）与实现 5 字节头完全不同；必须统一 SPEC 或实现。

### 5.4 协议与安全缺口

1. **无应用层认证**：原版和 JAndMac 都没有 AUTH。只要 App 在运行，手机端任意有 INTERNET 权限的 App 或 Mac 本地任意进程都可连接 `127.0.0.1:27183`，发送 HELLO/TOUCH/RESIZE，从而控制 Mac 指针或触发虚拟显示器重建。ADB 授权并不限制 localhost 连接。
2. **无消息完整性/加密**：USB loopback 场景风险较低，但未来 Wi-Fi 模式不能沿用明文协议。
3. **参数校验不足**：Host 对 HELLO/RESIZE 的 width/height/dpi 未做合理范围校验；虽然 `UInt16` 限制上界，但 0 或极端值仍可能传入 `CGVirtualDisplay`/编码器；TOUCH action/坐标也没有显式范围校验。
4. **能力协商不足**：HELLO 只有 MIME bitmask，未携带模型、Android 版本、刷新率、profile/level/分辨率上限；CONFIG 无 ACK/ERROR，手机配置失败无法让 Host 降级。
5. **固定超时与恢复**：Host 读超时 3 秒；JAndMac 依靠手机每 1 秒 PING 保活。若手机端卡顿或 PING 调度延迟超过 3 秒，Host 可能断开。

---

## 6. 输入链路

MacExtend 的做法可直接参考：

- `TOUCH` 的 x/y 为相对于手机视频视图的 `0..65535` 归一化值。
- Host 在 `InputInjector` 中按 `CGDisplayBounds(displayID)`（全局点坐标）映射：

```text
px = bounds.minX + x / 65535 × bounds.width
py = bounds.minY + y / 65535 × bounds.height
```

- 手势状态机在 Host：
  - 单击 → 左键 down/up
  - 双击 → `mouseEventClickState = 2`
  - 拖动 → `leftMouseDown` / `leftMouseDragged` / `leftMouseUp`
  - 长按 ≥ 500 ms 且移动小于 slop → 右键 down/up
  - 双指移动 → 像素滚动事件，保留亚像素余量
- 通过 `CGEvent.post(tap: .cghidEventTap)` 注入；需要 Accessibility 权限。
- 手机端 `TouchSender` 发送所有手指的中点，MOVE 限频约 8 ms 一次；抬手时排除离开的手指，避免中点跳变。
- 依赖手机 `SurfaceView` 布局等于视频矩形；JAndMac 将 SurfaceView 布局成按比例适配的矩形，这一点保持正确。

JAndMac 新增：布局变化后 1.5 秒内静音触摸注入（`InputInjector.muteAfterLayoutChange`），避免拖动显示器排列时手掌误触移动指针；这是 GUI 场景的有效补丁。

**待改进：**

- TOUCH 没有时间戳与显示尺寸字段；SPEC 中列出的部分字段（timestamp、display dimensions）缺失。
- 手势识别放在 Host 而非 Android（与原计划 M4-002 的分工不同，但实现合理，建议保留，仅更新文档）。
- 没有针对注入失败/Accessibility 权限撤销的运行时提示（仅启动时检查并 view-only 降级）。

---

## 7. API 依赖清单

### 7.1 macOS Host

| 依赖 | 使用位置 | 性质/可用性 |
|---|---|---|
| `CGVirtualDisplay`、`CGVirtualDisplayDescriptor`、`CGVirtualDisplaySettings`、`CGVirtualDisplayMode` | `CGVirtualDisplayPrivate.h`、`VirtualDisplay.swift` | **未文档化私有 API**；通过 CoreGraphics 导出的 ObjC 类使用 |
| CoreGraphics：`CGGetActiveDisplayList`、`CGGetOnlineDisplayList`、`CGDisplayCopyDisplayMode`、`CGDisplayCopyAllDisplayModes`、`CGBeginDisplayConfiguration`、`CGConfigureDisplayWithDisplayMode`、`CGConfigureDisplayOrigin`、`CGConfigureDisplayMirrorOfDisplay`、`CGCompleteDisplayConfiguration`、`CGDisplayBounds`、`CGMainDisplayID`、`CGDisplayVendorNumber`、`CGDisplayModelNumber`、`CGDisplaySerialNumber`、`CGDisplayIsInMirrorSet`、`CGDisplayMirrorsDisplay`、`CGDisplayRegisterReconfigurationCallback` | Host 与 GUI | 公开 API |
| ScreenCaptureKit：`SCShareableContent`、`SCDisplay`、`SCContentFilter`、`SCStream`、`SCStreamConfiguration`、`SCStreamOutput`、`SCStreamDelegate`、`SCFrameStatus`、`SCScreenshotManager` | `Capturer.swift`、`SelfTest.swift` | 公开；SCK 主体 macOS 12.3+ |
| VideoToolbox：`VTCompressionSessionCreate`、`VTCompressionSessionPrepareToEncodeFrames`、`VTCompressionSessionEncodeFrame`、`VTCompressionSessionCompleteFrames`、`VTCompressionSessionInvalidate`、`VTSessionSetProperty`、`VTCopySupportedPropertyDictionaryForEncoder`、`VTDecompressionSessionCreate`、`VTDecompressionSessionDecodeFrame`、`VTDecompressionSessionWaitForAsynchronousFrames`、`VTDecompressionSessionInvalidate`、`VTCreateCGImageFromCVPixelBuffer` | `Encoder.swift`、`SelfTest.swift` | 公开 |
| CoreMedia：`CMSampleBuffer`、`CMFormatDescription`、`CMVideoFormatDescriptionGetHEVCParameterSetAtIndex`、`CMVideoFormatDescriptionGetH264ParameterSetAtIndex`、`CMVideoFormatDescriptionCreateFromHEVCParameterSets`、`CMVideoFormatDescriptionCreateFromH264ParameterSets`、`CMBlockBuffer*`、`CMClock*`、`CMTime` | 采集/编码/AnnexB/自测 | 公开 |
| ApplicationServices：`AXIsProcessTrusted`、`AXIsProcessTrustedWithOptions`、`CGEvent`、`CGEvent.post`、`CGEvent(scrollWheelEvent2Source:)`、`CGEvent.setIntegerValueField`、`CGEvent.location`、`CGWarpMouseCursorPosition` | `InputInjector`、`CursorTracker`、`main`、GUI | 公开；Accessibility 权限 |
| CoreGraphics 权限：`CGPreflightScreenCaptureAccess`、`CGRequestScreenCaptureAccess` | `Session.swift`、`main.swift` | 公开；Screen Recording 权限 |
| ImageIO、UniformTypeIdentifiers | `SelfTest.swift` | 公开 |
| Foundation、Darwin socket、Dispatch、OSLog | `Server`、`Session`、`Log` 等 | 系统库 |

### 7.2 Android Client

| 依赖 | 使用位置 | 性质 |
|---|---|---|
| `MediaCodec`、`MediaCodecList`、`MediaCodecInfo`、`MediaFormat`、`MediaCodec.BufferInfo`、`MediaCodec.Callback` | `VideoDecoder.kt` / `MainActivity.kt` | 公开 Android SDK |
| `Surface`、`SurfaceView`、`SurfaceHolder` | `MainActivity.kt`、`VideoDecoder.kt` | 公开 |
| `Choreographer`、`Handler`、`HandlerThread`、`Looper` | JAndMac 渲染/解码线程 | 公开 |
| `WindowInsetsController`、`WindowManager`、`PopupWindow`、`View`、`MotionEvent` | `MainActivity.kt`、`TouchSender.kt`、`CursorView.kt` | 公开 |
| `java.net.Socket`、`InetSocketAddress`、`DataInputStream`、`BufferedInputStream`、`OutputStream` | `Connection.kt` | JDK |
| `ExecutorService`、`AtomicReference`、`AtomicBoolean`、`CountDownLatch`、`ByteBuffer`、`ArrayDeque` | `Connection`、`VideoDecoder`、`MainActivity` | JDK |
| `android.permission.INTERNET` | `AndroidManifest.xml` | 唯一应用权限 |

未发现 AndroidX、Compose、Kotlin 协程库、第三方网络或解码库。

---

## 8. CGVirtualDisplay 私有 API 深度核查

### 8.1 证据来源

1. **SDK 导出存在：** 已安装的 `MacOSX13.3.sdk`、`MacOSX14.4.sdk`、`MacOSX26.5.sdk`、`MacOSX27.0.sdk` 的 `CoreGraphics.tbd` 均可检索到 `CGVirtualDisplay` 相关 ObjC 类导出。没有公开头文件，但符号可链接。
2. **运行时存在：** 2026-12-30 在当前 macOS 26.7.3 上通过 Objective-C runtime 自省确认 4 个类存在，并读取了方法/属性及类型编码。
3. **行为结论：** 来自 MacExtend `VirtualDisplay.swift`、`CHANGELOG.md`，以及 JAndMac `VirtualDisplay.swift` 注释、`README.md`、`docs/BUILDING.md` 中的现场记录。

### 8.2 运行时确认的接口形状（macOS 26.7.3）

| 类 | 确认的 selector / 属性 | 说明 |
|---|---|---|
| `CGVirtualDisplayMode` | `initWithWidth:height:refreshRate:`；带 `transferFunction:` 的变体；`width`、`height`、`refreshRate`、`transferFunction` | 运行时 `width`/`height` 类型编码为 `I`（32 位无符号），而 MacExtend/JAndMac header 声明为 `NSUInteger`（arm64 为 64 位） |
| `CGVirtualDisplaySettings` | `setHiDPI:`、`setModes:`；`rotation`、`refreshDeadline`、`isReference` | 后三者未被参考实现使用，行为未知，不应假定 |
| `CGVirtualDisplayDescriptor` | `setDispatchQueue:`、`setName:`、`setMaxPixelsWide:`、`setMaxPixelsHigh:`、`setSizeInMillimeters:`、`setVendorID:`、`setProductID:`、`setSerialNum:`、`setTerminationHandler:` 等 | 运行时同时存在 `serialNum` 与 `serialNumber` 属性；header 只声明 `serialNum` |
| `CGVirtualDisplay` | `initWithDescriptor:`、`applySettings:`、只读 `displayID`、`name`、`vendorID`、`productID`、`serialNum`、`hiDPI`、`maxPixelsWide`、`maxPixelsHigh`、`modes`、`queue`、`terminationHandler` 等 | 未发现公开的显式 `destroy` 方法；参考实现依赖释放最后一个强引用 |

**ABI 声明不一致：** `CGVirtualDisplayMode.width/height` 运行时为 `unsigned int`（32 位），header 用 `NSUInteger`。当前尺寸范围内通常不会出错，但属于未定义的类型不匹配；建议把 header 改为 `uint32_t`/`unsigned int`，并通过运行时自省校验 selector。

### 8.3 兼容性风险矩阵

| 风险 | 证据/触发条件 | 影响 | 缓解与验证 |
|---|---|---|---|
| 类或 selector 消失/改名 | 私有 API 无公开头；系统更新可能改动 | 创建失败或 `unrecognized selector` | `NSClassFromString` + `respondsToSelector:` 检查；失败给出明确错误并禁用扩展屏；每个 macOS 版本跑 doctor / 冒烟 |
| `maxPixels` 等于模式像素导致注册挂起 | macOS 26.7.3 现场记录；原版默认 2.0 缩放即等值 | 显示器不出现在活动列表，最终超时 | 使用 2× 余量；不要沿用原版公式；对 26.2 / 26.7.3 / 未来版本做回归 |
| HiDPI 语义与 1× 重复模式 | macOS 26.2 记录：模式尺寸为点，系统可能默认选 1× | 分辨率错误、文字模糊 | 读取 `CGDisplayCopyDisplayMode` 的 `width`/`pixelWidth` 校验；显式选择精确模式；校验失败报错 |
| 主进程切换模式后 CoreGraphics 缓存陈旧 | 26.2 记录：主进程调 `CGConfigureDisplayWithDisplayMode` 后看不到新列表，旋转失效 | 后续旋转/模式切换失败 | 在短命子进程执行模式配置；主进程消费结果；避免 50 ms 内反复启动子进程 |
| 同时提供双向模式 | 26.2 记录：同时列横竖模式会长时间 `CGError 1001` | 旋转卡住 | 每次 `applySettings` 只给目标方向一个模式；旋转通过重新 apply 完成 |
| WindowServer 注册延迟/拒绝 | 现场记录：销毁后立刻重建可能 >4 s；10 s 才较稳 | 会话启动失败、重连循环 | Host 等待 10 s、首次失败重建；客户端 CONFIG 前 30 s 超时；日志附活动显示器列表 |
| 固定 vendor/product/serial 的持久化副作用 | 固定 ID 让 macOS 记忆排列与模式 | 多设备/多实例时串位；与其他软件冲突 | 单设备阶段保留固定 ID；多设备阶段使用可区分 ID；Host 与 GUI 共享身份定义 |
| 系统终止虚拟显示器 | `terminationHandler` 当前仅打日志 | 流继续指向已消失的显示器，黑屏/报错 | 将终止事件上送 Session，停止采集/编码并按策略重建或报错 |
| 依赖最后一个强引用销毁 | `destroy()` 仅置 nil；其他对象持有引用时可能不消失 | 幽灵显示器、排列残留 | 单一所有权；清理路径统一；进程退出兜底；测试重复创建/销毁与崩溃恢复 |
| 仅 26.7.3 实测，14/15/Intel 未验证 | 当前环境 26.7.3 / M1 Pro；上游记录 26.2 / M4 Pro | 无法确认最低支持范围 | 声明“已验证版本矩阵”；在 14/15/Intel 实机做 `display` 冒烟；未验证不承诺兼容 |
| 私有 API 分发限制 | 无公开支持，无法通过 Mac App Store 审核；未来系统可能破坏 | 发布渠道与长期维护风险 | 仅本地/直接分发；README/安装文档明确说明；不承诺 App Store；保留故障降级与清晰错误 |
| Header 类型不一致 | `NSUInteger` vs 运行时 32 位编码 | 潜在 ABI 风险 | 改为 `uint32_t`；医生检查关键 selector 存在性 |

### 8.4 对 JAndMac 适配器设计的建议

当前代码已把私有 API 限定在 `CGVirtualDisplayPrivate` 与 `VirtualDisplay.swift`，方向正确。进一步建议：

1. 定义 `VirtualDisplayProvider` 协议（`create(configuration:)`、`update(configuration:)`、`destroy()`）与 `DisplayConfiguration`/`DisplayInfo` 值类型；Host 其他模块不得直接依赖 `CGVirtualDisplay` 类型。
2. 显示器身份常量（当前 `vendorID=0x4A44`、`productID=1`、`serialNum=1`）在 `VirtualDisplay.swift` 与 GUI `DisplayArranger.swift` 中重复硬编码；应抽取到共享位置，避免一侧修改导致 GUI 找不到显示器。
3. `doctor` 除 `NSClassFromString` 外，应检查关键 selector（`initWithDescriptor:`、`applySettings:`、`setDispatchQueue:`、`setModes:` 等）是否存在，并输出 macOS build、显示器注册状态与当前模式。
4. 将 `terminationHandler` 接入 Session 状态机，而不是只写日志。
5. 头文件中的 `width/height` 改为 `uint32_t`；不要使用运行时存在但未验证的 `rotation`、`refreshDeadline`、`isReference`、primaries 等属性。
6. 为 macOS 14 / 15 / 26.x 建立固定的兼容性验证矩阵；系统升级后先跑独立 `display` 冒烟，再进入完整会话。

---

## 9. 复用评估

| 模块/文件 | 结论 | 说明 |
|---|---|---|
| `VirtualDisplay.swift` + 私有 header | **不原样复用**；保留/继续使用 JAndMac 已修订版，并考虑重写为 Provider | 原版 `maxPixels` 等值、4 s 超时在 26.7.3 风险高；保留隔离思想；修正 header 类型与生命周期 |
| `CGVirtualDisplayPrivate` 封装方式 | **可直接复用** | 自定义 ObjC header + SwiftPM target 可行、无外部依赖；需做运行时 selector 检查 |
| `AnnexB.swift` | **可直接复用** | 参数集提取、Annex B 转换、NAL 切分清晰；补异常输入单元测试 |
| `Encoder.swift` | **复用并修订** | 硬件/低延迟/无 B 帧设置正确；调整 GOP（JAndMac 已做）、增加目标分辨率能力检查、H.264 fallback、编码器失败重建 |
| `Capturer.swift` | **复用并修订** | 单显示器过滤与 NV12 正确；保留 JAndMac 的 `showsCursor` 控制、`queueDepth=2` 与亮度采样；补 stream 异常恢复、buffer 生命周期与指标 |
| `Protocol.swift` | **复用框架，重新定义版本** | 分帧与解析可参考；与 SPEC 冲突必须解决；增加 AUTH、能力协商、错误响应、测试向量 |
| `Server.swift` | **复用骨架，替换背压** | loopback、TCP_NODELAY、单客户端、长度上限可保留；JAndMac 的 FrameGate + 写完成回调优于原版 3 帧队列；控制队列需有界/优先级明确 |
| `Session.swift` | **重新设计状态机** | 原版是 happy-path；需要显式状态、超时、采集/编码/显示器终止恢复、重连、清理 |
| `InputInjector.swift` | **可直接复用** | 手势状态机与 CGEvent 映射适合作为 V1 基线；补边界测试与权限失败路径 |
| `SelfTest.swift` | **复用为诊断工具** | 合成图像编解码回环很有价值；注意 `/tmp` 输出可能包含主屏内容，应清理或提示 |
| Android `VideoDecoder.kt` | **采 JAndMac 版本，不采原版渲染实现** | HandlerThread 生命周期、token、Choreographer 最新帧策略更安全；补能力探测与错误回退 |
| Android `Connection.kt` / `Protocol.kt` | **复用并修订** | 读循环、超时与重连清晰；保留 30 s/3 s 超时；修正对旧 Host 的 CONFIG 解析；补认证 |
| Android `TouchSender.kt` | **可直接复用** | 坐标归一化与 8 ms 限频合理；依赖 SurfaceView 布局等于视频矩形 |
| Android `MainActivity.kt` | **以 JAndMac 为准** | 原版强制最高刷新率；JAndMac 用 `Surface.setFrameRate`；弹出子窗口绘制光标已解决拖影 |
| GUI、显示器排列、设备管理 | **JAndMac 独有，参考项目没有** | 保留现有实现并补文档/测试，不按参考项目退化 |
| 构建脚本、ADB Reverse 流程、签名思路 | **可复用** | `env.sh`、`adb reverse`、`am start/force-stop`、稳定签名证书模式有效；多设备与 TCC 归属按 JAndMac 方案处理 |

**不应照搬的 MacExtend 决策：**

- 原版 `VirtualDisplay.swift` 的 `maxPixels` 构造、4 s 等待与无重试；
- 原版连接建立后固定 3 s 读超时；
- 默认 10 秒关键帧间隔；
- 默认把光标烧进视频；
- `preferredDisplayModeId = fastestMode()`；
- 仅靠 MIME 判断解码能力；
- 仅靠 3 帧写队列作为全部背压；
- 假设 localhost 端口上的客户端必然可信。

---

## 10. 许可证与合规

- MacExtend 使用 **MIT License**，`Copyright (c) 2026 Parag Arora`。
- MIT 允许使用、复制、修改、合并、发布、再许可和销售，条件是保留版权声明与许可声明。
- JAndMac 的 `LICENSE` 已保留 `Parag Arora` 版权并添加 JAndMac 修改声明；README 注明基于 macextend；原始 `macextend/` 目录原样保留。当前仓库内的合规基线正确。
- 后续若继续复制或改写 MacExtend 源码，必须保留 `LICENSE` 与原始版权声明，不能删除。
- 分发 APK 时应在应用内“关于/开源许可”或随包文档中提供 MIT 声明；当前仓库仅在根目录 `LICENSE`，APK 内未见独立 notices，正式发布前应补齐。
- `NotAMac` 是独立项目，JAndMac README 已声明未使用其代码；本报告亦未将其作为参考来源。
- 构建工具（Gradle / AGP / Kotlin）是构建依赖与语言运行时，若正式分发 APK，应按各自许可证补充 notices。
- `CGVirtualDisplay` 是私有 API，不受公开文档支持；不能上架 Mac App Store，需在 README/安装文档明确说明。

---

## 11. M0-002 执行建议

### 11.1 当前状态

M0-002 的**真机连接前置条件已满足**（`adb devices -l` 显示 `585f1ce9 device`，OnePlus OPD2413 / Android 16 / 2400×3392 / density 420）。但 M0-002 尚未执行：本任务未构建原版 MacExtend、未创建原版虚拟显示器、未运行原版端到端会话，因此不得将 M0-002 标记为 DONE。

建议拆为 M0-002a（Host 侧，可独立验证）与 M0-002b（真机端到端），最后合并记录。

### 11.2 M0-002a：原版 Host 构建与虚拟显示器验证

在隔离副本中执行，避免污染参考基线（或先确认原 `macextend/` 目录无未提交修改）：

```bash
cd /Users/xqiu012/Work/Dev/mac/macextend
git status --short
git rev-parse HEAD
sw_vers
uname -m
xcodebuild -version
source scripts/env.sh
./scripts/build-all.sh
./scripts/macextend.sh doctor
```

记录 `doctor` 的 macOS、权限、硬件编码器、`CGVirtualDisplay` 输出；记录是否成功构建 MacExtend.app 与 APK。

单独验证虚拟显示器（不依赖手机；注意先确认 JAndMac 未占用同一端口/显示器）：

```bash
# 原版默认配置（预计在 macOS 26.7.3 上可能超时失败）
./scripts/macextend.sh display --width 2400 --height 3392 --dpi 420

# 对照：改变 scale 让 maxPixels 大于最大模式像素
./scripts/macextend.sh display --width 2400 --height 3392 --dpi 420 --scale 1.5

# 对照：当前 JAndMac 的实现（同一台机器、同一参数）
./host-mac/build/JAndMacHost.app/Contents/MacOS/jandmac display --width 2400 --height 3392 --dpi 420
```

> 注：上述 2400×3392 / 420 dpi 来自当前连接平板的 `wm size` / `wm density`。原版脚本的 `--width/--height` 期望的是手机像素尺寸；按实际设备方向取值即可。

观察并记录：

- 是否在 4 秒内出现在 `system_profiler SPDisplaysDataType` 或 CoreGraphics 活动显示器列表；
- 是否出现 `virtual display ... did not reach the requested mode within 4 s`；
- 是否出现 `CGError 1001`、`set-mode` 子进程失败、1×/HiDPI 模式选择错误；
- `Ctrl+C` 后是否从系统显示器列表消失，是否留下幽灵显示器；
- 若原版默认失败而 `--scale 1.5` 或 JAndMac 成功，按“原版在当前 macOS 版本上的兼容性限制”记录，不要给原版打补丁后声称“原版通过”。

### 11.3 M0-002b：真机端到端验证

前置：

- 确保 JAndMac 当前未运行、`adb reverse --list` 为空；
- 记录设备信息（本次已采集）：`OPD2413`、Android 16/API 36、2400×3392、density 420、刷新率列表（最高 144 Hz）；
- 可选采集解码能力：`adb -s 585f1ce9 shell dumpsys media.player` 或后续在 Android 端上报 `VideoCapabilities`。

执行顺序：

1. 确认设备与清理残留：
   ```bash
   adb devices -l
   ./scripts/stop.sh   # 注意：这是 JAndMac 的清理脚本；也可手动确认无 jandmac 进程
   adb -s 585f1ce9 reverse --list
   ```
2. 原版构建后启动会话（脚本见 `macextend/scripts/run.sh`；若原版显示失败，按 M0-002a 的对照配置记录，不得用 JAndMac 结果冒充原版）：
   ```bash
   cd /Users/xqiu012/Work/Dev/mac/macextend
   source scripts/env.sh
   ./scripts/run.sh
   ```
3. 并行采集：
   ```bash
   adb -s 585f1ce9 reverse --list
   adb -s 585f1ce9 logcat -s MacExtend
   tail -f ~/Library/Logs/MacExtend/host.log
   system_profiler SPDisplaysDataType
   ```
4. 按 M0-002 验收项记录：
   - 原版项目构建完成（Host + Android）；
   - 真实扩展显示器被 macOS 识别，窗口可拖入；
   - 手机显示虚拟桌面；
   - 点击、拖动、双指滚动、长按右键；
   - 旋转/折叠触发 RESIZE，约 1 秒内恢复；
   - 拔线/重插后重连行为与 10 秒宽限期；
   - 停止后无残留反向端口、手机 Activity、幽灵显示器；
   - 记录实际 FPS、码率、丢帧、RTT、主观延迟与错误日志；
   - 记录原版已知问题：CONFIG 前 3 秒超时、10 秒 GOP、强制最高刷新率、光标拖影、采集/编码失败无恢复、无认证。

### 11.4 判定规则与当前结论

- **M0-002 DONE**：原版在当前 macOS + 真机上完成验收，或仅出现已记录的、与 JAndMac 已知修复一致的 macOS 兼容性限制，且用户确认接受。
- **M0-002 BLOCKED**：原版虚拟显示器在当前系统无法以任何不改代码的方式注册，且无法用 `--scale` 等参数绕过。
- 当前（本次任务结束时）：**NOT STARTED / READY（设备已连接，等待执行）**。
- 无论结果如何，应把实际命令、日志摘要、设备型号/Android 版本/macOS 版本、失败原文保存到报告或独立的运行记录（例如 `docs/M0-002-RUNTIME.md`）。

---

## 12. 留给 M0-003 的决策点

1. **协议基线**：承认当前 5 字节头 + v3 扩展并回写 `SPEC.md`/`docs/PROTOCOL.md`；还是按 SPEC 的 18 字节头重构？建议优先承认已运行协议，除非安全/演进需要强制升级。
2. **应用层认证**：是否在保留 v1/v2 兼容与“只接受授权会话”之间选择后者；设计 AUTH token 的生成、传递（如 `adb shell am start --es token`）、超时、失败处理。
3. **编解码能力协商**：HELLO 是否携带硬件解码器的分辨率/帧率/profile/level 上限；何时触发 H.264 fallback；CONFIG 是否需要 ACK/ERROR。
4. **VirtualDisplayProvider 抽象与身份共享**：是否拆分共享 Swift target 或共享常量，避免 GUI 硬编码 `0x4A44`；是否补齐 `DisplayConfiguration`/`DisplayInfo`。
5. **支持矩阵**：macOS 14/15/26.x 中哪些必须实测；Intel 是否列入 V1 验收。
6. **文档与版本控制**：M1-001 是否先初始化 Git、把当前实现作为基线提交，并补齐 `ARCHITECTURE.md`、`PROTOCOL.md`、`CHANGELOG.md` 等文档。
7. **兼容性声明**：修复/明确“Android v3 客户端连接旧 v1/v2 Host”的兼容范围，避免文档继续声称双向向后兼容。

---

## 13. M0-001 验收对照

| 验收项 | 状态 | 证据 |
|---|---|---|
| 理解 MacExtend 双平台架构 | 已完成 | 本报告第 3 节；源码阅读 |
| 文档化视频管线 | 已完成 | 本报告第 4 节 |
| 文档化传输协议 | 已完成 | 本报告第 5 节 |
| 识别私有 API 依赖 | 已完成 | 本报告第 7、8 节；SDK `.tbd` 与运行时自省 |
| 文档化许可证要求 | 已完成 | 本报告第 10 节 |
| 模块依赖图 | 已包含 | 第 3.1 / 3.2 节 |
| API 依赖清单 | 已包含 | 第 7 节 |
| 复用评估 | 已包含 | 第 9 节 |
| 风险清单 | 已包含 | 第 4.5 / 8.3 / 5.4 节 |
| 交付 `docs/REFERENCE_ANALYSIS.md` | 已完成 | 本文件 |

---

## 14. 本次实际执行的验证

- 阅读：`AGENTS.md`、`SPEC.md`、`DEVELOPMENT_PLAN.md`、`README.md`、`docs/BUILDING.md`、JAndMac Host/GUI/Android 源码、MacExtend Host/Android 全部源码、`CHANGELOG.md`、`docs/SPEC.md`、`README.md`、`LICENSE`。
- 环境：`sw_vers`、`uname -m`、`xcodebuild -version`、`swift --version`、`adb version`、`adb devices -l`、`system_profiler SPDisplaysDataType`。
- 设备：通过 `adb -s 585f1ce9 shell` 读取 `getprop`、`wm size`、`wm density`、`dumpsys display`、`dumpsys package dev.jandmac`、`reverse --list`。
- JAndMac：`scripts/check-setup.sh`（通过）；`jandmac doctor`（当前终端报告 Screen Recording / Accessibility / 硬件 HEVC/H.264 / `CGVirtualDisplay` OK）；`jandmac selftest --synthetic`（HEVC 与 H.264 合成画面 1920×1080 编码 → Annex B → VideoToolbox 解码 → PNG 回环通过）。
- SDK / 运行时：检查已安装 `MacOSX*.sdk` 的 `CoreGraphics.tbd` 对四个 `CGVirtualDisplay*` 类的导出；在 macOS 26.7.3 用 Objective-C runtime 读取类、属性/方法及类型编码。
- **未执行**：MacExtend 构建、原版 MacExtend 运行/虚拟显示器创建、原版端到端真机测试、JAndMac 完整投屏会话、JAndMac 旋转/镜像/重连真机复测、性能/长时间稳定性测试。以上不得表述为已验证。

---

**报告结束。M0-002 与 M1 不应在用户确认前自动开始。**
