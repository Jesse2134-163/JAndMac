# JAndMac 架构说明（V1 基线）

**状态：** 当前实现架构 + V1 目标架构约束（基于 2026-12-30 M0-003 技术决策；状态同步于 2026-12-31 Git `main` `355a32c`）
**代码基线：** Git `main` 提交 `355a32c`（含审计 E.1 写路径/代际修复、`f5a934d` 的进程级 SIGPIPE 防护与认证后消息顺序状态机、`420fccd` 的 GUI adb 轮询重启策略修复，以及审计 E.2：`P1-5/P3-2` 光标 `forceSend()` 与 PopupWindow `dismiss()`、`P2-1` 虚拟屏刷新率跟随协商 fps、`P2-6/P3-3` Android 全量入站严格解析与坐标归一化统一、`P2-3` 触控 MOVE 合并与尾随补发）。三端 M5-007 认证源码均已落地：Host `AuthGate` 强制 AUTH、GUI Token 安全交付与状态机、Android Token 文件读取/ACK 与 AUTH 首发；自动化基线 Host 106/106、GUI 138/138、Android 104/104（348 用例）全通过。**M5-007D 真机验收主体已于 2026-12-31 在 OPD2413 通过（O1–O11 向量 13/13、场景 C/D/E/F Android 侧/G、T-01/T-06/T-13–T-15/T-18/T-21/T-24 Android 侧、日志零明文 Token、E.1 硬件复核与 E.2 探针：60/90/120 Hz 会话刷新、静态光标重发 + PopupWindow dismiss、短滑终点精度）；仍余 T-12/T-23/T-24 GUI 交互侧（仅 GUI 单测覆盖）、审计 P2-2/P2-4/P2-5 扩展评估与 10 分钟长稳，V1 平台验收待 M5-010 汇总，不得提前宣称通过。**
**决策依据：** [`docs/adr/0001-v1-technical-baseline.md`](adr/0001-v1-technical-baseline.md)、[`docs/M0-003-TECHNICAL-REVIEW.md`](M0-003-TECHNICAL-REVIEW.md)（历史决策快照）
**协议细节：** [`docs/PROTOCOL.md`](PROTOCOL.md)

> **阅读说明**
>
> - **【现状】**：M5-007B-02 已完成双端协议层（`Protocol.swift` / `Protocol.kt` 的 AUTH/ERROR 编解码、v3 严格校验与分帧测试）；M5-007B-03 已在 Host 侧接入 **`AuthGate`**（`Server.swift`/`Session.swift`/`main.swift` + `AuthGate.swift`/`TokenInputReader.swift`）：TCP accept 后强制先完成 AUTH，成功后才允许进入 Session；AUTH 前不创建虚拟显示器/采集/编码器/输入副作用；Token 经 stdin 管道首行与控制行管理，含 5s 绝对认证超时、3 次跨连接失败作废、30s TTL、认证槽与 `AUTH_IN_PROGRESS`。M5-007C 已在 GUI 侧接入 **`GuiAuthSession`** + `HostProcess` 分离 stdout/stderr 管道：`SecRandomCopyBytes` 生成 32 字节 Token、stdin 管道首行交付、`TOKEN_LOADED` ACK 后才发 `DELIVERED`、10s 交付超时、30s TTL、`INVALIDATE` 生命周期、token-free 状态行解析（`AUTH_OK` ≠ `SESSION_ONLINE`，仅 `SESSION_ONLINE` 置 `.running`）与 generation/sessionID/attempt 隔离。M5-007D 已在 Android 侧接入 `SessionTokenFile`（0600 文件读取即删除、仅含 `sessionID` 的 ack）、`AndroidAuthState` + `Connection.kt` AUTH 首发与入站严格校验、`AUTH_RETRY_EXHAUSTED` 内部通知，并在 GUI/Host 侧接入 retry-exhausted 恢复与 stdout 身份标记；2026-12-31 OPD2413 验收轮补齐 Host 进程级 SIGPIPE 防护、`setsockopt` 返回值检查与认证后消息顺序状态机，Android 发送 `RESIZE` 后清除 `streamStarted` 直到下一 `CONFIG` 再发送 `TOUCH`；审计 E.2（`355a32c`）补齐 Android 稳态入站严格 `parseHostMessage` + 严格分帧、双端坐标归一化统一、光标 `forceSend()`/PopupWindow `dismiss()`、虚拟屏刷新率跟随协商 fps（60/90/120 Hz 实测）与触控 MOVE 合并/尾随补发。**场景 C/D/E/F(Android 侧)/G、O1–O11/T-16、T-01/T-06/T-13–T-15/T-18/T-21/T-24(Android 侧)、日志零 Token 与 E.1 写队列/光标/触摸/旋转硬件复核均已实测通过，E.2 变更已由自动化测试（348 用例）与 OPD2413 探针验证；T-12/T-23/T-24 的 GUI 交互侧仅 GUI 单测覆盖，审计 P2-2/P2-4/P2-5 扩展评估与 M5-010 汇总验收仍待完成。**
> - **【V1 目标】**：M0-003 已决策、仍在实施或验收中的要求（T-12/T-23/T-24 GUI 交互侧确认与 10 分钟长稳、审计 P2-2/P2-4/P2-5 协议/行为扩展评估、M5-008 状态机/恢复与 Android 状态 UI、M5-009 编解码回退、M5-010 平台验收）。
> - 本文件不替代逐项源码审计（见 [`IMPLEMENTATION_GAP_REPORT.md`](IMPLEMENTATION_GAP_REPORT.md) 与 [`architecture/CURSOR_INPUT_FPS_AUDIT.md`](architecture/CURSOR_INPUT_FPS_AUDIT.md)），只说明架构、边界、数据流与目标约束。

---

## 1. 系统上下文与部署形态【现状】

JAndMac 由三个可执行部分组成，通过一条 USB + TCP 链路协作：

```text
┌──────────────────────────── macOS ─────────────────────────────┐
│ JAndMac.app（SwiftUI 独立窗口控制中心，dev.jandmac.gui）        │
│   AppState / 阶段状态机 / 启动与退出清理                         │
│   DeviceManager ── adb devices / install / reverse / am start   │
│   DisplayArranger ── CoreGraphics 显示器排列 / 镜像              │
│   HostProcess ── 启动 / 停止 / 收集 `jandmac run` 子进程日志     │
│   ResourceLocator ── 内嵌 Host.app、JAndMac.apk、adb            │
└──────────────────────────────┬─────────────────────────────────┘
                               │ 子进程 + 日志 + 信号
┌──────────────────────────────▼─────────────────────────────────┐
│ JAndMacHost.app（无窗口，`jandmac run`，dev.jandmac.host）       │
│   main / Config                                                │
│   Session（串行 queue 编排）                                    │
│     ├─ VirtualDisplay（CGVirtualDisplay 私有 API 单文件封装）    │
│     ├─ Capturer（ScreenCaptureKit → NV12）                      │
│     ├─ FrameGate（单帧在途 + 单 pending，latest-frame-wins）     │
│     ├─ Encoder（VideoToolbox HEVC/H.264，硬件+低延迟优先）       │
│     ├─ CursorTracker + InputInjector（CGEvent 注入与光标）       │
│     └─ Server（POSIX TCP 127.0.0.1:27183，串行写队列）           │
│           └─ Protocol.swift：5 字节头 + 消息编解码               │
└──────────────────────────────┬─────────────────────────────────┘
                               │ adb reverse tcp:27183 tcp:27183
                               │ （USB 数据线；TCP loopback）
┌──────────────────────────────▼─────────────────────────────────┐
│ Android 客户端（dev.jandmac，Kotlin，minSdk 31）                 │
│   MainActivity（全屏 SurfaceView + PopupWindow 光标覆盖层）       │
│   Connection（Socket 读/写线程、分帧解析、1 s 重连循环）          │
│   Protocol.kt（5 字节头 + 消息构造）                             │
│   VideoDecoder（MediaCodec + HandlerThread + Choreographer）     │
│   TouchSender（MotionEvent → 归一化 TOUCH）                      │
│   CursorView（独立子窗口光标绘制）                                │
└────────────────────────────────────────────────────────────────┘
```

- 交付物是单个 `JAndMac.app`，内嵌 Host 应用、APK 与 bundled `adb`（`gui-mac/Sources/JAndMacGUI/ResourceLocator.swift`、`DeviceManager.swift`）。
- 负责 TCC 权限的是嵌套的 `JAndMac Host`（Bundle ID `dev.jandmac.host`），不是外层控制窗口。

---

## 2. 组件职责【现状】

### 2.1 macOS GUI（`gui-mac/Sources/JAndMacGUI/`）

| 组件 | 文件 | 职责 |
|---|---|---|
| `JAndMacApp` / `AppDelegate` | `JAndMacApp.swift` | 独立 SwiftUI `Window`（最小 1060×700、默认 1220×800）；退出时 `cleanupForTermination()` |
| `AppState` | `AppState.swift` | 主线程发布状态；后台串行队列执行阻塞步骤；阶段状态 `idle → starting → running → stopping → idle / failed`；带 generation 取消启动/停止；管理 Host 进程生命周期与退出清理 |
| `DeviceManager` | `DeviceManager.swift` | 调用 `adb devices`（`ADB_MDNS=0`，超时重试）、`install -r -d`、`adb reverse tcp:27183`、`am start -S -W -n dev.jandmac/.MainActivity --ei port 27183`、`am force-stop`、`reverse --remove` |
| `DisplayArranger` | `DisplayArranger.swift` | 通过 `CGDisplayVendorNumber == 0x4A44`、`CGDisplayModelNumber == 1`、`CGDisplaySerialNumber == 1` 识别虚拟屏；`CGBeginDisplayConfiguration` / `CGConfigureDisplayOrigin` / `CGConfigureDisplayMirrorOfDisplay` 应用扩展/镜像与排列；12 pt 吸附、强制贴边、按 serial 持久化 |
| `HostProcess` | `HostProcess.swift` | 启动/停止 `jandmac run`（传 `--mode auto|mirror`、编码/帧率/码率/HiDPI/缩放等参数），收集 stdout/stderr 到日志，进程异常退出时回调 `AppState` |
| `ResourceLocator` | `ResourceLocator.swift` | 定位内嵌或开发布局的 Host 可执行文件、APK、adb |
| 视图层 | `Views/`、`Models.swift`、`SettingsView` 等 | 侧栏、显示器排列画布、设置、日志面板；运行中禁用画质设置、允许切换扩展/镜像 |

**产品形态（M0-003 决策）：** 该独立窗口控制中心是 **V1 正式产品形态**；早期 SPEC“V1 必须是菜单栏应用、避免大型配置界面”的要求已废除。保留设备管理、排列画布、扩展/镜像、权限助手、日志、Host 与 Android 启动/停止/清理。

### 2.2 macOS Host（`host-mac/Sources/JAndMacHost/`）

| 组件 | 文件 | 职责 |
|---|---|---|
| 入口 / CLI | `main.swift`、`Config.swift` | 子命令 `run / display / selftest / doctor / request-permissions / set-mode`；CLI 默认 `--port 27183`、`--codec auto`、`--fps 60`、`--bitrate 0`（自动）、`--hidpi`、`--scale 2.0`、`--no-input`、`--mirror`；`--wifi` 与非 `127.0.0.1` 的 `--bind` 明确报未实现 |
| `Session` | `Session.swift` | 接收 `Server` 回调，用串行 `queue` 编排：`hello`、`resize`、建屏/复用、`startStream`/`stopStream`、编码器/采集启动、`clientDisconnected` 10 s 宽限销毁、`shutdown` |
| `VirtualDisplay` | `VirtualDisplay.swift` | 通过 Objective-C runtime 使用 `CGVirtualDisplay` 私有类；固定身份 `vendor 0x4A44 / model 1 / serial 1`；`maxPixels` 2× 余量、10 s 等待、首次失败重建、`ensureOnline`；`CGVirtualDisplayMode.refreshRate` 跟随协商 fps（`create/resize/ensureOnline/apply` 与 `set-mode` 可选第 5 参数），被拒时记日志并回退 60 Hz；`terminationHandler` 当前只记日志 |
| `Capturer` | `Capturer.swift` | `SCStream` 仅采集虚拟显示器（按 `displayID` 过滤），输出 NV12、`queueDepth = 2`；提供每帧回调、亮度采样 `luminance(nx:ny:)`、`redeliverLast()`；`didStopWithError` 当前只记日志 |
| `Encoder` | `Encoder.swift` | `VTCompressionSession` 硬件编码器，HEVC/H.264，低延迟优先，失败仅降级到同 codec 非低延迟；无 B 帧、2 s GOP；自动码率 `0.18 × w × h × fps` clamp 12–80 Mbps，支持手动码率；输出 Annex B 访问单元 + 参数集；创建/运行失败回调当前不触发 H.264 回退 |
| `FrameGate`（在 `Session.swift`） | `Session.swift` | 单帧在途 + 单 pending 槽位：编码/写 socket 期间新帧只覆盖 pending；统计 `captured/encoded/coalesced` |
| `CursorTracker` / `CursorView` 对应 Host 逻辑 | `CursorTracker.swift`、`Session.swift` | 8 ms 轮询指针位置，按虚拟屏 bounds 归一化（四舍五入 `normalizedU16`）发 `CURSOR`；手机 `KEYFRAME_REQUEST` 时 `forceSend()` 清去重并重发当前状态（含静止指针）；约 16 Hz 采样指针附近亮度带滞回切换深浅箭头 |
| `InputInjector` | `InputInjector.swift` | 在 Host 侧识别单击/双击/长按右击/拖动/双指滚动并注入 `CGEvent`；布局变化后 1.5 s 静音触摸 |
| `Server` | `Server.swift` | POSIX TCP，仅绑定 `127.0.0.1:27183`，单客户端；接受后读线程按 5 字节头分帧并回调 `Session`；所有写经一个串行 `writeQueue`（控制消息与视频帧不交错）；3 s `SO_RCVTIMEO`；16 MiB 上限 |
| `Protocol.swift` | `Protocol.swift` | 5 字节头消息编解码；v1/v2/v3 `HELLO`/`CONFIG` 布局；`FRAME`、`PONG`、`BYE`、`CURSOR` 构造；`parseIncoming` 解析客户端消息 |

### 2.3 Android 客户端（`client-android/app/src/main/java/dev/jandmac/`）

| 组件 | 文件 | 职责 |
|---|---|---|
| `MainActivity` | `MainActivity.kt` | 全屏 `SurfaceView` + 光标 `PopupWindow`；保持亮屏、隐藏系统栏；`surfaceCreated` 启动 `Connection`，`surfaceDestroyed` 仅解绑 Surface 并隐藏光标（不可见时 `PopupWindow.dismiss()`，可见时 `showAtLocation`），`onDestroy` 停连接/释放解码器；`onConfigurationChanged` 与 `surfaceChanged` 300 ms 防抖后发 `RESIZE`；无连接状态 UI |
| `Connection` | `Connection.kt` | 连接 `127.0.0.1:port`（默认 27183）；读线程以 `readFrameStrict` 分帧、全部入站消息（首条与稳态 `CONFIG/FRAME/CURSOR/PONG/BYE/ERROR`）统一经严格 `parseHostMessage` 校验，畸形消息终结连接且不重连；单线程写 `PING`（每 1 s）与 `TOUCH/RESIZE/KEYFRAME_REQUEST`；失败 1 s 后重连；读到 `CONFIG` 前 30 s 超时、之后 3 s |
| `Protocol.kt` | `Protocol.kt` | `VERSION = 3`、`MAX_MESSAGE = 16 MiB`；构造 `HELLO`（11 字节）、`RESIZE`、`TOUCH`、`KEYFRAME_REQUEST`、`PING`；`StreamConfig`、`CursorState` |
| `VideoDecoder` | `VideoDecoder.kt` | `HandlerThread` 串行管理 codec 生命周期；硬件 + `FEATURE_LowLatency` 优先，配置失败回退标准模式；`Choreographer` 在下一个 vsync 上屏最新输出、丢弃旧输出；队列溢出丢到下一关键帧并请求关键帧；configure 失败静默、onError 用同一配置重建并请求关键帧 |
| `TouchSender` | `TouchSender.kt` | `MotionEvent` → 归一化坐标（0..65535，与 Host 同为四舍五入）；多指取仍按下手指的中点；`MoveCoalescer` 在 8 ms 窗口内仅保留最新 `MOVE`，UP/CANCEL/指针切换前补发尾随 `MOVE`；不识别手势 |
| `CursorView` | `CursorView.kt` | 独立 `PopupWindow` 绘制系统 `NSCursor.arrow` 位图（深/浅两版），不拦截触摸；按 `CONFIG` 的 pt 尺寸缩放，未知时回退 14×21 dp |

---

## 3. 端到端数据流与控制流【现状】

1. **启动编排（GUI）**：`AppState.start()` → 检查资源/权限 → 生成并交付 Token（GUI→Host stdin，GUI→Android 0600 文件 + `adb push` + ack）→ 启动 `jandmac run` → `adb install -r -d` → `adb reverse tcp:27183 tcp:27183` → `am start` → 等待认证与流上线。**【已实现】** `am start` 后不立即置 `.running`：Host stdout `AUTH_OK` 仅表示认证成功（`GuiAuthState.authenticated`），须等 Host `HELLO` 成功且 `startStream()` 完成后输出 `SESSION_ONLINE`，GUI 才设置 `phase = .running` 并应用显示器排列（见 §6.3、`docs/M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md` §3.2；三端 AUTH 已由 M5-007B/C/D 落地，真机端到端验收待 M5-007D）。
2. **连接与握手**：Android 连接 `127.0.0.1:27183`，发送 `HELLO`（version=3、像素尺寸、DPI、maxFps、硬件解码 codecMask、capabilities）。Host `Session.hello()` 校验版本 → `ensureOnline`/创建或复用虚拟显示器 → `startStream()` 创建 `Encoder` 与 `FrameGate` → 启动 `Capturer`。
3. **视频热路径**：
   - ScreenCaptureKit 输出 NV12 帧 → `FrameGate` 只允许一帧处于“编码 + 写 socket”，期间新帧只覆盖 pending。
   - `VideoToolbox` 输出 Annex B 访问单元；关键帧且参数集变化时 Host 先生成 `CONFIG`，再生成 `FRAME`（key + PTS + access unit），`CONFIG` 与 `FRAME` 进入同一串行写队列，保证顺序。
   - Android `Connection` 解析后交给 `VideoDecoder`（MediaCodec 硬件解码），输出 buffer 只保留最新一个，在下一个 vsync 上屏。
4. **控制与光标**：`PING/PONG` 每秒测 socket RTT；`TOUCH` 由 Host `InputInjector` 识别手势并注入；`RESIZE` 触发虚拟屏与流重建；Host 在 v2+ 且客户端 `capabilities bit0=1` 时关闭视频光标、通过 `CURSOR` 推送独立覆盖层状态。
5. **断开与清理**：正常停止时 Host 发 `BYE`、停流、销毁显示器；GUI `am force-stop` + `reverse --remove` + 结束 Host 进程。异常断线时 Host 停流并保留虚拟屏 10 s 等待重连；Android 1 s 后重连。

---

## 4. 线程、队列与背压模型【现状】

### Host

- **Session queue**（串行）：`hello`、`resize`、`clientConnected/Disconnected`、`startStream/stopStream`、显示销毁与重连宽限。
- **Server 读线程**：每连接一个线程 `readLoop`；`PING` 立即 `pong`；`TOUCH` 直接在读线程调用 `InputInjector.handle`（`InputInjector` 内部有自身串行队列）；`HELLO/RESIZE/KEYFRAME_REQUEST` 异步投递到 Session queue。
- **Server 写队列**（串行）：控制消息 `send()` 与 `sendFrame()` 都走 `writeQueue`；`FrameGate` 通过 `sendFrame` 的 completion 得知一帧写完后再放行下一帧。
- **采集/编码回调**：ScreenCaptureKit 回调 → `FrameGate.offer` → 编码 → `onOutput` → `sendFrame`。`onFailure` 当前仅 `requestKeyframe`。

### Android

- **读线程**：`Connection.readLoop` 阻塞读、解析、分发；`FRAME` 直接以 payload 切片提交给 `VideoDecoder`。
- **写线程**：单线程 `ScheduledExecutor` 发送 `PING` 与客户端消息，避免交叉写。
- **解码线程**：`VideoDecoder` 的 `HandlerThread` 串行负责 codec 创建/配置/提交/重建/释放；`Choreographer` 在 UI 线程 vsync 上屏最新输出。
- **UI 线程**：`MainActivity` 只接收 `CONFIG`/光标状态并更新视图；触摸由 `TouchSender` 读 UI 事件并投递到写线程。

### 目标约束（【V1 目标】，详见 §8.2）

- 控制消息写队列必须**有界**并合并可合并的瞬时状态（如 `CURSOR`、`PONG`），慢客户端/阻塞写不得无限占用内存或阻塞断线清理。
- 所有跨线程回调需带**连接/流代际标识**，旧连接回调不得影响新连接。
- 视频队列已有界（`FrameGate` 单帧 + 单 pending、解码器最新输出、输入队列溢出丢到关键帧），继续保持；新增机制不得破坏。

---

## 5. 当前分层与边界【现状 + V1 边界】

| 层 | SPEC 概念 | 当前实际 | 结论 |
|---|---|---|---|
| 显示管理 | `VirtualDisplayProvider` 抽象 | `VirtualDisplay` 具体类，私有 API 已在单文件隔离；Session 直接持有 | 私有 API 隔离达标；`Provider` 协议抽象未实现，M0-003 决定**延后，不为抽象而抽象**（M1-003 收尾时再定） |
| 采集 | `CaptureEngine` | `Capturer` 具体类 | 职责清晰 |
| 编码 | 独立编码器 | `Encoder` + `Session` 中的 `FrameGate` | 编码不依赖 socket；但失败恢复与回退在 Session 中尚不完整（§7.2、§8.2） |
| 协议 | 协议层独立 | `Protocol.swift` / `Protocol.kt` 负责编解码，但分帧/读循环与 socket 混在 `Server.swift` / `Connection.kt` | 编解码函数较纯；V1 严格校验与 AUTH/ERROR 需独立成可测的协议逻辑（不要求现在引入大抽象） |
| 传输 | `Transport` 抽象；协议不依赖传输 | 具体 TCP：Host `Server` 绑定回环，Android `Connection` 直连；`adb reverse` 由 GUI 编排；无 `Transport` 接口 | M0-003 决定 **V1 不引入通用 Transport 抽象**；但协议/Session 设计不得依赖 ADB 特有行为，M6 再正式抽象 |
| 会话 | 显式生命周期与恢复 | `Session` 用变量 + 闭包拼流程，无显式状态机；GUI 以 Host 进程存活表示运行 | V1 必须增加显式会话状态/失败传播（§8.2） |
| 输入 | Android TouchHandler 识别手势 | Android 只发归一化原始触摸；Host `InputInjector` 识别手势并注入 | M0-003 决定**保留 Host 侧手势识别**并更新 SPEC/计划 |
| UI | macOS 菜单栏 + Android 有状态显示 | macOS 独立窗口控制中心；Android 仅全屏显示+光标 | macOS 形态正式保留；Android 增加最小状态显示（§9.1） |

**关键边界规则：**

- `VirtualDisplay` 是唯一直接使用 `CGVirtualDisplay` 私有类的文件，其他模块不得依赖私有 API 细节。
- 编解码不直接依赖 socket；socket/连接逻辑不得进入 `VideoDecoder`/`Encoder`。
- GUI 是唯一调用 `adb` 的组件；Host 与 Android 客户端不调用 `adb`，不假设 USB 序列号或 `adb reverse` 存在（便于 M6 复用业务逻辑）。
- 协议格式以 `docs/PROTOCOL.md` 为唯一详细真源；产品/技术需求以 `SPEC.md` 为真源。

---

## 6. 安全架构【现状 + V1 目标】

### 6.1 当前信任边界【现状】

- Host 仅绑定 `127.0.0.1`，避免局域网直接访问（保留）。
- GUI 启动前检查 `adb devices` 中存在 `device`（已授权）状态的设备，并安装/启动自身 APK。
- **应用层认证已接入（M5-007B/C/D 源码）**：Host `Server.swift` + `AuthGate.swift` 在 `accept` 后强制先完成 `AUTH`，未认证连接不能发送 `HELLO`/`TOUCH`/`RESIZE` 触发虚拟屏创建、采集编码或输入注入；`adb` 授权只说明设备被允许调试，不等于连接端身份可信。无 Token 的独立 best-effort 调试模式不属于 V1 正式支持路径。M5-007D 真机验收主体已于 2026-12-31 在 OPD2413 通过（残余 GUI 交互项与长稳见 §11）。
- 连接层严格校验：`Server.swift` 已通过 `parseIncoming` 接入 §7 严格校验；Android `Connection.kt` 自审计 E.2（`355a32c`）起全部入站消息（首条与稳态）经 `parseHostMessage` 与 `readFrameStrict` 严格校验，畸形消息终结连接且不重连。`Protocol.swift` / `Protocol.kt` 的双端 AUTH/ERROR 编解码与分帧测试均已通过。

### 6.2 每会话随机 Token + AUTH（【三端源码已实现】；M5-007D 真机验收主体已完成，残余 GUI 交互项与长稳待 M5-010 前确认）

> **Q1 正式决策（M5-007B-02）：** V1 正式产品仅承诺 Host v3 ↔ Android v3，正式取消对旧 Android v1/v2 客户端的 best-effort 兼容承诺，不存在未认证降级通道；不修改 ADR-0001 已 Accepted 的决策正文。三端连接层均已接入 AUTH 与 v3 严格校验（含 Android 全部入站路径，审计 E.2 `355a32c`）；在 M5-010 汇总验收前，不得宣称 V1 平台认证已通过验收。

- 每次 GUI 投屏会话生成新的 32 字节（256 bit）随机 token（CSPRNG）；Token 生命周期状态（`Created / Delivered / Authenticating / Authenticated / Invalidated`）与转换以 `docs/PROTOCOL.md` §5.2、§5.2.1 为准。
- 认证成功前 Host 不得调用任何会产生副作用的 `Session` 逻辑（建屏、采集、编码、输入）；**认证成功后** Token 才被消费（`Authenticated`）并绑定到该 TCP 连接，其他连接不可复用。
- 5 秒认证超时；每个 Token 最多允许 3 次认证尝试，常数时间比较；**认证失败**时 Host 发送 `ERROR(AUTH_FAILED)` 并关闭当前 TCP 连接，但**不立即使 Token 失效**，失败次数由 Host 在内存中跨 TCP 连接累计（重连清零不允许），第 3 次失败立即作废（`Invalidated`），需 GUI 生成新 Token；**认证成功后的**连接断开、Host 停止、GUI 停止或会话结束立即使 Token 失效。畸形 `AUTH` 按协议错误拒绝、不计失败；M5-007A 决策（已落地于 M5-007B/C/D 源码；Q2/Q3 仍待人工决策/真机证据）：认证超时/认证完成前断开均不计入失败次数，但 `failureCount` 单调不重置，且未消费 Token 绝对 TTL 30s；认证失败不得触发旧协议降级或绕过认证。
- 同一个 Token 同一时间只允许一个未完成认证的连接（唯一认证槽）；主连接认证进行中到达的其他连接以 `ERROR(AUTH_IN_PROGRESS)` 拒绝并关闭，**不计入失败次数**，不改变 Token 状态；主连接认证成功后所有后续连接一律以 `ERROR(AUTH_FAILED)` 拒绝（不再 `AUTH_IN_PROGRESS`）；主连接超时或认证完成前断开则释放认证槽、Token 退回 `Delivered`（失败计数不重置），后续连接才允许重新竞争。并发连接不能绕过 3 次失败限制。
- Token 不进入普通日志、错误消息、`ps` 可见的普通命令行参数、不受限制的环境变量或持久化配置；Android 断线或认证失败后立即停止使用旧 Token，进入 `Reconnecting` 等待 GUI 生成并安全下发新 Token，确认取得后才能发起新的 `AUTH` 连接；交付或重连超时进入 `Error` 并显示明确错误。
- USB token 认证只解决 V1 USB 回环控制面授权，不等于 Wi-Fi 安全；Wi-Fi（M6/V1.5）仍需独立的配对、密钥交换、加密与完整性保护。

### 6.3 Token 引导流程（【三端源码已实现】；OPD2413 真机主链路已验证，残余 GUI 交互项待确认）

> 本小节是对“不得未经分析直接把 Token 暴露在普通命令行参数或日志中”的设计回应；具体实现方式可在 M5-007 中按同等或更强安全性调整，但不得降低要求。
>
> **M5-007A 设计冻结（设计已冻结并由 M5-007B/C/D 落地，含最终状态一致性修订；Q2/Q3 仍待决策/实机证据）：** 本小节引导流程已细化为可直接实现的方案，完整状态机、时序与测试矩阵见 [`docs/M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md`](M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md)。要点：GUI→Host 使用继承 stdin 管道（首行 Token，后续 `DELIVERED`/`INVALIDATE` 控制行）；GUI→Android 使用 0600 临时文件 + `adb push` 到应用专属外部目录；Android 读删后写仅含非敏感 `sessionID` 的 ack 文件；GUI 轮询并校验 ack 后删除 ack、向 Host 发 `DELIVERED`；AUTH 超时与认证前断开不计失败次数但计数不重置，新增绝对 TTL 30s 与交付超时 10s；认证槽唯一，主连接认证中由 RejectOnly 返回 `ERROR(AUTH_IN_PROGRESS)`，主连接认证成功后所有后续连接一律 `ERROR(AUTH_FAILED)`，主连接超时/断开后释放槽重新竞争，已消费/失效 Token 由 RejectOnly 返回 `ERROR(AUTH_FAILED)`；GUI 收到单条 `AUTH_IN_PROGRESS` 不作废旧 Token，Android 在同一 Token 累计第 3 次 `AUTH_IN_PROGRESS` 响应时（首次尝试计入、仅 2 次 1s 退避）通过复用 ack 通道的非敏感通知文件向 GUI 发送 `AUTH_RETRY_EXHAUSTED` 内部事件，由 GUI 校验代际与会话有效性后有界重发（§3.5）；`AUTH_OK` 与 `SESSION_ONLINE` 均为 Host stdout 内部状态行而非 TCP 网络消息，GUI 仅在 `SESSION_ONLINE` 后进入 `.running`。

**威胁模型（V1 USB）：**

- 防护：同手机上其他具有网络权限的应用经 `adb reverse` 连接 `127.0.0.1:27183`；同 Mac 上其他普通用户进程连接该回环端口；未认证客户端占用唯一连接名额；畸形/重放消息。
- 不在防护范围（明确记录）：已获得 root/adb shell 权限的攻击者、可读取 GUI/Host 进程内存或用户私有目录的同用户恶意软件、被攻破的操作系统、物理接触设备者。若要覆盖这些场景，需要平台级安全机制，超出 V1 USB token 能力。

**引导流程（GUI 协调）：**

1. **生成**：GUI 在每次“开始投屏”时生成 32 字节随机 token（`SecRandomCopyBytes` 等 CSPRNG），只在内存中保存。
2. **GUI → Host**：Host 由 GUI 作为子进程启动。token 通过**继承管道（如 Host 标准输入首行）或等效的本地受限 IPC** 交给 Host；Host 读入内存后清零缓冲，**不通过**普通命令行参数（`--token` 禁止）或普通环境变量传递，避免出现在 `ps`/日志中。M5-007A 决策：GUI 使用继承 stdin 管道首行（后续 `DELIVERED`/`INVALIDATE` 控制行）；独立运行 `jandmac run` 调试时同样从 stdin 读取 Token，禁止 `--token` 与普通环境变量。
3. **GUI → Android**：GUI 将 token 写入本地 `0600` 临时文件，通过 `adb push` 放入应用专属外部目录（如 `/sdcard/Android/data/dev.jandmac/files/.session-token`），随后删除本地临时文件；Android 启动读取后立即删除远端文件，仅保留在内存中。**不**使用 `am start --es token ...` 等把 token 放进命令行/Intent 文本的方式，不打印 token，不写 logcat。Android 11+ 对应用专属外部目录的访问限制阻止其他普通应用读取；实现任务需在目标设备上验证该目录可被 `adb push` 写入、应用可读取并删除以及备份/卸载清理行为。**`adb push` 成功不等于 Android 已读取并取得 Token**：必须有明确的交付/读取确认机制（M5-007A 决策：Android 读取并删除远端文件后写仅含非敏感 `sessionID` 的 ack 文件，GUI 经 `adb shell cat` 校验匹配后删除 ack 并向 Host stdin 发 `DELIVERED`，交付超时 10s；详见 `docs/M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md` §5）。Android 确认取得后，该 Token 才允许进入 `Delivered` 并可发起认证连接；确认前不得连接，GUI/Host 不得将其视为已交付。
4. **认证与会话上线**：Android 仅使用已确认取得（`Delivered`）且在 Host 已载入的 Token 发起 TCP 连接，连接后首先发送 `AUTH`（`docs/PROTOCOL.md` §5.2）；Host 比较通过后 Token 立即消费（`Authenticated`）并绑定该连接，之后才允许 `HELLO` 及后续流程。**认证成功无网络 ACK**：Host 仅向 stdout 输出 token-free 内部状态行 `AUTH_OK`（GUI 进入 `GuiAuthState.authenticated`，`phase` 仍 `.starting`）；Android 直接发送 `HELLO`，Host 完成 `HELLO` 校验、虚拟显示器 `ensureOnline`/创建与 `startStream()` 后输出 `SESSION_ONLINE`，GUI 仅在收到该行且 `isCurrent(attempt)` 有效时才设置 `phase = .running` 并应用显示器排列（复用现有 `HostProcess.onLine` 与 `AppState.generation`，不引入新 IPC/框架）。认证失败（`ERROR(AUTH_FAILED)` + 关闭当前连接）后 Token 在累计失败未达 3 次前保持有效但 Android 不得继续使用，失败次数由 Host 跨 TCP 连接累计；第 3 次失败 Token 作废。
5. **失效与重连**：认证成功后的连接断开、Host 停止、GUI 停止、会话结束，或 GUI 生成新 Token 时，旧 Token 立即失效（`Invalidated`）。**认证失败关闭当前 TCP 连接与认证成功后的连接断开是两种情况**：前者在累计失败 < 3 次时不使 Token 失效，后者立即使 Token 失效。Android 检测到已建立的连接断开或收到认证失败后，立即停止使用旧 Token（不得用旧 Token 自动重试），进入 `Reconnecting` 等待 GUI 下发新 Token；GUI 检测到会话断开或认证失败后生成新的随机 Token（同时使旧 Token 失效）并按同一安全方式交付，Android 明确确认读取/取得新 Token 后才允许发起新的 TCP 连接，新连接必须重新执行 `AUTH`。Token 交付或重新连接超时后，Android 进入 `Error` 并显示明确错误（M5-007A 决策：交付超时 10s、未消费 Token TTL 30s、Android 等待新 Token 30s 后进入 `Error`，详见 `docs/M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md` §3.4/§4）。现有 1 s 重连间隔、Host 10 s 虚拟屏宽限与 `ensureOnline` 保留：等待新 Token 期间 Android 不得发起 TCP 连接；持有已确认的新 Token 后可按 1 s 节奏重连；宽限期内未完成新 Token 交付与认证则按既有逻辑到期销毁虚拟显示器。该重连补发、交付确认与宽限期的配合需在 M5-007/M5-008 真机验证后确定最终实现，不得复用已消费或已失效的 Token。**适用范围澄清（不修改现有 GUI 设备丢失检测行为）：** 物理 USB 拔插时 GUI `AppState.applyScan` 在 `activeSerial` 从 `adb devices` 消失后 `1.5s×2≈3s` 即 `stop()`、销毁虚拟显示器并结束会话，Host 10s 宽限不会生效；仅反向通道瞬断但设备仍在线（已认证 TCP 断开、GUI 不停止）时才使用 Host 10s 虚拟显示器宽限与 `ensureOnline`。是否让物理 USB 拔插也等待完整 10s 列为 `docs/M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md` §10 Q2 待项目负责人决策，不得擅自改变 M0-003 已确认决策。
6. **ADB push 成功不等于取得**：GUI 必须在收到 Android 明确的读取/取得确认后才把 Token 视为 `Delivered` 并允许连接；若确认超时，Android 保持 `Reconnecting` 或进入 `Error`；M5-007A 决策：本轮 `start()` 不再自动重试交付，旧 Token 作废，由用户重新开始投屏时由 GUI 生成并交付新 Token（详见 `docs/M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md` §4 决策 6）。`AUTH_IN_PROGRESS` 同一 Token 累计第 3 次响应耗尽时（首次尝试计入、仅 2 次 1s 退避，§3.5），Android 产生 `AUTH_RETRY_EXHAUSTED` 内部事件并复用同一 ADB 文件确认通道写仅含 `sessionID` 的通知文件，GUI 校验 `sessionID`/generation 及当前会话与主连接状态后才决定是否有界重发新 Token；每次替换 Token 均 `bumpGeneration()` 并使旧 attempt 异步回调全部失效，有界重发预算按每次 `start()` 最多 1 次计算、不因 generation 更新而重置（详见 `docs/M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md` §3.5、§5.3）；不新增 TCP 消息类型/错误码或 IPC 框架。

**实现要求：** 认证门必须在 `Server`/连接层与 `Session` 之间，未认证连接不得触发 `Session.hello`/`resize`/`InputInjector` 等；`AUTH` 失败只返回最小错误（不回显 Token）并关闭当前 TCP，失败计数与并发拒绝遵循 `docs/PROTOCOL.md` §5.2；日志与 `ERROR` 文本不得包含 token；交付/读取确认机制不得把 Token 暴露在普通日志、普通命令行参数或不受限制的环境变量中。

---

## 7. 编解码与能力协商架构【现状 + V1 目标】

### 7.1 当前流程【现状】

```text
Android hardwareCodecs():
  筛选硬件解码 codec；video/avc → codecMask bit0；video/hevc → bit1
  （不包含 profile/level、最大分辨率/帧率、低延迟能力）

HELLO: version=3, width, height, dpi, maxFps, codecMask, capabilities

Host hello():
  version ∈ {1,2,3}
  codec = (codecMask 有 HEVC && config.codec != h264) ? HEVC : H264
  fps   = max(1, min(config.fps, HELLO.maxFps > 0 ? maxFps : 60))
  流尺寸 = 手机 HELLO 像素尺寸（偶数对齐；镜像模式按主屏宽高比推导流高）
  码率  = config.bitrateMbps > 0 ? 手动 : clamp(0.18*w*h*fps, 12, 80) Mbps

Host startStream():
  Encoder(codec, width, height, fps, bitrate)  // 硬件 + 低延迟优先
  Capturer 启动；首关键帧/参数集变化时发 CONFIG；后续 FRAME

Android VideoDecoder:
  MIME + csd 配置硬件解码器，优先 FEATURE_LowLatency；
  configure 失败仅回退一次非低延迟标准模式；
  两者均失败静默返回；onError 用同一配置重建并请求关键帧
```

### 7.2 V1 目标（【V1 目标】）

- 保留 **HEVC 优先、H.264 兜底**、硬件编码/解码与现有 A 类优化（自动码率、2 s GOP、`FrameGate`、Android vsync 最新帧渲染、低延迟优先）。
- **Host 编码器回退**：HEVC 创建失败 → 尝试 H.264；HEVC 运行中失败 → 有界重建一次（优先尝试 H.264）；仍失败 → 发送 `ERROR(ENCODER_*)` + `BYE`，通知 GUI 显示错误，停止重试。
- **Android 解码失败反馈**：`MediaCodec.configure()`（低延迟与标准模式均失败）→ `ERROR(DECODER_CONFIGURE_FAILED)`；运行错误本地重建一次仍失败 → `ERROR(DECODER_RUNTIME_FAILED)`。Host 收到反馈：当前为 HEVC 且客户端支持 H.264 时切 H.264 重建流并重发 `CONFIG`；否则发送错误并终止。禁止静默黑屏与无限重建循环。
- **目标分辨率与基础编码能力校验**：在开始流前对目标尺寸/基本编码能力做必要校验（至少能识别明显不支持的目标尺寸/编码器不可用）；失败时明确反馈而非挂起。完整 profile/level 能力库、动态码率/帧率自适应与 `QUALITY` 消息延后到 V1.5/M6。
- **协议演进空间**：V1 的 `ERROR` 与 `HELLO` 能力位为后续扩展保留；`STYLUS`、`QUALITY` 不在 V1 实现。

---

## 8. 会话状态、异常恢复与错误传播【现状 + V1 目标】

### 8.1 当前实现与风险【现状】

| 场景 | 当前行为 | 风险 |
|---|---|---|
| ScreenCaptureKit `didStopWithError` | `Capturer.swift` 只 `Log.error` | Session 不知情，可能保持“投屏中”但黑屏/冻结 |
| `CGVirtualDisplay` 终止 | `terminationHandler` 只 `Log.info`；`displayID` 保持旧值 | 继续向失效显示器采集；仅下次重连 `ensureOnline` 才可能重建 |
| VideoToolbox 创建失败 | `Session.startStream()` → `fatal()` → 发 `BYE`/断开 | 触发 Android 重连循环；无 H.264 回退 |
| VideoToolbox 运行失败 | `Encoder.onFailure` → `Session` 仅 `requestKeyframe()` | 持续失败时无退避/无错误提示 |
| 采集启动失败 | `Session.startStream()` 直接 `dropClient` | 会话失败但 GUI 状态只以进程存活为准 |
| MediaCodec configure 失败 | 静默返回 nil | 手机黑屏；Host 不知情 |
| MediaCodec 运行错误 | 同一配置重建 + 请求关键帧 | 可能无限重建/请求关键帧 |
| USB / socket 断开 | Host 3 s 读超时 → 停流，保留虚拟屏 10 s；Android 1 s 重连；重连 `ensureOnline` 后重建流 | 基本方向合理，保留；缺连接代际标识，存在旧断开回调影响新连接的竞态风险 |
| 控制写队列 | 无界串行队列；断线清理 `writeQueue.sync` 等待 | 慢客户端下内存增长/清理延迟 |
| Host 崩溃 | GUI `HostProcess` 报告退出码 → `AppState.failed` 并清理手机 Activity/reverse | 基本清理已有；独立 CLI 运行无兜底 |
| macOS 睡眠/唤醒 | 无 `NSWorkspace` 监听或唤醒后校验 | 未验证；按 M4-005 先实测再定恢复策略 |
| Android Surface 丢失/后台 | `surfaceDestroyed` 仅解绑 Surface，连接不断；无 `onPause/onStop` 处理 | 后台仍收流/解码队列可能积压；无可见状态 |

### 8.2 V1 目标约束（【V1 目标】）

**统一原则：故障必须被检测 → 停止旧流 → 清理资源 → 通知 GUI/Android；不允许 GUI 显示投屏正常而实际黑屏。**

1. **失败传播到 Session**：`Capturer` 的 `didStopWithError`、`VirtualDisplay` 的 `terminationHandler`、`Encoder` 创建/运行失败必须成为 Session 队列上的事件，进入显式状态迁移。
2. **显式会话状态**：至少区分 空闲 / 启动中 / 已连接待认证 / 已认证（`AUTHENTICATED`，仅认证成功）/ 建屏中 / 投流中（`SESSION_ONLINE`，`HELLO` 成功且流启动成功）/ 重连宽限 / 失败清理；状态变化反映到 GUI（不能只看 Host 进程是否存活），且 GUI `.running` 仅在 `SESSION_ONLINE` 后设置。
3. **有界重试**：可恢复的瞬时故障（采集流、虚拟屏、编码器、解码器）允许**有界重建一次**；仍失败则停止重试、通过 `ERROR`/`BYE` 通知对端、GUI 显示明确错误。连续失败不得无限循环。
4. **编解码回退**：按 §7.2；HEVC→H.264 回退最多一次；解码 configure/运行失败必须经 `ERROR` 反馈。
5. **连接代际**：连接/流回调带递增代际 ID；旧连接的断开/事件不得停掉新连接或误销毁新显示器。
6. **控制队列有界**：`CURSOR` 只保留最新（合并）、`PONG` 可合并或丢弃旧值、控制队列设容量上限与优先级（`ERROR`/`BYE`/`CONFIG` 优先）；阻塞写不得无限拖住断线清理（写超时或独立关闭路径）。
7. **Android 生命周期与状态 UI**：Surface 丢失/退后台时暂停或断开并进入明确状态，恢复时重新 configure + 请求关键帧；显示 `Waiting / Connecting / Connected / Reconnecting / Error` 最小状态。
8. **保留现有重连机制**：USB 断线 10 s 虚拟屏宽限、Android 1 s 重试、`ensureOnline` 保留，除非真机测试发现实际问题；接入 AUTH 后按 §6.3 处理 token 重发。
9. **睡眠唤醒**：先按 M4-005 真实测试；根据测试结果决定是否需要自动恢复或至少明确错误提示，不在 V1 前预设计复杂恢复。

---

## 9. 产品形态与平台矩阵（M0-003 决策）

### 9.1 产品形态

- **macOS：** 保留独立 SwiftUI 窗口控制中心（设备管理、排列画布、扩展/镜像、权限助手、日志、启动/停止/清理、画质设置）。不再要求纯菜单栏应用；菜单栏快捷入口可作为未来增强。
- **Android：** 保留全屏视频 + 独立光标覆盖层；V1 增加最小连接状态显示（`Waiting / Connecting / Connected / Reconnecting / Error`），不遮挡正常显示；不要求复杂设置界面或完整诊断中心。
- **输入：** 保留 Android 发送归一化原始 `TOUCH`（action/pointerId/pointerCount/x/y，无 timestamp/display dimensions）和 Host 侧 `InputInjector` 手势识别。

### 9.2 V1 正式验收/支持基线

| 平台 | V1 正式基线 | 暂不正式承诺 |
|---|---|---|
| macOS | **macOS 26.x，Apple Silicon**（已验证环境：macOS 26.7.3 / Apple M1 Pro） | macOS 14/15、Intel Mac（可在其他环境尝试，但未完成测试前不承诺正式兼容） |
| Android | **Android 16，OnePlus Pad 2 Pro（OPD2413）**（当前检测记录：2400×3392 @ 420 dpi，API 36） | Android 12–15、未经验证的其他 Android 设备 |

- 源码/构建的部署目标（macOS 14、`minSdk 31`）不自动等于正式支持承诺；V1 不要求 universal binary。
- 正式支持矩阵的扩大必须基于对应平台/设备的实测记录并更新 `SPEC.md`。

---

## 10. 延迟/复用边界：V1 与未来版本

| 能力 | 版本 | 架构边界 |
|---|---|---|
| USB 认证、严格协议校验、错误反馈、会话恢复、编解码回退、Android 最小状态 UI | **V1** | M5-007 / M5-008 / M5-009（见 `DEVELOPMENT_PLAN.md`） |
| Wi-Fi 发现、显式配对、认证、加密、连接管理、自适应质量（M6） | V1.5 | 复用现有视频编码/解码/输入/协议业务逻辑；新增连接与安全层；**V1 不实现 Wi-Fi、不引入 UDP、不新增通用 Transport 抽象** |
| `STYLUS`、键盘、剪贴板、多设备/多显示器 | V2/V3（M7） | 不在 V1 范围；`STYLUS` 协议类型未在 V1 分配 |

**Wi-Fi 复用设计要求（但不提前实现）：** GUI/Host 的 ADB 编排、协议层、采集/编码/解码/输入需保持清晰边界，使 M6 能在不重写视频与输入业务逻辑的前提下新增网络发现与安全传输层；当前不为了未来抽象而抽象。

---

## 11. 已知差距与后续任务映射

- 历史差距清单见 [`docs/M0-003-TECHNICAL-REVIEW.md`](M0-003-TECHNICAL-REVIEW.md) §3–§4 与 [`docs/IMPLEMENTATION_GAP_REPORT.md`](IMPLEMENTATION_GAP_REPORT.md)（均为带日期快照）；当前源码级问题清单见 [`architecture/CURSOR_INPUT_FPS_AUDIT.md`](architecture/CURSOR_INPUT_FPS_AUDIT.md)（P0-1/P1-1、E.1、E.2 已修复，P3-1 已由文档基线同步解决；剩余 P2-2/P2-4/P2-5 为需要协议/行为决策的扩展项）。
- 计划任务与状态（详见 `DEVELOPMENT_PLAN.md`）：
  - **M5-007A/B/C**：DONE（设计冻结、协议与 AUTH 核心、GUI Token 安全交付与三端编排，源码与自动化测试完成）。
  - **M5-007D**：源码 DONE；OPD2413 真机验收主体完成（2026-12-31，首轮 4 项缺陷 `f5a934d` 修复并复验：T-18 SIGPIPE、O3/O4/O8 顺序状态机；空闲 GUI 轮询误杀 adb server 问题 `420fccd` 修复）；残余 T-12/T-23/T-24 GUI 交互侧（仅 GUI 单测）与 10 分钟长稳待 M5-010 前确认。
  - **审计 E.2**：DONE（`355a32c`）：P1-5/P3-2 光标 `forceSend()` 与 PopupWindow `dismiss()`、P2-1 虚拟屏刷新率跟随协商 fps（60/90/120 Hz 实测；自动码率未提高）、P2-6 Android 全量入站严格解析、P3-3 坐标归一化统一、P2-3 触控 MOVE 合并与尾随补发；Host 106/106、GUI 138/138、Android 104/104 并通过 OPD2413 探针。观察项（待后续评估）：Android `HELLO.maxFps` 取瞬时 `display.refreshRate` 导致 GUI 90/120 常协商为 60；既有 1.5 s 布局变化静音窗口可能吞掉会话首个手势。
  - **M5-008**：会话状态机与异常恢复（SCK/虚拟屏/编码器失败传播、代际标识、有界重试、控制队列有界、Android 生命周期与状态 UI、睡眠唤醒实测）。
  - **M5-009**：编解码回退与能力校验（HEVC→H.264 创建/运行时回退、解码失败反馈、目标尺寸/基础能力校验）。
  - **M5-010**：V1 平台基线验收与文档收尾（macOS 26.x Apple Silicon + Android 16 OPD2413 全链路/稳定性/1-4-8 小时记录，含全画幅运动 60/90/120 FPS 与码率决策）。
- **建议顺序：** 审计 E.2 观察项与 P2-2/P2-4/P2-5 扩展评估（需单独决策）→ M5-008 → M5-009 → M5-010（均需单独确认后执行；不自动开始）；M5-007D 残余 GUI 交互确认（可选）可与上述并行。历史依赖关系见 `docs/M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md` §12。
