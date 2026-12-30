# JAndMac — Development Plan

**Version:** 1.0  
**Project:** JAndMac  
**Development Model:** Milestone-based AI-assisted development  
**Primary Reference:** https://github.com/parag/macextend

---

# 1. Development Strategy

JAndMac will be developed incrementally.

The development process must prioritize technical validation before product implementation.

The project will not attempt to implement every planned feature in the first release.

## 1.1 Main Milestones

| Milestone | Name | Result |
|---|---|---|
| M0 | Source Research | Understand and validate MacExtend |
| M1 | Virtual Display POC | Create a real macOS virtual display |
| M2 | Capture & Encoding | Capture and encode display content |
| M3 | USB Video Streaming | Stream video to Android |
| M4 | Interactive Display | Add touch and display adaptation |
| M5 | Stable V1.0 | Productize the wired display |
| M6 | Wireless Display | Add Wi-Fi connectivity |
| M7 | Advanced Features | Stylus and extended interactions |

## 1.2 Execution Rules

- Complete milestones sequentially.
- Execute one task at a time.
- Do not skip acceptance criteria.
- Do not assume physical-device tests have passed.
- Do not start future milestones automatically.
- Stop when a blocker is discovered.
- Request user confirmation before major architecture changes.

Each task must produce a verifiable result.

---

# 2. Development Environment

## 2.1 Required Tools

macOS:

- Xcode
- Swift toolchain
- Xcode Command Line Tools
- Git
- ADB

Android:

- Android Studio
- Android SDK
- Android Platform Tools
- Gradle

Optional:

- OpenCode
- Instruments
- Android Profiler

## 2.2 Environment Inspection

Before implementation, inspect:

```bash
sw_vers
uname -m
xcodebuild -version
swift --version
adb version
git --version
```

Inspect Android device connectivity:

```bash
adb devices -l
```

Record:

- macOS version.
- Mac architecture.
- Xcode version.
- Swift version.
- Android device model.
- Android version.
- USB connection mode.
- Available codec capabilities.

Do not change the user's existing development environment without approval.

---

# 3. M0 — Source Research and Technical Validation

**Priority:** Critical  
**Estimated effort:** 1 week  
**Output:** Technical research report

## M0-001: Repository Inspection

Objective:

Understand the MacExtend source code and its architecture.

Reference:

https://github.com/parag/macextend

Tasks:

1. Inspect the repository structure.
2. Read README.md.
3. Read HOW-IT-WORKS documentation.
4. Read SPEC documentation if available.
5. Inspect the macOS host implementation.
6. Inspect the Android implementation.
7. Inspect the protocol.
8. Inspect build and installation scripts.
9. Inspect dependencies and licenses.
10. Identify reusable components.

Pay particular attention to:

- VirtualDisplay.swift
- Capturer.swift
- Encoder.swift
- Session.swift
- Server.swift
- Protocol.swift
- VideoDecoder.kt
- TouchSender.kt

The actual file names and paths must be verified against the current repository. Do not assume they have not changed.

Deliverables:

- docs/REFERENCE_ANALYSIS.md
- Module dependency diagram.
- API dependency list.
- Reuse assessment.
- Risk assessment.

Acceptance:

- Both platform architectures are understood.
- The video pipeline is documented.
- The transport protocol is documented.
- Private API dependencies are identified.
- License requirements are documented.

## M0-002: Original Project Runtime Test

Objective:

Run the original MacExtend project before implementing JAndMac.

Tasks:

1. Prepare the Mac development environment.
2. Build the original macOS application.
3. Build or install the Android client.
4. Connect an Android device.
5. Establish ADB Reverse.
6. Create a virtual display.
7. Verify macOS display recognition.
8. Verify Android video rendering.
9. Test touch functionality.
10. Record performance and errors.

Acceptance:

- The original project builds.
- A real extended display is created.
- Android displays the virtual screen.
- Basic touch interaction works, if supported by the tested build.
- Limitations are documented.

If runtime testing is blocked, document the exact reason.

Do not claim runtime compatibility based only on source inspection.

## M0-003: JAndMac Architecture Confirmation

Objective:

Confirm the implementation approach.

Tasks:

- Confirm Swift for macOS.
- Confirm Kotlin for Android.
- Confirm ScreenCaptureKit.
- Confirm VideoToolbox.
- Confirm MediaCodec.
- Confirm USB + ADB Reverse.
- Confirm protocol boundaries.
- Confirm initial macOS and Android targets.

Deliverables:

- docs/ARCHITECTURE.md
- Updated SPEC.md if required.

Milestone exit criteria:

All major technical risks have an identified validation plan.

---

# 4. M1 — Virtual Display POC

**Priority:** Critical  
**Estimated effort:** 1 week  
**Output:** Working macOS virtual display

## M1-001: Initialize Repository

Tasks:

1. Initialize Git repository.
2. Add AGENTS.md.
3. Add SPEC.md.
4. Add DEVELOPMENT_PLAN.md.
5. Add README.md.
6. Add LICENSE.
7. Create the initial directory structure.
8. Initialize the macOS Swift project.
9. Initialize the Android project skeleton.
10. Add .gitignore.

Acceptance:

- Git repository is clean.
- Swift project builds.
- Android project builds.
- Documentation is present.
- No unnecessary dependencies.

## M1-002: Virtual Display API Research

Objective:

Verify the CGVirtualDisplay implementation.

Tasks:

1. Inspect installed macOS SDK interfaces.
2. Inspect available CoreGraphics declarations.
3. Research runtime initialization requirements.
4. Inspect the reference implementation.
5. Verify display descriptor configuration.
6. Verify supported display modes.
7. Verify HiDPI-related behavior.
8. Verify display registration.
9. Verify cleanup behavior.

Important:

Do not fabricate private API declarations or method signatures.

If Objective-C runtime interoperability is required, isolate it in a dedicated source file.

Deliverables:

- docs/VIRTUAL_DISPLAY_RESEARCH.md
- Verified API notes.
- Compatibility limitations.

Acceptance:

The selected implementation approach is supported by source-level evidence and a concrete runtime validation plan.

## M1-003: Implement VirtualDisplayProvider

Objective:

Implement the first functional virtual display.

Tasks:

1. Define DisplayConfiguration.
2. Define DisplayInfo.
3. Define VirtualDisplayProvider.
4. Implement CGVirtualDisplayProvider.
5. Add error handling.
6. Add logging.
7. Add display creation.
8. Add display destruction.
9. Add configuration validation.

Acceptance:

- Swift compilation succeeds.
- Display creation works on the test Mac.
- Display appears in macOS display settings.
- Display can be destroyed.
- Existing physical displays remain unaffected.

## M1-004: Resolution and HiDPI Testing

Tasks:

Test:

- 1920 × 1080
- 2560 × 1600
- 2800 × 2000
- Logical resolution and physical pixel mapping.
- Refresh rate selection.
- Landscape orientation.
- Portrait orientation where supported.

Record actual behavior rather than assuming the requested display mode was accepted.

Acceptance:

- Selected display modes are reported correctly.
- HiDPI behavior is documented.
- No obvious coordinate or scaling errors.

## M1-005: Display Lifecycle

Tasks:

- Repeated creation and destruction.
- Creation failure.
- Display mode changes.
- Application exit.
- Sleep and wake.
- Reconnection simulation.

Acceptance:

- No persistent orphaned virtual display after normal shutdown.
- Resource cleanup is reliable.
- Failures are reported clearly.

## M1 Milestone Acceptance

The Mac must recognize JAndMac Display as a real independent display.

The user must be able to move application windows onto it.

Do not proceed to M2 until this milestone has been physically verified.

---

# 5. M2 — Screen Capture and Video Encoding

**Priority:** Critical  
**Estimated effort:** 1–2 weeks  
**Output:** Working capture and hardware encoding

## M2-001: ScreenCaptureKit Research

Tasks:

1. Inspect ScreenCaptureKit APIs.
2. Understand SCShareableContent.
3. Understand SCContentFilter.
4. Understand SCStream.
5. Understand SCStreamConfiguration.
6. Determine how to select the virtual display.
7. Inspect permission requirements.
8. Verify callback and buffer lifecycle.

Acceptance:

A reliable method of capturing only the JAndMac virtual display is identified.

## M2-002: Implement CaptureEngine

Tasks:

1. Define CaptureConfiguration.
2. Define capture lifecycle.
3. Implement stream creation.
4. Select the correct display.
5. Receive video sample buffers.
6. Extract timestamps.
7. Handle resolution changes.
8. Handle capture errors.
9. Implement clean shutdown.

Acceptance:

- Capture succeeds.
- The captured content corresponds to the virtual display.
- The primary Mac display is not accidentally captured.
- Capture can be stopped and restarted.

## M2-003: VideoToolbox Encoder

Tasks:

1. Define EncoderConfiguration.
2. Create VTCompressionSession.
3. Configure HEVC.
4. Configure H.264.
5. Configure bitrate.
6. Configure frame rate.
7. Configure keyframe interval.
8. Disable B-frames where supported.
9. Extract encoded sample data.
10. Preserve timestamps.
11. Implement bounded output queues.
12. Release encoder resources.

Acceptance:

- HEVC encoding works where supported.
- H.264 encoding works where supported.
- Encoded data is valid.
- Encoder can restart after configuration changes.

## M2-004: Local Video Pipeline Test

Objective:

Verify capture and encoding before introducing networking.

Pipeline:

```text
Virtual Display
      |
      v
ScreenCaptureKit
      |
      v
VideoToolbox
      |
      v
Encoded Video Samples
      |
      v
Local Verification
```

Tasks:

- Capture frames.
- Encode frames.
- Verify codec metadata.
- Decode using an available local verification path.
- Inspect resolution and timestamps.
- Measure frame rate.
- Measure encoder latency.

Acceptance:

- A complete local encode/decode test succeeds.
- No uncontrolled queue growth.
- Frame timestamps remain valid.
- Results are documented.

Note:

PNG output may be used for capture validation, but it is not a substitute for testing the actual video pipeline.

## M2-005: Performance Baseline

Record:

- Capture FPS.
- Encoder FPS.
- Encoding latency.
- CPU usage.
- Memory usage.
- Queue depth.
- Dropped frames.

Test HEVC and H.264 separately.

Deliverable:

- docs/PERFORMANCE.md

## M2 Milestone Acceptance

The virtual display can be captured and encoded continuously.

The output is ready for transport.

---

# 6. M3 — USB Transport and Android Video Client

**Priority:** Critical  
**Estimated effort:** 1–2 weeks  
**Output:** First complete video transmission

## M3-001: Android Project Initialization

Tasks:

1. Create native Kotlin application.
2. Configure Gradle.
3. Set minimum Android version.
4. Create MainActivity.
5. Create full-screen display layout.
6. Create ConnectionManager.
7. Create Diagnostics module.
8. Configure logging.

Acceptance:

- Application builds.
- APK installs.
- Application launches.
- Full-screen display surface can be created.

## M3-002: ADB USB Connection

Tasks:

1. Detect connected devices.
2. Verify USB debugging authorization.
3. Configure ADB Reverse.
4. Start Mac TCP server.
5. Connect Android TCP client.
6. Implement connection timeout.
7. Implement disconnect handling.
8. Implement reconnect.

Command:

```bash
adb reverse tcp:27183 tcp:27183
```

Acceptance:

- Android can connect through the USB ADB tunnel.
- Disconnect is detected.
- The port mapping is cleaned up appropriately.

## M3-003: Protocol Implementation

Tasks:

1. Define message header.
2. Define protocol version.
3. Define message types.
4. Define payload serialization.
5. Implement length validation.
6. Implement HELLO.
7. Implement CONFIG.
8. Implement FRAME.
9. Implement PING/PONG.
10. Implement BYE.
11. Add protocol test vectors.

Acceptance:

- Mac and Android parse identical messages.
- Invalid messages are rejected.
- Partial TCP reads are handled correctly.
- Multiple messages in one TCP read are handled correctly.
- Large payloads are bounded.

## M3-004: Android MediaCodec Decoder

Tasks:

1. Detect available decoders.
2. Prefer hardware decoders.
3. Detect HEVC support.
4. Detect H.264 support.
5. Implement decoder configuration.
6. Configure Surface output.
7. Decode video frames.
8. Handle codec configuration data.
9. Handle resolution changes.
10. Release resources.

Acceptance:

- Android successfully decodes supported HEVC.
- Android successfully decodes H.264 where available.
- Decoder recovery works.
- Surface lifecycle is handled correctly.

## M3-005: End-to-End Video Streaming

Pipeline:

```text
Mac Virtual Display
       |
       v
ScreenCaptureKit
       |
       v
VideoToolbox
       |
       v
TCP / ADB Reverse
       |
       v
MediaCodec
       |
       v
SurfaceView
```

Tasks:

- Connect both applications.
- Negotiate codec.
- Send CONFIG.
- Stream FRAME messages.
- Handle keyframes.
- Handle decoder backpressure.
- Monitor queue depth.
- Handle disconnect.

Acceptance:

- Android displays the actual Mac virtual screen.
- Image is stable.
- Video does not continuously accumulate latency.
- No unbounded memory growth.
- USB disconnection releases session resources.

## M3-006: Codec and Quality Fallback

Tasks:

- HEVC preferred.
- H.264 fallback.
- Resolution negotiation.
- Frame-rate negotiation.
- Bitrate configuration.
- Decoder capability checks.

Acceptance:

The system selects a supported codec without requiring the user to manually edit configuration files.

## M3 Milestone Acceptance

The Android device successfully operates as a video display for the macOS virtual screen through USB.

The user must verify this on the actual Android tablet.

---

# 7. M4 — Touch Interaction and Device Adaptation

**Priority:** High  
**Estimated effort:** 1–2 weeks  
**Output:** Interactive extended display

## M4-001: Touch Protocol

Define:

- Pointer ID.
- Action type.
- X coordinate.
- Y coordinate.
- Timestamp.
- Display dimensions.
- Pointer count.

Implement:

- DOWN
- MOVE
- UP
- CANCEL

Use bounded event processing.

## M4-002: Android TouchHandler

Tasks:

1. Capture MotionEvent.
2. Map pointer coordinates.
3. Detect single tap.
4. Detect double tap.
5. Detect long press.
6. Detect drag.
7. Detect two-finger scrolling.
8. Serialize touch events.
9. Transmit events to Mac.

Acceptance:

Touch events arrive with correct coordinates and ordering.

## M4-003: Mac InputManager

Tasks:

1. Parse TOUCH.
2. Validate coordinates.
3. Map physical coordinates to logical display coordinates.
4. Generate mouse movement.
5. Generate mouse click.
6. Generate right-click.
7. Generate drag.
8. Generate scrolling.
9. Handle cancelled gestures.

Acceptance:

- Clicking works.
- Dragging works.
- Scrolling works.
- Coordinate mapping remains correct under HiDPI.

## M4-004: Display Rotation and Resolution

Tasks:

1. Detect Android display changes.
2. Debounce RESIZE notifications.
3. Update virtual display configuration.
4. Restart or reconfigure capture.
5. Reconfigure encoder.
6. Send new CONFIG.
7. Reconfigure Android decoder.
8. Restore video display.

Acceptance:

The display recovers after orientation changes without restarting the applications.

## M4-005: Connection Recovery

Test:

- USB cable removal.
- USB reconnection.
- Android app restart.
- Mac host restart.
- Mac sleep and wake.
- Encoder failure.
- Decoder failure.
- Virtual display failure.

Acceptance:

The system releases invalid resources and recovers where possible.

## M4 Milestone Acceptance

The Android device is a usable interactive extended display.

---

# 8. M5 — Stable V1.0 Productization

**Priority:** High  
**Estimated effort:** 1–2 weeks  
**Output:** Daily-use wired display application

## M5-001: macOS Menu Bar UI

Implement:

- Connection status.
- Device name.
- Connect / Disconnect.
- Resolution selection.
- FPS display.
- Codec selection.
- Bitrate settings.
- Display settings shortcut.
- Diagnostics.

Keep the UI simple.

## M5-002: Android Client UI

Implement:

- Connection status.
- Waiting screen.
- Full-screen rendering.
- Reconnection state.
- Error messages.
- Optional diagnostics overlay.

## M5-003: Permissions and Application Identity

Tasks:

- Define stable Bundle ID.
- Configure application signing.
- Implement Screen Recording permission guidance.
- Implement Accessibility permission guidance.
- Test permission persistence.
- Test launch and restart.

Do not repeatedly change the application identity during development.

## M5-004: Installation and Packaging

macOS:

- Package the application.
- Provide installation instructions.
- Provide permission setup instructions.
- Provide uninstall instructions.

Android:

- Generate APK.
- Provide installation instructions.
- Provide USB debugging setup.
- Provide troubleshooting instructions.

## M5-005: Stability Testing

Run:

- 1-hour test.
- 4-hour test.
- 8-hour test.

Record:

- FPS.
- Latency.
- CPU.
- Memory.
- Frame drops.
- Connection failures.

## M5-006: Documentation

Complete:

- README.md
- docs/BUILDING.md
- docs/INSTALLATION.md
- docs/TROUBLESHOOTING.md
- docs/PERFORMANCE.md
- CHANGELOG.md

## V1.0 Acceptance

All must be satisfied:

- Real macOS virtual display.
- USB connection.
- HEVC/H.264 capability negotiation.
- Android hardware decoding.
- Stable rendering.
- Touch mouse simulation.
- Resolution adaptation.
- Disconnect recovery.
- Packaging.
- Installation documentation.
- Physical-device acceptance.

---

# 9. M6 — Wi-Fi Wireless Display

**Priority:** Medium  
**Version:** V1.5

## M6-001: Device Discovery

Implement local network discovery.

Evaluate:

- Bonjour / mDNS.
- NSNetService or Network framework.
- Android NSD.

Acceptance:

Devices can discover each other on the same local network.

## M6-002: Pairing and Authentication

Implement:

- Explicit pairing.
- Session identity.
- Authentication.
- Connection approval.
- Session expiration.

Do not allow unauthenticated remote input injection.

## M6-003: Wi-Fi Transport

Implement a separate Wi-Fi transport adapter.

Initially support TCP.

Measure:

- Throughput.
- RTT.
- Packet buffering.
- Jitter.
- Frame delivery delay.

## M6-004: Adaptive Quality

Implement:

- Dynamic bitrate.
- Optional frame-rate reduction.
- Network quality monitoring.
- Reconnection.
- Congestion handling.

## M6 Acceptance

Wireless streaming works without modifying the core capture, encoding, decoding, or session architecture.

---

# 10. M7 — Advanced Features

**Priority:** Low  
**Version:** V2.0+

## M7-001: Stylus Support

Research:

- MotionEvent tool types.
- Pressure.
- Tilt.
- Hover.
- Pointer properties.

Investigate suitable macOS event injection mechanisms.

Do not claim native Wacom compatibility until verified.

## M7-002: Keyboard Input

Support:

- External keyboard events.
- Modifier keys.
- Key combinations.
- Keyboard focus behavior.

## M7-003: Clipboard

Implement optional clipboard synchronization.

Define direction, permissions, and conflict handling.

## M7-004: Multi-Device

Explore:

- Multiple Android clients.
- Multiple virtual displays.
- Independent sessions.
- Per-device configurations.

Do not implement until single-device stability is established.

---

# 11. Task Management and Status

Every task must have one of these states:

- TODO
- IN_PROGRESS
- BLOCKED
- REVIEW
- DONE

Update this document when task status changes.

Do not mark a task DONE without its acceptance criteria being satisfied.

Example:

```markdown
## M1-003: Implement VirtualDisplayProvider

Status: IN_PROGRESS

- [x] Define DisplayConfiguration
- [x] Define DisplayInfo
- [ ] Implement display creation
- [ ] Implement display destruction
- [ ] Verify on physical Mac
- [ ] Complete acceptance
```

If implementation is blocked by missing hardware, SDK support, permissions, or private API behavior, mark it BLOCKED.

Explain the blocker and wait for a decision.

---

# 12. Milestone Completion Report

At the end of every milestone, produce:

## Milestone Report

### 1. Summary

What was implemented.

### 2. Files

Files created, changed, or removed.

### 3. Technical Decisions

Important implementation choices.

### 4. Build Results

Actual build commands and results.

### 5. Test Results

Automated and manual tests.

### 6. Performance

Measured performance versus targets.

### 7. Known Issues

Unresolved problems and risks.

### 8. Acceptance Checklist

Every criterion and its status.

### 9. Next Milestone

Proposed next tasks.

Stop and wait for user approval.

---

# 13. First Execution Task

The first task for OpenCode is:

**M0-001: Repository Inspection and MacExtend Source Analysis**

Do not immediately start implementing the application.

The first execution must:

1. Inspect the current JAndMac repository.
2. Read AGENTS.md.
3. Read SPEC.md.
4. Read DEVELOPMENT_PLAN.md.
5. Inspect the MacExtend source.
6. Produce a technical architecture report.
7. Identify reusable components.
8. Identify undocumented API dependencies.
9. Identify risks and unresolved questions.
10. Recommend the next task.

Do not start M0-002 or M1 automatically.

Wait for user approval.