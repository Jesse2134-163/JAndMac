import CoreGraphics
import Darwin
import Foundation
import XCTest
@testable import jandmac

/// P1-2 / P1-6 (bounded, coalescing, timeout-aware Host write path) and P1-4 (TOUCH serialized
/// with RESIZE on Session.queue and bound to stream/display generation).
final class WriteQueueAndTouchGenerationTests: XCTestCase {
    private let tokenA: [UInt8] = (0..<32).map { UInt8($0) }
    private var servers: [Server] = []
    private var clientFDs: [Int32] = []

    override func tearDown() {
        for server in servers { server.stop() }
        servers.removeAll()
        for fd in clientFDs { Darwin.close(fd) }
        clientFDs.removeAll()
        InputInjector.clearMuteForTest()
        super.tearDown()
    }

    private struct WireMessage: Equatable {
        let type: UInt8
        let payload: Data
    }

    private struct Event: Equatable {
        let type: CGEventType
        let button: CGMouseButton
        let clicks: Int
        let point: CGPoint
    }

    private final class Sink {
        private let lock = NSLock()
        private var storage: [Event] = []
        func record(_ type: CGEventType, _ p: CGPoint, _ button: CGMouseButton, _ clicks: Int) -> Bool {
            lock.lock()
            storage.append(Event(type: type, button: button, clicks: clicks, point: p))
            lock.unlock()
            return true
        }
        var events: [Event] { lock.lock(); defer { lock.unlock() }; return storage }
        func clear() { lock.lock(); storage.removeAll(); lock.unlock() }
    }

    private func hexLine(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    private func sendAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, raw.baseAddress! + sent, raw.count - sent, 0)
                if n > 0 { sent += n } else if n < 0 && errno == EINTR { continue } else { return false }
            }
            return true
        }
    }

    private func readExact(_ fd: Int32, _ count: Int) -> Data? {
        var buf = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, count - got, 0) }
            if n > 0 { got += n } else if n < 0 && errno == EINTR { continue } else { return nil }
        }
        return Data(buf)
    }

    private func readMessage(_ fd: Int32) -> WireMessage? {
        guard let header = readExact(fd, 5) else { return nil }
        let type = header[0]
        let length = Int(header[1]) << 24 | Int(header[2]) << 16 | Int(header[3]) << 8 | Int(header[4])
        guard length <= Config.maxMessageBytes,
              let payload = length == 0 ? Data() : readExact(fd, length) else { return nil }
        return WireMessage(type: type, payload: payload)
    }

    private func messagePayload(_ framed: Data) -> Data { Data(framed.dropFirst(5)) }

    private func waitUntil(_ timeout: Double = 2, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(2_000)
        }
        return condition()
    }

    private func connect(port: UInt16) -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(rc, 0)
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        clientFDs.append(fd)
        return fd
    }

    private func helloMessage() -> Data {
        var p = Data()
        p.appendBE(UInt16(3))
        p.appendBE(UInt16(1600))
        p.appendBE(UInt16(2400))
        p.appendBE(UInt16(320))
        p.append(60)
        p.append(3)
        p.append(0)
        return encodeMessage(.hello, p)
    }

    private func startAuthenticatedServer() throws -> (Server, SpySessionDelegate, Int32) {
        let server = Server(port: 0, statusLog: { _ in })
        let spy = SpySessionDelegate()
        server.delegate = spy
        try server.start()
        servers.append(server)
        XCTAssertTrue(server.loadToken(line: hexLine(tokenA)))
        server.markTokenDelivered()
        let fd = connect(port: server.boundPort)
        XCTAssertTrue(sendAll(fd, authMessage(tokenA) + helloMessage()))
        XCTAssertTrue(waitUntil { spy.authCount == 1 && spy.helloCount == 1 && server.hasClient })
        return (server, spy, fd)
    }

    private func makeInjector() -> (InputInjector, Sink) {
        let sink = Sink()
        InputInjector.clearMuteForTest()
        guard let injector = InputInjector(longPressDelayMs: Config.longPressMs,
                                           isTrusted: { true },
                                           postEvent: sink.record) else {
            XCTFail("test injector must initialize with injected trust/sink")
            fatalError("unreachable")
        }
        return (injector, sink)
    }

    private func touch(_ action: Int, _ count: Int = 1) -> Touch {
        Touch(action: action, pointerId: 0, pointerCount: count, x: 0, y: 0)
    }

    private func makeSession() -> Session {
        var config = Config()
        config.input = false // inject a test injector explicitly; skip the AX prompt
        return Session(config: config)
    }

    private func assertPoint(_ actual: CGPoint?, x: Double, y: Double, accuracy: Double = 0.05,
                             file: StaticString = #filePath, line: UInt = #line) {
        guard let actual else { XCTFail("no injected event", file: file, line: line); return }
        XCTAssertEqual(Double(actual.x), x, accuracy: accuracy, file: file, line: line)
        XCTAssertEqual(Double(actual.y), y, accuracy: accuracy, file: file, line: line)
    }

    // MARK: - P1-6: bounded send timeout

    func testAuthenticatedClientSocketHasBoundedSendTimeout() throws {
        let (server, _, _) = try startAuthenticatedServer()
        XCTAssertEqual(server.clientSendTimeoutSecondsForTest(), Double(Config.writeTimeoutSeconds))
    }

    // MARK: - P1-2 / P1-6: coalesced CURSOR, bounded FIFO control, high-priority first

    func testWriteQueueCoalescesCursorBoundsControlAndPrioritizesBye() throws {
        let (server, _, fd) = try startAuthenticatedServer()
        let entered = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)
        let armLock = NSLock()
        var armed = true
        server.testHookBeforeWrite = {
            armLock.lock()
            let shouldWait = armed
            armed = false
            armLock.unlock()
            if shouldWait {
                entered.signal()
                _ = proceed.wait(timeout: .now() + 3)
            }
        }
        defer { server.testHookBeforeWrite = nil }

        // First control write pauses the drain loop so the entire backlog is deterministic.
        let marker = pongMessage(999)
        server.send(marker)
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)

        // 30 CURSOR messages collapse into the single latest slot.
        for x in 100..<130 {
            server.send(cursorMessage(CursorState(visible: true, shape: 0, x: UInt16(x), y: 7)))
        }
        // 40 low-priority PONG messages exceed the FIFO bound; the oldest 24 are dropped.
        for tag in 0..<40 { server.send(pongMessage(UInt64(tag))) }
        // High-priority BYE must jump ahead of CURSOR and PONG.
        server.send(encodeMessage(.bye))

        let stats = server.writeQueueStatsForTest()
        XCTAssertEqual(stats.coalescedCursors, 29, "30 CURSOR messages collapse to one slot: 29 replacements")
        XCTAssertEqual(stats.droppedControl, 24)
        XCTAssertEqual(stats.queuedHigh, 1)
        XCTAssertEqual(stats.queuedLow, 16)
        XCTAssertTrue(stats.hasPendingCursor)
        XCTAssertFalse(stats.hasPendingFrame)

        proceed.signal()
        XCTAssertEqual(readMessage(fd), WireMessage(type: MsgType.pong.rawValue,
                                                    payload: messagePayload(marker)))
        XCTAssertEqual(readMessage(fd), WireMessage(type: MsgType.bye.rawValue, payload: Data()))
        XCTAssertEqual(readMessage(fd), WireMessage(type: MsgType.cursor.rawValue,
                                                    payload: messagePayload(cursorMessage(CursorState(visible: true, shape: 0, x: 129, y: 7)))))
        for tag in 24..<40 {
            XCTAssertEqual(readMessage(fd), WireMessage(type: MsgType.pong.rawValue,
                                                        payload: messagePayload(pongMessage(UInt64(tag)))))
        }
        XCTAssertTrue(waitUntil { server.writeQueueStatsForTest().queuedLow == 0 })
    }

    // MARK: - P1-4: TOUCH generation and bounds isolation

    func testInputInjectorDropsTouchQueuedForOldStreamGeneration() {
        let (inj, sink) = makeInjector()
        let muteGeneration = InputInjector.muteGenerationForTest()
        inj.bumpStreamGeneration()
        XCTAssertEqual(inj.currentStreamGeneration, 1)

        inj.enqueueForTest(touch(0), point: CGPoint(x: 100, y: 100),
                           muteGeneration: muteGeneration, streamGeneration: 0)
        XCTAssertTrue(inj.testSnapshot.pressedButtons.isEmpty)
        XCTAssertTrue(sink.events.isEmpty, "TOUCH from the previous stream generation must be dropped")

        inj.enqueueForTest(touch(0), point: CGPoint(x: 100, y: 100),
                           muteGeneration: muteGeneration, streamGeneration: 1)
        XCTAssertEqual(inj.testSnapshot.state, .pending)
        XCTAssertEqual(sink.events.count, 1)
    }

    func testSyncStreamGenerationDropsAlreadyQueuedOldGenerationTouch() {
        let (inj, sink) = makeInjector()
        let muteGeneration = InputInjector.muteGenerationForTest()
        inj.syncStreamGeneration(5)

        // Hold the injector queue inside the isActive check (before the generation check), then
        // publish generation 6 synchronously: the queued TOUCH must be dropped when it resumes.
        let entered = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)
        let resumedLock = NSLock()
        var resumed = false
        inj.enqueueForTest(touch(0), point: CGPoint(x: 50, y: 50),
                           muteGeneration: muteGeneration, streamGeneration: 5) {
            entered.signal()
            _ = proceed.wait(timeout: .now() + 3)
            resumedLock.lock(); resumed = true; resumedLock.unlock()
            return true
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        inj.syncStreamGeneration(6)
        proceed.signal()
        XCTAssertTrue(waitUntil { resumedLock.lock(); defer { resumedLock.unlock() }; return resumed })

        XCTAssertEqual(inj.currentStreamGeneration, 6)
        XCTAssertTrue(sink.events.isEmpty, "TOUCH queued with generation 5 must not inject after sync to 6")

        // FIFO barrier: once the gen-6 touch injects, the dropped gen-5 block has already run.
        inj.enqueueForTest(touch(0), point: CGPoint(x: 50, y: 50),
                           muteGeneration: muteGeneration, streamGeneration: 6)
        XCTAssertTrue(waitUntil { !sink.events.isEmpty })
        XCTAssertEqual(sink.events.count, 1)
        XCTAssertEqual(inj.testSnapshot.state, .pending)
    }

    func testSessionTouchUsesSharedBoundsAndNewGenerationAfterStopStream() {
        let session = makeSession()
        let (inj, sink) = makeInjector()
        defer { session.setInjectorForTest(nil); session.shutdown() }

        session.clientAuthenticated(connectionID: 21, tokenGeneration: 1)
        session.setInjectorForTest(inj)
        let generationBefore = session.streamGenerationForTest
        session.setActiveDisplayBoundsForTest(CGRect(x: 0, y: 0, width: 1000, height: 500))

        let normalized = Touch(action: 0, pointerId: 0, pointerCount: 1, x: 32768, y: 32768)
        session.received(.touch(normalized), connectionID: 21)
        XCTAssertTrue(waitUntil { !sink.events.isEmpty })
        assertPoint(sink.events.first?.point, x: 500, y: 250)
        XCTAssertEqual(inj.testSnapshot.state, .pending)

        inj.cancelAll()
        sink.clear()
        session.stopStreamForTest()
        XCTAssertEqual(session.streamGenerationForTest, generationBefore + 1)
        XCTAssertEqual(inj.currentStreamGeneration, session.streamGenerationForTest,
                       "Session publishes its generation synchronously so stopStream invalidates queued TOUCH")

        // RESIZE installs new bounds and a new stream generation.
        session.setActiveDisplayBoundsForTest(CGRect(x: 0, y: 0, width: 2000, height: 1000))
        session.received(.touch(normalized), connectionID: 21)
        XCTAssertTrue(waitUntil { !sink.events.isEmpty })
        assertPoint(sink.events.first?.point, x: 1000, y: 500)
    }
}
