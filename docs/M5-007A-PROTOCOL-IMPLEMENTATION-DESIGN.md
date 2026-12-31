# M5-007A：协议实现设计冻结（AUTH / Token / ERROR / 重连）

**状态：** 设计冻结（2026-12-30 设计快照）；其推荐实现决策已由 M5-007B/C/D 落地于 Git `main` `f77cced`，自动化测试通过，真机场景 A–H 验收仍待 M5-007D（Q2/Q3 仍待人工决策/实机证据）。本文件为设计阶段记录，本文第 1 节代码事实与【待 M5-007B/C 实现】标注保留为历史基线，**当前实现状态以 `docs/PROTOCOL.md`、`docs/ARCHITECTURE.md`、`docs/PROTOCOL-TEST-VECTORS.md` 与 `DEVELOPMENT_PLAN.md` 为准**。
**日期：** 2026-12-30
**文档基线：** Git `main` `cfd8cdde3009ae61efa27d29388ed39b3ad3fe87`（在 `b622b668` 基础上完成首次冻结，后续审核修订仅改文档）  
**依据：** `docs/adr/0001-v1-technical-baseline.md`、`docs/PROTOCOL.md`、`docs/ARCHITECTURE.md`、`docs/PROTOCOL-TEST-VECTORS.md`、`SPEC.md`、`DEVELOPMENT_PLAN.md`、`AGENTS.md`  
**设计阶段实测源码基线：** `35ae202` 导入并在 `b622b668` 仅同步文档；本文第 1 节列出该时点的实际代码事实，设计与代码不符处均标为【待 M5-007B/C 实现】（当前代码基线为 `f77cced`）
**审核修订记录：** ① 修正 T-08 交错超时/断开的失败计数预期；② 明确 `AUTH_OK` 仅为 Host stdout 内部状态行、非网络消息，并修正 T-01 时序；③ 区分 `AUTHENTICATED` 与 `SESSION_ONLINE`，GUI `.running` 仅在会话真正在线后设置；④ 补齐 `AUTH_IN_PROGRESS` 的后续连接行为；⑤ 明确物理 USB 拔插约 3s 设备丢失检测与 Host 10s 虚拟显示器宽限的适用范围，是否统一为 10s 列为 Q2 待决策；⑥ 修正 GUI `Delivered` 状态 `AUTH_IN_PROGRESS` 冲突并补齐 `AUTH_RETRY_EXHAUSTED` 内部通知闭环（复用 ADB ack 通道）；⑦ 统一 `AUTH_IN_PROGRESS` 计数定义（首次计入、3 次响应上限、2 次 1s 退避、第 3 次响应耗尽）并补齐 generation / attempt 生命周期与预算规则

---

## 1. 设计目标、边界与源码事实

### 1.1 目标与禁止事项

- 目标：在编码前冻结 GUI、macOS Host、Android 三端的 AUTH 状态机、Token 生命周期、安全交付与确认、失败计数/超时/TTL、断线重连时序、ERROR 处理、认证前副作用隔离与测试覆盖矩阵，可直接指导 Swift / Kotlin 实现。
- 范围：仅设计文档与必要的现有文档同步；**不修改 Swift/Kotlin/Java 源码、不实现 AUTH/ERROR、不改 5 字节消息头、不增加消息类型或错误码、不改构建配置/依赖/脚本、不创建 Git commit、不进入 M5-007B**。
- 线协议真源仍为 `docs/PROTOCOL.md`；本文是 M5-007 的**实现设计与决策记录**，不新增协议消息或改变已确认的 M0-003 / M0-004 决策。

### 1.2 执行前源码核查事实（与文档的差异）

| 模块 | 实际实现（`b622b668`） | 与 V1 目标的差异 |
|---|---|---|
| `host-mac/.../Protocol.swift` | `MsgType` 无 `AUTH`/`ERROR`；`parseIncoming` 无精确长度、字段范围、尾随字节、顺序校验；注释仍写 v2 | 需 M5-007B 补齐 |
| `host-mac/.../Server.swift` | `acceptLoop` 单客户端，第二个连接直接 `close(fd)`（无 ERROR）；`SO_RCVTIMEO=3s`；`readLoop` 解帧后直接 `delegate?.received`；写队列无界；`clientConnected()` 在 accept 时触发 | 需插入 AUTH 门、RejectOnly 第二连接处理、认证前 5s 超时、连接代际 |
| `host-mac/.../Session.swift` | `clientConnected` 取消 10s 移除定时器；`clientDisconnected` 停流并 10s 后销毁显示器；`received(.touch/.ping)` 在 `HELLO` 前即可执行；`hello` 直接建屏/开采集编码；`startStream` 权限不足时 `exit(1)` | 认证前副作用隔离、显式状态/失败传播（后者属 M5-008） |
| `host-mac/.../main.swift`、`Config.swift` | `jandmac run` 无 Token 输入；`--bind` 非 `127.0.0.1` 直接拒绝 | 需从继承管道读取 Token（非 argv/env） |
| `gui-mac/.../HostProcess.swift` | `process.standardInput = FileHandle.nullDevice`；stdout/stderr 行回调 + 写 `~/Library/Logs/JAndMac/host.log` | 需改为继承管道写入 Token/控制行；status 行解析复用 `onLine` |
| `gui-mac/.../AppState.swift`、`DeviceManager.swift` | `phase` 为 `idle/starting/running/stopping/failed`，带 `generation`；`start()` 顺序为权限探测→启动 Host→安装 APK→`adb reverse`→`am start -S -W --ei port`→`.running`；`applyScan` 中 `missingDeviceTicks >= 2`（1.5s×2≈3s）即 `stop()`；`cleanup` 为 `force-stop` + `reverse --remove` | 无 Token 生成/交付/确认；无 AUTH 状态；`.running` 当前不代表认证成功 |
| `client-android/.../Connection.kt` | 连接后立即发 `HELLO`；`soTimeout=30000`（CONFIG 前）/3000（CONFIG 后）；1s 重连；不解析 ERROR；`BYE` 视为 IOException | 需先发 `AUTH`、解析 `ERROR`、认证阶段 5s 超时、Token 持有/丢弃状态 |
| `client-android/.../MainActivity.kt` | `intent.getIntExtra("port", ...)`；`surfaceCreated` 启动连接；无状态 UI | 需 Token 读取与确认、最小连接状态显示（M5-008 UI 落地） |
| `client-android/.../Protocol.kt`、`VideoDecoder.kt` | 无 `AUTH`/`ERROR` 常量；CONFIG 按本地 `VERSION=3` 解析；`configure` 失败静默返回 | 需协商布局、ERROR 构造与反馈（解码失败属 M5-009） |

**重要结论：** 文档描述不等于现有代码。本设计把 AUTH 门放在 `Server` 与 `Session` 之间，GUI 沿用现有 `AppState` 阶段与 generation 机制，Android 沿用 `Connection` 单写线程与 1s 重连节奏，不新增 IPC 框架或 Transport 抽象。

---

## 2. 三端职责总览

| 端 | 职责 | 权威状态 |
|---|---|---|
| **GUI** (`JAndMac.app`) | 用 CSPRNG 生成 32 字节 Token 与 8 字节非敏感 `sessionID`；通过继承 stdin 管道交给 Host；通过 `adb push` 放入 Android 应用专属目录；轮询 Android 非敏感 ack 与 `AUTH_RETRY_EXHAUSTED` 内部通知（§3.5）；确认 ack 后向 Host 发 `DELIVERED` 并仅此时允许 Android 连接；解析 Host stdout 状态行；生成/替换/作废 Token；有界重发（每 `start()` 至多 1 次）；停止时清理全部资源 | `AppPhase` + `GuiAuthState`（内存，随 generation 失效） |
| **macOS Host** (`jandmac run`) | 从 stdin 载入 Token，内存保存并清零；维护 Token 状态、失败计数、TTL、唯一认证槽；在 `Server` 与 `Session` 之间拦截所有入站消息；常数时间比较；认证成功前禁止一切显示/采集/编码/输入副作用；发出 `ERROR` 与 token-free stdout 状态行；认证成功后把带 `connectionID` 的消息交给 `Session`；不参与 Android→GUI 的重试耗尽通知 | `TokenEntry` + `AuthGate`（Host 内存，进程退出即失） |
| **Android** (`dev.jandmac`) | `onCreate` 读取并立即删除 Token 文件，写 ack；仅在持有已确认 Token 时发起 TCP；连接后**首条消息必须为 `AUTH`**；解析 `ERROR`/`BYE`；收到认证类错误立即清零 Token，不再用旧 Token 重连；同一 Token 累计收到第 3 次 `AUTH_IN_PROGRESS` 时产生 `AUTH_RETRY_EXHAUSTED` 内部事件并写非敏感通知文件（§3.5）；等待 GUI 下发新 Token（重启 Activity）；保持现有 1s 重连与 10s 宽限协调 | `AndroidAuthState` + 最小 UI 状态（Waiting/Connecting/Connected/Reconnecting/Error） |

**关键不变量：**
1. 同一时刻全局至多一个有效 Token，由 GUI 生成并替换（替换即旧 Token 立即失效）。
2. Host 是 Token 认证判定的唯一权威；`Delivered` 由 GUI 通过 `DELIVERED` 控制行通知 Host，且该通知只发生在 Android 明确确认读取之后。
3. Token 绝不进入普通日志、错误消息、`ERROR` 文本、命令行参数、环境变量、Intent extra、持久化配置。
4. 认证成功前 Host 不触碰 `VirtualDisplay` / `Capturer` / `Encoder` / `InputInjector` / `CursorTracker`。

### 2.1 `AUTH_OK` / `SESSION_ONLINE` 语义澄清（内部状态行，非网络消息）

- **`AUTH_OK` 不是协议消息**：`PROTOCOL.md` §4 消息类型总表没有 `AUTH_OK`，也不存在对应 Type 编号或 TCP 载荷；`PROTOCOL.md` §5.2 明确规定“不要求 `AUTH` 的独立成功 ACK”。`AUTH_OK` 仅是 Mac Host 通过现有 `Log.info` 输出到 **stdout** 的 token-free 内部状态行，用于 GUI 内部状态协调（经 `HostProcess.onLine` 接收），**不写入 TCP、Android 不解析、不增加任何协议消息类型/错误码或改变 5 字节头**。
- **线协议认证成功路径**：Android 发送 `AUTH` 后，若通过则**直接发送 `HELLO(0x01, version=3)`**；Host 不发送认证成功网络消息。若拒绝则只发送 `ERROR(0x83)` 并关闭连接。
- **`SESSION_ONLINE` 同为 Host stdout 内部状态行**（token-free）：表示 `HELLO` 成功且虚拟显示器与流启动成功（`startStream()` 完成），GUI 仅在收到该行后设置 `phase = .running`。
- 本文及状态机、时序图中所有 `AUTH_OK`、`AUTH_FAILED attempts=n/3`、`AUTH_TIMEOUT`、`AUTH_IN_PROGRESS`、`TOKEN_*`、`SESSION_*` 状态行均指 **Host stdout → GUI 的内部通知**，与 `ERROR(0x83)` 网络消息严格区分；不得在时序图中把它们画成 Host↔Android 的 TCP 消息。
- `AUTH_RETRY_EXHAUSTED` 则是 **Android → GUI 的内部状态事件**（复用 ADB 非敏感通知文件，§3.5），既不是 TCP 网络消息/错误码，也不是 Host stdout 状态行，Host 不解析、不感知。

---

## 3. AUTH 完整状态机

### 3.1 Token 状态（Host 权威；PROTOCOL §5.2.1 的精确化实现）

Host 内存中每条 Token 记录：`bytes[32]`、`state`、`failureCount: 0...3`、`createdAt`（单调时钟）、`delivered: Bool`、`authSlotConnectionID: UInt64?`、`boundConnectionID: UInt64?`、`ttlDeadline`。记录不持久化；离开 `Authenticating`（成功）或进入 `Invalidated` 时立即把 `bytes` 清零。

| 状态 | 进入条件 | 退出条件 | 允许操作 | 禁止操作 | 资源清理 | 状态通知 |
|---|---|---|---|---|---|---|
| `Created` | Host 从 stdin 首行读入合法 32 字节 Token；或 GUI 刚用 CSPRNG 生成 | GUI 确认 Android 读取并写 `DELIVERED` → `Delivered`；GUI 写 `INVALIDATE`/新 Token/会话结束/stdin EOF/TTL 到期 → `Invalidated` | 保存内存、启动 TTL 计时、等待 `DELIVERED` | 接受或认证任何 TCP 连接；触碰显示/采集/编码/输入 | 无（未建屏） | Host stdout：`TOKEN_LOADED`（无 Token） |
| `Delivered` | `Created` + Host 收到 `DELIVERED` 控制行 | 唯一连接 `accept` → `Authenticating`；TTL 到期/GUI 替换/会话终止 → `Invalidated` | 开放唯一认证槽；对失败计数 <3 的合法 `AUTH` 常数时间比较；拒绝并发连接 | 建屏/采集/编码/输入（必须先认证成功）；重置 `failureCount` | 无（未建屏） | Host stdout：`TOKEN_DELIVERED` |
| `Authenticating` | `Delivered` + 主连接 `accept`（认证槽被占用，5s 计时开始） | 合法 `AUTH` 比较成功 → `Authenticated`；合法 `AUTH` 不匹配且计数 <3 → `Delivered`；第 3 次不匹配 → `Invalidated`；5s 超时或认证完成前断开 → `Delivered`（计数不重置）；TTL/GUI 替换/会话终止 → `Invalidated` | 严格解析 5 字节头 + 单条 `AUTH`（精确 35 字节）；`ERROR(AUTH_REQUIRED/AUTH_TIMEOUT/AUTH_IN_PROGRESS/AUTH_FAILED/MALFORMED_MESSAGE/MESSAGE_TOO_LARGE)`；关闭当前 TCP | 其他 A→H 消息进入 `Session`；任何显示/采集/编码/输入副作用；并发认证 | 释放认证槽、关闭该 TCP、清零临时比较缓冲 | Host stdout：`AUTH_FAILED attempts=n/3`、`AUTH_TIMEOUT`、`AUTH_IN_PROGRESS`、`TOKEN_INVALIDATED` |
| `Authenticated` | 常数时间比较成功 | 该绑定连接断开 / Host 停止 / GUI 停止 / GUI 生成新 Token → `Invalidated` | 允许 `HELLO/PING/RESIZE/TOUCH/KEYFRAME_REQUEST/ERROR` 按 §6.2 进入 `Session`；绑定 `connectionID` | 其他连接复用该 Token（RejectOnly 返回 `AUTH_FAILED`）；重置为 `Delivered`；再认证 | Token `bytes` 立即清零；保留 `boundConnectionID` 用于代际校验 | Host stdout：`AUTH_OK`（内部状态行，非网络消息）；`HELLO` 且 `startStream()` 成功后 `SESSION_ONLINE`；断开时 `SESSION_DISCONNECTED` |
| `Invalidated` | 终态：3 次失败 / 认证成功后断开或停止 / GUI 替换 / TTL 到期 | 无（只能由 GUI 生成新 Token 重新走 `Created`） | 对新连接以 RejectOnly 返回 `ERROR(AUTH_FAILED)` 并关闭 | 接受任何认证；恢复旧 Token | `bytes` 清零，释放认证槽与绑定信息 | Host stdout：`TOKEN_INVALIDATED` / `AUTH_TOKEN_EXPIRED` |

```text
Created ──DELIVERED──> Delivered ──accept(唯一认证槽)──> Authenticating
   │                      ▲                                │
   │                      │ 失败<3 / 超时 / 认证前断开       ├─成功──> Authenticated ──断开/停止/替换──> Invalidated
   │                      │ (计数不重置)                    └─第3次失败─────────────────────────────> Invalidated
   └──────────────────────┴──────────────────────────────────┘
Created / Delivered / Authenticating ──TTL到期 / GUI替换 / GUI停止 / Host停止 / stdin EOF──> Invalidated
并发连接 ──RejectOnly（主连接仍在认证）──> ERROR(AUTH_IN_PROGRESS) + 关闭；Token 状态与失败计数不变
并发连接 ──RejectOnly（主连接已成功）─────> ERROR(AUTH_FAILED) + 关闭；Token 仍绑定主连接
主连接超时/认证前断开 ──> 释放认证槽，Token 退回 Delivered（计数不重置），后续连接重新竞争
```

### 3.2 GUI 状态（复用 `AppPhase`，增加 `GuiAuthState`）

`AppPhase` 保持 `idle/starting(String)/running/stopping/failed(String)` 不变，新增内部 `GuiAuthState` 与 `start()` 的 `generation` 绑定；每次状态迁移先检查 `isCurrent(attempt)`，过期直接清理并返回。

| 状态 | 进入条件 | 退出条件 | 允许操作 | 禁止操作 | 资源清理 | 通知对象 |
|---|---|---|---|---|---|---|
| `Idle` | 初始 / `stop()` 完成 | `start()` → `Creating` | 扫描设备、权限探测 | 发起认证 | 无 | 视图 |
| `Creating` | `start()` 通过资源/权限/设备检查 | 32 字节 Token + sessionID 生成 → `HostLoading` | CSPRNG 生成；`bumpGeneration()` | 写日志 Token；复用旧 Token | 旧 Token 清零（若有） | 视图 `.starting` |
| `HostLoading` | 启动 `HostProcess`（stdin 管道） | 收到 Host `TOKEN_LOADED` → `Delivering`；Host 启动失败/超时 → `Failed` | 安装 APK、`adb reverse`、写入 stdin 首行 Token | 启动 Android Activity；设置 `.running` | 失败时停 Host、删本地临时文件 | 视图 `.starting` + 日志 |
| `Delivering` | `TOKEN_LOADED` 且反向通道就绪 | `adb push` → `am start -S` → 读 ack 成功且 Host 收到 `DELIVERED` → `Delivered`；10s 交付超时/adb 失败 → `Failed` | 0600 临时文件、push、启动 Activity、轮询 ack、发 `DELIVERED` | 允许 Android 认证前先连；设置 `.running` | 无论成败删除本地临时文件；失败时清远端 token/ack、`INVALIDATE`、停 Host | 视图 `.starting` + 日志 |
| `Delivered` | Host 收到 `DELIVERED` | 收到 `AUTH_OK`（Host stdout 内部状态行）→ `Authenticated`；`AUTH_FAILED` 或 `AUTH_TIMEOUT` → **作废旧 Token**（写 `INVALIDATE`）、回 `Creating` 生成新 Token 有界重发（至多 1 次）或 `Failed`；`AUTH_IN_PROGRESS` → **仅记录警告日志，不作废 Token、不生成新 Token**，保持 `Delivered`（重试耗尽闭环见 §3.5）；收到有效 `AUTH_RETRY_EXHAUSTED` 内部通知（§3.5）→ 按代际/会话有效性与主连接结果门控后有界重发（回 `Creating`，至多 1 次）或忽略/`Failed`；`AUTH_TOKEN_EXPIRED`/`TOKEN_EXPIRED`/Host 退出/USB 断开 → `Failed` | 等待认证、解析 Host stdout 状态行与 Android 内部通知 | 宣称投屏中；触碰显示器排列；因单条 `AUTH_IN_PROGRESS` 作废旧 Token 或打断主连接认证 | 超时/失败时 stop 清理 | 视图 `.starting` + 日志 |
| `Authenticated` | 收到 `AUTH_OK`（仅表示认证成功；`phase` 仍 `.starting`） | 收到 `SESSION_ONLINE` → `SessionOnline`；`SESSION_DISCONNECTED` → 有界重发（回 `Creating`，至多 1 次）或 `Failed`；`stop()` → `Stopping`；Host 退出/USB 断开/会话上线等待超时 → `Failed` | `GuiAuthState = .authenticated`；等待会话上线 | 设置 `phase = .running`；应用显示器排列；复用已消费 Token | 失败时 stop 清理 | 视图 `.starting("等待会话上线…")` + 日志 |
| `SessionOnline` | 收到 `SESSION_ONLINE`（`HELLO` 成功且 `startStream()` 完成；`isCurrent(attempt)` 有效） | 收到 `SESSION_DISCONNECTED` → 有界重发（回 `Creating`，至多 1 次）或 `Failed`；`stop()` → `Stopping`；Host 退出/USB 断开 → `Failed` | `phase = .running`、应用显示器排列 | 复用已消费 Token | 失败时 stop 清理 | 视图 `.running` + 日志 |
| `Stopping` | `stop()` / `cleanupForTermination()` | 清理完成 → `Idle` | `DeviceManager.cleanup`、发 `INVALIDATE`、停 Host | 启动新认证 | 清 Token、临时文件、远端文件、Host 进程 | 视图 `.stopping` |
| `Failed` | 任一不可恢复失败 / 重发预算耗尽 | 用户再次点击开始 → `Creating` | 显示明确错误、保留日志 | 复用旧 Token | Token 与资源已清零 | 视图 `.failed(msg)` |

**GUI `.running` 时机与最小改动方案（基于现有 `Session` / `HostProcess` 通知机制）：**

- **现状事实（实际源码）：** `Log.swift` 行缓冲写 stdout；`HostProcess.swift` 已有 `onLine: ((String) -> Void)`，将 stdout/stderr 按行投递主线程并镜像到 `host.log`；`AppState.runStart` 的 `onLine` 当前仅 `appendLog`，并在 `am start` 结束后无条件设置 `phase = .running`（此时既未认证也未 `HELLO`）。`Session.swift` 串行 `queue` 中 `hello()` 校验通过后调用 `startStream()`，`startStream()` 创建 `Encoder` 且 `Capturer.start` 成功后返回；`AppState` 已有 `generation` / `isCurrent(attempt)` 隔离过期回调。
- **两级里程碑：** `AUTHENTICATED`（Host `AuthGate` 比较成功、Token 消费并绑定 `connectionID`，stdout 输出 `AUTH_OK`）只推进 `GuiAuthState`，**不**改 `AppPhase`；`SESSION_ONLINE`（`HELLO` 成功、虚拟显示器 `ensureOnline`/创建成功、`startStream()` 成功，stdout 输出 `SESSION_ONLINE`）才允许 GUI 设置 `phase = .running` 并应用显示器排列。`AppPhase` 枚举值不增加，`AUTHENTICATED`/`SESSION_ONLINE` 是 Host 与 GUI 内部状态里程碑。
- **最小改动（不引入新框架/IPC/delegate）：** ① Host 在 `AuthGate` 成功点输出 `AUTH_OK`，在 `Session.startStream()` 成功末端输出 `SESSION_ONLINE`（带 `connectionID`/流代际判断，避免 `resize` 重建流时重复触发；权限不足 `exit(1)`、`fatal()`、`capturer.start` 失败均不输出），`Session.clientDisconnected` 输出 `SESSION_DISCONNECTED`；② `AppState.runStart` 扩展现有 `onLine` 解析上述 token-free 状态行（先 `isCurrent(attempt)`），`AUTH_OK` → `GuiAuthState.authenticated` 且 `.starting("等待会话上线…")`，`SESSION_ONLINE` → `phase = .running` + `applyArrangementNow`；③ 删除 `runStart` 末尾无条件 `phase = .running`，改为等待 `SESSION_ONLINE` 并设有界超时（建议 30s，与 Android `CONFIG` 前读超时一致，超时按失败清理）；④ `applyScan` 的设备丢失检测需覆盖上线等待阶段（当前仅 `phase == .running`，最小改动为在 `.starting` 且已启动 Host/adb 时同样按 `activeSerial` 检测），**但不改变 1.5s×2≈3s 阈值与现有停止行为**。

### 3.3 Host 连接状态（`Server` + `AuthGate`）

每个 TCP 连接分配单调递增 `connectionID`；所有 AUTH 判定与 Token 状态迁移在**单一串行认证队列**上完成，杜绝并发双消费。

| 状态 | 进入条件 | 退出条件 | 允许操作 | 禁止操作 | 资源清理 | 通知对象 |
|---|---|---|---|---|---|---|
| `None` | 启动 / 连接关闭 | `accept` → `WaitingAuth` 或 `RejectOnly` | 监听 `127.0.0.1:port` | 任何显示/会话副作用 | 无 | — |
| `WaitingAuth` | Token 为 `Delivered` 且认证槽空闲时 `accept` | 收到完整合法 `AUTH` → `Authenticating`；5s 超时/EOF/非法消息 → `Closing`；成功认证结束 | 5s 读超时；按 5 字节头严格解帧；仅允许 `AUTH`；其余按 §3.5 发 `ERROR` | 调用 `Session.hello/resize/touch/ping`；建屏/采集/编码/输入 | 释放认证槽、关闭 fd | `Session`（仅 `authPhaseEvent` 用于日志）、GUI stdout 状态 |
| `Authenticating` | 收到合法 `AUTH`（35 字节） | 常数时间比较结果 → `Authenticated` 或 `Closing`；5s 到期 → `Closing` | 常数时间比较 32 字节；更新 `failureCount`；发 `ERROR(AUTH_FAILED)` | 提前触碰 Session；在失败时重建新 Token | 清零比较缓冲 | GUI stdout 状态 |
| `Authenticated` | 比较成功、Token 消费并绑定 `connectionID` | `HELLO/RESIZE/TOUCH/PING/ERROR` 按 `PROTOCOL.md` §6.2 进入 `Session`；`startStream()` 成功 → 会话在线；绑定连接断开 → `Closing` | 恢复 3s 读超时；调用 `Session.clientAuthenticated(connectionID)`；由 `Session` 执行建屏/采集/编码/输入 | 接受第二认证；复用已消费 Token | Token bytes 已清零 | `Session`、GUI stdout `AUTH_OK`（内部状态行）；`SESSION_ONLINE`（流启动成功后） |
| `RejectOnly` | 认证槽已占用 / Token 为 `Created`、`Authenticated`、`Invalidated` 时新连接 `accept` | 发送单条 `ERROR` 后关闭（≤2s、最多读 128 字节） | 仅发 `ERROR(AUTH_IN_PROGRESS)`（槽占用）或 `ERROR(AUTH_FAILED)`（Token 已消费/失效）；直接关闭（`Created` 未交付） | 调用 `Session`；修改 Token 状态或失败计数；写除单条 ERROR 外任何数据 | 立即关闭 fd，最多允许 2 个并存 reject-only fd | GUI stdout（可选 `AUTH_REJECTED`） |
| `Closing` | 超时/失败/断开/Host 停止 | fd 关闭、回调完成 → `None` | 发 `ERROR`/`BYE`（best-effort，≤500ms）、`shutdown(fd)` | 继续读/分发消息 | 释放认证槽、关闭 fd、通知 `clientDisconnected` | `Session`、GUI stdout |

> 代码落点：`Server.acceptLoop` 不再无脑 `close(fd)` 第二个连接，而是按当前 Token 状态进入 `RejectOnly`（满足 O10/O11）；`Session.clientConnected()` 拆分为 `connectionAccepted` 与 `clientAuthenticated(connectionID)`，仅后者可取消 10s 显示器移除定时器。

**认证槽后续行为（唯一认证槽的竞争结果）：**

1. 主连接 A 仍在认证（槽占用，≤5s）时，其他连接 B 一律由 `RejectOnly` 返回 `ERROR(AUTH_IN_PROGRESS)` 并关闭，**不计入失败次数**、不改变 Token 状态。
2. **若 A 认证成功**：Token 立即转为 `Authenticated` 并消费，绑定 A 的 `connectionID`；此后（含并发在途与之后到达的）所有其他连接一律返回 `ERROR(AUTH_FAILED)`，**不再返回 `AUTH_IN_PROGRESS`**，且不影响 A 的会话。
3. **若 A 5 秒超时或认证完成前 TCP 断开**：释放认证槽、关闭 A，Token 退回 `Delivered`（`failureCount` 单调不重置）；此时后续连接才允许重新竞争唯一认证槽。
4. `AUTH_IN_PROGRESS` 全程不计失败次数，也不赋予被拒连接认证尝试；不可借并发拒绝绕过 3 次比较失败限制。
5. GUI 收到单条 `AUTH_IN_PROGRESS` 仅记警告日志，**不作废旧 Token、不生成新 Token**；仅当 Android 在同一 Token 累计第 3 次 `AUTH_IN_PROGRESS` 响应耗尽后经 §3.5 内部通知闭环上报且满足代际/会话有效性/主连接结果门控时，才由 GUI 有界重发新 Token。

### 3.4 Android 状态（`Connection` + `MainActivity`）

| 状态（UI 状态） | 进入条件 | 退出条件 | 允许操作 | 禁止操作 | 资源清理 | 通知对象 |
|---|---|---|---|---|---|---|
| `Waiting`（Waiting） | `onCreate` 尚未读到 Token 文件；或 Token 已清零等待 GUI 下发 | 读到并删除 Token 文件、写出 ack → `Connecting` | 读取/删除 Token 文件、写 ack、持有内存 Token | 发起 TCP 连接；打印 Token | 关闭文件句柄；立即删除远端 Token 文件 | UI 状态 |
| `Connecting`（Connecting/Reconnecting） | 持有已确认 Token，进入 1s 重连循环 | 收到 `CONFIG` 且解码器配置成功 → `Connected`；收到认证类 `ERROR`/`BYE`/IOException → 按 §7/§4 处理；超过 30s TTL 未完成认证 → `Reconnecting` | 连接 `127.0.0.1:port`；首条发 `AUTH(35B)`；认证阶段 5s 读超时；`AUTH_IN_PROGRESS` 按 §3.5 计数定义处理（首次连接尝试即计入，同一 Token 累计最多 3 次响应，第 1/2 次响应后 1s 退避重试、第 3 次响应即耗尽并清零 Token、写 `AUTH_RETRY_EXHAUSTED` 通知；主连接成功导致改收 `AUTH_FAILED` 时立即清零 Token → `Reconnecting` 且不写耗尽通知）；清零 Token 后进入 `Reconnecting` | 未认证前发 `HELLO/PING/TOUCH/RESIZE/KEYFRAME_REQUEST`；用旧 Token 在 `AUTH_FAILED` 后重试 | 关闭 socket、清零失败 Token、`decoder.reset()`、隐藏光标 | UI 状态、`connection.send(ERROR)`（仅已认证）、通知文件（仅耗尽时） |
| `Connected`（Connected） | `AUTH` 已发出且收到 `CONFIG` | 收到 `BYE`/致命 `ERROR`/socket 断开 → `Reconnecting` 或 `Error` | `HELLO` 已发送；正常 `PING/TOUCH/RESIZE/KEYFRAME_REQUEST/ERROR`；接收 `CONFIG/FRAME/CURSOR/PONG` | 复用旧 Token 重连；忽略 `ERROR` | 断开时 stop/replace 解码器、清零 Token | UI 状态、Host（ERROR） |
| `Reconnecting`（Reconnecting） | `AUTH_FAILED/AUTH_TIMEOUT/BYE/已认证连接断开` 后清零 Token；或 Activity 重建后无 Token | GUI 下发新 Token 并重启 Activity → `Waiting`；30s 无新 Token → `Error` | 显示状态；等待新 Token 文件 | 发起 TCP 连接；读取或缓存旧 Token | Token bytes 清零、socket 关闭、解码器 reset | UI 状态 |
| `Error`（Error） | 不可恢复协议错误 / 不支持版本 / 交付或重连超时 | 用户通过 GUI 重新开始（Activity 重启） | 显示明确错误信息（不含 Token） | 任何自动重连 | 全部资源释放 | UI 状态 |

### 3.5 `AUTH_IN_PROGRESS` 计数定义与 `AUTH_RETRY_EXHAUSTED` 内部通知闭环（Android → GUI）

**`AUTH_IN_PROGRESS` 计数定义（全文档唯一真源；结合现有 `Connection.kt` `readLoop` 每轮失败后 `SystemClock.sleep(1000)` 的 1s 重连节奏）：**

1. **计数单位**：同一 Token 生命周期内累计收到的 `ERROR(AUTH_IN_PROGRESS)` 响应次数 `inProgressCount`（初始 0，与 Host `failureCount` 相互独立，恒不计入失败次数）；仅 `AUTH_IN_PROGRESS` 使其 +1，认证成功、其他认证类错误或 GUI 替换 Token 时终止该计数。
2. **首次连接尝试计入**：首次 TCP 认证连接（第 1 次发送 `AUTH`）若收到 `AUTH_IN_PROGRESS`，即为第 1 次响应（`inProgressCount=1`），不额外赠送尝试次数。
3. **上限 3 次响应 / 2 次 1s 退避**：最多允许 **3 次 `AUTH_IN_PROGRESS` 响应**，对应最多 **3 次 TCP 认证连接尝试**；第 1、2 次响应后关闭当前 socket、保留 Token 与 `inProgressCount`，复用现有 1s 退避后发起下一次连接并重发 `AUTH`；第 3 次响应后**不再退避、不再重连**。
4. **耗尽触发**：**第 3 次 `AUTH_IN_PROGRESS` 响应**时产生 `AUTH_RETRY_EXHAUSTED` 内部事件，清零内存 Token、关闭 socket → `Reconnecting`，并 best-effort 写非敏感通知文件。
5. **主连接结果终止重试**：① 主连接认证成功 → Token 已消费，后续 `AUTH` 改收 `AUTH_FAILED`，Android 立即清零 Token → `Reconnecting`，**不写 `AUTH_RETRY_EXHAUSTED`、不再退避重试**（GUI 已在线，不生成新 Token）；② 主连接 5s 超时或认证完成前断开 → 认证槽释放，下一次 `AUTH` 可重新竞争，竞争成功则进入 `HELLO`/`Connected` 并清零 `inProgressCount`（不生成新 Token），若收到 `AUTH_TIMEOUT` 等认证类错误则按 §4/§6 清零 Token → `Reconnecting`、由 GUI 有界重发（不写耗尽通知）；③ 纯 socket 断开/IOException 且未收到 `AUTH_IN_PROGRESS` → `inProgressCount` 不变，沿用现有 1s 重连节奏，30s TTL 到期按 §4 处理。

**现有机制核查与复用评估：** 三端现有/已设计的通知通道为 ① GUI→Host 继承 stdin 管道（Token/`DELIVERED`/`INVALIDATE`），② Host→GUI `Log.info` 行缓冲 stdout → `HostProcess.onLine` 主线程回调，③ Android→GUI 应用专属外部目录的非敏感 `sessionID` ack 文件 + GUI 250ms `adb shell cat` 轮询并 `adb shell rm -f`。通道 ③ 已具备「跨进程、无 Token、带代际标识、GUI 侧已有轮询与清理」四项能力，因此**最小可行方案为复用通道 ③ 的文件通知模式**，不新增 TCP 消息类型/错误码、不经 Host 中转、不引入 socket 或新 IPC 框架。

| 项 | 冻结规则 |
|---|---|
| 触发条件 | Android 在同一 Token 内累计**第 3 次**收到 `ERROR(AUTH_IN_PROGRESS)`（第 1、2 次仅 1s 退避重试，不写通知）→ 产生内部状态事件 `AUTH_RETRY_EXHAUSTED`；清零内存 Token、关闭 socket → `Reconnecting`；best-effort 写通知文件。若期间主连接成功导致改为收到 `AUTH_FAILED`，按 §6-F 直接清零 Token → `Reconnecting`，**不写**该通知文件 |
| 通知载体 | 与 ack 同目录 `.jandmac-session.retry-exhausted`，内容仅一行 `<sessionID>`（16 hex + 换行），**绝不含 Token**；`sessionID` 是每次 `Creating`/`bumpGeneration()` 与有界重发时新生成的 8 字节非敏感值，与 GUI `generation` 一一对应，充当通知代际令牌 |
| GUI 读取 | 在既有 ack 轮询循环（250ms）中以同一组 `adb shell cat` 检查该通知文件；匹配 `sessionID` 后立即 `adb shell rm -f` 删除，并置 `(sessionID, generation)` 的 `retryExhaustedHandled = true` 去重；不新增常驻监听线程 |
| 有效性门控 | 仅当 `sessionID == currentSessionID` 且 `isCurrent(attempt)` 为真，且当前会话有效（GUI 非 `Stopping`/`Failed`、Host 进程存活、`activeSerial` 在线、未收到 `AUTH_TOKEN_EXPIRED`、未进入 `SessionOnline`）时，才进入主连接结果判定 |
| 主连接已成功 | 已见 `AUTH_OK`/`SESSION_ONLINE` → **忽略通知，不生成新 Token**；主连接绑定会话继续（满足「主连接随后成功时不触发新 Token 生成」） |
| 主连接仍在认证 | 已见 `AUTH_IN_PROGRESS` 且未收到 `AUTH_OK`/`AUTH_TIMEOUT`/`SESSION_DISCONNECTED` → 缓冲事件并**有界等待主连接结果（≤5s AUTH 超时上限）**；此期间**不写 `INVALIDATE`、不生成新 Token、不改 Host 认证槽/Token 状态/失败计数**。主连接成功 → 丢弃事件；主连接超时/断开 → 槽释放，因 Android 已耗尽 Token 进入 `Reconnecting`，按有界重发预算作废旧 Token、生成新 Token（新 `sessionID`）并按 §5.3 重新交付 |
| 主连接已超时/断开 | 槽已释放、无在线会话 → 按有界重发预算（每 `start()` 至多 1 次）作废旧 Token、生成新 Token 并重新交付；预算耗尽 → `.failed` |
| 通知失败 | Android 写文件失败：记内部错误日志（无 Token），仍清零 Token → `Reconnecting`；GUI 读取/删除失败：记警告、不生成新 Token；两者均由 **30s 未消费 Token TTL 到期（`AUTH_TOKEN_EXPIRED`）兜底**进入失败清理，不会无限期挂起 |
| 重复通知 | 读取后立即删除文件，并对当前 `(sessionID, generation)` 设置 `retryExhaustedHandled`；同会话重复到达（残留文件、重复写入）一律删除并忽略，**不重复生成 Token**；有界重发预算（每 `start()` 至多 1 次）为第二道防线 |
| 旧 generation 通知 | `sessionID` 不匹配或 `isCurrent(attempt)` 为假 → 直接删除文件并忽略，不生成新 Token、不写 `INVALIDATE`、不影响新会话 |
| 失败计数与线协议 | `AUTH_IN_PROGRESS` 与此通知均**不计入失败次数**；通知不发送给 Host，Host 的 `AUTH_IN_PROGRESS`/`AUTH_FAILED` 判定与 Token 状态机不受影响；不新增 TCP 消息类型、错误码或协议头 |

**最小改动落点（M5-007C，不新增框架）：** Android 在 `Connection.kt` 的 `AUTH_IN_PROGRESS` 响应计数 `inProgressCount` 达到 3 时发内部回调给 `MainActivity`（复用现有 UI 状态回调路径）写通知文件；GUI 在 `AppState.runStart` 既有 ack 轮询中检查该文件，经 `isCurrent(attempt)` 与 `sessionID` 校验后复用既有有界重发路径（§5.3 Token 替换流程），无需改动 Host 协议层。

---

## 4. Token 失败计数、超时与 TTL 最终决策

以下决策逐项回应 §3.2 的七个必答问题；**不改变** M0-003/M0-004 已确认的“3 次失败、跨 TCP 累计、前两次不失效、第三次作废、并发不计次、AUTH 5 秒”规则，仅补齐文档明确留待 M5-007 的开放项。

| # | 问题 | 最终决策 | 理由 | 异常情况与测试要求 |
|---|---|---|---|---|
| 1 | AUTH 5 秒超时是否计入失败次数 | **不计入**（属于连接活跃度/协议超时，Host 从未比较凭据；但清空认证槽，Token 退回 `Delivered`，`failureCount` 单调不重置） | 超时可能发生在根本未提交 Token 的情形；若计次，同机/同手机未认证进程只需反复空闲占用即可耗尽合法客户端的 3 次机会。不计次不会绕过 3 次比较失败限制，因为每次合法格式的错 Token 仍计 1 次且跨连接累计 | Host 5s 内未收到完整 `AUTH` → `ERROR(AUTH_TIMEOUT)` + 关闭；Android 收到后清零 Token → `Reconnecting`；GUI 有界重发一次；测试 O5 + T-08 |
| 2 | TCP 在 AUTH 完成前断开是否计入失败次数 | **不计入**（比较未发生或结果已按“提交即计次”处理；`failureCount` 不重置） | 无法区分合法客户端崩溃与恶意探测；若客户端已发送完整 35 字节错 Token，Host 在读取解析瞬间**立即计次**，关闭连接并不能逃避计数 | 认证槽释放；Token 保持 `Delivered`（或 TTL 到期）；Android 在未收到 `AUTH_FAILED/TIMEOUT` 时可用同一 Token 按 1s 节奏重试（受 TTL 约束）；测试 T-09 |
| 3 | 畸形 `AUTH` 是否计入失败次数 | **不计入**（沿用 `PROTOCOL.md` §5.2 规则 4：按 `ERROR(MALFORMED_MESSAGE)` + 关闭；`AUTH` 长度非 35、`method != 1`、`tokenLength != 32` 均为畸形） | 未形成可比较的 32 字节凭据；计次会放大畸形流量对合法 Token 的 DoS | 未知类型/未认证非 AUTH 消息按 `AUTH_REQUIRED` 或 `MALFORMED_MESSAGE` 拒绝；`Length > 16 MiB` 按 `MESSAGE_TOO_LARGE` 拒绝；测试 N6 + T-10 |
| 4 | `AUTH_IN_PROGRESS` 是否计入失败次数 | **不计入**（沿用已确认规则；并发 RejectOnly 连接不改变 Token 状态与计数，不影响正在进行的认证） | 已被拒绝的连接未获得认证尝试；避免并发绕过 3 次限制 | 认证槽仅 1 个，从 `accept` 起占用；最多 2 个并存 RejectOnly fd；测试 O10 + T-05/T-20/T-24 |
| 5 | Token 是否增加绝对 TTL | **增加：`TokenTTL = 30s`，从 `Created`（GUI 生成 / Host 载入）起算，仅约束未消费状态（`Created/Delivered/Authenticating`）；`Authenticated` 后立即停止计时。** Host 为权威，到期即 `Invalidated` 并输出 `AUTH_TOKEN_EXPIRED` | `PROTOCOL.md` §5.2 规则 9 明确留待 M5-007；30s 足以覆盖 10s 交付 + Android 启动 + 1s 重连 + 3 次比较，同时杜绝未使用 Token 无限期驻留；不引入额外持久化或定时器框架 | 认证成功后 Token 已消费，30s 不影响长会话；重连时 GUI 生成新 Token，重置 TTL，不缩短 Host 10s 显示器宽限；测试 T-11 |
| 6 | `Created → Delivered` 交付超时如何处理 | **`TokenDeliveryTimeout = 10s`（含 `adb push` + 启动 Activity + ack 轮询）。** 超时即视为交付失败：GUI 删除本地 0600 临时文件、清理远端 token/ack、向 Host 发 `INVALIDATE`、停 Host、`phase = .failed("会话凭据交付失败")`、Token 作废；**本轮 `start()` 内不自动重试**，由用户重新开始 | 交付失败说明 USB/目录权限/应用启动异常，自动重试无益且可能留下半交付文件；10s 内 Host 不开放认证槽 | 需区分 ack 未出现与 ack sessionID 不匹配（均视为失败）；测试 T-12、T-13 |
| 7 | 认证成功后是否还存在 Token 复用风险 | **无复用路径，但需强制以下约束：** ① 成功瞬间 Token `bytes` 清零、状态 `Authenticated`、绑定 `connectionID`；② 任何新连接使用该 Token 一律 RejectOnly `ERROR(AUTH_FAILED)`；③ 绑定连接断开/Host 停止/GUI 停止/会话结束立即 `Invalidated`；④ Android 发送 `AUTH` 后即清零内存 Token，且绝不在 `AUTH_FAILED` 后自动重发；⑤ GUI 每次重连生成新 Token | 已消费 Token 在 Host 内存中已不存在，旧 Token 的字节比较无法再次通过；连接代际避免旧断开回调影响新连接 | 测试 O7、O11、T-06、T-14 |

**补充决策（防绕过与资源上界）：**
- `failureCount` 对同一 Token **单调不减**，任何超时、断开、畸形消息、并发拒绝均不得清零；这是“不允许通过反复超时或断开绕过三次失败限制”的精确含义。**交错序列必须按此判定（T-08）：** 2 次格式合法但错误的 Token 使 `failureCount=2` → 中间任意次 AUTH 超时与 AUTH 完成前 TCP 断开均不加计、不重置（仍为 2）→ 第 3 次格式合法但错误的 Token 使 `failureCount=3`，Token 作废 → 之后即使提交正确 Token 也必须以 `AUTH_FAILED` 拒绝且不计次。
- 认证槽唯一（从 `accept` 起占用 ≤5s），RejectOnly 至多 2 个并存、读上限 128 字节、写仅单条 `ERROR`，避免未认证连接无限占用内存或 fd；**槽竞争结果决定后续连接错误码**：主连接认证中 → `AUTH_IN_PROGRESS`；主连接成功 → `AUTH_FAILED`；主连接超时/断开 → 槽释放、后续重新竞争（详见 §3.3）。
- 计时常量汇总：`AUTH_TIMEOUT = 5s`（已确认）、`SO_RCVTIMEO = 3s`（认证成功后，已实现）、`TokenDeliveryTimeout = 10s`（新增）、`TokenTTL = 30s`（新增）、`ReconnectGraceSeconds = 10s`（已实现）、Android 重连间隔 `1s`（已实现）、Android CONFIG 前读超时 `30s`（认证阶段改为 `5s`，收到 `HELLO` 结果后恢复 `30s` 等待 CONFIG）。

---

## 5. 三端 Token 安全交付与确认机制

### 5.1 方案比较与推荐

| 环节 | 候选 | 结论 |
|---|---|---|
| GUI → Host | A. 继承 stdin 管道首行（后续行作控制行）／ B. fd 3 受限 IPC／ C. 0600 临时文件路径经 argv | **推荐 A**：`HostProcess.swift:35` 当前已是 `FileHandle.nullDevice`，改为 `Pipe()` 改动最小；Token 不落盘、不入 argv/env；同一管道承载 `TOKEN/DELIVERED/INVALIDATE` 控制行，无需新 IPC 框架。B 增加复杂度；C 仍需管理文件且把路径送入 argv |
| GUI → Android | A. 0600 本地临时文件 + `adb push` 到应用专属外部目录／ B. `am start --es token`（Intent extra）／ C. `run-as` 写内部目录／ D. 新增 socket 服务 | **推荐 A**：沿用 `ARCHITECTURE.md` §6.3 已设计的目录路径，不引入新服务；B 会把 Token 暴露在命令行/日志（禁止）；C 依赖 debuggable APK，release 包不可用；D 属新 IPC 框架 |
| Android → GUI 确认 | A. Android 写非敏感 ack 文件（含 `sessionID`），GUI 经 `adb shell cat` 轮询；匹配后 `rm`／ B. 新增确认 socket／ C. 仅凭 `adb push` 成功 | **推荐 A**：ack 只含非敏感随机 `sessionID`，不泄露 Token；复用现有 `adb` 通道；C 已被明确禁止。A 在 OPD2413 上的目录/ack 读写权限须真机验证（见 §11） |
| GUI → Host 确认 | A. GUI 沿 stdin 管道写 `DELIVERED\n`／ B. Host 直接轮询 Android 文件 | **推荐 A**：因果顺序由 GUI 保证（先确认 ack 再通知 Host），Host 无需调用 adb，符合“GUI 是唯一调用 adb 的组件”边界 |
| Android → GUI 重试耗尽通知（§3.5） | A. 复用 ack 同目录的非敏感 `sessionID` 通知文件 + GUI 既有 250ms 轮询／ B. 新增确认 socket／ C. 经 Host stdin 或 stdout 转发 | **推荐 A**：复用已有 ADB 文件确认通道与代际 `sessionID`，无新 IPC/TCP 消息、Host 不参与、无 Token 泄露；B 属新 IPC 框架，C 违反“GUI 唯一调用 adb”边界并让 Host 承担非认证职责 |

### 5.2 交付时序（正常启动）

```text
GUI                          Host (stdin)                  Android (dev.jandmac)
 │ 1. CSPRNG: token[32] + sessionID[8]                        │
 │ 2. 启动 jandmac run（Pipe 作 stdin）                        │
 │──────────── <64 hex token>\n ─────────────────────────────>│ 3. 读首行→内存，清零行缓冲
 │                                                            │   stdout: TOKEN_LOADED（无 Token）
 │ 4. adb install -r -d / adb reverse tcp:27183                │
 │ 5. 生成 0600 本地临时文件：                                 │
 │      line1 = sessionID(16 hex), line2 = token(64 hex)      │
 │    adb push → /sdcard/Android/data/dev.jandmac/files/.jandmac-session
 │ 6. am start -S -W -n dev.jandmac/.MainActivity --ei port 27183
 │                                                            │ 7. onCreate: 读文件→立即删除
 │                                                            │    Token 驻留内存；写 ack 文件
 │                                                            │    （仅 sessionID）→ Waiting
 │ 8. 轮询 ack（250ms，≤10s）：                                │
 │    adb shell cat .../.jandmac-session.ack                   │
 │    匹配 sessionID → adb shell rm -f ...ack                 │
 │ 9. 删除本地 0600 文件                                      │
 │──────────── DELIVERED\n ──────────────────────────────────>│ 10. Token: Delivered，开放认证槽
 │                                                            │    stdout: TOKEN_DELIVERED
 │                                                            │                     │ 11. 进入 Connecting（1s 节奏）
 │                                                            │<────── TCP + AUTH(35B) ──│ 12. 首条消息 AUTH
 │                                                            │  13. 常数时间比较成功：Token 消费并绑定 connectionID
 │                                       [Host stdout 内部状态行] AUTH_OK（非网络消息）
 │<────────── AUTH_OK (stdout) ───────────────────────────────│
 │ 14. GuiAuthState = .authenticated；phase 仍 .starting      │<────── HELLO(0x01, v3) ───│ 15. 认证成功后直接发 HELLO
 │                                                            │  16. 校验 HELLO → 建屏/采集/编码/startStream
 │                                     [Host stdout 内部状态行] SESSION_ONLINE（非网络消息）
 │<────────── SESSION_ONLINE (stdout) ────────────────────────│
 │ 17. phase = .running；应用显示器排列                        │────── CONFIG/FRAME ──────>│ 18. Connected
```

> **时序说明（T-01）：** TCP 网络上只有 `AUTH` → `HELLO` → `CONFIG/FRAME`，**没有 `AUTH_OK` 网络消息**；`AUTH_OK` 与 `SESSION_ONLINE` 均为 Host stdout → GUI 的内部状态行，对应 GUI 的 `.authenticated` 与 `.running` 两级里程碑（§2.1、§3.2）。
>
> 竞态说明：Android 写出 ack 后即可进入 `Connecting`（1s 节奏），与 GUI 轮询 ack 并发送 `DELIVERED` 并发。若 Android 首次 TCP 在 Host 收到 `DELIVERED` 之前到达，Host 在 `Created` 状态直接关闭该连接（不计失败次数），Android 1s 后重试即可正常认证。

### 5.3 内存、文件与 IPC 生命周期

| 载体 | 内容 | 权限 | 创建 / 删除时机 | 异常退出处理 |
|---|---|---|---|---|
| GUI 内存 | `token[32]`、`sessionID[8]` | 进程内私有 | `Creating` 生成；`Stopping`/`Failed`/替换时清零 | 进程退出即消失 |
| GUI → Host stdin 管道 | 首行 `<64 hex token>\n`；后续 `DELIVERED\n`、`INVALIDATE\n`、`<new 64 hex>\n` | 继承管道，仅父子进程 | HostProcess `start()` 创建并在进程存活期间保持写端；`stop()` 关闭 | 父进程退出 → stdin EOF → Host 立即 `Invalidated` |
| Host 内存 | `TokenEntry.bytes[32]` + 状态/计数/TTL | 进程内私有 | stdin 首行载入；`Authenticated`/`Invalidated` 时清零 | 进程退出即失；不持久化 |
| GUI 本地临时文件 | `sessionID + token` 两行文本 | `0600`，位于用户临时目录，名 `jandmac-session-<uuid>.token` | `Delivering` 创建，`adb push` 后立即在 `defer` 删除 | GUI 崩溃残留：下次 `start()` 启动时清理自身生成的 `jandmac-session-*.token` 残留；文件内容不含持久凭据 |
| Android 远端 Token 文件 | 同上两行 | 应用专属外部目录 `/sdcard/Android/data/dev.jandmac/files/.jandmac-session`（Android 11+ 其他普通应用不可访问） | `adb push` 创建；Android `onCreate` 读取后**立即删除** | 若 Android 未读即崩溃，GUI 停止/下次启动用 `adb shell rm -f` 清除并覆盖 |
| Android 远端 ack 文件 | 仅 `sessionID`（16 字节 hex + 换行），**绝不含 Token** | 同目录 `.jandmac-session.ack` | Android 确认读取 Token 后写；GUI 校验匹配后立即 `adb shell rm -f` | GUI 停止/下次启动清理残留 |
| Android 远端 retry-exhausted 通知文件 | 仅当前 `<sessionID>`（16 字节 hex + 换行），**绝不含 Token** | 同目录 `.jandmac-session.retry-exhausted` | Android 第 3 次被 `AUTH_IN_PROGRESS` 拒绝时 best-effort 写（§3.5）；GUI 校验匹配后立即 `adb shell rm -f` 并置去重标记 | GUI 停止/下次启动清理残留；未匹配的新 generation 文件直接删除 |
| Android 内存 | `token[32]` | 进程内私有 | `onCreate` 载入；发送 `AUTH` 后 / `Reconnecting` / `Error` 时清零 | 进程退出即消失 |
| stdout 日志 / `host.log` / GUI 日志 | 状态行与错误码，**无 Token** | 现有日志权限 | 普通运行 | 禁止输出 Token 十六进制、字节数组、Base64 或 `AUTH` 载荷 |

**Token 替换流程与 generation / attempt 生命周期：** GUI 每次生成替换 Token 时先 `bumpGeneration()` 得到新 `attempt`（即新 `generation`），并生成新的非敏感 `sessionID`，二者**一一对应**；向 Host stdin 写 `INVALIDATE\n`（旧 Token 立即失效）再写新 Token 首行格式 `<64 hex>\n`（Host 重置 `Created`/`failureCount=0`/`delivered=false`/TTL 30s），随后按 §5.2 步骤 5–10 用新 `sessionID` 交付并重启 Android Activity 读取新 Token。旧 Token 在新 Token 生成瞬间即失效，不存在双有效 Token 窗口；**旧 `attempt` 及其全部异步回调**（ack 轮询、`AUTH_RETRY_EXHAUSTED` 通知轮询、Host stdout `onLine` 状态行、有界重发与停止回调）**同时全部失效**，新 Token 的交付、ack 轮询、通知轮询和 Host stdout 回调一律绑定新 `attempt`；旧 generation 的迟到回调必须经 `isCurrent(attempt)` 拒绝，不得修改新 Token、新状态或触发第二次重发。**有界重发预算按每次 `start()` 最多 1 次计算并绑定 `start()` 而非 `attempt`**，`bumpGeneration()` 不重置该预算；同一 `start()` 内由重发产生的新 generation 不再享有新的重发次数。

---

## 6. 断线重连完整时序（场景 A–H）

保留现有机制：Host 10s 虚拟显示器宽限（`Config.reconnectGraceSeconds`）、Android 1s 重连间隔、Host `ensureOnline`；所有新机制均在此期间与 Token 交付/确认协调。

### A. USB 正常断开后重新连接

```text
USB 拔出 → adb devices 丢失 activeSerial（现有 AppState.applyScan: missingDeviceTicks>=2，约 3s）
  → GUI stop(): invalidateGeneration → DeviceManager.cleanup(force-stop + reverse --remove)
  → HostProcess.stop(SIGINT) → Host shutdown(): 发 BYE(若有连接)、停流、销毁虚拟显示器、Token Invalidated
  → Android 进程被 force-stop，Token 清零 → phase .idle
USB 重新插入 → 用户点击“开始投屏” → 全新 start()：生成新 Token，重新建屏
```

- **会话/显示器**：GUI 侧已主动停止并销毁虚拟显示器；Host 若仍存活（反向通道瞬断但 `adb devices` 仍在线），则停流并保留 10s 宽限，GUI 在 10s 内生成新 Token 并完成认证后可 `ensureOnline` 复用原显示器；超过 10s 销毁。
- **Token**：**必须生成新 Token**（旧 Token 已 Invalidated）。
- **3s 设备丢失检测与 10s 宽限的适用范围（不修改现有 GUI 行为）：**
  - **物理 USB 拔插**：GUI `AppState.applyScan` 以 `activeSerial` 从 `adb devices` 消失为准，`missingDeviceTicks >= 2`（1.5s×2≈3s）触发 `stop()` → `DeviceManager.cleanup` + Host `SIGINT` → 会话结束、虚拟显示器销毁、Token 失效；此时 Host 10s 宽限**不会生效**（Host 已被停用）。
  - **反向通道瞬断但设备仍在线**：`adb devices` 仍包含 `activeSerial`，GUI 不触发停止；已认证 TCP 断开后 Host 停流并启动 10s 虚拟显示器移除定时器，期间完成新 Token 交付与认证可 `ensureOnline` 复用原显示器。
  - 两者是不同层的检测（GUI 的 ADB 设备在线性 vs Host 的 TCP 会话宽限），不得混用；**是否让物理 USB 拔插也等待完整 10s 列为 §10 Q2 待项目负责人决策**，本设计保留 `AppState.swift` 现有约 3s 行为，不改动 M0-003 已确认决策。

### B. Android 在认证成功后异常退出

```text
Android 进程死亡 → TCP EOF
  → Host: clientDisconnected(connID) → 停流；Token(Authenticated) 立即 Invalidated
         启动 10s 显示器移除定时器；stdout: SESSION_DISCONNECTED；不创建新 Token
  → GUI: 收到 SESSION_DISCONNECTED，若 phase == .running 且 attempt 仍有效：
         有界重发（autoRedeliveryCount < 1）→ 生成新 Token → §5.2 交付 → am start -S
  → Android 重启 onCreate → 读新 Token → AUTH → HELLO
  → Host: clientConnected 取消 10s 移除定时器 → ensureOnline 复用原虚拟显示器 → startStream
  → 发送 CONFIG/FRAME → Connected
若 10s 内未完成新 Token 交付+AUTH：Host 销毁显示器；GUI phase = .failed
```

- **Token**：**必须新 Token**；**显示器**：10s 内复用，超时销毁。

### C. Host 异常退出后重新启动

```text
Host 崩溃/SIGKILL → Token 随进程内存消失；若有连接则 Android 读 EOF
  → GUI hostExited(): phase = .failed("Host 进程已退出"), invalidateGeneration(),
     DeviceManager.cleanup(force-stop + reverse --remove)；GUI 内存 Token 清零
  → Android 被 force-stop（或读到 EOF 后清零 Token，进入 Reconnecting/Error）
用户点击“开始投屏” → 新 Host 进程 + 新 Token + 新交付
  → 若旧虚拟显示器仍残留，Host 按现有 ensureOnline / VirtualDisplay 机制校验并重建
```

- **Token**：**必须新 Token**（旧 Token 在 Host 内存中已不存在）；**显示器**：不跨 Host 进程复用，按现有机制 `ensureOnline` / 重建。

### D. GUI 主动停止会话

```text
GUI stop()/cleanupForTermination() → invalidateGeneration → phase .stopping
  → 向 Host stdin 写 INVALIDATE\n（旧 Token 立即 Invalidated）
  → DeviceManager.cleanup(force-stop + reverse --remove + rm 远端 token/ack)
  → proc.stop(SIGINT) → Host shutdown(): BYE(若有)、停流、销毁虚拟显示器、Token 清零
  → 删除本地 0600 临时文件 → phase .idle
```

- **Token**：三端全部清零；**显示器**：销毁；下次启动必须新 Token。

### E. Android 收到 AUTH_FAILED

```text
Host: mismatch → failureCount += 1
  ├─ <3：ERROR(AUTH_FAILED) + 关闭当前 TCP；Token 保留 Delivered、计数保留；stdout AUTH_FAILED attempts=n/3
  └─ =3：ERROR(AUTH_FAILED) + 关闭当前 TCP；Token Invalidated；stdout TOKEN_INVALIDATED
Android: 收到 ERROR(AUTH_FAILED) → 清零 Token、关闭 socket → Reconnecting（绝不用旧 Token 自动重试）
GUI: 收到 AUTH_FAILED 状态 → 旧 Token 作废（即使 Host 计数 <3），生成新 Token 并有界重发一次（§5.2）
  → Android 重启后读新 Token → 新 AUTH
若重发预算已用尽或再次失败 → phase .failed
```

- **Token**：**必须新 Token**；**显示器**：认证前未建屏则无清理；若此前处于宽限期，按 10s 规则处理。

### F. Android 收到 AUTH_IN_PROGRESS（及主连接认证结果对后续连接的影响）

```text
Host: 主连接 A 占认证槽；RejectOnly 连接 B → ERROR(AUTH_IN_PROGRESS) + 关闭 B；Token 状态与计数不变
  ├─ A 认证成功 → Token Authenticated 并消费；此后所有连接（含 B 重试）一律 RejectOnly ERROR(AUTH_FAILED)
  ├─ A 5s 超时或认证完成前断开 → 释放认证槽，Token 退回 Delivered（计数不重置）；后续连接重新竞争
  └─ A 仍在认证 → 其他连接继续 ERROR(AUTH_IN_PROGRESS)
Android(B): 同一 Token 累计 AUTH_IN_PROGRESS 响应计数 inProgressCount（首次连接尝试即计入；上限 3 次响应）
  ├─ 第 1/2 次响应：保留 Token（未消费、未计次），关闭 B，1s 退避后重发 AUTH（全程仅 2 次 1s 退避）
  ├─ 若期间主连接成功，B 改为收到 AUTH_FAILED → 清零 Token → Reconnecting（不写耗尽通知、不再重试）
  ├─ A 超时/断开后槽释放，B 竞争成功 → 无新 Token，继续 HELLO/Connected，inProgressCount 清零
  └─ 第 3 次响应（不再退避、不再重连）→ 产生 AUTH_RETRY_EXHAUSTED 内部事件：
       清零 Token → Reconnecting；best-effort 写 .jandmac-session.retry-exhausted（仅 sessionID）
GUI: 收到单条 AUTH_IN_PROGRESS 仅记警告日志，不作废 Token、不生成新 Token（避免并发拒绝制造 Token 抖动/DoS）
     ├─ 250ms 轮询读到 retry-exhausted → 校验 sessionID + isCurrent(attempt) + 当前会话有效，删文件并去重
     ├─ 主连接已成功（AUTH_OK/SESSION_ONLINE）→ 忽略通知，不生成新 Token
     ├─ 主连接仍在认证 → 缓冲事件并等待结果（≤5s），不写 INVALIDATE、不改 Host 槽/状态/计数
     │    ├─ A 成功 → 丢弃事件，不生成新 Token
     │    └─ A 超时/断开、槽释放 → 有界重发：INVALIDATE + 新 Token/新 sessionID → §5.2 重新交付
     └─ 主连接已超时/断开、槽释放 → 同上按有界重发预算（每 start() 至多 1 次）生成新 Token；耗尽 → .failed
```

- **Token**：前 3 次 `AUTH_IN_PROGRESS` 响应**可复用同一 Token**（不计失败次数；计数定义见 §3.5：首次计入、3 次响应上限、2 次 1s 退避、第 3 次响应即耗尽）；主连接成功或重试耗尽且槽释放后**由 GUI 决定是否新 Token**（主连接已成功 / 槽释放后重试成功均不生成新 Token，第 3 次响应耗尽且无在线会话才生成）；**认证槽**：仅在主连接超时/认证前断开后释放竞争，主连接成功后永久转绑定；**显示器**：不受影响。
- **并发连接与主连接关系**：B 表示并发竞争连接；若主连接 A 已成功并进入 `SessionOnline`，GUI 不因 B 的 `AUTH_FAILED` 或耗尽通知生成新 Token，也不会把 A 的在线会话拉下线（通知闭环详见 §3.5）。

### G. Token 交付成功但 Android 未及时发起连接

```text
Host Token = Delivered（TTL 30s 计时中），无认证连接，无显示/采集/编码副作用
GUI phase = .starting("等待手机端认证…")
  ├─ 30s TTL 到期 → Host Invalidated + stdout AUTH_TOKEN_EXPIRED
  │   → GUI stop 清理（force-stop + reverse --remove + 停 Host）→ phase .failed
  └─ 若期间有连接进入 WaitingAuth → 5s AUTH_TIMEOUT 先触发，Token 退回 Delivered，
      仍受剩余 TTL 约束，到期按上行处理
```

- **Token**：到期作废，不可复用；**显示器**：从未创建，无需清理。

### H. Token 已交付，但 TCP 连接在 AUTH 完成前断开

```text
Host: WaitingAuth/Authenticating 断开 → 释放认证槽，Token 退回 Delivered，failureCount 不变
      无显示/采集/编码副作用；若此前有宽限中的显示器，10s 定时器继续计时
Android: 若未收到 AUTH_FAILED/AUTH_TIMEOUT → 保留内存 Token，按 1s 节奏重试 AUTH（受 30s TTL）
        若收到 AUTH_TIMEOUT → 清零 Token → Reconnecting，等待 GUI 新 Token
GUI: 仅记录状态；若 30s TTL 到期 → 按场景 G 失败；若宽限期内认证成功 → 复用显示器
```

- **Token**：未收到认证错误时**可沿用同一 Token**（未比较或比较已计次，不绕过 3 次限制）；收到 `AUTH_TIMEOUT` 后**必须新 Token**；**显示器**：宽限期内复用，否则销毁。

### 时序决策汇总

| 场景 | 是否新 Token | 虚拟显示器 | 认证槽 / 失败计数 |
|---|---|---|---|
| A USB 断开重连 | 是 | 物理拔插：GUI 约 3s 检测后停止并销毁；反向通道瞬断（设备在线）：10s 内 `ensureOnline` 复用 | Token 失效（Q2：是否统一等待 10s 待决策） |
| B Android 认证后异常退出 | 是 | 10s 内复用，超时销毁 | Token 立即失效 |
| C Host 异常退出重启 | 是 | 不跨进程复用，`ensureOnline` 校验/重建 | Host Token 随进程消失 |
| D GUI 主动停止 | 是 | 销毁 | 三端清零 |
| E 收到 AUTH_FAILED | 是（GUI 有界重发 1 次） | 未建屏则无；宽限期按 10s | 失败 +1，第 3 次作废 |
| F 收到 AUTH_IN_PROGRESS | 同一 Token 前 3 次响应（首次计入、2 次 1s 退避）可复用；主连接成功或槽释放后重试成功均不生成；第 3 次响应耗尽且无在线会话时由 GUI 有界重发生成（§3.5） | 不受影响 | 不计次、不改变状态；主连接成功→后续 AUTH_FAILED，超时/断开→槽释放可竞争；耗尽通知仅 Android→GUI 内部事件 |
| G 交付后未连接 | TTL 到期作废 | 未创建 | Host 30s TTL 到期 |
| H AUTH 前断开 | 未收 AUTH 错误可复用；收 TIMEOUT 后是 | 宽限期内复用，超时销毁 | 计数不重置、槽释放 |

---

## 7. ERROR 消息处理规则

### 7.1 方向与总体约束

- 线格式严格沿用 `PROTOCOL.md` §5.11：`[u8 type][u32 length][u16 code][u16 messageLength][UTF-8 message]`，H→A 为 `0x83`，A→H 为 `0x07`，`messageLength ≤ 512`，总载荷 ≤ 516 字节；**不增加消息类型，不增加错误码，不改变 5 字节头**。
- **认证前允许发送 ERROR**：仅 H→A 的 `AUTH_REQUIRED(0x0001)`、`AUTH_FAILED(0x0002)`、`AUTH_TIMEOUT(0x0003)`、`AUTH_IN_PROGRESS(0x0004)`、`MALFORMED_MESSAGE(0x0011)`、`MESSAGE_TOO_LARGE(0x0013)`；A→H 在认证前**不允许**发送任何消息（含 `ERROR`），收到即按 `UNEXPECTED_MESSAGE(0x0012)` 或协议错误拒绝并断开，不计入失败次数。
- **ERROR 发送失败处理**：best-effort 单条同步写，超时上限 500ms；写失败只记录 token-free 状态行，立即关闭 socket 并执行资源清理，**不重试、不阻塞断线清理**、不无限排队。
- **敏感信息禁令**：`message` 仅允许固定诊断短语（如 `"auth failed"`、`"bad auth timeout"`），禁止包含 Token 字节/十六进制/Base64、屏幕内容、设备序列号；Host/GUI/Android 日志同样禁止输出 Token。

### 7.2 错误码处理矩阵

| 错误码 | 名称 | 方向 | 触发条件 | Host 动作 | Android 动作（状态转换） | GUI 通知 / 动作 |
|---|---|---|---|---|---|---|
| `0x0001` | `AUTH_REQUIRED` | H→A | 未认证连接收到 `AUTH` 以外消息 | 发 ERROR + 关连接；无副作用；不计次 | 清零 Token → `Error`（客户端状态机错误，不自动重试） | 日志错误；等待用户重启 |
| `0x0002` | `AUTH_FAILED` | H→A | Token 不匹配 / 已消费 / 已失效 | 合法不匹配计次（<3 保留 Token，=3 作废）；消费/失效 Token 不计次；发 ERROR + 关闭当前 TCP | 清零 Token → `Reconnecting`（禁止旧 Token 重连） | 有界重发新 Token 一次；耗尽 → `.failed` |
| `0x0003` | `AUTH_TIMEOUT` | H→A | accept 后 5s 内未完成认证 | 发 ERROR + 关连接；释放认证槽；不计次 | 清零 Token → `Reconnecting` | 有界重发新 Token 一次 |
| `0x0004` | `AUTH_IN_PROGRESS` | H→A | 主连接仍在认证（认证槽被占用）时的并发连接 | RejectOnly 发 ERROR + 关该连接；不计次、不改 Token 状态；主连接成功后后续连接改发 `AUTH_FAILED`，主连接超时/断开后释放槽 | `inProgressCount` 从首次尝试计入，同一 Token 上限 3 次响应：第 1/2 次响应后 1s 退避重试，第 3 次响应立即清零 Token → `Reconnecting`、产生 `AUTH_RETRY_EXHAUSTED` 内部事件并写通知文件（§3.5）；主连接成功改收 `AUTH_FAILED` 则直接清零 Token → `Reconnecting`，不写通知、不再重试 | 警告日志，**不作废 Token、不生成新 Token**；仅当收到有效 `AUTH_RETRY_EXHAUSTED` 通知且当前会话有效、主连接不在认证时按有界重发生成新 Token（§3.5） |
| `0x0010` | `UNSUPPORTED_VERSION` | H→A | `HELLO.version` 不受支持 / 旧 Host 不支持 v3 | 发 ERROR + BYE + 关连接；停流清理 | 清零 Token → `Error`（不得按 v1/v2 解析 CONFIG） | `.failed("协议版本不受支持")` |
| `0x0011` | `MALFORMED_MESSAGE` | 双向 | 长度/字段范围/尾随字节/未知类型/畸形 AUTH | 发 ERROR + 关连接；不计次；无副作用 | A→H 发送后关闭等待；H→A 收到则清零 Token → `Error` | 错误日志；`.failed` |
| `0x0012` | `UNEXPECTED_MESSAGE` | H→A | 状态矩阵不允许的消息（如未认证 `TOUCH`、重复 `HELLO`） | 发 ERROR + 关连接；不计次；无副作用 | 清零 Token → `Error` | 错误日志；`.failed` |
| `0x0013` | `MESSAGE_TOO_LARGE` | 双向 | `Length > 16 MiB`（分配前拒绝） | 不分配、发 ERROR + 关连接；不计次 | A→H 发送后关闭；H→A 收到则清零 Token → `Error` | 错误日志；`.failed` |
| `0x0020` | `DECODER_CONFIGURE_FAILED` | A→H | MediaCodec 低延迟与标准模式均配置失败 | 转发状态给 GUI；HEVC 且客户端支持 H.264 → M5-009 重建 H.264 + 新 CONFIG（同一认证连接、无需新 Token）；否则 `ERROR(INTERNAL_ERROR)` + `BYE` 终止 | 发送后等待新 CONFIG 或 BYE；BYE → `Reconnecting`+清 Token | 显示解码错误；失败终止时 `.failed` |
| `0x0021` | `DECODER_RUNTIME_FAILED` | A→H | 运行解码错误且本地重建一次仍失败 | 同 `0x0020`（M5-009 落地） | 发送后等待新 CONFIG 或 BYE | 同上 |
| `0x0030` | `ENCODER_INIT_FAILED` | H→A | VideoToolbox 创建失败（含 H.264 回退仍失败） | 发 ERROR + BYE + 停流清理；通知 GUI（M5-009） | 清零 Token → `Error` | `.failed("编码器初始化失败")` |
| `0x0031` | `ENCODER_RUNTIME_FAILED` | H→A | 运行编码失败且重建/回退失败 | 同 `0x0030`（M5-008/009） | 清零 Token → `Error` | `.failed` |
| `0x0040` | `CAPTURE_FAILED` | H→A | ScreenCaptureKit 停止/重建失败 | 发 ERROR + BYE + 停流清理；通知 GUI（M5-008） | 清零 Token → `Error` | `.failed("屏幕采集失败")` |
| `0x0041` | `DISPLAY_TERMINATED` | H→A | 虚拟显示器被系统终止且无法恢复 | 发 ERROR + BYE + 清理；通知 GUI（M5-008） | 清零 Token → `Error` | `.failed("虚拟显示器终止")` |
| `0x0050` | `INTERNAL_ERROR` | 双向 | 未归类内部失败 | H→A：发 ERROR + BYE + 清理；A→H：`ERROR` 后关闭连接、停流并通知 GUI | A→H 发送后关闭；H→A 收到则清零 Token → `Error` | `.failed` |

**Host 收到客户端 ERROR 的资源清理：** 认证前收到任何 `ERROR` → `UNEXPECTED_MESSAGE` + 关闭，不触碰 Session；认证后收到 `MALFORMED_MESSAGE/MESSAGE_TOO_LARGE/INTERNAL_ERROR` → 停止当前流、关闭连接、Token 失效（按 §4 决策 7）、通知 GUI；收到 `DECODER_*` → 先按 M5-009 回退逻辑处理，不再重试时 `ERROR + BYE` 并清理。所有清理带 `connectionID` 代际校验，旧连接回调不得影响新连接。

---

## 8. 认证前副作用隔离

认证成功前，Host 的 `AuthGate` 拦截所有入站字节流，**`Session` 不得收到任何消息**，且不得发生以下调用：

| 禁止的副作用 | 对应现有代码 | 隔离要求 |
|---|---|---|
| 创建/修改/销毁虚拟显示器 | `Session.hello`、`Session.resize`、`VirtualDisplay.create/resize/ensureOnline/destroy` | AuthGate 之后才允许 `HELLO`/`RESIZE`；GUI 排列仅在 `.running` 且虚拟屏在线时应用 |
| 启动屏幕采集 | `Session.startStream`、`Capturer.start` | 同上 |
| 初始化/启动编码器 | `Session.startStream`、`Encoder(...)` | 同上 |
| 注入触摸/键盘事件 | `Session.received(.touch)`、`InputInjector.handle` | `TOUCH` 在认证前直接 `ERROR(AUTH_REQUIRED)` + 断开，绝不调用 `injector` |
| 修改当前会话显示状态 | `Session.clientConnected` 取消 10s 移除定时器、`DisplayArranger.apply` | 仅 `clientAuthenticated(connectionID)` 可取消移除定时器；GUI `.running` 只在 Host 输出 `SESSION_ONLINE`（`HELLO` 成功且流启动成功）后设置；`AUTH_OK` 仅推进 `GuiAuthState.authenticated`，不得据此设 `.running` |
| 发送 `CONFIG/FRAME/CURSOR` | `Server.send/sendFrame` | 认证前仅允许发送 `ERROR`；`BYE` 仅在 Host 停止/显式终止时发送 |

**失败/超时/非法消息后的统一处理：** ① 发送允许的单条 `ERROR`（失败则 best-effort 记录）；② 关闭当前 TCP、释放认证槽；③ Token 按 §3.1 迁移（不计次或计次后保留/作废）；④ 不创建/不修改显示器、采集、编码、输入；⑤ Host 输出 token-free stdout 状态行；⑥ GUI 依据状态行更新日志与 `AppPhase`，Android 依据 `ERROR` 迁移状态。测试断言必须由 mock 注入验证上述零副作用（见 §9 的 T-16）。

---

## 9. 测试覆盖矩阵

基于 `docs/PROTOCOL-TEST-VECTORS.md` 的 O1–O11、N1–N24 与第 3 节分帧边界，建立 M5-007 完整测试矩阵。类型缩写：**S** = Swift 单元测试；**K** = Kotlin 单元测试；**I** = 协议集成测试（主机回环 + 模拟客户端）；**R** = OPD2413 真机测试（Android 16 / macOS 26.x Apple Silicon）。

| ID | 场景 | 关联向量 / 规则 | 测试类型 | 预期结果 |
|---|---|---|---|---|
| T-01 | 正常认证 + v3 会话 | 1.11、O9（第 1 次成功）、§2.1、§5.2 | S/K/I/R | TCP：`AUTH` → `HELLO` → `CONFIG/FRAME`（**无 `AUTH_OK` 网络消息**）；Host stdout：`AUTH_OK`（内部状态行，GUI 仍 `.starting`）→ `SESSION_ONLINE`（GUI `.running`）；Token 消费并绑定 `connectionID`；无 Token 出现在日志 |
| T-02 | 错误 Token（单次） | 5.2 规则 4、§7.2 | S/I | `ERROR(AUTH_FAILED)` + 关闭当前 TCP；`failureCount=1`；Token 保持 `Delivered`；无显示副作用 |
| T-03 | 跨连接累计失败（2 次） | O6 前 2 次、O9 | S/I | 两个先后 TCP 连接各失败一次，计数 2，重连不清零；Token 仍 `Delivered` |
| T-04 | 第 3 次失败作废 | O6 第 3 次、§4 决策 7 | S/I | 第 3 次错 Token → `ERROR(AUTH_FAILED)` + 关闭，Token `Invalidated`；随后正确 Token 也被 `AUTH_FAILED` 拒绝且不计次 |
| T-05 | 并发认证与主连接结果后续行为 | O10、§4 决策 4、§3.3 | S/I | 连接 A 占认证槽，B 被 RejectOnly `ERROR(AUTH_IN_PROGRESS)` + 关闭且不计次；① A 成功 → 后续 C 必须 `ERROR(AUTH_FAILED)`（不再 `AUTH_IN_PROGRESS`），A 不受影响；② A 超时/断开 → 槽释放，后续 C 可重新竞争并成功 |
| T-06 | 已消费 Token 重放（连接存活 & 断开后） | O7、O11、§4 决策 7 | S/I/R | 两种情形均 `ERROR(AUTH_FAILED)` + 关闭；原连接不受影响（存活时）；断开后必须 GUI 新 Token |
| T-07 | AUTH 5 秒超时 | O5、§4 决策 1 | S/I | `ERROR(AUTH_TIMEOUT)` + 关闭；不计失败次数；认证槽释放；Token 退回 `Delivered` |
| T-08 | 交错超时/断开不能绕过 3 次失败 | §4 决策 1/2、O5/O6、§4 补充决策 | I | ① 2 次格式合法但错误的 Token → `failureCount=2`（各收 `AUTH_FAILED`，Token 仍 `Delivered`）；② 中间穿插多次 5s AUTH 超时与 AUTH 完成前 TCP 断开 → 均不增加失败次数、也不重置计数（保持 2）；③ 第 3 次格式合法但错误的 Token → `failureCount=3`，`AUTH_FAILED` + Token `Invalidated`；④ 后续正确的 Token 也必须 `AUTH_FAILED` 拒绝且不计次，无最终成功绕过 |
| T-09 | AUTH 完成前 TCP 断开 | §4 决策 2、场景 H | S/I | 槽释放、Token 保持 `Delivered`、计数不变；未收 `AUTH_FAILED` 时同 Token 可重试 |
| T-10 | 畸形 AUTH（长度/method/tokenLength） | N6、§4 决策 3 | S/K/I | `ERROR(MALFORMED_MESSAGE)` + 关闭；不计失败次数；无副作用；`Length > 16 MiB` 报 `MESSAGE_TOO_LARGE` |
| T-11 | Token 绝对 TTL 30s 到期 | §4 决策 5、场景 G | S/I | 未消费 Token 到期 `Invalidated` + `AUTH_TOKEN_EXPIRED`；后续 AUTH 拒绝；已认证 Token 不受 TTL 影响 |
| T-12 | Token 交付失败（adb push/ack 超时） | §4 决策 6、§5.2 | I/R | 10s 内无匹配 ack → 本地 0600 文件、远端 token/ack 全部删除；Host 收 `INVALIDATE`；`phase = .failed`；日志无 Token |
| T-13 | Android 未确认取得 Token 即尝试连接 | §3.2、§5.2 | I/R | 未收到 `DELIVERED` 时 Host 不开放认证槽；Android 未读文件不连接；提前连接被关闭且无法认证 |
| T-14 | 重连期间旧 Token 被拒绝 | 场景 B/E、O7 | I/R | 认证成功后断开 → 旧 Token `Invalidated`；重连旧 Token 报 `AUTH_FAILED`；GUI 新 Token 后成功 |
| T-15 | Host 重启 / GUI 停止 | 场景 C/D | I/R | Host 重启：Token 随进程消失，新 Token 交付成功；GUI 停止：BYE/force-stop/reverse 清理、虚拟屏销毁、无残留 |
| T-16 | 认证前副作用隔离 | §8、O1/O2/O3/O4 | S/I/R | 模拟未认证 `HELLO/TOUCH/RESIZE/PING/KEYFRAME_REQUEST/ERROR` 与超时：全部拒绝；mock 断言 `VirtualDisplay`/`Capturer`/`Encoder`/`InputInjector` 调用次数为 0 |
| T-17 | 严格校验与分帧边界 | N1–N24、§3 分帧 | S/K | 全量 N 向量按 PROTOCOL §7 拒绝；短读/粘包/跨包/零载荷/EOF 正确分帧；不分配 >16 MiB |
| T-18 | ERROR 传递失败与敏感信息 | §7.1、§7.2 | S/I/R | 对端在 ERROR 写出前关闭 → 不阻塞清理、无崩溃；日志/ERROR 文本扫描无 Token 字节或编码串 |
| T-19 | ERROR 错误码状态转换 | §7.2 矩阵 | K/I | Android 对 `AUTH_REQUIRED/AUTH_FAILED/AUTH_TIMEOUT/AUTH_IN_PROGRESS/UNSUPPORTED_VERSION/MALFORMED_MESSAGE/UNEXPECTED_MESSAGE/MESSAGE_TOO_LARGE/BYE/ENCODER_*/CAPTURE_FAILED/DISPLAY_TERMINATED/INTERNAL_ERROR` 按矩阵迁移；Host 对 `DECODER_*` 按 M5-009 处理 |
| T-20 | 场景 F：AUTH_IN_PROGRESS 计数（无 off-by-one）与主连接结果后续行为 | §3.3、§3.5、§6-F、O10 | K/I | 主连接 A 认证中：B 首次连接尝试即计入 `inProgressCount=1`（无额外赠送尝试）；第 1、2 次 `AUTH_IN_PROGRESS` 响应均保留 Token、关闭连接、1s 退避后重发 `AUTH`（全程仅 2 次退避），不计失败次数、Host Token 状态与槽不变，**不写耗尽通知**；**第 3 次响应**立即清零 Token → `Reconnecting`、产生 `AUTH_RETRY_EXHAUSTED` 内部事件并写通知文件，**不再退避/重连**（验收恰好 3 次响应、3 次认证连接尝试、不发生第 4 次连接）；A 成功 → 后续改收 `AUTH_FAILED`，**不触发新 Token 生成**、不写耗尽通知；A 超时/断开 → 槽释放，B 竞争成功 → **不触发新 Token 生成**、继续 HELLO/Connected 并清零 `inProgressCount` |
| T-21 | 10s 宽限与新 Token 交付协同 | 场景 A/B/H | I/R | 认证后断开 10s 内完成新 Token 交付与认证 → `ensureOnline` 复用虚拟屏；超时销毁 |
| T-22 | CONFIG 布局协商 | PROTOCOL §3.1、§5.3、N7/N16/N17 | S/K/I | v3 认证路径按 v3 解析；旧 Host 不支持 AUTH 时 Android 报明确错误，不按本地常量误解析 |
| T-23 | GUI `.running` 时机（AUTHENTICATED vs SESSION_ONLINE） | §2.1、§3.2、§8、§12 | S/I/R | `AUTH_OK` 后 `GuiAuthState.authenticated` 且 `phase` 仍 `.starting`；`HELLO` 校验失败或 `startStream()` 失败不输出 `SESSION_ONLINE`、不进入 `.running`；仅 `SESSION_ONLINE` 且 `isCurrent(attempt)` 有效时设 `.running` 并应用排列；过期 generation 回调被忽略 |
| T-24 | `AUTH_RETRY_EXHAUSTED` 通知闭环与新 Token 生成 | §3.2、§3.5、§5.1、§5.3、§6-F、§7.2 | S/K/I/R | **恰好第 3 次 `AUTH_IN_PROGRESS` 响应**（第 1、2 次均不触发）后 Android 产生 `AUTH_RETRY_EXHAUSTED`、清零 Token 并 best-effort 写仅含 `sessionID` 的通知文件（无 Token）；GUI 250ms 轮询校验 `sessionID` + `isCurrent(attempt)` + 当前会话有效后删文件并去重；主连接已成功 → 忽略、不生成新 Token；主连接仍在认证 → 缓冲并等待结果（≤5s），期间不写 `INVALIDATE`、不改 Host 认证槽/Token 状态/失败计数，A 成功则丢弃，A 超时/断开槽释放且预算未耗尽 → 作废旧 Token、`bumpGeneration()` 生成新 `attempt`/新 `sessionID` 并按 §5.3 重新交付；预算耗尽 → `.failed`；通知写/读失败由 30s TTL 到期兜底；**新 Token 生成后旧 `attempt` 的 ack/通知轮询与 Host stdout 迟到回调被 `isCurrent(attempt)` 忽略，不改新 Token/新状态** |
| T-25 | 旧 generation、重复通知与重发预算隔离 | §3.5、§5.3 | S/I | 旧 `sessionID`/旧 generation 通知文件被删除并忽略，**旧 sessionID 通知不能影响新 Token**、不写 `INVALIDATE`、不影响新会话；同一 `(sessionID, generation)` 重复通知被去重，不重复生成 Token；旧 `attempt` 的 Host stdout 迟到回调不修改新 Token、新状态或触发第二次重发；**`bumpGeneration()` 不重置有界重发预算**（预算按每次 `start()` 最多 1 次、绑定 `start()` 而非 `attempt`，同一 `start()` 内新 generation 的后续耗尽/失败不再重发） |

**测试落地要求：** Swift 侧覆盖 T-01..T-11、T-14..T-19、T-21..T-25 的协议与 AuthGate 单元测试（不启动真实显示器/采集）；Kotlin 侧覆盖 T-01、T-10、T-17、T-19、T-20、T-22、T-24（耗尽事件与通知写入）；集成测试用主机回环模拟客户端覆盖 T-01..T-11、T-14、T-16、T-18、T-20、T-21、T-23..T-25；OPD2413 真机覆盖 T-01、T-06、T-12..T-15、T-18、T-21、T-23、T-24（通知文件读写权限与 250ms 轮询）及 USB 稳定性。实现后同步更新 `PROTOCOL-TEST-VECTORS.md` 的状态标记。

---

## 10. 尚未解决的问题与需人工决策事项

| # | 问题 | 当前冻结处理 | 需人工决策 / 验证 |
|---|---|---|---|
| Q1 | **新决策已由 M5-007B/C/D 落地**：AUTH 超时与 AUTH 前断开不计失败次数；新增 `TokenTTL=30s`、`TokenDeliveryTimeout=10s`；`AUTH_IN_PROGRESS` 同一 Token 最多 3 次响应（首次尝试计入、2 次 1s 退避，第 3 次响应即耗尽，§3.5） | 作为 M5-007A 推荐决策写入本文；均属 M0-004 明确留待 M5-007 的开放项，未修改已确认决策；本次仅澄清计数语义，不改变“3 次拒绝耗尽”的原意图 | 已实施并通过自动化测试；Q2/Q3 仍待人工决策/真机证据 |
| Q2 | **USB 10s 宽限适用范围（需项目负责人决策）**：物理 USB 拔插后 GUI 约 3s 检测并结束会话（`AppState.applyScan` 1.5s×2≈3s 现有行为），而 Host 已认证 TCP 断开后保留 10s 虚拟显示器宽限 | **不修改现有 GUI 设备丢失检测行为**：物理拔插（`adb devices` 丢失 `activeSerial`）约 3s 停止、销毁显示器、必须新 Token；反向通道瞬断但设备仍在线时才使用 Host 10s 宽限。两者分属 ADB 设备在线性检测与 TCP 会话宽限，适用条件不同，物理拔插不等待 10s（见 §6-A） | 是否让物理 USB 拔插也等待完整 10s（属 GUI 设备丢失检测行为变更，不得擅自改变 M0-003 已确认决策） |
| Q3 | `/sdcard/Android/data/dev.jandmac/files/` 在 OPD2413（Android 16）上 `adb push`、应用读删、ack 文件 `adb shell cat/rm` 权限 | 采用 `ARCHITECTURE.md` §6.3 既有目录方案 + ack 文件 | M5-007C/D 真机验证；若 `adb shell` 无法读写 ack，需人工选择替代确认方式（不新增 IPC 框架） |
| Q4 | 未认证连接的轻度 DoS（占用 5s 认证槽、拒绝并发可达 5s 延迟） | 单认证槽 + 5s 超时 + 30s TTL + RejectOnly 上限；不加全局速率限制 | 视 M5-008/M5-010 真机表现决定是否增加简单速率限制 |
| Q5 | Host 异常退出后虚拟显示器残留与 `ensureOnline` 校验 | 沿用现有机制，不新增抽象 | M5-008 会话状态机统一处理 |
| Q6 | 旧 v1/v2 best-effort 兼容路径与强制 AUTH 的关系 | Host 载入 Token 的 V1 GUI 会话**强制 AUTH**，不启用无认证旧路径；旧路径仅在无 Token 的独立 best-effort 调试模式存在，须测试向量验证后才可声称支持，且不得绕过认证 | 若需保留旧客户端兼容声明，须在 M5-007D 补测试向量并由所有者确认 |

---

## 11. 与 M0-003 / M0-004 已确认决策的一致性检查

| 已确认决策 | M5-007A 设计 | 一致性 |
|---|---|---|
| D1 5 字节头 `Type u8 + Length u32 大端 + Payload`，16 MiB 上限 | 完全沿用，未改帧格式 | 一致 |
| D2 v3↔v3 正式基线；Android 不按本地常量猜 CONFIG 布局 | v3 路径强制 AUTH；T-22 覆盖旧 Host 拒绝 | 一致 |
| D3 `CONFIG`/`FRAME` 最小模型，无通用 ACK，解码 configure 失败必须反馈 | 沿用；`ERROR` 反馈路径明确，H.264 回退属 M5-009 | 一致 |
| D4 `AUTH`/`ERROR` V1 必须；不增加其他消息 | 未新增消息类型或错误码 | 一致 |
| D5 每会话 32B CSPRNG Token、认证前无副作用、断开/停止失效、不进日志/argv | §3.1/§5/§8 全部落实 | 一致 |
| D6 严格校验与测试向量 | T-17 覆盖 N1–N24 与分帧边界 | 一致 |
| D7 保留 10s 宽限、1s 重连、`ensureOnline`；故障检测/清理/通知 | §4/§6 逐场景协调；物理拔插约 3s GUI 检测与 10s 宽限的适用范围见 §6-A、§10 Q2，现状不变；异常恢复状态机属 M5-008 | 一致 |
| D8 HEVC 优先、H.264 兜底与失败反馈 | 解码失败 `ERROR` 路径在 §7.2 明确，回退实现属 M5-009 | 一致 |
| D9 不实现 Wi-Fi/UDP/通用 Transport 抽象；GUI 唯一调用 adb | 仅复用 stdin 管道与 adb；Host 不调用 adb | 一致 |
| D10 独立 SwiftUI 窗口；Android 最小状态 UI；Host 侧手势识别 | GUI 沿用 `AppPhase`；Android 五态定义对应 D10；输入分工不变 | 一致 |
| D11 macOS 26.x Apple Silicon + Android 16 OPD2413 基线 | 真机测试均在此基线 | 一致 |
| `PROTOCOL.md` §5.2 / §5.2.1 已确认规则（3 次失败、跨 TCP 累计、并发不计次、AUTH 5s、成功即消费、认证后断开失效） | 全部保留；仅补齐文档留待 M5-007 的超时计次、TTL、交付超时、确认机制 | 一致 |
| **变更建议** | **无。** 历次审核修订（T-08、AUTH_OK 语义、GUI running 时机、AUTH_IN_PROGRESS 后续行为、3s vs 10s 适用范围、GUI `Delivered` 状态冲突修正与 `AUTH_RETRY_EXHAUSTED` 内部通知闭环、`AUTH_IN_PROGRESS` 计数定义与 generation/attempt 生命周期澄清）均为文档级澄清/内部编排细化，未修改线格式、未新增 TCP 消息类型/错误码、未引入新 IPC 框架、未改变 M0-003/M0-004 已确认决策。若 Q1 任一新决策或 Q2 GUI 行为变更未被批准，应在进入 M5-007B 前提出 | — |

---

## 12. 后续实现依赖关系（M5-007B / C / D）

```text
M5-007A（本文：2026-12-30 设计冻结；B/C/D 源码已落地于 f77cced，真机验收待 M5-007D）
        │
        ├──> M5-007B：协议层与 AUTH 核心（DONE，源码与自动化测试通过）
        │      · Swift/Kotlin 严格校验 + AUTH/ERROR 编解码 + 测试向量自动化
        │      · Host AuthGate / TokenEntry / RejectOnly / 认证槽 / 5s 超时 / stdout 状态行
        │      · Android AUTH 首发、ERROR 解析、CONFIG 布局协商、认证阶段 5s 读超时
        │      · 单元测试 T-01..T-11、T-16..T-19、T-22、T-23 的 Host 状态行部分（纯协议/内存，不碰真实显示器）
        │
        ├──> M5-007C：Token 安全交付与三端编排（DONE，源码与自动化测试通过）
        │      · GUI CSPRNG + stdin 管道（HostProcess）+ `DELIVERED/INVALIDATE`
        │      · GUI 0600 临时文件 + adb push + ack 轮询 + 10s 交付超时 + 有界重发
        │      · Android onCreate Token 读取/删除/ack + 内存清零
        │      · Android `AUTH_RETRY_EXHAUSTED` 内部事件与文件通知 + GUI 代际去重与门控重发（§3.5）
        │      · GUI `GuiAuthState` 与 `AppPhase` 集成、场景 A–H 编排
        │
        └──> M5-007D：协议集成与 OPD2413 真机验收（源码 DONE，真机场景 A–H 待验收）
               · 主机回环集成测试 + 真机场景 A–H、O1–O11/N1–N24、日志 Token 扫描
               · T-20/T-24/T-25 并发与耗尽通知闭环测试
               · 更新 PROTOCOL.md / ARCHITECTURE.md / TEST-VECTORS.md 状态标记
                       │
                       ├──> M5-008：会话状态机、异常恢复、有界队列、Android 状态 UI
                       └──> M5-009：HEVC→H.264 回退、解码失败反馈、基础能力校验
```

**依赖约束（设计记录，现行实现约束以 `docs/PROTOCOL.md` / `docs/ARCHITECTURE.md` 为准）：** M5-007B 不得把 `AUTH_OK` 实现为 TCP 网络消息（它只是 Host stdout 内部状态行）；M5-007B/C 不得以 `AUTH_OK` 设置 GUI `.running`，只有 `SESSION_ONLINE`（`HELLO` 成功且流启动成功）且 `isCurrent(attempt)` 有效时才能进入 `.running`；M5-007C 不得绕过 Host 的 `Delivered` 门，也不得修改现有 GUI USB 设备丢失检测阈值（Q2 待决策）；M5-007D 真机验收完成前不得在发布说明中声称 V1 认证已通过平台验收。
