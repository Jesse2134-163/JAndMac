# JAndMac — Product & Technical Specification

**Version:** 1.1  
**Status:** V1 Baseline (updated 2026-12-30 via M0-004 from the M0-003 technical decisions)  
**Platforms:** macOS Host + Android Client  
**Primary Mode:** USB Wired Extended Display  
**Reference:** https://github.com/parag/macextend  
**Decision Record:** [`docs/adr/0001-v1-technical-baseline.md`](docs/adr/0001-v1-technical-baseline.md)  
**Wire Protocol:** [`docs/PROTOCOL.md`](docs/PROTOCOL.md)  
**Implementation Architecture:** [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md)

> **Revision note (1.1):** This revision records the technical decisions confirmed by the project owner after the M0-003 review. It replaces the earlier initial proposals where they conflict: the 5-byte message header replaces the 18-byte proposal; v3↔v3 is the official protocol baseline; V1 adds per-session USB token authentication and minimal `ERROR` feedback; the macOS V1 UI is an independent SwiftUI control-center window; the V1 support baseline is macOS 26.x Apple Silicon + Android 16 on OnePlus Pad 2 Pro (OPD2413). Wi-Fi remains V1.5/M6 and a generic `Transport` abstraction is not introduced in V1. Items marked as V1 requirements below that are not yet present in code are tracked in `docs/PROTOCOL.md` §11 and `docs/ARCHITECTURE.md` §11.

---

# 1. Product Definition

## 1.1 Product Name

JAndMac

## 1.2 Product Positioning

JAndMac is a native macOS and Android application that turns an Android phone or tablet into a real extended display for macOS.

The application creates a virtual display on macOS, captures its content, encodes it using hardware acceleration, and streams it to an Android device.

The Android device decodes and renders the video while optionally transmitting touch input back to macOS.

JAndMac is not merely a screen-mirroring application or remote desktop client.

The Android device must be recognized by macOS as an independent display.

## 1.3 Product Goals

Primary goals:

1. True extended desktop support.
2. Low-latency video streaming.
3. Hardware-accelerated encoding and decoding.
4. USB wired connectivity.
5. High-resolution rendering.
6. Stable long-running sessions.
7. Touch interaction.
8. Simple setup and operation.

Secondary goals:

- Wi-Fi connectivity.
- Stylus support.
- Keyboard input.
- Clipboard synchronization.
- Multiple Android devices.

## 1.4 Non-Goals for V1.0

The following features are explicitly excluded from the initial release:

- Wi-Fi discovery, pairing, authentication, and wireless transport (planned for V1.5 / M6).
- Stylus input (planned for V2 / M7).
- Dynamic quality adaptation and the `QUALITY` message (planned for V1.5 / M6).
- Windows host support.
- Linux host support.
- Cloud relay services.
- Remote access over the public Internet.
- Multi-user sessions.
- Multiple simultaneous Android displays.
- Full Wacom-compatible pen input.
- HDR as a guaranteed feature.
- Audio streaming.
- A generic transport abstraction layer (deferred until M6 / V1.5).

---

# 2. Supported Platforms

## 2.1 Support Policy

The V1 official acceptance and support baseline is deliberately narrow. It reflects the platforms that are actually validated, not every platform the build can technically target.

**V1 official validation baseline (M0-003 decision, 2026-12-30):**

- **macOS 26.x on Apple Silicon** (current verified environment: macOS 26.7.3 on Apple M1 Pro).
- **Android 16 on OnePlus Pad 2 Pro (OPD2413)** (current detected device: 2400×3392, 420 dpi, API 36).

**Not formally committed for V1 (not prohibited, but no compatibility promise until tested):**

- macOS 14 / 15.
- Intel Macs.
- Android 12–15.
- Any other Android device that has not been validated.

Support may be expanded later only after corresponding build, runtime, and physical-device validation are recorded. V1 does not require a universal binary.

## 2.2 macOS

The SwiftPM build declares a macOS 14 deployment target for development. This is a build setting, not a V1 support commitment; the V1 acceptance baseline is macOS 26.x on Apple Silicon.

Important compatibility note:

CGVirtualDisplay is a private API.

The application must isolate this implementation and verify compatibility against each supported macOS version.

A macOS update must not be assumed compatible until tested. The current implementation already contains a macOS 26.7.3-specific compatibility workaround; behavior on macOS 14/15 and Intel Macs has not been validated.

## 2.3 Android

The Android client build targets `minSdk 31` (Android 12+) so it can be built and tried on newer devices, but the V1 official validation baseline is **Android 16 on OnePlus Pad 2 Pro (OPD2413)**. Android 12–15 and other devices are unverified.

The following devices remain candidates for future validation once the V1 baseline is accepted:

- OnePlus 13.
- Samsung Galaxy S24 Ultra.
- Other Android tablets and phones.

Android support should use standard Android SDK APIs wherever possible.

Device-specific codec capabilities must be detected at runtime, and basic target-resolution / encoding capability checks must happen before streaming (see §5.2 and §5.3).

## 2.4 Connection Requirements

USB mode (V1):

- USB data cable.
- Android Developer Options enabled.
- USB debugging authorized.
- ADB available on the Mac.
- Per-session application-level authentication token (`AUTH`) as required by §6.1 and §7.5.

Wi-Fi mode is planned for V1.5 / M6 and is not part of V1.

---

# 3. System Architecture

## 3.1 High-Level Architecture

```text
                 macOS Host
                     |
          +----------+----------+
          |          |          |
       Display    Capture    Input
       Manager    Engine     Manager
          |          |
          |       VideoToolbox
          |          |
          +----------+
                 |
          Session Manager
                 |
          Protocol Manager
                 |
          Transport Manager
                 |
          +------+------+
          |             |
         USB           Wi-Fi
          |             |
          +------+------+
                 |
          Android Client
                 |
          +------+------+
          |             |
       Decoder       Input Handler
          |
       SurfaceView
          |
      Android Display
```

## 3.2 Architectural Layers

### Platform Layer

macOS and Android native APIs.

### Core Layer

Display lifecycle, capture, encoding, decoding, session management, and input handling.

### Protocol Layer

Defines message structure, control operations, video frame metadata, and compatibility.

### Transport Layer

V1: concrete USB + `adb reverse` + TCP implementation. A common transport abstraction and Wi-Fi transport are deferred to M6 / V1.5. Protocol and session logic must not depend on ADB-specific behavior so that future Wi-Fi can reuse the video, input, and protocol business logic.

### Application Layer

User interface, device discovery, connection management, and configuration.

> **Implementation note:** `docs/ARCHITECTURE.md` describes how these conceptual layers map to the current code base (including where the implementation is more concrete or less decoupled than this conceptual diagram) and lists the V1 target requirements.

---

# 4. macOS Host Specification

## 4.1 Display Manager

Purpose:

Create and manage an independent virtual display.

Technical approach:

- CGVirtualDisplay-based implementation.
- CoreGraphics display management.
- Isolated private API adapter.

Functional requirements:

- Create a virtual display.
- Assign a recognizable display name.
- Configure resolution.
- Configure refresh rate.
- Configure physical dimensions.
- Support HiDPI modes where available.
- Update display configuration.
- Destroy the virtual display.
- Handle initialization failures.
- Recover from display lifecycle changes.
- Report display termination/failure events to the session so that the stream is stopped/cleaned up and the failure becomes visible to the GUI and Android client (no silent black screen).

Suggested interface (deferred abstraction; see status note below):

```swift
protocol VirtualDisplayProvider {
    func create(
        configuration: DisplayConfiguration
    ) throws -> DisplayInfo

    func update(
        configuration: DisplayConfiguration
    ) throws

    func destroy()
}
```

Status note (M0-003 decision): the current implementation isolates all private `CGVirtualDisplay` usage in a single `VirtualDisplay` type, which satisfies the private-API isolation requirement. The `VirtualDisplayProvider` protocol abstraction is **not** a V1 requirement and is deferred; do not refactor for abstraction's sake.

The exact implementation must be verified against the installed SDK and runtime environment.

## 4.2 Display Configuration

Suggested configuration:

```json
{
  "width": 2800,
  "height": 2000,
  "refreshRate": 60,
  "scaleFactor": 2.0,
  "colorDepth": 8
}
```

Values are examples.

The actual display mode must be selected based on the capabilities of the virtual display implementation and the Android device.

The system must distinguish:

- Physical pixel dimensions.
- Logical display dimensions.
- Scale factor.
- Refresh rate.
- Color properties.

## 4.3 Capture Engine

Technology:

ScreenCaptureKit.

Responsibilities:

- Capture only the JAndMac virtual display.
- Avoid capturing the primary Mac display.
- Deliver frames to the encoder.
- Support dynamic resolution changes.
- Support frame-rate configuration.
- Recover from capture errors.
- Propagate capture errors (including ScreenCaptureKit `didStopWithError`) to the session so the stream is stopped/cleaned up and the GUI/Android client receive an explicit state; one bounded recovery attempt is allowed, repeated failure must be surfaced rather than silently freezing.
- Release capture resources correctly.

Suggested internal abstraction:

```swift
protocol CaptureEngine {
    func start(
        display: DisplayInfo,
        configuration: CaptureConfiguration
    ) async throws

    func stop() async
}
```

## 4.4 Video Encoder

Technology:

VideoToolbox.

Initial codecs:

- HEVC.
- H.264.

V1 baseline configuration (retains the current implementation's evolved defaults):

| Parameter | V1 baseline |
|---|---|
| FPS | 60 (configurable; capped by device `maxFps` from `HELLO`) |
| Target bitrate | Automatic `0.18 × width × height × fps`, clamped to 12–80 Mbps; manual override supported |
| B-frames | Disabled where supported |
| Keyframe interval | Approximately 2 seconds (2 s GOP) |
| Preferred codec | HEVC |
| Compatibility codec | H.264 |
| Latency mode | Low-latency rate control preferred; hardware encoder preferred |

Requirements:

- Hardware acceleration where available.
- Configurable bitrate and frame rate.
- Keyframe generation.
- Codec capability detection.
- Bounded output queue and latest-frame-wins gating (`FrameGate` is retained).
- Timestamp preservation.
- **Codec fallback:** if the HEVC encoder fails to initialize, attempt H.264; if HEVC fails at runtime, allow one bounded rebuild and attempt H.264. If H.264 also fails, report a clear error (`ERROR` to Android if connected, GUI error state) and stop retrying.
- **Encoder failure handling:** failures must stop the old stream, clean up resources, and notify the session; never loop silently requesting keyframes.
- Preserve Annex B parameter-set output ordering: configuration data must reach Android before dependent frames (`CONFIG` precedes `FRAME` in the serialized write queue).

## 4.5 Input Manager

Technology:

CGEvent.

V1.0 supported inputs:

- Single click.
- Double click.
- Long press mapped to right-click.
- Drag.
- Scroll.

**Responsibility split (M0-003 decision, retained from the current implementation):** the Android client captures `MotionEvent` and sends raw normalized touch events (`TOUCH`: action, pointerId, pointerCount, x/y in `0..65535`); the macOS Host (`InputInjector`) performs gesture recognition (tap / double tap / long press → right-click / drag / two-finger scroll), applies validation, and injects `CGEvent`. V1 `TOUCH` carries no timestamp or display-dimensions fields.

Coordinate mapping must account for:

- Android physical resolution.
- Mac logical resolution.
- Display scaling.
- Display rotation.
- Coordinate origin.
- Multi-monitor arrangement.

Full native touch and pen support are outside V1.0.

---

# 5. Android Client Specification

## 5.1 Application Structure

Primary conceptual components:

- MainActivity
- ConnectionManager
- ProtocolManager
- VideoDecoder
- DisplayRenderer
- TouchHandler
- DeviceInfoProvider
- RotationManager
- Diagnostics

Current implementation mapping (see `docs/ARCHITECTURE.md` §2.3 for details): `MainActivity` + `Connection` + `Protocol.kt` + `VideoDecoder` + `TouchSender` + `CursorView`. Rotation/resize is handled by `MainActivity` (300 ms debounce); connection status UI is absent at baseline and is a V1 requirement (see §8.2).

## 5.2 Device Information

V1 `HELLO` reports the following fields (see `docs/PROTOCOL.md` §5.1):

- Screen width and height in pixels.
- Density DPI.
- Maximum refresh rate (`maxFps`).
- Hardware decoder codec mask (H.264 / HEVC).
- Capability bits (independent cursor overlay).

The Mac must not assume that all devices support the same codec profiles or resolutions. V1 requires basic validation of the target resolution and basic encoding/decoding capabilities before streaming, plus runtime failure feedback (`ERROR` + HEVC→H.264 fallback or explicit termination).

The following richer device information is deferred to V1.5/M6 (not required in the V1 protocol): device model and Android version in `HELLO`, full decoder profile/level capability lists, and dynamic quality feedback (`QUALITY`).

## 5.3 Video Decoder

Technology:

MediaCodec.

Requirements:

- Hardware decoder preference.
- HEVC support detection.
- H.264 fallback.
- Asynchronous decoding.
- Surface-based output.
- Timestamp handling (the `FRAME` PTS is passed through; rendering displays the latest frame at the next vsync).
- Decoder recovery with bounded retries (current implementation rebuilds once on error; repeated failure must be reported).
- **Failure feedback:** if `MediaCodec.configure()` fails in both low-latency and standard modes, or runtime errors persist after the local rebuild attempt, the client must send `ERROR` (`DECODER_CONFIGURE_FAILED` / `DECODER_RUNTIME_FAILED`) to the Host; the Host must then try H.264 (if the current codec is HEVC and H.264 is supported) or terminate explicitly and notify the user. Silent black screen is not acceptable.
- Proper resource release.

Do not convert frames into Bitmap objects during normal rendering.

## 5.4 Renderer

Technology:

SurfaceView.

Requirements:

- Full-screen rendering.
- Correct aspect ratio.
- Correct orientation.
- Minimal additional buffering; retain the current latest-frame vsync presentation (only the newest decoded output is released to the Surface on the next vsync).
- Proper Surface lifecycle handling.
- Reconfiguration after display changes.
- V1 lifecycle policy: when the Surface is lost or the Activity goes to the background, pause or disconnect and show the appropriate connection state; on resume, reconfigure the decoder and request a keyframe instead of accumulating frames in the background. The cursor overlay remains an independent non-touchable layer.

## 5.5 Input Handling

Technology:

MotionEvent. On Android, the client captures `MotionEvent`, normalizes coordinates to `0..65535` (for multi-finger events it sends the midpoint of the fingers still down), rate-limits moves (8 ms), and transmits raw `TOUCH` messages (`action`, `pointerId`, `pointerCount`, normalized x/y). Gesture recognition is performed on the macOS Host (`InputInjector`), not on Android.

V1.0 gesture support (recognized on the Host):

- Single click.
- Double click.
- Long press mapped to right-click.
- Drag.
- Two-finger scroll.

Future versions:

- Multi-touch.
- Stylus pressure.
- Stylus tilt.
- Hover.
- Keyboard events.

---

# 6. Transport Specification

## 6.1 USB Transport

V1 implementation:

ADB Reverse + TCP.

Example:

```bash
adb reverse tcp:27183 tcp:27183
```

Mac:

- Starts a TCP server bound to `127.0.0.1` (loopback only).
- Listens on the mapped local port.
- Sends encoded video frames.
- Receives control, input, and authentication messages.

Android:

- Connects to its local forwarded port (`127.0.0.1:27183`).
- Receives video.
- Sends control, input, and authentication messages.

The GUI (not the Host protocol layer) orchestrates `adb devices`, `adb install`, `adb reverse`, and Activity launch, and must verify that the selected device is in the authorized (`device`) state before starting a session.

**Application-level session authentication (V1 requirement):** ADB authorization alone is not identity authentication for the TCP connection, because any process on the Mac or any network-capable app on the phone can reach the forwarded loopback port. V1 requires a per-session random token + `AUTH` message, verified before any display/capture/encoding/input side effect. Token lifecycle follows `docs/PROTOCOL.md` §5.2/§5.2.1: each token allows at most 3 authentication attempts; a failed attempt closes the current TCP connection but does not immediately invalidate the token, and failures accumulate across TCP connections; the 3rd failure invalidates it immediately and requires a new GUI-generated token; successful authentication consumes the token and binds it to that connection, and disconnect after success, Host stop, GUI stop, or session end invalidates it. At most one unauthenticated/in-progress authentication connection may use a token at a time; concurrent attempts are rejected (`AUTH_IN_PROGRESS`) without counting toward the failure limit. Failed authentication never downgrades to legacy protocol or bypasses authentication. Tokens must not appear in ordinary logs, error text, plain command-line arguments, unrestricted environment variables, or persistent configuration. On disconnect or authentication failure, Android stops using the old token, enters `Reconnecting`, and waits for a newly delivered token; delivery requires an explicit read/acquire confirmation from Android (`adb push` success alone is not confirmation) before a new authenticated connection is allowed, and delivery/reconnect timeout leads to `Error` with a visible error. See `docs/PROTOCOL.md` §5.2 and `docs/ARCHITECTURE.md` §6.

**Message validation (V1 requirement):** all incoming messages must pass strict length, type, field-range, trailing-byte, and order validation; malformed messages are rejected and the connection cleaned up (`docs/PROTOCOL.md` §7).

USB transport should not require a custom kernel driver.

## 6.2 Wi-Fi Transport

Planned for V1.5 / M6 (not part of V1).

Requirements:

- Local network discovery.
- Explicit pairing.
- Authenticated sessions with encryption/integrity and session expiration.
- Connection status monitoring.
- Network quality measurement.
- Reconnection.
- Adaptive video bitrate.

Do not expose unauthenticated remote input control. The USB session token mechanism is **not** a Wi-Fi security solution; Wi-Fi requires its own pairing/key-exchange design. Future Wi-Fi must be able to reuse the existing video encoding/decoding, input, and protocol business logic rather than rewriting the whole pipeline.

## 6.3 Transport Abstraction

M0-003 decision: V1 does **not** introduce a generic `Transport` abstraction and does not rewrite the existing USB network stack. A common transport interface is deferred to M6 / V1.5 when a second transport actually exists.

However, the protocol and session design must not depend on ADB-specific behavior (no adb calls or device serial assumptions in the protocol/session layer), so that a Wi-Fi transport can later be added alongside the existing pipeline.

Future conceptual interface (for M6 design, not a V1 requirement):

```swift
protocol Transport {
    func connect() async throws
    func send(_ data: Data) async throws
    func receive() async throws -> Data
    func disconnect() async
}
```

The protocol layer must not depend on whether the connection uses USB or Wi-Fi.

---

# 7. Communication Protocol

> The authoritative wire-format specification, current-implementation status, validation ranges, and test vectors are in [`docs/PROTOCOL.md`](docs/PROTOCOL.md) and [`docs/PROTOCOL-TEST-VECTORS.md`](docs/PROTOCOL-TEST-VECTORS.md). This section is the requirements-level summary.

## 7.1 Protocol Principles

- Versioned (v3 is the V1 baseline; v3↔v3 is officially supported).
- Length-prefixed with big-endian integers.
- Explicit message types.
- Bounded payload sizes (maximum 16 MiB; validated before allocation).
- Strict validation: lengths, types, field ranges, trailing bytes, message order.
- Independently testable with protocol test vectors.
- Transport-independent in design (no ADB-specific behavior in the protocol/session layer).

## 7.2 Message Header

V1 wire header (5 bytes, big-endian) — **replaces the earlier 18-byte proposal**; Magic / Version / Flags / Sequence from the initial proposal are not used in V1:

```text
Type       1 byte   (u8)
Length     4 bytes  (u32, big-endian; payload byte count)
Payload    Length bytes
```

- Maximum payload: 16 MiB (`16,777,216` bytes). Incoming lengths must be validated before memory allocation.
- All multi-byte integers are big-endian.
- Protocol version is negotiated in the handshake (`HELLO.version`, with `AUTH` preceding v3 `HELLO`); it is not a header field.

## 7.3 Message Types

| Type | Value | Direction | Status | Purpose |
|---|---|---|---|---|
| HELLO | `0x01` | Android → Mac | V1 (v3) | Protocol version, device display info, codec mask, capabilities |
| RESIZE | `0x02` | Android → Mac | V1 | Display configuration change |
| TOUCH | `0x03` | Android → Mac | V1 | Normalized raw touch input |
| KEYFRAME_REQUEST | `0x04` | Android → Mac | V1 | Request keyframe |
| PING | `0x05` | Android → Mac | V1 | Heartbeat / RTT |
| AUTH | `0x06` | Android → Mac | V1 **required** | Per-session token authentication |
| ERROR | `0x07` / `0x83` | Android → Mac / Mac → Android | V1 **minimum required** | Error feedback (decoder failure, auth/protocol/encoder/capture failures) |
| CONFIG | `0x81` | Mac → Android | V1 (v3) | Video configuration and parameter sets |
| FRAME | `0x82` | Mac → Android | V1 | Video frame |
| PONG | `0x85` | Mac → Android | V1 | Heartbeat response |
| BYE | `0x86` | Mac → Android | V1 | Session termination (current single-direction semantics retained) |
| CURSOR | `0x87` | Mac → Android | V1 | Independent cursor overlay state (v2+ capability bit) |
| STYLUS | — | Android → Mac | Deferred V2 / M7 | Stylus input |
| QUALITY | — | Bidirectional | Deferred V1.5 / M6 | Dynamic quality adjustment |

- `STYLUS` and `QUALITY` have no assigned type value in V1; unknown types are rejected.
- Detailed payload layouts and error codes: `docs/PROTOCOL.md` §5.

## 7.4 Video Frame Metadata

V1 accepts the current minimal frame model (M0-003 decision):

- Keyframe status (`u8`, 0 or 1).
- Presentation timestamp (`u64` microseconds).
- Annex B access unit bytes.
- Payload length (from the 5-byte message header).
- Codec and parameter sets from the **current `CONFIG`** (sent before dependent frames; `CONFIG` precedes `FRAME` in the serialized write queue).

V1 does **not** add a per-frame codec ID or sequence number. The earlier "each frame must preserve sequence number / codec identification" requirement is superseded by this decision; sequence numbers may be added later via a compatible protocol revision if observation/diagnostics require them.

Android decoder `configure()` failure must be reported to the Host via `ERROR` (no generic ACK is required); the Host then attempts H.264 or explicitly terminates. HEVC/H.264 configuration data must be delivered before dependent frames are decoded.

## 7.5 Session Lifecycle

V1 target sequence (steps 2 and 6 are implemented in the M5-007 baseline; the M5-007D physical-device acceptance core ran on OPD2413 on 2026-12-31 with the GUI-interactive T-12/T-23/T-24 path still covered only by GUI unit tests; audit E.2 source fixes — strict inbound parsing on all Android paths, cursor resend/dismiss, virtual-display refreshRate following negotiated fps, unified coordinate normalization and TOUCH MOVE coalescing — were committed in `355a32c` and verified by automated tests plus OPD2413 probes; final V1 baseline acceptance remains under M5-010):

1. GUI detects an authorized Android device and prepares the session.
2. GUI generates a fresh random per-session token and delivers it to Host and Android through a safe bootstrap channel (never plain argv/logs; see `docs/ARCHITECTURE.md` §6.3). The token enters `Delivered` only after Host has loaded it and Android has explicitly confirmed reading/acquiring it (`adb push` success alone does not count); Android must not start an authenticated connection before that confirmation.
3. Establish USB transport (`adb reverse`) and TCP connection (`127.0.0.1:27183`).
4. **AUTH** must complete within 5 seconds; no display/capture/encoding/input side effects are allowed before authentication succeeds. A failed `AUTH` sends `ERROR(AUTH_FAILED)` and closes the current TCP connection without immediately invalidating the token; failures accumulate across TCP connections, and the 3rd failure invalidates the token and requires a new GUI-generated token. Concurrent authentication attempts for the same token are rejected (`AUTH_IN_PROGRESS`) without counting toward the failure limit. Only one uncompleted authentication connection per token is allowed. On success the token is consumed and bound to that connection; connect-failure vs authenticated-disconnect semantics follow `docs/PROTOCOL.md` §5.2.
5. Exchange `HELLO` (version 3) and negotiate/validate codec and basic device capabilities.
6. Create virtual display.
7. Start screen capture.
8. Start video encoder (HEVC preferred; H.264 fallback on init/runtime failure).
9. Send `CONFIG` (v3 layout) and begin streaming `FRAME` messages.
10. Process `TOUCH`, `RESIZE`, `KEYFRAME_REQUEST`, `PING`; send `CURSOR` when capability enabled.
11. Handle `ERROR` feedback (decoder/encoder/capture/display), recover with at most one bounded retry for transient failures, and otherwise terminate with an explicit visible error.
12. Recover from temporary failures; on disconnect, stop the stream, keep the virtual display for the 10-second reconnect grace period (existing behavior), and clean up on expiry/shutdown. After an authenticated disconnect or authentication failure, Android stops using the old token, enters `Reconnecting`, and waits for a fresh GUI-generated token; Android may start a new connection only after confirming it has acquired the new token, and the new connection must perform `AUTH` again. Delivery or reconnect timeout leads to `Error` with a visible error. Reused consumed/invalidated tokens are never accepted; the old token is invalidated when a new token is generated.
13. Release all resources (sockets, capture stream, encoder, decoder, virtual display, tokens/callbacks) on disconnect/session end, while preserving the failure-count/token distinction described in step 4 (failed auth below 3 attempts closes only that TCP connection and keeps the token with its cumulative failure count).

---

# 8. User Interface Specification

## 8.1 macOS

V1.0 (M0-003 decision): an **independent SwiftUI window control center** is the official product form. The earlier requirement for a pure menu-bar application and the instruction to avoid a large configuration interface are withdrawn; a menu bar quick entry may be added later as an optional enhancement.

Required features (already largely present in the current GUI):

- Connection/stream status and clear error state.
- Connected device information and device selection.
- Start / stop / cleanup orchestration for Host, APK installation, `adb reverse`, and Android Activity.
- Extension / mirror mode switching (works while streaming).
- Display arrangement canvas (drag, snapping, forced edge adjacency, per-device persisted positions, applied via CoreGraphics).
- Display resolution, frame rate, codec, bitrate (auto/manual), HiDPI, and scale settings.
- Permission assistant for the nested `JAndMac Host` (Screen Recording and Accessibility), plus display settings shortcut.
- Run log / diagnostics panel and Host log file location.
- Exit cleanup of Android Activity, reverse port, virtual display, and Host process.

## 8.2 Android

V1.0:

Full-screen display client with a **minimal non-blocking connection status display** (M0-003 decision). Required states:

- Waiting.
- Connecting.
- Connected.
- Reconnecting.
- Error.

Optional diagnostics overlay (resolution, FPS, codec, bitrate, frame drops, latency) is **not required for V1** and is deferred; a complex settings interface or full diagnostics center must not be built now.

The normal display should not be obstructed by unnecessary controls; status/error information must be visible when the stream is not healthy.

---

# 9. Non-Functional Requirements

## 9.1 Performance Targets

These are engineering goals and require physical-device validation.

| Metric | Target |
|---|---|
| Frame rate | 60 FPS |
| End-to-end latency | P95 <= 80 ms |
| Stable-session frame drops | <= 1% |
| Reconnection | <= 5 seconds |
| Native resolution | Supported |
| Long-running stability | 8 hours |

## 9.2 Reliability

Must handle:

- USB disconnection (existing 10-second display grace, 1-second Android reconnect, `ensureOnline` retained unless testing shows a problem).
- Android application termination.
- macOS sleep and wake (first tested per M4-005; automatic recovery is designed only if the test shows it is needed; at minimum, a clear error state is required).
- Display rotation.
- Resolution changes.
- Decoder failure (configure/runtime failure feedback via `ERROR`; Host H.264 fallback or explicit termination).
- Encoder failure (HEVC→H.264 create/runtime fallback, bounded rebuild once, then explicit error).
- ScreenCaptureKit failure and CGVirtualDisplay termination (propagated to the session; stop/clean up stream and report; no silent black screen).
- TCP connection interruption and authentication failure/timeout.
- Slow/stalled client: bounded control-message queue; blocking writes must not prevent disconnection cleanup.
- Recoverable transient failures: at most one bounded retry; repeated failures stop retrying and surface a clear error to GUI and Android.
- Stale connection callbacks must not affect a newer connection (connection generation or equivalent).

## 9.3 Memory

- Bounded video queues (existing `FrameGate` single in-flight frame + single pending slot; Android latest-frame output and queue-overflow handling retained).
- Bounded control-message queues (V1 requirement; the baseline control write queue is unbounded and must be fixed).
- Explicit buffer ownership.
- Explicit encoder and decoder cleanup.
- No indefinite frame accumulation.
- No continuous memory growth during long-running sessions.

## 9.4 Privacy

- No cloud relay.
- No external display-content upload.
- No default screen recording.
- No unnecessary telemetry.
- USB V1: per-session random token + `AUTH` before any session side effect; tokens are never written to ordinary logs, error messages, plain command-line arguments, unrestricted environment variables, or persistent configuration. Each token allows at most 3 authentication attempts; failures accumulate across TCP connections and a failed attempt closes only the current TCP connection without immediately invalidating the token; the 3rd failure invalidates it. Successful authentication consumes the token and binds it to the connection; disconnect after success, Host stop, GUI stop, or session end invalidates it. Android waits for a newly delivered, confirmed token before reconnecting. See `docs/PROTOCOL.md` §5.2.
- Authenticated and encrypted Wi-Fi connections (V1.5/M6; USB token auth is not a Wi-Fi security mechanism).

---

# 10. Version Roadmap

## V0.1 — Virtual Display POC

- CGVirtualDisplay verification.
- Basic display configuration.
- Display lifecycle.

## V0.2 — Video Pipeline

- ScreenCaptureKit.
- VideoToolbox.
- Android MediaCodec.
- USB streaming.

## V0.3 — Interaction

- Touch.
- Mouse simulation.
- Resolution changes.
- Reconnection.

## V1.0 — Stable Wired Display

- Independent SwiftUI window control center (device management, arrangement canvas, extension/mirror, permission assistant, logs, start/stop/cleanup).
- USB stability on the V1 baseline (macOS 26.x Apple Silicon + Android 16 on OnePlus Pad 2 Pro / OPD2413).
- Window UI and Android minimal connection state display (`Waiting / Connecting / Connected / Reconnecting / Error`).
- Per-session USB token authentication (`AUTH`) and strict protocol validation with test vectors.
- Minimal `ERROR` feedback; HEVC→H.264 encoder fallback; decoder failure feedback; session failure detection/cleanup/recovery with bounded retries.
- Diagnostics, packaging, documentation, and physical-device acceptance on the V1 baseline.
- V1.0 excludes Wi-Fi, stylus, `QUALITY`, dynamic adaptive quality, generic transport abstraction, and unvalidated platforms.

## V1.5 — Wireless Display (M6)

- Wi-Fi discovery.
- Explicit pairing and independent Wi-Fi authentication/encryption.
- Transport abstraction and Wi-Fi TCP transport (reusing existing video/input/protocol business logic).
- Adaptive quality and `QUALITY` message.
- Reconnection and network quality measurement.

## V2.0 — Advanced Interaction (M7)

- Stylus (`STYLUS` message).
- Keyboard.
- Clipboard.
- Advanced gestures.

## V3.0 — Advanced Display Management

- Multiple devices.
- Multiple displays.
- Extended color management.
- Advanced performance controls.

---

# 11. Acceptance Policy

A feature is not considered complete merely because code has been generated.

Each feature must have:

1. Implementation.
2. Successful compilation.
3. Relevant automated tests where possible.
4. Runtime validation.
5. Documentation.
6. Acceptance criteria.

Features involving virtual displays, physical USB connections, screen capture, and hardware decoding require real-device testing.

The user is responsible for final physical-device acceptance.

---

# 12. Technical Decision Policy

Architectural changes must be documented.

Each important decision should record:

- Context.
- Alternatives.
- Selected approach.
- Reasons.
- Consequences.
- Compatibility implications.

Do not silently change:

- Protocol format.
- Minimum supported OS.
- Display lifecycle.
- Codec behavior.
- Transport architecture.

The SPEC.md file is the primary source of truth for project requirements; `docs/PROTOCOL.md` is the authoritative wire-protocol specification, `docs/ARCHITECTURE.md` documents the implementation architecture, and important decisions are recorded in `docs/adr/` (starting with `docs/adr/0001-v1-technical-baseline.md`).

Changes must be reviewed and reflected in this document and, when applicable, in the protocol/architecture documents and ADR record.