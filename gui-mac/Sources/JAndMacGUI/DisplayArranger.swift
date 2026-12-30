import CoreGraphics
import Foundation

enum DisplayArrangerError: LocalizedError {
    case beginFailed(CGError)
    case configureFailed(CGError)
    case completeFailed(CGError)

    var errorDescription: String? {
        switch self {
        case .beginFailed(let code): return "无法开始显示器配置（CGError \(code.rawValue)）"
        case .configureFailed(let code): return "无法修改显示器布局（CGError \(code.rawValue)）"
        case .completeFailed(let code): return "无法应用显示器布局（CGError \(code.rawValue)）"
        }
    }
}

enum DisplayArranger {
    // Must match VirtualDisplay.swift in host-mac.
    static let vendorID: UInt32 = 0x4A44
    static let productID: UInt32 = 0x0001
    static let serialNumber: UInt32 = 0x0001

    static func snapshot() -> DisplaySnapshot {
        let mainID = CGMainDisplayID()
        let mainBounds = CGDisplayBounds(mainID)
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count)
        var phoneID: CGDirectDisplayID?
        for id in ids.prefix(Int(count)) {
            if CGDisplayVendorNumber(id) == vendorID,
               CGDisplayModelNumber(id) == productID,
               CGDisplaySerialNumber(id) == serialNumber {
                phoneID = id
                break
            }
        }
        var phoneBounds = CGRect.zero
        var mirrored = false
        if let phoneID {
            phoneBounds = CGDisplayBounds(phoneID)
            mirrored = CGDisplayIsInMirrorSet(phoneID) != 0 || CGDisplayMirrorsDisplay(phoneID) != 0
        }
        return DisplaySnapshot(mainBounds: mainBounds, phoneID: phoneID, phoneBounds: phoneBounds, mirrored: mirrored)
    }

    /// Applies mirroring or origin placement to the virtual display, relative to the main display's
    /// top-left corner. Changes are applied for the current session without writing system prefs.
    /// The pointer must stay exactly where the user left it: a reconfiguration (or a stray touch
    /// landing at the same moment) may otherwise relocate it onto the extension screen.
    static func apply(mode: StreamMode, phoneID: CGDirectDisplayID, dx: Double, dy: Double) throws {
        let cursorBefore = CGEvent(source: nil)?.location
        var config: CGDisplayConfigRef?
        let begin = CGBeginDisplayConfiguration(&config)
        guard begin == .success else { throw DisplayArrangerError.beginFailed(begin) }

        func cancel(_ error: DisplayArrangerError) -> DisplayArrangerError {
            CGCancelDisplayConfiguration(config)
            return error
        }

        if mode == .mirror {
            let result = CGConfigureDisplayMirrorOfDisplay(config, phoneID, CGMainDisplayID())
            if result != .success { throw cancel(.configureFailed(result)) }
        } else {
            if CGDisplayIsInMirrorSet(phoneID) != 0 || CGDisplayMirrorsDisplay(phoneID) != 0 {
                // kCGNullDirectDisplay (0) disables mirroring.
                let unmirror = CGConfigureDisplayMirrorOfDisplay(config, phoneID, 0)
                if unmirror != .success { throw cancel(.configureFailed(unmirror)) }
            }
            let mainBounds = CGDisplayBounds(CGMainDisplayID())
            let x = Int32((mainBounds.minX + dx).rounded())
            let y = Int32((mainBounds.minY + dy).rounded())
            let result = CGConfigureDisplayOrigin(config, phoneID, x, y)
            if result != .success { throw cancel(.configureFailed(result)) }
        }
        let done = CGCompleteDisplayConfiguration(config, .forSession)
        guard done == .success else { throw DisplayArrangerError.completeFailed(done) }
        if let before = cursorBefore, let after = CGEvent(source: nil)?.location,
           abs(after.x - before.x) > 0.5 || abs(after.y - before.y) > 0.5 {
            CGWarpMouseCursorPosition(before) // 无障碍未授权时静默失败，无副作用
        }
    }

    // MARK: Arrangement geometry (pure functions, also used by the canvas)

    static func defaultArrangement(phoneSize: CGSize, mainSize: CGSize) -> CGPoint {
        CGPoint(x: mainSize.width.rounded(), y: ((mainSize.height - phoneSize.height) / 2).rounded())
    }

    private static func overlaps(dx: CGFloat, dy: CGFloat, phoneSize: CGSize, mainSize: CGSize) -> Bool {
        let ox = min(dx + phoneSize.width, mainSize.width) - max(dx, 0)
        let oy = min(dy + phoneSize.height, mainSize.height) - max(dy, 0)
        return ox > 0.5 && oy > 0.5
    }

    /// Pushes an overlapping phone rectangle to the nearest non-overlapping side of the main screen,
    /// then snaps adjacent edges and aligned centers within `threshold` points.
    static func constrainAndSnap(dx: CGFloat, dy: CGFloat, phoneSize: CGSize, mainSize: CGSize,
                                 threshold: CGFloat = 12) -> CGPoint {
        let pw = phoneSize.width, ph = phoneSize.height
        let mw = mainSize.width, mh = mainSize.height
        guard pw > 0, ph > 0, mw > 0, mh > 0 else { return CGPoint(x: dx, y: dy) }

        var x = dx, y = dy
        if overlaps(dx: x, dy: y, phoneSize: phoneSize, mainSize: mainSize) {
            let candidates = [
                CGPoint(x: -pw, y: dy),
                CGPoint(x: mw, y: dy),
                CGPoint(x: dx, y: -ph),
                CGPoint(x: dx, y: mh),
            ]
            func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
                let ddx = a.x - b.x, ddy = a.y - b.y
                return ddx * ddx + ddy * ddy
            }
            let best = candidates.min { distance($0, CGPoint(x: dx, y: dy)) < distance($1, CGPoint(x: dx, y: dy)) }!
            x = best.x; y = best.y
        }

        // Snap adjacent edges first, then center alignment along the other axis.
        if abs(x + pw) <= threshold { x = -pw }
        if abs(x - mw) <= threshold { x = mw }
        if abs(y + ph) <= threshold { y = -ph }
        if abs(y - mh) <= threshold { y = mh }

        let sideBySide = abs(x + pw) < 0.5 || abs(x - mw) < 0.5
        let stacked = abs(y + ph) < 0.5 || abs(y - mh) < 0.5
        if sideBySide, abs(y - (mh - ph) / 2) <= threshold {
            y = ((mh - ph) / 2).rounded()
        }
        if stacked, abs(x - (mw - pw) / 2) <= threshold {
            x = ((mw - pw) / 2).rounded()
        }

        // Magnetize onto the main display: the cursor can only cross displays that share an edge,
        // so a detached extension screen would be unreachable by the pointer (the gap belongs to
        // no display) — same behavior as the display arrangement in System Settings. The offset
        // along the shared edge is kept, clamped so at least `minOverlap` points stay in common.
        let minOverlap = max(1, min(threshold, min(pw, ph, mw, mh) / 2))
        let verticalOverlap = min(y + ph, mh) - max(y, 0)
        if verticalOverlap >= minOverlap {
            // Slide along the left/right edge of the main display.
            if x >= mw { x = mw } else if x + pw <= 0 { x = -pw }
            y = min(max(y, -(ph - minOverlap)), mh - minOverlap)
        } else {
            // Slide along the top/bottom edge of the main display.
            if y >= mh { y = mh } else { y = -ph }
            x = min(max(x, -(pw - minOverlap)), mw - minOverlap)
        }
        return CGPoint(x: x.rounded(), y: y.rounded())
    }
}

/// Maps phone-relative display coordinates into a fitted canvas.
struct CanvasGeometry {
    let scale: CGFloat
    let viewSize: CGSize
    let miniX: CGFloat   // world minX = min(0, dx)
    let miniY: CGFloat   // world minY = min(0, dy)
    let originX: CGFloat // view x of world minX
    let originY: CGFloat

    /// Keeps the preview comfortably small: the two thumbnails together must stay within half of
    /// the draggable canvas, so there is always free space to drop the phone somewhere else.
    init?(viewSize: CGSize, mainSize: CGSize, phoneSize: CGSize, arrangement: Arrangement, padding: CGFloat = 100) {
        guard viewSize.width > 80, viewSize.height > 80, mainSize.width > 0, mainSize.height > 0,
              phoneSize.width > 0, phoneSize.height > 0 else { return nil }
        let pw = CGFloat(arrangement.dx), py = CGFloat(arrangement.dy)
        let minX = min(0, pw)
        let maxX = max(mainSize.width, pw + phoneSize.width)
        let minY = min(0, py)
        let maxY = max(mainSize.height, py + phoneSize.height)
        let worldW = max(maxX - minX, 1)
        let worldH = max(maxY - minY, 1)
        let availableW = max(viewSize.width - padding * 2, 40)
        let availableH = max(viewSize.height - padding * 2, 40)
        // Layout-independent size: the thumbs are scaled as if the phone sat BESIDE the main
        // display, so switching between side-by-side and stacked arrangements never resizes the
        // preview (the user asked for exactly the same size in both). Only shrink below that
        // reference when the current arrangement would overflow the canvas (far-dragged phone).
        let refW = mainSize.width + phoneSize.width
        let refH = max(mainSize.height, phoneSize.height)
        let reference = min(availableW / refW, availableH / refH) * 0.5
        let fitted = min(availableW / worldW, availableH / worldH)
        let raw = min(reference, fitted)
        self.scale = min(max(raw, 0.02), 0.25)
        self.viewSize = viewSize
        self.miniX = minX
        self.miniY = minY
        self.originX = (viewSize.width - worldW * scale) / 2 - minX * scale
        self.originY = (viewSize.height - worldH * scale) / 2 - minY * scale
    }

    func rect(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) -> CGRect {
        // x/y are world coordinates (main top-left = (0,0), phone may sit at negative x/y).
        // originX/Y already include the -minX offset, so no extra shift here — adding miniX again
        // would pin the main display to the canvas edge whenever the phone sits on its left/top.
        CGRect(x: originX + x * scale, y: originY + y * scale,
               width: width * scale, height: height * scale)
    }

    func mainRect(size: CGSize) -> CGRect { rect(x: 0, y: 0, width: size.width, height: size.height) }

    func phoneRect(size: CGSize, arrangement: Arrangement) -> CGRect {
        rect(x: CGFloat(arrangement.dx), y: CGFloat(arrangement.dy), width: size.width, height: size.height)
    }
}
