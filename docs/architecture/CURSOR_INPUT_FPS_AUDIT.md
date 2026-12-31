# JAndMac：光标、输入事件与高刷新率专项架构审计

> **审计性质**：只读源码审计。除本报告外未修改任何源码、协议、配置、测试或文档。
> **审计基线**：Git `main` @ `1002ccd`（工作树干净），以当前仓库**实际源码**为唯一事实依据；设计文档仅用于记录差异，不作为功能已实现的证据。
> **审计日期**：2026-12-31
> **结论约定**：`已实现` / `部分实现` / `未实现` / `存在风险` / `需要实机验证`。源码可静态确认的逻辑缺口标注为“存在风险（源码证据明确，实机影响待验证）”；仅能由运行/设备行为决定的项目标注为“需要实机验证”。

---

## 0. 审计覆盖的文件与模块

| 侧 | 文件 | 覆盖内容 |
|---|---|---|
| Android | `client-android/app/src/main/java/dev/jandmac/MainActivity.kt` | PopupWindow 创建/显示/隐藏、`layoutVideo`、`applyCursor`、`Choreographer` 光标调度、`RESIZE` 防抖、`Surface.setFrameRate`、`screenInfo` |
| Android | `.../CursorView.kt` | 箭头位图、深浅形状、hotspot、pt 缩放、`onDraw` |
| Android | `.../TouchSender.kt` | DOWN/MOVE/UP/CANCEL 映射、8ms 节流、多指中点、归一化 |
| Android | `.../Connection.kt` | 单 TCP 连接、AUTH/HELLO epoch、单写线程、`readLoop`、`CONFIG/FRAME/CURSOR` 分发、断连清理 |
| Android | `.../Protocol.kt` | 5 字节头、`HELLO/RESIZE/TOUCH/CONFIG/FRAME/CURSOR` 编解码与严格校验、`StreamConfig`/`CursorState` |
| Android | `.../VideoDecoder.kt` | MediaCodec 生命周期、输入队列上界、`Choreographer` 最新帧渲染、低延迟/实时配置 |
| Android | `app/src/main/AndroidManifest.xml`、`res/drawable-nodpi/*` | 光标资源与 Activity 配置 |
| macOS Host | `host-mac/Sources/JAndMacHost/CursorTracker.swift` | 8ms 轮询、全局坐标→归一化、亮度自适应形状 |
| macOS Host | `.../InputInjector.swift` | 状态机、单击/双击/长按右击/拖拽/滚动、CGEvent 注入、布局变更静音 |
| macOS Host | `.../Capturer.swift` | SCK 配置、`minimumFrameInterval`、`queueDepth`、`.complete` 过滤、亮度采样、`redeliverLast` |
| macOS Host | `.../Encoder.swift` | VideoToolbox 硬件编码、帧率/码率/GOP 属性、自动码率公式 |
| macOS Host | `.../Session.swift` | `FrameGate` latest-frame-wins、`hello`/`resize`/`startStream`/`stopStream`、断连清理、连接/流代际 |
| macOS Host | `.../Server.swift` | POSIX TCP、共享串行 `writeQueue`、`sendFrame`、`readLoop`、写统计、3s 读超时 |
| macOS Host | `.../Protocol.swift` | V3 5 字节头、严格解析、`configMessage`/`frameMessage`/`cursorMessage` |
| macOS Host | `.../VirtualDisplay.swift` | `CGVirtualDisplay` 模式、`refreshRate`、点/像素尺寸、`set-mode` |
| macOS Host | `.../Config.swift`、`main.swift`、`AnnexB.swift` | CLI 参数与上限、重配置回调注册、Annex B 转换 |
| GUI | `gui-mac/Sources/JAndMacGUI/Models.swift`、`Views/SettingsView.swift`、`DisplayArranger.swift` | FPS/码率选项与 Host 参数、显示器原点/镜像排列 |
| 文档比对 | `docs/PROTOCOL.md`、`docs/ARCHITECTURE.md`、`docs/IMPLEMENTATION_GAP_REPORT.md`、`SPEC.md` | 仅用于源码/文档差异记录 |

---

## A. 总体架构图（含线程边界）

### A.1 光标数据链路

```mermaid
flowchart LR
  subgraph Host_Threads["macOS Host 线程边界"]
    subgraph Q_cursor["queue: jandmac.cursor (8ms timer, 125Hz nominal)"]
      CT["CursorTracker.poll<br/>CGEvent(source:nil).location<br/>CGDisplayBounds → nx/ny → u16 0..65535<br/>state != last 去重; 每8次采样亮度"]
    end
    subgraph Q_cap["queue: jandmac.capture"]
      CAP["Capturer.luminance(nx,ny)<br/>queue.sync 读取 lastBuffer Y 平面"]
    end
    subgraph Q_sess["queue: jandmac.session"]
      SS["Session.startStream<br/>cursorTracker.start(displayID)<br/>luminanceProvider"]
    end
    subgraph Q_write["queue: jandmac.socket.write (串行, 无界)"]
      SW["Server.send → enqueue<br/>cursorMessage (11B: 5B头+6B载荷)<br/>与 FRAME/CONFIG 共用队列"]
    end
  end

  subgraph Wire["USB + adb reverse + 单 TCP 127.0.0.1:27183"]
    W_C["CURSOR 0x87<br/>[visible:u8][shape:u8][x:u16][y:u16]"]
  end

  subgraph Android_Threads["Android 线程边界"]
    subgraph T_reader["Thread: Connection.readLoop"]
      CR["handleMessages CURSOR<br/>解析 visible/shape/x/y<br/>onCursor(state)"]
    end
    subgraph T_ui["Main / UI Thread + Choreographer"]
      PC["pendingCursor AtomicReference<br/>cursorScheduled CAS → postFrameCallback"]
      AC["applyCursor(state)<br/>px=videoLeft+x/65535*videoWidth<br/>py=videoTop+y/65535*videoHeight<br/>减去 hotspotInset → popup.showAtLocation/update"]
      CV["CursorView (PopupWindow 子视图)<br/>isTouchable=false, isFocusable=false<br/>深/浅 NSCursor.arrow 位图"]
    end
  end

  CT <-->|"~15.6Hz 亮度采样 (queue.sync)"| CAP
  SS --> CT
  CT --> SW --> W_C --> CR --> PC --> AC --> CV
```

### A.2 TOUCH 输入链路

```mermaid
flowchart LR
  subgraph Android_Threads["Android 线程边界"]
    subgraph T_ui["UI Thread"]
      TS["TouchSender.onTouch (SurfaceView)<br/>DOWN0/MOVE1/UP2/CANCEL3<br/>MOVE <8ms 丢弃; 多指中点<br/>(u/size*65535).toInt()"]
    end
    subgraph T_writer["ScheduledExecutor: writer (单线程)"]
      CS["Connection.send → writeLocked<br/>epoch 校验; o.write + o.flush<br/>TOUCH 12B / PING 13B / RESIZE / KEYFRAME"]
    end
  end

  subgraph Wire["同一 TCP 连接 (全双工)"]
    W_T["TOUCH 0x03<br/>[action:u8][pointerId:u8][pointerCount:u8][x:u16][y:u16]"]
  end

  subgraph Host_Threads["macOS Host 线程边界"]
    subgraph T_read["Thread: Server.readLoop"]
      SR["readExact(5) + readExact(len)<br/>parseIncoming 严格校验<br/>Session.received(.touch)"]
    end
    subgraph Q_input["queue: jandmac.input (串行)"]
      IH["InputInjector.handle<br/>isMuted? (重配置后1500ms)<br/>p = CGDisplayBounds(displayID).min + t/65535*bounds"]
      IP["process 状态机<br/>idle/pending/dragging/scrolling/done<br/>tapSlop=10pt, doubleTapMs=300, longPressMs=500"]
    end
    subgraph T_cg["CGEvent / WindowServer"]
      CG["post(.cghidEventTap)<br/>mouseMoved / leftMouseDown / leftMouseDragged /<br/>leftMouseUp / rightMouseDown+Up / scrollWheel<br/>setIntegerValueField(.mouseEventClickState)"]
    end
  end

  TS --> CS --> W_T --> SR --> IH --> IP --> CG
```

### A.3 视频数据链路

```mermaid
flowchart LR
  subgraph Host_Threads["macOS Host 线程边界"]
    subgraph T_main["Main Thread"]
      VD["VirtualDisplay.apply<br/>CGVirtualDisplayMode refreshRate=60"]
    end
    subgraph Q_cap["queue: jandmac.capture (queueDepth=2)"]
      SCK["ScreenCaptureKit SCStream<br/>width/height=流像素; NV12<br/>minimumFrameInterval=1/fps<br/>仅 .complete 帧"]
      LM["Capturer.luminance (queue.sync)"]
    end
    subgraph Q_sess["queue: jandmac.session + FrameGate"]
      FG["FrameGate: 1 pending + 1 in-flight<br/>busy 时新帧覆盖 pending<br/>(latest-frame-wins)"]
      SS["Session.startStream<br/>onOutput: AnnexB 转换<br/>CONFIG(仅参数集变化) + FRAME"]
    end
    subgraph VT["VideoToolbox 编码器回调线程"]
      ENC["Encoder.encode<br/>硬件 HEVC/H.264; RealTime<br/>ExpectedFrameRate=fps<br/>自动码率 0.18*w*h*fps"]
    end
    subgraph Q_write["queue: jandmac.socket.write (串行, 无界)"]
      SW["Server.sendFrame<br/>writeAll(fd, data)<br/>completion → frameGate.release"]
    end
  end

  subgraph Wire["同一 TCP 连接"]
    W_F["CONFIG 0x81 / FRAME 0x82<br/>[flag:u8][ptsMicros:u64][Annex B AU]"]
  end

  subgraph Android_Threads["Android 线程边界"]
    subgraph T_reader["Thread: Connection.readLoop"]
      CR["handleMessages<br/>FRAME → decoder.submit(payload,9,len-9,pts,key)<br/>每5s打印 received fps"]
    end
    subgraph Q_dec["HandlerThread: decoder + lock"]
      DEC["VideoDecoder<br/>输入队列上限 3(消耗中)/30(首帧前)<br/>溢出清空并请求关键帧<br/>KEY_OPERATING_RATE=32767"]
    end
    subgraph T_vsync["Choreographer (decoder looper)"]
      CB["onOutputBufferAvailable<br/>pendingOutputIndex 单槽覆盖<br/>postFrameCallback → renderTick<br/>releaseOutputBuffer(index,true)"]
    end
    subgraph T_ui["UI Thread"]
      SURF["SurfaceView<br/>setFrameRate(streamFps, FIXED_SOURCE)<br/>layoutVideo letterbox"]
    end
  end

  VD --> SCK --> FG --> ENC --> SS --> SW --> W_F --> CR --> DEC --> CB --> SURF
  SCK -.-> LM
```

---

## 1. 光标独立渲染机制（Android）

### 1.1 PopupWindow 创建、显示、隐藏与生命周期

| 环节 | 源码位置 | 实际行为 |
|---|---|---|
| 创建 | `MainActivity.kt:97-107` | `CursorView(this)` 初始 `INVISIBLE`；`PopupWindow(cursorView, preferredWidthPx, preferredHeightPx, false)`；透明背景、`isTouchable=false`、`isFocusable=false`、`isOutsideTouchable=false`、`isClippingEnabled=false`、`elevation=0f`、`animationStyle=0` |
| 显示 | `MainActivity.kt:328-341` | `applyCursor` 中 `cursorView.visibility=VISIBLE`；首次 `showAtLocation(root, Gravity.TOP or Gravity.START, x, y)`；后续 `cursorPopup.update(x, y, -1, -1)`（尺寸变化时 `update(x,y,pw,ph)`） |
| 隐藏 | `MainActivity.kt:318-321`、`344-348` | `!state.visible` 或 `videoWidth<=0` 时仅置 `cursorView.visibility=INVISIBLE`；`surfaceDestroyed` → `hideCursorNow()` 同样仅置 `INVISIBLE`；**不调用 `cursorPopup.dismiss()`** |
| 销毁 | `MainActivity.kt:136-139` | `onDestroy` 中 `if (cursorPopup.isShowing) cursorPopup.dismiss()` |
| 断连 | `Connection.kt:263` | `readLoop` finally 调用 `onCursor(CursorState.HIDDEN)`，隐藏覆盖层；重连后由 `CursorTracker.start()`（last=nil）推送新状态恢复 |

**设计意图源码证据**（`MainActivity.kt:28-37`）：全屏 `SurfaceView` 在 Activity 窗口挖透明洞，同窗口内叠加 View 不会被 SurfaceFlinger 合成，故使用独立子窗口。该说明与实现一致。

**生命周期风险**：
- `surfaceDestroyed` / 隐藏光标仅将子视图置不可见，PopupWindow 窗口本体仍附加在 Activity 上直到 `onDestroy`；目前无源码证据表明会导致功能失效，但属生命周期不对称（P3-2）。
- `surfaceDestroyed` 时 Android `hideCursorNow()` 不会让 Host 重启 `CursorTracker`（Host 侧 `stop()` 仅在 `Session.stopStream()` 中调用，`Session.swift:427`）；若指针静止，`CursorTracker.poll` 的 `state != last` 去重（`CursorTracker.swift:71-74`）不重发 CURSOR，Surface 重建后覆盖层可能保持隐藏直到指针移动（P1-5）。`MainActivity.onStreamConfig` 注释（259-260）称"新流会推送新 CURSOR"，仅对 HELLO/RESIZE 重建流成立，对纯 Surface 丢失重建不成立。

### 1.2 光标坐标来源、刷新与形状

- **来源**：`CursorTracker.swift:51-75`，`queue = DispatchQueue(label:"jandmac.cursor", qos:.userInteractive)`，`DispatchSource` **每 8 ms**（标称 125 Hz，leeway 2 ms）轮询 `CGEvent(source: nil)?.location`；`inside` 判定 `x >= bounds.minX && x < bounds.maxX && y >= bounds.minY && y < bounds.maxY`；`nx=(x-minX)/bounds.width`、`ny=(y-minY)/bounds.height`；`x/y = UInt16(clamp(Int((n*65535).rounded())))`；**仅 `state != last` 时发送**。使用轮询而非 EventTap 的原因见 `CursorTracker.swift:4-7`（同时可捕获注入触摸产生的指针移动，且不需要 Input Monitoring 权限；实际权限行为需实机验证）。
- **形状**：`shape` 仅 `0`（深色箭头/浅背景）/ `1`（浅色箭头/深背景）；`Capturer.luminance(nx,ny)`（`Capturer.swift:53-87`）读取最近帧 Y 平面指针右下方小块平均亮度（video-range Y 16..235 归一化），`CursorTracker.poll` 每 8 次轮询（≈15.6 Hz）按 0.42/0.58 滞回切换。`CursorView.setShape`（`CursorView.kt:64-70`）选深/浅 `NSCursor.arrow` 位图（28×40 pt，hotspot (5,5)，见 `CursorView.kt:17-20`）。**未同步 macOS 的 I-beam、手型、十字、缩放光标等形状**（P2-5）。
- **Hotspot 与尺寸**：`CursorView.kt:40-46`，`hotspotInsetXPx = preferredWidthPx * 5/28`，`hotspotInsetYPx = preferredHeightPx * 5/40`；`preferredWidthPx=(28*effectiveScale).roundToInt()`，`preferredHeightPx=(40*effectiveScale).roundToInt()`；`effectiveScale = ptScale>0 ? ptScale : density/2`。`ptScale` 由 `MainActivity.updateCursorScale()`（273-278）设为 `videoWidth / displayPtW`，`displayPtW/H` 来自 V3 `CONFIG`。
- **独立于视频的刷新机制**：**有**。CursorTracker 8ms 轮询 → `CURSOR` 独立消息 → Android `onCursor`（`MainActivity.kt:309-314`）用 `AtomicReference<CursorState>` 只保留最新值，以 `cursorScheduled` CAS 投递 `ui.post { Choreographer.getInstance().postFrameCallback(cursorFrameCallback) }`，每 vsync 最多应用一次（74-77, 316-342）。与 `FrameGate`/`VideoDecoder` 的帧调度完全解耦。
- **CURSOR 与 FRAME 的关联**：**无任何帧序号/时间戳关联**。`CURSOR` 固定 6 字节 `[visible:u8][shape:u8][x:u16][y:u16]`（`Protocol.swift:428-436`、`Protocol.kt:409-416`）。两者仅共用 TCP 连接的有序性与同一个 Host 写队列；当视频帧被 `FrameGate` 合并或解码/显示滞后时，光标显示的是"当前 Mac 指针"，而画面是"较旧帧"，可出现视觉错位（P1-2）。无丢帧补偿机制。
- **Android 触摸是否被 PopupWindow 拦截**：源码上 `PopupWindow.isTouchable=false`、`CursorView.isClickable=false/isFocusable=false`（`MainActivity.kt:57-61, 101-103`），窗口带 `FLAG_NOT_TOUCHABLE`，设计为触摸穿透；`View.setOnTouchListener` 返回 `true` 全权消费 `SurfaceView` 事件（`TouchSender.kt:15-42`）。**Android 系统手势（边缘返回、状态栏下拉）仍可能先于应用拦截触摸并产生 `ACTION_CANCEL` 或吞掉事件**，需实机验证（见 §2.5）。
- **状态栏、刘海、圆角、黑边**：`MainActivity.onCreate:83-88` 设置 `LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS`、`setDecorFitsSystemWindows(false)`，`onResume:130-133` 隐藏系统栏并允许滑动临时唤出；`layoutVideo()`（281-304）使用 `windowManager.currentWindowMetrics.bounds` 做等比 letterbox，**未显式扣除 cutout/圆角/inset**。光标与视频/触摸均以同一 `videoLeft/videoTop/videoWidth/videoHeight` 为基准，故三者相互一致；但视频与光标都可能被刘海/圆角或临时系统栏遮挡，需实机验证。
- **横竖屏/RESIZE/折叠屏**：`surfaceChanged` 与 `onConfigurationChanged` 均触发 `scheduleResize()` → 300ms 防抖后发 `RESIZE` 并调用 `layoutVideo()`（222-249）；`layoutVideo()` 末尾 `applyCursor(pendingCursor.get())` 立即重放最新光标状态。Host `Session.resize`（284-291）先 `stopStream()` 再 `display.resize()` 再 `startStream()`，`CursorTracker.stop()/start()` 使 `last=nil`，因此新流首帧轮询必定重发 CURSOR。但 `RESIZE` 到新 `CONFIG` 之间短暂窗口内，旧归一化光标会被套用到新视频矩形，且若 TOUCH 同时到达可能对应旧 bounds（P1-4）。

### 1.3 特别检查：是否存在两套独立坐标变换逻辑？

**结论：存在两套独立实现，数学上互为逆变换，但不共享单一真源；镜像模式下存在 bounds 选择不对称。**

- 光标显示链路：`CursorTracker.swift:60-68`（Quartz 全局坐标 → 显示 bounds 归一化 0..65535，四舍五入）→ `MainActivity.applyCursor:324-327`（`videoLeft + x/65535f*videoWidth` → 减 hotspot）。
- 触摸输入链路：`TouchSender.kt:44-45`（`e.getX(i)/v.width*65535f` 截断取整）→ `InputInjector.swift:50-51`（`CGDisplayBounds(displayID).min + t.x/65535*bounds.width`）。
- 两条链在扩展模式下使用同一 `CGDisplayBounds(virtualDisplayID)` 与同一 `videoWidth/videoHeight`，误差仅来自 `rounded()` vs `toInt()` 截断（≤1 LSB，约 0.05 px @ 3400 px），无实质错位。
- **不对称点**：`Session.startStream:338-341` 在 `config.mirror` 时把 `CONFIG.displayWidthPt/HeightPt` 设为 `CGDisplayBounds(CGMainDisplayID())`；而 `CursorTracker.start(displayID: display.displayID)`（`Session.swift:403`）与 `Session.received(.touch)` 传入的 `display.displayID`（`Session.swift:229`）均指向**虚拟显示器**的 bounds。镜像模式下若虚拟屏与主屏 bounds 不一致，CURSOR 归一化、TOUCH 反归一化、CONFIG pt 尺寸三者会分叉（P1-3，需实机验证）。

---

## 2. TOUCH 与 Mac CGEvent 输入链路

### 2.1 Android 原始触摸 → 协议

`MainActivity.kt:124`：`view.setOnTouchListener(TouchSender { connection.send(it) })`。

- `TouchSender.kt:16-22`：`ACTION_DOWN→0`、`ACTION_MOVE / ACTION_POINTER_DOWN / ACTION_POINTER_UP→1`、`ACTION_UP→2`、`ACTION_CANCEL→3`、`else→return true`（消费但不发送）。
- `TouchSender.kt:23-27`：仅对 `ACTION_MOVE` 节流，`now - lastMoveMs < 8` 直接 `return true`（**丢弃，不合并、不尾随补发**），上限约 125 Hz。
- `TouchSender.kt:29-40`：计算仍按下手指中点（跳过 `ACTION_POINTER_UP` 的 `actionIndex`），`count==0` 返回；`x=norm(sumX/count, v.width)`，`y=norm(sumY/count, v.height)`；`pointerId` 恒为 `e.getPointerId(0)`；`pointerCount=count`；`Protocol.touch(action, pointerId, count, x, y)` 生成 12 字节消息（5B 头 + 7B 载荷）。
- **Android 端不做任何手势识别**（`TouchSender.kt:7-10` 注释与实现一致）。

### 2.2 网络队列与消息完整性

- Android `Connection.send`（`Connection.kt:117-124`）：检查 `running` 与 `authenticatedEpoch != 0`，将消息提交到 `Executors.newSingleThreadScheduledExecutor()`（64 行，无界任务队列），在 `writeLocked`（131-150）中同步 `writeLock` 并二次校验 `currentEpoch == epoch && authenticatedEpoch == epoch`，再 `o.write(message); o.flush()`。单写线程 + epoch 校验 → **不重排、旧会话消息不会污染新 socket；断连期间消息直接丢弃**（如用户抬手 UP 在断连后发送）。`tcpNoDelay = true`（196 行）。
- Host `Server.readLoop`（`Server.swift:479-534`）：按 5 字节头精确读取，`parseIncoming` 严格校验（`Protocol.swift:226-275`：`TOUCH` 精确 7B、action 0..3、pointerId 0..31、pointerCount 1..10），通过 `Session.received(..., connectionID)` 同步回调；`Session.received`（226-248）以 `isActiveConnection(connectionID)` 过滤旧连接，`.touch` 直接调用 `injector?.handle(t, displayID: display.displayID)`（**不经 Session queue**），`.ping` 立即回 `PONG`，`.resize`/`.hello`/`.keyframeRequest` 异步投递 Session queue。
- TCP 有序可靠 + 单写线程/单读线程 → 无应用层乱序与重复处理机制（也不需要）；消息丢失发生在断连、超时（`SO_RCVTIMEO=3s`，`Server.swift:420-421`）、认证/epoch 切换或静音窗口。

### 2.3 Host 手势状态机与 CGEvent 注入

`InputInjector.swift`（串行队列 `jandmac.input`；`Config.swift:29-32` 常量：`longPressMs=500`、`tapSlopPoints=10.0`、`doubleTapMs=300`、`scrollGain=1.0`）：

- `handle`（48-53）：先检查静态 `isMuted`（布局重配置后 1.5s 静音，`main.swift:35` 注册 `CGDisplayRegisterReconfigurationCallback`），再在**读线程**计算全局 `p = (b.minX + t.x/65535*b.width, b.minY + t.y/65535*b.height)`，然后 `queue.async { process(...) }`。
- `process` 状态 `idle/pending/dragging/scrolling/done`（9, 55-96）：
  - `down(0)`：`state=.pending`、记录 `downPoint/lastPoint/lastCount`、先 `post(.mouseMoved, p)`、`longPressToken += 1`，`queue.asyncAfter(500ms)` 若 token 仍有效且 `.pending` → `state=.done`，`post(.rightMouseDown)` + `post(.rightMouseUp)`（长按右击）。
  - `move(1)`：`count>=2` 且 `.pending/.scrolling` → 进入/维持 `.scrolling`，当 `state==.scrolling && count==lastCount` 时 `scroll(dx,dy)`；`.pending` 且 `distance(p,downPoint)>10pt` → `.dragging`，`post(.leftMouseDown, downPoint)` + `post(.leftMouseDragged, p)`；`.dragging` → `post(.leftMouseDragged, p)`；最后更新 `lastPoint/lastCount`。
  - `up(2)`：`.pending` → `tap(downPoint)`；`.dragging` → `post(.leftMouseUp, p)`；`state=.idle`、`longPressToken += 1`。
  - `cancel(3)`：若 `.dragging` → `post(.leftMouseUp, lastPoint)`；`state=.idle`、`longPressToken += 1`。
- `tap`（98-106）：`now - lastTapTime < 300ms` 且 `distance(p,lastTapPoint) < 20pt` → `clickCount += 1` 否则 1；分别 `post(.leftMouseDown, p, clicks: clickCount)`、`post(.leftMouseUp, p, clicks: clickCount)`。
- `scroll`（108-118）：`CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(iy), wheel2: Int32(ix), wheel3: 0)`，`e.location = lastPoint`，`e.post(tap: .cghidEventTap)`；保留小数余量 `scrollRemainder`。
- `post`（120-124）：`CGEvent(mouseEventSource: nil, mouseType:, mouseCursorPosition: p, mouseButton:)` + `e.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))` + `e.post(tap: .cghidEventTap)`。**未设置事件时间戳（由 CGEvent 创建时生成），未设置 `.flags` 修饰键字段**（P2-4）。
- 初始化：`Session.clientAuthenticated`（`Session.swift:177`）中 `if inputEnabled, injector == nil { injector = InputInjector() }`；`InputInjector.init?`（39-46）要求辅助功能权限，否则 Host 运行在 view-only。

### 2.4 鼠标按下/抬起一致性与状态清理

- **正常路径**：`.dragging` 的 `leftMouseDown` 由首个超 10pt 的 MOVE 建立，由 UP 或 CANCEL 的 `leftMouseUp` 释放；`.pending` 的 500ms 长按定时器成对发送 `rightMouseDown/rightMouseUp`，且 `longPressToken` 在 up/cancel 时递增使定时器失效（同一串行队列，无并发竞态）。`tap` 的 down/up 成对。
- **不一致路径（源码证据明确）**：
  1. `Session.clientDisconnected`（181-204）与 `stopStream`（425-436）**不重置 `injector`**：`.dragging` 中发生 TCP 断连/3s 读超时时 `leftMouseDown` 已发出而 `leftMouseUp` 永不到达；Android `Connection.send` 在 `authenticatedEpoch==0` 时丢弃后续 UP；`InputInjector` 无按下超时 or 断连清理 → Mac 可保持鼠标按下（P0-1）。
  2. `muteAfterLayoutChange` 静音期 `handle` 直接 `return`，不向 `process` 投递 CANCEL；静音前已进入 `.dragging` 的触摸若 UP 被静音丢弃，同样无 `leftMouseUp`（P1-1）。
  3. `InputInjector.lastTapTime/lastTapPoint/clickCount/scrollRemainder/state` 跨会话保留，无断连重置。

### 2.5 五个必须回答的问题（逐项源码结论）

**Q1：窗口边缘缩放是否能够保证 DOWN → MOVE → UP 的完整事件链？**

**不能"保证"，但正常无中断路径具备完整链条。** 源码证据：
- Android `TouchSender` 对所有已识别动作发送 0/1/2/3，`ACTION_CANCEL` 映射为 3；`MotionEvent` 被消费，DOWN/MOVE/UP 按序入单写队列（`TouchSender.kt:15-41`、`Connection.kt:117-150`）。8ms 节流只丢弃 MOVE，UP 仍携带最终坐标（`InputInjector.process` case 2 用 `p` 发送 `.leftMouseUp`）。
- Host 在首个 `distance(p,downPoint) > 10pt` 的 MOVE 上先 `post(.leftMouseDown, downPoint)` 再 `post(.leftMouseDragged, p)`，边缘命中测试基于按下点 `downPoint`；后续 MOVE 发 `.leftMouseDragged`，UP/CANCEL 发 `.leftMouseUp`（`InputInjector.swift:77-94`）。事件以 `.cghidEventTap` 注入，进入 WindowServer 正常 HID 流。
- **无法保证的情形**：(a) Android 系统边缘手势拦截导致 `ACTION_CANCEL`（Host 以 `lastPoint` 补发 UP，链条闭合但坐标可能滞后）或事件根本未到达应用；(b) 断连/超时时 `InputInjector` 不复位，若已发 `leftMouseDown` 则 UP 丢失（P0-1）；(c) 布局变化 1.5s 静音期间新 MOVE/UP 被丢弃（P1-1）。
- **需实机验证**：macOS 边缘缩放命中判定、Android 边缘返回手势冲突、快速拖拽时的实际 DOWN→UP 完整性。

**Q2：标题栏双击是否能够保证 macOS 收到正确的连续 mouseDown 及 clickCount？**

**源码实现了连续 mouseDown/mouseUp 与 `clickCount` 设置，但无法保证跨异常隔离；macOS 实际语义需实机验证。**
- `InputInjector.tap`（98-106）：300ms 内且落点距离 <20pt 时 `clickCount` 递增到 2，分别在 `leftMouseDown` 和 `leftMouseUp` 上设置 `.mouseEventClickState = clickCount`；`process(case 0)` 在按下时额外 `post(.mouseMoved, p)`。这是 macOS 双击（含标题栏缩放）所需的核心字段。
- **风险**：`lastTapTime/lastTapPoint/clickCount` 在断连、RESIZE、静音、长按右击后均不清理；两次相距很近但分属不同连接/不同显示器的轻点可能被合并为 `clickCount=2`。若此前有未闭合的 `.dragging`，双击行为未定义。
- **需实机验证**：macOS 标题栏双击最大化/缩放的真实响应、`clickCount` 在连续双击时的日志/行为。

**Q3：Android 是否存在手势识别逻辑与 macOS 系统手势语义冲突？**

**Android 应用层不存在手势识别冲突；存在 Android 系统手势拦截风险与 Host 侧手势启发式与 macOS 原生语义差异。**
- 源码证据：`TouchSender` 只发送原始动作与归一化坐标（7-10, 15-45）；`CursorView.isClickable=false`、`PopupWindow.isTouchable=false/isFocusable=false`（`CursorView.kt:57-61`、`MainActivity.kt:99-107`）；无 `GestureDetector`、无 `onLongClick`/`onClick` 消费。因此应用层无单击/双击/长按/滑动识别与 macOS 冲突。
- 系统层：`MainActivity.onCreate:83-88` 全屏含刘海 + `onResume:130-133` `BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE`，Android 边缘返回/导航手势可能先消费触摸（表现为 `ACTION_CANCEL` 或无事件）；需实机验证。
- Host 启发式：`tapSlopPoints=10pt`、`longPressMs=500`、`doubleTapMs=300`、双指中点滚动、`scrollGain=1.0` 与 macOS 原生手势（如三指滑动、用力点击、自然滚动方向、标题栏双击、右键语义）并非等价；长按右击与 macOS 辅助功能/触控板语义可能冲突。需实机验证。

**Q4：是否可能出现 Android 已经结束拖拽，但 Mac 仍然认为鼠标处于按下状态？**

**是，源码证据明确（P0-1、P1-1）。** 机制：
1. 用户 DOWN + 拖动超过 10pt → Host `.dragging` 且已 `post(.leftMouseDown, downPoint)`（`InputInjector.swift:79`）。
2. 此时 TCP 断开（USB 瞬断、Host 3s `SO_RCVTIMEO`、`BYE`、连接切换）：`Connection.readLoop` finally 将 `authenticatedEpoch=0`（`Connection.kt:254, 263`），Android 随后发起的 `ACTION_UP` 经 `Connection.send` 因 `epoch==0` 被直接丢弃（`Connection.kt:117-120`）；Host `Session.clientDisconnected` → `stopStream()` 不重置 `injector`（`Session.swift:181-204, 425-436`）。
3. `InputInjector.state` 保持 `.dragging`，没有任何按下超时或断连 CANCEL，Mac 端鼠标保持按下状态，直到下一次恰好产生 UP/CANCEL 的触摸。
4. 同类机制见 P1-1（`isMuted` 静音期丢弃 UP，且 `process` 不再检查静音）。
- **需实机验证**：在目标设备/Mac 上复现并确认 macOS 窗口/菜单是否确实卡在按下态。

**Q5：是否存在 PopupWindow 焦点、触摸穿透或系统手势导致输入事件丢失的情况？**

- **PopupWindow 焦点/触摸穿透**：源码明确配置为不聚焦、不可触摸（`MainActivity.kt:99-107`、`CursorView.kt:57-61`），无源码证据表明光标窗口会夺取焦点或拦截触摸。
- **输入丢失的源码证据**：
  1. `TouchSender.kt:23-27`：8ms 内 MOVE 直接丢弃（确定性节流）。
  2. `InputInjector.swift:49` + `main.swift:35` + `Config.swift:28`：重配置后 1.5s 静音所有 TOUCH（确定性丢弃）。
  3. `Connection.kt:117-124` / `Server.swift:420-421`：断连或认证态切换期间 TOUCH 被丢弃。
  4. Android 系统手势（边缘返回、下拉状态栏）可能拦截触摸：需实机验证。

---

## 3. 坐标系统审计

### 3.1 完整坐标转换链路与公式

设：
- 手机当前窗口边界 `currentWindowMetrics.bounds = (ww, wh)`（`MainActivity.kt:251-252`）；
- Host 下发的流尺寸 `(sw, sh)` 与虚拟屏点尺寸 `(displayPtW, displayPtH)`（V3 `CONFIG`，`Protocol.swift:399-412`）；
- 视频矩形 `(videoLeft, videoTop, videoWidth, videoHeight)`；
- Quartz 全局显示边界 `B = CGDisplayBounds(displayID)`，原点 `(B.minX, B.minY)`，尺寸 `(B.width, B.height)`，单位为 **point**，Y 轴向下。

| # | 转换 | 公式 | 源码文件与函数 |
|---|---|---|---|
| 1 | Android 屏幕 → 视频显示区域 | `scale = min(ww/sw, wh/sh)`；`videoWidth = round(sw*scale)`、`videoHeight = round(sh*scale)`；`videoLeft = max(0,(ww-videoWidth)/2)`；`videoTop = max(0,(wh-videoHeight)/2)`；`SurfaceView` 以 `FrameLayout.LayoutParams(w,h,Gravity.TOP\|START)` + `leftMargin/topMargin` 布局 | `MainActivity.kt:281-304` `layoutVideo()` |
| 2 | 视频区域 → Android 视图局部坐标 | `MotionEvent.getX(i), getY(i)` 已由 View 系统换算为相对 `SurfaceView` 左上角的像素坐标 | Android View 系统；`TouchSender.kt:35` |
| 3 | 视图坐标 → 归一化坐标 | `nx = clamp(floor(getX(i) / v.width * 65535f), 0, 65535)`（Kotlin `toInt()` 截断）；多指先取仍按下手指的算术平均 | `TouchSender.kt:29-45` `norm()` |
| 4 | 协议传输 | `TOUCH` `[action:u8][pointerId:u8][pointerCount:u8][x:u16][y:u16]`，大端 u16 | `Protocol.kt:96-99`；`Protocol.swift:255-263` |
| 5 | 归一化 → Mac 虚拟屏（Quartz 全局） | `p.x = B.minX + Double(t.x)/65535 * B.width`；`p.y = B.minY + Double(t.y)/65535 * B.height` | `Session.swift:229` 传入 `displayID`；`InputInjector.swift:48-53` `handle()` |
| 6 | Quartz 全局 → CGEvent 坐标 | 鼠标类事件直接以 `mouseCursorPosition: p` 构造；滚动事件 `e.location = lastPoint`；经 `.cghidEventTap` 注入 | `InputInjector.swift:108-124` `scroll()` / `post()` |
| 7 | Mac 指针 → 归一化（CURSOR 反向链路） | `location = CGEvent(source:nil)?.location`；`inside: B.minX <= x < B.maxX && B.minY <= y < B.maxY`；`nx=(x-B.minX)/B.width`、`ny=(y-B.minY)/B.height`；`u16 = UInt16(clamp(Int((n*65535).rounded()),0,65535))` | `CursorTracker.swift:51-75` `poll()` |
| 8 | 归一化 → Android 视频矩形像素 | `px = videoLeft + state.x/65535f * videoWidth`；`py = videoTop + state.y/65535f * videoHeight`；`x = round(px - hotspotInsetXPx)`、`y = round(py - hotspotInsetYPx)`；`showAtLocation(root, TOP\|START, x, y)` / `update(x,y,...)` | `MainActivity.kt:316-342` `applyCursor()`；`CursorView.kt:40-44` |

**合成校验（扩展模式）**：步骤 3→5 与 7→8 互为逆映射，公共基准均为 `videoWidth/videoHeight` 与 `CGDisplayBounds(display.displayID)`；步骤 1 的 letterbox 在 touch 侧由 View 局部坐标自动消去，在 cursor 侧由显式 `videoLeft/videoTop` 补回。

### 3.2 精度、边界与平台细节

| 检查项 | 源码结论 |
|---|---|
| 归一化精度 | 16 bit（65536 级），反向乘 `/65535` 使 0→0、65535→满宽，无系统性缩放偏差；步长 ≈ `B.width/65535`（3400 pt 约 0.052 pt） |
| 取整差异 | Host CURSOR 用 `.rounded()`（`CursorTracker.swift:67-68`），Android TOUCH 用 `.toInt()` 截断（`TouchSender.kt:45`），二者相差 ≤1 LSB；`applyCursor` 对 popup 坐标 `roundToInt()`，hotspot 由四舍五入后的 `preferredWidthPx` 计算，误差 <1 px |
| 0..65535 边界误差 | 无 off-by-one：端点精确映射；`coerceIn(0,65535)` 钳位；`CursorTracker.inside` 采用右/下**开区间**（`< maxX/maxY`），指针恰在右/下边缘 1 pt 内会被判 `visible=false`，实际影响可忽略 |
| HiDPI / Retina | `VirtualDisplay.apply`（`VirtualDisplay.swift:131-145`）：`w=round(widthPx/scale)` pt，`hiDPI=1` 时 backing 为 2×；`Capturer.start` 设 `cfg.width/height` 为流像素，SCK 负责把 backing 缩放到流尺寸；`MainActivity.updateCursorScale` 用 `videoWidth/displayPtW ≈ scale`，使 28×40 pt 箭头按桌面比例显示（`CursorView.kt:33-46`）。镜像模式 `displayPtW/H` 取主屏 bounds（`Session.swift:338-341`） |
| 虚拟屏逻辑分辨率 | `VirtualDisplay.apply` `CGVirtualDisplayMode(width:w, height:h, refreshRate:60)`；`selectMode()`（`153-164`）通过子进程 `set-mode` 确保精确点尺寸与 HiDPI 2× |
| 视频实际显示区域 vs 虚拟屏 | 流像素 `(w,h)` = 手机尺寸偶对齐（`Session.swift:311-312`），镜像模式按主屏宽高比推导（313-334）；`CONFIG` 报 `CGDisplayBounds` 点尺寸，Android 用它计算光标缩放 |
| RESIZE 前后切换 | Android 300ms 防抖发 `RESIZE` 并 `layoutVideo()`；Host `Session.resize` 停流→重建显示→新建流→新 `CONFIG`；过渡期坐标可能跨新旧基准（P1-4，需实机验证） |
| 多屏原点与负坐标 | `DisplayArranger.apply`（`DisplayArranger.swift:72-77`）与 `constrainAndSnap`（100-153）允许 `dx=-pw`、`dy=-ph`，Quartz 全局坐标可为负；`CursorTracker`/`InputInjector` 均使用 `bounds.minX/minY`，支持负原点 |
| Y 轴方向 | Quartz 与 Android View 均以左上为原点、Y 向下，**无需翻转**；`scroll()` 用 `wheel1=iy`、`wheel2=ix`，与 Y 向下一致（"内容跟随手指"注释，`InputInjector.swift:108-118`） |
| 镜像模式不对称 | `CONFIG` pt 尺寸取主屏 bounds，但 `CursorTracker` 与 `InputInjector` 均取虚拟屏 `display.displayID` bounds（P1-3，需实机验证） |

---

## 4. FRAME / CURSOR 协议审计（V3 实际实现）

### 4.1 协议头与消息载荷

- **5 字节头保留**：`[u8 type][u32 length]` 大端，最大载荷 16 MiB（`Protocol.swift:3-4, 62, 389-396`；`Protocol.kt:5-10, 75-85`）。FRAME 与 CURSOR **使用完全相同的协议头**。无 Magic/Version/Flags/Sequence/Timestamp 字段；版本在 `HELLO` 载荷中协商（u16 version=3）。
- **FRAME**（0x82）：`[u8 keyframe(0|1)][u64 ptsMicros][u8... Annex B 访问单元]`，载荷 ≥10B（`Protocol.swift:414-420`、`Protocol.kt:332-340`）。`ptsMicros` 在 Host `Session.swift:379` 由 `sb.presentationTimeStamp.seconds * 1_000_000` 生成；Android `Connection.kt:329` 解析后仅传给 `VideoDecoder.submit(..., ptsUs, ...)` → `queueInputBuffer(..., f.ptsUs, ...)`（`VideoDecoder.kt:245`），**不用于与 CURSOR 关联，也不用于显示节奏控制**。无帧序号。
- **CURSOR**（0x87）：固定 6B `[u8 visible(0|1)][u8 shape(0|1)][u16 x][u16 y]`（`Protocol.swift:428-436`、`Protocol.kt:409-416`）。**不含帧序号、时间戳、Hotspot 或形状枚举**；Hotspot 硬编码在 `CursorView.kt:40-41`。
- **关联能力**：CURSOR **不能关联到具体 FRAME**。两者唯一时序保证来自 TCP 有序 + 同一 `Server.writeQueue`。

### 4.2 高频 CURSOR 与消息合并/丢弃机制

- Host 侧生成：`CursorTracker` 8ms 轮询 + `state != last` 去重（最高约 125 条/秒，静止时为 0）。
- Host 侧发送：`Session.swift:403-405` → `Server.send(cursorMessage(state))` → `enqueue`（`Server.swift:193-203`）→ `writeQueue.async`。**无合并、无覆盖、无容量上限、无丢弃策略**；统计日志 `cursor msgs/s`（`Server.swift:584-585`）可观测实际速率。ARCHITECTURE.md §4 将"CURSOR 只保留最新（合并）、控制队列有界"列为【V1 目标】，当前未实现。
- Android 侧接收：`onCursor` 用 `AtomicReference` 只保留最新 + CAS 调度每 vsync 一次（`MainActivity.kt:70-77, 309-314`），即**客户端存在合并/覆盖**，但传输层没有（P1-2/P1-6）。

### 4.3 版本协商、FPS 能力字段与默认值/实际限制

| 项 | 定义位置 | 值 |
|---|---|---|
| `HELLO.maxFps`（u8，1..240） | `Protocol.kt:87-90, 274`；`Protocol.swift:237, 241`；`MainActivity.kt:354` `screenInfo()` | Android 实际显示刷新率 `display?.refreshRate` 四舍五入并钳位 1..255 |
| `HELLO.capabilities`（u8） | `Protocol.kt:14, 89, 276`；`Protocol.swift:70, 243` | 仅 bit0 = `CAP_CURSOR_OVERLAY=1`；严格校验要求 `capabilities == 0 \|\| capabilities == 1` |
| `CONFIG.fps`（u8，1..240） | `Protocol.swift:399-412`；`Protocol.kt:320, 325` | Host 生成 `UInt8(clamping: fps)`；`Session.hello:265` 计算 `fps = max(1, min(config.fps, h.maxFps>0 ? h.maxFps : 60))` |
| CLI 默认 / 上限 | `Config.swift:10, 66` | 默认 `60`；`--fps` 允许 `1...120` |
| GUI 选项 | `Models.swift:96, 123`；`SettingsView.swift:32, 58` | `30 / 60 / 90 / 120`；自动码率 0 或手动 8…120 Mbps |
| VirtualDisplay 刷新率 | `VirtualDisplay.swift:140` | **硬编码 60** |
| Android 初始/生效 fps | `MainActivity.kt:61, 255-270` | 默认 60，按 `CONFIG.fps` 调 `Surface.setFrameRate(fps, FIXED_SOURCE)` |

**FPS 能力字段结论**：除 `HELLO.maxFps` 与 `CONFIG.fps` 外，**没有独立的 FPS 能力协商或最小/最大帧率区间字段**，也没有 CURSOR 更新频率字段。协议严格校验允许 1..240，CLI 上限 120，虚拟屏实际模式固定 60。

### 4.4 不重写 5 字节头的兼容扩展可行性

M0-003 决策保留 5 字节头，V3↔V3 为兼容基线（`docs/PROTOCOL.md` §2-§3）。可行的载荷/能力扩展路径（**仅分析，未实施**）：

1. **FPS 能力：能力位 + CONFIG/HELLO 载荷**。当前 `capabilities` 严格只许 `0/1`（`Protocol.swift:243`、`Protocol.kt:276`）；扩展需先把校验改为"仅允许已定义 bit 掩码"，并在 HELLO 新增可选字段或利用 `CONFIG.fps` 表达协商结果；5 字节头与现有字段偏移不变，旧 V3 对端可继续按 bit0 工作。
2. **CURSOR 关联时间戳/形状/Hotspot：载荷扩展 + 能力位门控**。CURSOR 目前 `requireExactLength(6)` 双端严格校验；可在新 capability bit 下发送扩展长度载荷（例如追加 FRAME `ptsMicros` 或单调时间、形状枚举、hotspot），未声明该能力的 V3 对端仍发/收 6 字节。注意 Android 稳态 `Connection.handleMessages` 目前仅检查 `length < 6`（`Connection.kt:341`），Host `parseHostMessage` 不涉及 CURSOR 方向，扩展时需双端同步严格化。
3. **CURSOR 合并/高频**：无需协议变更，只需在 `Server.writeQueue` 前增加"最新 CURSOR 单槽"合并（符合 `docs/ARCHITECTURE.md` §8.2 第 6 条目标）。
4. **不建议**：为加时间戳或高刷改动 5 字节头、引入 Magic/Flags/Sequence 或新增消息类型，这会破坏 V3↔V3 基线。

---

## 5. 视频链路与 FPS 审计

### 5.1 逐环节源码追踪

| 环节 | 源码与关键参数 | 是否构成 FPS 限制 |
|---|---|---|
| Mac 虚拟显示器 | `VirtualDisplay.swift:131-145` `CGVirtualDisplayMode(..., refreshRate: 60)` | **是（硬编码 60Hz）**：扩展模式下 macOS 呈现给 WindowServer 的虚拟屏为 60Hz，屏幕内容更新上限与 60Hz 对齐；`--fps 90/120` 不改变此值 |
| ScreenCaptureKit 采集 | `Capturer.swift:13-31`：`cfg.width/height=w,h`（偶对齐流像素）、`minimumFrameInterval = CMTime(value:1,timescale:fps)`、`queueDepth=2`、NV12、`showsCursor=!useCursorOverlay`；`stream(_:didOutput:)` 仅接受 `.complete` 帧（98-106） | **上限于 `fps`，不保证达到 `fps`**：静止/无变化屏幕不产生 `.complete` 帧；SCK 实际输出率受系统与显示刷新率制约（需实机测量） |
| VideoToolbox 编码 | `Encoder.swift:26-70`：硬件必需、低延迟优先、`RealTime=true`、`AllowFrameReordering=false`、`ExpectedFrameRate=fps`（提示非硬限）、`AverageBitRate`、`DataRateLimits=[bitrate*2/8, 1.0s]`、`MaxKeyFrameInterval=max(1,fps*2)`、`MaxKeyFrameIntervalDuration=2.0`；编码队列由 `FrameGate` 门控 | 无限速器硬上限；实际编码率 = min(采集率, 1/(编码+写socket耗时))，受硬件能力与实时模式制约 |
| 编码队列积压 | `Session.swift:8-81` `FrameGate`：`pending` 单槽 + `busy` 单帧在途；`offer` 在 `busy` 时覆盖 `pending`（`coalesced++`）；`release()` 由 `enc.onOutput` 中 `server.sendFrame` 的 completion 触发（380-383）或 `onFailure`（385-389） | **无积压**：最多 1 帧在途 + 1 帧 pending；每 5s 日志 `pipeline: captured/encoded/coalesced` |
| TCP / ADB Reverse | `Server.swift:163-182, 546-555`：`writeAll` 在串行 `writeQueue` 上阻塞发送；`completion` 在字节写入内核 socket 后回调；`TCP_NODELAY=1`（218）；client fd 无 `SO_SNDTIMEO` | 实际 FPS 受 USB 吞吐与内核发送缓冲吸收能力制约；无传输层限速，但大帧/背压会推高单帧耗时 |
| Android 接收 | `Connection.kt:326-339`：`decoder?.submit(payload, 9, length-9, pts, key)`；每 5s 打印 `received X fps` | 解析无节流；受 socket 读与 `VideoDecoder.lock` 竞争影响 |
| Android MediaCodec 解码 | `VideoDecoder.kt:107-128, 177-217, 237-247`：`FEATURE_LowLatency` 优先、`KEY_PRIORITY=0`、`KEY_OPERATING_RATE=32767`；输入队列上限 `3`（消耗中）/`30`（首帧前），溢出清空并请求关键帧；硬件解码器 | 无限定 60Hz；实际解码率受 SoC 硬件解码能力与输入到达率限制 |
| Surface 合成 | `MainActivity.kt:265-270` `view.holder.surface?.setFrameRate(streamFps.toFloat(), Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE)`（捕获异常仅记日志）；`onCreate:83-87` **不设置 `preferredDisplayModeId`**，保持系统自然刷新率模式 | `FIXED_SOURCE` 声明固定源帧率；若系统显示刷新率低于 `streamFps` 或省电模式锁帧，将限制实际显示 FPS（需实机验证） |
| 上屏节奏 | `VideoDecoder.kt:34-46, 250-256, 266-279`：`Choreographer.getInstance()` 在 decoder looper 上创建；`onOutputBufferAvailable` 只保留最新 `pendingOutputIndex`（旧输出 `releaseOutputBuffer(older,false)`），`postFrameCallback` 在下一个 vsync `releaseOutputBuffer(index,true)` | **非硬编码 60Hz**，跟随 Android 屏幕 vsync；`Choreographer` 与"最新帧胜出"构成上屏节流（等于 vsync 频率，约 60–144Hz，视设备/模式） |

### 5.2 自动码率与 USB 吞吐

`Encoder.autoBitrateMbps(width,height,fps) = min(80, max(12, 0.18 * w * h * fps / 1e6))`（`Encoder.swift:21-24`）：**与 FPS 线性绑定**。例：1920×1080@60≈22.4 Mbps、@120≈44.8 Mbps；2400×1600@60≈41.5 Mbps、@120≈83→钳位 80 Mbps。GUI 手动码率上限 120 Mbps（`SettingsView.swift:58`）、CLI `--bitrate` 上限 200 Mbps（`Config.swift:67`）。80–120 Mbps 在 USB 2.0 理论带宽内，但叠加 `adb reverse` 与协议开销的实际吞吐**未经测试，不能承诺**；且高 FPS 下码率翻倍可能先于编解码成为瓶颈（P2-1 相关）。

### 5.3 六种 FPS 必须区分

| 类别 | 代码表现 | 是否可从源码断言为实际值 |
|---|---|---|
| 1. 协议允许的最大 FPS | `HELLO.maxFps` / `CONFIG.fps` 校验 `1...240`（`Protocol.swift:241,315`；`Protocol.kt:274,325`）；CLI `--fps 1...120`（`Config.swift:66`） | 是，协议/CLI 上限；非实际运行值 |
| 2. Mac 实际采集 FPS | `Capturer.minimumFrameInterval = 1/fps` + 仅 `.complete` 帧；`FrameGate.logStats` 输出 `captured/s` | **否**，需实机读取 `pipeline:` 日志；受虚拟屏 60Hz 与屏幕变化影响 |
| 3. Mac 实际编码 FPS | `FrameGate` 单帧在途门控 + `Encoder` 实时硬件编码；`pipeline: encoded/s`、`coalesced/s` | **否**，需实机测量 |
| 4. 网络传输 FPS | `Server.startStats` 每 5s 输出 `stats: X fps sent ... Mbit/s` | **否**，需实机测量 |
| 5. Android 实际解码 FPS | `Connection.handleMessages` 每 5s 输出 `received X fps` | **否**，需实机测量 |
| 6. Android 实际显示 FPS | `Choreographer` vsync + `Surface.setFrameRate(config.fps, FIXED_SOURCE)` + 系统显示模式 | **否**，源码无显示 FPS 日志，需实机/系统工具验证 |

**不得把 `Config.fps` / `CONFIG.fps` / `Surface.setFrameRate` 的配置值当成实际运行 FPS。**

---

## 6. 并发、队列与延迟审计

### 6.1 连接与写队列共享关系

- **单 TCP 连接**：FRAME、CURSOR、CONFIG、PONG、BYE（Host→Android）与 TOUCH、RESIZE、PING、KEYFRAME_REQUEST、AUTH、HELLO、ERROR（Android→Host）全部走同一条 `127.0.0.1:27183`（adb reverse）。
- **Host 写队列**：`Server.writeQueue`（串行 DispatchQueue，37 行）承载 `send()`（CURSOR/CONFIG/PONG/BYE）与 `sendFrame()`（FRAME），不交错（`Server.swift:159-203`）。`sendFrame` 的 completion 回调驱动 `FrameGate.release()`，因此任一时刻最多 1 个 FRAME 任务进入写队列；但 CURSOR 任务可无限累积。
- **Android 写线程**：`Connection.writer` 单线程 `ScheduledExecutor`（64 行）承载 PING（1s 周期）与 TOUCH/RESIZE/KEYFRAME_REQUEST；`writeLocked` 同步 `writeLock`；任务队列无界。Android 不写视频数据。
- **大帧是否阻塞控制消息**：**是，在 Host 出站方向**。`writeAll` 是阻塞 `send()` 循环且 client fd **未设置 `SO_SNDTIMEO`**（`Server.swift:546-555`；500ms 发送超时只设在 reject-only fd，`292` 行）。一个大 FRAME（上限 16 MiB，典型数十至数百 KB）在 TCP 缓冲满时需等待对端消费，期间同一 `writeQueue` 上的 CURSOR/CONFIG/PONG/BYE 全部排队；同时 `Server.flush()`（185）、`readLoop` 清理（524）与 `handleAuthenticated`（410）的 `writeQueue.sync {}` 会等待该写完成。
- **入站方向不受出站阻塞**：`Server.readLoop` 是独立线程，`Session.received(.touch)` 直接投递 `InputInjector.queue`，不与 `writeQueue` 互斥；由于 TCP 全双工，TOUCH→CGEvent 不被出站大帧直接阻塞（但可能被 PONG/CURSOR 排队延迟间接影响观测）。

### 6.2 锁竞争、主线程阻塞、无界队列与积压

| 项 | 源码结论 |
|---|---|
| 锁竞争 | `FrameGate.lock`（NSLock，短临界区）、`Encoder.lock`（仅 `forceKey`）、`Server.lock`/`transitionLock`、`InputInjector.suppressionLock`；Android `VideoDecoder.lock`（`synchronized(lock)`）覆盖 `submit`/`feed`/`renderTick`/Codec 回调，读线程 `submit` 可与 decoder 线程的 `feed`/`releaseOutputBuffer` 短暂互斥；无长耗时操作在锁内（网络写不在锁内） |
| 主线程阻塞 | Android UI 线程仅执行 `applyCursor`（PopupWindow update）、`layoutVideo`（layoutParams）、`onStreamConfig`、`resizeCheck`，均为轻量操作；`Choreographer` 视频上屏回调运行在 `decoder` HandlerThread（`VideoDecoder.kt:38-46`），不占 UI 线程。Host `VirtualDisplay` 的等待在主线程 `onMain`（`Session.swift:446`），但只发生在建屏/RESIZE 阶段 |
| 无界队列 | ① Host `Server.writeQueue.async` 无界且 CURSOR 不合并（`193-203`）；② Android `Connection.writer` 无界任务队列（64, 122）。已知有界：Host `FrameGate`（1+1）、`Capturer.queueDepth=2`、Android `VideoDecoder.frames`（3/30）与 `pendingOutputIndex`（1） |
| 视频帧积压 | 已被 `FrameGate` + Android 最新输出单槽双重限制，无无界积压 |
| 输入事件背压 | Android `TouchSender` 8ms MOVE 节流；Host `InputInjector.queue` 串行无显式上界（由节流与 TCP 自然限流） |
| 异步回调竞态 | Host 使用 `connectionID` + `tokenGeneration` + `streamGeneration` + `writeQueue.sync` + `transitionLock`（`Server.swift:384-427, 479-534`；`Session.swift:226-248, 353-389`）；Android 使用 `currentEpoch/authenticatedEpoch/pingEpoch`（`Connection.kt:53-58, 131-150`）和 `AtomicReference`/CAS 光标（74-77）。整体代际防护较完整；**唯一明显缺失是 `InputInjector` 状态不随连接/流代际清理**（P0-1） |
| RESIZE 与 TOUCH 并发 | `Session.received` 的 `.resize` 进入 Session queue，而 `.touch` 在读者线程立即处理（`Session.swift:229, 243-246`）；`InputInjector.handle` 在入队前按当时 `CGDisplayBounds` 算全局坐标，`isMuted` 仅在 `handle` 入口检查，不在 `process` 中复查；Android 300ms `RESIZE` 防抖与 `layoutVideo` 可能先于 Host 更新显示模式（P1-4） |
| 断连后旧消息污染 | 连接/epoch/流代际校验能防止旧 TCP 消息写入新连接或旧断开回调停新流；但 `InputInjector` 的 `state/lastTapTime/clickCount/scrollRemainder` 跨会话残留（P0-1/P2-4 相关） |

### 6.3 是否有必要拆分输入控制与视频数据为两条 TCP 连接？

**结论：当前源码不足以证明必须新增第二条 TCP 连接；先修复现有共享队列的有界化与写超时。**

证据与推理：
1. TOUCH（手机→Mac）与 FRAME/CURSOR（Mac→手机）方向相反，TCP 全双工 + 独立读线程意味着 TOUCH→CGEvent 路径**不排队在出站视频写队列之后**（`Server.swift:479-534` vs `163-203`）。
2. 现有 `FrameGate` 将 FRAME 出站限制为"最多 1 帧在途 + 1 帧 pending"，单帧典型几十 KB（由 `stats:` 日志的 `avg frame KB` 可观测），在 USB + loopback 条件下通常可在毫秒级写完；没有实测证据表明长尾帧写会持续阻塞 CURSOR/PONG。
3. 真正的结构性风险是 `writeQueue.async` 无界 + CURSOR 不合并 + client fd 无写超时（P1-6/P1-2），这三点在**单连接内即可修复**，不需要增加连接、端口、认证槽与状态同步复杂度。
4. 若后续实机测得高码率/高 FPS 下 `cursor msgs/s` 与 CURSOR 端到端延迟随 `avg frame KB` 明显恶化，再基于量化数据评估控制通道分离；在 V3 单连接 + AUTH 单会话绑定架构下，增设连接还需重新设计 AuthGate 认证槽与 3 次失败计数策略，代价显著。

---

## 7. 文档与源码差异记录（以源码为准）

| 差异 | 源码事实 | 文档表述 |
|---|---|---|
| Android AUTH 状态 | `Connection.kt:23-27, 176-216, 288-300` 已在每次连接先发 AUTH、受 AuthGate 5s 超时/3 次失败/TTL 约束；`MainActivity.kt:111-123, 179-194` 读取 Token 文件并写 ACK | `docs/PROTOCOL.md` 前言/§6.2/§11、`docs/ARCHITECTURE.md` §6 仍称 Android AUTH "尚未接入/待 M5-007D" |
| 严格校验接入 | `Server.readLoop:505` 使用 `parseIncoming` 严格校验所有入站；`Connection.handleMessages:296` 对首条 Host 消息使用 `parseHostMessage` | 上述文档 §7/§11 称连接层"仍未接入严格校验" |
| HELLO 版本接受 | `Protocol.swift:229-234` 严格解析要求 `version == 3`；`Session.hello:254-259` 仍保留 `v1/v2/v3` 分支但实际只能收到 v3 | `docs/ARCHITECTURE.md` §7.1 仍写 `version ∈ {1,2,3}` |
| Android 稳态 Host 消息校验 | `Connection.handleMessages:302-347` 为手写最小长度检查（未复用 `parseHostMessage`），CURSOR `shape` 未校验 0/1，CONFIG 按本地 `Protocol.VERSION>=3` 偏移解析 | `docs/PROTOCOL.md` §3.1 要求按协商结果解析、§7 要求全量校验 |
| 高刷支持 | GUI 已提供 30/60/90/120 选项；`VirtualDisplay.apply` 仍固定 60Hz | `SPEC.md:319, 660` 与 `docs/IMPLEMENTATION_GAP_REPORT.md:235` 以 60 FPS 为基线，未记录 120 选项与虚拟屏 60Hz 的矛盾 |

---

## B. 实现情况矩阵

| 审计项目 | 当前实现 | 状态 | 源码位置 | 风险说明 |
|---|---|---|---|---|
| 独立 PopupWindow 光标层 | 独立子窗口、不拦截触摸、深浅箭头、pt 缩放、独立 8ms 轮询→vsync 应用 | 已实现 | `MainActivity.kt:97-107, 309-342`；`CursorView.kt`；`CursorTracker.swift` | 刘海/圆角无 inset 处理，需实机验证 |
| 光标隐藏与生命周期 | 隐藏仅置 child `INVISIBLE`，`onDestroy` 才 `dismiss()` | 部分实现 | `MainActivity.kt:136-139, 318-321, 344-348` | 窗口与子视图生命周期不对称（P3-2） |
| 光标与视频帧同步 | 无帧序号/时间戳关联；共用 TCP 有序与写队列 | 部分实现 | `Protocol.swift:428-436`；`Session.swift:353-406` | 视频丢帧/滞后时视觉错位（P1-2）；需实机验证 |
| 光标形状与 macOS 同步 | 仅深/浅两种箭头 + 亮度滞回；Hotspot 固定 (5,5)/28×40 | 部分实现 | `CursorTracker.swift:9-10, 62-69`；`CursorView.kt:25-28, 40-41, 64-70` | I-beam/手型/缩放光标不同步（P2-5） |
| 光标高频更新与队列合并 | 客户端 AtomicReference 合并；Host 写队列无界无合并 | 存在风险 | `MainActivity.kt:70-77`；`Server.swift:193-203` | 背压下队列增长与延迟（P1-2/P1-6） |
| 两套坐标变换一致性 | 扩展模式互为逆变换；镜像模式 bounds 源不对称 | 存在风险 | `CursorTracker.swift:53-70`；`TouchSender.kt:44-45`；`InputInjector.swift:48-53`；`Session.swift:338-341` | 镜像模式光标/触摸偏移，需实机验证（P1-3） |
| TOUCH DOWN/MOVE/UP/CANCEL | 完整映射，MOVE 8ms 节流（丢弃），多指中点 | 已实现 | `TouchSender.kt:15-45`；`Protocol.kt:96-99` | 120/144Hz 触控采样下丢 MOVE（P2-3） |
| 单击/双击 clickCount | 300ms/20pt 合并，`.mouseEventClickState` 设置 1/2 | 部分实现 | `InputInjector.swift:98-106, 120-124` | 跨断连/RESIZE 状态不清理；实机语义待验证（Q2） |
| 长按/拖拽/右键/滚动 | 500ms 长按右击、10pt 拖拽阈值、双指像素滚动 | 已实现 | `InputInjector.swift:55-118`；`Config.swift:29-32` | 手势启发式与 macOS 语义差异需实机验证（Q3） |
| 鼠标按下/抬起状态一致性 | 正常路径成对；断连/静音不重置 InputInjector | 存在风险 | `InputInjector.swift:55-96`；`Session.swift:181-204, 425-436` | **Mac 可能卡在按下态**（P0-1/P1-1） |
| TOUCH 队列、乱序与 epoch | 单写线程 + epoch 校验；TCP 有序 | 已实现 | `Connection.kt:117-150`；`Server.swift:479-505` | 断连期消息按设计丢弃；无重传 |
| PopupWindow 触摸穿透 | `isTouchable=false`、`isFocusable=false` | 已实现 | `MainActivity.kt:99-107`；`CursorView.kt:57-61` | Android 系统手势拦截需实机验证（Q5） |
| V3 5 字节头与 FRAME/CURSOR | 共用 `[u8 type][u32 length]`，大端，16 MiB 上限 | 已实现 | `Protocol.swift:3-4, 389-396`；`Protocol.kt:5-10, 75-85` | 保持兼容基线，不重写头 |
| CURSOR 关联 FRAME | 无序号/时间戳，仅 6B 绝对归一化位置 | 未实现 | `Protocol.swift:428-436`；`Protocol.kt:409-416` | 只能按现有载荷/能力位扩展（P2-2） |
| FPS 协商字段 | `HELLO.maxFps`、`CONFIG.fps`；无独立 FPS 能力字段 | 部分实现 | `Protocol.kt:87-90, 314-330`；`Protocol.swift:226-246, 399-412` | 上限 240(协议)/120(CLI)，默认 60 |
| 采集 FPS | `minimumFrameInterval=1/fps`、`queueDepth=2`、仅 `.complete` | 部分实现 | `Capturer.swift:13-31, 98-106` | 实际采集率未测；受虚拟屏 60Hz 制约 |
| CGVirtualDisplay 刷新率 | 硬编码 60Hz | 存在风险 | `VirtualDisplay.swift:140` | GUI 90/120 选项在扩展模式无实际增益（P2-1） |
| VideoToolbox 编码帧率 | `ExpectedFrameRate=fps`、实时、无 B 帧、自动码率线性绑定 fps | 已实现 | `Encoder.swift:21-70` | 实际编码 FPS 需实机测量 |
| 编码队列/积压 | `FrameGate` 1 在途 + 1 pending，latest-frame-wins | 已实现 | `Session.swift:8-81` | 无积压；每 5s 日志可观测合并率 |
| TCP 写队列与背压 | 单串行 `writeQueue`；无界 CURSOR；client fd 无写超时 | 存在风险 | `Server.swift:37, 163-203, 546-555` | 大帧可阻塞控制/光标消息（P1-6） |
| Android 解码输出能力 | 硬件低延迟优先、`KEY_OPERATING_RATE=32767`、有界输入队列 | 已实现 | `VideoDecoder.kt:107-128, 177-217` | 实际解码 FPS 需实机测量 |
| `Surface.setFrameRate` / Choreographer | 按 `CONFIG.fps` 调 `FIXED_SOURCE`；vsync 最新帧上屏；不锁最高模式 | 已实现 | `MainActivity.kt:83-87, 265-270`；`VideoDecoder.kt:34-46, 250-279` | 非硬编码 60Hz，但受系统显示模式/省电策略影响，需实机验证 |
| 键盘修饰键与鼠标组合 | TOUCH 无 flags 字段；CGEvent 未设 `.flags` | 未实现 | `Protocol.kt:96-99`；`InputInjector.swift:120-124` | Shift/Command 组合不可由手机产生（P2-4） |
| 文档与源码一致性 | 文档部分停留在 M5-007C/D 之前 | 存在风险 | `docs/PROTOCOL.md` §6/§11、`docs/ARCHITECTURE.md` §6/§7.1 | 以源码为准，记录于 §7 |

**统计**：矩阵共 24 项；其中 `已实现` 10 项、`部分实现` 6 项、`未实现` 2 项、`存在风险` 6 项（另有若干已实现/部分实现项附带"需要实机验证"标记）。

---

## C. 关键问题清单（按优先级）

> 每个问题的"实机验证"栏标明是否需要目标设备（OnePlus Pad 2 Pro / Android 16 + macOS 26.x）验证。源码证据可直接确认逻辑缺口的，标注"源码证据明确；实机复现/影响待验证"。

### P0：影响基本输入正确性、导致功能失效

#### P0-1 断连/超时后 `InputInjector` 不重置，Mac 可能持续认为鼠标处于按下状态
1. **具体问题**：Android 已结束拖拽（或连接中断），Mac 端仍保持 `leftMouseDown` 状态，后续鼠标移动/点击可被误判为持续拖拽；窗口边缘缩放或标题栏操作失效。
2. **代码证据**：`InputInjector.swift:55-96`（`.dragging` 仅在 up/cancel 中 `post(.leftMouseUp)`，无超时/断连清理）；`Session.swift:181-204` `clientDisconnected` 与 `425-436` `stopStream` 只停 `cursorTracker/gate/capturer/encoder`，不触碰 `injector`；`Session.swift:177` `injector` 创建后跨会话复用；`Connection.kt:117-124`（`authenticatedEpoch==0` 时 `send` 直接丢弃后续 UP）；`Connection.kt:254, 263`；`Server.swift:420-421`（3s `SO_RCVTIMEO`）。
3. **产生机制**：DOWN + 超 10pt MOVE → Host 已发 `.leftMouseDown` → TCP 断开/读超时 → Android UP 被 `Connection.send` 丢弃 → Host `.dragging` 永久保留，直到未来另一次 UP/CANCEL。
4. **影响范围**：所有拖拽、窗口缩放、标题栏拖动、断线重连、USB 瞬断；与 Q1/Q4 直接相关。
5. **建议解决方向**：在 `Session.clientDisconnected`/`stopStream` 中同步调用 `InputInjector.cancelAll()`（若处于 `.dragging` 补发 `.leftMouseUp`，重置 `state=.idle`、递增 `longPressToken`、清零 `lastTapTime/lastTapPoint/clickCount/scrollRemainder`）；或按连接代际重建 `InputInjector`。同时可增加按下状态看门狗。
6. **实机验证**：**需要**（源码证据明确；需在目标设备/Mac 上复现确认 macOS 卡在按下态）。

### P1：影响同步、稳定性或明显增加延迟

#### P1-1 布局变更 1.5s 静音直接丢弃 TOUCH，可能断裂 DOWN→MOVE→UP 链或触发误右击
1. **具体问题**：显示重配置（排列、镜像/扩展切换、RESIZE）期间触摸被静默丢弃；拖拽中的 UP 丢失可造成与 P0-1 相同的按下态残留；`.pending` 状态可能被 500ms 定时器触发意外右击。
2. **代码证据**：`main.swift:35` 注册 `CGDisplayRegisterReconfigurationCallback` → `InputInjector.muteAfterLayoutChange()`；`InputInjector.swift:19-36`（`suppressionDeadline = now + 1500ms`，`handle` 中 `guard !Self.isMuted else { return }`）；`InputInjector.swift:55-96`（`process` 不检查静音，`.dragging` 无看门狗，`.pending` 500ms 长按定时器）。
3. **产生机制**：静音前已入队的 DOWN/MOVE 进入 `.pending/.dragging`，静音期间新 MOVE/UP 在 `handle` 入口返回；状态机永不到达 UP/CANCEL。
4. **影响范围**：GUI 显示器排列调整、横竖屏、扩展/镜像切换时的输入正确性。
5. **建议解决方向**：进入静音时向 `process` 投递显式 CANCEL（合成 `leftMouseUp`、清除长按定时器），并在 `process` 中复查静音；或将静音仅作用于新 DOWN，允许已有触摸链正常收尾。
6. **实机验证**：**需要**（源码证据明确；误右击/卡住按下态的实际表现待验证）。

#### P1-2 CURSOR 与 FRAME 无关联且 Host 写队列无合并/上界，高负载下延迟与错位
1. **具体问题**：光标与画面可能不同步；高频 CURSOR 消息堆积在共享写队列，增加延迟与内存占用。
2. **代码证据**：`CursorTracker.swift:31-35, 71-74`（8ms 轮询 + 变化去重）；`Protocol.swift:428-436`、`Protocol.kt:409-416`（CURSOR 仅 6B，无 pts/帧号）；`Session.swift:401-406` → `Server.swift:159-160, 193-203`（`writeQueue.async` 无界、无合并）；`Session.swift:8-81`（FRAME 可被合并丢弃）；`MainActivity.kt:309-314`（客户端合并）；`docs/ARCHITECTURE.md` §4/§8.2 将 CURSOR 合并列为目标但未实现。
3. **产生机制**：最新光标反映当前 Quartz 指针，而屏幕画面可能是数帧之前的内容；若写队列被大帧或背压拖慢，CURSOR 数量可达 ~125/s 且无覆盖机制。
4. **影响范围**：快速移动指针 + 视频丢帧/高运动画面、高 FPS 与高码率场景。
5. **建议解决方向**：在 `Server` 写路径增加"单一最新 CURSOR 槽"合并（与 `FrameGate` 思路一致）+ 控制队列容量上界；若实机仍观察到可见错位，再按 §4.4 通过能力位门控的 CURSOR 载荷扩展携带 `FRAME.ptsMicros` 或单调时间戳（**不修改 5 字节头**）。
6. **实机验证**：**需要**（`stats: cursor msgs/s`、`pipeline: coalesced/s` 与实际观感需实测）。

#### P1-3 镜像模式下光标、触摸与 CONFIG 的 display bounds 来源不对称
1. **具体问题**：镜像模式下 CURSOR 归一化、TOUCH 反归一化与 `CONFIG.displayWidthPt/HeightPt` 可能使用不同显示器的 `CGDisplayBounds`，导致光标显示偏移与触摸落点偏移。
2. **代码证据**：`Session.swift:338-341`（`config.mirror` 时 `displayBounds = CGDisplayBounds(CGMainDisplayID())` 用于 CONFIG pt 尺寸）；`Session.swift:403` `cursorTracker.start(displayID: display.displayID)` + `CursorTracker.swift:53-70` 用 `CGDisplayBounds(displayID)`（虚拟屏）；`Session.swift:229` `injector?.handle(t, displayID: display.displayID)` + `InputInjector.swift:50-51` 同样用虚拟屏 bounds；`Session.swift:313-334` 镜像流尺寸按主屏宽高比推导。
3. **产生机制**：镜像时若虚拟屏与主屏的分辨率/原点存在短暂或持续差异，三条链路的归一化基准不一致；`Session.swift:315-321` 注释显示历史上已因镜像宽高比不匹配出现过"光标高度偏移"。
4. **影响范围**：镜像模式、镜像开启/关闭与显示模式切换过程。
5. **建议解决方向**：在 `startStream` 中把同一份 `displayBounds` 显式传给 `CursorTracker` 与 `InputInjector`（或让 `InputInjector.handle` 接收 bounds 而非 displayID），使 CURSOR/TOUCH/CONFIG 共用单一基准。
6. **实机验证**：**需要**（镜像下虚拟屏与主屏 bounds 是否始终一致需实测）。

#### P1-4 RESIZE 与 TOUCH 并发时缺少坐标代际同步
1. **具体问题**：旋转/折叠/RESIZE 期间触摸可能按旧显示器 bounds 或新视图尺寸解释，造成点击错位或拖拽链断裂。
2. **代码证据**：`MainActivity.kt:222-249`（300ms 防抖发 RESIZE，`layoutVideo()` 改变 view 尺寸）；`Session.swift:226-248`（`.resize` 入 Session queue，`.touch` 在读者线程立即调用 `InputInjector.handle`）；`InputInjector.swift:48-53`（坐标在 `queue.async` 前按当时 `CGDisplayBounds` 计算，静音只在 `handle` 入口检查）；`Session.swift:284-291`（`stopStream → display.resize → startStream`）。
3. **产生机制**：TOUCH 与 RESIZE 同走手机单写队列、顺序到达，但 Host 侧 TOUCH 绕过 Session queue 直接处理；已入 `InputInjector.queue` 的事件仍按旧 bounds 注入；Android 视图尺寸可能先于 Host 虚拟屏模式变化。
4. **影响范围**：横竖屏切换、折叠屏、分辨率/模式变更时的输入。
5. **建议解决方向**：为 TOUCH 关联 stream/display 代际（或让 TOUCH 经 Session queue 序列化到 resize 完成后再处理），并在 `InputInjector.process` 内复查静音/代际。
6. **实机验证**：**需要**（源码可确认竞态路径，实际错位概率需实测）。

#### P1-5 Surface 丢失重建后指针静止时覆盖层可能保持隐藏
1. **具体问题**：Android Activity 进入后台再回到前台，若 Mac 指针未移动，光标覆盖层可能一直不显示。
2. **代码证据**：`MainActivity.kt:224-227, 344-348`（`surfaceDestroyed` → `hideCursorNow()` 仅置 `pendingCursor=HIDDEN` 与 `INVISIBLE`）；`Session.swift:425-436`（仅 `stopStream` 调 `cursorTracker.stop()`，Surface 丢失不断连、不停流）；`CursorTracker.swift:71-74` 的 `state != last` 去重使静止指针不重发 CURSOR；`MainActivity.kt:259-260` 注释假设"新流会推送新 CURSOR"，但纯 Surface 重建无新流。
3. **产生机制**：隐藏状态是 Android 本地动作，Host 光标追踪器状态未变且不会重发，重建后无触发源恢复可见。
4. **影响范围**：应用后台/前台切换、Surface 销毁重建。
5. **建议解决方向**：Android `surfaceCreated` 请求关键帧时，Host `Session.received(.keyframeRequest)`（231-238）除 `encoder.requestKeyframe()` + `capturer.redeliverLast()` 外，同时强制重发一次当前 `CURSOR`；或 `CursorTracker` 暴露 `forceSend()`。无需改动协议。
6. **实机验证**：**需要**（源码证据明确；需确认后台切换路径是否复现）。

#### P1-6 Server 共享写队列无界且 client fd 无写超时，大帧阻塞控制/光标消息
1. **具体问题**：TCP 背压或慢读端下，大 FRAME 的 `writeAll` 阻塞整个 `writeQueue`，CURSOR/CONFIG/PONG/BYE 全部排队且队列无上界；断连清理的 `writeQueue.sync {}` 也可能被拖住。
2. **代码证据**：`Server.swift:37, 159-203`（`send` 与 `sendFrame` 共用串行 `writeQueue`，`enqueue` 无界）；`Server.swift:546-555` `writeAll` 无超时；`Server.swift:420-421` 只设置了 `SO_RCVTIMEO=3s`，仅 reject-only fd 在 `292` 行设置 `SO_SNDTIMEO=500ms`；`Server.swift:185, 410, 524` 的 `writeQueue.sync {}`。
3. **产生机制**：`sendFrame` completion 在 `writeAll` 返回后调用；内核发送缓冲填满后 `send()` 阻塞，后续所有控制消息等待；队列堆积拖慢断线回收。
4. **影响范围**：高码率/高 FPS、USB 吞吐不足、弱连接、异常断连清理延迟；与 P1-2 叠加。
5. **建议解决方向**：给 client fd 设置有限 `SO_SNDTIMEO`（或带超时的非阻塞写）并在写失败时主动断开；为控制队列设容量上限与合并（CURSOR 单槽，P1-2）；`ERROR/BYE/CONFIG` 优先。暂不新增 TCP 连接（见 §6.3）。
6. **实机验证**：**需要**（需实测高负载下写延迟与队列堆积）。

### P2：影响高刷新率及后续扩展

#### P2-1 CGVirtualDisplay 模式刷新率硬编码 60，GUI 90/120 FPS 选项在扩展模式下无法落地
1. **具体问题**：GUI 可选 90/120 FPS，CLI `--fps` 允许 1..120，但扩展模式虚拟显示器模式始终以 60Hz 注册；自动码率却按所选 fps 翻倍增长。
2. **代码证据**：`VirtualDisplay.swift:140` `CGVirtualDisplayMode(width:UInt(w), height:UInt(h), refreshRate: 60)`；`Config.swift:10, 66`；`Models.swift:96, 123`；`SettingsView.swift:32`；`Session.swift:265`（`fps=min(config.fps, phone maxFps)`）；`Capturer.swift:19`；`Encoder.swift:21-24, 57`；`MainActivity.kt:268`。
3. **产生机制**：虚拟显示器是扩展模式的采集源，其显示刷新率固定 60Hz → 60Hz 以上的内容更新来源受限；同时 `autoBitrateMbps ∝ fps` 会把码率与带宽/USB 负载推高（@120fps 最高 80 Mbps）。镜像模式采集主屏，可能不受虚拟屏 60Hz 限制，但仍需采集/编码/传输全链路验证。
4. **影响范围**：90/120 FPS 目标、高刷下的码率与 USB 吞吐、光标/视频同步。
5. **建议解决方向**：把协商后的 fps 传入 `VirtualDisplay.apply` 的 `CGVirtualDisplayMode.refreshRate`（并验证私有 API 是否接受 >60 及 `set-mode` 是否保留该刷新率）；在测得真实采集/编码/USB 吞吐前，不要盲目提高自动码率；同步核对 GUI 选项与设备实际能力。
6. **实机验证**：**必须**（60/90/120 全链路实测，不得承诺未测指标）。

#### P2-2 协议缺少 CURSOR↔FRAME 时序关联与 FPS 能力协商字段
1. **具体问题**：CURSOR 无法绑定到具体 FRAME；HELLO/CONFIG 只有单值 `maxFps`/`fps`，无刷新率区间、CURSOR 频率或逐帧能力标识。
2. **代码证据**：`Protocol.swift:226-246, 304-349, 428-436`；`Protocol.kt:87-90, 96-99, 314-362, 409-416`；`Config.swift:10`；`Session.swift:265`。
3. **产生机制**：V3 最小模型设计（见 `docs/PROTOCOL.md` §5.4、§5.9）本就不含序号/时间戳；高频 CURSOR 与 FRAME 无共同时间基准。
4. **影响范围**：高刷下的同步精度、未来自适应帧率/动态码率。
5. **建议解决方向**：按 §4.4 在**现有 V3 载荷与能力位**内扩展（放宽 `capabilities` 严格掩码、能力位门控的可变长 CURSOR 载荷携带 FRAME `ptsMicros` 或单调时间），保持 5 字节头与 V3↔V3 基线。
6. **实机验证**：扩展实施后需要；当前仅评估，不改协议。

#### P2-3 Android 8ms MOVE 节流丢弃中间事件且无尾随补发
1. **具体问题**：触控采样率高于 125Hz 时约一半 MOVE 被直接丢弃；节流的最后一个 MOVE 若早于 UP <8ms，中间轨迹不发送（UP 仍携带最终位置）。
2. **代码证据**：`TouchSender.kt:23-27`（`if (now - lastMoveMs < 8) return true`）；`InputInjector.swift:77-85`（靠 MOVE 触发拖拽/滚动与 `lastPoint` 更新）。
3. **产生机制**：固定 8ms 节流无累积/尾随补发；`docs/IMPLEMENTATION_GAP_REPORT.md:39` 记录目标设备最高约 144Hz，触控采样可能高于 125Hz。
4. **影响范围**：高刷设备上的拖拽/滚动平滑度与短距离手势响应。
5. **建议解决方向**：改为"最新 MOVE 合并 + UP 前补发尾随 MOVE"或按实际触控采样率调参；先在目标设备测量 `InputInjector` 收到的 MOVE 频率和手势质量。
6. **实机验证**：**需要**。

#### P2-4 TOUCH / CGEvent 不携带键盘修饰键，Shift / Command 组合操作不可用
1. **具体问题**：手机触摸无法与 Shift/Command/Option/Control 组合；即使按住 Mac 物理修饰键，注入的鼠标 CGEvent 也可能不带相应 flags。
2. **代码证据**：`Protocol.kt:96-99`、`Protocol.swift:255-263`（TOUCH 7B 无 flags 字段）；`InputInjector.swift:120-124` `post()` 未调用 `e.setFlags(...)` 或设置 `.flags`。
3. **产生机制**：协议与注入层均无修饰键状态传递/读取。
4. **影响范围**：Shift/Command 点击、多选、Command+拖拽等；对应回归测试项。
5. **建议解决方向**：先实机确认 macOS 是否把物理修饰键自动合并到 `.cghidEventTap` 注入事件；若不支持，可通过 TOUCH 载荷扩展或读取 `CGEvent(source:nil)?.flags` 并在 `post()` 中设置（不改 5 字节头，需能力协商）。
6. **实机验证**：**需要**。

#### P2-5 光标形状仅深/浅箭头且 Hotspot 硬编码，未同步 macOS 系统光标
1. **具体问题**：文本输入、链接悬停、窗口边缘缩放等场景下 Android 箭头与 macOS 实际光标（I-beam/手型/缩放）不一致；Hotspot 固定 (5,5)。
2. **代码证据**：`CursorTracker.swift:9-10, 62-69`（shape 仅 0/1，亮度切换）；`Capturer.swift:53-87`（仅亮度采样）；`CursorView.kt:25-28, 40-41, 64-70`；`Protocol.swift:330-337`、`Protocol.kt:341-349`（CURSOR shape 严格 0/1）。
3. **产生机制**：V3 CURSOR 仅定义两种箭头样式与固定资源 hotspot。
4. **影响范围**：光标视觉保真度、窗口缩放时的交互提示、深色/复杂背景切换响应（亮度采样约 15.6Hz）。
5. **建议解决方向**：能力位门控的 CURSOR 载荷扩展（形状枚举 + hotspot 坐标）或利用 `CGEvent(source:nil)` 读取系统光标类型；不改 5 字节头。
6. **实机验证**：若决定扩展，需要。

#### P2-6 Android 稳态入站消息未接入严格 V3 校验
1. **具体问题**：首条 Host 消息走严格 `parseHostMessage`，但之后 `CONFIG/FRAME/CURSOR` 使用手写最小长度检查；`CURSOR.shape` 未校验 0/1，`CONFIG` 布局按本地 `Protocol.VERSION` 判断而非协商结果，`MessageFramer`/`parseHostMessage` 纯函数在运行时未使用。
2. **代码证据**：`Connection.kt:277-368`（296 行单次 `parseHostMessage`；302-347 手写解析）；`Protocol.kt:365-398`（`MessageFramer` 未被 Connection 调用）；`Protocol.swift:232`（Host 严格版本=3）与 `Session.swift:254-259`（v1/v2/v3 分支）；`docs/PROTOCOL.md` §3.1、§7。
3. **产生机制**：握手后绕过严格解析器，导致畸形载荷容错能力不一致。
4. **影响范围**：协议健壮性、后续载荷扩展兼容性（如扩展 CURSOR 长度）。
5. **建议解决方向**：在 `Connection.handleMessages` 稳态路径统一调用 `parseHostMessage`（按协商版本/布局），用 `MessageFramer` 或等价严格分帧替换手写解析；不改动线格式。
6. **实机验证**：不需要（纯协议一致性，可由现有测试向量覆盖）。

### P3：长期维护与架构优化

#### P3-1 文档基线漂移
1. **具体问题**：`docs/PROTOCOL.md`、`docs/ARCHITECTURE.md` 多处仍称 Android AUTH 未接入、连接层未启用严格校验、`HELLO` 支持 v1/v2/v3，与当前 `1002ccd` 源码不符。
2. **代码证据**：`Connection.kt:23-27, 176-216, 296`；`Server.swift:222-239, 505`；`Protocol.swift:229-234`；对比 `docs/PROTOCOL.md` 前言/§6.2/§11、`docs/ARCHITECTURE.md` §6/§7.1。
3. **产生机制**：代码推进后文档未同步。
4. **影响范围**：后续维护判断与验收依据；不影响运行。
5. **建议解决方向**：由文档维护任务同步基线（本次只读审计不修改文档）。
6. **实机验证**：不需要。

#### P3-2 PopupWindow 隐藏时未 dismiss 的生命周期不对称
1. **具体问题**：光标不可见、Surface 销毁时仅将 `cursorView` 置 `INVISIBLE`，PopupWindow 窗口本体保持 showing 直至 `onDestroy`。
2. **代码证据**：`MainActivity.kt:136-139`（唯一 `dismiss()`）、`318-321`、`344-348`。
3. **产生机制**：显示/隐藏状态用子视图可见性而非窗口生命周期表达。
4. **影响范围**：后台/旋转时的窗口层残留；目前无功能失效证据。
5. **建议解决方向**：在持久隐藏或 `surfaceDestroyed` 时 `dismiss()`，显示前 `showAtLocation`，与 P1-5 合并处理。
6. **实机验证**：**需要**（确认后台/旋转稳定性）。

#### P3-3 双端坐标归一化分别实现且取整策略不同，缺少单一真源
1. **具体问题**：Host `CursorTracker` 用 `rounded()`，Android `TouchSender` 用 `toInt()` 截断；`bounds` 选择在镜像/扩展分支不一致（见 P1-3）；没有共享的归一化/反归一化函数或统一基准定义。
2. **代码证据**：`CursorTracker.swift:60-68`；`TouchSender.kt:44-45`；`MainActivity.kt:324-327`；`InputInjector.swift:50-51`；`Session.swift:338-341`。
3. **产生机制**：双端各自实现数学逆变换，误差 ≤1 LSB（约 0.05 px），无 off-by-one。
4. **影响范围**：当前影响可忽略；主要影响后续镜像/多屏/高刷扩展的一致性维护。
5. **建议解决方向**：在修复 P1-3 时统一 bounds 来源与取整约定，未来抽离纯函数做双端向量测试。
6. **实机验证**：不需要（数学链路已在 §3 完整核对）。

---

## D. 高刷新率可行性评估

> **原则**：以下只评估源码限制与需修改模块，**不承诺任何未经实测的 FPS 或延迟指标**。目标设备据 `docs/IMPLEMENTATION_GAP_REPORT.md:39` 为 OnePlus Pad 2 Pro（OPD2413，Android 16，2400×3392 @420dpi，面板最高约 144Hz）。

| 目标 | 当前实现限制（源码证据） | 需要修改的模块 | 是否需要协议变更 | 实机验证要求 |
|---|---|---|---|---|
| **60 FPS** | 协议/CLI/虚拟屏/采集/编码/Surface 的默认值均为 60（`Config.swift:10`、`VirtualDisplay.swift:140`、`Capturer.swift:19`、`Encoder.swift:57`、`MainActivity.kt:61, 268`）；全链路有界队列与 latest-frame-wins 已就绪（`Session.swift:8-81`、`VideoDecoder.kt:266-279`）；"实际 FPS"仍无实测基线 | 无必须修改；建议先修 P0-1、P1-1、P1-2/P1-6 保证输入与队列稳定，并补齐 FPS 实测日志解读 | 否 | **必须**：验证 `pipeline:`/`stats:`/`received` 三处日志与实际显示 FPS 是否稳定接近 60 |
| **90 FPS** | GUI 有 90 选项（`SettingsView.swift:32`），CLI 接受 `--fps 90`；但虚拟屏 `refreshRate=60`（`VirtualDisplay.swift:140`）限制扩展模式内容更新；`Capturer.minimumFrameInterval=1/90`、`Encoder.ExpectedFrameRate=90`、自动码率按 90 提升（`Encoder.swift:21-24`）；Android `Surface.setFrameRate(90, FIXED_SOURCE)` 生效取决于系统显示模式；TOUCH 8ms 节流不影响 90Hz 视频但会丢弃 >125Hz 的触控采样 | ① `VirtualDisplay.apply` 使 `refreshRate` 跟随协商 fps；② `InputInjector` 断连/静音清理（P0-1/P1-1）；③ `Server` CURSOR 合并与写超时（P1-2/P1-6）；④ 码率/USB 吞吐实测后调参 | **不需要协议变更**（`HELLO.maxFps` 上报设备实际刷新率、`CONFIG.fps=90` 已在 1..240 范围内） | **必须**：虚拟屏 90Hz 模式是否成功、SCK 是否输出 90、VT 编码/USB 是否跟上、Android 是否以 90Hz 显示 |
| **120 FPS** | 与 90 FPS 相同限制，且更突出：虚拟屏 60Hz 硬编码；自动码率 @120 翻倍（1080p≈45 Mbps、1600p≈80 Mbps 上限，`Encoder.swift:21-24`）；`FrameGate` 单帧在途意味着 120fps 下每帧总预算约 8.3ms（采集+编码+写 socket），任何阻塞都会触发 `coalesced` 丢帧；GUI/Settings 手动码率可到 120 Mbps、CLI 200 Mbps，超出实测 USB 吞吐风险更高；`Config.parse` 上限 120 与协议校验 240 不一致；`Surface.setFrameRate(120, FIXED_SOURCE)` 受系统刷新率/省电策略约束 | 除 90 FPS 所列外：① 按实测吞吐校准自动码率公式与上限；② 评估 `FrameGate` 在 8.3ms 预算下的合并率与 `writeAll` 超时；③ 评估是否需控制/视频写队列分离（仅在实测证明瓶颈后）；④ 评估能力位扩展以协商 FPS 范围与 CURSOR 关联时间戳（P2-2） | **不需要重写 5 字节头**；如需跨帧光标同步/FPS 区间能力，可在 V3 载荷+能力位内扩展（§4.4），但 120 FPS 本身不需要改协议 | **必须**：60/90/120 三档逐档采集、编码、发送、解码、显示 FPS 与合并率、码率、USB 吞吐、延迟完整记录 |

**高刷结论**：当前架构（单帧在途 + 客户端 latest-frame-wins + 独立光标层 + 16bit 归一化 + V3 5 字节头）**在结构上不排斥 90/120 FPS，协议字段已允许 1..240**；真正阻断扩展模式高刷的是 `VirtualDisplay.swift:140` 的 60Hz 硬编码，其次是没有实测吞吐基线以及队列/状态机的稳定性问题。不应在未经实测的情况下承诺 90/120 FPS 指标，也不应为高刷直接重写协议头或新增 TCP 连接。

---

## E. 改造建议（严格区分三类）

### E.1 必须修复的问题（输入正确性与稳定性前提）
1. **P0-1**：`Session.clientDisconnected`/`stopStream` 时清理 `InputInjector` 状态，补发未闭合的 `.leftMouseUp`；按连接代际隔离或重建注入器。
2. **P1-1**：布局重配置静音进入时投递 CANCEL 并在 `process` 内复查静音，避免拖拽链断裂与误右击。
3. **P1-4**：为 TOUCH 增加 display/stream 代际或将 TOUCH 序列化到 RESIZE 之后，修复并发坐标错配。
4. **P1-6 + P1-2**：给 client fd 设置写超时；`Server` 写队列增加单一最新 CURSOR 合并与容量上界，控制消息（ERROR/BYE/CONFIG）优先。

### E.2 建议优化的问题（体验与高刷前置）
1. **P1-3**：统一镜像/扩展模式下 CURSOR、TOUCH、CONFIG 的 `CGDisplayBounds` 来源。
2. **P1-5 + P3-2**：Surface 重建时强制重发一次 CURSOR（复用 `KEYFRAME_REQUEST` 路径），隐藏时规范 dismiss。
3. **P2-1**：`VirtualDisplay.apply` 的 `refreshRate` 跟随协商 fps，并做 60/90/120 实测后再决定是否提高自动码率。
4. **P2-3**：根据目标设备触控采样率实测调整/合并 MOVE 节流并补发尾随 MOVE。
5. **P2-6 + P3-1**：Android 稳态入站统一接入严格 `parseHostMessage`；同步文档与源码基线。
6. **P2-4 / P2-5 / P2-2**：仅在有明确产品需求与实测数据后，通过 V3 能力位 + 载荷扩展处理修饰键、光标形状/hotspot 与 CURSOR↔FRAME 时间戳。

### E.3 暂时不应该实施的改造
1. **不重写 5 字节协议头**、不引入 Magic/Version/Flags/Sequence/新消息类型；保持 V3↔V3 兼容基线（M0-003 决策）。
2. **不增加第二条 TCP 连接 / 不拆分离输入通道**，除非 §6.3 所述实测证明单连接写队列在修复有界化与写超时后仍是瓶颈。
3. **不提前引入 UDP、通用 `Transport` 抽象、Wi-Fi 传输或 `QUALITY`/`STYLUS` 消息**（V1 范围外）。
4. **不调整 `FrameGate` 单帧在途与 Android 最新帧上屏策略**，不在解码侧引入更大帧队列（会增加延迟）。
5. **不把 GUI 的 90/120 选项直接当作已支持能力对外承诺**，不在未测吞吐前提高自动码率上限。
6. **不顺带重构无关认证/Token/GUI 模块**；本次仅审计，不实施任何代码改动。

---

## F. 回归测试清单

| # | 场景 | 关注点 | 关联问题/代码 | 验证方式 |
|---|---|---|---|---|
| 1 | 普通移动 | 光标平滑、无拖影、坐标无偏移、指针静止时显示 | `CursorTracker`/`applyCursor` | 实机 + 观察 `stats: cursor msgs/s` |
| 2 | 单击 | 单击选窗/按钮、`clickCount=1`、无误右击 | `InputInjector.tap` | 实机 |
| 3 | 双击 | 连续 mouseDown 与 `clickCount=2`；跨断连/静音后不误合并 | `tap`、`lastTapTime` | 实机（Q2） |
| 4 | 长按 | ≥500ms 触发右键菜单，抬手后不残留左键状态 | `longPressToken`、右击成对 | 实机 |
| 5 | 连续拖拽 | DOWN→MOVE→UP 完整、无卡顿、无鼠标卡住 | `InputInjector.process` | 实机（Q1/Q4） |
| 6 | 窗口边缘缩放 | 边缘命中、拖拽链完整、松手后按钮抬起 | `post(.leftMouseDown, downPoint)` | 实机（Q1） |
| 7 | 标题栏双击最大化 | `clickCount=2` 被 macOS 识别、连续 mouseDown 正确 | `tap`/`post` | 实机（Q2） |
| 8 | 右键菜单 | 长按右击 + 菜单显示/关闭；不与后续点击混淆 | `process case 0` 定时器 | 实机 |
| 9 | Shift / Command 组合操作 | 组合点击是否生效、物理修饰键是否合并到注入事件 | `TOUCH` 无 flags、`post` 未设 flags | 实机（P2-4） |
| 10 | 跨屏拖拽 | 负原点/多显示器下光标与触摸落点一致、窗口可跨屏 | `CGDisplayBounds`、`DisplayArranger` | 实机（§3） |
| 11 | 视频丢帧时的光标表现 | `pipeline: coalesced/s` 上升时指针仍贴合物体或记录错位量 | `FrameGate`、CURSOR 无 pts | 实机 + 日志（P1-2） |
| 12 | RESIZE 与 TOUCH 并发 | 旋转/折叠期间点击/拖拽坐标正确、无卡住按下态 | `Session.received`、静音窗口 | 实机（P1-1/P1-4） |
| 13 | 横竖屏切换 | 新 `CONFIG`、letterbox、光标 hotspot/缩放、`ensureOnline` | `layoutVideo`/`resize` | 实机 |
| 14 | 连接异常断开 | 拖拽中断开后 Mac 不卡在按下态；重连后光标/输入恢复 | `clientDisconnected`、epoch | 实机（P0-1/Q4） |
| 15 | 长时间运行 | 1/4/8 小时无内存增长、无写队列堆积、无光标消失、统计日志稳定 | `Server.writeQueue`、`CursorTracker` | 实机长稳 + 日志 |
| 16 | 60 / 90 / 120 FPS 能力验证 | 三档分别记录协议 `CONFIG.fps`、虚拟屏模式、`pipeline:`、`stats:`、`received`、系统实际显示 FPS、码率与 USB 吞吐 | `VirtualDisplay.swift:140`、`Capturer`、`Encoder`、`Surface.setFrameRate` | 实机逐档测量（P2-1/D） |
| 17 | Surface 后台/前台重建 | 指针静止时返回前台光标仍可见，视频恢复关键帧 | `surfaceDestroyed`/`surfaceCreated`、P1-5 | 实机 |
| 18 | 镜像/扩展切换与镜像模式 | 光标与触摸落点一致、无高度偏移 | P1-3、`Session.startStream` | 实机 |
| 19 | Android 系统边缘手势 | 边缘下滑/返回是否吞掉 TOUCH 或产生 CANCEL | Q3/Q5 | 实机 |

---

## 结论摘要

- 光标覆盖层、V3 5 字节头协议、`FrameGate` 与 Android 最新帧渲染、Host 侧手势注入均已实现；扩展模式下光标与触摸坐标在数学上互为逆变换，归一化精度为 16 bit，无系统性 off-by-one。
- **源码证据明确的逻辑缺口**共聚焦在输入状态机生命周期（`InputInjector` 不随断连/静音清理，P0-1、P1-1）、共享写队列无界与无写超时（P1-6、P1-2）、Surface 重建后静止光标不恢复（P1-5）、Android 稳态严格校验未接入（P2-6），以及扩展模式虚拟屏 60Hz 硬编码（P2-1）。
- **必须实机验证**的项目包括：窗口边缘缩放与标题栏双击的真实 macOS 语义、Android 系统手势与修饰键行为、镜像模式 bounds 一致性、RESIZE/TOUCH 并发错位率、60/90/120 FPS 六类实际帧率与 USB 吞吐。
- 建议优先修复 P0-1、P1-2/P1-6、P1-1，再推进虚拟屏刷新率可配置与实测；保持 V3 协议与现有架构，**不新增 TCP 连接、不重写协议头**。
