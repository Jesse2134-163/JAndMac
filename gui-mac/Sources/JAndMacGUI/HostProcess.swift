import Darwin
import Foundation

/// A running `jandmac run` helper. Lines are delivered on the main queue, mirrored into
/// ~/Library/Logs/JAndMac/host.log, and process exit is reported on the main queue.
/// stdout and stderr are drained independently so a chatty stderr can never block the Host;
/// only stdout is offered to the status parser via `onStdoutLine`.
final class HostProcess {
    /// Unique per Host instance, used to isolate stderr/stdout/exit callbacks by attempt/generation.
    let instanceID: UInt64

    private let process = Process()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let stdinPipe = Pipe()
    private let ioQueue = DispatchQueue(label: "dev.jandmac.host.io")
    private let logLock = NSLock()
    private let stdinLock = NSLock()
    private var stdoutReader: LineReader?
    private var stderrReader: LineReader?
    private var stdinHandle: FileHandle?
    private var stdinClosed = false
    private var logHandle: FileHandle?
    private var finished = false
    private(set) var isStopping = false
    private(set) var logURL: URL?

    /// All stdout/stderr lines, for log display/mirroring.
    var onLine: ((String) -> Void)?
    /// stdout-only lines (candidate Host status events).
    var onStdoutLine: ((String) -> Void)?
    /// stderr-only lines (never parsed as protocol status).
    var onStderrLine: ((String) -> Void)?
    /// stdout reached EOF (or was finalized on process exit).
    var onStdoutEOF: (() -> Void)?
    var onExit: ((Int32) -> Void)?

    private static let instanceCounter = InstanceCounter()

    init(instanceID: UInt64? = nil) {
        self.instanceID = instanceID ?? HostProcess.instanceCounter.next()
    }

    var isRunning: Bool { process.isRunning }
    var processIdentifier: Int32 { process.processIdentifier }

    static var defaultLogURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/JAndMac/host.log")
    }

    func start(executable: URL, arguments: [String], logURL: URL? = HostProcess.defaultLogURL,
               onLine: @escaping (String) -> Void, onExit: @escaping (Int32) -> Void) throws {
        self.onLine = onLine
        self.onExit = onExit
        self.logURL = logURL
        prepareLog(at: logURL)

        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        var env = ProcessInfo.processInfo.environment
        env["NSUnbufferedIO"] = "YES"
        process.environment = env

        let outReader = LineReader(handle: stdoutPipe.fileHandleForReading,
                                   label: "dev.jandmac.host.stdout",
                                   onLine: { [weak self] line in
                                       guard let self else { return }
                                       if let onStdoutLine = self.onStdoutLine {
                                           DispatchQueue.main.async { onStdoutLine(line) }
                                       }
                                       self.emit(line)
                                   },
                                   onEOF: { [weak self] in
                                       guard let self, let cb = self.onStdoutEOF else { return }
                                       DispatchQueue.main.async { cb() }
                                   })
        let errReader = LineReader(handle: stderrPipe.fileHandleForReading,
                                   label: "dev.jandmac.host.stderr",
                                   onLine: { [weak self] line in
                                       guard let self else { return }
                                       if let onStderrLine = self.onStderrLine {
                                           DispatchQueue.main.async { onStderrLine(line) }
                                       }
                                       self.emit(line)
                                   },
                                   onEOF: {})
        stdoutReader = outReader
        stderrReader = errReader

        process.terminationHandler = { [weak self] proc in
            guard let self else { return }
            // Give both readers a moment to drain the last lines before reporting exit.
            self.ioQueue.asyncAfter(deadline: .now() + 0.12) {
                self.stdoutReader?.finish()
                self.stderrReader?.finish()
                self.closeLog()
                self.stdinLock.lock()
                if !self.stdinClosed, let handle = self.stdinHandle {
                    self.stdinClosed = true
                    handle.closeFile()
                }
                self.stdinLock.unlock()
                guard !self.finished else { return }
                self.finished = true
                let status = proc.terminationStatus
                let exitCallback = self.onExit
                DispatchQueue.main.async { exitCallback?(status) }
            }
        }

        try process.run()
        // Close the parent's copies of the child's ends so EOF/EPIPE behave correctly.
        stdoutPipe.fileHandleForWriting.closeFile()
        stderrPipe.fileHandleForWriting.closeFile()
        stdinPipe.fileHandleForReading.closeFile()

        let fd = stdinPipe.fileHandleForWriting.fileDescriptor
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        stdinLock.lock()
        stdinHandle = stdinPipe.fileHandleForWriting
        stdinClosed = false
        stdinLock.unlock()

        outReader.start()
        errReader.start()
    }

    /// Writes one newline-terminated Token/control line to the Host stdin pipe.
    /// Returns false on closed stdin / broken pipe (EPIPE); never raises SIGPIPE.
    /// The transient UTF-8 byte buffer (including the Token line) is zeroed after the write;
    /// Swift String copies passed in by callers are immutable and outside this scrub scope.
    @discardableResult
    func writeLine(_ line: String) -> Bool {
        guard var data = line.data(using: .utf8) else { return false }
        data.append(0x0A)
        defer { for i in data.indices { data[i] = 0 } }
        stdinLock.lock(); defer { stdinLock.unlock() }
        guard !stdinClosed, let handle = stdinHandle else { return false }
        let fd = handle.fileDescriptor
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base + sent, raw.count - sent)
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

    /// Closes the Host stdin write end; the Host then sees EOF and invalidates its Token.
    func closeStdin() {
        stdinLock.lock(); defer { stdinLock.unlock() }
        guard !stdinClosed, let handle = stdinHandle else { return }
        stdinClosed = true
        handle.closeFile()
    }

    /// Blocking stop for background queues / application termination. SIGINT lets the host remove
    /// its virtual display cleanly; SIGTERM / SIGKILL are fallbacks only.
    func stop(timeout: TimeInterval = 4) {
        closeStdin()
        guard process.isRunning else { return }
        isStopping = true
        process.interrupt()
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline { usleep(50_000) }
        if process.isRunning {
            process.terminate()
            let termDeadline = Date().addingTimeInterval(1.0)
            while process.isRunning && Date() < termDeadline { usleep(50_000) }
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
    }

    private func prepareLog(at url: URL?) {
        guard let url else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        logHandle = try? FileHandle(forWritingTo: url)
        try? logHandle?.truncate(atOffset: 0)
    }

    private func emit(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        logLock.lock()
        if let logHandle, let data = (line + "\n").data(using: .utf8) {
            try? logHandle.write(contentsOf: data)
        }
        logLock.unlock()
        let callback = onLine
        DispatchQueue.main.async { callback?(line) }
    }

    private func closeLog() {
        logLock.lock(); defer { logLock.unlock() }
        try? logHandle?.close()
        logHandle = nil
    }

    private final class InstanceCounter {
        private let lock = NSLock()
        private var value: UInt64 = 0
        func next() -> UInt64 {
            lock.lock(); defer { lock.unlock() }
            value &+= 1
            return value
        }
    }

    /// Newline splitter for one pipe; handles partial lines and a final unterminated line.
    private final class LineReader {
        private let handle: FileHandle
        private let queue: DispatchQueue
        private let onLine: (String) -> Void
        private let onEOF: () -> Void
        private var buffer = Data()
        private var finished = false

        init(handle: FileHandle, label: String, onLine: @escaping (String) -> Void, onEOF: @escaping () -> Void) {
            self.handle = handle
            self.queue = DispatchQueue(label: label)
            self.onLine = onLine
            self.onEOF = onEOF
        }

        func start() {
            handle.readabilityHandler = { [weak self] h in
                guard let self else { return }
                self.queue.async { self.read(h) }
            }
        }

        /// Called from the termination handler. Flushes a partial trailing line and fires EOF once.
        func finish() {
            queue.sync { finishOnQueue() }
        }

        private func read(_ h: FileHandle) {
            guard !finished else { return }
            let data = h.availableData
            if data.isEmpty {
                finishOnQueue()
            } else {
                consume(data)
            }
        }

        private func finishOnQueue() {
            guard !finished else { return }
            finished = true
            handle.readabilityHandler = nil
            flushPartial()
            onEOF()
        }

        private func consume(_ data: Data) {
            buffer.append(data)
            let newline = Data([0x0A])
            while let range = buffer.range(of: newline) {
                var lineData = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
                buffer.removeSubrange(buffer.startIndex...range.lowerBound)
                if lineData.last == 0x0D { lineData.removeLast() }
                onLine(String(decoding: lineData, as: UTF8.self))
            }
        }

        private func flushPartial() {
            guard !buffer.isEmpty else { return }
            var lineData = buffer
            buffer.removeAll()
            if lineData.last == 0x0D { lineData.removeLast() }
            let line = String(decoding: lineData, as: UTF8.self)
            for i in lineData.indices { lineData[i] = 0 }
            onLine(line)
        }
    }
}
