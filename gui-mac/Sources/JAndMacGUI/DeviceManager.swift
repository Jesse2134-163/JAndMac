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

    var errorDescription: String? {
        switch self {
        case .adbFailed(let text): return "adb 执行失败：\(text)"
        case .installFailed(let text): return "APK 安装失败：\(text)"
        case .reverseFailed(let text): return "adb reverse 失败：\(text)"
        case .launchFailed(let text): return "启动手机端失败：\(text)"
        }
    }
}

enum DeviceManager {
    static let package = "dev.jandmac"
    static let activity = "dev.jandmac/.MainActivity"
    static let defaultPort = 27183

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

    /// Runs `adb devices` and splits authorized / unauthorized / offline devices.
    /// USB enumeration can transiently stall adb (video streaming + installs keep the bus busy),
    /// so a timeout/failure is retried once before it is reported.
    ///
    /// When `allowServerRestart` is set (only safe while NOT streaming: the reverse tunnel lives
    /// inside the adb server), a failed scan also restarts the server first — a wedged server
    /// (stalled USB transfer, device pulled mid-scan) otherwise blocks every later scan until
    /// reboot. The bundled adb is the same platform-tools version as a typical SDK install, so
    /// the restart heals both clients.
    static func scanSerials(adb: URL, allowServerRestart: Bool = false) throws -> DeviceScanResult {
        var lastError: Error?
        for attempt in 0..<2 {
            do {
                return try parseSerials(runAdb(adb, ["devices"], timeout: 8))
            } catch {
                lastError = error
                if attempt == 0 {
                    if allowServerRestart {
                        _ = try? Shell.run(adb.path, ["kill-server"], timeout: 5,
                                           extraEnvironment: ["ADB_MDNS": "0", "ADB_MDNS_AUTO_CONNECT": "0"])
                    }
                    usleep(300_000)
                }
            }
        }
        throw lastError ?? DeviceError.adbFailed("adb devices 未知错误")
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

    /// Best-effort cleanup after an unexpected host exit / disconnect.
    static func cleanup(adb: URL, serial: String, port: Int = defaultPort) {
        guard !serial.isEmpty else { return }
        forceStop(adb: adb, serial: serial)
        removeReverse(adb: adb, serial: serial, port: port)
    }
}

private extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}
