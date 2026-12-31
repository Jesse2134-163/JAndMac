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

    /// Deterministic failure gate: the first left MouseUp fails, later events succeed.
    private final class UpFailureGate {
        private let lock = NSLock()
        private var failNextLeftUp = true
        private var downs = 0
        func shouldFail(_ type: CGEventType) -> Bool {
            lock.lock(); defer { lock.unlock() }
            if type == .leftMouseDown { downs += 1 }
            if type == .leftMouseUp && failNextLeftUp {
                failNextLeftUp = false
                return true
            }
            return false
        }
        var downCount: Int { lock.lock(); defer { lock.unlock() }; return downs }
    }

    private let p0 = CGPoint(x: 100, y: 100)
    private let p1 = CGPoint(x: 160, y: 100) // > Config.tapSlopPoints from p0
    private let longPressDelayMs = 80

    override func setUp() {
        super.setUp()
        InputInjector.clearMuteForTest()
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
}
