import Foundation

/// A running `jandmac run` helper. Lines are delivered on the main queue, mirrored into
/// ~/Library/Logs/JAndMac/host.log, and process exit is reported on the main queue.
final class HostProcess {
    private let process = Process()
    private let pipe = Pipe()
    private let ioQueue = DispatchQueue(label: "dev.jandmac.host.io")
    private var buffer = Data()
    private var logHandle: FileHandle?
    private var finished = false
    private(set) var isStopping = false
    private(set) var logURL: URL?

    var onLine: ((String) -> Void)?
    var onExit: ((Int32) -> Void)?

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
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        var env = ProcessInfo.processInfo.environment
        env["NSUnbufferedIO"] = "YES"
        process.environment = env

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            self.ioQueue.async {
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    self.flushPartial()
                } else {
                    self.consume(data)
                }
            }
        }
        process.terminationHandler = { [weak self] proc in
            guard let self else { return }
            // Give the pipe reader a moment to drain the last log lines before reporting exit.
            self.ioQueue.asyncAfter(deadline: .now() + 0.12) {
                self.pipe.fileHandleForReading.readabilityHandler = nil
                self.flushPartial()
                self.closeLog()
                guard !self.finished else { return }
                self.finished = true
                let status = proc.terminationStatus
                let exitCallback = self.onExit
                DispatchQueue.main.async { exitCallback?(status) }
            }
        }
        try process.run()
    }

    /// Blocking stop for background queues / application termination. SIGINT lets the host remove
    /// its virtual display cleanly; SIGTERM / SIGKILL are fallbacks only.
    func stop(timeout: TimeInterval = 4) {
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

    private func consume(_ data: Data) {
        buffer.append(data)
        let newline = Data([0x0A])
        while let range = buffer.range(of: newline) {
            var lineData = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
            buffer.removeSubrange(buffer.startIndex...range.lowerBound)
            if lineData.last == 0x0D { lineData.removeLast() }
            emit(String(decoding: lineData, as: UTF8.self))
        }
    }

    private func flushPartial() {
        guard !buffer.isEmpty else { return }
        var lineData = buffer
        buffer.removeAll()
        if lineData.last == 0x0D { lineData.removeLast() }
        emit(String(decoding: lineData, as: UTF8.self))
    }

    private func emit(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let logHandle, let data = (line + "\n").data(using: .utf8) {
            try? logHandle.write(contentsOf: data)
        }
        let callback = onLine
        DispatchQueue.main.async { callback?(line) }
    }

    private func closeLog() {
        try? logHandle?.close()
        logHandle = nil
    }
}
