import Foundation

struct ShellResult {
    let status: Int32
    let stdout: String
    let stderr: String
    var combined: String { [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n") }
}

enum ShellError: LocalizedError {
    case launch(String)
    case timedOut(String)

    var errorDescription: String? {
        switch self {
        case .launch(let message): return "无法运行命令：\(message)"
        case .timedOut(let command): return "命令超时：\(command)"
        }
    }
}

/// Runs a short command line tool and returns its output, with a timeout so the UI never hangs.
enum Shell {
    private final class Box {
        var data = Data()
    }

    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 15,
                    extraEnvironment: [String: String]? = nil) throws -> ShellResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        if let extraEnvironment { extraEnvironment.forEach { env[$0.key] = $0.value } }
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            throw ShellError.launch("\(executable) — \(error.localizedDescription)")
        }
        // Close our copies of the write ends: the child holds the only ones it needs, and without
        // this readDataToEndOfFile() may never see EOF if the child outlives an unexpected state.
        outPipe.fileHandleForWriting.closeFile()
        errPipe.fileHandleForWriting.closeFile()

        let outBox = Box()
        let errBox = Box()
        let group = DispatchGroup()
        let readQueue = DispatchQueue.global(qos: .utility)
        group.enter()
        readQueue.async {
            outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        readQueue.async {
            errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            process.waitUntilExit()
            done.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if done.wait(timeout: .now() + 1) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = done.wait(timeout: .now() + 1)
            }
            _ = group.wait(timeout: .now() + 1)
            let command = ([executable] + arguments).joined(separator: " ")
            throw ShellError.timedOut(command)
        }
        _ = group.wait(timeout: .now() + 2)
        let status = process.terminationStatus
        let stdout = String(data: outBox.data, encoding: .utf8) ?? ""
        let stderr = String(data: errBox.data, encoding: .utf8) ?? ""
        return ShellResult(status: status, stdout: stdout, stderr: stderr)
    }
}
