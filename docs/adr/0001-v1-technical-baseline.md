# ADR-0001：JAndMac V1 技术基线（M0-003 决策落地）

- **状态：** Accepted（已接受）
- **日期：** 2026-12-30
- **决策者：** 项目所有者（用户）
- **依据：** [`docs/M0-003-TECHNICAL-REVIEW.md`](../M0-003-TECHNICAL-REVIEW.md)（审查报告）及用户《JAndMac M0-003 技术决策确认》
- **执行：** M0-004 仅文档同步（不改源码、构建配置、脚本，不创建提交）

---

## 1. 背景

`35ae202` 基线上的 JAndMac 是一个功能范围超前的原型（约 M4 后期/M5 原型）：Host 使用 Swift/ScreenCaptureKit/VideoToolbox/CGVirtualDisplay，传输为 USB + `adb reverse` + TCP loopback，Android 使用原生 Kotlin/MediaCodec/SurfaceView，GUI 为独立 SwiftUI 窗口控制中心。

M0-001 与 M0-003 审查发现：核心视频链路方向正确，但协议契约、安全、异常恢复、编解码失败反馈、产品形态与平台范围存在与早期 `SPEC.md`/`DEVELOPMENT_PLAN.md` 的冲突、缺陷与文档漂移。用户确认整体采纳报告 D1–D11 推荐方向，并作出以下正式决策；本 ADR 是该决策的正式记录，也是 M0-004 文档同步的唯一依据。

## 2. 决策

### D1 协议头与协议基线（5 字节头）

保留当前 5 字节消息头，正式定义为 V1 线协议：`Type u8 | Length u32（大端）| Payload[Length]`。不采用原 `SPEC.md §7.2` 提议的 18 字节头（无 Magic/Version/Flags/Sequence），不重写当前协议。详细规范见 `docs/PROTOCOL.md`。

### D2 版本兼容

- V1 正式支持 **Host v3 ↔ Android v3**。
- Host 对 v1/v2 客户端仅在**经测试验证**时保留 best-effort 兼容。
- **不承诺 Android v3 兼容历史旧 Host。**
- Android v3 必须根据实际协商或明确的布局标识解析 `CONFIG`，不得仅依据本地 `VERSION` 常量猜测布局；不支持的版本/布局明确拒绝并报错，不能误解析后继续运行。
- 不为历史版本兼容增加不必要的复杂度。

### D3 FRAME / CONFIG 最小协议

接受当前 `CONFIG` v3 布局（codec、分辨率、帧率、显示点尺寸、参数集）与 `FRAME` 最小模型（keyframe 标志、PTS、Annex B 数据；codec 由当前 `CONFIG` 确定）。V1 不增加逐帧 codec 和 sequence，不要求通用 ACK；但 Android 解码器 `configure` 失败必须反馈 Host，不得静默黑屏。

### D4 消息类型边界

- **AUTH：V1 必须**（每会话随机 token）。
- **ERROR：V1 最小错误反馈能力必须**。
- `STYLUS`：延后 **V2 / M7**。
- `QUALITY`：延后 **V1.5 / M6**。
- 不因引入 AUTH/ERROR 而提前实现其他非必要消息。

> 数值编号（`AUTH=0x06`、`ERROR=0x07/0x83`）与错误码表在 `docs/PROTOCOL.md` 中为 V1 预留，截至本 ADR 尚未实现。

### D5 USB 会话认证

V1 必须实现每会话随机 Token + `AUTH`：

- 每次会话生成新随机凭据（32 字节 CSPRNG）。
- 认证与当前 TCP 连接绑定；认证成功前**不允许**创建/修改虚拟显示器、启动采集/编码或接受输入。
- 认证失败拒绝连接并清理会话状态；连接断开、Host 停止或会话结束后凭据失效。
- Token 不得写入普通日志或普通命令行参数；需考虑重放、认证超时与失败次数限制。
- Token 安全传递方式与 `AUTH` 布局在协议/架构文档中明确（见 `docs/PROTOCOL.md §5.2`、`docs/ARCHITECTURE.md §6`）。
- USB token 认证与未来 Wi-Fi 的配对/加密不是同一机制，不得把 USB 方案直接当作 Wi-Fi 安全方案。

### D6 消息校验与协议测试

V1 必须完成：消息长度校验、字段范围校验、类型校验、握手与消息顺序校验、尾随字节处理、尺寸/坐标/pointerCount 等输入参数校验、畸形输入测试和协议测试向量（见 `docs/PROTOCOL.md §7`、`docs/PROTOCOL-TEST-VECTORS.md`）。

### D7 会话状态与异常恢复

- 原则：故障必须检测、停止旧流、清理资源、通知 GUI/Android；不允许 GUI 继续显示投屏正常而实际黑屏。
- ScreenCaptureKit 错误、CGVirtualDisplay 终止、VideoToolbox 编码失败、Android MediaCodec 配置/运行失败、USB 断开/重连必须有明确状态/反馈。
- 可恢复瞬时故障允许**有界重试一次**；连续失败停止重试并显示明确错误。
- 使用连接代际或等效机制避免旧连接回调影响新连接。
- 控制消息队列必须有界，并处理慢客户端/阻塞写。
- **睡眠唤醒**暂不提前设计复杂恢复，先按 M4-005 真实测试再决定是否自动恢复。
- 保留现有 USB 断线宽限（10 s）、Android 重连（1 s）、`ensureOnline` 等实现，除非测试发现实际问题。

### D8 编解码与能力协商

- 保留 HEVC 优先、H.264 兜底的方向及现有自动码率、2 s GOP、`FrameGate`、Android vsync 最新帧渲染等实现。
- V1 必须：HEVC 编码器创建失败尝试 H.264；HEVC 运行时失败允许有界重建并尝试 H.264；Android 解码器 configure/运行失败向 Host 反馈；Host 依反馈尝试 H.264 或明确终止并通知用户；对目标分辨率和基础编码能力做必要校验；避免无限重试与静默黑屏。
- 完整 profile/level 能力库、动态码率、帧率自适应、`QUALITY` 消息延后 V1.5/M6。

### D9 Wi-Fi 与 Transport 边界

- Wi-Fi 仍归 **M6 / V1.5**；V1 不实现 Wi-Fi、不引入 UDP、不新增通用 `Transport` 抽象、不重写现有 USB 网络栈。
- 协议与 Session 设计不得依赖 ADB 特有行为；未来 Wi-Fi 应能复用现有视频编码、解码、输入和协议业务逻辑，而不是重写整条链路。

### D10 产品形态与输入分工

- **macOS：** 保留当前独立 SwiftUI 窗口控制中心作为 V1 正式产品形态（设备管理、显示器排列画布、扩展和镜像、权限助手、运行日志、Host/Android 启动停止与清理）；更新 `SPEC.md`，废除“必须纯菜单栏应用”的旧要求。
- **Android：** V1 增加最小连接状态显示：`Waiting / Connecting / Connected / Reconnecting / Error`；不开发复杂设置界面或完整诊断中心。
- **输入：** 保留 Host 侧手势识别和 `TOUCH` 归一化坐标模型；同步修正 `SPEC.md`/`DEVELOPMENT_PLAN.md` 中关于手势识别位置、TOUCH 字段的旧描述。

### D11 平台支持矩阵

V1 首个正式验收基线：

- **macOS 26.x Apple Silicon**（当前验证环境：macOS 26.7.3 / Apple M1 Pro）。
- **Android 16，OnePlus Pad 2 Pro（OPD2413）**。

暂不正式承诺（不禁止运行，但未完成测试前不承诺正式兼容）：macOS 14/15、Intel Mac、Android 12–15、未经验证的其他 Android 设备。后续按实测逐步扩大；V1 不提前要求 universal binary。

### D12 后续授权与范围

- 授权执行 **M0-004：仅文档同步**（本 ADR 即其产物之一）。
- **M0-002 原版 MacExtend 运行时测试豁免**，不再作为后续开发的阻塞条件。
- 不修改源码、构建配置或运行脚本；不实现 AUTH/ERROR/校验/回退；不创建 Git commit。

## 3. 兼容性影响

- 当前 `35ae202` 实现尚未包含 AUTH/ERROR/严格校验/回退：这些是 **V1 目标**，不是已具备能力。
- 现有 v3 协议代码与文档同步后，V1 线格式（5 字节头）不变；新增 AUTH 位于 v3 握手之前，会改变握手顺序（规划为 M5-007 实现）。
- 旧 v1/v2 客户端兼容从“声称双向兼容”收缩为“Host 侧经测试的 best-effort”，且不再承诺 Android v3 兼容旧 Host。
- 原 SPEC 的 18 字节头、逐帧 sequence/codec、菜单栏 UI、macOS 14+/Intel/Android 12+ 正式支持承诺、通用 Transport 抽象等表述均被本 ADR 取代或收窄。

## 4. 后果与后续工作

- 文档真源：`SPEC.md`（需求）、`docs/PROTOCOL.md`（线协议）、`docs/ARCHITECTURE.md`（实现架构与目标约束）、本 ADR（决策记录）。
- 计划任务（`DEVELOPMENT_PLAN.md`）：M5-007 协议与安全加固、M5-008 会话状态与异常恢复、M5-009 编解码回退与能力校验、M5-010 V1 平台基线验收与文档收尾；M6/V1.5 再处理 Wi-Fi 与 Transport 抽象。
- 风险/未决项：token 引导（GUI→Android 应用专属目录）需在目标设备实测；AUTH 接入后的重连 token 补发流程需与现有 10 s 宽限配合验证；睡眠唤醒恢复策略待 M4-005 实测；旧客户端兼容仅在有测试向量后声称。

## 5. 参考

- `docs/M0-003-TECHNICAL-REVIEW.md`
- `docs/IMPLEMENTATION_GAP_REPORT.md`、`docs/REFERENCE_ANALYSIS.md`
- `SPEC.md`、`DEVELOPMENT_PLAN.md`、`AGENTS.md`
- `docs/PROTOCOL.md`、`docs/ARCHITECTURE.md`、`docs/PROTOCOL-TEST-VECTORS.md`
