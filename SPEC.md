# JAndMac — Product & Technical Specification

**Version:** 1.0  
**Status:** Initial Specification  
**Platforms:** macOS Host + Android Client  
**Primary Mode:** USB Wired Extended Display  
**Reference:** https://github.com/parag/macextend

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

- Windows host support.
- Linux host support.
- Cloud relay services.
- Remote access over the public Internet.
- Multi-user sessions.
- Multiple simultaneous Android displays.
- Full Wacom-compatible pen input.
- HDR as a guaranteed feature.
- Audio streaming.

---

# 2. Supported Platforms

## 2.1 macOS

Minimum target: macOS 14 Sonoma.

The actual compatibility range must be validated for every supported release.

Supported hardware categories:

- Apple Silicon Macs.
- Intel Macs, subject to hardware performance and OS compatibility.

Important compatibility note:

CGVirtualDisplay is a private API.

The application must isolate this implementation and verify compatibility against each supported macOS version.

A macOS update must not be assumed compatible until tested.

## 2.2 Android

Initial target: Android 12 or later.

Primary test device:

- OnePlus Pad 2 Pro.

Additional validation devices:

- OnePlus 13.
- Samsung Galaxy S24 Ultra.
- Other Android tablets and phones.

Android support should use standard Android SDK APIs wherever possible.

Device-specific codec capabilities must be detected at runtime.

## 2.3 Connection Requirements

USB mode:

- USB data cable.
- Android Developer Options enabled.
- USB debugging authorized.
- ADB available on the Mac.

Wi-Fi mode is planned for a future release.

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

USB and future Wi-Fi implementations.

### Application Layer

User interface, device discovery, connection management, and configuration.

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

Suggested interface:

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

Initial target configuration:

| Parameter | Initial value |
|---|---|
| FPS | 60 |
| Target bitrate | 20 Mbps |
| B-frames | Disabled where supported |
| Keyframe interval | Approximately 1 second |
| Preferred codec | HEVC |
| Compatibility codec | H.264 |

Requirements:

- Hardware acceleration where available.
- Configurable bitrate.
- Configurable frame rate.
- Keyframe generation.
- Codec capability detection.
- Bounded output queue.
- Encoder recovery.
- Timestamp preservation.

## 4.5 Input Manager

Technology:

CGEvent.

V1.0 supported inputs:

- Single click.
- Double click.
- Long press mapped to right-click.
- Drag.
- Scroll.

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

Primary components:

- MainActivity
- ConnectionManager
- ProtocolManager
- VideoDecoder
- DisplayRenderer
- TouchHandler
- DeviceInfoProvider
- RotationManager
- Diagnostics

## 5.2 Device Information

Android must report:

- Device model.
- Android version.
- Screen width.
- Screen height.
- Density DPI.
- Display refresh rate.
- Supported codecs.
- Supported decoder profiles where available.

The Mac must not assume that all devices support the same codec profiles or resolutions.

## 5.3 Video Decoder

Technology:

MediaCodec.

Requirements:

- Hardware decoder preference.
- HEVC support detection.
- H.264 fallback.
- Asynchronous decoding.
- Surface-based output.
- Timestamp handling.
- Decoder recovery.
- Proper resource release.

Do not convert frames into Bitmap objects during normal rendering.

## 5.4 Renderer

Technology:

SurfaceView.

Requirements:

- Full-screen rendering.
- Correct aspect ratio.
- Correct orientation.
- Minimal additional buffering.
- Proper Surface lifecycle handling.
- Reconfiguration after display changes.

## 5.5 Input Handling

Technology:

MotionEvent.

V1.0:

- Single touch.
- Double touch.
- Long press.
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

Initial implementation:

ADB Reverse + TCP.

Example:

```bash
adb reverse tcp:27183 tcp:27183
```

Mac:

- Starts TCP server.
- Listens on the mapped local port.
- Sends encoded video frames.
- Receives input events.

Android:

- Connects to its local forwarded port.
- Receives video.
- Sends control and input messages.

The implementation must verify ADB device identity and authorization before starting a session.

USB transport should not require a custom kernel driver.

## 6.2 Wi-Fi Transport

Planned for V1.5.

Requirements:

- Local network discovery.
- Explicit pairing.
- Authenticated sessions.
- Connection status monitoring.
- Network quality measurement.
- Reconnection.
- Adaptive video bitrate.

Do not expose unauthenticated remote input control.

## 6.3 Transport Abstraction

All transports must implement a common interface.

Conceptual interface:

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

## 7.1 Protocol Principles

- Versioned.
- Length-prefixed.
- Explicit message types.
- Bounded payload sizes.
- Forward-compatible where possible.
- Independently testable.
- Transport-independent.

## 7.2 Message Header

Initial proposed format:

```text
Magic       4 bytes
Version     2 bytes
Type        2 bytes
Flags       2 bytes
Sequence    4 bytes
Length      4 bytes
Payload     Variable
```

Specify byte order explicitly in the implementation and protocol documentation.

All incoming lengths must be validated before memory allocation.

## 7.3 Message Types

| Type | Direction | Purpose |
|---|---|---|
| HELLO | Android → Mac | Device information |
| AUTH | Bidirectional | Authentication |
| CONFIG | Mac → Android | Video configuration |
| FRAME | Mac → Android | Video frame |
| TOUCH | Android → Mac | Touch input |
| STYLUS | Android → Mac | Stylus input |
| RESIZE | Android → Mac | Display configuration |
| KEYFRAME_REQUEST | Android → Mac | Request keyframe |
| PING | Android → Mac | Heartbeat |
| PONG | Mac → Android | Heartbeat response |
| QUALITY | Bidirectional | Quality adjustment |
| ERROR | Bidirectional | Error notification |
| BYE | Bidirectional | Session termination |

## 7.4 Video Frame Metadata

Each video frame must preserve:

- Sequence number.
- Presentation timestamp.
- Keyframe status.
- Codec identification.
- Payload length.
- Relevant codec configuration.

HEVC and H.264 configuration data must be delivered before dependent frames are decoded.

The exact representation must be documented in docs/PROTOCOL.md.

## 7.5 Session Lifecycle

Expected sequence:

1. Detect Android device.
2. Establish USB transport.
3. Establish TCP session.
4. Exchange HELLO.
5. Negotiate codec.
6. Create virtual display.
7. Start screen capture.
8. Start video encoder.
9. Send CONFIG.
10. Stream FRAME messages.
11. Process TOUCH and RESIZE.
12. Recover from temporary failures.
13. Release all resources on disconnect.

---

# 8. User Interface Specification

## 8.1 macOS

V1.0:

Menu bar application.

Required features:

- Connection status.
- Connected device information.
- Connect and disconnect.
- Display resolution.
- Frame rate.
- Codec selection.
- Bitrate configuration.
- Display settings shortcut.
- Diagnostics.

Avoid a large configuration interface in the first release.

## 8.2 Android

V1.0:

Full-screen display client.

Required states:

- Disconnected.
- Waiting for Mac.
- Connecting.
- Connected.
- Reconnecting.
- Error.

Optional diagnostics overlay:

- Resolution.
- FPS.
- Codec.
- Bitrate.
- Frame drops.
- Latency.

The normal display should not be obstructed by unnecessary controls.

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

- USB disconnection.
- Android application termination.
- macOS sleep and wake.
- Display rotation.
- Resolution changes.
- Decoder failure.
- Encoder failure.
- TCP connection interruption.

## 9.3 Memory

- Bounded video queues.
- Explicit buffer ownership.
- Explicit encoder and decoder cleanup.
- No indefinite frame accumulation.
- No continuous memory growth during long-running sessions.

## 9.4 Privacy

- No cloud relay.
- No external display-content upload.
- No default screen recording.
- No unnecessary telemetry.
- Authenticated Wi-Fi connections.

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

- Product UI.
- USB stability.
- Diagnostics.
- Packaging.
- Documentation.

## V1.5 — Wireless Display

- Wi-Fi discovery.
- Pairing.
- Video streaming.
- Adaptive quality.

## V2.0 — Advanced Interaction

- Stylus.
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

The SPEC.md file is the primary source of truth for project requirements.

Changes must be reviewed and reflected in this document.