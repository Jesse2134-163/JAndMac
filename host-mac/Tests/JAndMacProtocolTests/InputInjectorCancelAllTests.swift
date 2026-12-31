import CoreGraphics
import Foundation
import XCTest
@testable import jandmac

/// P0-1: releases held mouse buttons and clears cross-session gesture state when the
/// connection lifecycle ends (disconnect, read timeout, RESIZE stopStream, shutdown).
final class InputInjectorCancelAllTests: XCTestCase {
    private struct Event: Equatable {
        let type: CGEventType
        let button: CGMouseButton
        let clicks: Int
    }

    private final class Sink {
        private let lock = NSLock()
        private var storage: [Event] = []
        func record(_ type: CGEventType, _ p: CGPoint, _ button: CGMouseButton, _ clicks: Int) -> Bool {
            lock.lock()
            storage.append(Event(type: type, button: button, clicks: clicks))
            lock.unlock()
            return true
        }
        var events: [Event] { lock.lock(); defer { lock.unlock() }; return storage }
        func count(_ type: CGEventType) -> Int { events.filter { $0.type == type }.count }
        func clear() { lock.lock(); storage.removeAll(); lock.unlock() }
    }

    private final class Collector {
        private let lock = NSLock()
        private var storage: [String] = []
        func append(_ line: String) { lock.lock(); storage.append(line); lock.unlock() }
        var lines: [String] { lock.lock(); defer { lock.unlock() }; return storage }
    }

    /// Deterministic failure gate: the first `failCount` left MouseUps fail, later events succeed.
    private final class UpFailureGate {
        private let lock = NSLock()
        private var remainingFailures: Int
        private var downs = 0
        init(failCount: Int = 1) { remainingFailures = failCount }
        func shouldFail(_ type: CGEventType) -> Bool {
            lock.lock(); defer { lock.unlock() }
            if type == .leftMouseDown { downs += 1 }
            if type == .leftMouseUp && remainingFailures > 0 {
                remainingFailures -= 1
                return true
            }
            return false
        }
        var downCount: Int { lock.lock(); defer { lock.unlock() }; return downs }
    }

    /// Pauses the first left MouseUp on the injector queue so a test can enqueue a TOUCH
    /// behind an in-progress `cancelAll()` without sleeps or races.
    private final class PauseUpGate {
        private let lock = NSLock()
        private var armed = true
        let entered = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)

        func check(_ type: CGEventType) {
            lock.lock()
            let shouldWait = armed && type == .leftMouseUp
            if shouldWait { armed = false }
            lock.unlock()
            if shouldWait {
                entered.signal()
                _ = proceed.wait(timeout: .now() + 2)
            }
        }
    }

    private let p0 = CGPoint(x: 100, y: 100)
    private let p1 = CGPoint(x: 160, y: 100) // > Config.tapSlopPoints from p0
    private let longPressDelayMs = 80

    override func setUp() {
        super.setUp()
        InputInjector.clearMuteForTest()
    }

    override func tearDown() {
        InputInjector.onQueueBeforeMuteCheckForTest = nil
        InputInjector.onQueueBeforeProcessForTest = nil
        InputInjector.clearMuteForTest()
        super.tearDown()
    }

    private func makeInjector() -> (InputInjector, Sink) {
        let sink = Sink()
        guard let injector = InputInjector(longPressDelayMs: longPressDelayMs,
                                           isTrusted: { true },
                                           postEvent: sink.record) else {
            XCTFail("test injector must initialize with injected trust/sink")
            fatalError("unreachable")
        }
        return (injector, sink)
    }

    private func makeSession(statusLog: ((String) -> Void)? = nil) -> Session {
        var config = Config()
        config.input = false // inject a test injector explicitly; skip the AX prompt
        return Session(config: config, statusLog: statusLog)
    }

    private func touch(_ action: Int, _ p: CGPoint, count: Int = 1) -> Touch {
        Touch(action: action, pointerId: 0, pointerCount: count, x: 0, y: 0)
    }

    /// `handleForTest` uses `point` directly; `testSnapshot` drains the serial queue so each
    /// injected touch has been fully processed before the test continues.
    private func send(_ injector: InputInjector, _ action: Int, _ p: CGPoint, count: Int = 1,
                      isActive: (() -> Bool)? = nil) {
        injector.handleForTest(touch(action, p, count: count), point: p, isActive: isActive)
        _ = injector.testSnapshot
    }

    private func waitLongPressWindow() {
        let exp = expectation(description: "long press timer window")
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(longPressDelayMs * 3)) { exp.fulfill() }
        wait(for: [exp], timeout: 2)
    }

    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 2) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            usleep(2_000)
        }
        XCTFail("condition not met within \(timeout)s")
    }

    private func startDrag(_ injector: InputInjector) {
        send(injector, 0, p0)
        send(injector, 1, p1)
        XCTAssertEqual(injector.testSnapshot.state, .dragging)
        XCTAssertEqual(injector.testSnapshot.pressedButtons, [.left])
    }

    // MARK: - Required scenarios

    func testCancelAllFromIdlePostsNothingAndKeepsIdle() {
        let (inj, sink) = makeInjector()
        inj.cancelAll()
        XCTAssertTrue(sink.events.isEmpty)
        let s = inj.testSnapshot
        XCTAssertEqual(s.state, .idle)
        XCTAssertTrue(s.pressedButtons.isEmpty)
        // Injector remains usable afterwards.
        send(inj, 0, p0)
        waitLongPressWindow()
        XCTAssertEqual(sink.count(.rightMouseDown), 1)
        XCTAssertEqual(sink.count(.rightMouseUp), 1)
        XCTAssertTrue(inj.testSnapshot.pressedButtons.isEmpty)
    }

    func testCancelAllFromPendingInvalidatesLongPressAndPostsNoRightClick() {
        let (inj, sink) = makeInjector()
        send(inj, 0, p0)
        XCTAssertEqual(inj.testSnapshot.state, .pending)
        XCTAssertEqual(sink.events.map(\.type), [.mouseMoved])
        let tokenBefore = inj.testSnapshot.longPressToken
        inj.cancelAll()
        let s = inj.testSnapshot
        XCTAssertEqual(s.state, .idle)
        XCTAssertTrue(s.pressedButtons.isEmpty)
        XCTAssertGreaterThan(s.longPressToken, tokenBefore)
        waitLongPressWindow()
        XCTAssertEqual(sink.count(.rightMouseDown), 0)
        XCTAssertEqual(sink.count(.rightMouseUp), 0)
        XCTAssertEqual(sink.count(.leftMouseUp), 0)
    }

    func testCancelAllFromDraggingPostsOneLeftMouseUpAndResetsIdle() {
        let (inj, sink) = makeInjector()
        startDrag(inj)
        XCTAssertEqual(sink.count(.leftMouseDown), 1)
        sink.clear()
        inj.cancelAll()
        XCTAssertEqual(sink.events.map(\.type), [.leftMouseUp])
        XCTAssertEqual(sink.events.first?.button, .left)
        let s = inj.testSnapshot
        XCTAssertEqual(s.state, .idle)
        XCTAssertTrue(s.pressedButtons.isEmpty)
    }

    func testRepeatedCancelAllPostsOnlyOneMouseUp() {
        let (inj, sink) = makeInjector()
        startDrag(inj)
        sink.clear()
        inj.cancelAll()
        inj.cancelAll()
        inj.cancelAll()
        XCTAssertEqual(sink.count(.leftMouseUp), 1)
        XCTAssertEqual(inj.testSnapshot.state, .idle)
        XCTAssertTrue(inj.testSnapshot.pressedButtons.isEmpty)
    }

    func testCancelAllRetriesMouseUpAfterPostFailure() {
        let sink = Sink()
        let gate = UpFailureGate()
        let inj = InputInjector(longPressDelayMs: longPressDelayMs, isTrusted: { true }) { type, p, button, clicks in
            guard !gate.shouldFail(type) else { return false }
            return sink.record(type, p, button, clicks)
        }!
        startDrag(inj)
        XCTAssertEqual(gate.downCount, 1)
        sink.clear()

        // First cleanup: MouseDown succeeded, MouseUp failed -> state is reset but left stays held.
        inj.cancelAll()
        let first = inj.testSnapshot
        XCTAssertEqual(first.state, .idle)
        XCTAssertEqual(first.pressedButtons, [.left])
        XCTAssertEqual(first.lastTapTime, DispatchTime(uptimeNanoseconds: 0))
        XCTAssertEqual(first.lastTapPoint, .zero)
        XCTAssertEqual(first.clickCount, 1)
        XCTAssertEqual(first.scrollRemainder.x, 0.0)
        XCTAssertEqual(first.scrollRemainder.y, 0.0)
        XCTAssertTrue(sink.events.isEmpty)

        // Second cleanup: MouseUp succeeds and the button is removed by `post`.
        inj.cancelAll()
        XCTAssertEqual(inj.testSnapshot.state, .idle)
        XCTAssertTrue(inj.testSnapshot.pressedButtons.isEmpty)
        XCTAssertEqual(sink.events.map(\.type), [.leftMouseUp])
        XCTAssertEqual(gate.downCount, 1) // no duplicate MouseDown
        XCTAssertEqual(sink.count(.leftMouseDown), 0)
        XCTAssertEqual(sink.count(.rightMouseDown), 0)
        XCTAssertEqual(sink.count(.rightMouseUp), 0)
        XCTAssertEqual(sink.count(.otherMouseUp), 0)
    }

    func testOldLongPressCallbackAfterCancelAllDoesNotFireRightClick() {
        let (inj, sink) = makeInjector()
        send(inj, 0, p0) // schedules a long-press callback for this generation
        inj.cancelAll()  // invalidates it before the deadline
        let tokenAfterCleanup = inj.testSnapshot.longPressToken
        // A new tap starts immediately; the stale callback must not disturb its state.
        send(inj, 0, p1)
        send(inj, 2, p1)
        XCTAssertEqual(inj.testSnapshot.state, .idle)
        waitLongPressWindow()
        // The new DOWN and UP each bumped the token once; the stale callback did not.
        XCTAssertEqual(inj.testSnapshot.longPressToken, tokenAfterCleanup + 2)
        XCTAssertEqual(sink.count(.rightMouseDown), 0)
        XCTAssertEqual(sink.count(.rightMouseUp), 0)
        XCTAssertEqual(sink.count(.leftMouseDown), 1)
        XCTAssertEqual(sink.count(.leftMouseUp), 1)
    }

    func testNewGestureWorksAfterCancelAll() {
        let (inj, sink) = makeInjector()
        startDrag(inj)
        inj.cancelAll()
        sink.clear()
        send(inj, 0, p0)
        send(inj, 1, p1)
        send(inj, 2, p1)
        XCTAssertEqual(sink.events.map(\.type), [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp])
        XCTAssertEqual(inj.testSnapshot.state, .idle)
        XCTAssertTrue(inj.testSnapshot.pressedButtons.isEmpty)
    }

    func testCompletedTapStateClearedOnDisconnect() {
        let (inj, sink) = makeInjector()
        send(inj, 0, p0)
        send(inj, 2, p0)
        XCTAssertEqual(sink.events.first(where: { $0.type == .leftMouseDown })?.clicks, 1)
        sink.clear()
        inj.cancelAll()
        let s = inj.testSnapshot
        XCTAssertEqual(s.lastTapTime, DispatchTime(uptimeNanoseconds: 0))
        XCTAssertEqual(s.lastTapPoint, .zero)
        XCTAssertEqual(s.clickCount, 1)
        XCTAssertTrue(s.pressedButtons.isEmpty)
        // A quick second tap immediately after cleanup must stay a single click (not a double click).
        send(inj, 0, p0)
        send(inj, 2, p0)
        XCTAssertEqual(sink.events.first(where: { $0.type == .leftMouseDown })?.clicks, 1)
    }

    func testScrollRemainderClearedOnDisconnect() {
        let (inj, _) = makeInjector()
        send(inj, 0, p0, count: 1)
        send(inj, 1, p0, count: 2)
        XCTAssertEqual(inj.testSnapshot.state, .scrolling)
        send(inj, 1, CGPoint(x: 100.6, y: 100.0), count: 2)
        XCTAssertEqual(inj.testSnapshot.scrollRemainder.x, 0.6, accuracy: 1e-9)
        inj.cancelAll()
        let s = inj.testSnapshot
        XCTAssertEqual(s.state, .idle)
        XCTAssertEqual(s.scrollRemainder.x, 0.0)
        XCTAssertEqual(s.scrollRemainder.y, 0.0)
        XCTAssertTrue(s.pressedButtons.isEmpty)
        // A new two-finger gesture can establish scrolling cleanly.
        send(inj, 0, p0, count: 1)
        send(inj, 1, p0, count: 2)
        XCTAssertEqual(inj.testSnapshot.state, .scrolling)
    }

    func testReconnectDoesNotInheritOldGestureStateAndDropsStaleTOUCH() {
        let (inj, sink) = makeInjector()
        // Connection A is mid-drag when the link drops.
        send(inj, 0, p0, isActive: { true })
        send(inj, 1, p1, isActive: { true })
        XCTAssertEqual(inj.testSnapshot.state, .dragging)
        inj.cancelAll()
        XCTAssertEqual(sink.count(.leftMouseUp), 1)
        sink.clear()

        // TOUCH from connection A that reached the injector queue after disconnect is dropped.
        send(inj, 0, p0, isActive: { false })
        send(inj, 1, p1, isActive: { false })
        XCTAssertTrue(sink.events.isEmpty)
        XCTAssertEqual(inj.testSnapshot.state, .idle)

        // Connection B starts from a clean slate.
        send(inj, 0, p0, isActive: { true })
        XCTAssertEqual(inj.testSnapshot.state, .pending)
        send(inj, 1, p1, isActive: { true })
        send(inj, 2, p1, isActive: { true })
        XCTAssertEqual(sink.events.map(\.type), [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp])
    }

    // MARK: - P1-1: layout-change mute cleanup

    func testLayoutMuteFromPendingInvalidatesLongPress() {
        let (inj, sink) = makeInjector()
        send(inj, 0, p0)
        XCTAssertEqual(inj.testSnapshot.state, .pending)
        let tokenBefore = inj.testSnapshot.longPressToken

        InputInjector.muteAfterLayoutChange()
        inj.cancelAll()
        XCTAssertEqual(inj.testSnapshot.state, .idle)
        XCTAssertGreaterThan(inj.testSnapshot.longPressToken, tokenBefore)
        waitLongPressWindow()
        XCTAssertEqual(sink.count(.rightMouseDown), 0)
        XCTAssertEqual(sink.count(.rightMouseUp), 0)
        XCTAssertEqual(sink.count(.leftMouseUp), 0)
    }

    func testLayoutMuteFromDraggingPostsOnePairedMouseUp() {
        let (inj, sink) = makeInjector()
        startDrag(inj)
        sink.clear()

        InputInjector.muteAfterLayoutChange()
        inj.cancelAll()
        XCTAssertEqual(sink.events.map(\.type), [.leftMouseUp])
        XCTAssertEqual(sink.events.first?.button, .left)
        XCTAssertEqual(inj.testSnapshot.state, .idle)
        XCTAssertTrue(inj.testSnapshot.pressedButtons.isEmpty)
    }

    func testLayoutMuteDropsDownMoveUpCancelAndAllowsNewGestureAfterMute() {
        let (inj, sink) = makeInjector()
        startDrag(inj)
        InputInjector.muteAfterLayoutChange()
        inj.cancelAll()
        sink.clear()

        for action in [0, 1, 2, 3] { send(inj, action, p1) }
        XCTAssertTrue(sink.events.isEmpty)
        XCTAssertEqual(inj.testSnapshot.state, .idle)
        XCTAssertTrue(inj.testSnapshot.pressedButtons.isEmpty)

        InputInjector.clearMuteForTest()
        send(inj, 0, p0)
        XCTAssertEqual(inj.testSnapshot.state, .pending)
        send(inj, 1, p1)
        send(inj, 2, p1)
        XCTAssertEqual(sink.events.map(\.type), [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp])
        XCTAssertEqual(inj.testSnapshot.state, .idle)
    }

    func testPreMuteEnqueuedTouchIsDroppedAfterCleanup() {
        let sink = Sink()
        let gate = PauseUpGate()
        let inj = InputInjector(longPressDelayMs: longPressDelayMs, isTrusted: { true }) { type, p, button, clicks in
            gate.check(type)
            return sink.record(type, p, button, clicks)
        }!
        startDrag(inj)
        let genBefore = InputInjector.muteGenerationForTest()
        sink.clear()

        DispatchQueue.global().async {
            InputInjector.muteAfterLayoutChange()
            inj.cancelAll()
        }
        // `cancelAll`'s MouseUp is paused on the injector queue; enqueue a DOWN that captured the
        // pre-mute generation behind it. It must be dropped once cleanup finishes.
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 2), .success)
        inj.enqueueForTest(touch(0, p0), point: p0, muteGeneration: genBefore)
        gate.proceed.signal()

        _ = inj.testSnapshot // barrier: cleanup and the stale TOUCH have both executed
        XCTAssertEqual(sink.events.map(\.type), [.leftMouseUp])
        XCTAssertEqual(inj.testSnapshot.state, .idle)
        XCTAssertTrue(inj.testSnapshot.pressedButtons.isEmpty)
        InputInjector.clearMuteForTest()
    }

    func testRepeatedLayoutMutePostsOnlyOneMouseUp() {
        let (inj, sink) = makeInjector()
        startDrag(inj)
        sink.clear()

        for _ in 0..<3 {
            InputInjector.muteAfterLayoutChange()
            inj.cancelAll()
        }
        XCTAssertEqual(sink.count(.leftMouseUp), 1)
        XCTAssertEqual(inj.testSnapshot.state, .idle)
        XCTAssertTrue(inj.testSnapshot.pressedButtons.isEmpty)
    }

    func testLayoutMuteMouseUpFailureRetainsButtonForRetry() {
        let sink = Sink()
        let gate = UpFailureGate()
        let inj = InputInjector(longPressDelayMs: longPressDelayMs, isTrusted: { true }) { type, p, button, clicks in
            guard !gate.shouldFail(type) else { return false }
            return sink.record(type, p, button, clicks)
        }!
        startDrag(inj)
        sink.clear()

        InputInjector.muteAfterLayoutChange()
        inj.cancelAll()
        XCTAssertEqual(inj.testSnapshot.state, .idle)
        XCTAssertEqual(inj.testSnapshot.pressedButtons, [.left])
        XCTAssertTrue(sink.events.isEmpty)

        InputInjector.muteAfterLayoutChange()
        inj.cancelAll()
        XCTAssertTrue(inj.testSnapshot.pressedButtons.isEmpty)
        XCTAssertEqual(sink.events.map(\.type), [.leftMouseUp])
        XCTAssertEqual(gate.downCount, 1)
    }

    /// A failed MouseUp during a layout mute must leave the generation unmarked so that a new
    /// TOUCH after the mute retries cleanup first and only then begins its gesture.
    func testLayoutMuteMouseUpFailureRetriesCleanupBeforeNewDown() {
        let sink = Sink()
        let gate = UpFailureGate()
        let inj = InputInjector(longPressDelayMs: longPressDelayMs, isTrusted: { true }) { type, p, button, clicks in
            guard !gate.shouldFail(type) else { return false }
            return sink.record(type, p, button, clicks)
        }!
        startDrag(inj) // 1. MouseDown succeeded; state == .dragging, pressedButtons == [.left]
        XCTAssertEqual(gate.downCount, 1)
        let genBefore = InputInjector.muteGenerationForTest()
        sink.clear()

        // 2-3. Layout mute starts and cleanup's first MouseUp injection fails.
        InputInjector.muteAfterLayoutChange()
        let mutedGeneration = InputInjector.muteGenerationForTest()
        XCTAssertEqual(mutedGeneration, genBefore + 1)
        inj.cancelAll()

        let failed = inj.testSnapshot
        XCTAssertEqual(failed.state, .idle)
        XCTAssertEqual(failed.pressedButtons, [.left]) // 4. held button retained
        XCTAssertNotEqual(failed.cleanedMuteGeneration, mutedGeneration) // 5. not marked cleaned
        XCTAssertTrue(sink.events.isEmpty)

        // 6. Simulate the 1500ms mute expiring without changing the generation.
        InputInjector.clearMuteForTest()

        // 7-9. New DOWN retries cleanup (2nd MouseUp succeeds) before `process` runs.
        send(inj, 0, p0)
        XCTAssertEqual(sink.events.map(\.type), [.leftMouseUp, .mouseMoved])
        XCTAssertEqual(sink.events.first?.button, .left)
        XCTAssertEqual(inj.testSnapshot.cleanedMuteGeneration, mutedGeneration)
        XCTAssertTrue(inj.testSnapshot.pressedButtons.isEmpty)
        XCTAssertEqual(inj.testSnapshot.state, .pending)
        XCTAssertEqual(gate.downCount, 1) // no duplicate MouseDown during retry

        // 10. Complete the new gesture: a single clean tap, no mixed state with the old drag.
        sink.clear()
        send(inj, 2, p0)
        XCTAssertEqual(sink.events.map(\.type), [.leftMouseDown, .leftMouseUp])
        XCTAssertEqual(sink.events.first?.clicks, 1)
        XCTAssertEqual(inj.testSnapshot.state, .idle)
        XCTAssertTrue(inj.testSnapshot.pressedButtons.isEmpty)
        XCTAssertEqual(gate.downCount, 2) // only the new tap's MouseDown
    }

    /// If the cleanup retry also fails, the new TOUCH must be rejected rather than running
    /// `process` on top of a still-held button; a later successful `cancelAll()` unblocks it.
    func testLayoutMuteMouseUpRetryFailureBlocksProcessUntilLaterCancelAll() {
        let sink = Sink()
        let gate = UpFailureGate(failCount: 2)
        let inj = InputInjector(longPressDelayMs: longPressDelayMs, isTrusted: { true }) { type, p, button, clicks in
            guard !gate.shouldFail(type) else { return false }
            return sink.record(type, p, button, clicks)
        }!
        startDrag(inj)
        sink.clear()

        InputInjector.muteAfterLayoutChange()
        let mutedGeneration = InputInjector.muteGenerationForTest()
        inj.cancelAll() // first MouseUp fails
        XCTAssertEqual(inj.testSnapshot.pressedButtons, [.left])
        XCTAssertNotEqual(inj.testSnapshot.cleanedMuteGeneration, mutedGeneration)

        InputInjector.clearMuteForTest()
        send(inj, 0, p0) // triggers the retry (2nd MouseUp fails) -> process must be rejected
        XCTAssertTrue(sink.events.isEmpty)
        XCTAssertEqual(inj.testSnapshot.state, .idle)
        XCTAssertEqual(inj.testSnapshot.pressedButtons, [.left])
        XCTAssertNotEqual(inj.testSnapshot.cleanedMuteGeneration, mutedGeneration)
        XCTAssertEqual(gate.downCount, 1)

        inj.cancelAll() // 3rd MouseUp succeeds and marks the generation cleaned
        XCTAssertEqual(sink.events.map(\.type), [.leftMouseUp])
        XCTAssertTrue(inj.testSnapshot.pressedButtons.isEmpty)
        XCTAssertEqual(inj.testSnapshot.cleanedMuteGeneration, mutedGeneration)
        sink.clear()

        send(inj, 0, p0)
        XCTAssertEqual(sink.events.map(\.type), [.mouseMoved])
        XCTAssertEqual(inj.testSnapshot.state, .pending)
        send(inj, 2, p0)
        XCTAssertEqual(sink.events.dropFirst().map(\.type), [.leftMouseDown, .leftMouseUp])
        XCTAssertEqual(inj.testSnapshot.state, .idle)
    }

    // MARK: - P1-1: mute / TOUCH linearization race

    /// Mute wins the lock boundary: a pre-mute TOUCH already sitting in the injector queue
    /// must not reach `process` once the new mute generation is installed.
    func testMuteWinsRacePreMuteTouchIsDroppedBeforeProcess() {
        let (inj, sink) = makeInjector()
        startDrag(inj)
        let oldGeneration = InputInjector.muteGenerationForTest()
        sink.clear()

        let pauseEntered = DispatchSemaphore(value: 0)
        let pauseProceed = DispatchSemaphore(value: 0)
        InputInjector.onQueueBeforeMuteCheckForTest = {
            pauseEntered.signal()
            _ = pauseProceed.wait(timeout: .now() + 2)
        }
        inj.enqueueForTest(touch(1, p1), point: p1, muteGeneration: oldGeneration)
        XCTAssertEqual(pauseEntered.wait(timeout: .now() + 2), .success) // TOUCH paused at the boundary

        // Mute can start while the TOUCH is paused before acquiring `suppressionLock`.
        InputInjector.muteAfterLayoutChange()
        let cleanupDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            inj.cancelAll()
            cleanupDone.signal()
        }
        pauseProceed.signal()
        XCTAssertEqual(cleanupDone.wait(timeout: .now() + 2), .success)
        InputInjector.onQueueBeforeMuteCheckForTest = nil

        // Only the cleanup's paired MouseUp; the stale MOVE never called `process`.
        XCTAssertEqual(sink.events.map(\.type), [.leftMouseUp])
        XCTAssertEqual(inj.testSnapshot.state, .idle)
        XCTAssertTrue(inj.testSnapshot.pressedButtons.isEmpty)

        InputInjector.clearMuteForTest()
        send(inj, 0, p0)
        send(inj, 1, p1)
        send(inj, 2, p1)
        XCTAssertEqual(sink.events.dropFirst().map(\.type),
                       [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp])
    }

    /// TOUCH wins the lock boundary: once its generation check passed, the mute cannot be
    /// installed until `process` finishes, so the TOUCH completes strictly before cleanup and
    /// no old TOUCH executes after mute begins.
    func testTouchWinsRaceCompletesBeforeMuteAndCleanup() {
        let (inj, sink) = makeInjector()
        startDrag(inj)
        let oldGeneration = InputInjector.muteGenerationForTest()
        sink.clear()

        let pauseEntered = DispatchSemaphore(value: 0)
        let pauseProceed = DispatchSemaphore(value: 0)
        InputInjector.onQueueBeforeProcessForTest = {
            pauseEntered.signal()
            _ = pauseProceed.wait(timeout: .now() + 2)
        }
        let movePoint = CGPoint(x: 170, y: 100)
        inj.enqueueForTest(touch(1, movePoint), point: movePoint, muteGeneration: oldGeneration)
        XCTAssertEqual(pauseEntered.wait(timeout: .now() + 2), .success) // check passed, `suppressionLock` held

        let muteDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            InputInjector.muteAfterLayoutChange()
            inj.cancelAll()
            muteDone.signal()
        }
        pauseProceed.signal()
        XCTAssertEqual(muteDone.wait(timeout: .now() + 2), .success)
        InputInjector.onQueueBeforeProcessForTest = nil

        // The old MOVE finished before the mute bump and cleanup; cleanup then closed the button.
        XCTAssertEqual(sink.events.map(\.type), [.leftMouseDragged, .leftMouseUp])
        XCTAssertEqual(inj.testSnapshot.state, .idle)
        XCTAssertTrue(inj.testSnapshot.pressedButtons.isEmpty)

        InputInjector.clearMuteForTest()
        send(inj, 0, p0)
        XCTAssertEqual(inj.testSnapshot.state, .pending)
        send(inj, 2, p0)
        XCTAssertEqual(inj.testSnapshot.state, .idle)
    }

    // MARK: - Session lifecycle integration

    func testSessionDisconnectCleansHeldMouseButton() {
        let collector = Collector()
        let session = makeSession { collector.append($0) }
        let (inj, sink) = makeInjector()
        defer { session.setInjectorForTest(nil); session.shutdown() }

        session.clientAuthenticated(connectionID: 11, tokenGeneration: 1)
        session.setInjectorForTest(inj) // queue barrier after AUTH
        startDrag(inj)
        sink.clear()

        session.clientDisconnected(connectionID: 11, tokenGeneration: 1)
        waitUntil { collector.lines.contains("SESSION_STOPPED gen=1 conn=11") }
        XCTAssertEqual(sink.events.map(\.type), [.leftMouseUp])
        XCTAssertEqual(inj.testSnapshot.state, .idle)
        XCTAssertTrue(inj.testSnapshot.pressedButtons.isEmpty)

        // Repeated stopStream cleanup has no side effect.
        session.stopStreamForTest()
        XCTAssertEqual(sink.count(.leftMouseUp), 1)
    }

    func testStopStreamForResizeReleasesMouseAndIsIdempotent() {
        let session = makeSession()
        let (inj, sink) = makeInjector()
        defer { session.setInjectorForTest(nil); session.shutdown() }

        session.clientAuthenticated(connectionID: 12, tokenGeneration: 1)
        session.setInjectorForTest(inj)
        startDrag(inj)
        sink.clear()

        // RESIZE calls stopStream() on session.queue; exercise that exact cleanup path.
        session.stopStreamForTest()
        XCTAssertEqual(sink.events.map(\.type), [.leftMouseUp])
        XCTAssertEqual(inj.testSnapshot.state, .idle)
        session.stopStreamForTest()
        XCTAssertEqual(sink.count(.leftMouseUp), 1)
    }

    func testSessionMuteAfterLayoutChangeCleansHeldButton() {
        let session = makeSession()
        let (inj, sink) = makeInjector()
        defer { session.setInjectorForTest(nil); session.shutdown() }

        session.clientAuthenticated(connectionID: 13, tokenGeneration: 1)
        session.setInjectorForTest(inj)
        startDrag(inj)
        sink.clear()

        // Production callback path: CG reconfiguration -> Session.muteAfterLayoutChange().
        session.muteAfterLayoutChange()
        waitUntil { inj.testSnapshot.pressedButtons.isEmpty }
        XCTAssertEqual(sink.events.map(\.type), [.leftMouseUp])
        XCTAssertEqual(inj.testSnapshot.state, .idle)
        sink.clear()

        send(inj, 0, p0)
        XCTAssertTrue(sink.events.isEmpty)
        XCTAssertEqual(inj.testSnapshot.state, .idle)
    }
}
