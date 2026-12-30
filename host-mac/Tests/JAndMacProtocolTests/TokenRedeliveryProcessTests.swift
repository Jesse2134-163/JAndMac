import Darwin
import Foundation
import XCTest

/// Real-subprocess integration coverage for the Host stdin/stdout protocol.
/// Spawns the actual `jandmac run` binary (never a mock) and drives the inherited
/// stdin/stdout pipes directly, including a second Token delivery on the same pipe.
private final class HostProcessHarness {
    let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let lock = NSCondition()
    private var stdoutLines: [String] = []
    private var stderrLines: [String] = []
    private var partialOut = Data()
    private var partialErr = Data()

    init(binary: URL) throws {
        process.executableURL = binary
        process.arguments = ["run", "--port", "0", "--no-input"]
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        try process.run()
        stdinPipe.fileHandleForReading.closeFile()
        stdoutPipe.fileHandleForWriting.closeFile()
        stderrPipe.fileHandleForWriting.closeFile()
        startReading(stdoutPipe, isStdout: true)
        startReading(stderrPipe, isStdout: false)
    }

    private func startReading(_ pipe: Pipe, isStdout: Bool) {
        let handle = pipe.fileHandleForReading
        handle.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty {
                h.readabilityHandler = nil
                self?.flushPartial(isStdout: isStdout)
                return
            }
            self?.consume(data, isStdout: isStdout)
        }
    }

    private func consume(_ data: Data, isStdout: Bool) {
        lock.lock()
        defer { lock.unlock() }
        var buffer = isStdout ? partialOut : partialErr
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            var line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            if line.last == 0x0D { line.removeLast() }
            let text = String(decoding: line, as: UTF8.self)
            if isStdout { stdoutLines.append(text) } else { stderrLines.append(text) }
        }
        if isStdout { partialOut = buffer } else { partialErr = buffer }
        lock.broadcast()
    }

    private func flushPartial(isStdout: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let buffer = isStdout ? partialOut : partialErr
        if !buffer.isEmpty {
            let text = String(decoding: buffer, as: UTF8.self)
            if isStdout { stdoutLines.append(text) } else { stderrLines.append(text) }
        }
        if isStdout { partialOut = Data() } else { partialErr = Data() }
        lock.broadcast()
    }

    func writeLine(_ line: String) {
        let data = Data((line + "\n").utf8)
        try? stdinPipe.fileHandleForWriting.write(contentsOf: data)
    }

    private func findStdout(_ needle: String, after index: Int) -> Int? {
        guard index < stdoutLines.count else { return nil }
        return stdoutLines[index...].firstIndex(where: { $0.contains(needle) })
    }

    /// Returns the index of the first stdout line containing `needle` at or after `index`.
    func waitForStdout(containing needle: String, after index: Int = 0, timeout: TimeInterval) -> Int? {
        let deadline = Date().addingTimeInterval(timeout)
        lock.lock()
        defer { lock.unlock() }
        while true {
            if let found = findStdout(needle, after: index) { return found }
            if !lock.wait(until: deadline) { break }
        }
        return findStdout(needle, after: index)
    }

    var stdout: [String] { lock.lock(); defer { lock.unlock() }; return stdoutLines }
    var stderr: [String] { lock.lock(); defer { lock.unlock() }; return stderrLines }

    func stop() {
        try? stdinPipe.fileHandleForWriting.close()
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        guard process.isRunning else { return }
        process.interrupt()
        let deadline = Date().addingTimeInterval(2)
        while process.isRunning && Date() < deadline { usleep(20_000) }
        if process.isRunning {
            process.terminate()
            let termDeadline = Date().addingTimeInterval(1)
            while process.isRunning && Date() < termDeadline { usleep(20_000) }
        }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
}

final class TokenRedeliveryProcessTests: XCTestCase {
    private func locateHostBinary() throws -> URL {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["JANDMAC_HOST_BINARY"],
           fm.isExecutableFile(atPath: env) {
            return URL(fileURLWithPath: env)
        }
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let candidates = [
            packageRoot.appendingPathComponent(".build/debug/jandmac"),
            packageRoot.appendingPathComponent(".build/out/Products/Debug/jandmac"),
            packageRoot.appendingPathComponent(".build/release/jandmac"),
            packageRoot.appendingPathComponent(".build/out/Products/Release/jandmac"),
        ]
        guard let found = candidates.first(where: { fm.isExecutableFile(atPath: $0.path) }) else {
            throw NSError(domain: "JAndMacTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "real jandmac binary not found"])
        }
        return found
    }

    private func hexString(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func connectLoopback(port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "JAndMacTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "socket failed"])
        }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            close(fd)
            throw NSError(domain: "JAndMacTests", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "connect failed: errno \(errno)"])
        }
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    private func sendAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, base + sent, raw.count - sent, 0)
                if n > 0 {
                    sent += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    private func readExact(_ fd: Int32, _ count: Int) -> Data? {
        var out = Data(count: count)
        var got = 0
        while got < count {
            let n = out.withUnsafeMutableBytes { raw -> Int in
                recv(fd, raw.baseAddress! + got, count - got, 0)
            }
            if n > 0 {
                got += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return out
    }

    private func authFrame(_ token: [UInt8]) -> Data {
        precondition(token.count == 32)
        // AUTH (0x06), length 35, method 1, tokenLength 32, token[32].
        var d = Data([0x06, 0x00, 0x00, 0x00, 0x23, 0x01, 0x00, 0x20])
        d.append(contentsOf: token)
        return d
    }

    /// Reads a Host->Client ERROR frame and returns its u16 error code.
    private func readErrorCode(_ fd: Int32) -> UInt16? {
        guard let header = readExact(fd, 5), header[0] == 0x83 else { return nil }
        let length = Int(header[1]) << 24 | Int(header[2]) << 16 | Int(header[3]) << 8 | Int(header[4])
        guard length >= 2, let payload = readExact(fd, length) else { return nil }
        return UInt16(payload[0]) << 8 | UInt16(payload[1])
    }

    /// Real Host subprocess on a real stdin/stdout pipe:
    /// Token A -> TOKEN_LOADED -> DELIVERED -> INVALIDATE -> Token B (same pipe)
    /// -> new TOKEN_LOADED -> DELIVERED -> Token A is rejected, Token B authenticates.
    func testRealHostSamePipeTokenReplacementInvalidatesAAndAcceptsB() throws {
        let binary = try locateHostBinary()
        let harness = try HostProcessHarness(binary: binary)
        defer { harness.stop() }

        guard let listenIndex = harness.waitForStdout(containing: "listening on 127.0.0.1:", timeout: 15) else {
            XCTFail("Host did not start listening. stdout=\(harness.stdout) stderr=\(harness.stderr)")
            return
        }
        let listenLine = harness.stdout[listenIndex]
        guard let range = listenLine.range(of: "listening on 127.0.0.1:"),
              let port = UInt16(listenLine[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)) else {
            XCTFail("Could not parse listening port from: \(listenLine)")
            return
        }

        let tokenA = (0..<32).map { UInt8($0) + 1 }
        let tokenB = (0..<32).map { UInt8($0) + 101 }
        let hexA = hexString(tokenA)
        let hexB = hexString(tokenB)

        // 1. Deliver Token A and confirm load + delivery.
        harness.writeLine(hexA)
        guard let loadedA = harness.waitForStdout(containing: "TOKEN_LOADED", timeout: 5) else {
            XCTFail("No TOKEN_LOADED for Token A. stdout=\(harness.stdout)")
            return
        }
        harness.writeLine("DELIVERED")
        guard let deliveredA = harness.waitForStdout(containing: "TOKEN_DELIVERED", after: loadedA + 1, timeout: 5) else {
            XCTFail("No TOKEN_DELIVERED for Token A. stdout=\(harness.stdout)")
            return
        }

        // 2. Invalidate Token A and confirm it is cleared.
        harness.writeLine("INVALIDATE")
        guard let invalidated = harness.waitForStdout(containing: "TOKEN_INVALIDATED", after: deliveredA + 1, timeout: 5) else {
            XCTFail("No TOKEN_INVALIDATED after INVALIDATE. stdout=\(harness.stdout)")
            return
        }

        // 3. Deliver Token B on the SAME stdin pipe (no restart, no new pipe).
        harness.writeLine(hexB)
        guard let loadedB = harness.waitForStdout(containing: "TOKEN_LOADED", after: invalidated + 1, timeout: 5) else {
            XCTFail("No new TOKEN_LOADED for Token B on the same pipe. stdout=\(harness.stdout)")
            return
        }
        harness.writeLine("DELIVERED")
        guard let deliveredB = harness.waitForStdout(containing: "TOKEN_DELIVERED", after: loadedB + 1, timeout: 5) else {
            XCTFail("No TOKEN_DELIVERED for Token B. stdout=\(harness.stdout)")
            return
        }

        // 4. Token A must no longer authenticate.
        let fdA = try connectLoopback(port: port)
        defer { close(fdA) }
        XCTAssertTrue(sendAll(fdA, authFrame(tokenA)))
        XCTAssertEqual(readErrorCode(fdA), 0x0002, "Token A must be rejected with AUTH_FAILED")
        guard let failedLine = harness.waitForStdout(containing: "AUTH_FAILED attempts=1/3",
                                                     after: deliveredB + 1, timeout: 5) else {
            XCTFail("No AUTH_FAILED for invalidated Token A. stdout=\(harness.stdout)")
            return
        }

        // 5. Token B must authenticate (AUTH_OK is stdout-only; no network ACK).
        let fdB = try connectLoopback(port: port)
        defer { close(fdB) }
        XCTAssertTrue(sendAll(fdB, authFrame(tokenB)))
        guard harness.waitForStdout(containing: "AUTH_OK", after: failedLine + 1, timeout: 8) != nil else {
            XCTFail("Token B did not authenticate. stdout=\(harness.stdout)")
            return
        }

        let allStdout = harness.stdout.joined(separator: "\n")
        let allStderr = harness.stderr.joined(separator: "\n")
        XCTAssertFalse(allStdout.contains("SESSION_ONLINE"), "No HELLO was sent, so the session must not go online")
        XCTAssertFalse(allStdout.contains(hexA), "Token A must never appear on stdout")
        XCTAssertFalse(allStdout.contains(hexB), "Token B must never appear on stdout")
        XCTAssertFalse(allStderr.contains(hexA), "Token A must never appear on stderr")
        XCTAssertFalse(allStderr.contains(hexB), "Token B must never appear on stderr")
    }
}
