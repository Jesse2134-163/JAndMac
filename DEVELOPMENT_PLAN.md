# JAndMac — Development Plan

**Version:** 1.1  
**Last updated:** 2026-12-30 (M0-004 documentation sync from the M0-003 technical decisions)  
**Project:** JAndMac  
**Development Model:** Milestone-based AI-assisted development  
**Primary Reference:** https://github.com/parag/macextend  
**Decision Record:** [`docs/adr/0001-v1-technical-baseline.md`](docs/adr/0001-v1-technical-baseline.md)  
**Protocol / Architecture:** [`docs/PROTOCOL.md`](docs/PROTOCOL.md) · [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md)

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

## 1.3 Current Baseline and Status (2026-12-31, Git `main` `355a32c`)

- The repository originated from the `35ae202` functioning prototype (roughly late-M4 / M5 prototype) and is now at `355a32c` with M5-007 implementation, P0-1/P1-1 fixes, document baseline synchronization, audit E.1 write-path/generation fixes, the M5-007D acceptance fixes (SIGPIPE ignore + setsockopt checks, post-auth message-ordering state machine), the GUI adb-polling guard (background polling never restarts the shared adb server) and audit E.2 fixes (Surface-rebuild cursor resend + PopupWindow dismiss, virtual-display refreshRate following negotiated fps, Android strict inbound parsing for every message, unified coordinate normalization, TOUCH MOVE coalescing with trailing flush); synced with `origin/main` with a clean working tree. Do not restart from zero or re-port MacExtend. Automated test baseline: Host 106/106, GUI 138/138, Android 104/104 (348 tests, all passing).
- **M0-001** (reference analysis): DONE — `docs/REFERENCE_ANALYSIS.md`, `docs/IMPLEMENTATION_GAP_REPORT.md` (dated snapshots).
- **M0-002** (original MacExtend runtime test): **WAIVED / EXEMPT** by the project owner; it is no longer a blocking condition for subsequent JAndMac development.
- **M0-003** (technical direction review / architecture confirmation): DONE — `docs/M0-003-TECHNICAL-REVIEW.md` (dated `35ae202` snapshot); decisions recorded in `docs/adr/0001-v1-technical-baseline.md`; architecture and SPEC updates delivered under M0-004.
- **M0-004** (documentation synchronization): DONE as baseline documentation; live status markers in `AGENTS.md`, `DEVELOPMENT_PLAN.md`, `SPEC.md`, `README.md`, `docs/PROTOCOL.md`, `docs/ARCHITECTURE.md`, `docs/BUILDING.md`, `docs/PROTOCOL-TEST-VECTORS.md` are kept aligned with the current implementation. Dated review/audit documents retain their historical baselines.
- **M5-007A** (protocol implementation design freeze): DONE as design and implemented by M5-007B/C/D source commits (`4a9732a` → `1002ccd`). Deliverable `docs/M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md` (dated design snapshot); freezes AUTH state machines, Token lifecycle/failure/timeout/TTL, secure delivery with confirmation, reconnect scenarios A–H, ERROR rules, pre-auth side-effect isolation and test matrix. Open decisions Q2/Q3 still require owner decision / physical-device evidence.
- **M5-007B/C/D source implementation**: DONE in code (v3 AUTH/ERROR codecs + strict validation, Host `AuthGate`, GUI Token delivery/ACK/status, Android token file + AUTH-first handshake + retry-exhausted notice, Host stdout identity markers). **M5-007D physical-device acceptance: core acceptance executed on OPD2413 (2026-12-31, baseline `07795e4` + fixes `f5a934d`)** — scenarios C/D/E/F(Android side)/G, T-01/T-06/T-13/T-14/T-15/T-18/T-21/T-24(Android side), O1–O11/T-16 vectors, token leak scan and E.1 cursor/touch/rotation hardware checks passed after fixing 4 blocking defects (T-18 peer-RST SIGPIPE crash; O3/O4/O8 missing post-auth ordering enforcement). **Not executed by this automated round:** T-12/T-23/T-24 GUI-interactive side (covered only by GUI unit tests; no UI-scripting permission in the test environment), and 10-minute long-session stability / FPS measurements (M5-010). Do not claim V1 authentication release acceptance before M5-010 consolidates these.
- **Cursor/input/FPS architecture audit** (`docs/architecture/CURSOR_INPUT_FPS_AUDIT.md`, `b14ff36`): DONE; P0-1 and P1-1 fixed and committed (`f679634`, `1732c24`, `6711af0`, `b3a377d`, `f77cced`); audit E.1 (P1-2/P1-6 bounded coalescing write queue + `SO_SNDTIMEO`, P1-4 TOUCH/RESIZE generation serialization, and P1-3 CURSOR/TOUCH/CONFIG bounds unification) fixed and committed in `029e2ea` and hardware-verified on OPD2413 during M5-007D (cursor messages active, 0 write failures/drops/backlog, rotation RESIZE×2/CONFIG×3 without disconnect, touch center mapping correct). Audit E.2 fixed and committed in `355a32c`: P1-5/P3-2 (cursor `forceSend()` on phone keyframe request; PopupWindow hidden cursor calls `dismiss()` and re-shows via `showAtLocation`; device-verified: PopupWindow present while cursor visible, absent after HOME, re-appears after foreground keyframe request), P2-1 (virtual display `CGVirtualDisplayMode.refreshRate` follows negotiated fps through create/resize/ensureOnline/`set-mode`, 60 Hz fallback with log if rejected; 60/90/120 Hz verified end-to-end on OPD2413 via display mode, capture, CONFIG and Android decoder; **automatic bitrate formula/limit intentionally unchanged** pending full-motion throughput measurement), P2-6 (Android all inbound messages — first and steady state — go through strict `parseHostMessage` plus strict framing; malformed steady-state messages terminate the connection without reconnect), P3-3 (round-half-up normalization shared vectors on both ends; `InputInjector.displayPoint` pure helper), P2-3 (8 ms `MoveCoalescer` keeps only the latest MOVE, flushes the trailing MOVE before UP/CANCEL/pointer switch; device-verified short-swipe endpoint accuracy 7/7). Remaining audit items: P2-2, P2-4, P2-5 (protocol/behaviour extensions requiring separate decisions). Follow-ups observed during E.2 device runs: Android `HELLO.maxFps` uses instantaneous `display.refreshRate` (120 at first connect, 60 at idle shortly after, so GUI 90/120 usually negotiates 60 via the normal GUI flow; 90/120 runs needed a pre-delivered token), and the existing 1.5 s layout-change mute window can swallow the first gesture of a session (E.1 P1-1 mechanism, not changed in E.2).
- The original implementation milestones M1–M5 are **not retroactively marked DONE** here. Verification gaps, per-item status, and known issues are documented in `docs/IMPLEMENTATION_GAP_REPORT.md` and `docs/M0-003-TECHNICAL-REVIEW.md`. Remaining V1 hardening work is planned as M5-007D acceptance and M5-008 through M5-010 below.
- Wi-Fi / `Transport` abstraction / `QUALITY` remain **M6 / V1.5**; stylus / keyboard / clipboard / multi-device remain **M7 / V2+**.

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

Status: **WAIVED / EXEMPT** (project-owner decision, 2026-12-30). This task is no longer a blocking condition for subsequent JAndMac development. Reference behavior is covered by the source analysis in M0-001/M0-003; runtime claims about MacExtend itself are not made.

Objective (historical):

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

Status: **DONE** (2026-12-30). Technical direction review delivered as `docs/M0-003-TECHNICAL-REVIEW.md`; decisions confirmed by the project owner and recorded in `docs/adr/0001-v1-technical-baseline.md`. The originally listed deliverables (`docs/ARCHITECTURE.md`, updated `SPEC.md`) were produced under M0-004.

Objective:

Confirm the implementation approach.

Confirmed decisions (see ADR-0001):

- Swift for macOS; Kotlin for Android; ScreenCaptureKit; VideoToolbox; MediaCodec; USB + ADB Reverse.
- 5-byte wire header (Type u8 + Length u32 BE + payload); v3↔v3 official protocol baseline; current `CONFIG` v3 + minimal `FRAME` accepted; `AUTH` + `ERROR` required in V1; strict validation + test vectors required.
- USB per-session random token authentication before any side effect.
- Explicit session failure propagation/cleanup with bounded retry once; HEVC→H.264 fallback; Android minimal state UI; independent SwiftUI window control center.
- V1 support baseline: macOS 26.x Apple Silicon + Android 16 on OnePlus Pad 2 Pro (OPD2413); other platforms not formally committed.
- Wi-Fi remains M6 / V1.5; no generic `Transport` abstraction in V1; no UDP.
- M0-002 waived.

## M0-004: Documentation Synchronization

Status: **REVIEW** (awaiting project-owner review; documentation only, no source changes).

Objective:

Synchronize the requirements, protocol, architecture, product form, platform support matrix, version boundaries, and decision record with the confirmed M0-003 decisions.

Scope:

- Update `SPEC.md`, `DEVELOPMENT_PLAN.md`, `README.md`, `docs/BUILDING.md`, `AGENTS.md` (only where outdated project norms needed correction).
- Add `docs/PROTOCOL.md`, `docs/ARCHITECTURE.md`, `docs/PROTOCOL-TEST-VECTORS.md`, `docs/adr/0001-v1-technical-baseline.md`.
- Do **not** modify source code, build configuration, or runtime scripts; do not implement AUTH/ERROR/validation/codec fallback; do not create a Git commit.
- Preserve valid existing technical details; keep historical test records with their dates and device environments; remove misleading version/compatibility/device-record contradictions.

Deliverables:

- Updated documents listed above.
- Added protocol/architecture/ADR/test-vector documents.
- A change report listing files, decision coverage, remaining conflicts, open issues, and the recommended next task.

Acceptance:

- Documents are internally consistent with ADR-0001 and with each other.
- No source/build/script files changed.
- Project owner reviews and accepts the synchronized documentation baseline.

---

> M0 closes after M0-004 is accepted by the project owner. Do not start M5-007 or any implementation task automatically.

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

Protocol reference: `docs/PROTOCOL.md` (V1 wire baseline). Vector list: `docs/PROTOCOL-TEST-VECTORS.md`.

Tasks:

1. Define the 5-byte message header: `Type u8`, `Length u32` big-endian, payload (no Magic/Version/Flags/Sequence; the 18-byte proposal is not used).
2. Define protocol version v3; v3↔v3 is the official V1 baseline; v1/v2 clients are Host-side best-effort only if tested; no v3-client→old-Host compatibility promise; `CONFIG` layout chosen by negotiation/layout rule, never by a local version constant alone.
3. Define message types: HELLO, RESIZE, TOUCH, KEYFRAME_REQUEST, PING, CONFIG, FRAME, PONG, BYE, CURSOR; V1 adds AUTH and ERROR (details in `docs/PROTOCOL.md`). STYLUS/QUALITY are not assigned in V1.
4. Define payload serialization and strict validation: exact/minimum lengths, field ranges, trailing-byte rejection, message order/state matrix, unknown types rejected, 16 MiB upper bound checked before allocation.
5. Implement HELLO (v3), CONFIG (v3 layout), FRAME (key + PTS + Annex B), PING/PONG, BYE, CURSOR (existing baseline) and V1 AUTH/ERROR (tracked in M5-007).
6. Add protocol test vectors and automated tests (see `docs/PROTOCOL-TEST-VECTORS.md`).

Acceptance:

- Mac and Android parse identical messages according to `docs/PROTOCOL.md`.
- Invalid messages are rejected with the specified `ERROR`/cleanup behavior and covered by tests.
- Partial TCP reads and multiple messages in one TCP read are handled correctly.
- Large payloads are bounded at 16 MiB and validated before allocation.
- Note: the imported `35ae202` baseline already implemented the 5-byte framing and core messages, but not AUTH/ERROR or final strict validation. M5-007B/C/D have since added those capabilities, and audit E.2 (`355a32c`) routes every Android inbound message (first message and steady state) through strict `parseHostMessage` plus strict framing; `CONFIG` is parsed with the V3 layout (Android pins `HELLO.version = 3` and Host is V3-only). Remaining failure handling (decoder/decode failures) is tracked under M5-008/M5-009.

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

V1 scope (M0-003 decision; the full profile/level capability library and dynamic quality are deferred to V1.5/M6 and tracked by M5-009 for the remaining V1 work):

Tasks:

- HEVC preferred.
- H.264 fallback on encoder creation and runtime failure (bounded rebuild once, then explicit error).
- Resolution and frame-rate selection from device pixel size / `maxFps` / user settings; basic target-resolution and encoding capability checks.
- Bitrate configuration: automatic `0.18 × w × h × fps` clamped 12–80 Mbps, or manual Mbps.
- Basic decoder capability checks (hardware H.264/HEVC mask) and decoder configure/runtime failure feedback via `ERROR`; Host tries H.264 or explicitly terminates.
- No unlimited retry loops and no silent black screen.

Deferred to V1.5 / M6:

- Full decoder profile/level capability library.
- Dynamic bitrate/frame-rate adaptation and the `QUALITY` message.

Acceptance:

The system selects a supported codec without requiring the user to manually edit configuration files, and falls back or reports a clear error on codec failure.

## M3 Milestone Acceptance

The Android device successfully operates as a video display for the macOS virtual screen through USB.

The user must verify this on the actual Android tablet.

---

# 7. M4 — Touch Interaction and Device Adaptation

**Priority:** High  
**Estimated effort:** 1–2 weeks  
**Output:** Interactive extended display

## M4-001: Touch Protocol

M0-003 decision: keep the current simplified normalized-coordinate model (Host-side gesture recognition). V1 `TOUCH` (`0x03`, payload exactly 7 bytes):

- `action` (u8: 0 = down, 1 = move, 2 = up, 3 = cancel)
- `pointerId` (u8: 0...31)
- `pointerCount` (u8: 1...10; currently the number of pointers still down)
- `x`, `y` (u16 each, normalized 0...65535)
- No timestamp or display-dimensions fields in V1. Timestamp may be considered later only if a concrete latency-statistics requirement justifies a compatible revision.
- Multi-finger events send the midpoint of the fingers still down (used for two-finger scroll).
- Use bounded event processing; moves are rate-limited (currently at most one per 8 ms on Android).

Implement: encode/decode DOWN/MOVE/UP/CANCEL; strict validation of action/pointer fields/order per `docs/PROTOCOL.md`.

## M4-002: Android Touch Capture (formerly TouchHandler)

M0-003 decision: gesture recognition is on the macOS Host, not on Android. The Android client only captures and transmits raw normalized touch events.

Tasks:

1. Capture MotionEvent on the full-screen view.
2. Map pointer coordinates to normalized 0...65535 (midpoint of fingers still down).
3. Rate-limit MOVE events (8 ms).
4. Serialize TOUCH messages (action/pointerId/pointerCount/x/y).
5. Transmit events to the Mac via the connection writer.
6. Do not implement tap/double-tap/long-press/drag/scroll recognition on Android; it belongs to the Host InputInjector.

Acceptance:

Touch events arrive at the Host with correct normalized coordinates, pointer counts, and ordering; the Host recognizes gestures.

## M4-003: Mac InputManager / InputInjector

Tasks:

1. Parse TOUCH and strictly validate action/pointerId/pointerCount.
2. Map normalized coordinates from the current video/display geometry to logical display coordinates (accounting for HiDPI, rotation, letterboxing, and multi-monitor arrangement).
3. Recognize gestures on the Host: single click, double click, long press → right-click, drag, two-finger scroll.
4. Generate mouse movement, click, right-click, drag, and scroll via CGEvent.
5. Handle cancelled gestures and release state.
6. Briefly mute touch injection after display layout changes (existing behavior) to avoid palm/accidental input.

Acceptance:

- Clicking works.
- Dragging works.
- Scrolling works.
- Coordinate mapping remains correct under HiDPI/rotation.
- No touch injection occurs before authentication/session readiness.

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

V1 requirements (M0-003 decision; implementation tracked by M5-008/M5-009):

- Failures must be detected, stop the old stream, clean up resources, and notify the GUI/Android client; the GUI must never show "streaming" while the screen is actually black.
- ScreenCaptureKit `didStopWithError` and CGVirtualDisplay termination must propagate to the Session.
- VideoToolbox encoder failure must have explicit handling (HEVC→H.264 fallback, bounded rebuild once, then clear error).
- Android MediaCodec configure/runtime failure must be fed back to the Host (`ERROR`).
- USB disconnect/reconnect must have explicit state; keep the existing 10-second virtual-display grace, 1-second Android reconnect, and `ensureOnline` unless testing shows a real problem.
- Recoverable transient failures may retry once (bounded); repeated failures stop retrying and display a clear error.
- Use a connection generation (or equivalent) so stale callbacks cannot affect a newer connection.
- Control-message queues must be bounded and handle slow clients/blocking writes.
- **macOS sleep/wake:** do not design complex automatic recovery in advance; first run a real test as listed below, then decide whether automatic recovery or only a clear error/restart prompt is required.

Test:

- USB cable removal.
- USB reconnection.
- Android app restart.
- Mac host restart.
- Mac sleep and wake (test first, then decide policy).
- Encoder failure.
- Decoder failure.
- Virtual display failure.
- ScreenCaptureKit stop/error.
- Slow/stalled writer client (bounded control queue, cleanup not blocked).
- Authentication failure/timeout/disconnect/reconnect with fresh token and read confirmation (after M5-007; token lifecycle per `docs/PROTOCOL.md` §5.2).

Acceptance:

The system releases invalid resources, reports a clear state, and recovers where possible (at most one bounded retry for transient failures); no silent black screen and no infinite retry loop.

## M4 Milestone Acceptance

The Android device is a usable interactive extended display.

---

# 8. M5 — Stable V1.0 Productization

**Priority:** High  
**Estimated effort:** 1–2 weeks  
**Output:** Daily-use wired display application

## M5-001: macOS Control Center Window UI

M0-003 decision: the V1 macOS product form is the current independent SwiftUI window control center, not a pure menu-bar application. The earlier "avoid a large configuration interface" requirement is withdrawn.

Implement / retain:

- Connection and stream status (must reflect actual stream health/failure, not only whether the Host process is alive).
- Device selection and device information.
- Start / stop and exit cleanup (Host, APK install, `adb reverse`, Android Activity).
- Extension / mirror mode switching (works while streaming).
- Display arrangement canvas with snapping, forced edge adjacency, and per-device persistence.
- Display resolution / frame rate display, codec selection, automatic/manual bitrate, HiDPI, scale settings.
- Permission assistant for the nested `JAndMac Host` and Display settings shortcut.
- Run log / diagnostics panel and Host log file location.

A menu-bar quick entry may be added later as an optional enhancement; it is not required for V1.

## M5-002: Android Client UI

M0-003 decision: V1 adds a minimal, non-blocking connection status display. Do not build a complex settings interface or full diagnostics center.

Implement:

- Full-screen SurfaceView rendering with independent cursor overlay (retain).
- Minimal connection state display: **Waiting, Connecting, Connected, Reconnecting, Error**.
- Status/error information visible when the stream is not healthy (no unexplained black screen).
- Keep normal full-screen display unobstructed during healthy streaming.
- Optional diagnostics overlay (resolution, FPS, codec, bitrate, frame drops, latency) is deferred, not required for V1.
- Background/Surface-loss policy: pause or disconnect and show state; on resume reconfigure the decoder and request a keyframe.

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

V1 packaging scope (M0-003 decision): macOS 26.x Apple Silicon baseline only; a universal binary and notarized/public distribution are not required for V1.

## M5-005: Stability Testing

V1 baseline environment: macOS 26.x Apple Silicon (verified: macOS 26.7.3 / Apple M1 Pro) + Android 16 on OnePlus Pad 2 Pro (OPD2413). Validation of any other platform requires a separate documented test record before it is added to the support matrix.

Run:

- 1-hour test.
- 4-hour test.
- 8-hour test.

Record:

- FPS.
- Latency (end-to-end, not ping RTT).
- CPU.
- Memory.
- Frame drops.
- Connection failures.
- Test date, macOS build/version, Android version, device model, and firmware/build identifier.

## M5-006: Documentation

Complete:

- README.md
- docs/BUILDING.md
- docs/INSTALLATION.md
- docs/TROUBLESHOOTING.md
- docs/PERFORMANCE.md
- CHANGELOG.md

Baseline status: README, BUILDING and the protocol/architecture/ADR/test-vector documents are maintained; INSTALLATION/TROUBLESHOOTING/PERFORMANCE and CHANGELOG remain to be completed before V1 release.

## M5-007: Protocol v3 Hardening and USB Session Authentication

Priority: High — recommended next implementation task (requires separate user authorization; do not start automatically).

**M5-007A (design freeze, complete; source implemented by B/C/D):** [`docs/M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md`](docs/M5-007A-PROTOCOL-IMPLEMENTATION-DESIGN.md) freezes the three-end state machines, Token delivery/confirmation, failure/timeout/TTL decisions, reconnect scenarios A–H, ERROR handling and test matrix. It remains a dated design snapshot (Q2/Q3 open decisions require owner/device evidence).

- **M5-007B** — DONE in code: v3 strict validation, AUTH/ERROR codecs, Host `AuthGate`/`TokenInputReader`, pre-auth side-effect isolation (`4a9732a`, `5bca6d9`, `16e8599`, `6374390`); automated Host + Android protocol/vector tests pass. Android steady-state strict parsing was completed in audit E.2 (`355a32c`).
- **M5-007C** — DONE in code: GUI CSPRNG + stdin pipe delivery, `TOKEN_LOADED`/`TOKEN_DELIVERED` ACK, token-free stdout status lines, generation/attempt isolation, bounded redelivery (`2ae1113`, `4ecc815`, `d286b84`, `662d36e`); real-Host subprocess redelivery tests pass.
- **M5-007D** — SOURCE DONE, DEVICE ACCEPTANCE EXECUTED (2026-12-31 OPD2413; residual GUI-interactive items): Android `SessionTokenFile` (0600 push / read-delete / ACK), `AndroidAuthState` + `Connection` AUTH-first handshake and `AUTH_RETRY_EXHAUSTED` notice, GUI ack gate/retry-exhausted recovery, Host stdout identity markers (`abf3baa` → `1002ccd`). First device round (baseline `07795e4`) passed scenarios C/D/E/F(Android side)/G, T-01/T-06/T-13/T-14/T-15/T-21/T-24(Android side), O1/O2/O5/O6/O7/O9/O10/O11/T-16, token leak scan and E.1 hardware checks, and found 4 blocking defects fixed in `f5a934d`: T-18 peer-RST SIGPIPE crash (process-wide SIGPIPE ignore + checked setsockopt) and O3/O4/O8 post-auth ordering (Host `awaitingHello/awaitingConfig/streaming` state machine returning `ERROR(0x0012)`, Android clearing `streamStarted` on RESIZE and gating TOUCH until next CONFIG). Re-verification passed: vectors 13/13 against deployed release Host (incl. T-18) and real-device regression with the new APK (normal session, rotation RESIZE×2/CONFIG×3, touch center mapping). The idle-GUI `adb kill-server` interference observed in the first round was fixed in `420fccd` (background polling never restarts the shared adb server; explicit `重新检查` restarts only when `DeviceManager.serverUse` proves no Host is listening on 27183 and no forward/reverse tunnel exists; scans moved to a dedicated queue; 11 new GUI tests). Still unexecuted on device: T-12 (GUI 10s ACK timeout cleanup), T-23 (GUI `.starting`→`.running` timing), T-24 GUI polling/regeneration (only Android notification-file side + GUI unit tests 138/138), and 10-minute stability (M5-010). Audit E.2 (`355a32c`) fixed P1-5/P3-2, P2-1, P2-6/P3-3 and P2-3 and verified them on OPD2413 (60/90/120 Hz session refresh, static-pointer cursor resend + PopupWindow dismiss on HOME, strict inbound parsing in normal sessions, short-swipe endpoint accuracy); tests are now Host 106/106, GUI 138/138, Android 104/104. T-12/T-23/T-24 GUI-interactive items remain covered only by GUI unit tests.

Scope:

- Implement per-session random token + `AUTH` (`docs/PROTOCOL.md` §5.2) with secure token bootstrap (GUI→Host via inherited pipe/restricted IPC; GUI→Android via app-private channel such as app-specific external files; never argv/logs; see `docs/ARCHITECTURE.md` §6.3), including an explicit Android delivery/read confirmation before the token is treated as `Delivered` and before any authenticated connection is allowed.
- Implement the token lifecycle in `docs/PROTOCOL.md` §5.2/§5.2.1: authentication before any display/capture/encoding/input side effect; 5-second timeout; at most 3 authentication attempts per token, failed attempts close only the current TCP connection while failures accumulate across TCP connections and the 3rd failure invalidates the token immediately; success consumes the token and binds it to the connection; disconnect after success/Host stop/GUI stop/session end invalidates it; reject concurrent attempts with `AUTH_IN_PROGRESS` without counting failures or bypassing the limit; constant-time compare; GUI generates a fresh token for every reconnect and Android waits for the confirmed new token before reconnecting.
- Implement `ERROR` message (codes per `docs/PROTOCOL.md` §5.11) and Android feedback path hooks needed by M5-009.
- Implement strict validation per `docs/PROTOCOL.md` §7 (length, type, range, trailing bytes, order/state matrix) on both ends.
- Fix Android `CONFIG` layout handling: parse according to negotiated/layout rule, never local `VERSION` constant alone; reject unsupported versions/layouts explicitly; validate Host-side v1/v2 best-effort compatibility with test vectors or limit claims.
- Add automated protocol tests for vectors in `docs/PROTOCOL-TEST-VECTORS.md` (including malformed input and ordering).
- Update `docs/PROTOCOL.md` / `docs/BUILDING.md` status markers after implementation.

Acceptance:

- Unauthenticated connection cannot create/modify a virtual display, start capture/encoding, or inject input.
- Valid token authenticates and normal v3 session works; wrong token increments failure count and closes only the current TCP connection; after 2 failures the same token can still authenticate on a new connection if not replaced, while the 3rd failure invalidates it; consumed/invalidated/reused tokens are rejected; concurrent authentication attempts are rejected without counting as attempts or bypassing the limit; token never appears in logs/argv.
- All protocol test vectors pass on Swift and Kotlin sides; invalid messages rejected with specified behavior.
- No plaintext token in logs (verified by inspection/test).

## M5-008: Session State Machine, Failure Recovery and Bounded Queues

Priority: High (after M5-007).

Scope:

- Add explicit session state/supervision in Host; propagate ScreenCaptureKit `didStopWithError`, CGVirtualDisplay `terminationHandler`, encoder failures, socket/auth events into the Session queue; reflect stream health in GUI.
- Connection/stream generation IDs so stale callbacks cannot stop/clean up a new connection.
- Bounded retry (at most once) for transient capture/display/encoder failures; persistent failures → stop retry, send `ERROR`/`BYE` where possible, GUI error state.
- Bounded/merged control-message queue (CURSOR/PONG coalescing; priority for ERROR/BYE/CONFIG; slow/stalled client cannot block cleanup indefinitely).
- Preserve existing USB disconnect grace (10 s), Android 1 s reconnect, `ensureOnline`; coordinate reconnect with fresh token delivery and Android's explicit read/acquire confirmation (Android stops using the old token after disconnect/auth failure, enters `Reconnecting`, and only connects after confirming the new token; delivery/reconnect timeout → `Error`; no reuse of consumed/invalidated tokens).
- Android lifecycle: handle surface loss/background (pause or disconnect + state), reconfigure/request keyframe on resume; implement minimal connection status UI (Waiting/Connecting/Connected/Reconnecting/Error).
- macOS sleep/wake: run M4-005 real-device test; based on results implement minimal recovery or explicit error/restart prompt.

Acceptance:

- No silent black screen while GUI shows healthy streaming for any tested failure (SCK stop, display termination, encoder failure, decoder failure, USB disconnect, sleep/wake).
- Repeated failure does not cause an infinite retry loop; one bounded retry maximum.
- Slow-client test shows bounded memory and prompt cleanup.
- Android shows accurate minimal connection state for all transitions.
- Sleep/wake behavior is decided based on recorded test evidence.

## M5-009: Codec Fallback, Failure Feedback and Capability Checks

Priority: High (after M5-007; can overlap with M5-008 after protocol/AUTH base exists).

Scope:

- Host encoder: HEVC creation failure → try H.264; HEVC runtime failure → one bounded rebuild/H.264 attempt; if still failing → `ERROR(ENCODER_*)` + `BYE` and GUI error; stop retrying.
- Android decoder: `configure()` failure (low-latency and standard both fail) → `ERROR(DECODER_CONFIGURE_FAILED)`; runtime error rebuild once, then `ERROR(DECODER_RUNTIME_FAILED)`.
- Host on decoder feedback: if current codec HEVC and device supports H.264 → rebuild stream with H.264 and send new `CONFIG`; else terminate with explicit error and notify GUI.
- Basic target-resolution/encoding capability check before streaming (no full profile/level library in V1).
- Keep existing automatic bitrate, 2 s GOP, FrameGate, Android vsync latest-frame rendering.
- Deferred: full profile/level capability library, dynamic bitrate/frame-rate adaptation, `QUALITY` message (V1.5/M6).

Acceptance:

- HEVC init/runtime failure results in working H.264 stream where supported or a clear error; no infinite retry.
- Decoder configure/runtime failure reaches Host and triggers H.264 fallback or explicit termination with user-visible error.
- No silent black screen; protocol/test evidence recorded.

## M5-010: V1 Baseline Platform Acceptance and Release Documentation

Priority: High (final V1 gate).

Scope:

- Execute and record end-to-end acceptance on the V1 baseline: macOS 26.x Apple Silicon + Android 16 on OnePlus Pad 2 Pro (OPD2413).
- Re-test core flows: device connect/authorization, extension/mirror/arrangement, touch injection, rotation/RESIZE, USB disconnect/reconnect, Host crash cleanup, auth failure/expiry, decoder feedback/H.264 fallback, sleep/wake behavior.
- Run 1 / 4 / 8-hour stability sessions and record FPS, end-to-end latency, CPU, memory, drops, failures with timestamps/environment.
- Complete `docs/INSTALLATION.md`, `docs/TROUBLESHOOTING.md`, `docs/PERFORMANCE.md`, `CHANGELOG.md`; update README/BUILDING with verified results and current device records; keep historical records dated with environment.
- Confirm documentation/ADR consistency; update platform support matrix only from recorded evidence.

Acceptance:

- All V1.0 acceptance criteria below are verified with recorded evidence on the stated baseline; unverified platforms are explicitly listed as not formally committed.

## V1.0 Acceptance

All must be satisfied (with recorded evidence; the V1 platform baseline is macOS 26.x Apple Silicon + Android 16 on OnePlus Pad 2 Pro / OPD2413):

- Real macOS virtual display.
- USB connection (ADB Reverse + TCP loopback).
- Per-session USB token authentication (`AUTH`) before any side effect; strict protocol validation with test vectors; minimal `ERROR` feedback.
- HEVC preferred with H.264 fallback (encoder creation/runtime and decoder feedback paths); Android hardware decoding.
- Stable rendering (latest-frame vsync retained), touch mouse simulation (Host-side gesture recognition), resolution adaptation.
- Failure detection, cleanup, bounded retry once, visible GUI/Android error state; disconnect recovery; sleep/wake behavior decided from M4-005 testing.
- Android minimal connection state UI (Waiting/Connecting/Connected/Reconnecting/Error).
- Packaging and installation/troubleshooting/performance documentation; physical-device acceptance on the V1 baseline.
- Wi-Fi, `QUALITY`, `STYLUS`, generic Transport abstraction, and unvalidated platforms are explicitly out of scope for V1.0.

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

# 13. Next Execution Task

Historical tasks M0-001/M0-003/M0-004 are complete; M0-002 is waived; M5-007A/B/C and M5-007D source implementation are complete, and M5-007D device acceptance was executed on OPD2413 on 2026-12-31 (core scenarios/vectors passed after fixing 4 defects in `f5a934d`; T-12/T-23/T-24 GUI-interactive items remain covered only by GUI unit tests). P0-1, P1-1 and audit E.1 (P1-2/P1-4/P1-6 plus P1-3 bounds unification) are fixed in `029e2ea` and hardware-verified during M5-007D; audit E.2 (P1-5/P3-2, P2-1, P2-6/P3-3, P2-3) is fixed in `355a32c` and verified by automated tests (Host 106/106, GUI 138/138, Android 104/104) plus OPD2413 probes; live documentation status is aligned to `355a32c`.

Recommended next tasks, in order (each requires separate user authorization; do not start automatically):

1. **Audit E.2 follow-up assessment**: decide whether to address the two observations from E.2 device runs — Android `HELLO.maxFps` using instantaneous `display.refreshRate` (causing GUI 90/120 to negotiate 60) and the 1.5 s layout-change mute window swallowing a session's first gesture — and scope the remaining audit items P2-2 (CURSOR↔FRAME timing / FPS capability fields), P2-4 (modifier keys) and P2-5 (system cursor shapes), all of which need explicit protocol/behaviour decisions.
2. **M5-007D residual GUI-interactive confirmation**: the core OPD2413 acceptance and E.1 hardware verification are done (2026-12-31); remaining items are the GUI-interactive checks T-12 (10s ACK timeout cleanup), T-23 (`.starting`→`.running` only after `SESSION_ONLINE`) and T-24 GUI polling/regeneration, plus open Q2 (whether physical USB unplug should wait the full 10s grace). Q3 directory permissions (`adb push` / read-delete / ack cat+rm) were observed working on OPD2413. The first-round idle-GUI poll `adb kill-server` observation was fixed in `420fccd`: background polling never restarts the shared adb server, and an explicit `重新检查` restarts only when `serverUse` proves no Host is listening on 27183 and no forward/reverse tunnel exists; re-verified on OPD2413 with idle GUI polling during an external live session (no disconnect, adb server PID unchanged).
3. **M5-008 / M5-009 / M5-010**: session state/recovery and Android status UI, codec fallback/feedback, then final V1 baseline acceptance including 1/4/8-hour stability and full-motion 60/90/120 FPS measurements (including deciding whether the automatic bitrate formula should change).

Before starting any of these, read `AGENTS.md`, `SPEC.md`, `docs/PROTOCOL.md`, `docs/ARCHITECTURE.md`, `docs/PROTOCOL-TEST-VECTORS.md`, `docs/architecture/CURSOR_INPUT_FPS_AUDIT.md` and the relevant scope above; inspect the corresponding Swift/Kotlin sources.