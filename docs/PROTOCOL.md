# JAndMac 协议规范（V1 线协议基线）

**状态：** V1 线协议规范（基于 2026-12-30 M0-003 技术决策；状态同步于 2026-12-31 Git `main` `355a32c`）
**对应代码基线：** Git `main` 提交 `355a32c`（含审计 E.1 写路径/代际修复、M5-007D 验收修复 `f5a934d`、GUI adb 轮询重启策略修复 `420fccd`，以及审计 E.2：Android 全量入站统一严格 `parseHostMessage` + 严格分帧、双端坐标归一化统一、光标 `forceSend()`/PopupWindow `dismiss()`、虚拟屏刷新率跟随协商 fps、触控 MOVE 合并与尾随补发）。M5-007B/C/D 三端源码均已实现 AUTH/ERROR 与严格校验；自动化基线 Host 106/106、GUI 138/138、Android 104/104（348 用例）全通过。**M5-007D 真机验收主体已于 2026-12-31 在 OPD2413 通过（O1–O11/T-16 向量 13/13、场景 C/D/E/F Android 侧/G、T-01/T-06/T-13/T-14/T-15/T-18/T-21/T-24 Android 侧、日志零明文 Token、E.1 硬件复核）；仍余 T-12/T-23/T-24 的 GUI 交互侧（仅 GUI 单测覆盖）、审计 P2-2/P2-4/P2-5 协议/行为扩展评估、解码失败反馈与 HEVC→H.264 运行时回退（M5-009），V1 发布验收待 M5-010 汇总。**
**决策依据：** [`docs/adr/0001-v1-technical-baseline.md`](adr/0001-v1-technical-baseline.md)、[`docs/M0-003-TECHNICAL-REVIEW.md`](M0-003-TECHNICAL-REVIEW.md)（历史决策快照）
**测试向量：** [`docs/PROTOCOL-TEST-VECTORS.md`](PROTOCOL-TEST-VECTORS.md)  
**M5-007 实现设计：** [`docs/M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md`](M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md)（冻结 AUTH 状态机、Token 失败/超时/TTL、安全交付与重连时序；不改变本文件线格式与已确认规则）

> **实现状态说明（重要）**
>
> 本文件区分两种内容：
>
> - **【已实现】**：当前代码基线（`355a32c`）中 `Protocol.swift` / `Protocol.kt` / `Server.swift` / `Session.swift` / `Connection.kt` / `GuiAuthSession.swift` / `AndroidAuthState.kt` 已经具备的行为（以自动化测试为证据）。
> - **【V1 目标/待验收】**：M0-003 已决策、但仍待确认或尚未实现的要求（M5-007D 残余 GUI 交互项 T-12/T-23/T-24 GUI 侧与 10 分钟长稳、审计 P2-2/P2-4/P2-5 协议/行为扩展评估、解码失败反馈与运行时回退 M5-009、会话状态机与队列有界化 M5-008）。
> - **双端协议层已实现（M5-007B-02）**：`Protocol.swift` / `Protocol.kt` 的 AUTH/ERROR 编解码、v3 严格校验与 5 字节头分帧已完成并有自动化测试。
> - **Host 侧 AUTH 已启用（M5-007B-03）**：`Server.swift` + `AuthGate.swift` 已强制 AUTH（从 stdin 管道读取 32B Token 首行与 `DELIVERED`/`INVALIDATE` 控制行；唯一认证槽、常数时间比较、5s 绝对 deadline、跨连接 3 次失败作废、30s TTL、认证成功即消费并绑定连接、认证前不调用 `Session` / 不建屏 / 不采集 / 不创建编码器 / 不处理输入）。
> - **GUI ↔ Host Token 交付已启用（M5-007C）**：`gui-mac` 使用 `SecRandomCopyBytes` 生成 32 字节 Token（不落日志/配置/argv/env），通过继承 stdin 管道首行写入 64 hex；只在收到当前 Host 实例/attempt 的 `TOKEN_LOADED` ACK 后才写 `DELIVERED`；解析 Host stdout 的 token-free 状态行（`AUTH_OK` 只进入 authenticated，`SESSION_ONLINE` 才设置 `.running`）；10s 交付超时、30s TTL、`INVALIDATE` 生命周期与 generation/attempt 隔离已实现。
> - **Android 侧 AUTH 已接入（M5-007D 源码）**：`SessionTokenFile.kt` 读取即删除并写仅含 `sessionID` 的 ack，`AndroidAuthState.kt` + `Connection.kt` 以 `AUTH` 首发并在首条 Host 消息上执行严格 v3 校验以确认认证，支持 `AUTH_RETRY_EXHAUSTED` 内部通知；GUI 侧已接入 ACK 门控与有界重发。**2026-12-31 OPD2413 验收轮已实测通过场景 C/D/E/F(Android 侧)/G、O1–O11/T-16 向量 13/13、T-01/T-06/T-13–T-15/T-18/T-21/T-24(Android 侧)、日志零明文 Token 与 E.1 硬件复核（T-12/T-23/T-24 GUI 交互侧仅 GUI 单测覆盖，10 分钟长稳归 M5-010）；稳态入站已由审计 E.2（`355a32c`）统一接入严格 `parseHostMessage` 与严格分帧（`CONFIG` 按 V3 固定布局校验），正常会话真机复验无拒收/断连。不得据此宣称 V1 平台认证已通过 M5-010 汇总验收。**
>
> 阅读或实现时不得把【V1 目标/待验收】当作已通过平台验收的能力，也不得未经任务授权直接修改源码。

---

## 1. 范围与传输绑定

- 本协议用于 JAndMac Mac Host 与 Android 客户端之间的会话控制与单向视频传输。
- **V1 传输：** USB 数据线 + `adb reverse tcp:27183 tcp:27183` + TCP。Host 仅监听 `127.0.0.1:27183`，Android 连接本机 `127.0.0.1:27183`。
- TCP 是字节流：不保留消息边界；一次读可能包含半个消息、一个消息或多个消息。接收方必须按 `Length` 精确读取，正确处理短读与粘包。
- Wi-Fi 传输属于 **M6 / V1.5**，不在 V1 范围；V1 不引入 UDP、不新增通用 `Transport` 抽象。协议与会话设计不得依赖 ADB 特有的行为（见 §10 与 `docs/ARCHITECTURE.md`）。
- 所有多字节整数为**大端序（network byte order）**。

---

## 2. 帧格式（5 字节消息头）

**M0-003 决策：保留 5 字节消息头，正式定义为 V1 线协议；不采用早期 SPEC 提议的 18 字节头（无 Magic / Version / Flags / Sequence）。**

```text
偏移  大小  字段      说明
0     1     Type      u8，消息类型（见 §4）
1     4     Length    u32，大端，Payload 的字节数（不含 5 字节头）
5     N     Payload   N = Length 字节
```

- 单条消息总长 = `5 + Length`。
- **最大消息体：`16 MiB`（16,777,216 字节 = `0x01000000`）。`Length > 16 MiB` 必须在分配缓冲区之前拒绝，并断开连接。**
- `Length == 0` 仅对 `KEYFRAME_REQUEST`、`BYE` 合法（V1 目标，见 §7）。
- 协议版本不在消息头中，而是在握手阶段协商（见 §3、§5.1、§5.2）。
- 5 字节头本身可被任意 TCP 字节流解析；因为 TCP 有序可靠，V1 不提供跨帧显式序号，也不支持多路复用。

---

## 3. 版本与兼容策略

**M0-003 决策与 M5-007B-02 人工确认（Q1）：**

1. **V1 正式支持 Host v3 ↔ Android v3。**
2. **正式取消 V1 产品对旧 Android v1/v2 客户端的 best-effort 兼容承诺**：V1 正式会话中 Host 载入 Token 后必须强制 `AUTH`，**不存在未认证降级通道**。旧 v1/v2 `HELLO`（`version=1/2`）在纯协议层即以 `UNSUPPORTED_VERSION` 拒绝。此变更仅同步必要文档，不修改 ADR-0001 已 Accepted 的决策正文（D2 本就以“经测试验证才可声称”为前提）。
3. **不承诺 Android v3 兼容历史旧 Host。**
4. Android v3 必须根据实际协商结果或明确的布局标识解析 `CONFIG`，**不得仅依据本地 `VERSION` 常量猜测布局**；不支持的版本或布局必须明确拒绝并报告错误，不能误解析后继续运行。
5. 不为历史版本兼容增加不必要的复杂度；不宣称未经测试的兼容性。

### 3.1 版本协商与 CONFIG 布局判定（【V1 目标】）

V1 引入 `AUTH` 作为 v3 会话的强制首步（§6.1、§5.2）：

- **v3 连接路径：** Android v3 连接后先完成 `AUTH`；认证成功后发送 `HELLO`（`version = 3`）。Host 仅在认证通过后接受 v3 `HELLO`，并以 v3 布局发送 `CONFIG`。Android v3 只把已成功完成 `AUTH` 握手的 Host 视为 v3 对端；如果 `AUTH` 被拒绝、连接关闭或收到错误，必须报告认证/版本错误并停止重试，不得进入 `CONFIG` 解析。
- **旧客户端（v1/v2）：** V1 正式产品不再提供兼容路径；Host 纯协议层严格按 v3 解析 `HELLO` 与 `CONFIG`，`version != 3` 返回 `UNSUPPORTED_VERSION`，无未认证调试/降级通道。
- **旧 Host：** 历史旧 Host 不认识 `AUTH` 类型，收到 `AUTH` 会报未知类型并断开（或直接关闭连接）。Android v3 必须把这种情况视为“Host 不支持 v3/V1”，显示明确错误，**不得**尝试用 v1/v2 布局继续解析。Android `Connection.kt` 自审计 E.2（`355a32c`）起对全部入站消息（首条与稳态 `CONFIG`/`FRAME`/`CURSOR`/`PONG`/`BYE`/`ERROR`）统一走严格 `parseHostMessage` 与严格分帧（`readFrameStrict`），`CONFIG` 按 V3 布局校验（`HELLO.version = 3`，Host 仅 V3）；畸形消息终结连接且不重连。

### 3.2 版本号位置

- 协议版本在 `HELLO` 载荷的 `version` 字段（u16）中声明；V1 的 Android 客户端固定发送 `version = 3`。
- `CONFIG` 的布局按 §3.1 的协商结果决定；V1 不改变 v3 `CONFIG` 字段布局。

---

## 4. 消息类型总表

方向简写：`A→H` = Android 客户端 → Mac Host；`H→A` = Mac Host → Android 客户端。

| Type | 名称 | 方向 | 状态 | 说明 |
|---|---|---|---|---|
| `0x01` | `HELLO` | A→H | 【已实现】 | 设备信息与协议版本 |
| `0x02` | `RESIZE` | A→H | 【已实现】 | 手机窗口/旋转后的新尺寸 |
| `0x03` | `TOUCH` | A→H | 【已实现】 | 归一化原始触摸事件 |
| `0x04` | `KEYFRAME_REQUEST` | A→H | 【已实现】 | 请求立即生成关键帧 |
| `0x05` | `PING` | A→H | 【已实现】 | 心跳 / RTT 测量 |
| `0x06` | `AUTH` | A→H | 【V1 目标】 | 每会话随机 Token 认证（**V1 必须**） |
| `0x07` | `ERROR` | A→H | 【V1 目标】 | 手机端错误反馈（如解码失败） |
| `0x81` | `CONFIG` | H→A | 【已实现】 | 流配置与参数集 |
| `0x82` | `FRAME` | H→A | 【已实现】 | 视频访问单元 |
| `0x83` | `ERROR` | H→A | 【V1 目标】 | Host 错误反馈（认证/协议/编码/采集等） |
| `0x85` | `PONG` | H→A | 【已实现】 | `PING` 回显 |
| `0x86` | `BYE` | H→A | 【已实现】 | Host 主动结束会话（单向） |
| `0x87` | `CURSOR` | H→A | 【已实现】 | v2+ 能力位开启时的独立光标状态 |
| — | `STYLUS` | A→H | 延后 V2 | 手写笔（M7） |
| — | `QUALITY` | 双向 | 延后 V1.5/M6 | 动态质量反馈/调整 |

说明：

- `CURSOR` 及 `capabilities bit0` 是相对早期 SPEC 的合理演进（A 类），予以保留并正式纳入 V1 协议；未声明能力位的客户端由 Host 将光标合成进视频（`showsCursor = true`）。
- `AUTH` 与 `ERROR` 的数值编号是本文件为 V1 预留的编号；实现时不得改变已分配的编号。`STYLUS`、`QUALITY` 在 V1 中未分配编号，收到未知类型一律按协议错误拒绝。
- `BYE` 当前为 Host→Android 单向：Host 关闭/出错时发送；Android 主动断开表现为关闭 TCP 连接（不发送 `BYE`）。V1 保持当前单向语义，不要求双向 `BYE`。

---

## 5. 消息定义

### 5.1 `HELLO`（`0x01`，A→H）【纯协议层 v3 严格校验已实现；v1/v2 已按 Q1 正式取消】

```text
u16 version        协议版本；V1 客户端发送 3
u16 width          设备显示像素宽度（当前窗口/面板方向下的宽度）
u16 height         设备显示像素高度
u16 dpi            屏幕像素密度
u8  maxFps         设备最大刷新率（fps）
u8  codecMask      硬件解码器支持位：bit0 = H.264，bit1 = HEVC
u8  capabilities   能力位：bit0 = 独立光标覆盖层（CURSOR）
```

- 载荷长度：**v3 精确 11 字节**；v2 历史路径为 11 字节（含 `capabilities`）；v1 历史路径为 10 字节（无 `capabilities`，Host 视为 0）。
- 字段语义与约束（V1 严格校验目标见 §7）：`width/height ∈ 64...8192`，`dpi ∈ 72...1000`，`maxFps ∈ 1...240`，`codecMask ∈ {0x01, 0x02, 0x03}`（至少声明一种硬件解码能力，未知位为 0），`capabilities` 仅允许 `bit0`（其余位为 0）。
- V1 能力范围：`HELLO` 只上报像素尺寸、DPI、最大帧率、硬件解码 codec 掩码与光标能力位。完整的解码 profile/level 能力库、设备型号/Android 版本等字段延后到 V1.5/M6；V1 通过目标分辨率/基础编码能力校验与运行时失败反馈（`ERROR` + H.264 回退）处理设备差异（见 `docs/ARCHITECTURE.md` §8）。
- **实现状态（`355a32c`）**：`Protocol.swift` / `Protocol.kt` 已按 v3 严格解析 `HELLO`（精确 11 字节、全字段范围、拒绝尾随字节，`version != 3` 返回 `UNSUPPORTED_VERSION`）；CONFIG 仅按 v3 布局解析。Host `Server.swift` 已通过 `parseIncoming` 接入严格校验；Android `Connection.kt` 全部入站消息（首条与稳态）经 `parseHostMessage` 与 `readFrameStrict` 严格校验，畸形消息终结连接不重连。

### 5.2 `AUTH`（`0x06`，A→H）【三端源码已实现（M5-007B/C/D）；真机场景 A–H 验收待 M5-007D】

```text
u8  method         认证方式；V1 仅定义 1 = per-session bearer token
u16 tokenLength    Token 字节数；method=1 时必须为 32
u8  token[32]      Token 原始字节（不得为可打印日志而编码进协议）
```

- 载荷长度：method=1 时精确为 `1 + 2 + 32 = 35` 字节。
- 规则：
  1. Android 建立 TCP 连接后**必须首先发送 `AUTH`**，之后才允许发送任何其他消息。
  2. Host 从 TCP `accept` 成功起计时，**5 秒内**必须收到合法 `AUTH`；超时发送 `ERROR(0x0003 AUTH_TIMEOUT)` 并关闭连接。认证阶段使用 5 秒 AUTH 超时；认证成功后的连接读超时沿用 §6.3 的 3 秒。**M5-007A 决策（已落地于 M5-007B/C/D 源码；Q2/Q3 仍待人工决策/真机证据）：认证超时与认证完成前连接关闭均不计入 Token 失败次数，且 `failureCount` 跨连接单调不重置；合法格式的错 Token 在读取解析瞬间即计次，因此不得通过反复超时或断开绕过 3 次失败限制。** 交错场景须按此判定：2 次合法格式错 Token（`failureCount=2`）→ 任意次 AUTH 超时/认证前断开（仍为 2）→ 第 3 次合法格式错 Token（`failureCount=3`，Token 作废）→ 后续正确 Token 亦以 `AUTH_FAILED` 拒绝（对应 T-08）。详见 `docs/M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md` §4、§9。
  3. Host 使用常数时间比较校验 token；`AUTH` 成功前**不得**创建/修改虚拟显示器、启动采集或编码、接受 `TOUCH`/`RESIZE`/`HELLO` 等任何有副作用的操作。**认证失败不得触发旧协议降级或任何绕过认证的路径。**
  4. **失败计数：** 每个 Token 最多允许 **3 次认证尝试**（至多 3 次认证失败）。Host 对已处于 `Delivered`/`Authenticating` 的 Token 比较一个格式合法的 `AUTH`（`method=1`、`tokenLength=32`）且 token 不匹配时，计 1 次认证失败。认证失败后 Host 发送 `ERROR(0x0002 AUTH_FAILED)` 并关闭**当前 TCP 连接**，但**不立即使 Token 失效**；失败次数由 Host 在内存中跨 TCP 连接累计，重新连接不会清零。第 **3 次**认证失败后 Token **立即作废（Invalidated）**，后续即使发送正确 Token 也以 `AUTH_FAILED` 拒绝（不再计入失败次数，状态保持 `Invalidated`），必须由 GUI 生成新 Token。畸形 `AUTH` 按协议错误（`MALFORMED_MESSAGE`）拒绝，不计入失败次数。
  5. **并发认证与认证槽后续行为：** 同一个 Token 同一时间只允许一个尚未完成认证的 TCP 连接（唯一认证槽）。已有连接 A 处于 `Authenticating` 时，Host 必须拒绝其他并发认证连接（可直接拒绝认证期间到达的新连接，无需等待其发送 `AUTH`）：发送 `ERROR(0x0004 AUTH_IN_PROGRESS)` 并关闭，**不计入该 Token 的失败次数**，不改变 Token 状态，也不影响 A 继续认证；`AUTH_IN_PROGRESS` 全程不计失败次数。认证槽结果决定后续连接行为：① **A 认证成功** → Token 转为 `Authenticated` 并消费、绑定 A，此后所有其他连接（含并发在途）一律以 `ERROR(0x0002 AUTH_FAILED)` 拒绝并关闭，**不再返回 `AUTH_IN_PROGRESS`**，不影响 A；② **A 5 秒超时或认证完成前断开** → 释放认证槽、Token 退回 `Delivered`（失败计数不重置），后续连接才允许重新竞争唯一认证槽。并发拒绝不得被用来绕过 3 次失败限制（被拒绝的连接不获得认证尝试）。
  6. **认证成功与消费：** `AUTH` 校验成功后 Token 立即标记为已消费（`Authenticated`）并绑定到该成功的 TCP 连接；其他 TCP 连接不得再次使用同一 Token（以 `AUTH_FAILED` 拒绝并关闭该连接，不改变 Token 状态，也不影响已绑定连接）。认证成功后的连接正常断开、Host 停止、GUI 停止或会话结束时，Token 立即失效（`Invalidated`），后续重连必须由 GUI 生成并安全下发新 Token。**认证失败导致 TCP 关闭与认证成功后的连接断开是两种情况：前者在未达到 3 次前不使 Token 失效，后者立即使已消费的 Token 失效。**
  7. **生成与交付：** Token 为 GUI 生成的 32 字节（256 bit）随机凭据，采用 CSPRNG；这里“会话”指单个 Token 从生成到失效的生命周期，GUI 一次投屏会话中的每次（重）连接都必须生成新 Token，同一时刻至多一个有效 Token；GUI 生成新 Token 时旧 Token 立即失效。仅当 Host 已载入 Token 且 Android 已明确确认读取/取得该 Token 后才进入 `Delivered`；`adb push` 成功不等于 Android 已读取。Android 在确认取得 Token 前不得发起认证连接。
  8. **Android 断线重连：** Android 检测到已建立的 TCP 连接断开或收到认证失败后，立即停止使用旧 Token（不得用旧 Token 自动重试），进入 `Reconnecting` 状态等待 GUI 下发新 Token。GUI 生成新的随机 Token 并按安全方式交付，收到 Android 明确的读取确认后才允许 Android 发起新的 TCP 连接；新连接必须重新执行 `AUTH`。交付或重新连接超时后 Android 进入 `Error` 并显示明确错误。**M5-007A 决策（已落地于 M5-007B/C/D 源码；Q2/Q3 仍待人工决策/真机证据）：交付超时 10 秒；GUI→Host 经继承 stdin 管道，GUI→Android 经 0600 临时文件 + `adb push` 到应用专属外部目录，Android 读删后写非敏感 `sessionID` ack，GUI 校验 ack 后向 Host 发 `DELIVERED` 控制行**；详见 `docs/M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md` §5。等待新 Token 期间不得发起 TCP 连接；持有新 Token 后可使用现有 1 秒重连节奏发起新的认证连接。不得复用已经消费或失效的 Token。
  9. **Token 有效期：** **M5-007A 决策（已落地于 M5-007B/C/D 源码；Q2/Q3 仍待人工决策/真机证据）：增加绝对 TTL 30 秒**，从 `Created`（GUI 生成 / Host 载入）起算，仅约束未消费状态（`Created/Delivered/Authenticating`），`Authenticated` 后立即停止计时；到期即 `Invalidated` 并输出 `AUTH_TOKEN_EXPIRED`。该 TTL 不改变线格式、不缩短已认证连接的 10 秒虚拟显示器宽限；详见 `docs/M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md` §4 决策 5。
  10. Token 不得写入普通日志、错误消息（`ERROR` 的文本不得回显 token）、`ps` 可见的普通命令行参数、不受限制的环境变量或持久化配置。
- Token 的安全传递方式、读取确认与引导流程见 `docs/ARCHITECTURE.md` §6.3；此处只规定线上格式与生命周期规则。
- 不要求 `AUTH` 的独立成功 ACK：认证成功后 Android 直接发送 `HELLO`；Host 若拒绝则发 `ERROR` 并关闭。
- **命名澄清（`AUTH_OK` 非网络消息）：** 本协议没有 `AUTH_OK` 消息类型，也不存在对应 Type 编号或 TCP 载荷。`AUTH_OK` 仅是 Mac Host 通过 stdout 输出的 token-free 内部状态行，供 GUI 内部状态协调（认证成功里程碑）；会话真正在线（收到 `HELLO` 且流启动成功）由 Host 另一条 stdout 内部状态行 `SESSION_ONLINE` 通知 GUI，GUI 仅在此时设置 `phase = .running`。二者均不写入 TCP、Android 不解析，不增加协议消息类型、错误码或改变 5 字节头。详见 `docs/M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md` §2.1、§3.2。

#### 5.2.1 Token 状态及其转换（【V1 目标】）

| 状态 | 含义 | 允许的转换 |
|---|---|---|
| `Created` | GUI 已在内存中生成 32 字节随机 Token，尚未完成交付 | 安全交付并经 Host/Android 确认 → `Delivered`；生成新 Token 或会话终止 → `Invalidated` |
| `Delivered` | Host 已载入且 Android 已明确确认读取/取得 Token，可供唯一认证连接使用 | 分配唯一认证连接 → `Authenticating`；被新 Token 替换/会话终止/Host 停止 → `Invalidated` |
| `Authenticating` | 该 Token 正被唯一一个 TCP 连接用于认证（≤ 5 秒） | 校验成功 → `Authenticated`；失败且累计失败 < 3 → `Delivered`（保留失败计数、关闭该 TCP）；第 3 次失败 → `Invalidated`；超时/未完成认证即断开 → `Delivered`（不计入失败次数、计数不重置，M5-007A §4）；被新 Token 替换/会话终止 → `Invalidated` |
| `Authenticated` | Token 已消费并绑定到认证成功的 TCP 连接，不可被其他连接复用 | 连接断开/Host 停止/GUI 停止/会话结束/GUI 生成新 Token → `Invalidated` |
| `Invalidated` | Token 已失效（终态），任何 `AUTH` 均以 `AUTH_FAILED` 拒绝 | 无（只能由 GUI 生成新 Token） |

```text
Created ──交付并确认──> Delivered ──唯一认证连接──> Authenticating
                           ▲                          │  ├─成功→ Authenticated ──断开/停止/结束──> Invalidated
                           │                          │  ├─失败且计数<3（关闭TCP，保留计数）───────┘
                           └──────────────────────────┘  └─第3次失败──────────────────────────────> Invalidated
Delivered / Authenticating ──超时或认证完成前断开──> Delivered（不计入失败次数、计数不重置；实际通常由新 Token 替换）
Delivered / Authenticating / Created ──GUI 生成新 Token / 会话终止 / Host 停止──> Invalidated
Authenticated ──连接断开 / Host 停止 / GUI 停止 / 会话结束 / GUI 生成新 Token──> Invalidated
主连接认证中：并发连接 ──拒绝（ERROR AUTH_IN_PROGRESS + 关闭）──> Token 状态与失败计数不变
主连接认证成功：后续连接 ──拒绝（ERROR AUTH_FAILED + 关闭）──────> Token 保持 Authenticated 并绑定主连接
主连接超时/认证前断开 ──> 释放认证槽，Token 退回 Delivered（计数不重置），后续连接重新竞争
```

- 状态与失败计数仅保存在 GUI/Host 内存中，不持久化；`Invalidated` 后记录可丢弃。
- Token 绝对 TTL（30 秒）、交付超时（10 秒）、认证超时/认证完成前断开是否计次（均不计入，但计数不重置）以及安全交付确认机制，已由 `docs/M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md` 冻结并由 M5-007B/C/D 落地；上述线格式与已确认规则不变。

### 5.3 `CONFIG`（`0x81`，H→A）【v3 布局已实现；V1 正式基线仅 v3】

v3 布局（V1 正式基线）：

```text
u8  codec            1 = H.264，2 = HEVC
u16 width            编码/流像素宽度
u16 height           编码/流像素高度
u8  fps              流帧率（1...240）
u16 displayWidthPt   虚拟显示器点宽度（0 = 未知）
u16 displayHeightPt  虚拟显示器点高度（0 = 未知）
u8  parameterSets... Annex B 参数集（VPS/SPS/PPS 或 SPS/PPS），长度 ≥ 1
```

- 载荷长度：`10 + parameterSets.count` 字节（最小 11 字节）。
- 历史布局（仅 Host 旧客户端 best-effort 路径使用，Android v3 不解析）：v1 无 `fps` 和两个 `pt` 字段（6 字节固定头 + 参数集）；v2 有 `fps` 无两个 `pt` 字段（7 字节固定头 + 参数集）。当前 Android 仅在连接 v3 Host 时按 v3 解析是正确路径；按本地常量解析旧 Host 的缺陷随 V1 认证/协商一并修复。
- `displayWidthPt/displayHeightPt` 是虚拟显示器的点尺寸（`CGDisplayBounds`），手机端只用于光标覆盖层按桌面比例渲染；未知时为 0，手机端回退到固定 14×21 dp。
- 发送语义：Host 在编码器输出关键帧且参数集与上次不同时生成 `CONFIG`，且 `CONFIG` 在同一串行写队列中排在依赖它的 `FRAME` 之前。`CONFIG` 没有通用 ACK；但 **Android 解码器 `configure()` 失败必须通过 `ERROR(0x0020 DECODER_CONFIGURE_FAILED)` 反馈 Host**，Host 据此尝试 H.264 或明确终止并通知用户（见 §5.11、`docs/ARCHITECTURE.md` §8）。不得静默黑屏。

### 5.4 `FRAME`（`0x82`，H→A）【已实现；V1 正式基线维持最小模型】

```text
u8  keyframe         1 = 关键帧，0 = 非关键帧（仅允许 0 或 1）
u64 ptsMicros        呈现时间戳（微秒，Host 单调时钟）
u8  accessUnit...    Annex B 访问单元，长度 ≥ 1
```

- 载荷长度：`9 + accessUnit.count`（最小 10 字节）。
- codec 由当前生效的 `CONFIG` 确定；V1 不携带逐帧 codec ID 与 sequence number。M0-003 已正式接受该最小模型并更新 SPEC §7.4。
- 参数集必须在依赖它的帧之前通过 `CONFIG` 送达；TCP 有序性保证顺序。
- 最大访问单元：受整条消息 16 MiB 上限约束。

### 5.5 `TOUCH`（`0x03`，A→H）【已实现；V1 目标：严格校验】

```text
u8  action           0 = down，1 = move，2 = up，3 = cancel
u8  pointerId        指针 ID（当前客户端取 e.getPointerId(0)）
u8  pointerCount     当前仍在屏幕上的手指数（1...10）
u16 x                归一化 X，0...65535（相对视频/视图宽度）
u16 y                归一化 Y，0...65535（相对视频/视图高度）
```

- 载荷长度：精确 7 字节。
- 多指时 Android 发送当前仍按下手指的中点坐标（用于双指滚动）；手势识别（单击/双击/长按右击/拖动/双指滚动）在 **Host `InputInjector`** 完成，不在 Android 端识别。
- V1 不包含 timestamp 与 display dimensions 字段；如未来需要延迟统计，再以兼容升级方式评估。坐标映射由 Host 使用当前虚拟显示器 bounds 与视频矩形完成（HiDPI/旋转/letterbox 由 Host 与手机各自按 CONFIG/视频矩形处理）。

### 5.6 `RESIZE`（`0x02`，A→H）【已实现；V1 目标：严格校验】

```text
u16 width     新像素宽度（64...8192）
u16 height    新像素高度（64...8192）
u16 dpi       新 DPI（72...1000）
```

- 载荷长度：精确 6 字节。
- Android 在旋转/折叠/窗口尺寸变化后防抖 300 ms 发送；Host 重建虚拟显示器与流并发送新 `CONFIG`。

### 5.7 `KEYFRAME_REQUEST`（`0x04`，A→H）【已实现】

- 载荷长度：精确 0 字节。
- 仅在流已建立（收到 `CONFIG` 后）允许；Android 解码器重置/队列溢出/错误重建后请求立即生成关键帧。

### 5.8 `PING`（`0x05`，A→H）与 `PONG`（`0x85`，H→A）【已实现】

```text
PING: u64 monotonicMicros    Android 单调时钟微秒值（载荷精确 8 字节）
PONG: u64 echoed             Host 原样回显（载荷精确 8 字节）
```

- Android 连接后每 1 秒发送一次 `PING`；`PONG` 仅用于 socket RTT 观测，不代表端到端显示延迟。V1 目标：`PING` 仅在 `AUTH` 成功后允许（认证前发送按协议错误拒绝）。

### 5.9 `CURSOR`（`0x87`，H→A）【已实现】

```text
u8  visible       1 = 显示光标，0 = 隐藏
u8  shape         0 = 深色箭头（浅色内容背景），1 = 浅色箭头（深色内容背景）
u16 x             归一化 X，0...65535（按虚拟显示器边界）
u16 y             归一化 Y，0...65535
```

- 载荷长度：精确 6 字节。
- 仅在 Host 收到 `HELLO.version >= 2` 且 `capabilities bit0 = 1` 时发送；否则 Host 将光标合成进视频。`visible/shape` 仅允许 0/1。

### 5.10 `BYE`（`0x86`，H→A）【已实现】

- 载荷长度：精确 0 字节。
- Host 在正常关闭（SIGINT/SIGTERM/停止投屏）、或需要终止会话时发送，然后停流并清理；Android 收到后关闭连接并进入 `Reconnecting`/`Error` 状态，取得新的每会话 Token 前不得复用旧凭据重连（见 §5.2、V1 目标）。Android 主动结束不发送 `BYE`，由 TCP 关闭表达。

### 5.11 `ERROR`（`0x07` A→H / `0x83` H→A）【编解码与认证/协议错误路径已实现；解码/编码器反馈待 M5-009】

```text
u16 code           错误码（见下表）
u16 messageLength  UTF-8 文本长度，0...512
u8  message...     UTF-8 诊断文本（可为空）；不得包含 token 或敏感屏幕内容
```

- 载荷长度：`4 + messageLength`，总载荷不超过 516 字节。
- V1 错误码（预留；实现任务可增加新码但不得改变已有含义）：

| 错误码 | 名称 | 方向 | 触发场景 |
|---|---|---|---|
| `0x0001` | `AUTH_REQUIRED` | H→A | 认证成功前收到 `AUTH` 以外的消息 |
| `0x0002` | `AUTH_FAILED` | H→A | Token 不匹配、已作废（`Invalidated`）或已被消费后再次尝试使用 |
| `0x0003` | `AUTH_TIMEOUT` | H→A | 连接后 5 秒内未完成认证 |
| `0x0004` | `AUTH_IN_PROGRESS` | H→A | 同一 Token 已有未完成认证的连接，拒绝并发认证（不计入失败次数） |
| `0x0010` | `UNSUPPORTED_VERSION` | H→A | `HELLO.version` 不受支持 |
| `0x0011` | `MALFORMED_MESSAGE` | 双向 | 长度、字段范围、尾随字节、未知类型等不合法 |
| `0x0012` | `UNEXPECTED_MESSAGE` | H→A | 消息顺序/状态不允许（如未认证的 `TOUCH`） |
| `0x0013` | `MESSAGE_TOO_LARGE` | 双向 | `Length > 16 MiB` |
| `0x0020` | `DECODER_CONFIGURE_FAILED` | A→H | MediaCodec 配置失败（含低延迟与标准模式均失败） |
| `0x0021` | `DECODER_RUNTIME_FAILED` | A→H | 运行中解码器错误且本地重建仍失败/超过重试上限 |
| `0x0030` | `ENCODER_INIT_FAILED` | H→A | VideoToolbox 编码器创建失败（含 H.264 回退仍失败） |
| `0x0031` | `ENCODER_RUNTIME_FAILED` | H→A | 运行中编码失败且重建/回退失败 |
| `0x0040` | `CAPTURE_FAILED` | H→A | ScreenCaptureKit 停止/重建失败 |
| `0x0041` | `DISPLAY_TERMINATED` | H→A | 虚拟显示器被系统终止且无法恢复 |
| `0x0050` | `INTERNAL_ERROR` | 双向 | 未归类的内部失败 |

- 发送语义：协议/认证失败时 Host 可在发送 `ERROR` 后关闭连接；解码失败时 Android 发送 `ERROR` 后等待 Host 切换 H.264（重建新流并重发 `CONFIG`）或收到 Host 终止；Host 决定终止时发送 `ERROR` + `BYE` 并关闭连接，同时通知 GUI 显示明确错误。任何一方都不得无限循环重试或静默黑屏（具体重试上限见 `docs/ARCHITECTURE.md` §7.2、§8）。
- 不要求通用 ACK；`ERROR` 只用于失败/拒绝反馈。

---

## 6. 会话与握手顺序

### 6.1 V1 目标顺序（含安全握手）

```text
[GUI] 选择设备 → 生成每会话随机 token → 安全下发给 Host 与 Android（Android 确认取得后为 Delivered）
Android                      TCP 连接                      Host
   │─────────────────────────── connect ─────────────────────>│
   │  (5 s 内) AUTH(0x06)                                      │
   │──────────────────────────────────────────────────────────>│  校验 token（常数时间）
   │                                                           │  成功：Token 消费（Authenticated）并绑定连接
   │                                                           │  失败：ERROR(AUTH_FAILED) + 关闭当前连接；
   │                                                           │        <3 次保留 Token 与累计失败次数，第 3 次作废
   │  HELLO(0x01, version=3)                                   │
   │──────────────────────────────────────────────────────────>│  严格校验；创建/复用虚拟显示器
   │                                                           │  启动采集 + 编码器（HEVC 优先）
   │  PING(0x05) 每秒（认证后任意阶段允许）                    │
   │──────────────────────────────────────────────────────────>│
   │                        CONFIG(0x81, v3)                   │
   │<──────────────────────────────────────────────────────────│
   │  configure 成功 → 进入渲染；失败 → ERROR(DECODER_CONFIGURE_FAILED) → Host 回退 H.264 或终止
   │                        FRAME(0x82)...                    │
   │<──────────────────────────────────────────────────────────│
   │  TOUCH / RESIZE / KEYFRAME_REQUEST                        │
   │──────────────────────────────────────────────────────────>│
   │  CURSOR(0x87)（若 capabilities bit0 且 v2+）              │
   │<──────────────────────────────────────────────────────────│
   │  ERROR(0x07)（解码 configure/运行失败时）                 │
   │──────────────────────────────────────────────────────────>│
   │                        BYE(0x86) / ERROR                  │
   │<──────────────────────────────────────────────────────────│  关闭连接、停流、清理；已认证 Token 失效（Invalidated）
```

> 上图中 `AUTH` 之后 TCP 上直接是 `HELLO`，**没有 `AUTH_OK` 网络消息**；Host stdout 的 `AUTH_OK` 与 `SESSION_ONLINE` 仅为 GUI 内部状态行，不属于本协议（见 §5.2 命名澄清）。

### 6.2 状态与允许消息矩阵（【V1 目标】）

| 连接状态 | 允许收到的 Android→Host 消息 | 说明 |
|---|---|---|
| 已接受、未认证（≤ 5 s） | `AUTH` | 其他任何消息 → `ERROR(AUTH_REQUIRED)` 并断开；超时 → `ERROR(AUTH_TIMEOUT)` 并断开 |
| 已认证、未 `HELLO` | `HELLO`、`PING` | 重复 `AUTH` → 拒绝；`TOUCH`/`RESIZE`/`KEYFRAME_REQUEST` → `ERROR(UNEXPECTED_MESSAGE)` |
| 已 `HELLO`、流未启动（建屏中） | `PING`、`RESIZE` | `TOUCH` 在显示器尚不可用时忽略或拒绝（V1 目标：拒绝并报告）；收到 Host `CONFIG` 后进入流状态 |
| 流已启动（收到 `CONFIG`） | `PING`、`RESIZE`、`TOUCH`、`KEYFRAME_REQUEST`、`ERROR` | 任意新 `HELLO` 视为协议错误 |
| 关闭中 / 已关闭 | 不再处理；丢弃/关闭 | 清理连接资源与回调；Token 是否失效按 §5.2（认证失败后关闭当前连接在累计 < 3 次时不作废 Token；认证成功后断开/停止/结束才立即失效） |

- 当前连接层实现（`355a32c`）：Host `Server.swift` + `AuthGate.swift` 已强制 AUTH 并通过 `parseIncoming` 执行严格校验，认证前不进入 `Session`（不会接受 `TOUCH`/`RESIZE`）；认证后由连接级状态机 `awaitingHello → awaitingConfig → streaming` 按上表强制顺序：未 HELLO 时只允许 `HELLO`/`PING`，未收到 `CONFIG` 时 `TOUCH`/`KEYFRAME_REQUEST` 回 `ERROR(UNEXPECTED_MESSAGE 0x0012)`，收到 `CONFIG` 后（`send` 检测 `0x81`）进入 `streaming`，重复 `HELLO` 回 `0x0012`；改变尺寸的 `RESIZE` 使流回到 `awaitingConfig` 等待下一帧 `CONFIG`，同尺寸 `RESIZE` 为空操作；违规时先刷出 `ERROR` 帧再关闭连接。Android `Connection.kt` 已 AUTH 首发，自审计 E.2（`355a32c`）起全部入站消息（首条与稳态）统一经严格 `parseHostMessage` 与 `readFrameStrict` 校验（`CONFIG` 按 V3 固定布局），畸形消息终结连接且不重连；发送 `RESIZE` 时清除 `streamStarted` 并在下一 `CONFIG` 到达前不发送 `TOUCH`。上表顺序矩阵已在连接层落地并于 2026-12-31 OPD2413 验收轮实测通过；T-12/T-23/T-24 的 GUI 交互侧仅由 GUI 单测覆盖。

### 6.3 超时与保活（现状与目标）

- Host 接收超时：**3 秒**（`SO_RCVTIMEO`）；超时视为链路失效并断开（保留现有实现）。
- Android 读取超时：**收到 `CONFIG` 前 30 秒**（容忍建屏等待），**收到 `CONFIG` 后收紧到 3 秒**（保留现有实现）。
- Android 重连间隔 1 秒（保留现有实现；接入 V1 认证后，Android 断线或认证失败后停止使用旧 Token，进入 `Reconnecting` 等待 GUI 下发并经读取确认的新 Token 后才重试，见 §5.2）。
- Host 断开后保留虚拟显示器 **10 秒** 宽限（`reconnectGraceSeconds`）；该宽限适用于**已认证 TCP 连接断开且设备仍在线的反向通道瞬断**。已认证连接断开使旧 Token 失效，Android 须等待 GUI 重新下发并确认取得新 Token 后才能重连，宽限期内未完成新 Token 交付与认证则到期销毁显示；重连后按既有 `ensureOnline` 处理（保留现有实现与宽限，接入 AUTH 后按 §5.2 协调）。物理 USB 拔插时 GUI 现有约 3 秒设备丢失检测即结束会话并销毁显示器，不等待该 10 秒宽限；两者适用范围与待决策问题见 `docs/M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md` §6-A、§10 Q2。
- `AUTH` 超时：连接接受后 5 秒（V1 新增目标）。

---

## 7. 严格校验要求（【V1 目标：纯协议层已实现，连接层待接入】）

V1 必须对每条入站消息实施以下校验；任一项不满足即视为非法消息：能判断连接仍可信时发送 `ERROR(MALFORMED_MESSAGE / UNEXPECTED_MESSAGE / MESSAGE_TOO_LARGE)` 后关闭，不能判断时直接关闭并清理。

1. **长度校验**：先读 5 字节头；`Length > 16 MiB` 立即拒绝且不分配；然后按消息类型校验**精确长度**或最小长度（见各消息定义与下表）；读取失败/EOF/超时按断开处理。
2. **类型校验**：仅接受 §4 中当前版本允许的 Type；未知类型（含 V1 未分配的 `STYLUS`/`QUALITY`）一律拒绝。
3. **字段范围校验**：见下表；`u16` 归一化坐标天然在 `0...65535`，但 `action/shape/visible/keyframe/keyframe 标志` 等枚举必须落在允许集合。
4. **尾随字节**：固定长度消息必须恰好等于规定长度；多余字节视为畸形（`MALFORMED_MESSAGE`），不得静默忽略。
5. **顺序校验**：按 §6.2 状态矩阵；认证成功前不得产生任何显示/采集/编码/输入副作用。
6. **输入参数校验**：`HELLO`/`RESIZE` 尺寸与 DPI、`TOUCH` 的 `action/pointerCount/pointerId`、`CURSOR`、`FRAME` 的 `keyframe` 等必须通过范围检查后才可进入显示/输入/解码路径。
7. **CONFIG 校验**：`codec ∈ {1,2}`；`width/height ∈ 64...8192`；`fps ∈ 1...240`；`pt` 字段 `0...8192`（0 允许）；参数集非空且为 Annex B 起始码开头；`parameterSets` 长度至少 1。按协商的 v3 布局解析；解析失败即拒绝。
8. **FRAME 校验**：`keyframe ∈ {0,1}`；载荷 ≥ 10 字节（至少 1 字节访问单元）；访问单元按 Annex B 传给解码器。
9. **向量化测试**：每条合法/非法边界必须有测试向量（见 `docs/PROTOCOL-TEST-VECTORS.md`）；实现任务必须补齐自动化测试。

### 7.1 固定/最小长度与字段范围速查（V1 目标）

| 消息 | 载荷长度（字节） | 关键字段约束 |
|---|---|---|
| `HELLO` v3 | 精确 11 | `version=3`；`w/h 64...8192`；`dpi 72...1000`；`maxFps 1...240`；`codecMask ∈ {1,2,3}`；`capabilities` 仅 bit0（`0x00`/`0x01`） |
| `AUTH` | 精确 35（method=1） | `method=1`；`tokenLength=32` |
| `RESIZE` | 精确 6 | `w/h 64...8192`；`dpi 72...1000` |
| `TOUCH` | 精确 7 | `action ∈ {0,1,2,3}`；`pointerId 0...31`；`pointerCount 1...10` |
| `KEYFRAME_REQUEST` | 精确 0 | — |
| `PING` | 精确 8 | 任意 `u64` |
| `CONFIG` v3 | `10 + N`，N ≥ 1 | `codec ∈ {1,2}`；`w/h 64...8192`；`fps 1...240`；`pt 0...8192`；参数集 Annex B 非空 |
| `FRAME` | `9 + N`，N ≥ 1 | `keyframe ∈ {0,1}`；Annex B 访问单元 |
| `PONG` | 精确 8 | 原样回显 |
| `BYE` | 精确 0 | — |
| `CURSOR` | 精确 6 | `visible ∈ {0,1}`；`shape ∈ {0,1}` |
| `ERROR` | `4 + M`，M ≤ 512 | `code` 为已定义错误码；UTF-8 文本；不含 token/敏感内容 |

> 以上范围数值（如 `64...8192`、`5 s`、`3 次`、`512` 字节）是本规范为 V1 定义的具体边界；实现任务若需调整，必须先更新本文件与测试向量，不得静默偏离。

---

## 8. 错误反馈与终止语义（【V1 目标】）

- **协议/认证错误**：接收方发送 `ERROR`（若连接仍可写）后关闭 TCP；Host 停止当前流/清理会话状态；GUI 与 Android 都必须呈现明确失败，不允许停留在“已连接”假象。
- **解码器配置失败**：Android 在 `CONFIG` 到达后 `MediaCodec.configure()`（低延迟与标准模式）均失败时，发送 `ERROR(DECODER_CONFIGURE_FAILED)`；Host 若当前为 HEVC 且手机支持 H.264，则以 H.264 重建流并重发 `CONFIG`，否则发送 `ERROR(INTERNAL_ERROR/ENCODER_INIT_FAILED)` + `BYE` 终止并通知 GUI。完整重试策略见 `docs/ARCHITECTURE.md` §8。
- **解码器运行失败**：Android 本地用同一配置重建一次；仍失败则发送 `ERROR(DECODER_RUNTIME_FAILED)`，由 Host 按上一条决定 H.264 回退/终止。
- **编码器/采集/显示器失败**：Host 按 `docs/ARCHITECTURE.md` §8.2 的状态机处理；无法恢复时发送对应 `ERROR` + `BYE` 并通知 GUI。
- **正常关闭**：Host 发送 `BYE` 后清理；Android 关闭连接。Android 退出/关闭 socket 不发送 `BYE`。

---

## 9. 安全说明（摘要）

- USB 场景下 Host 仅绑定 `127.0.0.1`，`adb reverse` 将端口转发到手机回环；ADB 授权只保证设备被允许调试，**不等于**连接到端口的应用/进程身份可信。因此 V1 要求每会话随机 token + `AUTH`，认证成功前无任何副作用（详见 §5.2）。
- Token 不写入普通日志、不进入普通命令行参数、不持久化；具体引导与传递流程见 `docs/ARCHITECTURE.md` §6.3。
- USB token 认证与未来 Wi-Fi 的配对、加密、会话过期不是同一机制；Wi-Fi 安全方案在 M6/V1.5 独立设计，不能把 USB 方案直接套用到局域网。

---

## 10. 与传输解耦的边界

- V1 不新增通用 `Transport` 抽象（M0-003 决策，M6/V1.5 再评估）；但协议编解码与会话逻辑不得依赖 ADB 具体行为（例如不得在协议层调用 adb、不得假设设备序列号）。
- 当前 `Server.swift` 同时负责 TCP socket、分帧、读写队列与统计，`Connection.kt` 同时负责 socket、重连、分帧与分发；V1 修复认证/状态机/有界队列时可在不改变线格式的前提下自然划清连接边界，为 M6 复用协议与视频/输入业务逻辑留出空间。
- 未来 Wi-Fi（M6）将新增发现、配对、认证、加密、质量反馈与自适应码率；`FRAME`/`CONFIG`/`TOUCH`/`CURSOR` 等业务载荷应可复用。

---

## 11. 当前实现与 V1 目标差异清单（Git `355a32c`，2026-12-31）

| 项目 | 当前实现 | V1 目标（本规范） | 处理任务（计划） |
|---|---|---|---|
| `AUTH` / `ERROR` 编解码与连接层认证 | **三端源码已实现**（35B AUTH / 4+M ERROR；Host `AuthGate` 强制认证与顺序状态机、GUI stdin 交付与 ACK、Android AUTH 首发与 retry-exhausted 通知；Token 生命周期/跨 TCP 失败计数/并发拒绝见 §5.2 / §5.2.1），自动化 348 用例通过 | 认证前无副作用；重连场景 C/D/E/F(Android 侧)/G、T-01/T-06/T-13–T-15/T-18/T-21/T-24(Android 侧)、O1–O11/T-16 与日志无明文 Token 扫描已于 2026-12-31 OPD2413 实测通过；T-12/T-23/T-24 GUI 交互侧与 10 分钟长稳待在 M5-010 前补充确认 | M5-007D 主体完成（`f5a934d`）；残余 GUI 交互项与 M5-010 汇总 |
| 严格校验与分帧 | **三端已实现**（§7 字段/长度/尾随字节校验、5 字节头与 16 MiB 分帧 + 自动化测试；Android 全部入站消息经严格 `parseHostMessage` + `readFrameStrict`，畸形稳态消息终结连接且不重连（审计 E.2，`355a32c`）；真机正常会话复验无拒收/断连） | §7 全量校验 + 测试向量在 Android 全部入站路径生效 | 审计 P2-6 已完成（`355a32c`） |
| CONFIG 布局协商 | Android `HELLO.version = 3`、Host 仅 V3，`CONFIG` 经 `parseHostMessage` 按 V3 固定布局与 Annex B 参数集校验；不支持版本/旧 Host 明确拒绝，不降级 | §3.1：按协商版本/布局；不支持明确拒绝 | 审计 P2-6 已完成（`355a32c`）；多版本协商不在 V1 范围 |
| 解码失败反馈 | configure 失败静默；onError 本地重建同一配置 | `ERROR` 反馈 + Host H.264 回退/终止（§8） | M5-009 |
| HEVC 运行时回退 | 创建失败直接 BYE；运行失败仅请求关键帧 | 有界重建并尝试 H.264（§8） | M5-009 |
| 编码器/采集/显示器失败 | 见 ARCHITECTURE §8.1，当前多处只记日志 | 检测→停流→清理→通知 GUI/Android；有界重试一次 | M5-008 |
| 控制消息写队列 | 审计 E.1 源码已修：高优先级控制 32 / 低优先级 16 有界 FIFO、CURSOR 单槽合并、FRAME 单槽、client fd `SO_SNDTIMEO=2s`、断线丢弃旧代际待写；真机高负载/背压待验 | 有界/合并，隔离慢客户端与阻塞写；真机验证写延迟与队列堆积 | 实机复核（E.1 源码已修） |
| CURSOR 重发与生命周期 | 审计 E.2 已修（`355a32c`）：手机 `KEYFRAME_REQUEST` 时 `CursorTracker.forceSend()` 重发静止光标；光标不可见时 `PopupWindow.dismiss()`、可见时 `showAtLocation`；OPD2413 真机验证（HOME 后窗口消失、回前台重发/重现） | 后台/旋转/Surface 重建后光标状态正确、窗口无残留 | 已完成（E.2，`355a32c`） |
| 虚拟屏刷新率与高刷 | 审计 E.2 已修（`355a32c`）：`CGVirtualDisplayMode.refreshRate` 跟随协商 fps，`set-mode` 保留刷新率、被拒回退 60 Hz 并记日志；OPD2413 60/90/120 Hz 全链路实测通过；**自动码率公式/上限未提高**（待全画幅运动吞吐实测） | 90/120 FPS 目标与高刷一致；在实测前不得盲目提高自动码率 | 已完成（E.2，`355a32c`）；全运动吞吐与码率决策归 M5-010 |
| 触控 MOVE 节流 | 审计 E.2 已修（`355a32c`）：8 ms 窗口内仅保留最新 MOVE，UP/CANCEL/指针切换前补发尾随 MOVE；短滑/长滑终点真机实测 7/7 精确到位 | 高采样率下不丢终点、轨迹平滑 | 已完成（E.2，`355a32c`） |
| 双端坐标归一化 | 审计 E.2 统一为四舍五入（round-half-up）并补双端向量测试（`normalizedU16` / `normalizeTouchCoordinate` / `displayPoint`）；bounds 单一来源 | 单一真源/一致取整 | 已完成（E.2，`355a32c`） |

> 计划任务编号对应 `DEVELOPMENT_PLAN.md` 的 M5-007D / M5-008 / M5-009 与 `docs/architecture/CURSOR_INPUT_FPS_AUDIT.md`。

---

## 12. 修订与单一真源

- 本文件是 JAndMac **线协议的唯一详细规范**；`SPEC.md §7` 保留需求级摘要并指向本文件；`README.md`、`docs/BUILDING.md` 中的协议段落仅为摘要，与本文冲突时以本文与 `SPEC.md` 为准。
- 任何协议格式/兼容性变更必须：先更新本文件与测试向量、记录 ADR、同步 `SPEC.md` 与两端实现；不得静默改变线上行为（`AGENTS.md` Rule 8）。
- 原 `35ae202` 代码注释中的 “Wire protocol v2” 漂移已在 M5-007B-02 修正为 v3；AUTH/ERROR 编解码、严格校验、分帧与测试向量已在 M5-007B/C/D 三端实现并通过 Swift XCTest / Android JUnit4 自动化测试（348 用例）；M5-007D 真机验收主体已于 2026-12-31 在 OPD2413 通过（`f5a934d`，GUI 轮询修复 `420fccd`），审计 E.2 修复（`355a32c`）已由自动化测试与 OPD2413 探针验证（60/90/120 Hz 刷新率、光标重发/dismiss、触控短滑终点、正常会话严格入站无拒收）；残余 GUI 交互项与长稳在 M5-010 前确认。
