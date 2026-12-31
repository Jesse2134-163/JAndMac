import Darwin
import Foundation

struct DeviceScanResult {
    let serials: [String]
    let unauthorized: [String]
    let offline: [String]
}

struct AdbScan {
    let devices: [DeviceInfo]
    let unauthorized: [String]
    let offline: [String]
}

enum DeviceError: LocalizedError {
    case adbFailed(String)
    case installFailed(String)
    case reverseFailed(String)
    case launchFailed(String)
    case tokenPushFailed(String)
    case sessionAckFailed(String)
    case sessionCleanupFailed(String)
    case retryExhaustedReadFailed(String)
    case retryExhaustedRemoveFailed(String)

    var errorDescription: String? {
        switch self {
        case .adbFailed(let text): return "adb 执行失败：\(text)"
        case .installFailed(let text): return "APK 安装失败：\(text)"
        case .reverseFailed(let text): return "adb reverse 失败：\(text)"
        case .launchFailed(let text): return "启动手机端失败：\(text)"
        case .tokenPushFailed(let text): return "推送会话凭据失败：\(text)"
        case .sessionAckFailed(let text): return "读取手机端确认失败：\(text)"
        case .sessionCleanupFailed(let text): return "清理手机端会话文件失败：\(text)"
        case .retryExhaustedReadFailed(let text): return "读取手机端认证重试耗尽通知失败：\(text)"
        case .retryExhaustedRemoveFailed(let text): return "删除手机端认证重试耗尽通知失败：\(text)"
        }
    }
}

enum DeviceManager {
    static let package = "dev.jandmac"
    static let activity = "dev.jandmac/.MainActivity"
    static let defaultPort = 27183

    // Frozen M5-007D remote session paths (app-specific external dir). Fixed constants only;
    // no user input is ever interpolated into adb arguments or shell commands.
    static let appFilesDir = "/sdcard/Android/data/dev.jandmac/files"
    static let sessionTokenPath = appFilesDir + "/.jandmac-session"
    static let sessionAckPath = appFilesDir + "/.jandmac-session.ack"
    static let sessionRetryExhaustedPath = appFilesDir + "/.jandmac-session.retry-exhausted"

    private static func compact(_ result: ShellResult) -> String {
        let text = result.combined.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "exit \(result.status)" : text
    }

    private static func runAdb(_ adb: URL, _ arguments: [String], timeout: TimeInterval) throws -> ShellResult {
        do {
            // ADB_MDNS=0: the mDNS backend is known to stall adb client startup for seconds on
            // some Macs; we only talk to USB devices, so discovery is pure overhead.
            return try Shell.run(adb.path, arguments, timeout: timeout,
                                 extraEnvironment: ["ADB_MDNS": "0", "ADB_MDNS_AUTO_CONNECT": "0"])
        } catch {
            throw DeviceError.adbFailed(error.localizedDescription)
        }
    }

    /// Whether the shared adb server is currently carrying a live session or tunnel.
    enum AdbServerUse: Equatable {
        case idle
        case active(String)
        case unknown(String)
    }

    private static func hasNonEmptyLine(_ text: String) -> Bool {
        text.split(whereSeparator: { $0.isNewline })
            .contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// True when something is LISTENing on the loopback TCP port (the Host binds 127.0.0.1:27183
    /// for a live session). Uses `lsof` instead of connecting: a probe connection would be
    /// accepted by the Host as a new peer and could disturb the live session. When the state
    /// cannot be verified (lsof hung or failed), the port is treated as busy.
    static func isLocalPortListening(port: Int) -> Bool {
        guard let result = try? Shell.run("/usr/sbin/lsof",
                                          ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"], timeout: 2) else {
            return true
        }
        // lsof exits 1 with no output when nothing matches; any other non-zero is a failed check.
        if result.status != 0 && result.status != 1 { return true }
        return hasNonEmptyLine(result.stdout)
    }

    /// Snapshot of other users of the shared adb server. Killing the server tears down every
    /// reverse/forward tunnel it hosts — including a JAndMac session started by another GUI
    /// instance, a script, or an external tool — so a restart is only allowed when this is
    /// definitively `.idle`. `.unknown` (timeouts, unexpected command failures) is never treated
    /// as idle.
    ///
    /// Checks, cheapest and most independent of adb first:
    /// 1. a local Host listening on the session port (live JAndMac session),
    /// 2. `adb forward --list` (global forward tunnels),
    /// 3. `adb -s <serial> reverse --list` for every known device (reverse tunnels).
    static func serverUse(adb: URL, serials: [String], port: Int = defaultPort) -> AdbServerUse {
        if isLocalPortListening(port: port) {
            return .active("Host 正在监听 tcp:\(port)")
        }
        var unknownReason: String?
        if let result = try? runAdb(adb, ["forward", "--list"], timeout: 3) {
            if result.status == 0 {
                if hasNonEmptyLine(result.stdout) { return .active("存在 adb forward 隧道") }
            } else {
                unknownReason = "adb forward --list 失败：\(compact(result))"
            }
        } else {
            unknownReason = "adb forward --list 超时"
        }
        let knownSerials = serials.filter { !$0.isEmpty }
        if knownSerials.isEmpty {
            // Without a cached serial `adb reverse --list` only succeeds when exactly one device
            // is attached; non-empty output still proves a tunnel exists (any error stays unknown).
            if let result = try? runAdb(adb, ["reverse", "--list"], timeout: 3) {
                if result.status == 0 {
                    if hasNonEmptyLine(result.stdout) { return .active("存在 adb reverse 隧道") }
                } else if unknownReason == nil {
                    unknownReason = "adb reverse --list 失败：\(compact(result))"
                }
            } else if unknownReason == nil {
                unknownReason = "adb reverse --list 超时"
            }
        }
        for serial in knownSerials {
            if let result = try? runAdb(adb, ["-s", serial, "reverse", "--list"], timeout: 3) {
                if result.status == 0 {
                    if hasNonEmptyLine(result.stdout) { return .active("存在 adb reverse 隧道（\(serial)）") }
                } else if unknownReason == nil {
                    unknownReason = "adb reverse --list 失败：\(compact(result))"
                }
            } else if unknownReason == nil {
                unknownReason = "adb reverse --list 超时"
            }
        }
        if let unknownReason { return .unknown(unknownReason) }
        return .idle
    }

    /// Runs `adb devices` and splits authorized / unauthorized / offline devices.
    /// USB enumeration can transiently stall adb (video streaming + installs keep the bus busy),
    /// so a timeout/failure is retried once before it is reported.
    ///
    /// `allowServerRestart` must stay false for background polling: killing the shared adb server
    /// from the 1.5 s device poll silently cut external sessions/tunnels while USB video load made
    /// `adb devices` slow. Only an explicit user-initiated refresh may request a restart, and even
    /// then it happens only when `serverUse` proves the server is idle; otherwise the scan is
    /// retried and the thrown error explains why the restart was skipped.
    static func scanSerials(adb: URL, serials: [String] = [], allowServerRestart: Bool = false,
                            port: Int = defaultPort) throws -> DeviceScanResult {
        var lastError: Error?
        var restartNote = ""
        for attempt in 0..<2 {
            do {
                return try parseSerials(runAdb(adb, ["devices"], timeout: 8))
            } catch {
                lastError = error
                if attempt == 0 {
                    if allowServerRestart {
                        switch serverUse(adb: adb, serials: serials, port: port) {
                        case .idle:
                            _ = try? Shell.run(adb.path, ["kill-server"], timeout: 5,
                                               extraEnvironment: ["ADB_MDNS": "0", "ADB_MDNS_AUTO_CONNECT": "0"])
                        case .active(let reason):
                            restartNote = "（检测到 \(reason)，已跳过重启 adb 服务）"
                        case .unknown(let reason):
                            restartNote = "（无法确认 adb 服务空闲：\(reason)，已跳过重启 adb 服务）"
                        }
                    }
                    usleep(300_000)
                }
            }
        }
        if let lastError {
            let base: String
            if case DeviceError.adbFailed(let text) = lastError { base = text }
            else { base = lastError.localizedDescription }
            throw DeviceError.adbFailed(base + restartNote)
        }
        throw DeviceError.adbFailed("adb devices 未知错误")
    }


    /// Parses `adb devices` output, splitting authorized / unauthorized / offline devices.
    static func parseSerials(_ result: ShellResult) throws -> DeviceScanResult {
        guard result.status == 0 else { throw DeviceError.adbFailed(compact(result)) }
        var serials: [String] = []
        var unauthorized: [String] = []
        var offline: [String] = []
        for rawLine in result.stdout.split(whereSeparator: { $0.isNewline }) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("List of devices") || line.hasPrefix("*") { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 2 else { continue }
            switch parts[1] {
            case "device": serials.append(parts[0])
            case "unauthorized": unauthorized.append(parts[0])
            default: offline.append(parts[0])
            }
        }
        return DeviceScanResult(serials: serials, unauthorized: unauthorized, offline: offline)
    }

    /// Reads model, Android version and screen metrics in one `adb shell` round trip.
    static func queryDetails(adb: URL, serial: String) -> DeviceInfo {
        let script = "getprop ro.product.manufacturer; getprop ro.product.model; getprop ro.build.version.release; getprop ro.build.version.sdk; wm size; wm density"
        guard let result = try? Shell.run(adb.path, ["-s", serial, "shell", script], timeout: 8) else {
            return fallbackInfo(serial: serial)
        }
        let lines = result.stdout.components(separatedBy: .newlines)
            .map { $0.replacingOccurrences(of: "\r", with: "").trimmingCharacters(in: .whitespacesAndNewlines) }
        func line(_ index: Int) -> String { index < lines.count ? lines[index] : "" }
        let manufacturer = line(0)
        let model = line(1)
        let release = line(2)
        let sdk = Int(line(3)) ?? 0

        let sizeLines = lines.filter { $0.lowercased().contains("size:") }
        let sizeText = (sizeLines.first { $0.lowercased().hasPrefix("override") } ?? sizeLines.first { $0.lowercased().hasPrefix("physical") } ?? sizeLines.first) ?? ""
        let sizeParts = sizeText.split(separator: ":").last?.trimmingCharacters(in: .whitespaces).split(separator: "x") ?? []
        let width = sizeParts.count == 2 ? Int(sizeParts[0]) ?? 0 : 0
        let height = sizeParts.count == 2 ? Int(sizeParts[1]) ?? 0 : 0

        let densityLines = lines.filter { $0.lowercased().contains("density:") }
        let densityText = (densityLines.first { $0.lowercased().hasPrefix("override") } ?? densityLines.first { $0.lowercased().hasPrefix("physical") } ?? densityLines.first) ?? ""
        let densityValue = densityText.split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? ""
        let density = Int(densityValue) ?? 0

        return DeviceInfo(serial: serial, manufacturer: manufacturer, model: model.isBlank ? serial : model,
                          androidRelease: release, sdk: sdk, pixelWidth: width, pixelHeight: height,
                          densityDpi: density)
    }

    private static func fallbackInfo(serial: String) -> DeviceInfo {
        DeviceInfo(serial: serial, manufacturer: "", model: serial, androidRelease: "", sdk: 0,
                   pixelWidth: 0, pixelHeight: 0, densityDpi: 0)
    }

    /// Always reinstalls: adb install is fast over USB and guarantees the phone runs the bundled APK.
    static func install(adb: URL, serial: String, apk: URL) throws {
        let result = try runAdb(adb, ["-s", serial, "install", "-r", "-d", apk.path], timeout: 90)
        let output = compact(result)
        guard result.status == 0, output.contains("Success") else {
            throw DeviceError.installFailed(output)
        }
    }

    static func setupReverse(adb: URL, serial: String, port: Int = defaultPort) throws {
        let result = try runAdb(adb, ["-s", serial, "reverse", "tcp:\(port)", "tcp:\(port)"], timeout: 8)
        guard result.status == 0 else { throw DeviceError.reverseFailed(compact(result)) }
    }

    static func removeReverse(adb: URL, serial: String, port: Int = defaultPort) {
        _ = try? Shell.run(adb.path, ["-s", serial, "reverse", "--remove", "tcp:\(port)"], timeout: 5)
    }

    /// Force-stops any old phone view and launches the new one with the port extra.
    static func launchApp(adb: URL, serial: String, port: Int = defaultPort) throws {
        let result = try runAdb(adb, ["-s", serial, "shell", "am", "start", "-S", "-W", "-n", activity, "--ei", "port", "\(port)"], timeout: 25)
        let output = compact(result)
        let lower = output.lowercased()
        guard result.status == 0, !lower.contains("error") , !lower.contains("exception") else {
            throw DeviceError.launchFailed(output)
        }
    }

    static func forceStop(adb: URL, serial: String) {
        _ = try? Shell.run(adb.path, ["-s", serial, "shell", "am", "force-stop", package], timeout: 6)
    }

    /// Pushes the local Token file to the fixed Android app-specific path. A successful exit
    /// only means adb copied the bytes; it never substitutes for the Android ACK.
    static func pushTokenFile(adb: URL, serial: String, localPath: String) throws {
        guard !serial.isEmpty else { throw DeviceError.tokenPushFailed("设备序列号为空") }
        guard !localPath.isEmpty, FileManager.default.fileExists(atPath: localPath) else {
            throw DeviceError.tokenPushFailed("本地凭据文件不存在")
        }
        // The app-specific external directory may not exist on a fresh install; fixed path only.
        _ = try? runAdb(adb, ["-s", serial, "shell", "mkdir", "-p", appFilesDir], timeout: 8)
        let result = try runAdb(adb, ["-s", serial, "push", localPath, sessionTokenPath], timeout: 20)
        guard result.status == 0 else {
            throw DeviceError.tokenPushFailed(compact(result))
        }
    }

    /// Reads the raw ACK file content, or nil when the file does not exist yet (poll again).
    /// Any other adb failure is thrown so the caller fails instead of pretending an absent ACK.
    static func readSessionAck(adb: URL, serial: String) throws -> String? {
        guard !serial.isEmpty else { throw DeviceError.sessionAckFailed("设备序列号为空") }
        let result = try runAdb(adb, ["-s", serial, "shell", "cat", sessionAckPath], timeout: 8)
        if result.status == 0 { return result.stdout }
        let text = compact(result)
        let lower = text.lowercased()
        if lower.contains("no such file") || lower.contains("does not exist") || lower.contains("not found") {
            return nil
        }
        throw DeviceError.sessionAckFailed(text)
    }

    /// Removes Token/ACK/reserved retry-exhausted files from the fixed remote path.
    /// Throws on non-zero adb exit; callers log the non-sensitive error and never claim success.
    static func removeSessionFiles(adb: URL, serial: String) throws {
        guard !serial.isEmpty else { throw DeviceError.sessionCleanupFailed("设备序列号为空") }
        let result = try runAdb(adb, ["-s", serial, "shell", "rm", "-f",
                                      sessionTokenPath, sessionAckPath, sessionRetryExhaustedPath], timeout: 8)
        guard result.status == 0 else {
            throw DeviceError.sessionCleanupFailed(compact(result))
        }
    }

    /// Returns true only when the failed `cat` output explicitly names the exact target file
    /// together with a missing-file reason, e.g.
    /// `cat: /sdcard/.../.jandmac-session.retry-exhausted: No such file or directory`.
    /// Generic adb transport errors such as `error: device 'X' not found` or
    /// `error: device offline` do not mention the target path and therefore never match.
    private static func isExplicitMissingTargetFile(_ result: ShellResult, path: String) -> Bool {
        let lower = result.combined.lowercased()
        let target = path.lowercased()
        guard lower.contains(target) else { return false }
        let markers = [
            target + ": no such file or directory",
            target + ": no such file",
            target + ": does not exist",
        ]
        return markers.contains { lower.contains($0) }
    }

    /// Reads the raw retry-exhausted notice file, or nil when the file does not exist.
    /// Content is returned verbatim (never trimmed or normalized); validation belongs to
    /// `RetryExhaustedValidator`. Only an explicit "target path: missing" cat error yields nil;
    /// adb transport errors (device not found/offline, timeouts, permission errors, ...) are
    /// always thrown so callers never mistake a broken adb for an absent notice. The content is
    /// never logged here.
    static func readRetryExhausted(adb: URL, serial: String) throws -> String? {
        guard !serial.isEmpty else { throw DeviceError.retryExhaustedReadFailed("设备序列号为空") }
        let result: ShellResult
        do {
            result = try runAdb(adb, ["-s", serial, "shell", "cat", sessionRetryExhaustedPath], timeout: 8)
        } catch {
            throw DeviceError.retryExhaustedReadFailed(error.localizedDescription)
        }
        if result.status == 0 { return result.stdout }
        if isExplicitMissingTargetFile(result, path: sessionRetryExhaustedPath) {
            return nil
        }
        throw DeviceError.retryExhaustedReadFailed(compact(result))
    }

    /// Deletes only the retry-exhausted notice file. Token and ACK files are never touched,
    /// `removeSessionFiles()` is not used, and removing an already-absent file succeeds
    /// idempotently through `rm -f`'s zero exit status. Any non-zero exit (including adb
    /// transport errors such as device not found/offline) or command failure is thrown.
    static func removeRetryExhaustedFile(adb: URL, serial: String) throws {
        guard !serial.isEmpty else { throw DeviceError.retryExhaustedRemoveFailed("设备序列号为空") }
        let result: ShellResult
        do {
            result = try runAdb(adb, ["-s", serial, "shell", "rm", "-f", sessionRetryExhaustedPath], timeout: 8)
        } catch {
            throw DeviceError.retryExhaustedRemoveFailed(error.localizedDescription)
        }
        guard result.status == 0 else {
            throw DeviceError.retryExhaustedRemoveFailed(compact(result))
        }
    }

    /// Best-effort cleanup after an unexpected host exit / disconnect.
    /// Returns a non-sensitive warning when remote session files could not be removed, nil otherwise.
    @discardableResult
    static func cleanup(adb: URL, serial: String, port: Int = defaultPort) -> String? {
        guard !serial.isEmpty else { return nil }
        forceStop(adb: adb, serial: serial)
        removeReverse(adb: adb, serial: serial, port: port)
        do {
            try removeSessionFiles(adb: adb, serial: serial)
            return nil
        } catch {
            return "清理手机端会话文件失败：\(error.localizedDescription)"
        }
    }
}

/// Strict ACK validation: ACK content must be exactly `sessionID + "\n"`.
enum SessionAckValidator {
    static func matches(_ ack: String, sessionID: String) -> Bool {
        guard TokenFileTransfer.isValidSessionID(sessionID) else { return false }
        return ack == sessionID + "\n"
    }
}

/// Strict retry-exhausted validation: content must be exactly `sessionID + "\n"` in UTF-8,
/// 17 bytes total, with no trimming, BOM, CRLF or extra characters.
enum RetryExhaustedValidator {
    static func matches(content: String, sessionID: String) -> Bool {
        guard TokenFileTransfer.isValidSessionID(sessionID) else { return false }
        let contentBytes = Array(content.utf8)
        let expected = Array((sessionID + "\n").utf8)
        guard contentBytes.count == 17, contentBytes.count == expected.count else { return false }
        return contentBytes == expected
    }
}

enum SessionAckPollResult: Equatable {
    case confirmed
    case timeout
    case cancelled
    case mismatch
    case readFailed(String)
}

/// Polls the Android ACK file every 250 ms up to 10 s using the monotonic clock.
enum SessionAckPoller {
    static let interval: TimeInterval = 0.25
    static let timeout: TimeInterval = 10

    static func wait(adb: URL, serial: String, sessionID: String,
                     timeout: TimeInterval = SessionAckPoller.timeout,
                     interval: TimeInterval = SessionAckPoller.interval,
                     clock: () -> Double = GuiClock.now,
                     isCancelled: () -> Bool = { false }) -> SessionAckPollResult {
        let deadline = clock() + timeout
        while true {
            if isCancelled() { return .cancelled }
            do {
                if let raw = try DeviceManager.readSessionAck(adb: adb, serial: serial) {
                    return SessionAckValidator.matches(raw, sessionID: sessionID) ? .confirmed : .mismatch
                }
            } catch {
                return .readFailed(error.localizedDescription)
            }
            let remaining = deadline - clock()
            if remaining <= 0 { return .timeout }
            let sleepSeconds = min(max(interval, 0.001), remaining)
            usleep(useconds_t(sleepSeconds * 1_000_000))
        }
    }
}

enum TokenFileTransferError: LocalizedError {
    case invalidSessionID
    case localFileFailed(String)
    case localCleanupFailed(String)
    /// The main operation failed AND deleting the local temp Token file also failed. Both
    /// failures are reported together; neither message ever contains Token material.
    case operationAndCleanupFailed(operation: String, cleanup: String)

    var errorDescription: String? {
        switch self {
        case .invalidSessionID: return "会话标识无效"
        case .localFileFailed(let text): return "无法创建本地会话凭据文件：\(text)"
        case .localCleanupFailed(let text): return "无法删除本地会话凭据文件：\(text)"
        case .operationAndCleanupFailed(let operation, let cleanup):
            return "\(operation)；同时无法删除本地会话凭据文件：\(cleanup)"
        }
    }
}

/// Local 0600 temporary Token file handling. Token contents never enter argv, env vars, logs or
/// error strings; only the file path is passed to `adb push`.
enum TokenFileTransfer {
    static let localFileMode: mode_t = 0o600

    static func isValidSessionID(_ sessionID: String) -> Bool {
        let utf8 = Array(sessionID.utf8)
        guard utf8.count == 16 else { return false }
        return utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    /// Creates a fresh local file with mode 0600 holding the strict two-line Token format
    /// (`sessionID\n` + `tokenHex\n`). The transient byte buffer is zeroed before return.
    static func createLocalTokenFile(sessionID: String, token: SessionToken,
                                     directory: URL = FileManager.default.temporaryDirectory) throws -> URL {
        guard isValidSessionID(sessionID) else { throw TokenFileTransferError.invalidSessionID }
        let url = directory
            .appendingPathComponent("jandmac-token-\(UUID().uuidString).tmp")
        var bytes: [UInt8] = []
        bytes.reserveCapacity(82)
        bytes.append(contentsOf: sessionID.utf8)
        bytes.append(0x0A)
        bytes.append(contentsOf: token.hex.utf8)
        bytes.append(0x0A)
        defer {
            for i in bytes.indices { bytes[i] = 0 }
            bytes.removeAll(keepingCapacity: false)
        }
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, localFileMode)
        guard fd >= 0 else {
            throw TokenFileTransferError.localFileFailed(String(cString: strerror(errno)))
        }
        _ = fchmod(fd, localFileMode)
        let writeOK: Bool = bytes.withUnsafeBytes { raw -> Bool in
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
        var failureText: String?
        if !writeOK {
            failureText = String(cString: strerror(errno))
        } else if fsync(fd) != 0 {
            failureText = String(cString: strerror(errno))
        }
        close(fd)
        if let failureText {
            do {
                try removeLocalTokenFile(url)
            } catch {
                throw TokenFileTransferError.operationAndCleanupFailed(
                    operation: "无法创建本地会话凭据文件：\(failureText)",
                    cleanup: error.localizedDescription)
            }
            throw TokenFileTransferError.localFileFailed(failureText)
        }
        return url
    }

    /// Deletes the local temporary Token file; no-op when it is already gone.
    static func removeLocalTokenFile(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw TokenFileTransferError.localCleanupFailed(error.localizedDescription)
        }
    }

    /// Runs `body` with a fresh local Token file and ALWAYS attempts to delete the file
    /// afterwards, both on success and when `body` throws. Cleanup failure is never swallowed:
    /// - body success + cleanup failure -> `localCleanupFailed`
    /// - body failure + cleanup success -> the original body error is rethrown unchanged
    /// - body failure + cleanup failure -> `operationAndCleanupFailed` preserving both messages
    static func withLocalTokenFile<T>(sessionID: String, token: SessionToken,
                                      directory: URL = FileManager.default.temporaryDirectory,
                                      _ body: (URL) throws -> T) throws -> T {
        let url = try createLocalTokenFile(sessionID: sessionID, token: token, directory: directory)
        var bodyOutcome: Result<T, Error>
        do {
            bodyOutcome = .success(try body(url))
        } catch {
            bodyOutcome = .failure(error)
        }
        var cleanupFailure: String?
        do {
            try removeLocalTokenFile(url)
        } catch {
            cleanupFailure = error.localizedDescription
        }
        switch bodyOutcome {
        case .success(let value):
            if let cleanupFailure {
                throw TokenFileTransferError.localCleanupFailed(cleanupFailure)
            }
            return value
        case .failure(let bodyError):
            if let cleanupFailure {
                throw TokenFileTransferError.operationAndCleanupFailed(
                    operation: bodyError.localizedDescription, cleanup: cleanupFailure)
            }
            throw bodyError
        }
    }
}

private extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}
