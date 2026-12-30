import Foundation
import XCTest
@testable import jandmac

/// Session-side identity preservation: SESSION_ONLINE / SESSION_DISCONNECTED / SESSION_STOPPED
/// lines must carry the connection identity captured when that connection authenticated, even
/// when the queue work runs after a newer Token generation has been loaded.
final class SessionStatusIdentityTests: XCTestCase {
    private final class Collector {
        private let lock = NSLock()
        private var storage: [String] = []
        func append(_ line: String) { lock.lock(); storage.append(line); lock.unlock() }
        var lines: [String] { lock.lock(); defer { lock.unlock() }; return storage }
    }

    private func makeSession() -> (Session, Collector) {
        let collector = Collector()
        var config = Config()
        config.input = false
        let session = Session(config: config, statusLog: { collector.append($0) })
        return (session, collector)
    }

    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 2) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(5_000)
        }
        return condition()
    }

    private let tokenA: [UInt8] = (0..<32).map { UInt8($0) }
    private let tokenB: [UInt8] = (32..<64).map { UInt8($0) }

    private func hexLine(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    func testDelayedSessionDisconnectedKeepsOriginalGenerationAndConnection() {
        let (session, collector) = makeSession()
        XCTAssertTrue(session.loadToken(line: hexLine(tokenA))) // Host gen 1
        // Authenticate connection 5 under generation 1, then immediately load a new Token (gen 2)
        // before the serial session queue processes the disconnect of connection 5.
        session.clientAuthenticated(connectionID: 5, tokenGeneration: 1)
        XCTAssertTrue(session.loadToken(line: hexLine(tokenB)))
        session.clientDisconnected(connectionID: 5, tokenGeneration: 1)
        XCTAssertTrue(waitUntil {
            collector.lines.contains("SESSION_DISCONNECTED gen=1 conn=5")
                && collector.lines.contains("SESSION_STOPPED gen=1 conn=5")
        }, "lines=\\(collector.lines)")
        XCTAssertFalse(collector.lines.contains("SESSION_DISCONNECTED gen=2 conn=5"))
        XCTAssertFalse(collector.lines.contains("SESSION_STOPPED gen=2 conn=5"))
        session.shutdown()
    }

    func testDelayedSessionOnlineAnnouncementKeepsCapturedIdentityAfterNewTokenLoad() {
        let (session, collector) = makeSession()
        XCTAssertTrue(session.loadToken(line: hexLine(tokenA))) // Host gen 1
        session.clientAuthenticated(connectionID: 7, tokenGeneration: 1)
        // A newer Token is loaded while the old connection's queued stream work would still be
        // pending; the announcement helper only receives the captured identity.
        XCTAssertTrue(session.loadToken(line: hexLine(tokenB))) // Host gen 2
        session.announceSessionOnline(connectionID: 7, tokenGeneration: 1)
        XCTAssertTrue(waitUntil { collector.lines.contains("SESSION_ONLINE gen=1 conn=7") },
                      "lines=\\(collector.lines)")
        XCTAssertFalse(collector.lines.contains("SESSION_ONLINE gen=2 conn=7"))
        session.shutdown()
    }

    func testDisconnectForWrongIdentityIsIgnored() {
        let (session, collector) = makeSession()
        XCTAssertTrue(session.loadToken(line: hexLine(tokenA)))
        session.clientAuthenticated(connectionID: 9, tokenGeneration: 1)
        // A stale callback with a different token generation cannot close the active session.
        session.clientDisconnected(connectionID: 9, tokenGeneration: 2)
        usleep(50_000)
        XCTAssertFalse(collector.lines.contains { $0.hasPrefix("SESSION_DISCONNECTED ") })
        session.shutdown()
    }
}
