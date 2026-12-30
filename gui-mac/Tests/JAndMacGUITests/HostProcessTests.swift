import XCTest
@testable import JAndMacGUI

final class HostProcessTests: XCTestCase {
    private let shell = URL(fileURLWithPath: "/bin/sh")

    private func tempFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("jandmac-gui-test-\(UUID().uuidString)")
    }

    private func start(_ proc: HostProcess, script: String,
                       stdout: ((String) -> Void)? = nil,
                       stderr: ((String) -> Void)? = nil,
                       stdoutEOF: (() -> Void)? = nil,
                       line: ((String) -> Void)? = nil,
                       exit: @escaping (Int32) -> Void) throws {
        proc.onStdoutLine = stdout
        proc.onStderrLine = stderr
        proc.onStdoutEOF = stdoutEOF
        try proc.start(executable: shell, arguments: ["-c", script], logURL: nil,
                       onLine: { line?($0) }, onExit: exit)
    }

    // 3 + 4: token line goes over the real stdin pipe, Host reads it and ACKs via stdout.
    func testStdinPipeDeliversTokenAndHostAckArrives() throws {
        let token = try SessionToken.csprng(count: 32).hex
        let received = tempFile()
        defer { try? FileManager.default.removeItem(at: received) }
        let script = """
        IFS= read -r line || exit 1
        printf '%s' "$line" > '\(received.path)'
        printf '12:34:56.789 TOKEN_LOADED gen=1\\n'
        IFS= read -r control || exit 1
        printf '12:34:56.900 TOKEN_%s gen=1\\n' "$control"
        """
        let proc = HostProcess(instanceID: 101)
        let ack = expectation(description: "TOKEN_LOADED ack")
        let done = expectation(description: "process exit")
        let lock = NSLock()
        var statuses: [HostStatus] = []
        try start(proc, script: script,
                  stdout: { line in
                      guard let status = HostStatusParser.parse(line) else { return }
                      lock.lock(); statuses.append(status); lock.unlock()
                      if status == .tokenLoaded(generation: 1) { ack.fulfill() }
                  },
                  exit: { _ in done.fulfill() })

        XCTAssertTrue(proc.writeLine(token))
        wait(for: [ack], timeout: 5)
        XCTAssertTrue(proc.writeLine("DELIVERED"))
        wait(for: [done], timeout: 5)
        proc.closeStdin()

        XCTAssertEqual(try String(contentsOf: received, encoding: .utf8), token)
        lock.lock(); let seen = statuses; lock.unlock()
        XCTAssertEqual(seen, [.tokenLoaded(generation: 1), .tokenDelivered(generation: 1)])
    }

    // 5 + 17: stdin write succeeds but Host never ACKs; stderr flood must not block the Host.
    func testStdinWriteWithoutAckAndStderrFloodDoesNotBlockHost() throws {
        let token = try SessionToken.csprng(count: 32).hex
        let script = """
        printf 'TOKEN_LOADED\\n' >&2
        yes e | head -c 400000 >&2
        IFS= read -r line || exit 1
        printf '12:00:00.000 TOKEN_LOADED gen=1\\n'
        IFS= read -r _ || exit 0
        """
        let proc = HostProcess(instanceID: 102)
        let ack = expectation(description: "stdout ack after stderr flood")
        let done = expectation(description: "process exit")
        let lock = NSLock()
        var stdoutLines: [String] = []
        var stderrLines: [String] = []
        try start(proc, script: script,
                  stdout: { line in
                      lock.lock(); stdoutLines.append(line); lock.unlock()
                      if HostStatusParser.parse(line) == .tokenLoaded(generation: 1) { ack.fulfill() }
                  },
                  stderr: { line in
                      lock.lock(); stderrLines.append(line); lock.unlock()
                  },
                  exit: { _ in done.fulfill() })

        XCTAssertTrue(proc.writeLine(token))
        wait(for: [ack], timeout: 8)
        proc.closeStdin()
        wait(for: [done], timeout: 5)

        lock.lock()
        let out = stdoutLines
        let err = stderrLines
        lock.unlock()
        // The stderr TOKEN_LOADED line is never delivered on the stdout channel/parser.
        XCTAssertEqual(out, ["12:00:00.000 TOKEN_LOADED gen=1"])
        XCTAssertEqual(err.first, "TOKEN_LOADED")
        XCTAssertGreaterThan(err.count, 100, "stderr must have been drained continuously")
    }

    // 15 + 16: Host exits early; stdout partial line is flushed and EOF reported once; writes fail.
    func testStdoutEOFAndEarlyExitFlushPartialLineAndBrokenPipeFailsWrite() throws {
        let script = "printf 'first\\npartial'; exit 7"
        let proc = HostProcess(instanceID: 103)
        let eof = expectation(description: "stdout EOF")
        let done = expectation(description: "process exit 7")
        let lock = NSLock()
        var lines: [String] = []
        var eofCount = 0
        try start(proc, script: script,
                  stdout: { line in
                      lock.lock(); lines.append(line); lock.unlock()
                  },
                  stdoutEOF: {
                      lock.lock(); eofCount += 1; lock.unlock()
                      eof.fulfill()
                  },
                  exit: { status in
                      XCTAssertEqual(status, 7)
                      done.fulfill()
                  })

        wait(for: [eof, done], timeout: 5)
        // Writing to an exited Host must fail cleanly (EPIPE, no SIGPIPE/exception).
        let token = try SessionToken.csprng(count: 32).hex
        XCTAssertFalse(proc.writeLine(token))
        XCTAssertFalse(proc.writeLine("DELIVERED"))

        lock.lock()
        let seen = lines
        let count = eofCount
        lock.unlock()
        XCTAssertEqual(seen, ["first", "partial"])
        XCTAssertEqual(count, 1)
    }

    // 16: stdout EOF after the process exits normally is also reported without hanging.
    func testStdoutEOFOnCleanExit() throws {
        let script = "printf '12:00:00.000 TOKEN_LOADED gen=1\\n'; exit 0"
        let proc = HostProcess(instanceID: 104)
        let eof = expectation(description: "stdout EOF")
        let done = expectation(description: "process exit")
        let lock = NSLock()
        var parsed: [HostStatus] = []
        try start(proc, script: script,
                  stdout: { line in
                      if let status = HostStatusParser.parse(line) {
                          lock.lock(); parsed.append(status); lock.unlock()
                      }
                  },
                  stdoutEOF: { eof.fulfill() },
                  exit: { _ in done.fulfill() })
        wait(for: [eof, done], timeout: 5)
        lock.lock(); let seen = parsed; lock.unlock()
        XCTAssertEqual(seen, [.tokenLoaded(generation: 1)])
    }
}
