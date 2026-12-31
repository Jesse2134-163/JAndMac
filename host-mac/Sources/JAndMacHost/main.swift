import ApplicationServices
import CoreGraphics
import Foundation
import ScreenCaptureKit

// jandmac: run | display | selftest | doctor | request-permissions
// A peer that resets while the Host writes (ERROR/BYE/FRAME) must never kill the process;
// writes report EPIPE and only that connection is torn down (see Server.sigPipeIgnored).
signal(SIGPIPE, SIG_IGN)
Log.setup()
let args = Array(CommandLine.arguments.dropFirst())
let command = args.first ?? "help"
let rest = Array(args.dropFirst())

/// SIGINT/SIGTERM → `cleanup()` then exit 0. Never leaves a ghost display behind.
var signalSources: [DispatchSourceSignal] = []
func onSignals(_ cleanup: @escaping () -> Void) {
    for sig in [SIGINT, SIGTERM] {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
        src.setEventHandler {
            Log.info("stopping…")
            cleanup()
            exit(0)
        }
        src.resume()
        signalSources.append(src)
    }
}

switch command {
case "run":
    let config = Config.parse(rest)
    let bitrateText = config.bitrateMbps > 0 ? String(format: "%.1f", config.bitrateMbps) : "auto"
    Log.info("JAndMac host: codec \(config.codec.rawValue), \(config.fps) fps, bitrate \(bitrateText) Mbit/s, hiDPI \(config.hiDPI) scale \(config.scale)\(config.mirror ? ", mirror" : "")")
    // Any layout change (the GUI moving the virtual display, a display appearing/vanishing)
    // briefly mutes touch injection so a palm resting on the tablet cannot steal the pointer.
    let session = Session(config: config)
    // `userInfo` is the API's own context channel: no global registry, and `session` lives until
    // process exit (CFRunLoopRun + signal handlers retain it in this scope).
    CGDisplayRegisterReconfigurationCallback({ _, _, info in
        guard let info else { return }
        Unmanaged<Session>.fromOpaque(info).takeUnretainedValue().muteAfterLayoutChange()
    }, Unmanaged.passUnretained(session).toOpaque())
    do { try session.start() } catch { fail("\(error)") }
    onSignals { session.shutdown() }
    TokenInputReader(onLine: { line in
        let control = line.trimmingCharacters(in: .whitespaces)
        if control == "DELIVERED" {
            session.markTokenDelivered()
        } else if control == "INVALIDATE" {
            session.invalidateToken()
        } else {
            _ = session.loadToken(line: control)
        }
    }, onEOF: {
        session.handleStdinEOF()
    }).start()
    Log.info("waiting for the phone (start the app, or use the GUI / scripts/run.sh)")
    CFRunLoopRun()

case "display":
    let config = Config.parse(rest)
    guard config.width > 0, config.height > 0 else { fail("usage: jandmac display --width W --height H [--dpi D] [--hidpi|--no-hidpi] [--scale S]") }
    let display = VirtualDisplay(name: config.name, hiDPI: config.hiDPI, scale: config.scale)
    guard display.create(widthPx: config.width, heightPx: config.height, dpi: config.dpi, fps: config.fps) else { exit(1) }
    Log.info("display ready; drag a window onto it. Ctrl+C removes it.")
    onSignals { DispatchQueue.main.sync { display.destroy() } }
    CFRunLoopRun()

case "selftest":
    exit(SelfTest.run(synthetic: rest.contains("--synthetic")))

case "doctor":
    let v = ProcessInfo.processInfo.operatingSystemVersion
    var size = 0
    sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
    var chip = [CChar](repeating: 0, count: max(size, 1))
    sysctlbyname("machdep.cpu.brand_string", &chip, &size, nil, 0)
    func mark(_ ok: Bool) -> String { ok ? "OK " : "NO " }
    print("macOS            \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)  \(mark(v.majorVersion >= 14))(need 14+)")
    print("chip             \(String(cString: chip))")
    print("Screen Recording \(mark(CGPreflightScreenCaptureAccess()))(System Settings → Privacy & Security → Screen & System Audio Recording → JAndMac Host)")
    print("Accessibility    \(mark(AXIsProcessTrusted()))(System Settings → Privacy & Security → Accessibility → JAndMac Host)")
    print("HEVC encoder     \(mark(Encoder.hardwareAvailable(.hevc)))(hardware)")
    print("H.264 encoder    \(mark(Encoder.hardwareAvailable(.h264)))(hardware)")
    print("CGVirtualDisplay \(mark(NSClassFromString("CGVirtualDisplay") != nil))(private API present)")
    print("executable       \(Bundle.main.executablePath ?? "?")")

case "request-permissions":
    // Ask macOS to show the prompts and add JAndMac Host to both lists. The user still has to flip
    // the switches in System Settings; the GUI opens the right panes.
    let screen = CGRequestScreenCaptureAccess()
    let ax = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
    Log.info("permission request: Screen Recording \(screen ? "already granted" : "requested"), Accessibility \(ax ? "already granted" : "requested")")
    exit(0)

case "set-mode": // internal: VirtualDisplay runs this in a child process
    guard rest.count == 4 || rest.count == 5, let id = UInt32(rest[0]), let w = Int(rest[1]), let h = Int(rest[2]) else { exit(2) }
    let refresh = rest.count == 5 ? (Double(rest[4]) ?? 60) : 60
    exit(VirtualDisplay.setMode(displayID: id, pointW: w, pointH: h, hiDPI: rest[3] == "1", refreshRate: refresh))

default:
    print("""
    usage: jandmac <command>
      run [--port 27183] [--codec auto|hevc|h264] [--fps 60] [--bitrate 0]
          [--hidpi|--no-hidpi] [--scale 2.0] [--no-input] [--name "JAndMac Display"]
      display --width W --height H [--dpi D] [--hidpi|--no-hidpi] [--scale S]
      selftest [--synthetic]
      doctor
      request-permissions
    """)
    exit(command == "help" || command == "--help" ? 0 : 2)
}
