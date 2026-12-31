import ApplicationServices
import CoreGraphics
import Foundation

/// Turns phone touches into mouse events on the virtual display.
///   tap → left click · double tap → double click · drag → left drag
///   long press (≥500 ms, little movement) → right click · two-finger move → scroll
final class InputInjector {
    enum State: Equatable { case idle, pending, dragging, scrolling, done }
    private static let queueKey = DispatchSpecificKey<Void>()
    private let queue = DispatchQueue(label: "jandmac.input")
    private var state = State.idle
    private var downPoint = CGPoint.zero, lastPoint = CGPoint.zero
    /// Buttons whose MouseDown was posted without a matching MouseUp yet. Maintained by `post`
    /// so cleanup follows the actual button lifecycle instead of guessing from `state`.
    private var pressedButtons: Set<CGMouseButton> = []
    private var longPressToken = 0
    private var lastTapTime = DispatchTime(uptimeNanoseconds: 0), lastTapPoint = CGPoint.zero
    private var clickCount = 1
    private var lastCount = 1 // the phone sends the fingers' midpoint, which jumps when a finger lands/lifts
    private var scrollRemainder = (x: 0.0, y: 0.0) // keeps sub-pixel finger movement
    /// Latest static mute generation whose gesture cleanup fully released all held buttons on `queue`.
    /// A generation with a failed MouseUp stays unmarked so a later TOUCH retries cleanup.
    private var cleanedMuteGeneration: UInt64 = 0
    /// Stream/display generation shared with `Session`. Published synchronously on `Session.queue`
    /// at stream start/stop and guarded by `streamGenerationLock`, so a bump is visible to TOUCH
    /// blocks already queued on `queue` (a FIFO `queue.async` bump could not overtake them).
    private let streamGenerationLock = NSLock()
    private var streamGeneration: UInt64 = 0
    private let longPressDelayMs: Int
    private let postEvent: (CGEventType, CGPoint, CGMouseButton, Int) -> Bool

    // Touch injection is briefly muted after the display layout changes: while the user is
    // arranging the preview in the GUI, a palm resting on the tablet reads as a touch and would
    // yank the Mac pointer onto the extension screen right after the drag ends.
    private static let suppressionLock = NSLock()
    private static var suppressionDeadline: DispatchTime = .now()
    /// Bumped together with `suppressionDeadline` on every layout-change mute. TOUCH captured
    /// before a mute begins carries the old generation and is dropped on the injector queue even
    /// if it executes after the mute's cleanup.
    private static var muteGeneration: UInt64 = 0

    /// Called from the display-reconfiguration callback (any thread), via `Session`.
    static func muteAfterLayoutChange() {
        suppressionLock.lock()
        suppressionDeadline = DispatchTime.now() + .milliseconds(1500)
        muteGeneration &+= 1
        suppressionLock.unlock()
    }

    /// Must be called with `suppressionLock` held.
    private static var currentMuteStateLocked: (muted: Bool, generation: UInt64) {
        (DispatchTime.now() < suppressionDeadline, muteGeneration)
    }

    private static var currentMuteState: (muted: Bool, generation: UInt64) {
        suppressionLock.lock()
        defer { suppressionLock.unlock() }
        return currentMuteStateLocked
    }

    /// Returns nil when Accessibility isn't granted (the host then runs view-only).
    /// Extra parameters have production defaults and exist only for deterministic unit tests.
    init?(longPressDelayMs: Int = Config.longPressMs,
          isTrusted: @escaping () -> Bool = InputInjector.defaultIsTrusted,
          postEvent: @escaping (CGEventType, CGPoint, CGMouseButton, Int) -> Bool = InputInjector.postCGEvent) {
        guard isTrusted() else {
            Log.info("Accessibility not granted: touch input disabled (view-only). Grant it to JAndMac Host and restart.")
            return nil
        }
        self.longPressDelayMs = longPressDelayMs
        self.postEvent = postEvent
        queue.setSpecific(key: Self.queueKey, value: ())
        Log.info("touch input enabled")
    }

    private static func defaultIsTrusted() -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    private static func postCGEvent(_ type: CGEventType, _ p: CGPoint, _ button: CGMouseButton, _ clicks: Int) -> Bool {
        guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button) else {
            return false
        }
        e.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
        e.post(tap: .cghidEventTap)
        return true
    }

    func handle(_ t: Touch, displayID: CGDirectDisplayID, isActive: (() -> Bool)? = nil) {
        handle(t, bounds: CGDisplayBounds(displayID), streamGeneration: nil, isActive: isActive)
    }

    /// Converts normalized TOUCH coordinates using the exact `bounds` snapshot shared by
    /// CURSOR/CONFIG (P1-3/P1-4). `streamGeneration` is checked again on the injector queue so
    /// an event queued before a RESIZE cannot execute against the new display mode.
    func handle(_ t: Touch, bounds: CGRect, streamGeneration expectedGeneration: UInt64? = nil,
                isActive: (() -> Bool)? = nil) {
        let mute = Self.currentMuteState
        guard !mute.muted else { return }
        let p = Self.displayPoint(x: t.x, y: t.y, bounds: bounds)
        enqueue(t, p, muteGeneration: mute.generation,
                streamGeneration: expectedGeneration, isActive: isActive)
    }

    /// Inverse of the 16-bit normalization used by the phone for TOUCH (0...65535 across bounds).
    /// Kept as a pure function so both directions share one definition and vector tests (P3-3).
    static func displayPoint(x: Int, y: Int, bounds: CGRect) -> CGPoint {
        CGPoint(x: bounds.minX + Double(x) / 65535 * bounds.width,
                y: bounds.minY + Double(y) / 65535 * bounds.height)
    }

    /// Synchronously publishes the active stream/display generation. Any TOUCH already queued
    /// with an older generation is dropped when it runs, even though it was enqueued before this
    /// call (the check reads the live value under `streamGenerationLock`).
    func syncStreamGeneration(_ generation: UInt64) {
        streamGenerationLock.lock()
        streamGeneration = generation
        streamGenerationLock.unlock()
    }

    /// Invalidates all TOUCH events queued for the current stream generation.
    func bumpStreamGeneration() {
        streamGenerationLock.lock()
        streamGeneration &+= 1
        streamGenerationLock.unlock()
    }

    var currentStreamGeneration: UInt64 {
        streamGenerationLock.lock(); defer { streamGenerationLock.unlock() }
        return streamGeneration
    }

    private func enqueue(_ t: Touch, _ p: CGPoint, muteGeneration enqueuedGeneration: UInt64,
                         streamGeneration expectedGeneration: UInt64? = nil,
                         isActive: (() -> Bool)? = nil) {
        queue.async { [self] in
            // Re-check on the injector queue: a TOUCH read before disconnect but scheduled
            // after it must not pollute a newer connection.
            guard isActive?() ?? true else { return }
            if let expectedGeneration, expectedGeneration != currentStreamGeneration { return }
#if DEBUG
            Self.onQueueBeforeMuteCheckForTest?()
#endif
            // Linearization boundary with `muteAfterLayoutChange()`: holding `suppressionLock`
            // across the generation check, boundary cleanup and `process` makes them atomic
            // relative to the mute state update. A TOUCH either completes entirely before the
            // mute begins (and thus before the mute's cleanup), or sees the new generation and
            // is dropped; no old TOUCH can call `process` after mute starts.
            Self.suppressionLock.lock()
            defer { Self.suppressionLock.unlock() }
            let mute = Self.currentMuteStateLocked
            guard mute.generation == enqueuedGeneration, !mute.muted else { return }
            // Terminate any gesture from the previous generation at the mute boundary on this
            // queue, even if the layout callback's `cancelAll()` has not reached it yet.
            // A generation stays unmarked while a MouseUp fails, so the next TOUCH retries it.
            if cleanedMuteGeneration != mute.generation {
                cancelAllOnQueue(muteGeneration: mute.generation)
                // Cleanup reset the gesture state; if a button is still held, its MouseUp failed.
                // Reject this TOUCH instead of starting a new gesture on top of a held button.
                guard pressedButtons.isEmpty else { return }
            }
#if DEBUG
            Self.onQueueBeforeProcessForTest?()
#endif
            process(action: t.action, count: t.pointerCount, p)
        }
    }

    /// Releases every held mouse button and clears all gesture state on `queue`.
    /// Idempotent: once cleaned up, repeated calls post no additional events.
    func cancelAll() {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            // Never call `sync` from inside this queue.
            queue.async { [self] in cancelAllOnQueue() }
        } else {
            // Synchronous so lifecycle callers know the MouseUp has been posted on return.
            queue.sync { [self] in cancelAllOnQueue() }
        }
    }

    private func cancelAllOnQueue() {
        cancelAllOnQueue(muteGeneration: Self.currentMuteState.generation)
    }

    /// Used both by `cancelAll()` and by the `suppressionLock`-protected mute boundary.
    /// Must not acquire `suppressionLock` itself (the boundary caller already holds it).
    private func cancelAllOnQueue(muteGeneration generation: UInt64) {
        longPressToken += 1 // invalidates long-press callbacks scheduled before cleanup
        let point = lastPoint
        for button in pressedButtons.sorted(by: { $0.rawValue < $1.rawValue }) {
            let up: CGEventType
            switch button {
            case .left: up = .leftMouseUp
            case .right: up = .rightMouseUp
            case .center: up = .otherMouseUp
            @unknown default: up = .otherMouseUp
            }
            post(up, point, button: button)
        }
        // `post` removes each button only when its MouseUp was successfully posted, so a
        // failed release stays recorded for a later `cancelAll()` retry.
        state = .idle
        downPoint = .zero
        lastPoint = .zero
        lastCount = 1
        lastTapTime = DispatchTime(uptimeNanoseconds: 0)
        lastTapPoint = .zero
        clickCount = 1
        scrollRemainder = (0, 0)
        // Only mark this generation cleaned once every held button was actually released,
        // so a failed MouseUp keeps the generation retryable by the next TOUCH or cancelAll().
        if pressedButtons.isEmpty { cleanedMuteGeneration = generation }
    }

#if DEBUG
    /// Deterministic barriers for race tests, invoked on `queue`.
    static var onQueueBeforeMuteCheckForTest: (() -> Void)?
    /// Invoked while `suppressionLock` is held, after the generation check and before `process`.
    static var onQueueBeforeProcessForTest: (() -> Void)?

    struct Snapshot {
        let state: State
        let pressedButtons: Set<CGMouseButton>
        let longPressToken: Int
        let lastTapTime: DispatchTime
        let lastTapPoint: CGPoint
        let clickCount: Int
        let scrollRemainder: (x: Double, y: Double)
        let cleanedMuteGeneration: UInt64
    }

    /// Read-only observer used by unit tests (no side effects).
    var testSnapshot: Snapshot {
        queue.sync {
            Snapshot(state: state, pressedButtons: pressedButtons, longPressToken: longPressToken,
                     lastTapTime: lastTapTime, lastTapPoint: lastTapPoint, clickCount: clickCount,
                     scrollRemainder: scrollRemainder, cleanedMuteGeneration: cleanedMuteGeneration)
        }
    }

    /// Test hook: inject a touch with an explicit global point (independent of display bounds).
    func handleForTest(_ t: Touch, point: CGPoint, isActive: (() -> Bool)? = nil) {
        let mute = Self.currentMuteState
        guard !mute.muted else { return }
        enqueue(t, point, muteGeneration: mute.generation, isActive: isActive)
    }

    /// Test hook: enqueue a TOUCH as if `handle` had captured `muteGeneration` just before a
    /// layout-change mute began (bypasses the entry check to test queue-level isolation).
    func enqueueForTest(_ t: Touch, point: CGPoint, muteGeneration: UInt64,
                        streamGeneration: UInt64? = nil, isActive: (() -> Bool)? = nil) {
        enqueue(t, point, muteGeneration: muteGeneration,
                streamGeneration: streamGeneration, isActive: isActive)
    }

    static func muteGenerationForTest() -> UInt64 {
        suppressionLock.lock(); defer { suppressionLock.unlock() }
        return muteGeneration
    }

    /// Test hook: clear the process-wide layout-change mute window so unit tests are isolated
    /// from display reconfiguration notifications during the test run.
    static func clearMuteForTest() {
        suppressionLock.lock()
        suppressionDeadline = .now()
        suppressionLock.unlock()
    }
#endif

    private func process(action: Int, count: Int, _ p: CGPoint) {
        switch action {
        case 0: // down
            state = .pending
            downPoint = p
            lastPoint = p
            lastCount = count
            post(.mouseMoved, p)
            longPressToken += 1
            let token = longPressToken
            queue.asyncAfter(deadline: .now() + .milliseconds(longPressDelayMs)) { [self] in
                guard token == longPressToken, state == .pending else { return }
                state = .done // right click; ignore the rest of this touch
                post(.rightMouseDown, downPoint, button: .right)
                post(.rightMouseUp, downPoint, button: .right)
            }
        case 1: // move (also sent when a second finger lands or lifts)
            if count >= 2 && (state == .pending || state == .scrolling) {
                if state == .scrolling && count == lastCount { scroll(dx: p.x - lastPoint.x, dy: p.y - lastPoint.y) }
                state = .scrolling
            } else if state == .scrolling {
                // a finger lifted mid-scroll: keep scrolling state until all fingers are up
            } else if state == .pending && distance(p, downPoint) > Config.tapSlopPoints {
                state = .dragging
                post(.leftMouseDown, downPoint)
                post(.leftMouseDragged, p)
            } else if state == .dragging {
                post(.leftMouseDragged, p)
            }
            lastPoint = p
            lastCount = count
        case 2: // up
            if state == .pending { tap(downPoint) }
            if state == .dragging { post(.leftMouseUp, p) }
            state = .idle
            longPressToken += 1
        default: // cancel
            if state == .dragging { post(.leftMouseUp, lastPoint) }
            state = .idle
            longPressToken += 1
        }
    }

    private func tap(_ p: CGPoint) {
        let now = DispatchTime.now()
        let quick = now.uptimeNanoseconds - lastTapTime.uptimeNanoseconds < UInt64(Config.doubleTapMs) * 1_000_000
        clickCount = quick && distance(p, lastTapPoint) < Config.tapSlopPoints * 2 ? clickCount + 1 : 1
        lastTapTime = now
        lastTapPoint = p
        post(.leftMouseDown, p, clicks: clickCount)
        post(.leftMouseUp, p, clicks: clickCount)
    }

    private func scroll(dx: Double, dy: Double) {
        // Content follows the finger (like scrolling on the phone itself).
        let x = dx * Config.scrollGain + scrollRemainder.x, y = dy * Config.scrollGain + scrollRemainder.y
        let ix = x.rounded(.towardZero), iy = y.rounded(.towardZero)
        scrollRemainder = (x - ix, y - iy)
        guard ix != 0 || iy != 0,
              let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                              wheel1: Int32(iy), wheel2: Int32(ix), wheel3: 0) else { return }
        e.location = lastPoint
        e.post(tap: .cghidEventTap)
    }

    private func post(_ type: CGEventType, _ p: CGPoint, button: CGMouseButton = .left, clicks: Int = 1) {
        guard postEvent(type, p, button, clicks) else { return }
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: pressedButtons.insert(button)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: pressedButtons.remove(button)
        default: break
        }
    }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(a.x - b.x, a.y - b.y) }
}
