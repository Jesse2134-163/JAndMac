# AGENTS.md

# JAndMac — AI Development Instructions

## 1. Project Overview

JAndMac is a native macOS + Android application that turns an Android phone or tablet into a real extended display for macOS.

The project uses a virtual display on macOS and streams its rendered content to an Android device. V1 uses USB only; Wi-Fi is planned for V1.5 / M6.

The Android device acts as an independent display, not merely a screen-mirroring client.

### Primary objectives

- Create a real virtual extended display on macOS.
- Capture the virtual display efficiently.
- Encode video using hardware acceleration.
- Transmit video to Android with low latency.
- Decode and render video using Android hardware acceleration.
- Support touch input and map it to macOS input events.
- Provide a stable, simple user experience.

### Reference project

Primary technical reference:

https://github.com/parag/macextend

Use this project as a reference for implementation research and technical validation.

Do not blindly copy its architecture or assume that its implementation is compatible with every macOS version.

Preserve applicable MIT license and copyright notices when reusing code.

---

## 2. Development Philosophy

Follow these principles in order of priority:

1. Correctness.
2. Stability.
3. Maintainability.
4. Performance.
5. User experience.
6. Feature completeness.

This project prioritizes a stable implementation over rapid feature expansion.

Do not introduce unnecessary dependencies, frameworks, abstractions, or infrastructure.

Do not implement future features before the current milestone is verified.

Prefer native platform APIs and hardware acceleration.

Keep the macOS and Android applications independent, with a clearly defined communication protocol.

---

## 3. Technology Stack

### macOS Host

- Language: Swift
- Build deployment target: macOS 14 Sonoma
- V1 official validation baseline: macOS 26.x on Apple Silicon (see `SPEC.md` §2 and `docs/adr/0001-v1-technical-baseline.md`; macOS 14/15 and Intel are not formally committed until tested)
- Build system: Swift Package Manager
- Application UI: SwiftUI (V1 independent window control center; AppKit only where needed)
- Virtual display: CGVirtualDisplay-based implementation
- Display management: CoreGraphics
- Screen capture: ScreenCaptureKit
- Video encoding: VideoToolbox
- Networking: Network framework / POSIX sockets
- Input injection: CGEvent
- Diagnostics: OSLog

Important:

CGVirtualDisplay is a private macOS API.

Its availability, runtime behavior, initialization requirements, and compatibility must be verified against the actual macOS environment.

Do not invent API signatures or rely on undocumented behavior without source verification.

Encapsulate all private API usage behind a dedicated adapter.

### Android Client

- Language: Kotlin
- Build `minSdk`: 31 (Android 12+), subject to device validation
- V1 official validation baseline: Android 16 on OnePlus Pad 2 Pro (OPD2413); Android 12–15 and other devices are not formally committed until tested
- Build system: Gradle
- UI: Native Android (full-screen rendering + minimal V1 connection state display: Waiting / Connecting / Connected / Reconnecting / Error)
- Video decoding: MediaCodec
- Video rendering: SurfaceView
- Input capture: MotionEvent
- Connection: TCP sockets
- USB transport: ADB Reverse

Avoid Flutter, React Native, and unnecessary cross-platform frameworks.

### Communication

- V1 transport: USB + ADB Reverse (TCP loopback); Wi-Fi is deferred to M6 / V1.5
- Initial video codecs: HEVC preferred, H.264 fallback (including V1 encoder fallback and decoder-failure feedback requirements)
- Protocol: JAndMac Protocol v3, 5-byte header `Type u8 + Length u32 big-endian + Payload`; `docs/PROTOCOL.md` is the authoritative wire specification
- Control messages: TCP
- Video transport: TCP in the initial implementation
- V1 required control messages: `AUTH` (per-session random token) and minimal `ERROR`; `STYLUS` is deferred to V2/M7 and `QUALITY` to V1.5/M6
- V1 does not introduce a generic `Transport` abstraction, does not rewrite the USB network stack, and does not depend on ADB-specific behavior in protocol/session design

Do not introduce UDP until a measured performance requirement justifies it (not in V1).

---

## 4. Repository Structure

Keep this section aligned with the actual repository tree; do not invent aspirational top-level directories. Current baseline:

```text
JAndMac/
├── AGENTS.md
├── SPEC.md
├── DEVELOPMENT_PLAN.md
├── README.md
├── LICENSE
│
├── docs/
│   ├── ARCHITECTURE.md
│   ├── PROTOCOL.md
│   ├── PROTOCOL-TEST-VECTORS.md
│   ├── BUILDING.md
│   ├── M0-003-TECHNICAL-REVIEW.md
│   ├── IMPLEMENTATION_GAP_REPORT.md
│   ├── REFERENCE_ANALYSIS.md
│   └── adr/
│       └── 0001-v1-technical-baseline.md
│
├── host-mac/                    macOS Host (SwiftPM, product jandmac)
│   └── Sources/JAndMacHost/
│
├── client-android/              Android client (Gradle, app module)
│   └── app/
│
├── gui-mac/                     SwiftUI control center (JAndMac.app)
│   └── Sources/JAndMacGUI/
│
├── scripts/                     env.sh, build-all.sh, check-setup.sh,
│                                make-signing-cert.sh, run.sh, stop.sh
│
└── assets/                      app icon source and derived assets
```

The protocol test-vector document lives in `docs/PROTOCOL-TEST-VECTORS.md`; do not create a separate `protocol/` directory unless a later approved task needs executable shared vectors. Add other documentation (`INSTALLATION.md`, `TROUBLESHOOTING.md`, `PERFORMANCE.md`, `CHANGELOG.md`) only when the relevant task requires them.

Do not create all directories and files at once without a functional requirement.

Create directories progressively as each milestone is implemented.

Preserve existing project structure unless an explicit architectural change is approved.

---

## 5. Core Architectural Rules

### 5.1 Separation of concerns

Keep the following responsibilities independent:

- Display management
- Screen capture
- Video encoding
- Transport
- Protocol
- Session management
- Input handling
- Android decoding
- Rendering

Do not mix display creation with networking logic.

Do not mix video encoding with socket implementation.

Do not mix Android input handling with video decoding.

### 5.2 macOS private API isolation

All CGVirtualDisplay-related implementation must be encapsulated.

Suggested abstraction:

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

The actual implementation may use Objective-C runtime interoperability or other verified approaches.

Do not assume a public Swift API exists.

Do not allow other modules to directly depend on undocumented CGVirtualDisplay implementation details.

Status note: the current `VirtualDisplay` type is the single encapsulation point and satisfies private-API isolation. The `VirtualDisplayProvider` protocol abstraction is deferred and is **not** a V1 requirement; do not introduce an abstraction solely for its own sake.

### 5.3 Hardware acceleration

Prefer hardware encoding and decoding.

macOS:
- VideoToolbox
- VTCompressionSession

Android:
- MediaCodec
- Surface

Do not introduce unnecessary CPU-based image conversion.

Avoid Bitmap-based rendering in the normal video pipeline.

### 5.4 Bounded queues

All real-time video queues must have explicit capacity limits.

When the consumer falls behind:

- Drop outdated frames when safe.
- Prefer the newest available frame.
- Avoid unbounded memory growth.
- Request a keyframe when decoder recovery is required.
- Record dropped-frame metrics.

Never allow an indefinitely growing video queue. Control-message queues must also be bounded or coalesced (e.g. cursor/pong latest value, priority for error/bye/config); slow clients and blocking writes must not grow memory indefinitely or block disconnect cleanup. (V1 requirement; current Host write queue is unbounded and must be fixed in M5-008.)

### 5.5 Resource lifecycle

Every session must support:

- Initialization
- Start
- Running
- Stop
- Failure
- Cleanup
- Reconnection

Ensure that sockets, capture streams, encoders, decoders, display resources, and callbacks are released correctly.

Avoid retain cycles and uncontrolled background tasks.

V1 failure-handling constraints: failures (ScreenCaptureKit, CGVirtualDisplay termination, VideoToolbox, MediaCodec, socket/auth) must be detected, stop the old stream, clean up resources, and notify GUI/Android; at most one bounded retry for a recoverable transient failure; stale callbacks must not affect a newer connection (connection generation or equivalent); never show "streaming" while the display is actually black.

---

## 6. Coding Standards

### Swift

- Follow standard Swift naming conventions.
- Prefer explicit access control.
- Use structured concurrency where appropriate.
- Avoid force unwrapping unless explicitly justified.
- Handle errors explicitly.
- Separate platform-specific implementation from business logic.
- Use OSLog for diagnostics.
- Avoid blocking the main thread.

### Kotlin

- Use Kotlin idioms.
- Use coroutines for asynchronous work where appropriate.
- Avoid blocking the main thread.
- Handle Activity and Surface lifecycle correctly.
- Release MediaCodec resources.
- Handle socket failures and reconnection.
- Avoid memory leaks from Activity references.

### General

- Use descriptive names.
- Keep functions focused.
- Avoid unnecessary abstractions.
- Do not duplicate existing functionality.
- Add comments for non-obvious technical decisions.
- Do not leave unexplained magic numbers.
- Do not silently ignore errors.

---

## 7. OpenCode Working Rules

These rules are mandatory.

### Rule 1: Inspect before modifying

Before making changes:

1. Inspect the repository.
2. Read AGENTS.md.
3. Read SPEC.md.
4. Read DEVELOPMENT_PLAN.md.
5. Identify the current milestone.
6. Inspect related existing code.
7. Understand dependencies and side effects.

Never assume that a file or function exists.

### Rule 2: Work in small tasks

Implement one well-defined task at a time.

Do not generate the entire application in one operation.

Do not implement multiple unrelated modules in a single change.

### Rule 3: Explain before major changes

Before changing architecture, protocol definitions, build systems, or core interfaces:

- Explain the proposed change.
- Explain why it is necessary.
- Identify affected modules.
- Identify migration risks.
- Wait for approval when the change affects an established design decision.

Routine implementation details do not require additional approval.

### Rule 4: No speculative APIs

Never fabricate:

- Apple API names
- Swift method signatures
- Android API behavior
- Private API initialization sequences
- VideoToolbox capabilities
- MediaCodec capabilities

Verify API availability using:

- Official documentation
- Installed SDK headers
- Apple framework interfaces
- Existing verified implementations
- Real compilation and runtime testing

If an API cannot be verified, report the uncertainty instead of pretending it works.

### Rule 5: Build after implementation

After each meaningful change:

1. Run relevant build commands.
2. Run available tests.
3. Inspect compiler warnings.
4. Review runtime errors.
5. Report what was actually verified.

Never claim successful runtime validation based only on successful compilation.

### Rule 6: Preserve existing logic

Do not delete or simplify existing functionality merely to make a build pass.

Do not overwrite user modifications.

Do not replace working implementations with placeholders.

If a refactoring is necessary, preserve behavior and explain the change.

### Rule 7: Dependencies

Before introducing a dependency:

- Explain its purpose.
- Check whether native APIs can already solve the problem.
- Check maintenance status.
- Check license compatibility.
- Check binary size and runtime impact.

Avoid dependencies unless they provide a meaningful benefit.

### Rule 8: Documentation

When changing architecture or protocol:

- Update SPEC.md if a product or technical requirement changes.
- Update docs/ARCHITECTURE.md for architectural changes.
- Update docs/PROTOCOL.md for protocol changes and keep docs/PROTOCOL-TEST-VECTORS.md in sync.
- Record significant technical decisions in docs/adr/.
- Update CHANGELOG.md for user-visible changes.

Do not silently change protocol compatibility. The official document hierarchy is: `SPEC.md` (requirements) → `docs/PROTOCOL.md` (wire protocol) / `docs/ARCHITECTURE.md` (implementation architecture) → `docs/adr/` (decisions) → `docs/PROTOCOL-TEST-VECTORS.md` (verification).

### Rule 9: Git

Use focused commits.

Suggested commit format:

```text
feat(display): implement virtual display creation
feat(capture): add ScreenCaptureKit capture
feat(encoder): implement HEVC encoding
feat(transport): add USB transport
feat(android): add MediaCodec decoder
fix(session): recover after USB disconnect
docs: update protocol specification
```

Never force-push, reset, or discard user changes without explicit authorization.

### Rule 10: Stop at milestone boundaries

Do not automatically proceed to the next milestone.

At the end of each task, provide:

- Completed work
- Files created or modified
- Build results
- Test results
- Known limitations
- Remaining tasks
- Acceptance checklist

Wait for user confirmation before moving to the next milestone.

---

## 8. Testing Requirements

### macOS

Test:

- Virtual display creation
- Virtual display destruction
- Resolution changes
- Display arrangement
- ScreenCaptureKit capture
- VideoToolbox encoding
- USB disconnection
- Sleep and wake
- Screen recording permission
- Accessibility permission

### Android

Test:

- ADB installation
- TCP connection
- MediaCodec capability detection
- HEVC decoding
- H.264 decoding
- Surface lifecycle
- Screen rotation
- Touch event delivery
- Application restart
- USB disconnection

### Integration

Test:

- Initial connection
- Video streaming
- Touch interaction
- Resolution change
- Reconnection
- Long-running sessions

Distinguish automated tests from tests requiring physical hardware.

---

## 9. Performance Requirements

Initial engineering targets:

| Metric | Target |
|---|---:|
| Frame rate | 60 FPS |
| End-to-end latency | P95 <= 80 ms |
| Stable-session frame drops | <= 1% |
| Reconnection | <= 5 seconds |
| Resolution | Native device resolution |
| Runtime stability | 8 hours |

These are target values, not guaranteed results.

Always report actual measurements separately from targets.

Measure:

- Capture latency
- Encoding latency
- Network latency
- Decoding latency
- Display latency
- Queue depth
- Dropped frames
- CPU usage
- Memory usage

Do not use network ping time as a substitute for end-to-end display latency.

---

## 10. Security and Privacy

- Do not transmit display content to external servers.
- Do not introduce cloud dependencies.
- Do not store screen recordings by default.
- **USB V1 (required):** generate a fresh per-session random 32-byte token (CSPRNG), authenticate with `AUTH` on every connection, and allow no display/capture/encoding/input side effect before authentication succeeds. Follow the token lifecycle in `docs/PROTOCOL.md` §5.2/§5.2.1: each token allows at most 3 authentication attempts; failed auth closes only the current TCP connection while failures accumulate across TCP connections (reconnect does not reset) and the 3rd failure invalidates the token; successful auth consumes the token and binds it to the connection; disconnect after success, Host stop, GUI stop, or session end invalidates it; concurrent auth attempts are rejected with `AUTH_IN_PROGRESS` and do not count as attempts; enforce a 5-second auth timeout and constant-time comparison; failed auth never downgrades or bypasses auth.
- Token handling: never put tokens in ordinary logs, error text, plain command-line arguments, unrestricted environment variables, or persistent configuration. Android stops using the old token after disconnect/auth failure, enters `Reconnecting`, and reconnects only after confirming receipt of a fresh GUI-generated token (delivery confirmation is required; `adb push` success alone is not proof). Use the safe bootstrap design in `docs/ARCHITECTURE.md` §6.3 (inherited pipe/restricted IPC for GUI→Host; app-private channel for GUI→Android) and verify it on the target device.
- Do not treat ADB authorization as application-level authentication: any process on the Mac or network-capable app on the phone can reach the forwarded loopback port once ADB is authorized.
- USB token authentication is not Wi-Fi security. Wi-Fi requires independent pairing, key exchange, encryption/integrity, and session expiration (M6/V1.5).
- Validate incoming message lengths (reject > 16 MiB before allocation), types, field ranges, trailing bytes, protocol versions, and handshake/message order; reject malformed messages and clean up the connection.
- Provide minimal `ERROR` feedback for protocol/auth/decoder/encoder/capture/display failures; no silent black screen.
- Avoid exposing unrestricted control ports; Host binds loopback (`127.0.0.1`) only in V1.
- Keep diagnostic logs free of sensitive screen content and tokens.

---

## 11. Current Development Priority

Follow DEVELOPMENT_PLAN.md strictly.

Current baseline (Git `main` `355a32c`, status verified 2026-12-31): M0-001/M0-003 are done; **M0-002 is waived/exempt** by the project owner and no longer blocks development. M5-007 source implementation is complete across all three ends (v3 AUTH/ERROR codecs and strict validation, Host `AuthGate` with pre-auth side-effect isolation and post-auth message-ordering state machine, GUI CSPRNG/stdin/ACK/status state machine, Android token file/AUTH-first handshake/retry-exhausted notice plus RESIZE/TOUCH stream gating, and audit E.2 strict inbound `parseHostMessage`/strict framing on every Android inbound message); automated tests pass (Host 106/106, GUI 138/138, Android 104/104, 348 total). **M5-007D physical-device acceptance was executed on OPD2413 on 2026-12-31**: scenarios C/D/E (Android side)/F (Android side)/G, T-01/T-06/T-13/T-14/T-15/T-18/T-21/T-24 (Android side), O1–O11/T-16 vectors (13/13), token-leak scan and E.1 cursor/touch/rotation hardware checks passed after fixing 4 blocking defects in `f5a934d` (peer-RST SIGPIPE crash; O3/O4/O8 ordering enforcement). The idle-GUI `adb kill-server` interference observed in the first round is fixed in `420fccd` (background polling never restarts the shared adb server; explicit refresh restarts only when no Host listens on 27183 and no forward/reverse tunnel exists; 11 new GUI tests). Audit E.2 is fixed in `355a32c`: P1-5/P3-2 (cursor `forceSend()` on phone keyframe request; PopupWindow `dismiss()` when cursor hidden and `showAtLocation` when visible; OPD2413-verified), P2-1 (virtual display `refreshRate` follows negotiated fps, 60 Hz fallback with log; 60/90/120 Hz verified end-to-end on OPD2413; automatic bitrate formula/limit deliberately unchanged pending full-motion throughput measurement), P2-6 (all Android inbound messages, first and steady state, go through strict `parseHostMessage` plus strict framing), P3-3 (round-half-up normalization vectors on both ends; `InputInjector.displayPoint` pure helper), P2-3 (8 ms `MoveCoalescer` keeping the latest MOVE with trailing flush before UP/CANCEL/pointer switch; short-swipe endpoint verified). Still unexecuted on device: T-12/T-23/T-24 GUI-interactive side (covered only by GUI unit tests) and 10-minute stability/full-motion 60/90/120 FPS throughput runs; V1 authentication must not be claimed as release-accepted until M5-010 consolidates these. E.2 device runs also observed two pre-existing behaviors left unchanged: Android `HELLO.maxFps` uses instantaneous `display.refreshRate` (120 at first connect, 60 at idle, so GUI 90/120 usually negotiates 60), and the 1.5 s layout-change mute window can swallow a session's first gesture. The cursor/input/FPS architecture audit (`docs/architecture/CURSOR_INPUT_FPS_AUDIT.md`) is complete; P0-1, P1-1, P1-2, P1-4 and P1-6 are fixed in source (including CURSOR/TOUCH/CONFIG bounds unification from P1-3) and hardware-verified for E.1 during M5-007D, E.2 items are fixed and verified as above, and P2-2/P2-4/P2-5 remain open as protocol/behaviour extensions needing explicit decisions. Remaining V1 hardening tasks are M5-009 (codec fallback/feedback), M5-008 (session state/recovery/Android status UI), M5-010 (V1 baseline acceptance), plus optional residual M5-007D GUI-interactive confirmation and E.2 follow-up decisions; do not start them automatically. Wi-Fi / Transport abstraction / `QUALITY` remain M6/V1.5; stylus and advanced features remain M7/V2+. Dated review/audit documents (ADR-0001, M0-003 review, gap report, reference analysis, M5-007A design freeze, cursor/input/FPS audit) retain their historical baselines and are not retroactively rewritten.

Historical implementation order:

1. Source code research and validation
2. Virtual display POC
3. Screen capture
4. Hardware video encoding
5. USB transport
6. Android hardware decoding
7. Touch interaction
8. Stability and recovery
9. Product UI
10. Wi-Fi support
11. Advanced input features

Do not start Wi-Fi, S Pen, multi-device, or advanced UI development before the USB display pipeline is stable.

---

## 12. Required Task Report

At the end of each task, use this format:

### Task
Task identifier and objective.

### Changes
Files created, modified, or deleted.

### Implementation
Technical approach and important decisions.

### Verification
Actual build and test commands and results.

### Limitations
Known issues and unverified assumptions.

### Acceptance
Completed acceptance criteria.

### Next Step
The next task, without executing it automatically.

---

## 13. Final Principle

JAndMac is intended to be a stable, maintainable, low-latency native display solution.

Do not optimize for the number of generated files or the amount of code.

Optimize for a working, testable, and reliable implementation.

When uncertain, inspect first, verify second, implement third.

The user makes final technical decisions and performs physical-device acceptance testing.