import SwiftUI

struct SidebarView: View {
    @EnvironmentObject private var state: AppState

    private var modeLocked: Bool {
        state.phase.isStarting || state.phase == .stopping
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.6)
            ScrollView {
                VStack(spacing: 12) {
                    if !state.resources.isReady { ResourceWarning() }
                    deviceCard
                    modeCard
                    if state.resources.isReady,
                       state.permissions.screenRecording == false || state.permissions.accessibility == false {
                        PermissionBanner()
                    }
                    SidebarCard(title: "画质与性能", systemImage: "slider.horizontal.3") {
                        SettingsView()
                    }
                    tipCard
                }
                .padding(14)
            }
            Divider().opacity(0.6)
            actionArea
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var header: some View {
        HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(LinearGradient(colors: [.jmAccent, .jmTeal],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "rectangle.on.rectangle.angled")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 38, height: 38)

            VStack(alignment: .leading, spacing: 1) {
                Text("JAndMac")
                    .font(.system(size: 17, weight: .bold, design: .rounded))
                Text("Mac ⇄ Android 投屏")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            PhaseBadge(phase: state.phase)
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 13)
    }

    private var deviceCard: some View {
        SidebarCard(title: "Android 设备", systemImage: "cable.connector") {
            if state.devices.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "iphone.gen3")
                        .font(.system(size: 20))
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(state.unauthorizedCount > 0 ? "设备等待授权" : "等待 USB 设备")
                            .font(.system(size: 13, weight: .medium))
                        Text(state.unauthorizedCount > 0
                             ? "请在手机上允许 USB 调试"
                             : (state.offlineCount > 0 ? "检测到离线设备，请重新插拔" : "连接手机并开启 USB 调试"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 2)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "iphone.gen3")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Color.jmAccent)
                        FlatMenuPicker(
                            options: state.devices.map { $0.serial },
                            selection: Binding(
                                get: { state.currentDevice?.serial ?? state.selectedSerial },
                                set: { state.selectDevice($0) }
                            ),
                            title: { serial in
                                state.devices.first { $0.serial == serial }?.displayName ?? serial
                            },
                            width: nil
                        )
                        .disabled(!state.canPickDevice)
                    }
                    if let device = state.currentDevice {
                        HStack(spacing: 6) {
                            if !device.androidRelease.isEmpty {
                                TinyTag(text: "Android \(device.androidRelease)", color: .jmTeal)
                            }
                            if device.pixelWidth > 0 {
                                TinyTag(text: "\(device.pixelWidth)×\(device.pixelHeight)", color: .gray)
                            }
                            if device.densityDpi > 0 {
                                TinyTag(text: "\(device.densityDpi) dpi", color: .gray)
                            }
                        }
                        Text(device.serial)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if state.unauthorizedCount > 0 {
                        Label("另有 \(state.unauthorizedCount) 台设备未授权 USB 调试", systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color.jmOrange)
                    }
                }
            }
        }
    }

    private var modeCard: some View {
        SidebarCard(title: "投屏模式", systemImage: "rectangle.2.swap") {
            FlatSegmented(
                options: StreamMode.allCases,
                selection: Binding(
                    get: { state.mode },
                    set: { state.mode = $0 }
                ),
                title: { $0.title }
            )
            .disabled(modeLocked)

            HStack(alignment: .top, spacing: 6) {
                Text(state.mode.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if state.phase == .running {
                    TinyTag(text: "即时应用", color: .jmGreen)
                }
            }
        }
    }

    private var tipCard: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "lightbulb.fill")
                .font(.system(size: 12))
                .foregroundStyle(Color.jmOrange)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(state.phase.isActive ? "运行中可切换扩展 / 镜像" : "如何调整显示器位置")
                    .font(.system(size: 11.5, weight: .semibold))
                Text(state.phase.isActive
                     ? "画质设置会在下次开始投屏时生效。"
                     : "在右侧画布中直接拖动手机，扩展屏始终贴合主屏边缘（不留缝隙，光标才能穿过），松开立即应用。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 3)
    }

    private var actionArea: some View {
        VStack(spacing: 9) {
            Button(action: primaryAction) {
                HStack(spacing: 7) {
                    if state.phase.isStarting || state.phase == .stopping {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    } else {
                        Image(systemName: state.phase == .running ? "stop.fill" : "play.fill")
                            .font(.system(size: 12, weight: .bold))
                    }
                    Text(primaryTitle)
                        .font(.system(size: 13.5, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 3)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .tint(state.phase == .running ? .jmRed : .jmAccent)
            .disabled(!primaryEnabled)
            .keyboardShortcut(.return, modifiers: [.command])

            Text(footerHint)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Circle()
                    .fill(state.resources.isReady ? Color.jmGreen : Color.jmRed)
                    .frame(width: 5, height: 5)
                Text(state.resources.isReady ? (state.resources.bundled ? "内置组件已就绪" : "开发模式资源已就绪") : "组件缺失")
                Spacer()
                Button("打开日志") { state.openLogFile() }
                    .buttonStyle(.link)
                    .font(.system(size: 10.5))
                    .focusable(false)
                    .disabled(!FileManager.default.fileExists(atPath: HostProcess.defaultLogURL.path))
            }
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 13)
    }

    private var primaryTitle: String {
        switch state.phase {
        case .idle, .failed: return "开始投屏"
        case .starting: return state.phase.title
        case .running: return "停止投屏"
        case .stopping: return "正在停止…"
        }
    }

    private var primaryEnabled: Bool {
        switch state.phase {
        case .running: return true
        case .idle, .failed: return state.canStart
        case .starting, .stopping: return false
        }
    }

    private func primaryAction() {
        if state.phase == .running { state.stop() } else { state.start() }
    }

    private var footerHint: String {
        switch state.phase {
        case .idle:
            if !state.resources.isReady { return "请先构建 Host、APK 并安装 adb" }
            if state.currentDevice == nil { return "连接 Android 设备后即可开始" }
            return "将自动启动 Host、安装 APK 并建立 USB 连接"
        case .failed(let message):
            return message
        case .starting(let text):
            return text
        case .running:
            return "\(state.mode.title)模式 · \(state.settings.summary)"
        case .stopping:
            return "正在清理手机端与虚拟显示器…"
        }
    }
}
