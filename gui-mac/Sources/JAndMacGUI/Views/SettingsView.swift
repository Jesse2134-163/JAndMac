import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var state: AppState

    private func binding<T>(_ keyPath: WritableKeyPath<StreamSettings, T>) -> Binding<T> {
        Binding(
            get: { state.settings[keyPath: keyPath] },
            set: { state.settings[keyPath: keyPath] = $0 }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                Text("编码")
                    .font(.system(size: 12.5))
                Spacer()
                FlatMenuPicker(
                    options: ["auto", "hevc", "h264"],
                    selection: binding(\.codec),
                    title: { $0 == "auto" ? "自动" : ($0 == "hevc" ? "HEVC" : "H.264") },
                    width: 108
                )
            }

            HStack(spacing: 10) {
                Text("帧率")
                    .font(.system(size: 12.5))
                Spacer()
                FlatMenuPicker(
                    options: [30, 60, 90, 120],
                    selection: binding(\.fps),
                    title: { "\($0) fps" },
                    width: 108
                )
            }

            Divider().opacity(0.6)

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("自动码率")
                        .font(.system(size: 12.5))
                    Text("按分辨率与帧率自动选择")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("自动码率", isOn: binding(\.autoBitrate))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .focusable(false)
            }
            if !state.settings.autoBitrate {
                HStack(spacing: 8) {
                    Slider(value: binding(\.bitrateMbps), in: 8...120, step: 2)
                    Text(String(format: "%.0f Mbps", state.settings.bitrateMbps))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 62, alignment: .trailing)
                }
                .transition(.opacity)
            }

            Divider().opacity(0.6)

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("HiDPI 虚拟屏")
                        .font(.system(size: 12.5))
                    Text("手机按 2× 像素密度渲染")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("HiDPI", isOn: binding(\.hiDPI))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .focusable(false)
            }

            HStack(spacing: 10) {
                Text("缩放倍率")
                    .font(.system(size: 12.5))
                Spacer()
                FlatMenuPicker(
                    options: [1.5, 2.0, 2.5, 3.0],
                    selection: binding(\.scale),
                    title: { String(format: "%.1f×", $0) },
                    width: 108
                )
                .disabled(!state.settings.hiDPI)
            }
        }
        .animation(.easeInOut(duration: 0.16), value: state.settings.autoBitrate)
        .disabled(!state.canEditSettings)
        .opacity(state.canEditSettings ? 1 : 0.58)
    }
}
