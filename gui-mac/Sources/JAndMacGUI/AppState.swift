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

/// Strict pre-Token start gate (M5-007D-02A-R1). Before a new session may generate a Token,
/// start the Host or launch the phone Activity, stale remote Token/ACK/retry-exhausted files
/// must be removed successfully. A cleanup failure aborts the start so an old ACK can never be
/// mistaken for the new session's ACK. `remove` is injectable for deterministic tests.
enum PreTokenPreparation {
    enum RemoteCleanupOutcome: Equatable {
        case ready
        case cleanupFailed(String)
        case cancelled
    }

    static func cleanRemoteSessionFiles(
        adb: URL, serial: String,
        shouldContinue: () -> Bool = { true },
        remove: (URL, String) throws -> Void = { adb, serial in
            try DeviceManager.removeSessionFiles(adb: adb, serial: serial)
        }
    ) -> RemoteCleanupOutcome {
        guard shouldContinue() else { return .cancelled }
        do {
            try remove(adb, serial)
        } catch {
            return .cleanupFailed("清理手机端旧会话文件失败：\(error.localizedDescription)")
        }
        return shouldContinue() ? .ready : .cancelled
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
    /// Device scans can block for up to two 8 s adb timeouts under USB video load; keeping them
    /// off `bg` prevents a slow scan from delaying stop/cleanup and display refreshes.
    private let scanQueue = DispatchQueue(label: "dev.jandmac.appstate.scan", qos: .utility)
    private let auth = GuiAuthSession()
    private var lastSyncedAuthState: GuiAuthState = .stopped
    private var authTimer: DispatchSourceTimer?
    private var timer: Timer?
    private var tick = 0
    private var hostProcess: HostProcess?
    private var activeSerial = ""
    private var deviceCache: [String: DeviceInfo] = [:]
    private var lastAdbError: String?
    private var lastAdbErrorLogged: Date?
    private var refreshingDevices = false
    /// Set when the user clicks “重新检查” while a slow scan is already in flight; the explicit
    /// refresh (the only path allowed to restart the adb server) runs right after that scan.
    private var pendingUserRefresh = false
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

    /// `userInitiated` is true only for an explicit "重新检查" click. Background polling never
    /// restarts the shared adb server: a `kill-server` triggered by a 1.5 s poll cuts every
    /// reverse/forward tunnel hosted by that server, including sessions owned by another JAndMac
    /// instance or an external tool. Even an explicit refresh restarts only when no live session
    /// or tunnel is detected (`DeviceManager.serverUse`).
    private func refreshDevices(userInitiated: Bool = false) {
        if refreshingDevices {
            // A failed scan can hold the in-flight flag for up to two 8 s timeouts; never drop
            // an explicit refresh click behind it — replay it as user-initiated when it ends.
            if userInitiated { pendingUserRefresh = true }
            return
        }
        guard let adb = resources.adb else {
            pendingUserRefresh = false
            if !devices.isEmpty { devices = [] }
            unauthorizedCount = 0
            offlineCount = 0
            return
        }
        refreshingDevices = true
        pendingUserRefresh = false
        let cache = deviceCache
        let allowServerRestart = userInitiated && phase.canStart
        var serials = devices.map(\.serial)
        if !activeSerial.isEmpty, !serials.contains(activeSerial) { serials.append(activeSerial) }
        scanQueue.async { [weak self] in
            let result: Result<AdbScan, Error>
            do {
                let scan = try DeviceManager.scanSerials(adb: adb, serials: serials,
                                                         allowServerRestart: allowServerRestart)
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
                if self.pendingUserRefresh {
                    self.pendingUserRefresh = false
                    self.refreshDevices(userInitiated: true)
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
        // occurrence immediately, then at most once per 60 s while it persists. Background
        // polling never restarts the adb server, so a timeout is a warning that will keep
        // retrying (or tell the user an explicit refresh was skipped to protect a live session).
        if lastAdbError == message {
            if Date().timeIntervalSince(lastAdbErrorLogged ?? .distantPast) < 60 { return }
        }
        lastAdbError = message
        lastAdbErrorLogged = Date()
        let text: String
        if message.contains("已跳过重启 adb 服务") {
            text = "Android 设备检测超时：检测到正在使用的 adb 会话或隧道，已跳过重启 adb 服务"
        } else {
            text = "Android 设备检测超时：adb 服务无响应，自动重试中"
        }
        appendLog(.warning, text)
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
        refreshDevices(userInitiated: true)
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
        // Pre-Token preparation only: invalidate old attempts and reserve a generation. The
        // Token itself (and its 30 s TTL) is generated later, after all non-Token preparation
        // (remote cleanup, permission probe, APK install, adb reverse) has completed.
        let attempt = auth.beginTokenPreparation()
        lastSyncedAuthState = auth.currentState
        let settingsCopy = settings
        let mirrorCopy = mode == .mirror
        phase = .starting("检查权限…")
        startAuthTimer()
        appendLog(.system, "开始投屏：\(device.displayName)（\(device.serial)），\(settingsCopy.summary)，\(mode.title)模式")
        bg.async { [weak self] in
            self?.runStart(attempt: attempt, host: host, adb: adb, apk: apk,
                           serial: device.serial, settings: settingsCopy, mirror: mirrorCopy)
        }
    }

    private func runStart(attempt: Int, host: URL, adb: URL, apk: URL, serial: String, settings: StreamSettings, mirror: Bool) {
        guard isCurrent(attempt) else { return }
        // Strict gate: stale remote Token/ACK/retry-exhausted files must be removed before a new
        // session may continue. Failure aborts this start: no Token is generated, no Host is
        // started, no Token file is pushed and the phone Activity is never launched, so an old
        // ACK can never satisfy the new session.
        switch PreTokenPreparation.cleanRemoteSessionFiles(
            adb: adb, serial: serial,
            shouldContinue: { [weak self] in self?.isCurrent(attempt) ?? false }) {
        case .cancelled:
            return
        case .cleanupFailed(let message):
            finishStartFailure(attempt, message)
            return
        case .ready:
            break
        }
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
                let message = "需要授予 JAndMac Host 权限"
                self.phase = .failed(message)
                self.appendLog(.error, "缺少权限：屏幕录制 \(screen)，辅助功能 \(accessibility)")
                self.appendLog(.system, "点击“请求权限”，在系统设置中为 JAndMac Host 打开对应开关后重新开始投屏。")
                _ = self.auth.failCurrent(reason: message, now: self.now())
                self.lastSyncedAuthState = self.auth.currentState
                self.stopAuthTimer()
            }
            return
        }
        guard isCurrent(attempt) else { return }

        // Non-Token preparation completes BEFORE the Token is generated, so a slow APK install
        // or reverse setup can never consume any part of the 30 s Token TTL.
        postPhase(attempt, "正在安装手机端 APK…")
        do {
            try DeviceManager.install(adb: adb, serial: serial, apk: apk)
        } catch {
            finishStartFailure(attempt, error.localizedDescription, adb: adb, serial: serial)
            return
        }
        guard isCurrent(attempt) else { return }
        postLog(attempt, .system, "APK 已安装 / 更新")

        postPhase(attempt, "正在建立 USB 反向通道…")
        do {
            try DeviceManager.setupReverse(adb: adb, serial: serial)
        } catch {
            finishStartFailure(attempt, error.localizedDescription, adb: adb, serial: serial)
            return
        }
        guard isCurrent(attempt) else { return }

        // Token lifecycle starts here: generate the 32-byte Token + sessionID and arm the frozen
        // 30 s TTL immediately before starting the Host and handing the Token to its stdin.
        var activated = false
        DispatchQueue.main.sync {
            guard self.isCurrent(attempt) else { return }
            switch self.auth.activateToken(generation: attempt, now: self.now()) {
            case .success:
                activated = true
                self.lastSyncedAuthState = self.auth.currentState
                self.syncPhaseFromAuth(proc: nil)
            case .failure:
                break
            }
        }
        guard isCurrent(attempt) else { return }
        guard activated else {
            finishStartFailure(attempt, "无法生成会话凭据")
            return
        }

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
        proc.onStdoutLine = { [weak self, weak proc] line in
            guard let self, let proc, self.hostProcess === proc else { return }
            self.handleHostStdout(proc, line: line)
        }
        proc.onStdoutEOF = { [weak self, weak proc] in
            guard let self, let proc, self.hostProcess === proc else { return }
            let actions = self.auth.hostStdoutClosed(hostInstanceID: proc.instanceID, now: self.now())
            self.applyAuthActions(actions, proc: proc)
            self.syncPhaseFromAuth(proc: proc)
        }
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
                    self.handleHostExit(proc, status: status)
                }
            )
        } catch {
            finishStartFailure(attempt, "无法启动 Host：\(error.localizedDescription)", proc: proc)
            return
        }

        // Send the Token through the inherited stdin pipe and wait for the Host load ACK
        // (`TOKEN_LOADED`, bound to this Token generation/host instance). stdin write success
        // alone never counts as delivery.
        DispatchQueue.main.sync {
            guard self.isCurrent(attempt), self.hostProcess === proc else { return }
            let actions = self.auth.hostStarted(generation: attempt, hostInstanceID: proc.instanceID, now: self.now())
            self.applyAuthActions(actions, proc: proc)
            self.syncPhaseFromAuth(proc: proc)
        }
        guard waitForTokenDelivery(attempt: attempt) else {
            guard isCurrent(attempt) else { return }
            finishStartFailure(attempt, "Host 未确认会话凭据交付", proc: proc, adb: adb, serial: serial)
            return
        }
        guard proc.isRunning else {
            finishStartFailure(attempt, "Host 启动后立即退出，请确认已授予 JAndMac Host 权限并查看日志", proc: proc, adb: adb, serial: serial)
            return
        }

        // Deliver the Token file to the app-specific external directory BEFORE launching the
        // phone app: MainActivity.onCreate reads/validates/deletes it and writes the ACK. The
        // local 0600 temp file is always deleted (success and failure paths).
        postPhase(attempt, "正在向手机端交付会话凭据…")
        let pushed = pushTokenFileToAndroid(attempt: attempt, adb: adb, serial: serial)
        if case .failed(let message) = pushed {
            finishStartFailure(attempt, message, proc: proc, adb: adb, serial: serial)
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

        // ADB push success never counts as delivery: poll the Android ACK (250 ms, max 10 s),
        // verify it against this attempt, remove the remote ACK, and only then let SessionAuth
        // send DELIVERED to the Host.
        let ackResult = waitForAndroidAck(attempt: attempt, adb: adb, serial: serial, proc: proc)
        if case .failed(let message) = ackResult {
            finishStartFailure(attempt, message, proc: proc, adb: adb, serial: serial)
            return
        }

        // Do NOT set .running here: AUTH_OK only means authenticated; .running awaits
        // SESSION_ONLINE (HELLO + display + stream all up) from the Host stdout status line.
        DispatchQueue.main.sync {
            guard self.isCurrent(attempt), self.hostProcess === proc else { return }
            _ = self.auth.armSessionOnlineTimeout(generation: attempt, now: self.now())
            self.syncPhaseFromAuth(proc: proc)
        }
        postPhase(attempt, "等待手机端认证…")
    }

    private enum AndroidAckOutcome {
        case confirmed
        case failed(String)
    }

    private enum TokenPushOutcome {
        case pushed
        case failed(String)
    }

    /// Creates the local 0600 Token file, pushes it to the fixed Android app path and deletes
    /// the local temp file in both success and failure paths.
    private func pushTokenFileToAndroid(attempt: Int, adb: URL, serial: String) -> TokenPushOutcome {
        guard isCurrent(attempt) else { return .failed("会话已取消") }
        guard var current = auth.currentAttempt, current.generation == attempt else {
            return .failed("会话凭据状态异常")
        }
        defer { current.token.zeroize() }
        do {
            try TokenFileTransfer.withLocalTokenFile(sessionID: current.sessionID, token: current.token) { localURL in
                try DeviceManager.pushTokenFile(adb: adb, serial: serial, localPath: localURL.path)
            }
            return .pushed
        } catch {
            return .failed("无法向手机端交付会话凭据：\(error.localizedDescription)")
        }
    }

    /// Polls the Android ACK every 250 ms for up to 10 s, strictly validates it against the
    /// current attempt's sessionID/generation/Host instance, removes the remote ACK, and only
    /// then notifies SessionAuth (which returns the DELIVERED control action).
    private func waitForAndroidAck(attempt: Int, adb: URL, serial: String, proc: HostProcess) -> AndroidAckOutcome {
        guard isCurrent(attempt) else { return .failed("会话已取消") }
        guard var current = auth.currentAttempt, current.generation == attempt else {
            return .failed("会话凭据状态异常")
        }
        defer { current.token.zeroize() }
        let sessionID = current.sessionID

        DispatchQueue.main.sync {
            guard self.isCurrent(attempt), self.hostProcess === proc else { return }
            _ = self.auth.armAndroidAckTimeout(generation: attempt, now: self.now())
            self.syncPhaseFromAuth(proc: proc)
        }

        let result = SessionAckPoller.wait(
            adb: adb, serial: serial, sessionID: sessionID,
            isCancelled: { [weak self] in
                guard let self else { return true }
                if !self.isCurrent(attempt) { return true }
                switch self.auth.currentState {
                case .stopped, .stopping, .failed:
                    return true
                default:
                    return false
                }
            })

        switch result {
        case .cancelled: return .failed("等待手机端确认会话凭据已取消")
        case .timeout: return .failed("等待手机端确认会话凭据超时")
        case .mismatch: return .failed("手机端会话确认信息不匹配")
        case .readFailed: return .failed("读取手机端会话确认信息失败")
        case .confirmed: break
        }

        // Verified ACK: delete the remote ACK before notifying SessionAuth. Cleanup failures are
        // reported with non-sensitive details and never silently treated as success.
        if let warning = removeRemoteSessionFilesWarning(adb: adb, serial: serial) {
            postLog(attempt, .warning, warning)
        }

        var delivered = false
        DispatchQueue.main.sync {
            guard self.isCurrent(attempt), self.hostProcess === proc,
                  let current = self.auth.currentAttempt, current.generation == attempt,
                  current.sessionID == sessionID else { return }
            let actions = self.auth.handleAndroidAck(sessionID: sessionID, generation: attempt,
                                                     hostInstanceID: proc.instanceID, now: self.now())
            if !actions.isEmpty {
                self.applyAuthActions(actions, proc: proc)
                self.syncPhaseFromAuth(proc: proc)
                delivered = true
            } else if self.auth.currentState == .tokenDelivered {
                delivered = true // duplicate ACK is idempotent
            }
        }
        guard delivered, isCurrent(attempt) else {
            if !isCurrent(attempt) { return .failed("会话凭据交付状态已变化") }
            return .failed("无法确认手机端读取会话凭据")
        }
        return .confirmed
    }

    /// Removes remote session files; returns a non-sensitive warning on failure instead of
    /// pretending cleanup succeeded.
    private func removeRemoteSessionFilesWarning(adb: URL, serial: String) -> String? {
        do {
            try DeviceManager.removeSessionFiles(adb: adb, serial: serial)
            return nil
        } catch {
            return "清理手机端会话文件失败：\(error.localizedDescription)"
        }
    }

    private func logCleanupWarning(_ warning: String?) {
        guard let warning else { return }
        if Thread.isMainThread {
            appendLog(.warning, warning)
        } else {
            DispatchQueue.main.async { [weak self] in self?.appendLog(.warning, warning) }
        }
    }

    /// Blocks the background start sequence until the Host load ACK moves the state machine out
    /// of DELIVERING_TOKEN (or the attempt is cancelled/failed). The 10 s timeout itself is
    /// enforced by `auth.tick` on the auth timer.
    private func waitForTokenDelivery(attempt: Int) -> Bool {
        let deadline = now() + GuiAuthTimeouts.frozen.tokenDeliveryTimeout
        while now() < deadline {
            if !isCurrent(attempt) { return false }
            switch auth.currentState {
            case .deliveringToken, .startingHost:
                break
            case .awaitingAndroidAck, .tokenDelivered, .authenticating, .authenticated, .sessionOnline:
                return true
            case .preparing, .failed, .stopped, .stopping:
                return false
            }
            usleep(20_000)
        }
        DispatchQueue.main.sync {
            guard self.isCurrent(attempt) else { return }
            let actions = self.auth.tick(now: self.now())
            self.applyAuthActions(actions, proc: self.hostProcess)
            self.syncPhaseFromAuth(proc: self.hostProcess)
        }
        return false
    }

    func stop(reason: String? = nil) {
        guard phase.isActive, phase != .stopping else { return }
        let proc = hostProcess
        hostProcess = nil
        // Invalidate the Token through the stdin control line before SIGINT, and make every
        // late callback from this attempt stale.
        let actions = auth.beginStop(now: now())
        applyAuthActions(actions, proc: proc, allowStopHost: false)
        lastSyncedAuthState = auth.currentState
        stopAuthTimer()
        let serial = activeSerial.isEmpty ? (currentDevice?.serial ?? "") : activeSerial
        let adb = resources.adb
        phase = .stopping
        bg.async { [weak self] in
            var warning: String?
            if let adb, !serial.isEmpty { warning = DeviceManager.cleanup(adb: adb, serial: serial) }
            proc?.stop(timeout: 4)
            DispatchQueue.main.async {
                guard let self else { return }
                if let warning { self.appendLog(.warning, warning) }
                self.auth.finishStop()
                self.lastSyncedAuthState = self.auth.currentState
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
        let proc = hostProcess
        hostProcess = nil
        let actions = auth.beginStop(now: now())
        applyAuthActions(actions, proc: proc, allowStopHost: false)
        lastSyncedAuthState = auth.currentState
        stopAuthTimer()
        let serial = activeSerial.isEmpty ? (currentDevice?.serial ?? "") : activeSerial
        if let adb = resources.adb, !serial.isEmpty {
            if let warning = DeviceManager.cleanup(adb: adb, serial: serial) {
                appendLog(.warning, warning)
            }
        }
        proc?.stop(timeout: 3)
        auth.finishStop()
        lastSyncedAuthState = auth.currentState
        phase = .idle
    }

    private func handleHostExit(_ proc: HostProcess, status: Int32) {
        guard hostProcess === proc else { return }
        let actions = auth.hostExited(hostInstanceID: proc.instanceID, status: status, now: now())
        applyAuthActions(actions, proc: proc, allowStopHost: false)
        syncPhaseFromAuth(proc: proc)
    }

    private func handleHostStdout(_ proc: HostProcess, line: String) {
        let actions = auth.handleStdoutLine(line, hostInstanceID: proc.instanceID, now: now())
        applyAuthActions(actions, proc: proc)
        syncPhaseFromAuth(proc: proc)
    }

    /// Executes state-machine commands. Token/control lines are written verbatim to the Host
    /// stdin pipe; nothing here logs Token contents.
    private func applyAuthActions(_ actions: [AuthAction], proc: HostProcess?, allowStopHost: Bool = true) {
        for action in actions {
            switch action {
            case .writeTokenLine(let hex):
                guard let proc else { continue }
                if !proc.writeLine(hex) {
                    let failure = auth.hostWriteFailed(hostInstanceID: proc.instanceID, now: now())
                    applyAuthActions(failure, proc: proc, allowStopHost: allowStopHost)
                    syncPhaseFromAuth(proc: proc)
                    return
                }
            case .writeControlLine(let control):
                guard let proc else { continue }
                if !proc.writeLine(control) && control == "DELIVERED" {
                    let failure = auth.hostWriteFailed(hostInstanceID: proc.instanceID, now: now())
                    applyAuthActions(failure, proc: proc, allowStopHost: allowStopHost)
                    syncPhaseFromAuth(proc: proc)
                    return
                }
            case .closeStdin:
                proc?.closeStdin()
            case .stopHost:
                if allowStopHost, let proc {
                    bg.async { proc.stop(timeout: 3) }
                }
            }
        }
    }

    private func syncPhaseFromAuth(proc: HostProcess?) {
        let state = auth.currentState
        guard state != lastSyncedAuthState else { return }
        lastSyncedAuthState = state
        switch state {
        case .startingHost, .stopping, .preparing:
            break
        case .deliveringToken:
            if phase != .stopping && phase != .running { phase = .starting("正在交付会话凭据…") }
        case .awaitingAndroidAck:
            if phase != .stopping && phase != .running { phase = .starting("正在等待手机端确认会话凭据…") }
        case .tokenDelivered:
            if phase != .stopping && phase != .running { phase = .starting("等待手机端认证…") }
        case .authenticating:
            if phase != .stopping && phase != .running { phase = .starting("正在认证…") }
        case .authenticated:
            if phase != .stopping && phase != .running { phase = .starting("等待会话上线…") }
        case .sessionOnline:
            guard phase != .stopping else { return }
            phase = .running
            appendLog(.success, "投屏已启动。可拖动右侧画布中的手机调整位置。")
            refreshDevices()
            refreshDisplays()
            applyArrangementNow(announce: false)
        case .stopped:
            stopAuthTimer()
            if phase == .stopping { phase = .idle }
        case .failed(let message):
            failSession(message: message, proc: proc)
        }
    }

    private func failSession(message: String, proc: HostProcess?) {
        guard phase != .stopping else { return }
        if case .failed = phase { return }
        if let proc, hostProcess === proc { hostProcess = nil }
        phase = .failed(message)
        appendLog(.error, message)
        stopAuthTimer()
        let adb = resources.adb
        let serial = activeSerial
        if let adb, !serial.isEmpty {
            bg.async { [weak self] in
                let warning = DeviceManager.cleanup(adb: adb, serial: serial)
                if let warning {
                    DispatchQueue.main.async { self?.appendLog(.warning, warning) }
                }
            }
        }
        if let proc { bg.async { proc.stop(timeout: 3) } }
    }

    private func startAuthTimer() {
        stopAuthTimer()
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100), leeway: .milliseconds(20))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            DispatchQueue.main.async {
                guard self.auth.isActive else { return }
                let actions = self.auth.tick(now: self.now())
                guard !actions.isEmpty else { return }
                self.applyAuthActions(actions, proc: self.hostProcess)
                self.syncPhaseFromAuth(proc: self.hostProcess)
            }
        }
        t.resume()
        authTimer = t
    }

    private func stopAuthTimer() {
        authTimer?.cancel()
        authTimer = nil
    }

    private func finishStartFailure(_ attempt: Int, _ message: String, proc: HostProcess? = nil,
                                    adb: URL? = nil, serial: String? = nil) {
        let wasCurrent = isCurrent(attempt)
        if wasCurrent {
            let actions = auth.failCurrent(reason: message, now: now())
            if let proc {
                applyAuthActions(actions.filter { $0 != .stopHost }, proc: proc, allowStopHost: false)
            }
        }
        var warning: String?
        if let adb, let serial, !serial.isEmpty {
            warning = DeviceManager.cleanup(adb: adb, serial: serial)
        }
        proc?.stop(timeout: 3)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let warning { self.appendLog(.warning, warning) }
            guard wasCurrent else { return }
            if let proc, self.hostProcess === proc { self.hostProcess = nil }
            if case .failed = self.phase { return }
            guard self.auth.currentState == .failed(message) else { return }
            self.phase = .failed(message)
            self.appendLog(.error, message)
            self.lastSyncedAuthState = self.auth.currentState
            self.stopAuthTimer()
        }
    }

    private func abortStart(proc: HostProcess?, adb: URL?, serial: String) {
        if let adb, !serial.isEmpty {
            let warning = DeviceManager.cleanup(adb: adb, serial: serial)
            logCleanupWarning(warning)
        }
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

    private func now() -> Double { GuiClock.now() }

    private func isCurrent(_ attempt: Int) -> Bool {
        auth.isCurrent(attempt)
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
