import CoreGraphics
import Foundation

struct DeviceInfo: Equatable {
    let serial: String
    let manufacturer: String
    let model: String
    let androidRelease: String
    let sdk: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let densityDpi: Int

    var displayName: String {
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if m.isEmpty { return "Android 设备" }
        let maker = manufacturer.trimmingCharacters(in: .whitespacesAndNewlines)
        if maker.isEmpty || m.lowercased().hasPrefix(maker.lowercased()) { return m }
        return "\(maker) \(m)"
    }
}

struct HostPermissions: Equatable {
    var screenRecording: Bool?
    var accessibility: Bool?
    var allGranted: Bool { screenRecording == true && accessibility == true }
    var needsAttention: Bool { screenRecording == false || accessibility == false }
}

enum AppPermission: String {
    case screenRecording = "Privacy_ScreenCapture"
    case accessibility = "Privacy_Accessibility"
}

enum AppPhase: Equatable {
    case idle
    case starting(String)
    case running
    case stopping
    case failed(String)

    /// Starting, running or stopping: the host process is meant to be alive.
    var isActive: Bool {
        switch self {
        case .starting, .running, .stopping: return true
        case .idle, .failed: return false
        }
    }

    var canStart: Bool {
        switch self {
        case .idle, .failed: return true
        case .starting, .running, .stopping: return false
        }
    }

    var isStarting: Bool {
        if case .starting = self { return true }
        return false
    }

    var title: String {
        switch self {
        case .idle: return "未投屏"
        case .starting(let text): return text
        case .running: return "投屏中"
        case .stopping: return "正在停止…"
        case .failed(let message): return message
        }
    }
}

enum StreamMode: String, Codable, CaseIterable, Identifiable {
    case extend
    case mirror

    var id: String { rawValue }

    var title: String {
        switch self {
        case .extend: return "扩展"
        case .mirror: return "镜像"
        }
    }

    var detail: String {
        switch self {
        case .extend: return "把投屏作为独立显示器，可自由排列"
        case .mirror: return "在手机上同步显示 Mac 主屏"
        }
    }
}

struct StreamSettings: Codable, Equatable {
    var codec: String = "auto"       // auto | hevc | h264
    var fps: Int = 60                // 30 | 60 | 90 | 120
    var autoBitrate: Bool = true
    var bitrateMbps: Double = 40
    var hiDPI: Bool = true
    var scale: Double = 2.0          // phone pixels per point when hiDPI is on

    var codecLabel: String {
        switch codec {
        case "hevc": return "HEVC"
        case "h264": return "H.264"
        default: return "自动编码"
        }
    }

    var bitrateLabel: String {
        autoBitrate ? "自动码率" : String(format: "%.0f Mbps", bitrateMbps)
    }

    var scaleLabel: String { String(format: "%.1f×", scale) }

    var summary: String { "\(fps) fps · \(codecLabel) · \(bitrateLabel)" }

    /// Arguments for `jandmac run`.
    func hostArguments(mirror: Bool) -> [String] {
        [
            "run", "--port", "27183",
            "--codec", codec,
            "--fps", String(fps),
            "--bitrate", autoBitrate ? "0" : String(format: "%.1f", bitrateMbps),
            hiDPI ? "--hidpi" : "--no-hidpi",
            "--scale", String(format: "%.1f", scale),
            "--name", "JAndMac Display",
        ] + (mirror ? ["--mirror"] : [])
    }
}

struct Arrangement: Codable, Equatable {
    var dx: Double
    var dy: Double
}

struct LogLine: Identifiable, Equatable {
    enum Kind { case host, system, success, warning, error }
    let id = UUID()
    let time: Date
    let text: String
    let kind: Kind
}

struct DisplaySnapshot: Equatable {
    let mainBounds: CGRect
    let phoneID: CGDirectDisplayID?
    let phoneBounds: CGRect
    let mirrored: Bool

    var phoneOnline: Bool { phoneID != nil && phoneBounds.width > 0 && phoneBounds.height > 0 }
}

enum Placement { case left, right, top, bottom, reset }

extension CGSize {
    var cgPoint: CGPoint { CGPoint(x: width, y: height) }
}

extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
