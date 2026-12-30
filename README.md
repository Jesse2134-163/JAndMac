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
  - 协议 v2；手机端声明 `cursor overlay` 后，Host 不再把鼠标烧进视频，改为通过 `CURSOR` 消息发送归一化坐标，由手机端 `CursorView` 在独立小子窗口（`PopupWindow`）中本地绘制，不受 SurfaceView 透明区域影响；箭头轮廓取自 macOS 系统 `NSCursor.arrow` 的描迹，与 Mac 端样式一致。
  - Host 端 **latest-frame-wins**：单帧在途（捕获 → 编码 → socket 写入完成），期间新捕获帧只覆盖一个 pending 槽位，不再排队旧帧。
  - 手机端 **vsync 渲染**：解码输出经 `Choreographer` 在下一个 vsync 上屏，未上屏的旧输出 buffer 直接丢弃；视频帧不再堆积在 SurfaceFlinger。
  - 默认 60 fps、自动码率（`0.18 × w × h × fps`，限制 12–80 Mbps）、2 秒 GOP、低延迟编码器优先；CONFIG 携带 fps，手机端用 `Surface.setFrameRate` 通知系统。
  - 兼容 v1 客户端（Host 仍会把光标合成进视频，满足旧行为）。

## 环境要求

- macOS 14 或更高（开发机：macOS 26.7.3 / Apple M1 Pro）
- Android 12+ 手机，开启开发者选项与 USB 调试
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
├── docs/BUILDING.md        构建、协议与排错细节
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

| 方向 | 类型 | 载荷 | 说明 |
| --- | --- | --- | --- |
| 手机 → Mac | `HELLO 0x01` | `u16 version=3, u16 w, u16 h, u16 dpi, u8 maxFps, u8 codecMask, u8 capabilities` | `capabilities bit0 = cursor overlay`；v1 载荷为 10 字节，v2/v3 为 11 字节；Host 接受 1/2/3 |
| 手机 → Mac | `RESIZE 0x02`、`TOUCH 0x03`、`KEYFRAME_REQUEST 0x04`、`PING 0x05` | 不变 | |
| Mac → 手机 | `CONFIG 0x81` | `u8 codec, u16 w, u16 h, u8 fps, u16 displayWpt, u16 displayHpt, Annex-B 参数集` | v2 无两个 pt 字段，v1 无 fps 字节；pt 尺寸用于手机端光标按桌面比例渲染 |
| Mac → 手机 | `FRAME 0x82` | `u8 key, u64 ptsMicros, Annex-B access unit` | 不变 |
| Mac → 手机 | `CURSOR 0x87` | `u8 visible, u8 shape, u16 x, u16 y` | x/y 为视频矩形内 0..65535 归一化坐标；shape 0 = 深色箭头（浅色内容），1 = 浅色箭头（深色内容），按指针处画面亮度自动切换 |

只有 `HELLO.version >= 2` 且 `capabilities & 1 != 0` 时 Host 才关闭视频光标并发送 `CURSOR`；否则仍走 v1 行为（光标合成进视频）。光标位图提取自系统 `NSCursor.arrow`，安卓端按 CONFIG 的 pt 尺寸渲染，1:1 全屏时与 Mac 逐像素同大；详见 `docs/BUILDING.md` §5.2。

## 验证状态与已知限制

已在本机验证：

- Host、Android APK、GUI 与最终 `JAndMac.app` 全部构建通过；`codesign --verify --deep --strict` 通过（`JAndMac Local`）。
- `jandmac selftest --synthetic`：HEVC 与 H.264 合成画面编码回环通过。
- `jandmac doctor`：硬件 HEVC / H.264 编码器与 `CGVirtualDisplay` 可用；当前终端环境下 Screen Recording 与 Accessibility 均报告 OK（从 GUI 启动时仍以系统设置里 `JAndMac Host` 的开关为准）。
- GUI 可启动并保持运行，也能通过系统退出通知（`osascript ... quit`）正常退出；退出后无 `JAndMacGUI` / `jandmac` 残留。当前环境无法截屏，界面视觉细节未做人工截图检查。
- 真机（OPPO OPD2413，Android 15，3392×2400）已验证：光标子窗口在预设位置像素级对齐可见、触摸穿透注入正常、虚拟屏一次创建（无 set-mode 循环）、启动/停止清理干净。

尚未验证（当前没有连接真机的场景之外）：

- 鼠标拖影的长时间人工观察、旋转/折叠等 RESIZE 场景、扩展 / 镜像切换与多显示器重排。按 `docs/BUILDING.md` 中的真机验证清单继续确认。
- 多台物理显示器时只维护“手机相对主屏”的位置；位于主屏左侧/上方的其他物理显示器未纳入相对坐标模型。

其他限制：

- 仅 USB（`adb reverse`）；未实现 Wi-Fi 模式。
- 本机构建使用自签名证书，未公证、未上架；首次运行可能需要在“隐私与安全性”中允许打开。
- 虚拟显示器依赖 macOS 私有 `CGVirtualDisplay` API，系统升级可能改变行为。
- 多设备同时连接时控制中心一次只投屏所选的一台，但会自动检测设备列表。
- `adb`、APK、Host 均内嵌于 `JAndMac.app/Contents/Resources/`；不修改系统安装的 Android SDK。
