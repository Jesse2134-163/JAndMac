import AppKit
import SwiftUI

extension Color {
    static let jmAccent = Color(red: 0.12, green: 0.40, blue: 0.94)
    static let jmTeal = Color(red: 0.02, green: 0.62, blue: 0.72)
    static let jmIndigo = Color(red: 0.32, green: 0.28, blue: 0.86)
    static let jmGreen = Color(red: 0.13, green: 0.68, blue: 0.38)
    static let jmOrange = Color(red: 0.93, green: 0.52, blue: 0.12)
    static let jmRed = Color(red: 0.85, green: 0.22, blue: 0.24)
}

struct PhaseBadge: View {
    let phase: AppPhase

    private var color: Color {
        switch phase {
        case .idle: return .secondary
        case .starting, .stopping: return .jmOrange
        case .running: return .jmGreen
        case .failed: return .jmRed
        }
    }

    private var symbol: String {
        switch phase {
        case .idle: return "circle"
        case .starting, .stopping: return "circle.dotted"
        case .running: return "record.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
            Text(phase.title)
                .lineLimit(1)
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(color.opacity(0.12), in: Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(0.18), lineWidth: 0.5))
    }
}

struct SidebarCard<Content: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .labelStyle(.titleAndIcon)
            content()
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }
}

/// Flat segmented control. The system NSSegmentedControl draws a dark drop shadow under the
/// selected segment on macOS 26; this one stays bright with a hairline separator only.
struct FlatSegmented<Option: Hashable>: View {
    let options: [Option]
    @Binding var selection: Option
    let title: (Option) -> String
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        HStack(spacing: 3) {
            ForEach(options, id: \.self) { option in
                let selected = option == selection
                Button {
                    selection = option
                } label: {
                    Text(title(option))
                        .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(selected ? Color(nsColor: .controlBackgroundColor) : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(Color.primary.opacity(selected ? 0.10 : 0), lineWidth: 1)
                        )
                        // .plain 按钮只把不透明内容算进点击热区；不加这行，点中文字外的
                        // 空白处（分段内部的大部分区域）不会触发切换。
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false) // 不显示键盘焦点圈，保持扁平
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.055)))
        .opacity(enabled ? 1 : 0.5)
        .animation(.easeInOut(duration: 0.12), value: selection)
    }
}

/// Flat dropdown menu. The system NSPopUpButton bezel carries a dark shadow; this renders a
/// bright pill with no shadow and keeps the native popup list.
struct FlatMenuPicker<Option: Hashable>: View {
    let options: [Option]
    @Binding var selection: Option
    let title: (Option) -> String
    /// Fixed width, or nil to fill the available width.
    var width: CGFloat? = 108
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Menu {
            ForEach(options, id: \.self) { option in
                Button {
                    selection = option
                } label: {
                    if option == selection {
                        Label(title(option), systemImage: "checkmark")
                    } else {
                        Text(title(option))
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(title(selection))
                    .font(.system(size: 12.5))
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(0.055))
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain) // 让自定义标签（灰底胶囊）完整渲染，不被系统按钮外框覆盖
        .focusable(false)
        .menuIndicator(.hidden)
        .frame(minWidth: width, maxWidth: width ?? .infinity, alignment: .trailing)
        // Menu 的 AppKit 桥接会丢掉标签内的 Image，角标用 Canvas 画在最外层（对齐胶囊右缘）。
        .overlay(alignment: .trailing) {
            Canvas { context, size in
                var up = Path()
                up.move(to: CGPoint(x: size.width / 2 - 3, y: 4.6))
                up.addLine(to: CGPoint(x: size.width / 2, y: 1.8))
                up.addLine(to: CGPoint(x: size.width / 2 + 3, y: 4.6))
                var down = Path()
                down.move(to: CGPoint(x: size.width / 2 - 3, y: 7.4))
                down.addLine(to: CGPoint(x: size.width / 2, y: 10.2))
                down.addLine(to: CGPoint(x: size.width / 2 + 3, y: 7.4))
                let style = StrokeStyle(lineWidth: 1.3, lineCap: .round)
                context.stroke(up, with: .color(.secondary.opacity(0.75)), style: style)
                context.stroke(down, with: .color(.secondary.opacity(0.75)), style: style)
            }
            .frame(width: 12, height: 12)
            .padding(.trailing, 9)
            .allowsHitTesting(false)
        }
        .opacity(enabled ? 1 : 0.5)
    }
}

struct LabeledRow<Content: View>: View {
    let label: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
            Spacer(minLength: 8)
            content()
        }
    }
}

struct TinyTag: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(color.opacity(0.12), in: Capsule())
    }
}

struct PermissionBanner: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(Color.jmOrange)
                    .font(.system(size: 15))
                VStack(alignment: .leading, spacing: 3) {
                    Text("需要为 JAndMac Host 授权")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text("macOS 把屏幕录制和模拟鼠标的权限绑定到嵌套的 JAndMac Host，而不是这个控制窗口。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(spacing: 6) {
                permissionRow(title: "屏幕录制", granted: state.permissions.screenRecording,
                              pane: .screenRecording)
                permissionRow(title: "辅助功能", granted: state.permissions.accessibility,
                              pane: .accessibility)
            }
            HStack(spacing: 8) {
                Button {
                    state.requestPermissions()
                } label: {
                    Label("请求权限", systemImage: "hand.raised.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.jmOrange)
                .controlSize(.small)
                Button("重新检查") {
                    state.refreshNow()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color.jmOrange.opacity(0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(Color.jmOrange.opacity(0.25), lineWidth: 1)
        )
    }

    private func permissionRow(title: String, granted: Bool?, pane: AppPermission) -> some View {
        HStack(spacing: 7) {
            Image(systemName: granted == true ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(granted == true ? Color.jmGreen : Color.jmOrange)
            Text(title)
                .font(.system(size: 12, weight: .medium))
            Text(granted == true ? "已授权" : (granted == nil ? "检查中…" : "未授权"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Button("打开设置") {
                state.openPrivacyPane(pane)
            }
            .buttonStyle(.link)
            .font(.system(size: 11, weight: .medium))
        }
    }
}

struct ResourceWarning: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("运行组件不完整", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.jmRed)
            ForEach(state.resources.problems, id: \.self) { problem in
                Text("• \(problem)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.jmRed.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.jmRed.opacity(0.25), lineWidth: 1))
    }
}
