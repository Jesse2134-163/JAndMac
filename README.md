# JAndMac

把 Android 手机 / 平板变成 Mac 的 USB 扩展屏或镜像屏，原生 SwiftUI 控制中心，带可拖动的显示器排列画布。基于开源项目 macextend 的协议与实现思路，针对安卓端鼠标拖影重写了光标与视频链路。

> 基于 [macextend](https://github.com/parag/macextend)（MIT，Copyright © 2026 Parag Arora）的协议与私有 `CGVirtualDisplay` 方案改造；原始 `macextend/` 目录原样保留。本项目与 NotAMac 无关，未使用其任何代码或资源。许可证见 [LICENSE](LICENSE)。

## 功能

- **扩展 / 镜像模式**：虚拟显示器作为独立屏幕，或镜像 Mac 主屏；运行中切换即时生效。
- **原生显示器排列**：左侧控制栏 + 右侧自适应画布 + 底部日志。主屏与手机缩略图都可拖动（拖主屏时手机保持不动，相对位置反向更新），贴近边缘或中心线自动吸附，拒绝重叠，按设备序列号持久化，松手即调用 CoreGraphics 应用。
- **USB 即插即用**：自动检测设备、内嵌 adb 与 APK、自动安装/更新 APK、建立 `adb reverse`、启动手机端、停止时清理。
- **一键启动 / 停止**：自动完成 Host → 安装 APK → `adb reverse` → 启动 Activity；退出应用时同步清理手机 Activity、反向端口和虚拟显示器。
- **权限助手**：检查的是真正需要 TCC 权限的嵌套 `JAndMac Host`，一键触发系统授权请求并打开对应系统设置面板。
- **新的投屏链路**：
  - 协议以 **v3** 为 V1 正式基线（5 字节消息头：`Type u8 + Length u32 大端 + Payload`）；手机端声明 `cursor overlay` 后，Host 不再把鼠标烧进视频，改为通过 `CURSOR` 消息发送归一化坐标，由手机端 `CursorView` 在独立小子窗口（`PopupWindow`）中本地绘制，不受 SurfaceView 透明区域影响；箭头轮廓取自 macOS 系统 `NSCursor.arrow` 的描迹，与 Mac 端样式一致。
  - Host 端 **latest-frame-wins**：单帧在途（捕获 → 编码 → socket 写入完成），期间新捕获帧只覆盖一个 pending 槽位，不再排队旧帧。
  - 手机端 **vsync 渲染**：解码输出经 `Choreographer` 在下一个 vsync 上屏，未上屏的旧输出 buffer 直接丢弃；视频帧不再堆积在 SurfaceFlinger。
  - 默认 60 fps、自动码率（`0.18 × w × h × fps`，限制 12–80 Mbps）、2 秒 GOP、低延迟编码器优先；CONFIG 携带 fps，手机端用 `Surface.setFrameRate` 通知系统。
  - V1 正式支持 Host v3 ↔ Android v3。Host 对 v1/v2 客户端仅保留经测试验证的 best-effort 兼容路径（未声明光标能力时仍将光标合成进视频）；不承诺 Android v3 兼容历史旧 Host。兼容边界见 `docs/PROTOCOL.md`。
  - 注意：M0-003 决策要求的 V1 USB 会话认证（`AUTH`）、最小错误反馈（`ERROR`）、严格协议校验、解码失败反馈与 HEVC→H.264 回退目前是**待实现目标**（计划 M5-007～M5-009），不是当前已具备能力。

## 环境要求

**V1 正式验收/支持基线（2026-12-30 M0-003 决策）：** macOS 26.x Apple Silicon + Android 16（OnePlus Pad 2 Pro / OPD2413）。其他环境可以尝试构建和运行，但在完成实测前不承诺正式兼容；详见 `SPEC.md` §2 与 `docs/M0-003-TECHNICAL-REVIEW.md`。

- macOS 26.x Apple Silicon（开发机：macOS 26.7.3 / Apple M1 Pro）。源码构建目标仍为 macOS 14，但不代表对 macOS 14/15 或 Intel Mac 的 V1 支持承诺。
- Android 16 + OnePlus Pad 2 Pro（OPD2413）为 V1 验证设备；构建的 `minSdk` 为 31（Android 12+），Android 12–15 与其他设备暂未验证。
- 开启开发者选项与 USB 调试
- Xcode / Swift 6 工具链（SwiftPM，macOS 14 SDK）
- JDK 17（Temurin 或 Android Studio JBR）
- Android SDK：`platform-tools`、`platforms;android-35`、`build-tools;35.0.0`

本机已验证的默认路径：

- JDK：`~/Library/Android/jdk/jdk-17.0.21.1+2/Contents/Home`
- Android SDK：`~/Library/Android/sdk`

`scripts/env.sh` 会自动寻找它们，也可以在外部预先设置 `JAVA_HOME`、`ANDROID_HOME`。

## 快速开始

```bash
cd /Users/xqiu012/Work/Dev/mac/JAndMac
./scripts/build-all.sh
./scripts/run.sh
```

`build-all.sh` 依次完成：

1. 如不存在则创建本机代码签名证书 `JAndMac Local`（创建失败则回退 ad-hoc）。
2. 构建 `host-mac/build/JAndMacHost.app`（SwiftPM release）。
3. 如不存在则生成 `client-android/local.keystore`（alias/密码均为 `jandmac`），然后 `./gradlew :app:assembleRelease`。
4. 打包 `gui-mac/build/JAndMac.app`，内嵌 `JAndMacHost.app`、`JAndMac.apk` 与 `adb`，并签名。

### 首次使用

1. 用 USB 连接手机，解锁并在手机上允许 USB 调试；左侧设备卡片会显示机型。
2. 首次启动 Host 需要两项系统权限，均授予 **JAndMac Host**（不是控制窗口）：
   - 屏幕录制：`系统设置 → 隐私与安全性 → 屏幕与系统音频录制`
   - 辅助功能：`系统设置 → 隐私与安全性 → 辅助功能`
3. 点击侧栏的 **请求权限** 触发系统提示，或点 **打开设置** 直接跳到对应面板并打开 `JAndMac Host` 的开关。
4. 回到 JAndMac 点 **开始投屏**。

> 屏幕录制权限变更后，macOS 通常要求重新启动 Host 才会生效；重新点一次“开始投屏”即可启动新的 Host 进程。保持 `JAndMac Local` 证书稳定，重建后系统会记住授权。

## 界面说明

- **左侧控制栏**（亮色扁平风格，无系统阴影）：状态徽标、Android 设备选择、扩展 / 镜像模式、权限提示、画质设置、开始 / 停止按钮、日志文件入口。
- **右侧显示器画布**：
  - 扩展模式：主屏与手机缩略图按真实点尺寸比例绘制；主屏固定不动，只有按住点落在手机预览内才会开始拖动（鼠标悬停预览再拖、或触摸直接按住预览均可），拖动中途移出预览不中断。拖动即时吸附并持久化，松手立即通过 `CGConfigureDisplayOrigin` 应用；离线时仅保存预览，开始投屏后自动应用。扩展屏始终贴合主屏边缘（不留缝隙——缝隙不属于任何显示器，光标无法穿过），沿边滑动、靠近中心线自动对齐，无法与主屏重叠。
  - 镜像模式：显示同步镜像示意（与扩展模式同款卡片），不参与拖动排列；切回扩展模式时恢复保存的位置并立即应用。
- **底部日志**：Host 原始日志与 GUI 操作日志（成功 / 错误 / 系统提示），Host 完整日志同时写入 `~/Library/Logs/JAndMac/host.log`。
- **画质设置**（编码、帧率、自动/手动码率、HiDPI、缩放倍率）在运行中禁用，下次开始投屏生效；**模式切换**在运行中可用并即时应用。

## 目录结构

```
JAndMac/
├── assets/                 应用图标（母版 icon.png + 派生的 AppIcon.icns）
├── client-android/         Android 客户端（dev.jandmac）
├── docs/
│   ├── BUILDING.md         构建、协议摘要与排错细节
│   ├── PROTOCOL.md         V1 线协议规范（详细真源）
│   ├── ARCHITECTURE.md     V1 架构说明与目标约束
│   ├── PROTOCOL-TEST-VECTORS.md  协议测试向量
│   ├── M0-003-TECHNICAL-REVIEW.md  技术评审报告
│   └── adr/                架构决策记录（ADR-0001 为 V1 技术基线）
├── gui-mac/                SwiftUI 控制中心（dev.jandmac.gui）
│   └── build/JAndMac.app   最终应用（构建产物）
├── host-mac/               Mac Host（dev.jandmac.host，可执行文件 jandmac）
│   └── build/JAndMacHost.app
├── scripts/                构建、检查、启动、停止脚本
├── LICENSE                 MIT（保留原始版权声明）
└── README.md
```

## 常用命令

```bash
source scripts/env.sh                 # 补齐 JAVA_HOME / ANDROID_HOME / PATH
./scripts/check-setup.sh              # 检查环境、产物、TCC 权限与已连接设备
./scripts/build-all.sh                # 全量构建
./scripts/run.sh                      # 启动打包后的 JAndMac.app
./scripts/stop.sh                     # 兜底清理 GUI、Host、adb reverse、手机端 Activity

# 单测/自测
./host-mac/build/JAndMacHost.app/Contents/MacOS/jandmac doctor
./host-mac/build/JAndMacHost.app/Contents/MacOS/jandmac selftest --synthetic

# 手动运行 Host（不经 GUI）
./host-mac/build/JAndMacHost.app/Contents/MacOS/jandmac run --port 27183 --codec auto --fps 60 --bitrate 0 --hidpi --scale 2.0
```

## 协议 v3 摘要

消息格式：`[u8 type][u32 length][payload]`，大端。

完整线协议、严格校验规则与 V1 目标项见 [`docs/PROTOCOL.md`](docs/PROTOCOL.md)；测试向量见 [`docs/PROTOCOL-TEST-VECTORS.md`](docs/PROTOCOL-TEST-VECTORS.md)。

| 方向 | 类型 | 载荷 | 说明 |
| --- | --- | --- | --- |
| 手机 → Mac | `HELLO 0x01` | `u16 version=3, u16 w, u16 h, u16 dpi, u8 maxFps, u8 codecMask, u8 capabilities` | `capabilities bit0 = cursor overlay`；v3 载荷固定 11 字节；V1 正式基线仅 v3（M5-007B-02 Q1 决策正式取消旧 v1/v2 兼容承诺） |
| 手机 → Mac | `AUTH 0x06` | `u8 method=1, u16 tokenLength=32, token[32]` | **源码已实现（M5-007B/C/D，OPD2413 真机验收主体已于 2026-12-31 通过）**；每会话随机 Token 认证，认证成功前无任何显示/采集/输入副作用 |
| 手机 → Mac | `RESIZE 0x02`、`TOUCH 0x03`、`KEYFRAME_REQUEST 0x04`、`PING 0x05` | 见 `docs/PROTOCOL.md` | 已实现；Host 连接层与双端协议层已接入 v3 严格校验，Android 全部入站消息（首条与稳态）自审计 E.2 经严格 `parseHostMessage` + 严格分帧 |
| 手机 → Mac | `ERROR 0x07` | `u16 code, u16 messageLength, UTF-8 message` | **源码已实现（编解码与认证/协议错误路径；解码失败反馈待 M5-009）** |
| Mac → 手机 | `CONFIG 0x81` | `u8 codec, u16 w, u16 h, u8 fps, u16 displayWpt, u16 displayHpt, Annex-B 参数集` | v3 布局（V1 正式基线）；pt 尺寸用于手机端光标按桌面比例渲染；Android `HELLO.version=3`、Host 仅 V3，CONFIG 经严格 `parseHostMessage` 按 V3 布局校验，不承诺兼容旧 Host |
| Mac → 手机 | `FRAME 0x82` | `u8 key, u64 ptsMicros, Annex-B access unit` | 最小模型；codec 由当前 CONFIG 决定，无逐帧 codec/sequence |
| Mac → 手机 | `PONG 0x85`、`BYE 0x86`、`CURSOR 0x87` | 见 `docs/PROTOCOL.md` | `CURSOR` 为 x/y 视频矩形内 0..65535 归一化坐标；shape 0 = 深色箭头，1 = 浅色箭头 |
| Mac → 手机 | `ERROR 0x83` | `u16 code, u16 messageLength, UTF-8 message` | **源码已实现（认证/协议/采集/显示器错误反馈）** |

V1 正式基线为 v3 且 `capabilities & 1 != 0`，Host 关闭视频光标并发送 `CURSOR`；由 Q1 决策正式取消旧 Android v1/v2 best-effort 兼容承诺，不存在未认证降级通道。`STYLUS` 延后 V2/M7，`QUALITY` 延后 V1.5/M6。光标位图提取自系统 `NSCursor.arrow`，安卓端按 CONFIG 的 pt 尺寸渲染，1:1 全屏时与 Mac 逐像素同大；详见 `docs/BUILDING.md` §5.2。

## 验证状态与已知限制

**历史验证记录（2026-12-29，环境：macOS 26.7.3 / Apple M1 Pro；设备：OPPO OPD2413，Android 15，3392×2400）：**

- Host、Android APK、GUI 与最终 `JAndMac.app` 全部构建通过；`codesign --verify --deep --strict` 通过（`JAndMac Local`）。
- `jandmac selftest --synthetic`：HEVC 与 H.264 合成画面编码回环通过。
- `jandmac doctor`：硬件 HEVC / H.264 编码器与 `CGVirtualDisplay` 可用；当时终端环境下 Screen Recording 与 Accessibility 均报告 OK（从 GUI 启动时仍以系统设置里 `JAndMac Host` 的开关为准）。
- GUI 可启动并保持运行，也能通过系统退出通知（`osascript ... quit`）正常退出；退出后无 `JAndMacGUI` / `jandmac` 残留。当前环境无法截屏，界面视觉细节未做人工截图检查。
- 真机（上述 OPPO OPD2413 / Android 15 / 3392×2400）已验证：光标子窗口在预设位置像素级对齐可见、触摸穿透注入正常、虚拟屏一次创建（无 set-mode 循环）、启动/停止清理干净。

**当前设备探测记录（2026-12-30，M0-001 差距报告记录）：** OnePlus OPD2413，Android 16（API 36），2400×3392，420 dpi。该记录与上面的 2026-12-29 验证记录不是同一次测试环境，不能合并为同一个验证结论；目前尚未据此重新完成全链路验收。

**尚未验证 / 待重测：**

- 鼠标拖影的长时间人工观察、旋转/折叠等 RESIZE 场景、扩展 / 镜像切换与多显示器重排。
- 已实现并在 OPD2413 完成真机验收主体（M5-007D，2026-12-31，基线 `355a32c`）：USB Token + `AUTH`、`ERROR`、严格协议校验与测试向量、认证后消息顺序状态机、审计 E.1 有界合并写队列 / 写超时 / TOUCH-RESIZE 代际与统一 bounds、审计 E.2 的光标 `forceSend()`/PopupWindow `dismiss()`、虚拟屏刷新率跟随协商 fps、Android 全量入站严格解析、双端坐标归一化统一与触控 MOVE 合并/尾随补发（自动化基线：Host 106/106、GUI 138/138、Android 104/104，合计 348 用例）。实测通过：T-01/T-06/T-13–T-15/T-18/T-21/T-24 Android 侧、场景 C/D/E/F(Android 侧)/G、O1–O11/T-16 向量 13/13、日志无明文 Token 扫描、E.1 光标/触摸/旋转与写队列指标（0 写失败/丢弃/积压），以及 E.2 探针：60/90/120 Hz 会话刷新全链路、静态光标重发 + HOME 后 PopupWindow dismiss、短滑/长滑终点 7/7 精确到位、正常会话严格入站无拒收。首轮发现的 T-18 对端 RST 致 Host SIGPIPE 崩溃与 O3/O4/O8 顺序校验缺口已在 `f5a934d` 修复并复验；首轮观察到的空闲 GUI 轮询误杀 adb server 问题已在 `420fccd` 修复（后台轮询绝不重启共享 adb server，显式刷新仅在确认无活动 Host/隧道时重启）并真机复测。自动码率未提高（未做全画幅运动吞吐测量）。仍余：T-12/T-23/T-24 的 GUI 交互侧（仅 GUI 单测覆盖）、E.2 观察项（Android `HELLO.maxFps` 取瞬时刷新率导致高刷常协商为 60；既有 1.5 s 静音窗口可能吞掉会话首个手势）、审计 P2-2/P2-4/P2-5 扩展评估与 10 分钟长稳 / 全画幅运动 60·90·120 FPS 实测（M5-010）。
- 待实施 V1 项：HEVC→H.264 创建/运行时回退与 Android 解码失败反馈（M5-009）、会话状态机/异常恢复与 Android 最小状态 UI（M5-008）；审计剩余 P2-2/P2-4/P2-5 为需要协议/行为决策的扩展项。详见 `docs/architecture/CURSOR_INPUT_FPS_AUDIT.md` 与 `DEVELOPMENT_PLAN.md` M5-007D～M5-010。
- 按 `docs/BUILDING.md` 中的真机验证清单与 V1 平台基线继续确认。

其他限制：

- V1 仅 USB（`adb reverse`）；Wi-Fi 模式归 V1.5/M6，尚未实现。V1 不引入通用 `Transport` 抽象。
- 本机构建使用自签名证书，未公证、未上架；首次运行可能需要在“隐私与安全性”中允许打开。
- 虚拟显示器依赖 macOS 私有 `CGVirtualDisplay` API，系统升级可能改变行为。
- 多设备同时连接时控制中心一次只投屏所选的一台，但会自动检测设备列表。
- `adb`、APK、Host 均内嵌于 `JAndMac.app/Contents/Resources/`；不修改系统安装的 Android SDK。
