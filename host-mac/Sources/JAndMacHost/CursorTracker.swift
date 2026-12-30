import CoreGraphics
import Foundation

/// Polls the pointer position and reports it as a normalized position inside the virtual display.
/// The pointer is rendered by the phone, so moving it never touches capture, encode, or decode.
/// Polling (instead of an event tap) also picks up pointer moves produced by injected touches, and
/// needs no Input Monitoring permission.
final class CursorTracker {
    static let shapeArrow: UInt8 = 0       // dark arrow (macOS asset) for light content
    static let shapeArrowLight: UInt8 = 1  // light arrow (inverted asset) for dark content

    /// Samples frame luma under the pointer (Capturer.luminance) so the phone can match macOS's
    /// adaptive pointer color. Nil provider or nil luma keeps the current variant.
    var luminanceProvider: ((_ nx: Double, _ ny: Double) -> Double?)?

    private let queue = DispatchQueue(label: "jandmac.cursor", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var displayID: CGDirectDisplayID = 0
    private var last: CursorState?
    private var onChange: ((CursorState) -> Void)?
    private var lightShape = false
    private var pollCount = 0

    func start(displayID: CGDirectDisplayID, onChange: @escaping (CursorState) -> Void) {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            self.displayID = displayID
            self.onChange = onChange
            last = nil
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(8), leeway: .milliseconds(2))
            t.setEventHandler { [weak self] in self?.poll() }
            timer = t
            t.resume()
        }
    }

    func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            displayID = 0
            last = nil
            onChange = nil
            luminanceProvider = nil
            lightShape = false
        }
    }

    private func poll() {
        guard displayID != 0, let change = onChange else { return }
        let bounds = CGDisplayBounds(displayID)
        guard bounds.width > 0, bounds.height > 0 else { return }
        let location = CGEvent(source: nil)?.location ?? CGPoint(x: -1_000_000, y: -1_000_000)
        let inside = location.x >= bounds.minX && location.x < bounds.maxX &&
                     location.y >= bounds.minY && location.y < bounds.maxY
        var state = CursorState(visible: false, shape: lightShape ? Self.shapeArrowLight : Self.shapeArrow, x: 0, y: 0)
        if inside {
            let nx = (location.x - bounds.minX) / bounds.width
            let ny = (location.y - bounds.minY) / bounds.height
            // Re-pick the variant at ~16 Hz; hysteresis keeps a noisy patch from flickering.
            pollCount += 1
            if pollCount % 8 == 0, let luma = luminanceProvider?(nx, ny) {
                if lightShape ? luma > 0.58 : luma < 0.42 { lightShape.toggle() }
            }
            let x = UInt16(Swift.min(65535, Swift.max(0, Int((nx * 65535).rounded()))))
            let y = UInt16(Swift.min(65535, Swift.max(0, Int((ny * 65535).rounded()))))
            state = CursorState(visible: true, shape: lightShape ? Self.shapeArrowLight : Self.shapeArrow, x: x, y: y)
        }
        if state != last {
            last = state
            change(state)
        }
    }
}
