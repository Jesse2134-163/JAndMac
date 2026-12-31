# JAndMac 构建与验证说明

## 1. 目录与产物

| 路径 | 说明 |
| --- | --- |
| `host-mac/` | Mac Host，SwiftPM 可执行文件 `jandmac`，Bundle `JAndMacHost.app`，ID `dev.jandmac.host` |
| `client-android/` | Android 客户端，`dev.jandmac`，Activity `dev.jandmac/.MainActivity` |
| `gui-mac/` | SwiftUI 控制中心，Bundle `JAndMac.app`，ID `dev.jandmac.gui` |
| `assets/AppIcon.icns` | 应用图标（由人工维护的母版 `assets/icon.png` 派生） |
| `scripts/` | 环境、检查、构建、启动、停止脚本 |

最终产物：

- `gui-mac/build/JAndMac.app`（内含 `Contents/Resources/host/JAndMacHost.app`、`JAndMac.apk`、`adb/adb`）
- `host-mac/build/JAndMacHost.app`
- `client-android/app/build/outputs/apk/release/app-release.apk`
- `build/JAndMac.apk`（APK 的副本）

## 2. 本机环境准备（已完成，供重装参考）

```bash
mkdir -p ~/Library/Android/jdk ~/Library/Android/sdk/cmdline-tools
# Temurin 17 (aarch64) 解压到 ~/Library/Android/jdk/jdk-17.0.21.1+2
export JAVA_HOME="$HOME/Library/Android/jdk/jdk-17.0.21.1+2/Contents/Home"
export ANDROID_HOME="$HOME/Library/Android/sdk"

# cmdline-tools 解压后放到 cmdline-tools/latest，再安装 SDK 组件
sdkmanager --sdk_root="$ANDROID_HOME" --licenses
sdkmanager --sdk_root="$ANDROID_HOME" "platform-tools" "platforms;android-35" "build-tools;35.0.0"
```

`scripts/env.sh` 会自动按以下顺序探测 JDK：已有 `JAVA_HOME`、`~/Library/Android/jdk/jdk-*/Contents/Home`、Android Studio 自带 JBR、`/usr/libexec/java_home`。

## 3. 构建流程

### 一键构建

```bash
cd JAndMac
./scripts/build-all.sh
```

脚本使用 `set -euo pipefail`，任一必需步骤失败立即退出。

### 分步构建

```bash
source scripts/env.sh

# 1) 本地签名证书（只需一次）
./scripts/make-signing-cert.sh
security find-identity -p codesigning | grep 'JAndMac Local'

# 2) Host
make -C host-mac

# 3) Android APK
cd client-android
./gradlew --no-daemon :app:assembleRelease
cd ..

# 4) 打包 GUI（会自动拷贝 Host、APK、adb 并签名）
make -C gui-mac
```

### 协议单元测试与三端 AUTH 自动化测试（Git `f77cced`）

```bash
# Swift XCTest（协议层 + AuthGate 单元/回环集成 + 真实子进程 Token 重发测试，无需真实显示器）
swift test --package-path host-mac --disable-sandbox

# GUI XCTest（GuiAuthSession 状态机/状态行解析 + HostProcess 管道 + 真实 Host 集成测试）
swift test --package-path gui-mac --disable-sandbox

# Android JUnit4 本地 JVM 测试（SessionTokenFile / AndroidAuthState / ConnectionAuth 等）
cd client-android && source ../scripts/env.sh && ./gradlew --no-daemon :app:testDebugUnitTest
```

> 本机 SwiftPM manifest 编译需要 `--disable-sandbox`（`sandbox_apply: Operation not permitted`）。JUnit4 仅作为 `testImplementation` 依赖，不进入 APK runtime classpath。
> 2026-12-31 实测基线（`355a32c`）：Host 106/106、GUI 138/138、Android 104/104，合计 348 用例全通过。

### Host 构建细节

- `host-mac/Makefile` 先 `swift build -c release`，再把 `.build/release/jandmac` 放入 `JAndMacHost.app/Contents/MacOS/`。
- 签名身份优先级：环境变量 `SIGN_ID` → `JAndMac Local` → 任意 `Apple Development` → ad-hoc。
- Host Info.plist 中 `CFBundleIdentifier=dev.jandmac.host`；绑定到 TCC 的是这个嵌套应用，而**不是**外层的 `JAndMac.app`。因此 GUI 通过运行嵌套的 `jandmac doctor` 读取权限状态，通过 `jandmac request-permissions` 触发权限提示。

### Android 构建细节

- `client-android/local.keystore` 由 `build-all.sh` 首次运行时生成：`alias=jandmac`、`storePassword=jandmac`、`keyPassword=jandmac`、`CN=JAndMac Local`。这是本地调试密钥，不要用于发布。
- `app/build.gradle.kts` 的 `namespace/applicationId=dev.jandmac`，`minSdk=31`（Android 12），`targetSdk=35`。
- Release 构建关闭混淆便于排查；APK 约 2 MB。
- 若 Gradle 首次下载较慢，脚本使用 `--no-daemon` 一次构建约 1–3 分钟。

### GUI 打包细节

`gui-mac/Makefile` 将以下文件放入 `JAndMac.app`：

```
Contents/
├── Info.plist
├── MacOS/JAndMacGUI
├── _CodeSignature/CodeResources
└── Resources/
    ├── AppIcon.icns
    ├── JAndMac.apk
    ├── adb/adb
    └── host/JAndMacHost.app/...
```

打包后执行 `codesign --force --sign ... JAndMac.app`。`JAndMac Local` 是自签名证书（`security find-identity -v` 不会列为受信任身份，但 `codesign` 可用），无需公证。

### 更换图标（可选）

图标母版是 `assets/icon.png`（1024×1024 或更大的正方形 PNG，人工维护）。更新母版后重新派生各尺寸：

```bash
cd assets
rm -rf AppIcon.iconset && mkdir -p AppIcon.iconset
# 生成 16/32/128/256/512 的 1x/2x PNG（sips -z 高 宽 icon.png --out ...）后：
iconutil -c icns AppIcon.iconset -o AppIcon.icns
# Android 启动图标：mipmap-mdpi 48 / hdpi 72 / xhdpi 96 / xxhdpi 144 / xxxhdpi 192
make -C host-mac && make -C gui-mac && ./scripts/build-all.sh
```

## 4. 运行时资源定位

`JAndMac.app` 内运行时直接读取 `Contents/Resources/{host,adb,JAndMac.apk}`。

用 `swift run` 或直接运行 `.build/release/JAndMacGUI` 时按开发布局查找：

- Host：`host-mac/build/JAndMacHost.app/Contents/MacOS/jandmac`
- APK：`client-android/app/build/outputs/apk/release/app-release.apk`
- adb：`JANDMAC_ADB` → `$ANDROID_HOME/platform-tools/adb` → `~/Library/Android/sdk/platform-tools/adb` → `/opt/homebrew/bin/adb` → `/usr/local/bin/adb` → `PATH`

可用 `JANDMAC_ROOT=/path/to/JAndMac` 明确指定仓库根目录。左侧栏的底部状态会显示“内置组件已就绪”或“开发模式资源已就绪”；缺失时顶部会显示具体缺少的组件。

## 5. 协议与投屏链路

> 权威线协议规范为 [`docs/PROTOCOL.md`](PROTOCOL.md)，协议测试向量为 [`docs/PROTOCOL-TEST-VECTORS.md`](PROTOCOL-TEST-VECTORS.md)，架构说明为 [`docs/ARCHITECTURE.md`](ARCHITECTURE.md)。本节为构建/排错用的摘要；若与 PROTOCOL.md 冲突，以 PROTOCOL.md 为准。

### 5.1 协议 v3（V1 线协议基线）

帧格式：`[u8 type][u32 length 大端][payload]`（5 字节消息头），最大消息 16 MiB。该 5 字节头是 V1 正式线协议；早期 SPEC 提议的 18 字节头（Magic/Version/Flags/Sequence）**不采用**，V1 不提供逐帧 sequence/codec 字段。

- `HELLO 0x01`（手机 → Mac）：`u16 version, u16 width, u16 height, u16 dpi, u8 maxFps, u8 codecMask, u8 capabilities`（v3 精确 11 字节）。
  - `capabilities bit0`：手机支持独立光标覆盖层。
  - **Q1 正式决策（M5-007B-02）：** V1 正式产品仅承诺 Host v3 ↔ Android v3，**正式取消对旧 Android v1/v2 客户端的 best-effort 兼容承诺**，不存在未认证降级通道；纯协议层对 `version != 3` 返回 `UNSUPPORTED_VERSION`。不修改 ADR-0001 已 Accepted 的决策正文，不宣称未经测试的兼容性。
  - **不承诺 Android v3 兼容历史旧 Host**。Android v3 必须根据实际协商结果或明确布局标识解析 `CONFIG`；V1 仅支持 V3（Android `HELLO.version = 3`，Host 仅 V3），自审计 E.2（`355a32c`）起 Android 全部入站消息（首条与稳态）统一经严格 `parseHostMessage` + `readFrameStrict`，`CONFIG` 按 V3 布局与 Annex B 参数集校验，畸形消息终结连接且不重连。
- `CONFIG 0x81`（Mac → 手机）：v3 为 `u8 codec, u16 width, u16 height, u8 fps, u16 displayWpt, u16 displayHpt, parameterSets...`（v1/v2 历史布局仅供对照，**V1 正式产品仅使用 v3**）。
  - `displayWpt/displayHpt` 是虚拟显示器的点尺寸（`CGDisplayBounds`），手机据此把光标按与桌面相同的比例渲染（1:1 视频时箭头 = 28×40 pt × 屏幕像素密度）。
- `FRAME 0x82`（Mac → 手机）：`u8 keyframe, u64 ptsMicros, annexB access unit bytes...`。最小模型；codec 由当前生效的 `CONFIG` 决定，无通用 ACK；但 Android 解码器 `configure()` 失败必须通过 `ERROR` 反馈 Host（M5-009 待实施）。
- `CURSOR 0x87`（Mac → 手机，V1 正式基线 `HELLO.version=3` 且客户端 `capabilities bit0` 开启）：`u8 visible, u8 shape, u16 x, u16 y`。坐标按虚拟显示器边界归一化为 `0..65535`；`shape=0` 深色箭头（浅色内容用），`shape=1` 浅色箭头（深色内容用）。
- **M5-007B/C/D 三端源码已实现（OPD2413 真机验收主体已于 2026-12-31 通过）**：
  - `AUTH 0x06`（手机 → Mac）：每会话随机 32 字节 Token 认证；认证成功前禁止创建/修改虚拟显示器、启动采集/编码或接受输入；5 s 超时；每个 Token 最多 3 次认证尝试，认证失败只关闭当前 TCP 连接、Token 不立即失效，失败次数跨 TCP 连接累计，第 3 次失败立即作废并需 GUI 生成新 Token；认证成功后 Token 立即消费并绑定连接，此后断开/停止/会话结束才立即失效；并发认证以 `AUTH_IN_PROGRESS` 拒绝且不计失败次数；Android 断线或认证失败后等待 GUI 下发并确认取得新 Token 再重连；Token 不写入日志/普通命令行参数/不受限制的环境变量。安全下发与确认流程见 `docs/ARCHITECTURE.md` §6.3、生命周期见 `docs/PROTOCOL.md` §5.2。`adb push` 成功不等于 Android 已取得 Token，需明确的读取/取得确认。
  - `ERROR`（手机 → Mac `0x07` / Mac → 手机 `0x83`）：最小错误反馈，错误码见 `docs/PROTOCOL.md` §5.11；认证/协议/采集/显示器错误路径已实现，解码 configure/运行失败与编码运行时回退反馈待 M5-009，禁止静默黑屏。
  - 严格校验：长度、类型、字段范围、尾随字节、消息顺序/状态矩阵（`docs/PROTOCOL.md` §7）。双端协议层、Host `Server.swift` 连接层与 Android 全部入站路径（首条与稳态）已完成严格校验并通过自动化测试（审计 E.2，`355a32c`）；畸形消息终结连接且不重连。
- `STYLUS` 延后 V2/M7；`QUALITY` 延后 V1.5/M6，V1 不分配其类型值。

### 5.2 光标为什么不拖影

旧链路中光标是屏幕捕获的一部分，经过编码、网络、解码、显示队列；光标快速移动时，旧帧中的光标位置依次出现，形成拖影。

新链路（v3 基线，或 `HELLO.version >= 2` + 手机能力位）：

1. Host 捕获时 `showsCursor=false`，视频里没有鼠标指针。
2. `CursorTracker` 在独立 `jandmac.cursor` 队列上用 8 ms 定时器轮询 `CGEvent(source: nil)?.location`，按虚拟屏 bounds 归一化（四舍五入 `normalizedU16`）；仅在坐标或可见性变化时通过控制通道发送 `CURSOR`；手机发出 `KEYFRAME_REQUEST`（如后台回前台 Surface 重建）时调用 `forceSend()` 清去重并重发当前状态（含静止指针）。
3. 手机 `Connection` 读线程解析 `CURSOR` 后只写一个 `AtomicReference<CursorState>`；UI 线程在下一次 vsync 用最新状态把 `CursorView` 放进一个独立的小子窗口（`PopupWindow`，无触摸、无焦点、允许出屏）并移动到指针位置；光标不可见或 Surface 销毁时 `PopupWindow.dismiss()`，再次可见时重新 `showAtLocation`。
   - 为什么不直接放在 Activity 窗口里：全屏 `SurfaceView` 会在窗口的透明区域上打孔，而透明区域只在 layout 时重算；叠加 View 始终位于孔内，SurfaceFlinger 会把整个窗口层当作全透明层丢弃，箭头画了也不会被合成（真机 dumpsys 证实 HWC 输出层中没有窗口层）。子窗口拥有独立图层，不受 punch-hole 影响。
4. 光标路径完全绕开捕获、编码器、视频 socket 队列、解码器与 SurfaceFlinger；视频帧仍可能在网络/解码中延迟，但光标永远是最新的。
5. `CursorView` 不接收触摸；坐标映射使用实际视频 letterbox 矩形，因此旋转、裁切、宽高比变化时光标仍然对齐。

**位图与样式（v3）**：安卓端不再自绘箭头，`CursorView` 渲染从系统 `NSCursor.arrow` 位图提取的 PNG（`drawable-nodpi/cursor_arrow_dark.png` 系统原版；`cursor_arrow_light.png` 为 premultiplied 反相 `p' = a - p`，用于深色背景），自带 macOS 的白色描边与柔和阴影；hotspot (5,5) pt 以 `5/28`、`5/40` 比例 inset，任何缩放下尖端都对准指针位置。深浅自适应：Host `Capturer.luminance(nx:ny:)` 从 NV12 Y 平面读指针右下方补丁的平均亮度（video-range 16…235），`CursorTracker` 每 8 次轮询（约 16 Hz）采样一次，带滞回切换——亮度 <0.42 切浅色箭头（shape 1），>0.58 切回深色箭头（shape 0）。尺寸：CONFIG v3 下发虚拟屏 pt 尺寸，手机按 `videoWidth / displayWidthPt` 缩放视图，1:1 全屏时箭头与 Mac 逐像素同大；未知 pt 时回退固定 14×21 dp。

未声明能力位的 v3 客户端：Host 使用 `showsCursor=true`，不发送 `CURSOR`。V1 正式基线为 v3，不承诺兼容旧 v1/v2 客户端，也不承诺 Android v3 兼容旧 Host。

### 5.3 视频 latest-frame-wins

Host 端 `Session.startStream()` 为每个流创建：

- `FrameGate`：同一时刻只允许一帧走完“捕获 → 编码 → socket 写入完成”。busy 期间新捕获帧只替换 `pending`（旧 pending 被丢弃并计入 `coalesced`）；当前帧写入完成后调 `release()` 再调度最新 pending。
- 编码器 `onOutput` 不再直接无限入队，而是通过 `server.sendFrame(frame, keyframe:, completion:)` 把“写完成”回传；socket 写失败或 Annex-B 提取失败时会请求关键帧并释放 gate。
- 编码失败 `onFailure` 同样请求关键帧并释放 gate，不会让 gate 永久卡住。
- `Server` 使用串行 `writeQueue`，控制消息（CONFIG / CURSOR / PONG / BYE）插在视频帧之间优先写出，避免被大帧无限阻塞。
- 每 5 秒 Host 日志输出 `pipeline: captured x/s, encoded y/s, coalesced z/s`，可据此观察丢帧是否符合预期。

### 5.4 手机端渲染与解码

- `VideoDecoder` 在独立 `HandlerThread` 上创建 codec 与 `Choreographer`；输出 buffer 只保留最新的一个，旧的通过 `releaseOutputBuffer(index, false)` 直接丢弃；在下一个 vsync 才调用 `releaseOutputBuffer(index, true)` 上屏。
- 解码器优先选择硬件且声明 `FEATURE_LowLatency` 的 codec；配置失败时回退到 `KEY_LOW_LATENCY=0` 重试。
- 输入队列阈值降低为 3（首帧前 30），避免启动慢时误丢关键帧；一旦队列溢出，丢弃直到下一个关键帧并立即请求关键帧。
- 移除了 `preferredDisplayModeId=fastestMode()` 粗暴强制最高刷新率；改为按 `CONFIG.fps` 调用 `Surface.setFrameRate(fps, FRAME_RATE_COMPATIBILITY_FIXED_SOURCE)`，不支持时静默忽略。
- `FRAME` 直接传入 `payload + 9` 的偏移，不再复制整个访问单元数组。
- 解码器的创建/停止/释放与回调都在同一个 `decoder` HandlerThread 上串行执行；`submit`、`configure`、`reset` 只更新受锁保护的状态，不会阻塞 socket 读线程等待 codec 回调。
- 断线时立即隐藏光标并重置解码器；收到新 CONFIG 时保留最新光标状态（Host 每次新流启动都会先推一条 `CURSOR`，光标不会等到鼠标再次移动才出现）。

### 5.5 编码默认值

- `--fps` 默认 60（1–120）。
- `--bitrate 0` 为自动：`0.18 × width × height × fps` bps，clamp 到 12–80 Mbps；`--bitrate N` 手动指定 Mbps（0–200）。
- 默认 `--hidpi`、`--scale 2.0`。
- 关键帧间隔 2 秒（`MaxKeyFrameInterval = fps * 2`，`MaxKeyFrameIntervalDuration = 2.0`），码率控制允许 2× 峰值。
- 自动编码优先 HEVC（手机不支持时回退 H.264）。V1 目标还要求 HEVC 创建/运行时失败时尝试 H.264，失败则明确报错；当前基线尚未实现运行时回退（计划 M5-009）。

## 6. GUI 结构与行为

- `AppState`（主线程发布状态，后台串行队列处理阻塞任务）：阶段状态机 `idle → starting(步骤文案) → running → stopping → idle / failed`；阶段有递增 generation，取消启动/停止时后台任务在下一个检查点自行清理退出。
- 设备检测：每 1.5 秒 `adb devices`（子进程带 `ADB_MDNS=0`，超时重试一次；同类错误日志每 60 秒最多一条）。后台轮询**绝不**执行 `adb kill-server`：adb server 承载所有 reverse/forward 隧道，轮询杀 server 会切断外部会话（曾复现空闲 GUI 在 USB 视频负载下误断外部会话）。只有用户点击“重新检查”的显式刷新（且处于可启动阶段）在扫描失败后才允许重启，且必须经 `DeviceManager.serverUse` 确认安全：本机 27183 无 Host LISTEN（用 `lsof` 查询，避免探测连接干扰活动会话）、`adb forward --list` 为空、已知序列号的 `adb reverse --list` 为空（无缓存序列号时尝试不带 `-s` 的 `reverse --list`）；检测到活动会话/隧道或无法确认（命令超时/失败）一律跳过并在日志中说明。设备扫描在独立串行 `scanQueue` 上执行，8 秒级 adb 超时不会阻塞停止/清理与显示器刷新。恢复后记录一条“设备检测已恢复”。检测超时在日志中为橙色 warning，红色 error 只用于真正的失败。新序列号查询一次 `getprop` / `wm size` / `wm density` 并缓存。运行中设备连续两次从列表消失会触发停止并清理。
- 建屏等待与手机耐心：手机端在收到 CONFIG 前读超时放宽到 30 s（收到 CONFIG 后收紧回 3 s）——Mac 注册虚拟屏最坏要 10-20 s，期间 socket 上无任何数据，旧的 3 s 读超时会在 Mac 就绪前掐断连接，导致“重连→重试”循环永不收敛（实测出现过 `virtual display did not reach the requested mode within 10 s` 反复失败）。等待超时日志会附带 CoreGraphics 当前的活动显示器清单，用于区分“挂起未注册”与“注册但模式不符”。
- 启动顺序：Host 自检与权限检查 → 启动 `jandmac run` → `adb install -r` → `adb reverse tcp:27183 tcp:27183` → `am start -S -W -n dev.jandmac/.MainActivity --ei port 27183` → `running`。
- 停止：`am force-stop dev.jandmac` → `adb reverse --remove tcp:27183` → 向 Host 发 SIGINT（等 4 秒，再 SIGTERM/SIGKILL）→ Host 收到信号后移除虚拟显示器并退出。
- 退出应用：`AppDelegate.applicationShouldTerminate` 同步调用 `cleanupForTermination()`，清理手机端、反向端口与 Host 进程；`scripts/stop.sh` 作为异常情况兜底。
- 显示器检测：`DisplayArranger.snapshot()` 用 `CGDisplayVendorNumber == 0x4A44`、`CGDisplayModelNumber == 1`、`CGDisplaySerialNumber == 1` 识别虚拟屏；`CGDisplayIsInMirrorSet` / `CGDisplayMirrorsDisplay` 判断镜像态。
- 应用布局：`CGBeginDisplayConfiguration` →（扩展）必要时 `CGConfigureDisplayMirrorOfDisplay(..., 0)` 取消镜像 + `CGConfigureDisplayOrigin`；或（镜像）`CGConfigureDisplayMirrorOfDisplay(..., CGMainDisplayID())` → `CGCompleteDisplayConfiguration(..., .forSession)`。坐标基准是主屏左上角 + 保存的相对 `(dx, dy)` 点坐标。GUI 启动 Host 时按当前模式传 `--mirror`。
- 镜像流宽高比跟随主屏：扩展模式的流尺寸 = 手机像素尺寸；镜像模式下内容是主屏，宽高比与手机面板几乎必然不同（如 1800×1169 pt vs 3392×2400 px），ScreenCaptureKit 在比例不一致时会裁剪/加边，而 CURSOR 覆盖层按显示器边界归一化——指针位置随之漂移（实测“镜像模式光标高度有偏差”）。因此镜像模式按主屏宽高比推导流高（保持手机宽），手机端对余量自行 letterbox，光标覆盖层保持精确；CONFIG 里的 display pt 也固定取主屏边界，不受 GUI 应用镜像的时序影响。
- 排列几何（`DisplayArranger.constrainAndSnap`）：
  - 手机矩形与主屏矩形（相对坐标 `(0,0,w,h)`）有正面积重叠时，选出到左右上下四个相邻位置中最近的一个。
  - 12pt 内吸附相邻边；并排时吸附垂直中心线；上下堆叠时吸附水平中心线。
  - **强制贴合（磁吸）**：任何结果都保证手机矩形与主屏共享一条边——沿边滑动时垂直/横向偏移被钳制在重叠范围内，不允许拉开缝隙。缝隙不属于任何显示器，光标无法穿过；已保存的带缝隙排列也会在 `effectiveArrangement` 中被自动纠正。
  - 结果按设备 serial 存入 `UserDefaults` 的 `displayArrangements`。
- 画布拖动：主屏固定不动（无手势）；`DragGesture` 挂在手机缩略图上，且要求拖动起点落在手机预览矩形内（`CanvasGeometry.rect` 判定）——鼠标悬停预览后按下、或触摸直接按在预览上都满足，从空白画布或主屏开始的拖动被忽略；拖动一旦开始，指针/手指移出预览也不中断。手势使用画布固定坐标系；首次拖动时冻结当前“主屏 + 手机”自适应缩放，避免拖动过程中画布跳动；松手后重新适配。运行中松手才应用 CG 配置，拖动过程中仅更新预览与持久化。
- 画布缩放与排列方式无关：按“手机在主屏旁边”的固定参考布局取拟合值的 1/2（上限 0.25），左右布局和上下布局下缩略图完全同大，切换排列不会忽大忽小；仅当当前排列会把内容挤出画布时（手机拖得很远）才按需缩小兜底。应用布局后若指针被移动（重配置副作用/平板误触），会立即复位到松手位置；Host 在布局变化后 1.5 秒内忽略平板触摸注入，防止手掌搭在平板上把光标拽走。
- 侧栏为亮色扁平风格：窗口强制 `.preferredColorScheme(.light)`；底色与卡片均为亮色、只靠细描边分隔；分段控件与下拉选择使用自绘的 `FlatSegmented` / `FlatMenuPicker`（无系统阴影，角标用 `Canvas` 绘制——Menu 的 AppKit 桥接会丢标签内的 `Image`），并整体 `.focusable(false)` 消除键盘焦点圈。注意 `.buttonStyle(.plain)` 的点击热区只包含不透明内容，分段标签必须加 `.contentShape(Rectangle())`，否则点中文字之外的空白无效。
- 虚拟显示器的注册有时很慢：macOS 偶尔在 4 s 内都不把新建的 `CGVirtualDisplay` 挂进活动列表（常见于上一次显示器刚拆除/模式切换后立即重启）。Host 现在等 10 s，仍不在线就重建一次显示器对象；手机重连复用旧对象前会先校验其确实在线（`ensureOnline`），否则等待或重建——不会对着一个半注册的显示器直接推流。
- 画质设置持久化在 `streamSettings`，运行中 UI 禁用；模式持久化在 `mode`，运行中切换会立即可用 `applyArrangementNow` 应用。
- 光标覆盖层授权请求：`jandmac request-permissions` 调用 `CGRequestScreenCaptureAccess()` 和 `AXIsProcessTrustedWithOptions([prompt: true])`，随后 GUI 用 `jandmac doctor` 刷新状态。

### 显示器与偏好排错

- 如果虚拟显示器残影/位置异常：先执行 `./scripts/stop.sh`；必要时在系统设置 → 显示器中检查。Host 正常退出（SIGINT/SIGTERM）会自动移除显示器。
- **建屏失败 `did not reach the requested mode within 10 s`（CoreGraphics lists N: ... ours is NOT registered）**：WindowServer 拒绝/挂起注册。macOS 26.7.3 要求虚拟屏的 `maxPixels` **严格大于**最大模式的像素尺寸——旧版贴边构造（maxPixels == 模式像素）在 26.2 可用，26.7 起模式列表永不生成。Host 已改为 maxPixels × 2 余量（实测注册从“永不”降到 0.16 s）。若未来 macOS 再变，先用无设备命令复现隔离（不依赖手机）：

```bash
/Applications/JAndMac.app/Contents/Resources/host/JAndMacHost.app/Contents/MacOS/jandmac \
  display --width 3392 --height 2400 --dpi 315   # 10 s 内应看到 "online: ..."
```

`--no-hidpi` 可作为对照（1x 路径）。等待超时日志附带的活动显示器清单可区分“挂起未注册”与“注册但模式不符”。
- 重置 GUI 偏好（会清空设备排列与设置）：

```bash
defaults delete dev.jandmac.gui
```

- **权限弹窗不再出现 / 设置里找不到应用**：macOS 对同一 Bundle ID 只弹一次授权弹窗，若首次被忽略或拒绝，之后 `CGRequestScreenCaptureAccess` 会静默失败；更换 Bundle ID 后旧授权也不会迁移到新 ID。重置后重新触发（弹窗归属嵌套的 `JAndMac Host`）：

```bash
tccutil reset ScreenCapture dev.jandmac.host
tccutil reset Accessibility dev.jandmac.host
open JAndMac.app/Contents/Resources/host/JAndMacHost.app --args request-permissions
```

弹窗里点“打开系统设置”，把两处 `JAndMac Host` 打开；屏幕录制授权后需重启 Host（GUI 重新点一次“开始投屏”即可）。建议把 `JAndMac.app` 装到 `/Applications`（`./scripts/build-all.sh` 检测到该目录存在时会自动同步最新构建）。

- Host 日志：`~/Library/Logs/JAndMac/host.log`；可在 GUI 日志面板点“日志文件”定位。

## 7. 真机验证清单

以下清单保留为物理设备验收清单。V1 正式验收基线为 macOS 26.x Apple Silicon + Android 16（OnePlus Pad 2 Pro / OPD2413；详见 `SPEC.md` §2）；其他平台/设备需单独测试记录后才能加入支持声明。

> **历史记录（2026-12-29，OPPO OPD2413，Android 15，3392×2400）：** 已完成核心验证——光标子窗口在两个预设位置像素级对齐并可见、触摸经 `PopupWindow` 正常穿透注入（`input tap` 后 Mac 指针落在注入点）、虚拟屏一次性创建（不再有 set-mode 循环）、停止/退出清理干净。拖影的长时间人工观察、旋转/折叠等场景仍建议按清单复核。该记录的设备为 OPPO / Android 15；与下面当前探测设备（OnePlus / Android 16）不是同一环境，不能混为同一个验证结论。
>
> **当前设备探测记录（2026-12-30，M0-001 差距报告）：** OnePlus OPD2413，Android 16（API 36），2400×3392，420 dpi。
>
> **M5-007D 真机验收记录（2026-12-31，OPD2413 序列号 `585f1ce9`，Android 16 / 2400×3392 / 420 dpi，macOS 26.7.3 Apple M1 Pro）：** 代码基线 `07795e4` + 验收修复 `f5a934d` + GUI 轮询修复 `420fccd`；部署 `/Applications/JAndMac.app` 内 Release Host（`JAndMac Local` 签名）与 Release APK；Host 经 responsibility-disclaim 子进程启动以获得 `JAndMac Host` TCC 归属（`doctor`: Screen Recording OK / Accessibility OK），Android 侧由 `adb reverse tcp:27183` 接入，脚本驱动原始 TCP 客户端与真机。**通过：** T-01 正常认证 + v3 会话（ACK 写回、Token 文件即刻删除、`AUTH_OK`→虚拟屏→`SESSION_ONLINE`、`CONFIG hevc 3392x2400@60`、硬件低延迟解码器正常）；T-06/T-07 重放与超时；T-13（无 Token 不发起连接、未 `DELIVERED` 拒绝认证且无副作用）；T-14/T-21（force-stop 后 2.10s 新 Token 复用同一虚拟屏，10s 宽限到期销毁）；T-15/场景 C（Host SIGKILL 后设备 0 次自动重连、虚拟屏随进程消失、新 Host+新 Token 上线）与 D（SIGINT 退出码 0、虚拟屏移除）；场景 E（错误 Token×3 作废、第 4 次正确 Token 仍拒）；G（30.1s `AUTH_TOKEN_EXPIRED`）；F/T-20/T-24 Android 侧（恰好 3 次连接、2 次 1s 退避、写 `.jandmac-session.retry-exhausted` 仅含 `sessionID`）；O1–O11 与 T-16 向量 13/13（含修复后的 O3/O4/O8 回 `ERROR(UNEXPECTED_MESSAGE 0x0012)` 并关闭、T-18 对端 RST 后 Host 存活并可继续认证）；日志明文 Token 全变体扫描 0 命中；E.1 硬件复核（`cursor msgs/s` 非零、`0 write failures / 0 control drops / 0 frame drops / write backlog 0`、旋转 `RESIZE`×2 + `CONFIG`×3 无断连、竖屏点击中心后指针落于虚拟屏中心 `(-600,848)`）。**首轮发现并在 `f5a934d` 修复的缺陷：** ① T-18 对端 RST 致 Host 被 SIGPIPE 杀死（未检查 `setsockopt` 返回且无进程级忽略）；② O3/O4/O8 认证后缺少消息顺序状态机（现为 `awaitingHello → awaitingConfig → streaming`，并回 `ERROR 0x0012` 后关闭；Android `RESIZE` 后清除 `streamStarted` 并在下一 `CONFIG` 前不发送 `TOUCH`）。**本轮未执行：** T-12（GUI 10s ACK 超时清理）、T-23（GUI `.starting`→`.running` 时机）、T-24 GUI 侧轮询/重发（当前环境无 UI 脚本权限，仅 GUI 单测 138/138 覆盖）；10 分钟以上长稳与全画幅运动 60/90/120 FPS 吞吐实测（归 M5-010；E.2 已测刷新率链路，见下段）。**环境观察（已修复）：** 首轮曾复现空闲 GUI 每 1.5s `adb devices` 轮询在 USB 视频负载下超时并执行 `adb kill-server`，切断外部 `adb reverse` 会话（GUI 自身会话期间不重启）。后续在 GUI 轮询修复中处理：后台轮询不再重启 adb server，显式“重新检查”仅在确认无活动会话/隧道时重启（见 §6 设备检测）；修复后真机 3×35 s 空闲 GUI + 外部会话复测无断连、adb server PID 不变（`420fccd`，11 项 GUI 单测覆盖该策略）。真机全链路发布验收仍待 M5-010 汇总。

> **审计 E.2 真机验证记录（2026-12-31 续，OPD2413，代码基线 `355a32c`，Release Host + Release APK 已重签部署）：** **P2-1 刷新率**：独立探针 `jandmac display --fps 60/90/120` 注册虚拟屏 60/90/120 Hz；真实会话在 60/90/120 三档下分别观察到 `mode requested ... @ N Hz` → `set-mode ... refresh N Hz applied` → `dispmode refresh=60/90/120` → `capture started ... @ N fps` → `CONFIG ... @ N fps` → Android `decoder ... @Nfps`；90/120 实测需预交付 Token 以接受首连（见下观察项）。**P1-5/P3-2**：光标可见时窗口列表有 `PopupWindow`；`KEYCODE_HOME` 后 `PopupWindow` 消失（dismiss 生效）；回前台后 Host 记录 `keyframe requested by phone`，`PopupWindow` 重新出现、解码器重建正常。**P2-3**：会话稳定后点击落点 `(-508.99, 419.99)` 对期望 `(-509, 420)`，20/30/50/120/400 ms 滑动终点 7/7 精确到位（误差 ≤0.02 pt），全程 `0 write failures / 0 control drops / 0 frame drops / write backlog 0`，无断连/崩溃。**P2-6/P3-3**：正常会话全程严格 `parseHostMessage` 无拒收；单测覆盖稳态畸形 CURSOR/FRAME/CONFIG/PONG/未知类型拒绝与双端归一化向量。**未提高自动码率**（未做全画幅运动吞吐测量，保留现有 `autoBitrateMbps` 公式与上限）。**观察项（既有行为，未在 E.2 修改）：** ① Android `HELLO.maxFps` 取瞬时 `display.refreshRate`（启动动画 120、空闲约 1 s 后 60），常规 GUI 流程重连时通常协商为 60，若要让 90/120 默认生效需另行评估上报策略；② 会话建立早期既有 1.5 s 布局变化静音窗口可能恰好覆盖首个手势（E.1 P1-1 机制），建议后续评估。测试设置已还原、无残留 Host 进程/虚拟屏、远端 Token 已清理。

1. **设备连接**：`adb devices` 显示 `device`；GUI 左侧出现机型、Android 版本、分辨率与 DPI。
2. **首次授权**：点“请求权限”，确认系统设置中 `JAndMac Host` 同时拥有屏幕录制与辅助功能；必要时重开 GUI/重新开始投屏。
3. **一键启动**：点“开始投屏”，左侧依次显示 Host → 安装 APK → 反向通道 → 启动手机端，随后变为“投屏中”，手机全屏显示 Mac 内容且无旋转异常。
4. **光标无拖影**：快速画圈移动鼠标、拖拽窗口、多屏边缘移动；安卓画面上光标应紧跟鼠标，视频帧允许有编码延迟但光标位置不应出现一串旧位置；Host 日志应出现 `cursor: client overlay` 且 `cursor msgs/s` 非零。
5. **扩展模式排列**：在画布中把手机拖到主屏右侧/左侧/上方/下方并松手，系统设置显示器的实际排列应立即变化；靠近边缘或中心线有吸附，且扩展屏始终贴合主屏（拖远松手会被拉回贴边，不留缝隙）；重启 GUI 后排列保持。
6. **镜像切换**：运行中从“扩展”切到“镜像”，手机应立即同步显示主屏；切回扩展应恢复保存的相对位置。
7. **触摸注入**（辅助功能已授权）：手机上单指点击/拖动/长按/双指滚动应操作 Mac；未授权时 Host 日志会提示辅助功能权限。
8. **旋转**：手机横竖屏旋转，手机会发送 `RESIZE`；Host 调整虚拟屏模式，视频比例与光标坐标应保持正确。
9. **稳定性**：运行 10 分钟以上，Host 日志 `pipeline` 行不应长期 `encoded 0/s`；不应出现“decoder queue full”持续刷屏；GUI 日志不应反复出现“adb devices 命令超时”（偶发抖动会自动重试并限频记录）。
10. **停止与退出**：点“停止投屏”以及直接关闭窗口/⌘Q，手机端应退出全屏画面，`adb reverse --list` 为空，虚拟显示器从系统设置消失。
11. **旧客户端 best-effort 兼容**：如保留 v1/v2 客户端兼容，需先用 `docs/PROTOCOL-TEST-VECTORS.md` 验证对应路径（v1 未声明光标能力时回退 `showsCursor=true`）；未验证前不对外承诺。Android v3 不应连接历史旧 Host，遇到不支持版本/布局应明确报错并停止解析。
12. **虚拟屏模式切换**：反复开始/停止投屏与旋转，Host 日志中 `set-mode` 应只出现一次并直接 `online`，不应再出现 `did not reach the requested mode within 10 s`。
13. **排列画布居中**：把手机缩略图拖到主屏左侧/上方，松手后主屏与手机组合应在画布中整体居中（此前主屏会被钉在画布左缘、手机被挤出可视区）。

> 在对应环境的真机验证前，不要引用任何关于拖影改善幅度的具体数字；历史记录只能按其标注的日期与设备环境引用，当前可验证的是 Host 合成自测、协议/渲染代码路径与本机构建。

## 8. 常见问题

**Host 提示 Screen Recording 未授权 / 启动即退出**

- 确认授权对象是 `JAndMac Host`（嵌套 Host），不是 `JAndMac` 控制窗口。用 GUI 的“请求权限”，然后去系统设置打开开关；macOS 只对新启动的进程应用屏幕录制权限，所以授权后要重新开始投屏。
- `jandmac doctor` 可以独立检查；在终端直接运行嵌套二进制时，TCC 可能按终端/父进程或嵌套 bundle 归属显示不同提示，以 GUI 启动路径为准。

**左侧检测不到设备**

- `adb devices` 查看状态；`unauthorized` 时在手机上点“允许 USB 调试”。部分厂商还需要打开“USB 调试（安全设置）”或安装驱动；本工具只调用内嵌 adb，不额外安装系统驱动。
- 确认 USB 线支持数据传输，而不是仅充电线。

**Gradle 报 JDK 错误**

- 执行 `source scripts/env.sh`，确认 `JAVA_HOME` 指向含 `bin/javac` 的 JDK 17 根目录（本机是 `.../Contents/Home`，不能少 `/Contents/Home`）。`./gradlew --version` 应显示 JVM 17。

**签名证书问题**

- `security find-identity -p codesigning` 显示 `JAndMac Local (CSSMERR_TP_NOT_TRUSTED)` 是正常的：它未被系统信任，但 `codesign` 可用来保持稳定的 designated requirement。若完全没有证书，Makefile 会回退 ad-hoc 并打印警告。
- 想删除重建：在“钥匙串访问”中删除 `JAndMac Local`，重新运行 `scripts/make-signing-cert.sh`；删除后 macOS 会把 Host 当成新应用重新询问权限。

**退出后仍有虚拟显示器 / 手机画面**

- 执行 `./scripts/stop.sh`。若 Host 被 SIGKILL 强杀，虚拟显示器由系统回收；手机端可能需要手动退出或重新插拔。

**报错 "virtual display … did not reach the requested mode" / "cannot create virtual display"**

- 多发生在上一次投屏刚结束、立刻再次开始时：macOS 还没把新显示器注册进活动列表。Host 会自动等待 10 s 并重建一次显示器对象，手机端重连后也会先校验显示器在线再推流；通常无需手动处理。若仍失败，等几秒再点一次“开始投屏”，或重新插拔 USB。

**日志里没有光标/流水线统计**

- 只有 `HELLO.version >= 2`（V1 基线为 v3）且手机声明 `capabilityCursorOverlay` 时才启用独立光标与 `CURSOR`；检查 Android 端 `Protocol.VERSION=3`、`CAP_CURSOR_OVERLAY=1` 是否生效。若 Android 客户端仍按旧常量或旧 Host 通信，需按 `docs/PROTOCOL.md` §3 的协商规则排查。
- `pipeline:` 每 5 秒打印一次；如果长时间没有新帧，`captured 0/s` 属于正常待机。

**需要更多信息**

- `./scripts/check-setup.sh` 汇总环境、权限、产物与设备状态。
- 保留 `~/Library/Logs/JAndMac/host.log` 与 GUI 日志面板内容，并记录手机型号、Android 版本、Mac 型号与 macOS 版本。
