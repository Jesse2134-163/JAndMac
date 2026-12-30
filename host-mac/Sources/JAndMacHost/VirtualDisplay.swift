import CGVirtualDisplayPrivate
import CoreGraphics
import Foundation

/// A virtual monitor macOS treats as real. The ONLY file touching the private CGVirtualDisplay API.
/// The display exists while `display` is referenced; `destroy()` (or process exit) removes it.
final class VirtualDisplay {
    // Fixed IDs so macOS remembers where you placed the display in System Settings → Displays.
    static let vendorID: UInt32 = 0x4A44 // "JD" (read by the GUI to find the phone display)
    static let productID: UInt32 = 0x0001
    static let serialNum: UInt32 = 0x0001

    // Verified on macOS 26.2 (see CHANGELOG): with hiDPI = 1, mode sizes are in POINTS and macOS
    // backs a HiDPI mode with points × 2 pixels. It also lists a 1x duplicate and may pick it,
    // so selectMode() switches to the exact mode we want.
    // macOS 26.7.3 additionally requires maxPixels to EXCEED the largest mode's pixels — an
    // equal maxPixels stalls registration forever (see makeDisplay).

    private var display: CGVirtualDisplay?
    private let queue = DispatchQueue(label: "jandmac.virtualdisplay")
    let name: String
    let hiDPI: Bool
    let scale: Double
    private(set) var displayID: CGDirectDisplayID = 0

    init(name: String, hiDPI: Bool, scale: Double) {
        self.name = name
        self.hiDPI = hiDPI
        self.scale = scale
    }

    /// Creates the display sized for the phone. Returns false if the private API is unavailable.
    func create(widthPx: Int, heightPx: Int, dpi: Int) -> Bool {
        guard NSClassFromString("CGVirtualDisplay") != nil else {
            Log.error("CGVirtualDisplay class not found: private API changed on this macOS")
            return false
        }
        // macOS can be slow to register a brand-new display (observed >4 s right after a previous
        // teardown / mode switch): the first object never showed up and the session failed. If the
        // first display does not come online, rebuild it once — the second registration attempt
        // succeeded in the field where the first timed out.
        for attempt in 1...2 {
            if attempt == 2 {
                Log.info("virtual display did not come online in time; recreating it once")
                destroy()
            }
            guard let vd = makeDisplay(widthPx: widthPx, heightPx: heightPx, dpi: dpi) else {
                destroy()
                return false
            }
            display = vd
            displayID = vd.displayID
            guard apply(widthPx: widthPx, heightPx: heightPx) else { destroy(); return false }
            if waitUntilOnline() { return true }
        }
        destroy()
        return false
    }

    /// Builds the CGVirtualDisplay object. HiDPI backing is always 2 px per point; with --scale < 2
    /// the backing is larger than the phone and ScreenCaptureKit scales it down. maxPixels covers
    /// both orientations, with 2× headroom: macOS 26.7.3 stalls the registration indefinitely
    /// (the mode list never materializes — verified in the field, registration went from never
    /// to 0.14 s) when maxPixels equals the largest mode's pixel size. The old equal-by-
    /// construction sizing worked on 26.2 but not since.
    private func makeDisplay(widthPx: Int, heightPx: Int, dpi: Int) -> CGVirtualDisplay? {
        let longSide = UInt32(hiDPI ? 2 * Int((Double(max(widthPx, heightPx)) / scale).rounded(.up))
                                    : max(widthPx, heightPx))
        let maxSide = UInt32(min(UInt64(longSide) * 2, UInt64(UInt32.max)))
        let d = CGVirtualDisplayDescriptor()
        d.setDispatchQueue(queue)
        d.name = name
        d.maxPixelsWide = maxSide
        d.maxPixelsHigh = maxSide
        let mmPerPx = 25.4 / Double(dpi > 0 ? dpi : 160)
        d.sizeInMillimeters = CGSize(width: Double(widthPx) * mmPerPx, height: Double(heightPx) * mmPerPx)
        d.vendorID = Self.vendorID
        d.productID = Self.productID
        d.serialNum = Self.serialNum
        d.terminationHandler = { _, _ in Log.info("virtual display terminated by the system") }
        guard let vd = CGVirtualDisplay(descriptor: d) else {
            Log.error("CGVirtualDisplay(descriptor:) returned nil")
            return nil
        }
        return vd
    }

    /// Switches to the portrait/landscape (or new) size. Falls back to destroy+recreate.
    func resize(widthPx: Int, heightPx: Int, dpi: Int) -> Bool {
        if apply(widthPx: widthPx, heightPx: heightPx), waitUntilOnline() { return true }
        Log.info("applySettings failed on resize; recreating display")
        destroy()
        return create(widthPx: widthPx, heightPx: heightPx, dpi: dpi)
    }

    /// The display object survives phone reconnects; before streaming from it again, make sure
    /// macOS actually lists it at the pending mode. A failed create attempt used to leave the
    /// object half-registered, and the next HELLO silently skipped setup and started a stream
    /// against a display that was never online. Healthy case returns instantly.
    func ensureOnline(widthPx: Int, heightPx: Int, dpi: Int) -> Bool {
        if isListedAtPendingMode() { return true }
        Log.info("reused virtual display \(displayID) is not online yet; waiting, then recreating")
        if waitUntilOnline() { return true }
        destroy()
        return create(widthPx: widthPx, heightPx: heightPx, dpi: dpi)
    }

    private func isListedAtPendingMode() -> Bool {
        guard displayID != 0, pendingMode != nil else { return false }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        guard ids.prefix(Int(count)).contains(displayID) else { return false }
        guard let m = currentMode(), let want = pendingMode, m.pointW == want.w, m.pointH == want.h else { return false }
        return true
    }

    func destroy() {
        guard display != nil else { return }
        display = nil
        Log.info("virtual display \(displayID) removed")
        displayID = 0
    }

    /// Current pixel and point size as macOS reports it.
    func currentMode() -> (pixelW: Int, pixelH: Int, pointW: Int, pointH: Int)? {
        guard displayID != 0, let m = CGDisplayCopyDisplayMode(displayID) else { return nil }
        return (m.pixelWidth, m.pixelHeight, m.width, m.height)
    }

    private func apply(widthPx: Int, heightPx: Int) -> Bool {
        guard let display else { return false }
        let s = CGVirtualDisplaySettings()
        s.hiDPI = hiDPI ? 1 : 0
        let divisor = hiDPI ? scale : 1.0
        let w = Int((Double(widthPx) / divisor).rounded())
        let h = Int((Double(heightPx) / divisor).rounded())
        // Only the requested orientation: with both listed, macOS keeps the old one on rotation
        // and refuses to switch for a while (CGError 1001). Rotation re-applies settings.
        s.modes = [CGVirtualDisplayMode(width: UInt(w), height: UInt(h), refreshRate: 60)]
        guard display.apply(s) else { return false }
        Log.info("virtual display \(displayID) mode requested \(w)x\(h) pt (hiDPI=\(hiDPI), phone \(widthPx)x\(heightPx) px)")
        pendingMode = (w, h)
        return true
    }

    private var pendingMode: (w: Int, h: Int)?

    /// Makes sure the exact mode (point size + HiDPI-ness) is active. macOS sometimes picks the 1x
    /// duplicate the first time it sees this display. Switching modes from THIS process leaves its
    /// CoreGraphics cache stale (later rotations become invisible to it, verified on macOS 26.2), so
    /// the switch runs in a short-lived child: `jandmac set-mode`.
    private func selectMode() -> Bool {
        guard let want = pendingMode else { return false }
        if let m = currentMode(), m.pointW == want.w, m.pointH == want.h, m.pixelW == want.w * (hiDPI ? 2 : 1) {
            return true
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        p.arguments = ["set-mode", "\(displayID)", "\(want.w)", "\(want.h)", hiDPI ? "1" : "0"]
        do { try p.run() } catch { Log.error("set-mode: \(error)"); return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    /// Child-process side of selectMode(). Returns the process exit code.
    static func setMode(displayID: CGDirectDisplayID, pointW: Int, pointH: Int, hiDPI: Bool) -> Int32 {
        for _ in 0..<40 {
            let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
            let all = CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode] ?? []
            let factor = hiDPI ? 2 : 1
            if let mode = all.first(where: { $0.width == pointW && $0.height == pointH && $0.pixelWidth == pointW * factor }) {
                var config: CGDisplayConfigRef?
                guard CGBeginDisplayConfiguration(&config) == .success else { return 1 }
                CGConfigureDisplayWithDisplayMode(config, displayID, mode, nil)
                // .permanently: macOS remembers this mode for the display's fixed IDs next time.
                let r = CGCompleteDisplayConfiguration(config, .permanently)
                if r == .success { Log.info("set-mode: \(pointW)x\(pointH) pt hiDPI=\(hiDPI) applied") ; return 0 }
            }
            usleep(50_000)
        }
        Log.error("set-mode: \(pointW)x\(pointH) pt hiDPI=\(hiDPI) not offered for display \(displayID)")
        return 1
    }

    /// Polls (up to 10 s) until macOS lists the display in the requested mode.
    private func waitUntilOnline() -> Bool {
        var registered = false
        for _ in 0..<200 {
            var ids = [CGDirectDisplayID](repeating: 0, count: 16)
            var count: UInt32 = 0
            CGGetActiveDisplayList(16, &ids, &count)
            if ids.prefix(Int(count)).contains(displayID) {
                if !registered {
                    registered = true
                    Log.info("virtual display \(displayID) registered by CoreGraphics")
                }
                // selectMode() spawns a short-lived child that verifies the mode via its own
                // (fresh) CoreGraphics view before applying it. Do NOT re-verify with this
                // process's currentMode(): our cache stays stale after a mode switch, which used
                // to make this loop re-run set-mode every ~150 ms until the 4 s timeout.
                if selectMode() {
                    if let m = currentMode(), m.pointW == pendingMode?.w, m.pointH == pendingMode?.h {
                        Log.info("virtual display \(displayID) online: \(m.pixelW)x\(m.pixelH) px, \(m.pointW)x\(m.pointH) pt")
                    } else {
                        Log.info("virtual display \(displayID) online: mode applied by set-mode helper")
                    }
                    return true
                }
            }
            // Spin the run loop: CoreGraphics refreshes this process's view of displays from
            // run-loop callbacks, so a plain sleep would keep reading a stale mode list.
            if CFRunLoopRunInMode(.defaultMode, 0.05, false) == .finished { usleep(50_000) }
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        let listed = ids.prefix(Int(count)).contains(displayID)
        Log.error("virtual display \(displayID) did not reach the requested mode within 10 s (CoreGraphics lists \(count): "
            + ids.prefix(Int(count)).map(String.init).joined(separator: ", ")
            + "; ours is \(listed ? "listed at a wrong mode" : "NOT registered — WindowServer refused or is pending")")
        return false
    }
}
