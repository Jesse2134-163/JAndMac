import Darwin
import Foundation
import XCTest
@testable import jandmac

final class TokenInputReaderTests: XCTestCase {
    func testReadsLinesAndEOFWithoutEchoingOversized() {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&fds), 0)
        let readFD = fds[0], writeFD = fds[1]
        let token = (0..<32).map { String(format: "%02x", $0) }.joined()
        let payload = "\(token)\nDELIVERED\nINVALIDATE\n" + String(repeating: "A", count: 400) + "\n"
        payload.withCString { ptr in
            _ = write(writeFD, ptr, strlen(ptr))
        }
        close(writeFD)

        let lock = NSLock()
        var lines: [String] = []
        var eofCount = 0
        let done = expectation(description: "reader EOF")
        let reader = TokenInputReader(fd: readFD, onLine: { line in
            lock.lock(); lines.append(line); lock.unlock()
        }, onEOF: {
            lock.lock(); eofCount += 1; lock.unlock()
            done.fulfill()
        })
        reader.start()
        wait(for: [done], timeout: 2)
        close(readFD)

        lock.lock()
        let result = lines
        let eofs = eofCount
        lock.unlock()
        XCTAssertEqual(eofs, 1)
        XCTAssertEqual(result.count, 4)
        XCTAssertEqual(result[0], token)
        XCTAssertEqual(result[1], "DELIVERED")
        XCTAssertEqual(result[2], "INVALIDATE")
        XCTAssertEqual(result[3], "", "oversized line is reduced to an empty token-free marker")
        XCTAssertFalse(result.joined().contains(String(repeating: "A", count: 64)))
    }

    func testInvalidAndFinalPartialLinesAfterScrubbing() {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&fds), 0)
        let readFD = fds[0], writeFD = fds[1]
        let payload = "not-a-token\nDELIVERED\r\nINVALIDATE\npartial-final"
        payload.withCString { ptr in
            _ = write(writeFD, ptr, strlen(ptr))
        }
        close(writeFD)

        let lock = NSLock()
        var lines: [String] = []
        var eofCount = 0
        let done = expectation(description: "reader EOF")
        let reader = TokenInputReader(fd: readFD, onLine: { line in
            lock.lock(); lines.append(line); lock.unlock()
        }, onEOF: {
            lock.lock(); eofCount += 1; lock.unlock()
            done.fulfill()
        })
        reader.start()
        wait(for: [done], timeout: 2)
        close(readFD)

        lock.lock()
        let result = lines
        let eofs = eofCount
        lock.unlock()
        XCTAssertEqual(eofs, 1)
        XCTAssertEqual(result, ["not-a-token", "DELIVERED", "INVALIDATE", "partial-final"])
    }
}
