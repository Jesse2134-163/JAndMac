# JAndMac 协议测试向量（V1 基线）

**状态：** Git `main` `355a32c` 的测试向量与自动化覆盖（2026-12-31 实测：Host XCTest 106/106、GUI XCTest 138/138、Android JUnit4 104/104，合计 348 用例全通过）。M5-007B/C/D 三端 AUTH/ERROR、Host `AuthGate`、GUI Token 交付与状态机、Android Token 文件/AUTH 首发/retry-exhausted 通知均已落地并有自动化测试；Host 认证后消息顺序状态机（`awaitingHello/awaitingConfig/streaming`，O3/O4/O8）与 T-18 的进程级 SIGPIPE 防护已在 `f5a934d` 补齐；审计 E.2（`355a32c`）完成 Android 全量入站严格 `parseHostMessage` + 严格分帧（含 7 项稳态畸形消息拒绝用例）、双端坐标归一化向量与 `MoveCoalescer` 触控合并测试，以及 `CursorTracker.forceSend()`/`displayPoint` 用例。**M5-007D 真机验收主体已于 2026-12-31 在 OPD2413 执行并通过（O1–O11/T-16 向量 13/13、T-01/T-06/T-13–T-15/T-18/T-21/T-24 Android 侧、日志零明文 Token、E.1 硬件复核；E.2 探针：60/90/120 Hz 会话刷新、光标重发 + PopupWindow dismiss、短滑终点精度、正常会话严格入站无拒收）；仍余 T-12/T-23/T-24 的 GUI 交互侧仅由 GUI 单测覆盖，不得据此宣称 V1 平台认证已通过 M5-010 汇总验收。**
**协议规范：** [`docs/PROTOCOL.md`](PROTOCOL.md)  
**决策依据：** [`docs/adr/0001-v1-technical-baseline.md`](adr/0001-v1-technical-baseline.md)  
**实现设计与测试覆盖矩阵：** [`docs/M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md`](M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md)（§9 覆盖矩阵 T-01–T-25）

> 说明：
> - 所有十六进制字节按线上顺序书写，多字节整数为大端。
> - 标注【已实现】的合法消息两端可以收发；`AUTH`/`ERROR` 已在 **M5-007B-02 双端协议层**实现（编解码/严格校验/分帧），M5-007B-03 起 **Host 侧 `Server`+`AuthGate` 已强制 AUTH**，M5-007C 起 **GUI 侧 Token 生成/stdin 交付/ACK/状态机已接入**，M5-007D 起 **Android Token 文件读取/ACK 与 `Connection.kt` AUTH 首发已接入**。
> - 标注【拒绝】的向量已在双端协议层与 Host 连接层自动化测试中按预期拒绝（长度、字段范围、尾随字节、方向、UTF-8、分帧边界）；消息顺序/状态向量 O1–O11 已在 Host `AuthGate`/连接层顺序状态机与集成测试覆盖，并在 2026-12-31 OPD2413 验收轮对部署的 Release Host 实测 13/13 通过（O3/O4/O8 的缺陷在 `f5a934d` 修复后复验）；Android 全部入站路径（首条与稳态）已在审计 E.2（`355a32c`）统一接入严格 `parseHostMessage` + 严格分帧，畸形稳态消息终结连接且不重连（7 项专用用例）。
> - 字节串中的换行仅用于阅读分组；实际传输为连续字节流。

---

## 1. 合法消息向量

### 1.1 `HELLO` v3【已实现；V1 正式路径】

字段：`version=3`、`width=2400 (0x0960)`、`height=3392 (0x0D40)`、`dpi=420 (0x01A4)`、`maxFps=144 (0x90)`、`codecMask=3`、`capabilities=1`；载荷 11 字节（`0x0000000B`）。

```text
01 00 00 00 0B 00 03 09 60 0D 40 01 A4 90 03 01
```

### 1.2 `HELLO` v2 / v1【V1 正式产品不再承诺；纯协议层必须拒绝，返回 `UNSUPPORTED_VERSION`】

v2（载荷 11 字节；`version=2`）：

```text
01 00 00 00 0B 00 02 09 60 0D 40 01 A4 90 03 01
```

v1（载荷 10 字节；`version=1`，无 `capabilities` 字节）：

```text
01 00 00 00 0A 00 01 09 60 0D 40 01 A4 90 03
```

### 1.3 `RESIZE`【已实现】

`width=3392 (0x0D40)`、`height=2400 (0x0960)`、`dpi=420 (0x01A4)`；载荷 6 字节。

```text
02 00 00 00 06 0D 40 09 60 01 A4
```

### 1.4 `TOUCH`【已实现】

`action=0 (down)`、`pointerId=0`、`pointerCount=1`、`x=0x8000`、`y=0x4000`；载荷 7 字节。

```text
03 00 00 00 07 00 00 01 80 00 40 00
```

### 1.5 `KEYFRAME_REQUEST`【已实现】

载荷 0 字节。

```text
04 00 00 00 00
```

### 1.6 `PING` / `PONG`【已实现】

`monotonicMicros = 1,000,000 (0x00000000000F4240)`；载荷 8 字节。

```text
PING: 05 00 00 00 08 00 00 00 00 00 0F 42 40
PONG: 85 00 00 00 08 00 00 00 00 00 0F 42 40
```

### 1.7 `CONFIG` v3【已实现；V1 正式基线】

字段：`codec=2 (HEVC)`、`width=2400 (0x0960)`、`height=3392 (0x0D40)`、`fps=60 (0x3C)`、`displayWidthPt=914 (0x0392)`、`displayHeightPt=1292 (0x050C)`；参数集示例 8 字节 `00 00 00 01 40 01 0C 01`；载荷 `10+8=18 (0x12)` 字节。

```text
81 00 00 00 12 02 09 60 0D 40 3C 03 92 05 0C 00 00 00 01 40 01 0C 01
```

> `displayWpt/displayHpt` 为示例值（2400×3392 @420 dpi 的近似点尺寸）。v3 的 `pt` 字段允许为 0（未知）。

### 1.8 `FRAME`【已实现；V1 保持最小模型】

`keyframe=1`、`ptsMicros=1,000,000 (0x00000000000F4240)`、访问单元示例 6 字节 `00 00 00 01 26 01`；载荷 `9+6=15 (0x0F)` 字节。

```text
82 00 00 00 0F 01 00 00 00 00 00 0F 42 40 00 00 00 01 26 01
```

### 1.9 `BYE`【已实现】

载荷 0 字节。

```text
86 00 00 00 00
```

### 1.10 `CURSOR`【已实现】

`visible=1`、`shape=0`（深色箭头）、`x=0x8000`、`y=0x4000`；载荷 6 字节。

```text
87 00 00 00 06 01 00 80 00 40 00
```

### 1.11 `AUTH`【双端协议层与三端连接层已实现并自动化验证；真机验收待 M5-007D】

`method=1`、`tokenLength=32 (0x0020)`、token 示例 `00 01 ... 1F`（32 字节）；载荷 `3+32=35 (0x23)` 字节。

```text
06 00 00 00 23 01 00 20 00 01 02 03 04 05 06 07 08 09 0A 0B 0C 0D 0E 0F 10 11 12 13 14 15 16 17 18 19 1A 1B 1C 1D 1E 1F
```

### 1.12 `ERROR`【双端协议层与认证/协议错误路径已实现并自动化验证；解码/编码器反馈待 M5-009】

Host → Android：`code=0x0002 (AUTH_FAILED)`、消息 `"auth failed"`（11 = `0x000B` 字节）；载荷 `4+11=15 (0x0F)` 字节：

```text
83 00 00 00 0F 00 02 00 0B 61 75 74 68 20 66 61 69 6C 65 64
```

Android → Host：`code=0x0020 (DECODER_CONFIGURE_FAILED)`、消息 `"avc configure failed"`（20 = `0x0014` 字节）；载荷 `4+20=24 (0x18)` 字节：

```text
07 00 00 00 18 00 20 00 14 61 76 63 20 63 6F 6E 66 69 67 75 72 65 20 66 61 69 6C 65 64
```

---

## 2. 非法/边界向量（V1 拒绝行为）

通用期望：能判断连接仍可信时发送 `ERROR(MALFORMED_MESSAGE 0x0011 / MESSAGE_TOO_LARGE 0x0013 / UNSUPPORTED_VERSION 0x0010)` 后关闭；不能判断时直接关闭并清理资源；不得崩溃、不得分配超过 16 MiB 的缓冲区、不得进入显示/采集/输入路径。

| ID | 输入（十六进制） | 违规点 | 期望 |
|---|---|---|---|
| N1 | `01 00 00 00` | 不足 5 字节的消息头，连接关闭/EOF | 断开并清理 |
| N2 | `01 01 00 00 01 ...` | `Length = 0x01000001 = 16,777,217 > 16 MiB` | 不分配、拒绝并断开；`ERROR(MESSAGE_TOO_LARGE)`（若可写） |
| N3 | `03 00 00 00 07 00 00 01 80 00 40`（只给 6 字节载荷后 EOF） | `TOUCH` 声明 7 字节但只收到 6 字节 | 读取失败/EOF，断开清理 |
| N4 | `01 00 00 00 0C 00 03 09 60 0D 40 01 A4 90 03 01 FF` | `HELLO` v3 固定 11 字节却多出尾随字节 `FF` | 拒绝（尾随字节），`ERROR(MALFORMED_MESSAGE)` + 断开 |
| N5 | `99 00 00 00 00` | 未知消息类型 `0x99` | 拒绝并断开 |
| N6 | `06 00 00 00 00`（在未认证连接上） | `AUTH` 载荷长度 0（method/tokenLength 缺失）或任何非 35 字节 `AUTH` | 拒绝并断开 |
| N7 | `01 00 00 00 0B 00 04 09 60 0D 40 01 A4 90 03 01` | `HELLO.version = 4` 不受支持 | 拒绝：`ERROR(UNSUPPORTED_VERSION)`（或 `BYE`）并断开 |
| N8 | `01 00 00 00 0B 00 03 00 00 0D 40 01 A4 90 03 01` | `HELLO.width = 0`（范围外） | 拒绝（`MALFORMED_MESSAGE`）并断开，不得建屏 |
| N9 | `01 00 00 00 0B 00 03 09 60 0D 40 01 A4 90 00 01` | `codecMask = 0`（未声明任何解码能力） | 拒绝并断开 |
| N10 | `01 00 00 00 0B 00 03 09 60 0D 40 01 A4 90 03 03` | `capabilities` 未知位（bit1）被置位 | 拒绝（V1 保留位必须为 0） |
| N11 | `02 00 00 00 06 0D 40 09 60 00 00` | `RESIZE.dpi = 0`（范围外） | 拒绝并断开 |
| N12 | `03 00 00 00 07 04 00 01 80 00 40 00` | `TOUCH.action = 4`（允许 0..3） | 拒绝并断开 |
| N13 | `03 00 00 00 07 00 00 00 80 00 40 00` | `TOUCH.pointerCount = 0`（允许 1..10） | 拒绝并断开 |
| N14 | `04 00 00 00 01 00` | `KEYFRAME_REQUEST` 必须 0 字节载荷 | 拒绝并断开 |
| N15 | `05 00 00 00 04 00 00 00 01` | `PING` 载荷 4 字节（必须 8） | 拒绝并断开 |
| N16 | `81 00 00 00 0A 02 09 60 0D 40 3C 03 92 05 0C` | v3 `CONFIG` 缺参数集（长度仅 10，最小 11） | 拒绝并断开 |
| N17 | `81 00 00 00 12 03 09 60 0D 40 3C 03 92 05 0C 00 00 00 01 40 01 0C 01` | `CONFIG.codec = 3`（仅 1/2） | 拒绝并断开 |
| N18 | `82 00 00 00 09 01 00 00 00 00 00 0F 42 40` | `FRAME` 无访问单元（仅 9 字节，最小 10） | 拒绝并断开 |
| N19 | `82 00 00 00 0F 02 00 00 00 00 00 0F 42 40 00 00 00 01 26 01` | `FRAME.keyframe = 2`（仅 0/1） | 拒绝并断开 |
| N20 | `87 00 00 00 06 02 00 80 00 40 00` | `CURSOR.visible = 2`（仅 0/1） | 拒绝并断开 |
| N21 | `87 00 00 00 06 01 02 80 00 40 00` | `CURSOR.shape = 2`（仅 0/1） | 拒绝并断开 |
| N22 | `83 00 00 00 04 00 02 00 05` | `ERROR` 声明消息长度 5 但只有 0 字节（长度不一致/尾随缺失） | 拒绝并断开 |
| N23 | `83 00 00 00 04 00 99 00 00` | `ERROR.code = 0x0099` 未定义错误码 | 按协议错误拒绝 |
| N24 | `07 00 00 00 18 00 20 00 FF ...` | `ERROR.messageLength` 与实际长度不符（>512 或超载荷） | 拒绝并断开 |

### 2.1 消息顺序/状态向量（V1 目标）

| ID | 场景 | 输入 | 期望 |
|---|---|---|---|
| O1 | 连接后未发 `AUTH` 直接发 `HELLO` | `01 00 00 00 0B ...` | `ERROR(AUTH_REQUIRED 0x0001)` 并断开；不得建屏/编码/输入 |
| O2 | 未认证连接发 `TOUCH` | `03 00 00 00 07 00 00 01 80 00 40 00` | `ERROR(AUTH_REQUIRED)` 并断开；不得注入鼠标 |
| O3 | `AUTH` 后未发 `HELLO` 直接发 `RESIZE`/`TOUCH` | `02 ...` / `03 ...` | 拒绝（`UNEXPECTED_MESSAGE 0x0012`）并清理 |
| O4 | 流未建立（未收到 `CONFIG`）即发 `TOUCH` | `03 ...` | V1 拒绝并报错（不得注入） |
| O5 | 连接后 5 秒内未完成 `AUTH` | （无消息） | `ERROR(AUTH_TIMEOUT 0x0003)` 并断开；M5-007A 决策（已落地源码）：不计入 Token 失败次数，但 `failureCount` 跨连接单调不重置，不得绕过 3 次失败限制（交错序列见 §2.1 与 T-08） |
| O6 | 同一 Token 在 3 个先后 TCP 连接上提交错误 `AUTH`（失败次数跨 TCP 连接累计） | 错误 token 的 `AUTH`（每次失败后 Host 关闭当前 TCP，客户端重新连接再试）×3 | 前 2 次各返回 `ERROR(AUTH_FAILED 0x0002)` 并只关闭当前连接，Token 保持 `Delivered`、失败次数保留并累计（重新连接不清零）；第 3 次返回 `ERROR(AUTH_FAILED)` + 关闭，Token 立即作废（`Invalidated`），后续即使正确 token 也拒绝，需 GUI 重新下发 |
| O7 | 认证成功后连接断开，重连复用已消费的旧 Token | 旧 token 的 `AUTH`（认证已成功过，断线后重连） | 认证成功后的断开使旧 Token 立即失效；重连提交旧 token 返回 `ERROR(AUTH_FAILED)` 并关闭，不得用旧 token 建立会话，需 GUI 新 Token 并重新 `AUTH` |
| O8 | 重复 `HELLO`（流已建立后） | `01 ...` | `ERROR(UNEXPECTED_MESSAGE)` 并断开/清理（不重复建屏） |
| O9 | 同一 Token 失败 2 次后（未作废），在新连接提交正确 Token | 错误 `AUTH` ×2（2 个连接，分别失败关闭）→ 新连接正确 `AUTH` | 第 3 次尝试提交正确 Token：认证成功，Token 消费（`Authenticated`）并可继续 `HELLO`；若第 3 次尝试提交错误 Token 则累计第 3 次失败，Token 作废（`Invalidated`） |
| O10 | 并发认证：连接 A 处于 `Authenticating`（已连接、尚未完成认证）时连接 B 尝试使用同一 Token | 连接 A 保持未完成 `AUTH`；连接 B 连接（或发送相同 Token 的 `AUTH`） | Host 拒绝并发连接 B：`ERROR(AUTH_IN_PROGRESS 0x0004)` 并关闭 B；不计入该 Token 失败次数，不改变 Token 状态，不影响连接 A 继续认证成功；不能通过并发连接获得额外尝试次数。**后续行为：** A 认证成功 → 所有后续连接一律 `ERROR(AUTH_FAILED 0x0002)`（不再 `AUTH_IN_PROGRESS`）；A 5s 超时或认证完成前断开 → 释放认证槽、Token 退回 `Delivered`（计数不重置），后续连接重新竞争（对应 T-05、T-20） |
| O11 | 认证成功后（`Authenticated`，连接仍存活），另一连接复用同一 Token | 新连接发送同一 Token 的 `AUTH` | 拒绝并关闭：`ERROR(AUTH_FAILED 0x0002)`（已消费 Token 不可复用）；原连接不受影响，Token 仍绑定原连接 |

> O1–O11 已由 M5-007B/C/D 在 Host `AuthGate`、GUI 与 Android AUTH 首发连接层落地并通过自动化测试；`f5a934d` 在 Host `Server.swift` 补齐认证后顺序状态机（已认证未 HELLO 只允许 HELLO/PING；已 HELLO 未 CONFIG 时 RESIZE 改变尺寸重返等待 CONFIG，TOUCH/KEYFRAME_REQUEST 拒绝；收到 CONFIG 后重复 HELLO 拒绝），违规统一回 `ERROR(UNEXPECTED_MESSAGE 0x0012)` 并在错误帧刷出后关闭；2026-12-31 OPD2413 验收轮实测 O1–O11 全部通过（O8 在 3 秒建流窗口内需 PING 保活，测试脚本按真实客户端 1s PING 节奏）。Android 全部入站路径自审计 E.2（`355a32c`）起走严格 `parseHostMessage` + 严格分帧，畸形稳态消息终结连接且不重连。Token 状态与生命周期规则见 `docs/PROTOCOL.md` §5.2、§5.2.1。

**组合交错序列说明（对应 T-08，基于 O5 / O6 / O9）：**

1. 连接 1、连接 2 先后提交格式合法（`method=1`、`tokenLength=32`）但错误的 `AUTH` → 各返回 `ERROR(AUTH_FAILED 0x0002)` 并关闭当前 TCP；`failureCount = 2`，Token 保持 `Delivered`。
2. 中间穿插任意次 5 秒 AUTH 超时（不发或发不完整 `AUTH`，对应 O5）与 AUTH 完成前 TCP 断开 → 均释放认证槽，**不增加失败次数、也不重置计数**（仍为 2）。
3. 连接 3 提交第 3 次格式合法但错误的 `AUTH` → `ERROR(AUTH_FAILED)` + 关闭连接；`failureCount = 3`，Token 立即 `Invalidated`。
4. 后续连接提交正确 `AUTH` → 仍以 `ERROR(AUTH_FAILED)` 拒绝并关闭，不计次、状态保持 `Invalidated`；必须由 GUI 生成并安全下发新 Token。

**`AUTH_OK` 语义说明（对应 T-01 / T-23）：** 本协议**没有 `AUTH_OK` 网络消息**；`AUTH_OK` 与 `SESSION_ONLINE` 仅为 Host stdout → GUI 的 token-free 内部状态行。TCP 上认证成功后 Android 直接发送 `HELLO`（§1.1），Host 不发送认证成功 ACK；GUI 仅在 `SESSION_ONLINE` 后设置 `phase = .running`。

---

## 3. TCP 字节流分帧边界向量

实现分帧读取时必须处理（可用同一合法 `HELLO` v3 与 `TOUCH` 字节流测试）：

1. **短读头部**：`01 00`、随后 `00 00 0B`、随后 11 字节载荷。
2. **短读载荷**：先发 5 字节头，载荷每次 1 字节到达。
3. **粘包**：一次 `recv` 同时包含 `HELLO v3 + RESIZE` 两条消息（按顺序解析、不得把第二条头当作载荷）。
4. **跨包**：`TOUCH` 消息被拆成 5 字节头 + 前 2 字节载荷 + 后 5 字节载荷。
5. **零载荷消息**：`KEYFRAME_REQUEST`、`BYE` 紧跟下一条消息（不得多读/少读）。
6. **超过上限**：头部 `Length = 0x01000000`（恰好 16 MiB，合法边界，若真有缓冲区）与 `0x01000001`（超限拒绝）的区别；测试时应避免实际分配巨大载荷，可在读取前判定。
7. **EOF/半包**：任意位置对端关闭，读循环必须退出、关闭 socket、清理会话资源，不能死循环或泄漏。

---

## 4. 自动化测试落地要求（M5-007 任务）

**自动化基线（Git `355a32c`，2026-12-31 实测）：** Swift `host-mac/Tests/JAndMacProtocolTests/`（106/106，含 E.1 写队列合并/上界/优先级、写超时、TOUCH 代际/bounds 用例，`f5a934d` 新增的 9 项认证后顺序状态机 O3/O4/O8/重复 AUTH 用例与 T-18 RST 回归用例，以及 E.2 新增的 `CursorAndCoordinateTests` 3 项：`normalizedU16` 向量、`displayPoint` 反归一化、`forceSend` 重发未变指针状态；XCTest，`swift test --package-path host-mac --disable-sandbox`）、`gui-mac/Tests/JAndMacGUITests/`（138/138，含 `420fccd` 新增的 11 项 adb server 轮询重启策略用例，`swift test --package-path gui-mac --disable-sandbox`）；Kotlin `client-android/app/src/test/java/dev/jandmac/`（104/104，含 `RESIZE` 清除 `streamStarted` 直到下一 `CONFIG` 的用例、E.2 新增的 7 项稳态严格校验/畸形拒绝用例、`TouchNormalizationTest` 3 项双端归一化向量、`TouchCoalescingTest` 8 项节流/尾随/drain/reset/指针切换/高频突发用例，JUnit4，`:app:testDebugUnitTest`）。覆盖 1.1–1.12、1.2 拒绝、N1–N24、AUTH 固定 Token 双端逐字节一致、ERROR 长度 0/512/513 与非法 UTF-8、头大小端、零载荷、16 MiB 边界与超限、短读/粘包/跨包/EOF、未知类型、尾随字节与全部字段边界；Host `AuthGate`/回环集成与真实子进程 Token 重发、GUI `GuiAuthSession`/状态行、`HostProcess` 管道、Android `SessionTokenFile`/`AndroidAuthState`/`ConnectionAuth` 均有专门测试。**2026-12-31 OPD2413 真机验收：O1–O11/T-16 向量 13/13、T-01/T-06/T-13–T-15/T-18/T-21/T-24 Android 侧、日志零明文 Token、E.1 光标/触摸/旋转实测通过；E.2 探针实测 60/90/120 Hz 虚拟屏/采集/CONFIG/解码、静态光标重发与 PopupWindow dismiss、短滑/长滑终点精度、正常会话严格入站无拒收；T-12/T-23/T-24 的 GUI 交互侧仅由 GUI 单测覆盖，10 分钟长稳与全画幅运动 FPS 实测归 M5-010。**

- 协议编解码函数应可在不启动网络/显示器的情况下进行单元测试（Swift + Kotlin 两端各自实现基于上述向量的编解码/校验测试）。
- 至少覆盖：每条合法消息 round-trip；N1–N24；O1–O11；第 3 节分帧边界（可用内存管道/ByteArrayInputStream/流式测试）；`Length` 上限边界；错误码/`ERROR` 文本长度上限。
- 测试必须断言：非法消息不触发虚拟显示器创建、不触发 `InputInjector`、不触发编码器/解码器；认证失败不泄露 token；日志不含 token（可用日志捕获或代码审查确认）；认证失败关闭当前 TCP 但累计 < 3 次时不使 Token 失效；第 3 次失败作废；认证成功后 Token 不可复用；并发认证被拒绝且不增加失败计数，且主连接成功时后续连接返回 `AUTH_FAILED`、主连接超时/断开时释放认证槽（T-05/T-20）；2 次错 Token 与任意次超时/断开交错仍在第 3 次错 Token 时作废、后续正确 Token 被拒（T-08）；TCP 上不存在 `AUTH_OK` 网络消息且 GUI 仅在 `SESSION_ONLINE` 后进入 `.running`（T-01/T-23）。
- 首次实现后，应把本文件各向量的“当前状态”从【V1 目标】更新为【已实现】并记录实际测试结果。
