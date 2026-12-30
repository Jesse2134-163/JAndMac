import SwiftUI

struct LogPanelView: View {
    @EnvironmentObject private var state: AppState
    @State private var autoScroll = true

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.6)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if state.logs.isEmpty {
                            emptyState
                        } else {
                            ForEach(state.logs) { line in
                                LogRow(line: line, time: Self.timeFormatter.string(from: line.time))
                                    .id(line.id)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: state.logs.count) { _, _ in
                    guard autoScroll, let last = state.logs.last else { return }
                    withAnimation(.easeOut(duration: 0.12)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
                .onAppear {
                    if let last = state.logs.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var header: some View {
        HStack(spacing: 8) {
            Label("运行日志", systemImage: "terminal")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary)
            if !state.logs.isEmpty {
                Text("\(state.logs.count)")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.primary.opacity(0.07), in: Capsule())
            }
            Spacer()
            Toggle(isOn: $autoScroll) {
                Text("自动滚动")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .toggleStyle(.checkbox)
            .controlSize(.mini)
            Button {
                state.openLogFile()
            } label: {
                Label("日志文件", systemImage: "folder")
                    .font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .disabled(!FileManager.default.fileExists(atPath: HostProcess.defaultLogURL.path))
            Button {
                state.clearLogs()
            } label: {
                Label("清空", systemImage: "trash")
                    .font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .disabled(state.logs.isEmpty)
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 8)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.65))
    }

    private var emptyState: some View {
        HStack(spacing: 8) {
            Image(systemName: "text.alignleft")
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
            Text("Host 与手机端的运行信息会显示在这里。")
                .font(.system(size: 11.5))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 8)
    }
}

private struct LogRow: View {
    let line: LogLine
    let time: String

    private var color: Color {
        switch line.kind {
        case .host: return Color(nsColor: .labelColor)
        case .system: return Color(nsColor: .secondaryLabelColor)
        case .success: return .jmGreen
        case .warning: return .jmOrange
        case .error: return .jmRed
        }
    }

    private var symbol: String? {
        switch line.kind {
        case .host: return nil
        case .system: return "circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.circle" // hollow: transient, self-healing
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(time)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 54, alignment: .leading)
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: line.kind == .system ? 5 : 9, weight: .semibold))
                    .foregroundStyle(color.opacity(line.kind == .system ? 0.6 : 1))
                    .frame(width: 11, alignment: .center)
            } else {
                Spacer().frame(width: 11)
            }
            Text(line.text)
                .font(.system(size: line.kind == .host ? 10.8 : 11.3,
                              weight: line.kind == .host ? .regular : .medium,
                              design: .monospaced))
                .foregroundStyle(color.opacity(line.kind == .host ? 0.88 : 1))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
