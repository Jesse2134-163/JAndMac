import AppKit
import Combine
import CoreGraphics
import Foundation

enum PermissionsProbe {
    static func parse(_ output: String) -> HostPermissions {
        var screenRecording: Bool?
        var accessibility: Bool?
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("Screen Recording") {
                screenRecording = value(after: "Screen Recording", in: line)
            } else if line.hasPrefix("Accessibility") {
                accessibility = value(after: "Accessibility", in: line)
            }
        }
        return HostPermissions(screenRecording: screenRecording, accessibility: accessibility)
    }

    private static func value(after prefix: String, in line: String) -> Bool {
        let rest = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        return rest.hasPrefix("OK")
    }

    static func probe(hostBinary: URL) -> HostPermissions? {
        guard let result = try? Shell.run(hostBinary.path, ["doctor"], timeout: 7) else { return nil }
        let text = result.stdout.isEmpty ? result.stderr : result.stdout
        return parse(text)
    }
}

/// Everything the SwiftUI views observe. All @Published mutations happen on the main thread;
/// blocking work (adb, doctor, display reconfiguration) runs on `bg`.
final class AppState: ObservableObject {
    @Published var phase: AppPhase = .idle
    @Published var devices: [DeviceInfo] = []
    @Published var unauthorizedCount = 0
    @Published var offlineCount = 0
    @Published var selectedSerial: String = "" {
        didSet {
            guard selectedSerial != oldValue else { return }
            defaults.set(selectedSerial, forKey: "selectedSerial")
        }
    }
    @Published var mode: StreamMode = .extend {
        didSet {
            guard mode != oldValue else { return }
            defaults.set(mode.rawValue, forKey: "mode")
            if phase == .running, snapshot.phoneID != nil {
                applyArrangementNow(announce: true)
            }
        }
    }
    @Published var settings: StreamSettings = StreamSettings() {
        didSet {
            guard settings != oldValue else { return }
            saveSettings()
            if settings.hiDPI != oldValue.hiDPI || settings.scale != oldValue.scale {
                phoneSizes.removeValue(forKey: arrangementKey)
            }
        }
    }
    @Published var arrangements: [String: Arrangement] = [:] {
        didSet {
            guard arrangements != oldValue else { return }
            saveArrangements()
        }
    }
    @Published var phoneSizes: [String: CGSize] = [:] {
        didSet { savePhoneSizes() }
    }
    @Published var snapshot = DisplaySnapshot(mainBounds: .zero, phoneID: nil, phoneBounds: .zero, mirrored: false)
    @Published var logs: [LogLine] = []
    @Published var permissions = HostPermissions(screenRecording: nil, accessibility: nil)
    @Published private(set) var resources: AppResources

    private let defaults = UserDefaults.standard
    private let bg = DispatchQueue(label: "dev.jandmac.appstate", qos: .userInitiated)
    private let generationLock = NSLock()
    private var generation = 0
    private var timer: Timer?
    private var tick = 0
    private var hostProcess: HostProcess?
    private var activeSerial = ""
    private var deviceCache: [String: DeviceInfo] = [:]
    private var lastAdbError: String?
    private var lastAdbErrorLogged: Date?
    private var refreshingDevices = false
    private var refreshingDisplays = false
    private var refreshingPermissions = false
    private var lastPermissionsRefresh = Date.distantPast
    private var missingDeviceTicks = 0
    private var lastSeenPhoneID: CGDirectDisplayID?
    private var isDraggingPhone = false
    private var observer: NSObjectProtocol?

    init() {
        let d = UserDefaults.standard
        if let data = d.data(forKey: "streamSettings"),
           let decoded = try? JSONDecoder().decode(StreamSettings.self, from: data) {
            settings = decoded
        }
        if let raw = d.string(forKey: "mode"), let decoded = StreamMode(rawValue: raw) {
            mode = decoded
        }
        selectedSerial = d.string(forKey: "selectedSerial") ?? ""
        if let data = d.data(forKey: "displayArrangements"),
           let decoded = try? JSONDecoder().decode([String: Arrangement].self, from: data) {
            arrangements = decoded
        }
        if let stored = d.dictionary(forKey: "phonePointSizes") as? [String: [Double]] {
            var sizes: [String: CGSize] = [:]
            for (key, value) in stored where value.count == 2 && value[0] > 0 && value[1] > 0 {
                sizes[key] = CGSize(width: value[0], height: value[1])
            }
            phoneSizes = sizes
        }
        resources = ResourceLocator.locate()
        startMonitoring()
    }

    deinit {
        timer?.invalidate()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    // MARK: Derived state for views

    var currentDevice: DeviceInfo? {
        if !selectedSerial.isEmpty, let match = devices.first(where: { $0.serial == selectedSerial }) {
            return match
        }
        return devices.first
    }

    var arrangementKey: String {
        if let serial = currentDevice?.serial, !serial.isEmpty { return serial }
        return selectedSerial.isEmpty ? "__preview__" : selectedSerial
    }

    var mainSize: CGSize {
        let size = snapshot.mainBounds.size
        return size.width > 1 && size.height > 1 ? size : CGSize(width: 1512, height: 982)
    }

    /// Point size of the virtual display. While connected in extend mode this is the exact size
    /// macOS gave the display; otherwise it is the last known size or an estimate from `wm size`.
    var phoneSize: CGSize {
        if snapshot.phoneOnline, snapshot.phoneID != nil, !snapshot.mirrored,
           snapshot.phoneBounds.width > 1, snapshot.phoneBounds.height > 1 {
            return snapshot.phoneBounds.size
        }
        if let saved = phoneSizes[arrangementKey], saved.width > 1, saved.height > 1 {
            return saved
        }
        if let device = currentDevice, device.pixelWidth > 0, device.pixelHeight > 0 {
            let divisor = settings.hiDPI ? max(settings.scale, 1.0) : 1.0
            return CGSize(width: (Double(device.pixelWidth) / divisor).rounded(),
                          height: (Double(device.pixelHeight) / divisor).rounded())
        }
        return CGSize(width: 390, height: 844)
    }

    var effectiveArrangement: Arrangement {
        let fallback = DisplayArranger.defaultArrangement(phoneSize: phoneSize, mainSize: mainSize)
        let raw = arrangements[arrangementKey] ?? Arrangement(dx: Double(fallback.x), dy: Double(fallback.y))
        let constrained = DisplayArranger.constrainAndSnap(dx: CGFloat(raw.dx), dy: CGFloat(raw.dy),
                                                           phoneSize: phoneSize, mainSize: mainSize,
                                                           threshold: 0)
        return Arrangement(dx: Double(constrained.x), dy: Double(constrained.y))
    }

    var canStart: Bool { phase.canStart && resources.isReady && currentDevice != nil }
    var canEditSettings: Bool { phase.canStart }
    var canPickDevice: Bool { phase.canStart }
    var phoneOnline: Bool { snapshot.phoneOnline }

    // MARK: Monitoring

    private func startMonitoring() {
        let t = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in self?.onTick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            self?.refreshPermissions(force: true)
            self?.refreshDevices()
            self?.refreshDisplays()
        }
        refreshPermissions(force: true)
        refreshDevices()
        refreshDisplays()
    }

    private func onTick() {
        tick += 1
        refreshDisplays()
        if phase.canStart || phase == .running {
            refreshDevices()
        }
        refreshPermissions(force: false)
    }

    private func refreshDevices() {
        guard !refreshingDevices else { return }
        guard let adb = resources.adb else {
            if !devices.isEmpty { devices = [] }
            unauthorizedCount = 0
            offlineCount = 0
            return
        }
        refreshingDevices = true
        let cache = deviceCache
        // Killing the wedged adb server is only safe while no session/tunnel exists.
        let allowServerRestart: Bool
        if case .idle = phase { allowServerRestart = true }
        else if case .failed = phase { allowServerRestart = true }
        else { allowServerRestart = false }
        bg.async { [weak self] in
            let result: Result<AdbScan, Error>
            do {
                let scan = try DeviceManager.scanSerials(adb: adb, allowServerRestart: allowServerRestart)
                var nextCache = cache
                var infos: [DeviceInfo] = []
                for serial in scan.serials {
                    if let cached = nextCache[serial] {
                        infos.append(cached)
                    } else {
                        let info = DeviceManager.queryDetails(adb: adb, serial: serial)
                        nextCache[serial] = info
                        infos.append(info)
                    }
                }
                result = .success(AdbScan(devices: infos, unauthorized: scan.unauthorized, offline: scan.offline))
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshingDevices = false
                switch result {
                case .success(let scan): self.applyScan(scan)
                case .failure(let error): self.handleAdbError(error.localizedDescription)
                }
            }
        }
    }

    private func applyScan(_ scan: AdbScan) {
        let hadError = lastAdbError != nil
        lastAdbError = nil
        devices = scan.devices
        unauthorizedCount = scan.unauthorized.count
        offlineCount = scan.offline.count
        for device in scan.devices { deviceCache[device.serial] = device }
        if hadError {
            appendLog(.system, "Android 设备检测已恢复")
        }

        let serials = scan.devices.map(\.serial)
        if selectedSerial.isEmpty || !serials.contains(selectedSerial) {
            selectedSerial = serials.first ?? ""
        }

        if phase == .running, !activeSerial.isEmpty {
            if serials.contains(activeSerial) {
                missingDeviceTicks = 0
            } else {
                missingDeviceTicks += 1
                if missingDeviceTicks >= 2 {
                    missingDeviceTicks = 0
                    appendLog(.error, "设备 \(activeSerial) 已断开连接")
                    stop(reason: "设备已断开，已停止投屏")
                }
            }
        } else {
            missingDeviceTicks = 0
        }
    }

    private func handleAdbError(_ message: String) {
        // Scans run every 1.5 s; a flaky USB moment must not spam the log. Log the first
        // occurrence immediately, then at most once per 60 s while it persists. This is a
        // transient, self-healing condition (the scan restarts the wedged adb server and
        // retries), so it is a warning, not an error — red would read as a real failure.
        if lastAdbError == message {
            if Date().timeIntervalSince(lastAdbErrorLogged ?? .distantPast) < 60 { return }
        }
        lastAdbError = message
        lastAdbErrorLogged = Date()
        appendLog(.warning, "Android 设备检测超时：adb 服务无响应，已自动重启并重试")
    }

    private func refreshDisplays() {
        guard !refreshingDisplays else { return }
        refreshingDisplays = true
        bg.async { [weak self] in
            let snap = DisplayArranger.snapshot()
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshingDisplays = false
                self.handleSnapshot(snap)
            }
        }
    }

    private func handleSnapshot(_ snap: DisplaySnapshot) {
        snapshot = snap

        if snap.phoneOnline, snap.phoneID != nil, !snap.mirrored,
           let serial = currentDevice?.serial,
           snap.phoneBounds.width > 1, snap.phoneBounds.height > 1 {
            let size = snap.phoneBounds.size
            if phoneSizes[serial] != size {
                var next = phoneSizes
                next[serial] = size
                phoneSizes = next
            }
        }

        if let id = snap.phoneID {
            if lastSeenPhoneID != id {
                lastSeenPhoneID = id
                // While the user is dragging the phone we must not move the real display under
                // their cursor; endPhoneDrag() applies the final position instead.
                if phase == .running, !isDraggingPhone {
                    applyArrangementNow(announce: false)
                }
            }
        } else {
            lastSeenPhoneID = nil
        }
    }

    private func refreshPermissions(force: Bool) {
        guard let host = resources.hostBinary else { return }
        guard !refreshingPermissions else { return }
        let now = Date()
        if !force, permissions.screenRecording != nil, now.timeIntervalSince(lastPermissionsRefresh) < 5 { return }
        refreshingPermissions = true
        bg.async { [weak self] in
            let probed = PermissionsProbe.probe(hostBinary: host)
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshingPermissions = false
                self.lastPermissionsRefresh = Date()
                if let probed { self.permissions = probed }
            }
        }
    }

    func selectDevice(_ serial: String) {
        guard phase.canStart else { return }
        selectedSerial = serial
    }

    func refreshNow() {
        refreshDevices()
        refreshDisplays()
        refreshPermissions(force: true)
    }

    // MARK: Start / stop

    func start() {
        guard phase.canStart else { return }
        guard resources.isReady, let host = resources.hostBinary, let adb = resources.adb, let apk = resources.apk else {
            let message = resources.problems.joined(separator: "；")
            phase = .failed("运行资源不完整")
            appendLog(.error, message)
            return
        }
        guard let device = currentDevice else {
            phase = .failed("未检测到设备")
            if unauthorizedCount > 0 {
                appendLog(.error, "检测到 Android 设备但尚未授权 USB 调试，请在手机上允许调试后重试")
            } else {
                appendLog(.error, "未检测到 Android 设备，请通过 USB 连接并开启 USB 调试")
            }
            return
        }
        if selectedSerial != device.serial { selectedSerial = device.serial }
        activeSerial = device.serial
        missingDeviceTicks = 0
        lastSeenPhoneID = nil
        let attempt = bumpGeneration()
        let settingsCopy = settings
        let mirrorCopy = mode == .mirror
        phase = .starting("检查权限…")
        appendLog(.system, "开始投屏：\(device.displayName)（\(device.serial)），\(settingsCopy.summary)，\(mode.title)模式")
        bg.async { [weak self] in
            self?.runStart(attempt: attempt, host: host, adb: adb, apk: apk,
                           serial: device.serial, settings: settingsCopy, mirror: mirrorCopy)
        }
    }

    private func runStart(attempt: Int, host: URL, adb: URL, apk: URL, serial: String, settings: StreamSettings, mirror: Bool) {
        guard isCurrent(attempt) else { return }
        guard let perms = PermissionsProbe.probe(hostBinary: host) else {
            finishStartFailure(attempt, "无法运行 JAndMac Host 自检")
            return
        }
        guard isCurrent(attempt) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(attempt) else { return }
            self.permissions = perms
        }
        if !perms.allGranted {
            let screen = perms.screenRecording == true ? "已授权" : "未授权"
            let accessibility = perms.accessibility == true ? "已授权" : "未授权"
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrent(attempt) else { return }
                self.phase = .failed("需要授予 JAndMac Host 权限")
                self.appendLog(.error, "缺少权限：屏幕录制 \(screen)，辅助功能 \(accessibility)")
                self.appendLog(.system, "点击“请求权限”，在系统设置中为 JAndMac Host 打开对应开关后重新开始投屏。")
            }
            return
        }

        guard isCurrent(attempt) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(attempt) else { return }
            self.phase = .starting("正在启动 Host…")
        }

        let proc = HostProcess()
        var accepted = false
        DispatchQueue.main.sync {
            if self.isCurrent(attempt) {
                self.hostProcess = proc
                accepted = true
            }
        }
        guard accepted else { return }
        do {
            try proc.start(
                executable: host,
                arguments: settings.hostArguments(mirror: mirror),
                onLine: { [weak self, weak proc] line in
                    guard let self, let proc, self.hostProcess === proc else { return }
                    self.appendLog(line.contains("ERROR") ? .error : .host, line)
                },
                onExit: { [weak self, weak proc] status in
                    guard let self, let proc else { return }
                    self.hostExited(proc, status: status)
                }
            )
        } catch {
            finishStartFailure(attempt, "无法启动 Host：\(error.localizedDescription)", proc: proc)
            return
        }

        usleep(300_000)
        guard isCurrent(attempt) else { abortStart(proc: proc, adb: adb, serial: serial); return }
        guard proc.isRunning else {
            finishStartFailure(attempt, "Host 启动后立即退出，请确认已授予 JAndMac Host 权限并查看日志", proc: proc, adb: adb, serial: serial)
            return
        }

        postPhase(attempt, "正在安装手机端 APK…")
        do {
            try DeviceManager.install(adb: adb, serial: serial, apk: apk)
        } catch {
            finishStartFailure(attempt, error.localizedDescription, proc: proc, adb: adb, serial: serial)
            return
        }
        guard isCurrent(attempt) else { abortStart(proc: proc, adb: adb, serial: serial); return }
        postLog(attempt, .system, "APK 已安装 / 更新")

        postPhase(attempt, "正在建立 USB 反向通道…")
        do {
            try DeviceManager.setupReverse(adb: adb, serial: serial)
        } catch {
            finishStartFailure(attempt, error.localizedDescription, proc: proc, adb: adb, serial: serial)
            return
        }
        guard isCurrent(attempt) else { abortStart(proc: proc, adb: adb, serial: serial); return }

        postPhase(attempt, "正在启动手机端…")
        do {
            try DeviceManager.launchApp(adb: adb, serial: serial)
        } catch {
            finishStartFailure(attempt, error.localizedDescription, proc: proc, adb: adb, serial: serial)
            return
        }
        guard isCurrent(attempt) else { abortStart(proc: proc, adb: adb, serial: serial); return }

        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(attempt) else { return }
            self.phase = .running
            self.appendLog(.success, "投屏已启动。可拖动右侧画布中的手机调整位置。")
            self.refreshDevices()
            self.refreshDisplays()
            // The virtual display usually appears while phase was still .starting (auto-apply is
            // deferred to .running so it cannot fight the host's display creation); place it now.
            self.applyArrangementNow(announce: false)
        }
    }

    func stop(reason: String? = nil) {
        guard phase.isActive, phase != .stopping else { return }
        invalidateGeneration()
        let proc = hostProcess
        hostProcess = nil
        let serial = activeSerial.isEmpty ? (currentDevice?.serial ?? "") : activeSerial
        let adb = resources.adb
        phase = .stopping
        bg.async { [weak self] in
            if let adb, !serial.isEmpty { DeviceManager.cleanup(adb: adb, serial: serial) }
            proc?.stop(timeout: 4)
            DispatchQueue.main.async {
                guard let self else { return }
                if self.phase == .stopping {
                    self.phase = .idle
                    self.appendLog(.system, reason ?? "已停止投屏")
                }
                self.refreshDevices()
                self.refreshDisplays()
            }
        }
    }

    /// Called by the AppDelegate on quit: blocks briefly and leaves no phone activity, reverse port
    /// or virtual display behind.
    func cleanupForTermination() {
        invalidateGeneration()
        let proc = hostProcess
        hostProcess = nil
        let serial = activeSerial.isEmpty ? (currentDevice?.serial ?? "") : activeSerial
        if let adb = resources.adb, !serial.isEmpty {
            DeviceManager.cleanup(adb: adb, serial: serial)
        }
        proc?.stop(timeout: 3)
        phase = .idle
    }

    private func hostExited(_ proc: HostProcess, status: Int32) {
        guard hostProcess === proc else { return }
        guard phase == .running || isStartingPhase else { return }
        hostProcess = nil
        invalidateGeneration()
        let adb = resources.adb
        let serial = activeSerial
        phase = .failed("Host 进程已退出（\(status)）")
        appendLog(.error, "Host 进程意外退出（退出码 \(status)）。请查看日志或重新开始投屏。")
        if let adb, !serial.isEmpty {
            bg.async { DeviceManager.cleanup(adb: adb, serial: serial) }
        }
    }

    private func finishStartFailure(_ attempt: Int, _ message: String, proc: HostProcess? = nil,
                                    adb: URL? = nil, serial: String? = nil) {
        if let adb, let serial, !serial.isEmpty {
            DeviceManager.cleanup(adb: adb, serial: serial)
        }
        proc?.stop(timeout: 3)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(attempt) else { return }
            if let proc, self.hostProcess === proc { self.hostProcess = nil }
            self.phase = .failed(message)
            self.appendLog(.error, message)
        }
    }

    private func abortStart(proc: HostProcess?, adb: URL?, serial: String) {
        if let adb, !serial.isEmpty { DeviceManager.cleanup(adb: adb, serial: serial) }
        proc?.stop(timeout: 2)
    }

    private func postPhase(_ attempt: Int, _ text: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(attempt), self.phase != .stopping else { return }
            self.phase = .starting(text)
        }
    }

    private func postLog(_ attempt: Int, _ kind: LogLine.Kind, _ text: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(attempt) else { return }
            self.appendLog(kind, text)
        }
    }

    private var isStartingPhase: Bool {
        if case .starting = phase { return true }
        return false
    }

    private func bumpGeneration() -> Int {
        generationLock.lock(); defer { generationLock.unlock() }
        generation += 1
        return generation
    }

    private func invalidateGeneration() {
        generationLock.lock(); generation += 1; generationLock.unlock()
    }

    private func isCurrent(_ attempt: Int) -> Bool {
        generationLock.lock(); defer { generationLock.unlock() }
        return generation == attempt
    }

    // MARK: Arrangement actions

    func movePhone(to raw: CGPoint) {
        let point = DisplayArranger.constrainAndSnap(dx: raw.x, dy: raw.y, phoneSize: phoneSize,
                                                     mainSize: mainSize, threshold: 12)
        let key = arrangementKey
        let next = Arrangement(dx: Double(point.x), dy: Double(point.y))
        if arrangements[key] != next {
            var updated = arrangements
            updated[key] = next
            arrangements = updated
        }
    }

    func beginPhoneDrag() {
        isDraggingPhone = true
    }

    func endPhoneDrag() {
        guard isDraggingPhone else { return }
        isDraggingPhone = false
        if phase == .running, snapshot.phoneID != nil {
            applyArrangementNow(announce: false)
        }
    }

    func resetArrangement() {
        let point = DisplayArranger.defaultArrangement(phoneSize: phoneSize, mainSize: mainSize)
        var updated = arrangements
        updated[arrangementKey] = Arrangement(dx: Double(point.x), dy: Double(point.y))
        arrangements = updated
        if phase == .running, snapshot.phoneID != nil {
            applyArrangementNow(announce: true)
        }
    }

    private func applyArrangementNow(announce: Bool) {
        guard let phoneID = snapshot.phoneID else { return }
        let arrangement = effectiveArrangement
        let streamMode = mode
        bg.async { [weak self] in
            do {
                try DisplayArranger.apply(mode: streamMode, phoneID: phoneID,
                                          dx: arrangement.dx, dy: arrangement.dy)
                if announce {
                    DispatchQueue.main.async {
                        self?.appendLog(.success, "已应用\(streamMode.title)模式显示器布局")
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self?.appendLog(.error, "应用显示器布局失败：\(error.localizedDescription)")
                }
            }
            DispatchQueue.main.async { self?.refreshDisplays() }
        }
    }

    // MARK: Permissions / misc actions

    func requestPermissions() {
        guard let host = resources.hostBinary else {
            appendLog(.error, "找不到 JAndMac Host，无法请求权限")
            return
        }
        appendLog(.system, "正在请求系统权限：屏幕录制 + 辅助功能（授权对象为 JAndMac Host）")
        bg.async { [weak self] in
            let result = try? Shell.run(host.path, ["request-permissions"], timeout: 10)
            DispatchQueue.main.async {
                guard let self else { return }
                if let result, result.status != 0 {
                    self.appendLog(.error, "请求权限失败：\(result.combined.trimmingCharacters(in: .whitespacesAndNewlines))")
                } else {
                    self.appendLog(.system, "系统权限请求已触发。请在“系统设置 → 隐私与安全性”中打开 JAndMac Host 的开关。")
                }
                self.refreshPermissions(force: true)
            }
        }
    }

    func openPrivacyPane(_ permission: AppPermission) {
        let address = "x-apple.systempreferences:com.apple.preference.security?\(permission.rawValue)"
        if let url = URL(string: address) {
            NSWorkspace.shared.open(url)
        }
    }

    func openLogFile() {
        let url = HostProcess.defaultLogURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func clearLogs() {
        logs.removeAll()
    }

    func appendLog(_ kind: LogLine.Kind, _ text: String) {
        let line = LogLine(time: Date(), text: text, kind: kind)
        logs.append(line)
        if logs.count > 800 {
            logs.removeFirst(logs.count - 800)
        }
    }

    // MARK: Persistence

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: "streamSettings")
        }
    }

    private func saveArrangements() {
        if let data = try? JSONEncoder().encode(arrangements) {
            defaults.set(data, forKey: "displayArrangements")
        }
    }

    private func savePhoneSizes() {
        var raw: [String: [Double]] = [:]
        for (key, size) in phoneSizes {
            raw[key] = [Double(size.width), Double(size.height)]
        }
        defaults.set(raw, forKey: "phonePointSizes")
    }
}
