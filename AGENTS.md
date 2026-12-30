# AGENTS.md

# JAndMac — AI Development Instructions

## 1. Project Overview

JAndMac is a native macOS + Android application that turns an Android phone or tablet into a real extended display for macOS.

The project uses a virtual display on macOS and streams its rendered content to an Android device over USB or Wi-Fi.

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
- Minimum target: macOS 14 Sonoma
- Build system: Swift Package Manager
- Application UI: SwiftUI or AppKit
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
- Minimum Android version: Android 12, subject to device validation
- Build system: Gradle
- UI: Native Android
- Video decoding: MediaCodec
- Video rendering: SurfaceView
- Input capture: MotionEvent
- Connection: TCP sockets
- USB transport: ADB Reverse

Avoid Flutter, React Native, and unnecessary cross-platform frameworks.

### Communication

- Initial transport: USB + ADB Reverse
- Future transport: Wi-Fi
- Initial video codecs: HEVC and H.264
- Protocol: JAndMac Protocol
- Control messages: TCP
- Video transport: TCP in the initial implementation

Do not introduce UDP until a measured performance requirement justifies it.

---

## 4. Repository Structure

Maintain the following target structure:

```text
JAndMac/
├── AGENTS.md
├── SPEC.md
├── DEVELOPMENT_PLAN.md
├── README.md
├── CHANGELOG.md
├── LICENSE
│
├── docs/
│   ├── ARCHITECTURE.md
│   ├── PROTOCOL.md
│   ├── BUILDING.md
│   ├── INSTALLATION.md
│   ├── TROUBLESHOOTING.md
│   └── PERFORMANCE.md
│
├── host-macos/
│   ├── Package.swift
│   ├── Sources/
│   │   └── JAndMac/
│   ├── Tests/
│   └── Resources/
│
├── client-android/
│   ├── settings.gradle.kts
│   ├── build.gradle.kts
│   └── app/
│
├── protocol/
│   ├── PROTOCOL.md
│   └── test-vectors/
│
├── scripts/
│   ├── build.sh
│   ├── install.sh
│   ├── run.sh
│   ├── stop.sh
│   ├── doctor.sh
│   └── package.sh
│
└── assets/
    ├── icons/
    └── screenshots/
```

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

Never allow an indefinitely growing video queue.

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
- Update docs/PROTOCOL.md for protocol changes.
- Update CHANGELOG.md for user-visible changes.

Do not silently change protocol compatibility.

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
- Authenticate future Wi-Fi connections.
- Validate incoming message lengths.
- Validate message types and protocol versions.
- Reject malformed messages.
- Avoid exposing unrestricted control ports.
- Keep diagnostic logs free of sensitive screen content.

USB mode should only accept connections associated with the authorized ADB session.

---

## 11. Current Development Priority

Follow DEVELOPMENT_PLAN.md strictly.

Current implementation order:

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