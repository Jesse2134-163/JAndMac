# JAndMac M0-003 技术方向一致性审查

**日期：** 2026-12-30  
**审查基线：** Git `main` 提交 `35ae202`（工作区在撰写本报告前干净）  
**关联文档：** [`REFERENCE_ANALYSIS.md`](REFERENCE_ANALYSIS.md)（M0-001）、[`IMPLEMENTATION_GAP_REPORT.md`](IMPLEMENTATION_GAP_REPORT.md)（进度与差距报告）  
**审查性质：** 只读审查；不修改源码、`AGENTS.md`、`SPEC.md`、`DEVELOPMENT_PLAN.md`，不改变协议，不引入 Transport 或 Provider 抽象，不实现 Wi-Fi，不修复缺陷，不创建提交。仅新增本报告。

> **证据口径**
> - **【事实】**：直接来自当前源码、配置或文档。
> - **【判断】**：基于源码结构的技术判断，可能仍需真机或运行验证。
> - **【建议】**：供确认的推荐方案，**不是已确定的用户决策**。
>
> 本报告不重复 `IMPLEMENTATION_GAP_REPORT.md` 的逐项源码审计。对已有结论只引用与 M0-003 决策相关的部分；本次没有重新构建、运行投屏、执行 M0-002 或复测真机。凡引用过去运行结果处均注明来源。

---

## 1. 当前技术架构概述

### 1.1 实际组件图

```text
┌──────────────────────────── macOS ────────────────────────────┐
│ JAndMac.app（SwiftUI Window，普通窗口应用）                    │
│   AppState / MainView / SettingsView / LogPanelView            │
│   DeviceManager ── adb devices / install / reverse / am start  │
│   DisplayArranger ── CoreGraphics 显示器排列/镜像              │
│   HostProcess ── 启动/停止/收集 `jandmac run` 进程与日志        │
└──────────────────────────────┬────────────────────────────────┘
                               │ 子进程 + 日志
┌──────────────────────────────▼────────────────────────────────┐
│ JAndMacHost.app（无窗口，`jandmac run`）                       │
│   main / Config → Session（串行 queue，隐式状态）              │
│     ├─ VirtualDisplay（CGVirtualDisplay 私有 API 封装）        │
│     ├─ Capturer（ScreenCaptureKit → NV12）                     │
│     ├─ FrameGate（单帧在途 + 单 pending 槽，latest-frame-wins）│
│     ├─ Encoder（VideoToolbox HEVC/H.264，硬件+低延迟优先）     │
│     ├─ CursorTracker + InputInjector（CGEvent 输入注入）       │
│     └─ Server（POSIX TCP 127.0.0.1:27183）                     │
│           └─ Protocol.swift：5 字节头 + 消息编解码              │
└──────────────────────────────┬────────────────────────────────┘
                               │ adb reverse tcp:27183
                               │ （USB 数据线；TCP loopback）
┌──────────────────────────────▼────────────────────────────────┐
│ Android Client（dev.jandmac，Kotlin，minSdk 31）               │
│   MainActivity（全屏 SurfaceView + PopupWindow 光标）          │
│   Connection（Socket 读/写线程、解析、1 s 重连）               │
│   Protocol.kt（5 字节头 + 消息构造）                           │
│   VideoDecoder（MediaCodec + HandlerThread + Choreographer）   │
│   TouchSender（原始 MotionEvent → TOUCH 归一化坐标）           │
└───────────────────────────────────────────────────────────────┘
```

### 1.2 端到端数据流与控制流【事实】

1. **启动编排在 GUI**：`AppState.start()` → 检查资源/权限 → 启动 `jandmac run` → `adb install -r -d` → `adb reverse tcp:27183 tcp:27183` → `am start` 启动 `dev.jandmac/.MainActivity`（`AppState.swift:366-499`、`DeviceManager.swift:136-162`）。
2. **Host 监听本机回环**：`Server` 绑定 `127.0.0.1:27183`，只允许一个客户端连接（`Server.swift:29-46, 97-119`）。`adb reverse` 使 Android 的 `127.0.0.1:27183` 转发到 Mac 本机端口。
3. **Android 发起连接与 HELLO**：`Connection` 连接本机端口并发送 `HELLO`，携带版本、手机屏幕像素、DPI、最大帧率、硬件解码 codec 掩码和光标能力位（`Connection.kt:71-93`、`Protocol.kt:39-42`）。
4. **Host 建立显示与流**：`Session.hello()` 校验 HELLO 版本 → 创建/复用虚拟显示器 → `startStream()` 创建 `Encoder` 和 `FrameGate` → 启动 `Capturer`（`Session.swift:174-213, 215-324`）。
5. **视频**：SCK 输出 NV12 → `FrameGate` 编码并发送 → `Encoder` 输出 Annex B access unit → 首帧/参数集变化时先发送 `CONFIG`，随后发送 `FRAME`（`Session.swift:270-301`、`Protocol.swift:82-106`）→ `Server` 串行写队列 → Android `Connection` 解析 → `VideoDecoder` 解码到 SurfaceView，Choreographer 在下一个 vsync 只上屏最新输出（`VideoDecoder.kt:249-278`）。
6. **控制与输入**：Android `PING` 每秒发送；`TOUCH` 由 Host `InputInjector` 在 Host 侧识别点击/拖动/长按/双指滚动并注入 CGEvent；`RESIZE` 触发虚拟屏与流重建；Host 在 v2+ 且客户端声明能力位时发送 `CURSOR`，手机用独立 `PopupWindow` 绘制光标（`Connection.kt:37-42, 106-169`、`InputInjector.swift:48-96`、`MainActivity.kt:85-96, 219-255`）。
7. **断开与清理**：正常退出/停止时 Host 发送 `BYE`、停流、销毁虚拟屏；GUI 清理 ADB reverse 和手机 Activity（`Session.swift:117-128`、`AppState.swift:501-536`、`DeviceManager.swift:164-173`）。

### 1.3 架构特征【事实 + 判断】

- **技术栈方向一致**：Host 使用 Swift/SwiftPM + ScreenCaptureKit + VideoToolbox + CoreGraphics/CGEvent；Android 使用原生 Kotlin + MediaCodec + SurfaceView；传输使用 USB + `adb reverse` + POSIX/Java TCP socket。这些与 `SPEC.md`、`AGENTS.md` 的主技术栈一致。
- **视频热路径已有合理流控**：Host 端 `FrameGate` 保证单帧在途、只保留最新 pending 帧；Android 端输出经 vsync 上屏且丢弃过时输出；解码队列在有界容量内丢弃到下一个关键帧。这些是对参考实现和初始计划的实质改进。
- **协议编解码与传输管理不是独立层**：Host 的消息编解码函数在 `Protocol.swift` 中较独立，但 5 字节分帧、读取循环、超时、重连统计位于 `Server.swift`；Android 的 socket 读取、解析分发和重连位于同一个 `Connection.kt`。没有 `Transport` 接口。
- **会话状态是隐式的**：`Session` 用 `connected`、`streamGeneration`、`displayID`、`removal` 等状态变量和闭包回调拼出流程，没有显式状态机；采集流错误、虚拟显示器终止等异步失败不进入会话状态迁移（`Session.swift:93-104, 326-343`）。
- **GUI 比原计划重**：原计划是菜单栏应用，当前是完整 SwiftUI 窗口控制中心，负责设备/权限/进程/显示器排列/日志；这增加了产品价值，也增加了状态协调面。
- **Android 客户端是“纯显示面”**：只有全屏 SurfaceView 和光标覆盖层，没有连接状态、错误或诊断界面。

---

## 2. 原始技术方向与当前实现对照表

状态说明：**一致** = 方向已落实；**部分** = 有实现但覆盖不全；**冲突** = 与 SPEC/计划文字不一致；**缺失** = 计划内但没有实现；**漂移** = 文档与代码不一致。

| 领域 | 原始技术方向（依据） | 当前实现（依据） | 状态 | 差异 ID |
|---|---|---|---|---|
| Host 语言/构建 | Swift + SwiftPM（AGENTS §3、SPEC §2） | SwiftPM，`host-mac/Package.swift`，macOS 14 平台 | 一致 | — |
| Android 语言/构建 | 原生 Kotlin + Gradle，Android 12+（AGENTS §3、SPEC §2.2） | Kotlin + Gradle，`minSdk=31`、`targetSdk=35` | 一致（验证范围见 U5） | — |
| 虚拟显示器 | CGVirtualDisplay，隔离私有 API（SPEC §2.1、AGENTS §5.2） | `VirtualDisplay.swift` + `CGVirtualDisplayPrivate` 封装；仅该文件直接使用私有类 | 部分（隔离已做，Provider 抽象见 U6） | U6 |
| 屏幕采集 | ScreenCaptureKit，只采虚拟屏，可恢复错误（SPEC §4.3） | `Capturer.swift` 按 `displayID` 过滤、NV12、`queueDepth=2`；`didStopWithError` 只记日志 | 部分 | R1 |
| 编码 | VideoToolbox，HEVC/H.264，硬件加速，可配置码率/帧率，编码恢复（SPEC §4.4） | `Encoder.swift` 硬件+低延迟优先、HEVC/H.264、无 B 帧、2 s GOP、自动/手动码率；运行时无 H.264 回退 | 部分 | C2、C5 |
| macOS 输入 | CGEvent；V1 单击/双击/长按/拖动/滚动（SPEC §4.5） | `InputInjector.swift` 在 Host 侧实现上述手势并注入；布局变化静音 1.5 s | 一致（职责分工见 U3） | U3 |
| macOS UI | V1 菜单栏应用，避免大型配置界面（SPEC §8.1） | SwiftUI 普通窗口，1220×800 默认、最小 1060×700；排列画布、设置、日志 | **冲突** | U1、U2 |
| Android 解码/渲染 | MediaCodec + SurfaceView，硬件优先，处理时间戳、恢复与资源释放（SPEC §5.3-5.4） | `VideoDecoder.kt` HandlerThread 生命周期 + token、低延迟优先、vsync 最新帧、314 行内完成核心链路 | 部分（能力/失败路径见 C1-C4） | C1-C4 |
| Android 输入 | MotionEvent；Android TouchHandler 识别手势（PLAN M4-001/002、SPEC §5.5） | `TouchSender.kt` 只发送归一化原始触摸，Host `InputInjector` 识别手势 | 一致（但计划文字不同） | U3 |
| Android UI | 全屏显示，必须有断开/等待/连接/重连/错误状态，诊断可选（SPEC §8.2） | 只有全屏 SurfaceView + 光标 PopupWindow；无状态/错误 UI | **缺失** | U4 |
| 传输 | V1：USB + ADB Reverse + TCP；Wi-Fi 计划为未来版本（SPEC §6.1、§2.3） | GUI 调 `adb reverse`；Host bind `127.0.0.1`；Android 连本机端口；无 Wi-Fi，`--wifi` 明确报未实现 | 一致；Wi-Fi 缺失 | T1 |
| 传输抽象 | 所有传输实现统一接口，协议不依赖 USB/Wi-Fi（SPEC §6.3） | 无 `Transport` 接口；socket、超时、统计位于 `Server`/`Connection` | **缺失（计划内）** | T2 |
| 协议头 | 初始提议 18 字节：Magic 4 + Version 2 + Type 2 + Flags 2 + Sequence 4 + Length 4（SPEC §7.2） | 5 字节：Type u8 + Length u32，大端（`Protocol.swift:3,74-79`、`Protocol.kt:5,32-36`） | **冲突** | P1 |
| 版本兼容 | 版本化消息；协议独立可测（SPEC §7.1） | 版本号放在 HELLO；Host 接受 1/2/3 并按 phone version 生成 CONFIG；Android 固定 `VERSION=3`，解析 CONFIG 不看协商版本 | **缺陷 + 冲突** | P2、P7 |
| 消息类型 | HELLO/AUTH/CONFIG/FRAME/TOUCH/STYLUS/RESIZE/KEYFRAME_REQUEST/PING/PONG/QUALITY/ERROR/BYE（SPEC §7.3） | 现有 HELLO/RESIZE/TOUCH/KEYFRAME_REQUEST/PING/CONFIG/FRAME/PONG/BYE/CURSOR；无 AUTH/STYLUS/QUALITY/ERROR | 部分 | S1、P5、P6 |
| 帧元数据 | 序号、PTS、关键帧、codec 标识、载荷长度、相关配置（SPEC §7.4） | FRAME：key u8 + PTS u64 + Annex B；长度在头；codec/参数集仅在 CONFIG；无 sequence | **冲突** | P3 |
| 安全与认证 | 校验长度/类型/版本；拒绝畸形消息；USB 只接受已授权 ADB 关联连接；未来 Wi-Fi 认证（AGENTS §10、SPEC §9.4） | 仅全局 16 MiB 上限和最小长度读取；无 Magic/版本/能力鉴权；无应用层 token/AUTH；GUI 启动前检查 ADB 设备状态 | 部分/缺失 | S1、P4 |
| 会话恢复 | 处理 USB 断开、Android 终止、睡眠唤醒、旋转、分辨率变化、解码/编码失败、TCP 中断（SPEC §9.2、PLAN M4-005） | 有断线保留虚拟屏 10 s、Android 1 s 重连、`ensureOnline`、低延迟解码回退；SCK/显示终止/编码失败无完整恢复，睡眠唤醒无显式处理 | 部分 | R1-R6 |
| 编解码能力协商 | 上报设备信息和解码 profile/能力；按能力选择/回退（SPEC §5.2、PLAN M3-006） | HELLO 只含尺寸/DPI/最大帧率/硬件 codec 掩码/光标能力位；Host 按掩码选 HEVC/H264；无 profile/level/最大分辨率协商 | 部分 | C1-C4 |
| 平台支持 | macOS 14+，Apple Silicon + Intel；Android 12+，多型号验证（SPEC §2） | `Package.swift`/`Info.plist` 声明 macOS 14；现有 Host 产物为 arm64；历史运行记录为 macOS 26.7.3 / Apple M1 Pro 与单一 Android 设备 | 声明与验证范围有明显差距 | U5 |
| 打包与签名 | 产品化安装、稳定应用身份、权限归属（PLAN M5） | 自签名 `JAndMac Local`、本地 `local.keystore`、GUI 内嵌 Host/APK/adb；无公证/上架/通用二进制 | 部分（本地开发可用） | — |
| 文档 | SPEC 为唯一主真源，变更须记录并同步（SPEC §12） | README/BUILDING 与源码存在版本/兼容/设备记录漂移；正式 ARCHITECTURE/PROTOCOL 缺失 | **漂移** | E1-E4 |

---

## 3. 所有不一致项、源码/文档依据与影响

> 分类：**A** 合理技术演进、建议保留；**B** 计划内但尚未实现；**C** 与原始规格冲突、需要决策；**D** 当前实现缺陷、需要修复；**E** 文档与代码不同步。
>
> “V1 影响”栏的 **必须** 表示建议在 V1.0 验收前解决或由用户明确接受风险；**推荐** 表示强烈建议但可在 V1 内排期；**可延后** 表示不属于 V1 阻塞项。

### 3.1 通信协议

#### 事实：当前实际线格式

```text
所有消息（5 字节头，大端）：
  Type    u8
  Length  u32
  Payload [Length] bytes
  全局上限：16 MiB（Config.maxMessageBytes / Protocol.MAX_MESSAGE = 16*1024*1024）

消息类型：
  0x01 HELLO              Android → Host
  0x02 RESIZE             Android → Host
  0x03 TOUCH              Android → Host
  0x04 KEYFRAME_REQUEST   Android → Host
  0x05 PING               Android → Host
  0x81 CONFIG             Host → Android
  0x82 FRAME              Host → Android
  0x85 PONG               Host → Android
  0x86 BYE                Host → Android（当前实现）
  0x87 CURSOR             Host → Android（v2+ 且客户端声明能力位）
```

`HELLO` 载荷（`Protocol.swift:49-56`、`Protocol.kt:39-42`）：

```text
u16 version | u16 width | u16 height | u16 dpi | u8 maxFps | u8 codecMask | [u8 capabilities]
```

`CONFIG` 有 v1/v2/v3 三种布局（`Protocol.swift:82-98`）：

```text
v1: u8 codec | u16 width | u16 height | parameterSets...
v2: u8 codec | u16 width | u16 height | u8 fps | parameterSets...
v3: u8 codec | u16 width | u16 height | u8 fps | u16 displayWidthPt | u16 displayHeightPt | parameterSets...
```

`FRAME` 载荷（`Protocol.swift:100-106`、`Connection.kt:140-145`）：

```text
u8 keyframe | u64 ptsMicros | Annex B access unit...
```

**发送时序【事实】**：Host 只在编码器输出关键帧且参数集与 `lastConfig` 不同时生成 `CONFIG`；`CONFIG` 与 `FRAME` 进入同一个串行写队列，因此 `CONFIG` 排在依赖的帧之前（`Session.swift:282-300`、`Server.swift:51-74`）。`CONFIG` 没有 ACK，Host 不知道 Android 是否配置成功。

#### 协议差异清单

| ID | 不一致项 | 依据（源码/文档） | 分类 | 影响范围 | V1 影响 |
|---|---|---|---|---|---|
| **P1** | SPEC 提议 18 字节头；实现为 5 字节头，无 Magic/Version/Flags/Sequence | `SPEC.md §7.2`：Magic 4 + Version 2 + Type 2 + Flags 2 + Sequence 4 + Length 4；`Protocol.swift:3,74-79`、`Protocol.kt:5,32-36`、`Server.swift:125-129`、`Connection.kt:110-114` | **C** | 两端所有消息；协议可扩展性；后续协议文档/测试向量；旧版本兼容 | **必须决策**。这是正式线协议的根本契约，不能在“5 字节已在跑”和“SPEC 写 18 字节”之间保持双重真源 |
| **P2** | Android 解析 `CONFIG` 时按本地常量 `Protocol.VERSION=3`，不按协商后的对端版本；v3 客户端对 v1/v2 布局没有可靠兼容路径 | `Connection.kt:117,123-132`：`if (Protocol.VERSION >= 3 && payload.size >= 10)`，将参数集前 4 字节读作 `ptW/ptH`，`psOffset` 置 10；`Protocol.kt:7`；Host 按 HELLO version 构造 CONFIG（`Session.swift:174-183`、`Protocol.swift:85-97`）；`docs/BUILDING.md:132` 声称“双向向后兼容” | **D** | 旧 Host/客户端互操作；CONFIG 解析正确性；兼容承诺 | **必须**。若任何旧布局 CONFIG 到达，v1/v2 参数集会被截断/误读；反向兼容承诺不成立（详见下方精确说明） |
| **P3** | FRAME 缺少 SPEC 要求的序列号、逐帧 codec 标识；codec 配置只在先前的 CONFIG 中 | `SPEC.md §7.4`；`Protocol.swift:100-106`：只有 key、PTS、access unit；`Session.swift:282-300` 通过会话状态和 CONFIG 隐含 codec；头中已有长度 | **C** | 帧格式、丢帧/延迟观测、协议文档化；若未来引入多 codec 或丢帧恢复需要再评估 | **必须决策**（不一定是 V1 要实现序列号，而是必须明确接受当前最小帧模型并更新 SPEC，或决定补齐字段） |
| **P4** | 消息字段和握手顺序校验不足：全局长度上限和最小读取存在，但无逐消息精确长度、范围、尾随字节、状态顺序校验 | Host：`Protocol.swift:47-65` 对 HELLO/RESIZE/TOUCH/PING 只读所需字节，多余字节忽略；`Session.swift:155-169` 可在未完成 HELLO 前接收 TOUCH/RESIZE；`Server.swift:128` 只检查全局 16 MiB；Android：`Connection.kt:112-168` 只做若干最小长度检查；`Config.swift:66-68` 仅校验本地 CLI 参数，不校验远端 HELLO 尺寸 | **D** | 会话健壮性、资源消耗、输入注入安全、协议测试 | **必须**。异常/恶意 HELLO/RESIZE/TOUCH 可触发无效尺寸、显示重建或输入注入；错误字段可能导致黑屏/异常循环 |
| **P5** | 新增 `CURSOR` 消息、`capabilityCursorOverlay` 能力位、v1 光标回退；这些不在原始 SPEC 中 | `Protocol.swift:10-15,114-121`；`Session.swift:183-184,311,318-323`；`MainActivity.kt:219-255`；`docs/BUILDING.md:135,141-152` | **A** | Android 光标渲染、视频捕获/编码路径；v2+ 兼容分支 | **保留**。它解决真实的光标拖影问题，且保留 v1 回退；需在正式协议文档中补齐 |
| **P6** | 消息集缺少 `STYLUS`、`QUALITY`、`ERROR`；`AUTH` 缺失见 S1 | `SPEC.md §7.3` 列出全部；`Protocol.swift:5-8`、`Protocol.kt:15-27` 无对应类型；`Connection.kt:115-168` 只处理 CONFIG/FRAME/CURSOR/PONG/BYE | **B** | 手写笔（M7/V2）、动态质量控制（M6/V1.5）、错误反馈（V1 可靠性/诊断） | `STYLUS` 可延后到 V2；`QUALITY` 可延后到 V1.5/M6；**`ERROR` 的最小可用能力建议在 V1 前决定**（目前失败只能靠断开、日志或无声黑屏表达） |
| **P7** | `BYE` 实际为 Host→Android 单向；Android 关闭 socket 表示退出，不发送 BYE；SPEC 写“Bidirectional” | `Session.swift:119-128,339-343`；`Connection.kt:44-48,167`；`SPEC.md §7.3` | **A** | 会话终止语义；旧客户端兼容 | 可保留当前单向实现并更新 SPEC；不构成 V1 阻塞。若需要手机主动“正常退出”原因，可在重构时增加双向 BYE |

#### 关于“旧 Host 兼容”的精确结论【事实 + 判断】

- **事实 1**：v3 Android 只根据自身 `VERSION=3` 决定 CONFIG 布局，没有保存或使用 Host 版本。
- **事实 2**：当前 v3 Host 按 HELLO 中的 `version` 生成 v1/v2/v3 CONFIG，因此 **v3 Host → 合规 v1/v2 客户端** 的旧客户端兼容路径在代码上存在；但缺少自动化回归测试。
- **事实 3**：**v3 Android → v1/v2 Host** 的兼容性没有保证：
  - 如果旧 Host 严格校验 HELLO 版本（参考项目 v1 只接受 `version == 1`，见 `macextend/host-mac/Sources/MacExtend/Session.swift:89-90`），v3 客户端会被 `BYE` 拒绝并反复重连；
  - 如果旧 Host 不拒绝新版本并按旧布局发 CONFIG，则当前 Android 解析器会误读参数集偏移，可能花屏或无法解码。
- **判断**：无论旧 Host 行为是哪一种，`docs/BUILDING.md:132` 的“双向向后兼容”都没有成立；且当前没有旧 Host/旧客户端的协议测试向量，无法把兼容性当作已验证能力。

#### 协议层对 V1 的影响【判断】

- 5 字节头和 18 字节头各自都能自洽：5 字节头依赖 TCP 的字节流顺序、`HELLO` 版本协商和上层状态；18 字节头提供显式 Magic/Flags/Sequence 等扩展点。**本报告不判定谁绝对“更正确”**，只指出 SPEC 与实现必须收敛为一个 V1 线协议。
- 如果保留 5 字节头，建议把它正式定义为当前 V3 协议基线，并补齐**精确字段表、每类消息的长度/取值范围、版本/能力协商、错误/关闭语义、测试向量**；不要因为 SPEC 表格存在就重写协议，除非用户认为 Magic/Flags/Sequence 是 V1 必需能力。
- 如果选择 18 字节头，则必须视为协议破坏性升级：两端、CONFIG/FRAME、文档、旧兼容策略和测试向量全部同步重做，不能只改头部长度。

---

### 3.2 传输层与 Wi-Fi

#### 事实

- V1 传输实现为 **USB + ADB Reverse + TCP loopback**，与原始 USB 方向一致。
- Host 只允许 `127.0.0.1`：`Config.swift:65` 拒绝非 loopback 的 `--bind`，`Config.swift:59-60` 对 `--wifi` 直接报 `Wi-Fi mode is not built; USB only`；`Server.swift:37` 固定绑定 `127.0.0.1`。
- `adb reverse`、设备扫描、APK 安装、Activity 启动与清理都在 GUI 侧（`DeviceManager.swift`、`AppState.swift`），Host 只认本地 TCP 端口。
- Android 连接 `127.0.0.1:port`，使用 Java `Socket`；重连间隔 1 s；CONFIG 前读超时 30 s，之后收紧为 3 s（`Connection.kt:75-102,136-138`）。
- SPEC 的 Wi-Fi 计划（SPEC §6.2、§10）全部未实现：无发现、配对、认证、加密、连接管理、网络质量测量、自适应码率。
- 无 `Transport` 抽象。`SPEC.md §6.3` 给出概念性 `Transport` 接口并要求协议层不依赖传输方式；当前：
  - Host `Protocol.swift` 的解析/生成函数较纯，但 `Server.swift` 同时负责 socket、framing、读写、超时、队列和统计；
  - Android `Connection.kt` 同时负责 socket、重连、framing、解析、回调分发；
  - `Session` 直接持有具体 `Server` 并依赖其回调；`DeviceManager`/脚本硬编码端口 `27183`。

#### 传输差异清单

| ID | 不一致项 | 依据（源码/文档） | 分类 | 影响范围 | V1 影响 |
|---|---|---|---|---|---|
| **T1** | Wi-Fi 传输及 M6 全部能力未实现 | `SPEC.md §2.3, §6.2, §10`（V1.5 Wireless）；`DEVELOPMENT_PLAN.md M6`；`Config.swift:59-65`；README 仅声明 USB | **B** | 未来无线模式、发现、配对、认证、自适应质量；不影响当前 USB 数据面 | **可延后**。应明确保持为 M6/V1.5，不在 V1 前实现或提前抽象 |
| **T2** | `Transport` 抽象缺失，协议/会话与具体 TCP socket 及 ADB 编排存在耦合 | `SPEC.md §6.3`；`Server.swift:10-21,51-95,97-143`；`Connection.kt:22-34,71-104`；`Session.swift:87-90`；GUI `DeviceManager` 直接管理 adb reverse | **B** | 未来 Wi-Fi 接入时网络层、认证层、连接生命周期、发现/配对 UI 需要重构；核心采集/编码/解码/输入逻辑不依赖 USB | **可延后，但现在不要为了抽象而抽象**。建议在 V1 修复 auth/state 时自然划出连接/协议边界，M6 再正式实现 `Transport` |

#### 技术判断：Wi-Fi 接入是否要求重写现有业务逻辑【判断】

- **不需要重写**：虚拟显示、ScreenCaptureKit、VideoToolbox、MediaCodec、SurfaceView、Host 侧手势注入、光标覆盖层这些业务逻辑不依赖“USB”本身，协议消息载荷也与 TCP 地址无关。
- **需要重构或新增的范围**：
  1. **网络/连接层**：从单一 `Server`/`Connection` 抽出可替换的连接通道、连接生命周期、错误事件；Wi-Fi 不能继续假设 `127.0.0.1` 与 `adb reverse`。
  2. **安全与配对**：本地网络发现、显式配对、认证、加密/完整性、会话过期、撤销；不能把 USB loopback 的“明文+隐式信任”直接复制到局域网。
  3. **发现与连接管理**：Bonjour/mDNS / Android NSD（计划 M6-001）；多设备选择/拒绝/切换；Android 前台/后台连接策略。
  4. **质量反馈与自适应**：当前手机 PING/PONG 只记录 socket RTT，Host 没有接收端反馈、丢帧/延迟/拥塞信号；需要 `QUALITY` 或新的反馈消息、动态码率/帧率策略、重连退避。
  5. **UI**：GUI 配对/连接入口、Android 权限/等待/错误/配对确认界面。
- **结论**：Wi-Fi 是网络会话层和产品安全层的扩展，不是视频核心的重写；但当前没有为它预留真实的安全/质量协议，**V1 不应宣称已具备 Wi-Fi 就绪架构**，也不应为了未来重写所有现有代码。

---

### 3.3 安全与认证

#### 事实：当前信任边界

- `Server` 只绑定 `127.0.0.1`，且只接受一个客户端（`Server.swift:37,97-119`）。这阻止了局域网直接访问，是好的纵深防御。
- **但没有应用层认证**：
  - Host 收到第一个 TCP 连接后即接受 `HELLO`，随后可创建/调整虚拟显示器、启动采集/编码、接收 `TOUCH`/`RESIZE`、发 `PING` 等（`Server.swift:97-143`、`Session.swift:132-169,174-213`）。
  - 无 `AUTH` 消息、token、挑战-响应、会话 ID 或来源校验；`Protocol.swift:5-8` 无 AUTH 类型。
  - `PING/PONG` 只是保活/RTT，不构成身份认证；PONG 回显任意 `u64`（`Server.swift:108-112`、`Protocol.swift:108-112`）。
- **ADB 授权检查只在 GUI 启动前**：
  - `DeviceManager.scanSerials()` 只把 `adb devices` 中状态为 `device` 的序列号作为可用设备，`unauthorized`/`offline` 单列（`DeviceManager.swift:81-99`）；`AppState.start()` 在没有可用设备时拒绝启动（`AppState.swift:374-381`）。
  - 这证明“GUI 选择的是已授权 ADB 设备”，但**不证明**连接到 Host 端口的那条 TCP 连接来自该设备的 `dev.jandmac` 应用。`adb reverse` 把手机上的 `127.0.0.1:27183` 暴露给手机上所有有网络权限的应用；Mac 本机的任意进程也可连接 `127.0.0.1:27183`。Host 单独运行时（不经过 GUI）更没有任何 ADB 检查。
- **输入/协议校验不足**：见 P4。若辅助功能已授权，未认证的 `TOUCH` 可驱动鼠标注入；未认证的 `RESIZE`/HELLO 可反复重建显示器/流；恶意连接还可以先占用唯一客户端名额，阻止正常手机连接（`Server.swift:101-106`）。
- **清理**：正常断开路径有 `stopStream`、10 s 后销毁显示、GUI 清理 Activity/reverse；Android `onDestroy` 停止连接并释放解码器。但没有凭据撤销逻辑（因为当前没有凭据），且异常路径不完整（见 R1-R5）。
- **USB vs Wi-Fi 边界**：USB 场景下，主机侧 loopback 为本地进程隔离、ADB 授权限制设备侧入口，但两者都不能替代应用/会话级认证；Wi-Fi 场景下没有加密/认证，当前明文 TCP 方案绝不能直接暴露到局域网（`SPEC.md §6.2` 也明确禁止未认证远程输入）。

#### 安全差异清单

| ID | 不一致项 | 依据（源码/文档） | 分类 | 影响范围 | V1 影响 |
|---|---|---|---|---|---|
| **S1** | 缺少会话级认证/ token；ADB 设备授权不等于连接身份认证；`AUTH` 消息未实现 | `Server.swift:97-143`、`Session.swift:174-204`、`Protocol.swift:5-8`；`DeviceManager.swift:81-99`；`SPEC.md §6.2, §7.3, §9.4`、`AGENTS.md §10` | **D**（同时对应计划中的 AUTH，见 P6） | 控制面授权、触摸注入、显示创建/重建、手机其他应用/本机进程越权、唯一客户端名额占用 | **必须决策并在 V1 前解决**。ADB 授权 + loopback 只是边界收缩，不是身份认证 |

#### 会话 token 设计需求【建议，待确认】

如果决定在 V1 为 USB 增加应用层认证，至少需要明确：

1. **威胁模型**：防谁——本机其他用户/同用户进程、手机上其他有 INTERNET 权限的 App、局域网攻击者（Wi-Fi 未来）、拥有 ADB 权限的人是否视为可信？不同威胁模型直接决定 token 强度与传递方式。
2. **随机且每次会话生成**：每次 GUI 启动投屏生成新的高熵 token（例如至少 128 bit），不使用固定/硬编码口令；会话停止/断开/超时后失效并轮换。
3. **带外引导**：token 需由可信控制面同时交给 Host 和 Android 应用。当前 GUI 已通过 ADB 启动 Activity，可考虑借助 ADB/启动参数/本地受限通道；需避免写入仓库、日志、持久化配置或展示在普通界面。
4. **在任何副作用前认证**：收到连接后先完成认证，认证通过前不得创建/修改虚拟显示器、启动采集编码、接受 TOUCH/RESIZE，也不得把 `HELLO` 中未经校验的尺寸送入显示层。认证失败只返回最小必要错误并断开，不能泄露 token 或内部细节。
5. **抗重放与会话绑定**：使用随机挑战/一次会话凭据，绑定到当前 TCP 连接/会话；常数时间比较或 HMAC 校验；失败次数/超时限制；协议中明确 token 是 bearer 还是挑战-响应。
6. **与 Wi-Fi 的分层**：USB 的 token 授权不等于 Wi-Fi 加密。未来 Wi-Fi 仍需显式配对、密钥交换/加密完整性、过期/撤销、用户确认；不能把 USB 明文 token 方案直接套到局域网。可在协议层预留认证消息/版本位，但本轮不实现 Wi-Fi。
7. **清理**：认证失败、连接断开、Host 停止、GUI 退出、ADB reverse 移除后，token 和连接状态应一并失效；日志不得打印 token。
8. **协议归属**：是把现有 `AUTH` 消息补回 v3/后续版本，还是先由 GUARD/认证握手完成后再发 HELLO，需要与 P1/P2 的协议版本决策一起定，避免二次破坏线格式。

---

### 3.4 编解码与能力协商

#### 当前协商流程【事实】

```text
Android hardwareCodecs():
  REGULAR_CODECS 中筛选 !isEncoder && isHardwareAccelerated
  supportedTypes 含 video/avc → bit0；video/hevc → bit1
  （只报告“有硬件解码器”，不报告 profile/level/最大分辨率/最大帧率/低延迟能力）

Android HELLO：
  version=3, width, height, dpi, maxFps, codecMask, capabilities

Host hello()：
  version 仅接受 1/2/3
  codec = (codecMask 有 HEVC && config.codec != h264) ? HEVC : H264
  fps   = max(1, min(config.fps, HELLO.maxFps>0 ? maxFps : 60))
  width/height = 手机 HELLO 的像素尺寸（流尺寸再做偶数对齐）

Host startStream()：
  Encoder(codec, width, height, fps, bitrate)  // 只接受硬件 + 低延迟优先
  SCK 启动；首帧/参数集变化时发 CONFIG；后续发 FRAME

Android VideoDecoder：
  configure 时用 MIME + csd 创建硬件解码器，优先 FEATURE_LowLatency
  configure 失败仅尝试一次“关闭 low-latency”的标准模式
  低延迟/标准模式都失败 → 静默返回，不通知 Host/GUI
  onError → 用同一 CONFIG 重建并请求关键帧
```

**事实依据**：`MainActivity.kt:263-282`、`Protocol.kt:58-65`、`Session.swift:174-204,259-300`、`Encoder.swift:26-69`、`VideoDecoder.kt:176-233,281-288`、`Connection.kt:116-138`。

#### 编解码差异清单

| ID | 不一致项 | 依据（源码/文档） | 分类 | 影响范围 | V1 影响 |
|---|---|---|---|---|---|
| **C1** | 设备/解码能力上报不完整：HELLO 没有设备型号、Android 版本、支持的 profile/level、最大分辨率/帧率/码率、低延迟能力等；SPEC §5.2 要求上报这些能力（“profiles where available”） | `Protocol.swift:13,49-56`；`Protocol.kt:39-42`；`MainActivity.kt:263-282`；`SPEC.md §5.2` | **B** | Host 只能做“HEVC 有/无”选择，无法在建立流前判断目标 2560×1600/3392×2400 等是否超出解码能力；特殊 profile 失败风险转移为运行时黑屏 | **V1 推荐**：至少建立“目标分辨率/帧率/编码器 profile 可配置性”的前置校验或接收端失败反馈；完整 profile 能力库可延后到 V1.5 |
| **C2** | HEVC 编码器创建/运行时失败没有 H.264 回退或有界恢复；创建失败直接 `fatal` 发 BYE/断开，回调失败只请求关键帧 | `Session.swift:259-260,302-306,339-343`；`Encoder.swift:49-52,80-97`；`Session.swift:185-186` 只在 HELLO 时按 codecMask 选编码器 | **D** | HEVC 硬件不可用/目标尺寸不支持/VideoToolbox 运行失败时，手机侧只会看到断开或黑屏；没有降级到 H.264；连续失败可能触发重连循环 | **必须**。建议至少实现“HEVC 创建或运行时失败 → H.264 重建流并重发 CONFIG；仍失败 → 明确报错/停止重试” |
| **C3** | Android 解码器 configure 失败静默；onError 用同一配置无限重建；没有 CONFIG ACK/ERROR，不通知 Host 降级 | `VideoDecoder.kt:147-171`（创建/configure 异常被吞掉并返回 null）、`281-288`（onError 重建+requestKeyframe）；`Connection.kt:116-138`（无 ACK）；`Protocol.swift` 无 ERROR 消息；`Session.swift:282-300`（Host 发完 CONFIG 即继续发帧，不知道手机是否成功） | **D** | 特定手机/分辨率/HEVC profile 下会停留在黑屏或反复请求关键帧；Host 无从知道哪一层失败，无法选择 H.264/降分辨率或提示用户 | **必须**。至少补“解码失败 → 通知 Host（ERROR/约定反馈）→ Host 切 H.264 或降分辨率/明确终止”；CONFIG ACK 可与协议版本/ERROR 设计一起定 |
| **C4** | 分辨率/帧率/码率协商只覆盖基础参数：分辨率跟随手机窗口像素，帧率取用户值与手机刷新率上限的较小值，码率用 Host 自动公式或手动值；无解码能力约束协商、无动态质量反馈/QUALITY | `Session.swift:185-193,228-260`；`Encoder.swift:19-31,58-65`；`Models.swift:94-130`（GUI 可选 30/60/90/120、自动码率/8-120 手动）；`MainActivity.kt:263-269`；`Connection.kt:39-41`（仅 PING）；`SPEC.md §5.2, §9.1`、`PLAN M6-004` | **B** | 用户手动配置无法弥补设备解码上限/热降频；码率无法随 USB/未来 Wi-Fi 拥塞变化；没有纳入 profile/level 约束 | **V1 可延后**到 V1.5/M6 的是动态自适应质量；**V1 推荐**补设备能力校验和失败降级策略；当前静态自动/手动码率可以继续使用，但需要明确“不是自适应质量” |
| **C5** | 编码默认参数和流控相对 SPEC 初始表已演进：自动码率 0.18×w×h×fps（12–80 Mbps）替代初始 20 Mbps；GOP 2 s 替代约 1 s；增加低延迟率控、最新帧合并、vsync 上屏、30 s CONFIG 前宽限等 | `Encoder.swift:19-31,58-65`；`Session.swift:228-260,270-317`；`VideoDecoder.kt:16-27,107-127,249-278`；`Connection.kt:78-84`；`SPEC.md §4.4`（Initial 配置）；`README.md:16-18`；对比差距报告 §4 | **A** | 编码/传输/渲染性能与交互体验；码率/延迟实际表现需要真机性能基线验证 | **保留**。这些是面向现场问题（拖影、建屏慢、旧帧堆积）的合理演进；应写入协议/架构文档，并在 M5-005 做性能验证 |

#### 技术判断【判断】

- “HEVC 优先、H.264 兜底”的产品方向正确；当前缺口不是方向错误，而是**只在准入时根据 `codecMask` 选型，缺少运行时失败反馈与降级闭环**。
- Android `MediaCodec` 只检查 MIME + 硬件标志 + 低延迟 feature，不能保证目标分辨率/profile 的 `configure()` 成功；HEVC Main 10/不同 profile、4K 尺寸、不同厂商实现都可能在实机失败。必须在 V1 前决定最低限度的能力校验/降级策略。
- 当前没有 `CONFIG ACK`，Host 会把关键帧立即送入 socket；这本身在 TCP 顺序下没问题，但“Host 已发 CONFIG”不等于“手机解码器已成功 configure”。如果要自动 fallback，必须让手机把 configure 结果反馈给 Host（或由手机侧在失败时请求切换 codec/降级）。

---

### 3.5 会话状态与异常恢复

#### 场景行为矩阵【事实 + 判断】

| 场景 | 当前行为（源码依据） | 恢复/清理判断 | 差异 ID |
|---|---|---|---|
| ScreenCaptureKit 流异常停止 | `Capturer.stream(_:didStopWithError:)` 只 `Log.error`（`Capturer.swift:108-110`） | **不完整**：不通知 `Session`，不停编码器/不通知手机，也不重建；界面可能黑屏/冻结但显示“投屏中” | R1 |
| CGVirtualDisplay 被系统终止 | `terminationHandler` 只 `Log.info`（`VirtualDisplay.swift:80`）；`displayID` 保持旧值 | **不完整**：`Session` 仍以为显示器存在，采集可能失败但 R1 又只记日志；重连时 `ensureOnline` 才可能重建，会话中无恢复或状态迁移 | R2 |
| VideoToolbox 编码器失败 | 创建返回 nil → `Session.startStream()` 走 `fatal()` 发 BYE/dropClient（`Session.swift:259-260,339-343`）；运行时编码回调失败 → `Encoder` 调 `onFailure`，`Session` 仅 `requestKeyframe()`（`Session.swift:302-306`、`Encoder.swift:80-97`） | **不完整**：无 H.264 fallback、无失败计数/退避、无 ERROR；持续回调失败可能循环请求关键帧；创建失败不断重连重试 | R3/C2 |
| USB 断开 | Host `SO_RCVTIMEO=3 s` 读超时 → 断开 → 停流，保留虚拟屏 10 s（`Server.swift:111-112,122-143`、`Session.swift:141-152`）；Android 每秒重连，重连后 `ensureOnline`/重建显示并重启流（`Session.swift:188-203`、`Connection.kt:71-104`） | **设计方向合理**：有宽限与在线校验；本次未实测 ≤5 s、反复插拔和资源释放；无退避上限；正常路径可保留 | —（见 §6） |
| Host 崩溃 | 进程退出时虚拟屏对象随之消失；GUI `HostProcess` 的 `terminationHandler` 报告退出码，`AppState.hostExited` 置 `.failed` 并清理手机 Activity/reverse（`HostProcess.swift:54-67`、`AppState.swift:538-550`）；独立运行 Host 时手机只会无限重连 | **GUI 路径有基本清理与错误显示**；无自动重启/恢复；独立 CLI 无清理兜底。可作为 V1 明确失败策略接受，但需真机验收 | —（见 §6） |
| macOS 睡眠/唤醒 | Host/GUI 未监听 `NSWorkspace` 睡眠/唤醒通知，也没有唤醒后检查显示器/SCK/socket/adb reverse 的代码 | **未验证、无显式恢复路径**；SPEC §9.2 与 M4-005 要求处理该场景；不能凭源码之外的经验宣称已支持 | R6 |
| Android Activity 生命周期 | `surfaceDestroyed` 仅 `decoder.setSurface(null)` 并隐藏光标（`MainActivity.kt:137-140`）；`saved`/connection 继续存在；`onDestroy` 才停 connection/release decoder（`MainActivity.kt:117-122`）；`onPause/onStop` 无处理 | **部分**：旋转经 `onConfigurationChanged` + 300 ms 防抖发 RESIZE（`MainActivity.kt:142-162`），Surface 重建有处理；但退到后台/失去 Surface 后连接不断，解码器配置仍在，`VideoDecoder` 可在无 codec 时积累到 30 帧再丢弃/请求关键帧（`VideoDecoder.kt:107-127,131-157`），Host 继续编码发送；无可见状态/恢复策略 | R4 |
| Android 解码器失败 | configure 阶段低延迟失败回退标准；两者都失败静默返回；onError 用同一配置重建并请求关键帧（`VideoDecoder.kt:147-201,281-288`） | **不完整**：无 H.264 降级、无 ERROR 给 Host、无重试次数/退避；可能黑屏或反复重建 | C3/R |
| 写队列/断开清理 | 控制消息 `Server.send()` 直接 `writeQueue.async`，无容量上限；`readLoop` 断开时在 `writeQueue.sync {}` 等待所有写完成后才 shutdown/close（`Server.swift:51-52,57-95,122-143`） | **风险**：慢/不读客户端会使控制消息和 CURSOR/CONFIG 在队列堆积；若 socket 发送阻塞，`writeQueue.sync` 可能延迟断线清理/新连接处理。源码结构判断，未做压力复现 | R5 |
| 连接回调竞态（源码推断） | `Server.readLoop` 先把 `clientFD=-1`，执行 `writeQueue.sync` 后才调用 `clientDisconnected()`；期间 `acceptLoop` 可接受新连接并先调用 `clientConnected()`。`Session` 回调不带连接 ID/代际（`Server.swift:97-143`、`Session.swift:130-153`） | **潜在竞态**：若新连接的 `clientConnected` 先于旧连接的 `clientDisconnected` 进入 `Session.queue`，旧断开可能停掉新流并安排延迟移除虚拟屏。需连接 token/显式状态机消除，并做竞态测试（未实测复现） | R3 |

#### 恢复差异清单

| ID | 不一致项 | 依据（源码/文档） | 分类 | 影响范围 | V1 影响 |
|---|---|---|---|---|---|
| **R1** | ScreenCaptureKit 的 `didStopWithError` 只记日志，不通知 Session，不触发停流/重建/报错 | `Capturer.swift:108-110`；`SPEC.md §4.3` 要求 recover from capture errors；`§9.2` | **D** | 采集失败后会话“假正常”；黑屏/冻结；GUI 仍显示投屏中；无自动恢复或明确错误 | **必须**。至少将事件送入统一状态机；决定重建流、重建会话或失败上报 |
| **R2** | CGVirtualDisplay 系统终止回调只记日志，Session/显示状态不迁移 | `VirtualDisplay.swift:80`；`Session.swift` 无 termination 事件处理；`SPEC.md §2.1, §9.2` | **D** | 显示器消失后继续向旧 displayID 采集/发送；黑屏；`ensureOnline` 仅在下次 HELLO 时触发 | **必须**。终止事件应使当前显示器标记离线，停止/重建流并通知 GUI/手机，或明确失败 |
| **R3** | 会话状态隐式、无统一失败处理/健康上报；GUI 只用 Host 进程是否存活判定 `.running`；连接回调无代际标识存在竞态风险 | `Session.swift:93-104,132-169,326-343`；`AppState.swift:489-498,538-550`；`HostProcess.swift:54-67`；`Server.swift:97-143`；`AGENTS.md §5.5`；`SPEC.md §9.2` | **D** | SCK/显示/编码/解码失败都可能停留在 `.running` 且手机黑屏；无法诊断；连接快速切换时可能误清理新流 | **必须**。即便 V1 不做全部自动恢复，也必须有显式状态、失败检测、清理与可见错误；建议引入连接代际 token |
| **R4** | Android 后台/Surface 丢失策略不完整：Surface 丢失后连接继续，无 `onPause/onStop` 处理，解码器无 codec 时可积累帧；无状态显示 | `MainActivity.kt:109-145,117-122`；`VideoDecoder.kt:68-80,107-127,131-157`；`SPEC.md §8.2, §9.2` | **D** | 切后台/被遮挡时仍保持连接和上传，恢复时队列积压/关键帧抖动；手机端无法区分等待/重连/错误；电源与流量浪费 | **推荐在 V1 前明确 Android 生命周期策略**：退后台时暂停/断开并显示状态，恢复时重建解码并请求关键帧；至少增加最小状态 UI |
| **R5** | Host 控制消息写队列无上界、无优先级/合并；socket 阻塞写可能拖住断线清理；控制消息持续产生时存在内存/清理延迟风险 | `Server.swift:51-52,55-95,122-143`；`Session.swift:318-323`（每 8 ms 轮询变化发送 CURSOR）；`FrameGate` 已经对视频有界，但控制队列没有 | **D** | 弱网/异常客户端/长时间无人读取时控制消息堆积；断线清理延迟；`CURSOR` 高频消息可放大小问题 | **推荐在 V1 前有界化/合并控制消息、限制写阻塞与清理等待**；至少加容量上限与丢弃/合并策略，并做慢客户端测试 |
| **R6** | macOS 睡眠/唤醒无显式处理或验证；无唤醒后显示器/SCK/socket/adb reverse 校验 | Host/GUI 无 `NSWorkspace` 睡眠/唤醒监听；`SPEC.md §9.2`；`DEVELOPMENT_PLAN.md M4-005` 要求测试睡眠唤醒 | **B** | 睡眠唤醒后可能显示消失、采集停止、TCP 超时、ADB reverse 失效；用户需重新开始投屏 | **待实测后定策略**。V1 不能宣称支持直到真机/真机系统测试通过；若测试失败，需在 Host/GUI 增加唤醒恢复或明确错误提示 |

#### 总体判断【判断】

当前结构**足以支撑 happy-path 和基础 USB 断线重连原型**，但**不足以直接支撑 V1 稳定性承诺**。原因不是视频链路性能设计差，而是：

1. 关键异步失败源（SCK、CGVirtualDisplay、VideoToolbox、MediaCodec、睡眠唤醒）**没有统一事件入口**和显式状态迁移；
2. 失败后**不保证清理旧流/旧显示/旧编码器**，也不保证通知 GUI 或手机；
3. GUI 状态以 Host 进程存活为中心，而非以流健康为中心；
4. 连接/写队列缺少代际标识、上界和阻塞隔离，增加竞态与清理风险。

建议优先实现“可观测 + 可清理 + 有界重试”的最小状态机，再逐项增加自动恢复；不应先堆叠 Wi-Fi 或大重构。

---

### 3.6 产品形态与平台支持

#### 事实

- **macOS UI**：`JAndMacApp` 使用 SwiftUI `Window("JAndMac", id: "main")`，默认 1220×800、最小 1060×700，带侧栏、排列画布、日志面板与设置；不是 `MenuBarExtra`；`gui-mac/Resources/Info.plist` 没有设置仅菜单栏/代理应用的 `LSUIElement`。`SPEC.md §8.1` 要求 V1“Menu bar application”，避免大型配置界面（`JAndMacApp.swift:9-22`、`MainView`/`Sidebar`/`LogPanelView`、`SettingsView.swift`）。
- **GUI 增强功能**：扩展/镜像切换、显示器排列画布、吸附/防重叠、按序列号持久化、权限助手、内嵌 Host/APK/adb、运行日志、自动安装/反转/启动和退出清理，均超出原 SPEC 的最小描述，但对应真实桌面使用流程（`Models.swift:73-130`、`DisplayArranger.swift:18-84`、`AppState.swift:366-536`、`ResourceLocator.swift`、`README.md:7-19`）。
- **Android UI**：`MainActivity` 只有全屏 `SurfaceView` + 光标 `PopupWindow`，保持亮屏、隐藏系统栏；没有 `TextView`/状态页/错误对话框/诊断浮层（`MainActivity.kt:68-107`）。`SPEC.md §8.2` 明确要求 Disconnected/Waiting for Mac/Connecting/Connected/Reconnecting/Error 状态以及可选诊断 overlay。
- **Android 输入**：`TouchSender` 发送原始触摸，Host `InputInjector` 识别单击/双击/长按/拖动/双指滚动；与 `DEVELOPMENT_PLAN.md M4-002` 把识别放在 Android TouchHandler 的描述不同（`TouchSender.kt:7-41`、`InputInjector.swift:5-8,55-95`）。`TOUCH` 载荷为 `action u8 + pointerId u8 + pointerCount u8 + x u16 + y u16`，没有计划 M4-001 列出的 timestamp/display dimensions（`Protocol.swift:58-60`、`Protocol.kt:48-51`）。
- **macOS 平台**：
  - 声明：`SPEC.md §2.1` macOS 14+，Apple Silicon 与 Intel；`Package.swift`、`Info.plist` 声明 macOS 14。
  - 历史验证：M0-001/差距报告记录环境为 macOS 26.7.3 / Apple M1 Pro；代码注释记录了 macOS 26.2 与 26.7.3 的行为差异及 workaround（`VirtualDisplay.swift:13-17,60-65`）。
  - 当前已有 Host 产物 `host-mac/build/JAndMacHost.app/Contents/MacOS/jandmac` 经 `file` 只读检查为 `Mach-O 64-bit executable arm64`；构建脚本直接执行本机 `swift build`，没有 universal binary 步骤。未有 macOS 14/15 或 Intel 的构建/运行验收记录。
- **Android 平台**：
  - 声明：Android 12+；代码 `minSdk=31`、`targetSdk=35`，与声明一致（`client-android/app/build.gradle.kts:13-14`；`SPEC.md §2.2`）。
  - 已有实际运行记录：差距报告记载设备为 OnePlus OPD2413、Android 16 / API 36、2400×3392、density 420；历史文档记录为 OPPO OPD2413、Android 15、3392×2400（`README.md:126`、`docs/BUILDING.md:238`）。单台设备/单一系统版本不足以支撑“Android 12+”整段范围。

#### 产品/平台差异清单

| ID | 不一致项 | 依据（源码/文档） | 分类 | 影响范围 | V1 影响 |
|---|---|---|---|---|---|
| **U1** | macOS V1 实际是独立 SwiftUI 窗口控制中心，不是 SPEC 规定的菜单栏应用 | `JAndMacApp.swift:9-22`（`Window`、默认/最小尺寸）；`gui-mac/Resources/Info.plist` 无 `LSUIElement`；`SPEC.md §8.1`（Menu bar application） | **C** | 产品主界面、设置/日志/排列的呈现方式、GUI 开发量、用户预期与文档 | **必须决策**。可以认定当前窗口形态是合理演进并更新 SPEC，也可以改回菜单栏/混合；不能在计划与代码间悬而未决 |
| **U2** | macOS GUI 增加镜像模式、排列画布、权限助手、内嵌资源和自动启动编排等原计划未细化/未要求的能力 | `Models.swift:73-130`；`DisplayArranger.swift:18-84`；`AppState.swift:366-536`；`ResourceLocator.swift:25-113`；`README.md:7-19`；`SPEC.md §8.1` | **A** | GUI 复杂度与测试面增加，但提升可用性；排列画布依赖显示器身份 ID（Host/GUI 目前重复定义 `0x4A44/0x0001/1`，`VirtualDisplay.swift:9-11`、`DisplayArranger.swift:19-22`） | **建议保留**，并补齐文档/一致性维护；不要把“超出原规格”误判为缺陷而删掉 |
| **U3** | Android/Host 手势识别职责与计划 M4-002 不同；TOUCH 无 timestamp/display dimensions，与计划 M4-001 不同 | `TouchSender.kt:7-41`；`InputInjector.swift:5-8,55-95`；`Protocol.swift:58-60`；`Protocol.kt:48-51`；`DEVELOPMENT_PLAN.md M4-001/M4-002`；`SPEC.md §5.5` | **A** | 输入协议字段、手势逻辑所在端、延迟/测试责任 | **建议保留当前分工**（Host 识别更利于统一桌面手势与取消语义，归一化坐标由 Host 用当前显示 bounds 映射）；需同步更新 SPEC/计划，不要把计划文字当作实现缺陷。timestamp 若仅用于延迟统计可在后续版本加，非 V1 必需 |
| **U4** | Android 缺少 SPEC 要求的连接状态与错误界面、可选诊断信息 | `MainActivity.kt:68-107`（无状态 UI）；`SPEC.md §8.2`（Disconnected/Waiting/Connecting/Connected/Reconnecting/Error；可选诊断 overlay）；`Connection.kt:71-104` 只有日志/重连 | **B** | 用户无法区分等待建屏、断线重连、解码失败、Host 崩溃；客服/排错困难 | **建议 V1 前至少实现最小状态覆盖**（等待/连接中/已连接/重连/错误），不要长期只显示黑屏；诊断 overlay 可延后或默认隐藏 |
| **U5** | 平台支持声明范围大于已验证范围：声明 macOS 14+ 与 Intel；实际仅 macOS 26.7.3 arm64 验证；声明 Android 12+，实际只有单一 API 36 设备记录；开发文档与当前设备记录不一致 | `SPEC.md §2.1-2.2`；`host-mac/Package.swift`、`gui-mac/Package.swift`（macOS 14）；`client-android/app/build.gradle.kts:13-14`；本机 `sw_vers`/`file` 只读检查；差距报告设备属性；`README.md:126`、`docs/BUILDING.md:238` | **C** | V1 支持承诺、CI/真机测试成本、Intel/多 macOS 版本/多 Android 设备兼容性、打包方式（universal binary） | **必须决策**。推荐先明确 V1 已验证支持矩阵并逐步扩展；若要保留 macOS 14+/Intel 或 Android 12+ 全范围，需安排相应硬件/虚拟机测试和打包改动，不能以现有单机结果代替 |
| **U6** | `VirtualDisplayProvider` / `DisplayConfiguration` / `DisplayInfo` 抽象未实现；`VirtualDisplay` 具体类由 `Session` 直接持有（但私有 API 隔离本身已完成） | `AGENTS.md §5.2` 建议 Provider；`DEVELOPMENT_PLAN.md M1-003`；`VirtualDisplay.swift:7-24`；`Session.swift:89`；`SPEC.md §2.1` | **B** | 可测试性/可替换性；未来多显示器或不同虚拟屏实现会受限；当前现有单显示器功能无直接影响 | **可延后**。不建议为抽象而抽象或现在大重构；M1-003 验收时再决定是否仅抽值类型/协议，保持 `VirtualDisplay` 单点封装 |

#### 技术判断【判断】

- **当前产品形态是“窗口控制中心 + 纯全屏手机端”**，这与 SPEC 的“菜单栏 + 有状态手机端”不同。窗口控制中心已经承载大量有价值功能，强行按原文字回退为菜单栏会丢弃已验证的工作流；但手机端没有任何状态 UI 是明显的产品缺口，尤其当异常路径尚未自动恢复时，黑屏对用户不可解释。
- **平台支持必须从“声明”转为“已验证矩阵”**。`CGVirtualDisplay` 是私有 API，代码注释已明确 macOS 26.2 → 26.7.3 行为发生变化；在 macOS 14/15、Intel 上无证据前，不能把 `LSMinimumSystemVersion=14.0` 当作已支持承诺。

---

### 3.7 文档与代码不同步（E 类）

| ID | 不一致项 | 依据（源码/文档） | 分类 | 影响范围 | V1 影响 |
|---|---|---|---|---|---|
| **E1** | README/BUILDING 中协议版本、兼容性、排错数字与当前实现不一致 | `README.md:15` 写“协议 v2”；`docs/BUILDING.md:132` 写“Android 客户端为 v3；Host 按手机上报 version 选择布局，**双向向后兼容**”；`docs/BUILDING.md:287` 写“检查 Android 端 `Protocol.VERSION=2`”；`docs/BUILDING.md:251` 仍写 4 s 模式等待，而源码为 10 s（`VirtualDisplay.swift:187-223`） | **E** | 开发者/测试者按照文档排查会被误导；兼容性承诺不可靠 | 文档修正即可；应在任何兼容性测试或发布说明前修正 |
| **E2** | 源码注释仍写协议 v2，与 v3 实现/常量不符 | `Protocol.swift:3` “Wire protocol v2”；`Protocol.kt:5` “Wire protocol v2”，同文件 `VERSION=3`（`Protocol.kt:7`）；`Protocol.swift:10` 注释写 HELLO capabilities 是 protocol v2，实际 v1 也兼容可选读取 | **E** | 阅读代码者误解当前版本；与测试/文档不一致 | 随协议整理一并修正 |
| **E3** | 真机验证记录与后来观测的当前设备/系统不完全一致，且 BUILDING 同时保留“当前没有连接真机”旧句 | `docs/BUILDING.md:236` “当前环境没有连接真机”；同文件 `:238` 2026-12-29 记录 OPPO OPD2413 / Android 15 / 3392×2400；`README.md:126` 同；差距报告 §2.2 记录本次设备查询为 OnePlus OPD2413 / Android 16 / API 36 / 2400×3392 / density 420（详见差距报告，本次未重测设备） | **E** | 验收证据可信度、设备回归范围；不能把 Android 15 的旧结论直接当作 Android 16 当前结论 | 需要由真实设备重测形成新的验证记录，并明确保留历史记录的时间戳/设备版本；不要把旧验证写进当前版本声明 |
| **E4** | 正式架构/协议文档缺失，SPEC 仍是初始规范，未反映已接受的演进项 | `DEVELOPMENT_PLAN.md M0-003` 要求 `docs/ARCHITECTURE.md` 与必要时更新 `SPEC.md`；当前无 `docs/ARCHITECTURE.md`、无正式 `PROTOCOL.md`；`SPEC.md §12` 要求架构变更记录并同步 SPEC；`AGENTS.md §4` 列出 `protocol/PROTOCOL.md`、`protocol/test-vectors/` 等目标结构 | **E** | 没有单一协议/架构真源；每条实现细节只能在源码或零散 BUILDING 段落里推断；后续修复/测试难有共同契约 | 本报告是决策输入；待用户确认后应更新 SPEC/ARCHITECTURE/PROTOCOL 与 README/BUILDING，并补协议测试向量；本任务不修改这些文档 |

---

## 4. 差异分类汇总

### 4.1 分类定义

| 分类 | 含义 | 处理原则 |
|---|---|---|
| **A：合理技术演进** | 为解决真实问题（光标拖影、建屏慢、旧帧堆积、产品化体验等）而对原方向做的改进，不违背核心目标 | 建议保留；写入正式文档；补测试/验收 |
| **B：计划内但尚未实现** | SPEC/计划明确列出或明显属于未来里程碑，当前未实现或仅部分实现 | 明确版本归属（V1 / V1.5 / V2）；不要误当作缺陷或偷偷提前实现 |
| **C：与原始规格冲突，需要决策** | 规格明确写了一种做法，当前实现走了另一条路，二者不能同时作为正式基线 | 由用户选择并记录决策，更新 SPEC/协议文档后再实施 |
| **D：当前实现缺陷，需要修复** | 当前实现不满足自身安全/可靠/正确性要求，或使已承诺行为不成立 | 修代码并补测试；涉及协议/架构的按用户确认后的方案执行 |
| **E：文档与代码不同步** | 文档、注释、验证记录与源码不一致，或正式文档缺失导致真源不清 | 更新文档/记录；不改变代码行为 |

### 4.2 本次分类清单

| 分类 | ID 列表 | 数量 | 核心结论 |
|---|---|---:|---|
| **A** | P5（CURSOR 扩展）、P7（单向 BYE）、C5（编码/流控演进）、U2（GUI 产品增强）、U3（Host 侧手势与简化 TOUCH） | 5 | 当前最成熟的实现大多属于 A；建议保留并文档化，不要为了贴合旧文字回退 |
| **B** | P6（STYLUS/QUALITY/ERROR）、T1（Wi-Fi/M6 能力）、T2（Transport 抽象）、C1（解码能力上报）、C4（完整能力协商/自适应质量）、R6（睡眠唤醒）、U4（Android 状态 UI）、U6（VirtualDisplayProvider 抽象） | 8 | 大部分属于 V1.5/M6 或后续工程化；其中 **ERROR 的 V1 最小能力**、**Android 状态 UI**、**最低限度解码能力校验**建议前置到 V1 |
| **C** | P1（5 vs 18 字节头）、P3（FRAME 元数据）、U1（窗口 vs 菜单栏）、U5（平台支持范围） | 4 | 四项必须由用户确认；其中 P1/P3 是协议契约，U1/U5 是产品与支持承诺 |
| **D** | P2（CONFIG 版本解析/旧 Host 兼容）、P4（消息校验）、S1（无会话认证）、C2（编码器无 H.264 回退）、C3（解码器失败无反馈/无降级）、R1（SCK 错误不传播）、R2（显示器终止不传播）、R3（隐式会话状态/健康上报/回调竞态）、R4（Android 后台生命周期）、R5（控制写队列无界/清理阻塞） | 10 | 这些是 V1 稳定与安全的主要缺口；缺少它们时，系统在正常 USB 会话中可用，但在异常/恶意/换设备场景会静默黑屏、失控或存在越权输入风险 |
| **E** | E1（README/BUILDING 不一致）、E2（源码注释 v2）、E3（设备验证记录漂移）、E4（正式架构/协议文档缺失） | 4 | 在做出 C 类协议/产品决策后，必须同步文档，否则会持续误导实现和验收 |

> 合计 31 项：A 5、B 8、C 4、D 10、E 4。分类是**审查归类**，不是实施授权；任何 D 项修复、C 项协议改动或 B 项提前实现都需用户确认后另立任务。

---

## 5. 对 V1.0 的影响

### 5.1 V1.0 范围内必须闭环的事项【判断】

按照 `SPEC.md` 的 V1.0 目标“Stable Wired Display”（USB、单设备、排除 Wi-Fi/手写笔/键盘/剪贴板/多设备/音频等非目标），建议把以下事项视为 V1 验收前必须决定或修复的集合：

1. **协议契约收敛（P1/P2/P3/P6/P7 + E1/E2/E4）**
   - 选定 5 字节或 18 字节头，更新 SPEC/PROTOCOL。
   - 明确 v3 与旧版本兼容范围；修复 v3 CONFIG 解析依赖本地常量的缺陷，或在文档和客户端行为上明确只支持当前 v3 Host。
   - 明确 FRAME 最小元数据（是否需要 sequence/逐帧 codec）和 CONFIG 版本/布局。
   - 补协议测试向量与畸形输入测试，避免后续修复互相回归。

2. **USB 会话安全（S1 + P4）**
   - 明确威胁模型，决定 V1 是否实施每会话 token/AUTH。**不建议**把“没有应用层认证”作为 V1 可接受风险，除非 V1 明确只用于个人可信环境并有书面风险接受。
   - 认证通过前禁止任何显示器/采集/输入副作用。
   - 对 HELLO/RESIZE/TOUCH/CONFIG 等做逐消息长度、范围与顺序校验，拒绝畸形/尾随字段，限制显示尺寸等参数。

3. **异常检测、清理与状态可见性（R1/R2/R3/R4/R5，以及 R6 的测试结论）**
   - SCK 停止、虚拟显示器终止、编码器失败、解码器失败、断线、睡眠唤醒都要有明确状态迁移或至少明确失败并通知 GUI/手机；不能继续显示 `running` 而黑屏。
   - 修复/避免连接回调竞态（连接代际 token）。
   - 控制队列有界/可合并/可丢弃，清理不被阻塞写拖死。
   - Android 明确后台/失去 Surface 的策略，并至少显示等待/重连/错误状态（U4）。
   - 睡眠唤醒先按 M4-005 真机测试，按结果决定自动恢复或显式提示。

4. **编解码最低失败闭环（C1-C4）**
   - 保留 HEVC 优先、H.264 兼容和现有硬件加速路线。
   - 至少实现 Host 侧 HEVC 创建/运行时失败 → H.264 回退（带重试上限/退避），并让 Android 解码 configure/运行失败能反馈给 Host 或明确终止链路。
   - 在目标分辨率/帧率超过解码能力时，应有可诊断的降级/报错，而不是黑屏重连。
   - 完整 profile/level 能力库、动态 QUALITY/自适应码率可留到 V1.5/M6，但**协议上要为此留出 ERROR/能力字段的演进空间**。

5. **产品形态与平台范围确认（U1/U2/U3/U4/U5 + E3/E4）**
   - 确认 macOS V1 主界面形态（窗口控制中心或菜单栏/混合），并将排列画布、镜像、权限助手等 A 类演进纳入正式规格。
   - 确认 Android V1 最小状态 UI；将 Host 侧手势/TOUCH 简化同步进计划。
   - 明确 V1 的 macOS/Android 支持矩阵并据此安排验证与打包（Intel 若不在 V1 范围则明确写出；Android 12+ 若保留则安排代表版本测试）。

### 5.2 可延后、不应阻塞 V1 的事项

| 事项 | 归属版本 | 理由 |
|---|---|---|
| Wi-Fi 发现/配对/认证/加密/连接管理/自适应质量 | M6 / V1.5 | SPEC 明确排除在 V1 外；当前 USB 链路尚未稳定，按计划顺序不应提前启动 |
| 通用 `Transport` 抽象 / UDP / Network framework 重写 | M6 前或 M6 | 现在引入只会增加改动面；等 auth/session 边界明确后自然抽离 |
| `STYLUS` 手写笔消息 | V2 / M7 | SPEC 明确非 V1 目标 |
| 完整 profile/level 能力库、动态码率/帧率自适应、`QUALITY` 双向调节 | V1.5 / M6（最低限度的失败校验见 §5.1） | USB 下当前静态自动/手动码率可工作；动态质量主要在无线/拥塞场景收益高，需先有测量能力 |
| `VirtualDisplayProvider` 正式协议抽象 | 后续重构 / M1 收尾 | 私有 API 已经隔离在单文件；无当前功能阻塞，避免为抽象而抽象 |
| 多设备/多显示器、键盘、剪贴板、HDR、音频 | V2/V3 或非目标 | SPEC §1.4 明确非 V1 目标 |
| 完整自动化 CI / 公证上架 / universal binary | M5 后按平台矩阵决定 | 取决于 U5 的平台范围决策；不影响当前技术方向审查结论 |

### 5.3 结论【判断】

**当前实现的核心技术方向是对的，问题在于“原型的成功路径”与“V1 的产品承诺”之间缺一层协议/安全/状态契约。** V1 不需要重写视频链路，也不需要在此时做 Wi-Fi 或通用 Transport 抽象；需要先完成 M0-003 的决策和协议文档收敛，再围绕 auth、消息校验、失败状态机、最低编解码回退和平台/UI 范围做小而明确的修复。

---

## 6. 推荐决策及其理由（全部待用户确认）

> 以下均为 **【建议】**，不是已定方案；特别是协议头、认证、平台矩阵不能由本报告代替用户决策。

### D1. 协议头与协议基线

**建议：保留当前 5 字节头（`Type u8 + Length u32 大端 + Payload`），将当前 V3 线协议正式化到 `SPEC.md` / `docs/PROTOCOL.md`，不采用 18 字节头重写。**

理由：

- 当前 Host/Android 都以 5 字节头实现了完整链路，端到端代码一致；18 字节头中的 Magic/Flags/Sequence 当前没有真实功能依赖。
- 上层已有 HELLO version、长度上限和 TCP 顺序保证；在没有明确 V1 需求（例如多路复用、跨连接乱序恢复、抓包自同步）前，重写头部收益低、风险高。
- **但这只是推荐，不是“5 字节更正确”的断言**：若用户认为显式 Magic/Flags/Sequence 对 V1 诊断/扩展是必需，则应把 18 字节头作为一次正式协议升级，而不是局部修改。
- 不论选哪种，必须同步 `SPEC.md`、协议文档、两端代码和测试向量；不得继续保留双重真源。

### D2. 版本兼容策略

**建议：V1 正式兼容契约以当前 v3 为基线；Host 对 v1/v2 客户端的兼容如果保留，必须通过测试向量验证并写入协议；不再声称“v3 客户端自动兼容旧 Host”。**

理由：

- 当前 Android 解析 CONFIG 使用自身常量而非协商版本，这是客观缺陷；不能靠文档承诺掩盖。
- 若保留旧 Host 兼容，需要增加 Host 版本标识/布局标记或在 CONFIG 中显式携带版本布局；这会改变协议，需与 D1 一并决策。
- 对 V1 最省风险的做法是先修正确性（按协商版本或明确拒绝），把旧版本兼容限定为可验证范围；旧客户端兼容可继续作为 Host 的 best-effort 能力。

### D3. FRAME/CONFIG 最小协议

**建议：V1 接受当前 CONFIG 三版本内容与 FRAME 最小载荷（key + PTS + Annex B，codec 由 CONFIG 指定，长度在 5 字节头），不强制增加逐帧 codec；如需观测再增加 `sequence`。但必须补协议文档、严格解析和错误反馈（CONFIG 失败/ERROR）。**

理由：

- 单会话单 codec 的流中，每帧重复 codec ID 冗余；TCP 有序且 CONFIG 先于依赖帧；当前解码器实现依赖参数集与 CONFIG，重写代价大于收益。
- 但“当前能跑”不等于“契约完整”：SPEC 写了 sequence/codec，必须由用户确认接受最小模型并更新 SPEC；若后续需要丢帧/延迟统计，可在兼容升级中加入 sequence，不影响 V1 功能。

### D4. V1 USB 认证

**建议：在 V1 范围内引入会话级 token/AUTH（最小可行），不要仅依赖 ADB 授权和 `127.0.0.1`。**

理由：

- `127.0.0.1` 只阻止局域网直连；`adb reverse` 会把端口暴露给手机上有网络权限的其他应用，Mac 本机进程也可访问。
- 当前没有认证，任何先连接者都可以触发 `HELLO` 建屏、`TOUCH` 注入（若辅助功能已授权）、`RESIZE` 重建流；这是一个真实的控制面授权缺陷，而不是只有 Wi-Fi 才需要解决的问题。
- 推荐先明确：每次会话随机 token；GUI/ADB 引导；认证在任何显示/采集/输入副作用之前；失败限速、超时、断开即失效、不落日志；具体用现有 `AUTH` 还是新握手形式由协议设计定。
- 如果决定 V1 暂不做认证，应视为明确的风险接受，并在 SPEC/README 写明仅用于个人可信 USB 环境；但这不推荐作为公开分发版本的默认状态。
- Wi-Fi 仍需独立配对/加密方案，不在本轮实现。

### D5. 输入校验与协议健壮性

**建议：V1 前对每类消息实施精确 schema 校验：版本/类型、固定长度或最小长度、范围（尺寸、DPI、maxFps、action、pointerCount、归一化坐标）、未知消息、尾随字节策略、消息顺序（握手/显示/输入）；超出范围直接拒绝并合理断开。**

理由：AGENTS §10 与 SPEC §10 已要求拒绝畸形消息；当前不校验会直接进入显示/输入路径。此项应与协议文档/测试向量一起实施，不依赖是否做 token。

### D6. 会话恢复与状态机

**建议：在 Host 增加显式的会话监督/状态机（即使先保持轻量），把 SCK 停止、虚拟显示器终止、编码器失败、解码器错误、socket 断开、睡眠唤醒作为事件；所有状态变化在 Session 串行队列上处理，并带连接/流代际 token。V1 的最低要求是“检测到故障 → 停流/清理 → 通知 GUI 和手机 → 可预期恢复或明确失败”，不允许静默黑屏。**

推荐细节：

- 采集/显示器/编码器瞬时失败：最多有界重建一次或按退避次数重试；连续失败 fail-fast，向 GUI/Android 显示原因，避免无限重连。
- 保留现有 USB 断线 10 s 宽限 + 1 s 重试 + `ensureOnline`，但加连接代际 token 防竞态，并实测 ≤5 s 恢复。
- 控制消息写队列有界/合并（CURSOR 可合并，PONG 可合并，CONFIG/BYE 有优先级/容量约束），避免阻塞写拖住清理。
- Android 退后台/Surface 丢失时暂停或断开并显示重连状态，恢复后重新 configure + 请求关键帧。
- 睡眠唤醒先按 M4-005 真机测试；若失败，增加唤醒后的显示器/SCK/socket/reverse 检查与恢复。

### D7. 编解码能力与回退

**建议：保留 HEVC 优先、H.264 兼容和当前硬件编码/解码路线；V1 增加运行时 H.264 回退、解码 configure 失败反馈（ERROR/ACK），并在开始流前至少校验目标尺寸/编码器可用性。完整的 profile/level 能力库和动态自适应质量延后到 V1.5/M6。**

理由：

- 当前主要风险是“HEVC 准入时可用但目标分辨率/运行中失败”；只靠 `codecMask` 和 1080p doctor 不足以覆盖真实设备差异。
- 在未定义 ERROR/CONFIG 反馈前直接加复杂能力协商会改动协议；建议先定义最小反馈和回退状态，后续再扩展 profile/level 字段。
- 自动码率、2 s GOP、latest-frame-wins、vsync 等 A 类演进保留；其性能收益需靠 M5-005 实测证明，不凭代码存在宣称。

### D8. Wi-Fi 与 Transport

**建议：确认 Wi-Fi 仍为 M6 / V1.5，不在 V1 实现；当前不新增 `Transport` 抽象、不引入 UDP、不为了未来 Wi-Fi 重写现有链路。**

理由：符合 SPEC 路线图与 AGENTS 优先级；当前应先稳定 USB。可在 D6 状态机重构时自然划出连接接口，等 M6 再正式实现发现、配对、认证、连接管理和质量反馈。

### D9. 产品形态、Android UI 与手势分工

**建议：**

- **macOS**：保留当前独立窗口控制中心作为 V1 主界面，更新 SPEC §8.1；排列画布、镜像、权限助手等保留；菜单栏快捷入口可作为后续增强，不要求现在改回纯菜单栏。
- **Android**：V1 前至少增加非阻塞的最小状态显示/提示（等待、连接、重连、错误；可选诊断默认隐藏），不遮挡正常全屏视频；保持纯 SurfaceView + 光标层作为核心渲染。
- **手势分工与 TOUCH 字段**：保留 Host 侧 `InputInjector` 识别和归一化坐标简化，同步更新 DEVELOPMENT_PLAN/SPEC；timestamp 只有在明确用于延迟统计/排序需求时再纳入协议。

### D10. 平台支持矩阵

**建议：先以一版已验证/可复现的矩阵作为 V1 承诺，再按测试能力扩展；不要把“声明支持”当作“已验证支持”。**

- 选项 1（范围收敛，推荐用于尽快稳定 V1）：V1 承诺 macOS 26.x Apple Silicon（当前验证环境）与 Android 16/当前设备类，其它版本标注“未验证/后续版本”。
- 选项 2（保留大范围承诺）：保留 macOS 14+ Apple Silicon + Intel、Android 12+，但需安排对应 macOS 14/15、Intel 硬件/构建（universal binary）、Android 12–15 代表设备与多厂商设备测试，并在验收记录中逐项签字。
- 无论哪种，先修正 `README.md`/`docs/BUILDING.md` 的设备记录与实际一致；Intel 若保留，必须验证私有 `CGVirtualDisplay` 与 VideoToolbox 硬件编码可用性。

### D11. 文档同步

**建议：用户确认本报告后，另立文档任务更新：**

- 更新 `SPEC.md`：协议头/版本兼容、FRAME 最小元数据、窗口 UI、A 类演进（光标/自动码率/GOP/手势分工）、安全与支持矩阵。
- 新增/补齐 `docs/ARCHITECTURE.md`、`docs/PROTOCOL.md`（或 `protocol/PROTOCOL.md`）、协议测试向量说明；更新 `README.md`、`docs/BUILDING.md` 的版本/兼容性/设备记录。
- 保持 `DEVELOPMENT_PLAN.md` 的 M0-003 交付和状态一致；本文档任务未确认前不要改源码或协议。

---

## 7. 需要用户确认的问题清单

> 以下每个问题都需要用户明确选择；标注“推荐”的只是建议选项，未确认前不执行。可以逐项回复，也可整体确认推荐项。

1. **协议头（P1）**：V1 保留当前 5 字节头并正式化为 v3 协议（推荐），还是改用 SPEC 的 18 字节头重写？如果保留，是否接受“Type u8 + Length u32 大端 + Payload”作为正式线格式？
2. **旧版本兼容（P2）**：V1 是否接受“以 v3↔v3 为主、Host 对 v1/v2 客户端仅做经测试的 best-effort、不再承诺 v3 客户端兼容旧 Host”？如果必须双向兼容旧版本，是否允许在协议中增加显式版本/布局标识（需协议变更）？
3. **FRAME/CONFIG 基线（P3）**：是否接受当前 CONFIG v3 布局（含 fps、显示点尺寸）与 FRAME 最小模型（key + PTS + Annex B，无 sequence/逐帧 codec，codec 由 CONFIG 指定），并在 SPEC/PROTOCOL 中固定下来？还是要求 V1 增加 sequence/逐帧 codec/ACK 等字段？
4. **USB 认证（S1）**：V1 是否要求为 USB 会话加入每会话 token/AUTH（推荐：是，且认证前不得创建/修改显示器或接受输入）？如果暂不做，是否明确接受“仅个人可信环境”的风险并在文档标注？另外，威胁模型与 token 经 GUI/ADB 的引导方式是否需要单独决策？
5. **消息校验（P4）**：是否同意 V1 前对 HELLO/RESIZE/TOUCH/KEYFRAME_REQUEST/PING/CONFIG/FRAME/CURSOR 等实施精确长度、范围、顺序和尾随字节校验，并加入畸形输入/测试向量？（推荐：是）
6. **失败恢复策略（R1-R6）**：是否接受以下 V1 原则——采集/显示器/编码器/解码器出错必须停止旧流、清理并通知 GUI/Android；瞬时故障允许有界自动重建一次，重复失败快速失败并显示错误；不允许继续显示“投屏中”而黑屏？对于 macOS 睡眠唤醒，是否同意先做 M4-005 实测，再决定是否必须自动恢复？
7. **编解码回退（C1-C4）**：V1 是否至少加入“HEVC 创建/运行时失败 → H.264 回退”和“Android 解码 configure/运行失败反馈给 Host（ERROR 或 ACK）”，并对目标分辨率做最低能力校验？完整的 profile/level 能力库与动态码率/QUALITY 是否延后到 V1.5/M6？（推荐：最低回退与反馈纳入 V1，完整自适应延后）
8. **Wi-Fi 与 Transport（T1/T2）**：确认 Wi-Fi 仍归 M6/V1.5、不在 V1 实现；本轮不新增 `Transport` 抽象/不引入 UDP/不重写网络栈，是否可以？
9. **macOS UI（U1/U2）**：V1 保留当前独立窗口控制中心（包括排列画布/镜像/权限助手/日志）并更新 SPEC（推荐），还是改为菜单栏应用或菜单栏+窗口混合？如果保留窗口，是否确认不再要求“避免大型配置界面”的旧表述？
10. **Android UI 与输入分工（U3/U4）**：V1 是否要求增加最小状态提示/界面（等待、连接中、已连接、重连、错误；诊断可选隐藏）？是否确认保留 Host 侧手势识别和当前 TOUCH 归一化坐标简化（无 timestamp/display dimensions）并同步更新计划/协议？
11. **平台支持矩阵（U5）**：V1 正式承诺支持哪些 macOS 版本与架构（是否包含 Intel；是否只承诺当前已验证的 macOS 26.x Apple Silicon 还是 macOS 14+）、哪些 Android 版本/设备？若保留 macOS 14+/Intel/Android 12+ 的广泛声明，是否接受安排对应测试与 universal 打包工作？
12. **后续任务授权（文档/M0-002）**：确认决策后，是否授权我先做“仅文档同步”任务（更新 SPEC/DEVELOPMENT_PLAN/README/BUILDING，并创建 ARCHITECTURE/PROTOCOL，不改源码/协议、不提交）？原计划中的 M0-002 原版运行时测试是补做、暂缓还是由你明确豁免？

---

## 8. 建议的后续实施顺序（确认后逐步执行，不自动开始）

> 以下顺序以“先固定契约，再修关键缺陷，再做真机验收”为原则；每步都应单独确认范围，不自动进入下一阶段，不自动创建提交。

1. **阶段 0：决策归档**
   - 用户回答 §7 问题；将选择记录为决策（可写入 ARCHITECTURE/PROTOCOL 或独立 ADR）。
   - 明确 V1 平台矩阵与 M0-002 处理方式。

2. **阶段 1：协议与文档基线（无行为重构）**
   - 更新 `SPEC.md`、新增 `docs/ARCHITECTURE.md` / `docs/PROTOCOL.md`（或 `protocol/PROTOCOL.md`），定义 5/18 字节选择、版本兼容、HELLO/CONFIG/FRAME/错误/关闭语义、支持矩阵。
   - 修正 README/BUILDING/源码注释的版本与设备记录（E1-E4）。
   - 补协议测试向量（HELLO v1/v2/v3、CONFIG 各版本、FRAME、TOUCH、CURSOR、畸形长度/字段）。
   - 交付物：文档和测试向量；不直接改协议实现，除非同时批准相应任务。

3. **阶段 2：协议正确性与输入校验**
   - 修复 Android CONFIG 版本解析缺陷（P2）；按确认后的兼容策略实现。
   - 按 D5 实现逐消息校验与拒绝策略（P4）；加协议单元/畸形输入测试。
   - 如确认：实现会话 token/AUTH（S1/D4）、认证前无副作用、失败限流/清理与测试。

4. **阶段 3：会话监督、异常恢复与编解码回退**
   - 在 Host 引入显式 Session 状态机/代际 token，接入 SCK（R1）、CGVirtualDisplay 终止（R2）、编码器失败（R3/C2）；GUI 按流健康而非仅进程状态展示。
   - 控制写队列有界/合并/清理隔离（R5）；修复连接回调竞态；Android 生命周期与最小状态 UI（R4/U4）。
   - 实现 HEVC→H.264 回退、Android configure/运行失败反馈/降级（C2/C3）、目标尺寸能力校验（C1 最低部分）；保留现有 A 类优化。
   - 按真机结果处理睡眠唤醒（R6），并补重连/清理/慢客户端测试。

5. **阶段 4：真实链路与稳定性验收**
   - 若 M0-002 仍属 M0 关闭条件，先补做或按用户决定豁免。
   - 复测 M1–M4 关键路径：设备连接/授权、建屏、扩展/镜像/排列、触摸注入、旋转/折屏、USB 断开与重连（≤5 s）、Host 崩溃清理、睡眠唤醒、启动/停止无残留、版本切换。
   - 按 M5-005 做 1/4/8 小时稳定性、延迟/丢帧/CPU/内存记录；按确认的 U5 矩阵补 macOS/Android 版本验证。
   - 更新验收记录并同步文档；只有用户明确要求时才创建提交。

6. **阶段 5（后续版本）**
   - M6/V1.5 再引入 Wi-Fi 发现/配对/认证/加密/Transport 抽象/自适应质量；本轮不实施。

---

## 9. 本次审查实际执行的检查、验证与限制

### 9.1 本次实际执行的检查【事实】

- 用 `git status --short --branch` 检查：审查开始时工作区干净，分支 `main` 跟踪 `origin/main`，HEAD 为 `35ae202 chore: import current JAndMac baseline`。
- 用 `test -e docs/M0-003-TECHNICAL-REVIEW.md` 确认报告路径原本不存在，随后仅创建本文件，未覆盖已有文件。
- 只读阅读了以下源码与文档（非穷尽列举）：
  - `SPEC.md`、`AGENTS.md`、`DEVELOPMENT_PLAN.md`、`README.md`、`docs/BUILDING.md`、`docs/IMPLEMENTATION_GAP_REPORT.md`、`docs/REFERENCE_ANALYSIS.md`；
  - Host：`Protocol.swift`、`Server.swift`、`Session.swift`、`Config.swift`、`main.swift`、`Capturer.swift`、`Encoder.swift`、`VirtualDisplay.swift`、`InputInjector.swift`、`CursorTracker.swift`；
  - GUI：`JAndMacApp.swift`、`Models.swift`、`AppState.swift`、`HostProcess.swift`、`DeviceManager.swift`、`DisplayArranger.swift`、`ResourceLocator.swift`、`SettingsView.swift` 相关行；
  - Android：`Protocol.kt`、`Connection.kt`、`MainActivity.kt`、`VideoDecoder.kt`、`TouchSender.kt`、`CursorView.kt`、`AndroidManifest.xml`、`app/build.gradle.kts`；
  - 构建配置/脚本：`Package.swift`、`Makefile`、`scripts/build-all.sh`、`scripts/env.sh`、Info.plist；
  - 参考项目只读核查：`macextend` 的 `Protocol.swift`、`Session.swift` 相关版本处理。
- 只读检查了本机当前环境：`sw_vers` 输出 macOS 26.7.3，`uname -m` 为 arm64；对已有 Host 构建产物执行 `file`，显示 arm64 可执行文件。
- **未执行**：`swift build`、Gradle 构建、`jandmac doctor`、`selftest`、任何投屏或真机操作、adb 设备重测、压力/性能测试、协议测试向量运行。

### 9.2 限制【事实 + 判断】

- 本报告是**静态源码/文档审查**，不是运行验证；不能替代 M0-002、真机端到端、权限 GUI 归属、性能或长时间稳定性验收。
- 旧 Host 兼容的研究基于当前源码与参考项目 v1 行为推断；未取得/运行 JAndMac 历史 v1/v2 Host 二进制，因此“旧 Host 会 BYE 还是发旧 CONFIG”需以具体旧版本实测为准；但当前 Android 解析器不按协商版本处理 CONFIG 的缺陷可由源码确定。
- 连接回调竞态、写队列阻塞清理等属于源码结构判断，尚未用并发/慢客户端测试复现；报告中已标注“未实测”。
- macOS 14/15、Intel、Android 12–15 及其它厂商设备均未在本次审查中验证；现有运行证据来自差距报告记录的环境与历史文档，不能当作当前版本在全部声明平台上的验收结果。
- 所有推荐方案（D1-D11）均需用户确认；本报告不构成对协议、认证、平台支持的既成决策，也不授权实施任何修复或功能开发。

---

**报告结束。等待用户确认 §7 决策清单后，再按授权范围进入下一阶段。**
