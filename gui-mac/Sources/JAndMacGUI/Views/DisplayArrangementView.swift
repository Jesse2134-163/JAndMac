import SwiftUI

struct DisplayArrangementView: View {
    @EnvironmentObject private var state: AppState
    @State private var frozenGeometry: CanvasGeometry?
    @State private var dragStart: CGPoint?
    @State private var isDraggingPhone = false
    @State private var isHoveringPhone = false

    private var isDragging: Bool { isDraggingPhone }

    var body: some View {
        ZStack {
            canvasBackground
            VStack(spacing: 0) {
                topBar
                GeometryReader { geo in
                    Group {
                        if state.mode == .extend {
                            extendCanvas(viewSize: geo.size)
                        } else {
                            MirrorCanvas(viewSize: geo.size,
                                         mainSize: state.mainSize,
                                         phoneSize: state.phoneSize,
                                         deviceName: state.currentDevice?.displayName ?? "Android 手机",
                                         online: state.phoneOnline)
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                }
            }
        }
        .clipped()
    }

    private var canvasBackground: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(nsColor: .windowBackgroundColor),
                    Color.jmAccent.opacity(0.045),
                    Color.jmTeal.opacity(0.04),
                ],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            Canvas { context, size in
                let spacing: CGFloat = 22
                var dots = Path()
                var y: CGFloat = 11
                while y < size.height {
                    var x: CGFloat = 11
                    while x < size.width {
                        dots.addEllipse(in: CGRect(x: x - 0.8, y: y - 0.8, width: 1.6, height: 1.6))
                        x += spacing
                    }
                    y += spacing
                }
                context.fill(dots, with: .color(Color.primary.opacity(0.07)))
            }
        }
    }

    private var topBar: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(state.mode == .extend ? "显示器排列" : "镜像投屏")
                        .font(.system(size: 15, weight: .semibold))
                    if state.mode == .extend {
                        Image(systemName: "hand.draw")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                Text(state.mode == .extend
                     ? "主屏固定；鼠标悬停到手机预览上再拖动，调整扩展屏位置"
                     : "手机同步显示 Mac 主屏；排列位置会在切回扩展模式后生效")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            InfoChip(icon: "display", text: "主屏 \(Int(state.mainSize.width))×\(Int(state.mainSize.height)) pt", tint: .gray)
            InfoChip(icon: "iphone", text: "手机 \(Int(state.phoneSize.width))×\(Int(state.phoneSize.height)) pt", tint: .jmAccent)
            if state.mode == .extend {
                Button {
                    state.resetArrangement()
                } label: {
                    Label("重置位置", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isDragging)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private func extendCanvas(viewSize: CGSize) -> some View {
        let mainSize = state.mainSize
        let phoneSize = state.phoneSize
        let arrangement = state.effectiveArrangement
        let base = CanvasGeometry(viewSize: viewSize, mainSize: mainSize, phoneSize: phoneSize, arrangement: arrangement)
        if let geometry = frozenGeometry ?? base {
            let mainRect = geometry.rect(x: 0, y: 0, width: mainSize.width, height: mainSize.height)
            let phoneRect = geometry.rect(x: CGFloat(arrangement.dx), y: CGFloat(arrangement.dy),
                                          width: phoneSize.width, height: phoneSize.height)
            ZStack {
                MacScreenThumb(title: "Mac 主屏",
                               subtitle: "\(Int(mainSize.width)) × \(Int(mainSize.height)) pt")
                    .frame(width: mainRect.width, height: mainRect.height)
                    .position(x: mainRect.midX, y: mainRect.midY)
                    .shadow(color: .black.opacity(0.16), radius: 12, y: 6)
                    .help("主屏固定；拖动手机缩略图调整扩展屏位置")

                PhoneScreenThumb(deviceName: state.currentDevice?.displayName ?? "Android 手机",
                                 subtitle: "\(Int(phoneSize.width)) × \(Int(phoneSize.height)) pt",
                                 online: state.phoneOnline,
                                 highlighted: isDraggingPhone || isHoveringPhone,
                                 devicePtSize: phoneSize)
                    .frame(width: phoneRect.width, height: phoneRect.height)
                    .position(x: phoneRect.midX, y: phoneRect.midY)
                    .scaleEffect(isDraggingPhone ? 1.025 : 1)
                    .shadow(color: (isDraggingPhone ? Color.jmAccent : Color.black)
                                .opacity(isDraggingPhone ? 0.35 : 0.18),
                            radius: isDraggingPhone ? 18 : 10, y: 5)
                    .zIndex(isDraggingPhone ? 1 : 0)
                    .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .onHover { isHoveringPhone = $0 }
                    .gesture(dragGesture(initialGeometry: geometry))
                    .help("按住拖动调整投屏显示器的位置")
            }
            .frame(width: viewSize.width, height: viewSize.height)
            .coordinateSpace(name: "arrangementCanvas")
            .overlay(alignment: .bottom) { statusHint.padding(.bottom, 16) }
        } else {
            Color.clear
        }
    }

    private var statusHint: some View {
        HStack(spacing: 6) {
            Image(systemName: state.phoneOnline ? "checkmark.circle.fill" : "eye")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(state.phoneOnline ? Color.jmGreen : Color.secondary)
            Text(hintText)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.07), lineWidth: 1))
    }

    private var hintText: String {
        if state.phase == .running {
            return state.phoneOnline
                ? "扩展屏始终贴合主屏边缘，靠近中心线自动对齐，松开即应用"
                : "等待手机端连接并创建虚拟显示器…"
        }
        if state.phase.isStarting { return "正在启动，虚拟显示器稍后出现…" }
        return "当前为离线预览：松手保存位置，开始投屏后自动应用"
    }

    private func dragGesture(initialGeometry: CanvasGeometry) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named("arrangementCanvas"))
            .onChanged { value in
                if !isDraggingPhone {
                    // Only drags that start inside the phone thumb count — mouse hover or a fresh
                    // touch-down both satisfy this; drags starting anywhere else are ignored, and
                    // a drag that already started keeps running even if the pointer leaves the thumb.
                    let phoneRect = initialGeometry.rect(x: CGFloat(state.effectiveArrangement.dx),
                                                         y: CGFloat(state.effectiveArrangement.dy),
                                                         width: state.phoneSize.width,
                                                         height: state.phoneSize.height)
                    guard phoneRect.contains(value.location) else { return }
                    let current = state.effectiveArrangement
                    dragStart = CGPoint(x: current.dx, y: current.dy)
                    frozenGeometry = initialGeometry
                    isDraggingPhone = true
                    state.beginPhoneDrag()
                }
                guard let start = dragStart, let geometry = frozenGeometry, geometry.scale > 0 else { return }
                let t = value.translation
                let proposed = CGPoint(x: start.x + t.width / geometry.scale,
                                       y: start.y + t.height / geometry.scale)
                state.movePhone(to: proposed)
            }
            .onEnded { _ in
                dragStart = nil
                frozenGeometry = nil
                isDraggingPhone = false
                state.endPhoneDrag()
            }
    }
}

private struct InfoChip: View {
    let icon: String
    let text: String
    let tint: Color

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .medium))
            Text(text)
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.85), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.07), lineWidth: 1))
    }
}

/// Stylised macOS desktop thumbnail, used for the main display and inside the phone preview.
struct MacScreenThumb: View {
    let title: String
    let subtitle: String

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let radius = min(10, max(5, h * 0.04))
            ZStack(alignment: .bottomLeading) {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.04, green: 0.12, blue: 0.35),
                                                  Color(red: 0.08, green: 0.28, blue: 0.68),
                                                  Color(red: 0.05, green: 0.55, blue: 0.66)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                GeometryReader { g in
                    ZStack {
                        Circle()
                            .fill(Color.cyan.opacity(0.38))
                            .frame(width: w * 0.62, height: w * 0.62)
                            .blur(radius: max(6, w * 0.055))
                            .position(x: w * 0.86, y: h * 0.16)
                        Circle()
                            .fill(Color(red: 0.45, green: 0.32, blue: 0.95).opacity(0.36))
                            .frame(width: w * 0.5, height: w * 0.5)
                            .blur(radius: max(7, w * 0.065))
                            .position(x: w * 0.18, y: h * 0.82)
                        // Menu bar.
                        VStack(spacing: 0) {
                            HStack(spacing: 4) {
                                Circle().fill(.white.opacity(0.85)).frame(width: 4, height: 4)
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(.white.opacity(0.55))
                                    .frame(width: max(14, w * 0.12), height: 3)
                                Spacer()
                                ForEach(0..<3, id: \.self) { _ in
                                    Circle().fill(.white.opacity(0.55)).frame(width: 3, height: 3)
                                }
                            }
                            .padding(.horizontal, max(6, w * 0.035))
                            .frame(height: max(9, h * 0.075))
                            .background(.black.opacity(0.12))
                            Spacer()
                        }
                        // A couple of floating windows.
                        if w > 130 {
                            VStack(alignment: .leading, spacing: max(3, h * 0.018)) {
                                Capsule().fill(.white.opacity(0.75)).frame(width: w * 0.22, height: max(3, h * 0.016))
                                Capsule().fill(.white.opacity(0.32)).frame(width: w * 0.32, height: max(2.5, h * 0.012))
                                Capsule().fill(.white.opacity(0.22)).frame(width: w * 0.26, height: max(2.5, h * 0.012))
                            }
                            .padding(max(8, w * 0.04))
                            .frame(width: w * 0.4, height: h * 0.34, alignment: .topLeading)
                            .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 0.8))
                            .position(x: w * 0.3, y: h * 0.42)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))

                LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom)
                    .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))

                if w > 120 {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                        if w > 120 {
                            Text(subtitle)
                                .font(.system(size: 10, weight: .medium).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.75))
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                        }
                    }
                    .padding(.horizontal, max(7, w * 0.035))
                    .padding(.bottom, max(6, h * 0.045))
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(.white.opacity(0.28), lineWidth: 1)
            )
        }
    }
}

struct PhoneScreenThumb: View {
    let deviceName: String
    let subtitle: String
    let online: Bool
    let highlighted: Bool
    var badgeOnline: String = "扩展屏"
    var badgeOffline: String = "离线预览"
    /// Real device size in pt. `max(w, h) ≥ 1000` reads as a tablet: its mockup draws a front
    /// camera dot instead of a phone's dynamic-island pill, in portrait and landscape alike.
    var devicePtSize: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let radius = min(11, max(5, min(w, h) * 0.085))
            // Orientation of the mockup frame; device class from the real point size.
            let isLandscape = w > h
            let isTablet = max(devicePtSize.width, devicePtSize.height) >= 1000
            let showIsland = !isTablet && !isLandscape && w > 54 // phones hold the island upright
            let showCamera = !showIsland && w > 40
            ZStack(alignment: .bottomLeading) {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.13, green: 0.12, blue: 0.42),
                                                  Color(red: 0.25, green: 0.22, blue: 0.72),
                                                  Color(red: 0.05, green: 0.48, blue: 0.62)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                GeometryReader { _ in
                    ZStack {
                        Circle()
                            .fill(Color.cyan.opacity(0.35))
                            .frame(width: w * 0.9, height: w * 0.9)
                            .blur(radius: max(7, w * 0.09))
                            .position(x: w * 0.85, y: h * 0.2)
                        Circle()
                            .fill(Color(red: 0.8, green: 0.35, blue: 0.85).opacity(0.28))
                            .frame(width: w * 0.8, height: w * 0.8)
                            .blur(radius: max(8, w * 0.1))
                            .position(x: w * 0.18, y: h * 0.72)
                        // Small mirrored window card in the middle; sized for either orientation.
                        if w > 90 && h > 70 {
                            let cardW = w * (isLandscape ? 0.36 : 0.62)
                            let cardH = h * (isLandscape ? 0.52 : 0.24)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 3) {
                                    Circle().fill(.white.opacity(0.6)).frame(width: 3, height: 3)
                                    Circle().fill(.white.opacity(0.4)).frame(width: 3, height: 3)
                                    Spacer()
                                }
                                Capsule().fill(.white.opacity(0.55)).frame(width: cardW * 0.48, height: 3)
                                Capsule().fill(.white.opacity(0.25)).frame(width: cardW * 0.68, height: 2.5)
                                Capsule().fill(.white.opacity(0.2)).frame(width: cardW * 0.55, height: 2.5)
                                Spacer()
                            }
                            .padding(max(7, min(w, h) * 0.07))
                            .frame(width: cardW, height: cardH, alignment: .topLeading)
                            .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 0.8))
                            .position(x: w * 0.5, y: h * 0.42)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))

                // Phone: dynamic island / notch hint on the top edge. Tablet or landscape
                // phone: a small front camera dot instead — tablets have no island.
                if showIsland {
                    Capsule()
                        .fill(.black.opacity(0.55))
                        .frame(width: w * 0.26, height: max(3, w * 0.035))
                        .frame(maxWidth: .infinity)
                        .padding(.top, max(5, h * 0.012))
                        .frame(maxHeight: .infinity, alignment: .top)
                } else if showCamera {
                    Circle()
                        .fill(.black.opacity(0.5))
                        .frame(width: max(4, min(w, h) * 0.032), height: max(4, min(w, h) * 0.032))
                        .frame(maxWidth: .infinity)
                        .padding(.top, max(4, h * 0.02))
                        .frame(maxHeight: .infinity, alignment: .top)
                }

                LinearGradient(colors: [.clear, .black.opacity(0.58)], startPoint: .center, endPoint: .bottom)
                    .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(online ? Color.jmGreen : Color.white.opacity(0.45))
                            .frame(width: 5, height: 5)
                        Text(online ? badgeOnline : badgeOffline)
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(online ? Color(red: 0.62, green: 1.0, blue: 0.76) : .white.opacity(0.7))
                            .lineLimit(1)
                    }
                    Text(deviceName)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.55)
                    if w > 100 {
                        Text(subtitle)
                            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.72))
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                    }
                }
                .padding(.horizontal, max(6, w * 0.065))
                .padding(.bottom, max(7, h * 0.025))
            }
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(highlighted ? Color.white.opacity(0.95) : Color.jmAccent.opacity(0.75),
                                  lineWidth: highlighted ? 2.4 : 1.5)
            )
        }
    }
}

private struct MirrorCanvas: View {
    let viewSize: CGSize
    let mainSize: CGSize
    let phoneSize: CGSize
    let deviceName: String
    let online: Bool

    var body: some View {
        // Same scale as the extend canvas (fit × ½, cap 0.25, reference layout "phone beside
        // main") so the mirror preview reads exactly as large as the extend one — the previous
        // ad-hoc sizes made the mirrored tablet thumb dominate the whole canvas.
        let reference = DisplayArranger.defaultArrangement(phoneSize: phoneSize, mainSize: mainSize)
        let scale = CanvasGeometry(viewSize: viewSize, mainSize: mainSize, phoneSize: phoneSize,
                                   arrangement: Arrangement(dx: Double(reference.x), dy: Double(reference.y)))?.scale ?? 0.15
        let mainW = mainSize.width * scale
        let mainH = mainSize.height * scale
        let phoneW = phoneSize.width * scale
        let phoneH = phoneSize.height * scale
        let gap = max(18, 150 * scale)
        let totalW = mainW + gap + phoneW
        let startX = (viewSize.width - totalW) / 2
        let mainX = startX + mainW / 2
        let phoneX = startX + mainW + gap + phoneW / 2
        let centerY = viewSize.height / 2 - 12

        ZStack {
            MacScreenThumb(title: "Mac 主屏",
                           subtitle: "\(Int(mainSize.width)) × \(Int(mainSize.height)) pt")
                .frame(width: mainW, height: mainH)
                .position(x: mainX, y: centerY)
                .shadow(color: .black.opacity(0.16), radius: 12, y: 6)

            // Sync link between the two screens.
            HStack(spacing: 3) {
                Circle().fill(Color.jmAccent.opacity(0.25)).frame(width: 5, height: 5)
                Image(systemName: "arrow.right")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(Color.jmAccent, in: Circle())
                    .shadow(color: .jmAccent.opacity(0.35), radius: 6, y: 2)
                Circle().fill(Color.jmAccent.opacity(0.25)).frame(width: 5, height: 5)
            }
            .position(x: startX + mainW + gap / 2, y: centerY)

            PhoneScreenThumb(deviceName: deviceName,
                             subtitle: "\(Int(phoneSize.width)) × \(Int(phoneSize.height)) pt",
                             online: online,
                             highlighted: false,
                             badgeOnline: "镜像中",
                             badgeOffline: "镜像预览",
                             devicePtSize: phoneSize)
                .frame(width: phoneW, height: phoneH)
                .position(x: phoneX, y: centerY)
                .shadow(color: .black.opacity(0.2), radius: 14, y: 7)
        }
        .frame(width: viewSize.width, height: viewSize.height)
        .overlay(alignment: .bottom) {
            HStack(spacing: 6) {
                Image(systemName: online ? "checkmark.circle.fill" : "eye")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(online ? Color.jmGreen : Color.secondary)
                Text(online ? "正在镜像 Mac 主屏 · 画面与主屏同步"
                     : "当前为镜像预览：开始投屏后手机将同步显示主屏")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.07), lineWidth: 1))
            .padding(.bottom, 16)
        }
    }
}

