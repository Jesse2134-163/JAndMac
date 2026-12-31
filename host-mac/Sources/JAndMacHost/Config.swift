import Foundation

enum Codec: String { case auto, hevc, h264 }

/// All options and tuning constants.
struct Config {
    var port: UInt16 = 27183
    var bind = "127.0.0.1"
    var codec = Codec.auto
    var fps = 60
    /// 0 means automatic: chosen from width × height × fps.
    var bitrateMbps = 0.0
    var hiDPI = true
    var scale = 2.0
    var input = true
    /// Mirror mode: the stream carries the main display's content, so the stream aspect must
    /// follow the main display instead of the phone panel (see Session.startStream).
    var mirror = false
    var name = "JAndMac Display"
    // `display` subcommand only
    var width = 0
    var height = 0
    var dpi = 0

    // Tuning constants (not CLI options)
    static let reconnectGraceSeconds = 10.0
    static let linkTimeoutSeconds = 3
    /// Bounded SO_SNDTIMEO for the authenticated client fd (P1-6): a stalled peer must not
    /// block the shared write path indefinitely.
    static let writeTimeoutSeconds = 2
    static let maxMessageBytes = 16 * 1024 * 1024
    static let longPressMs = 500
    static let tapSlopPoints = 10.0
    static let doubleTapMs = 300
    static let scrollGain = 1.0

    /// Parses `--key value` style options. Exits with a message on bad input.
    static func parse(_ args: [String]) -> Config {
        var c = Config()
        var i = 0
        func value() -> String {
            i += 1
            guard i < args.count else { fail("missing value for \(args[i - 1])") }
            return args[i]
        }
        while i < args.count {
            switch args[i] {
            case "--port": c.port = need(UInt16(value()), "bad --port")
            case "--bind": c.bind = value()
            case "--codec": c.codec = need(Codec(rawValue: value()), "--codec must be auto, hevc or h264")
            case "--fps": c.fps = need(Int(value()), "bad --fps")
            case "--bitrate": c.bitrateMbps = need(Double(value()), "bad --bitrate")
            case "--hidpi": c.hiDPI = true
            case "--no-hidpi": c.hiDPI = false
            case "--scale": c.scale = need(Double(value()), "bad --scale")
            case "--no-input": c.input = false
            case "--mirror": c.mirror = true
            case "--name": c.name = value()
            case "--width": c.width = need(Int(value()), "bad --width")
            case "--height": c.height = need(Int(value()), "bad --height")
            case "--dpi": c.dpi = need(Int(value()), "bad --dpi")
            case "--wifi", "--i-understand":
                fail("Wi-Fi mode is not built; USB only")
            default: fail("unknown option \(args[i])")
            }
            i += 1
        }
        if c.bind != "127.0.0.1" { fail("--bind other than 127.0.0.1 requires --wifi (not built)") }
        if !(1...120).contains(c.fps) { fail("--fps must be 1...120") }
        if c.bitrateMbps < 0 || c.bitrateMbps > 200 { fail("--bitrate must be 0 (auto) or 1...200") }
        if c.scale < 1 || c.scale > 3 { fail("--scale must be 1.0...3.0") }
        return c
    }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write("jandmac: \(message)\n".data(using: .utf8)!)
    exit(2)
}

func need<T>(_ value: T?, _ message: String) -> T {
    guard let value else { fail(message) }
    return value
}
