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
    /// Exact bounds snapshot shared with CONFIG and TOUCH (single normalization baseline).
    private var bounds: CGRect = .zero
    private var last: CursorState?
    private var onChange: ((CursorState) -> Void)?
    private var lightShape = false
    private var pollCount = 0
    private let pointerProvider: () -> CGPoint

    /// Defaults to the live Quartz pointer; injectable so tests can control pointer movement.
    init(pointerProvider: @escaping () -> CGPoint = CursorTracker.systemPointer) {
        self.pointerProvider = pointerProvider
    }

    static func systemPointer() -> CGPoint {
        CGEvent(source: nil)?.location ?? CGPoint(x: -1_000_000, y: -1_000_000)
    }

    /// Normalizes a 0...1 fraction to 0...65535 with round-half-away-from-zero (P3-3). The Android
    /// touch path uses the same scale and rounding (`TouchSender.normalizeTouchCoordinate`).
    static func normalizedU16(_ fraction: Double) -> UInt16 {
        UInt16(Swift.min(65535, Swift.max(0, Int((fraction * 65535).rounded()))))
    }

    func start(bounds: CGRect, onChange: @escaping (CursorState) -> Void) {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            self.bounds = bounds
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
            bounds = .zero
            last = nil
            onChange = nil
            luminanceProvider = nil
            lightShape = false
        }
    }

    /// Re-emits the current pointer state immediately even when it has not changed since the last
    /// poll (P1-5). The phone asks for a keyframe when its Surface is rebuilt (e.g. returning from
    /// the background); without this a static pointer would stay hidden until the mouse moved.
    func forceSend() {
        queue.async { [self] in
            last = nil
            poll()
        }
    }

    private func poll() {
        guard let change = onChange else { return }
        guard bounds.width > 0, bounds.height > 0 else { return }
        let location = pointerProvider()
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
            state = CursorState(visible: true, shape: lightShape ? Self.shapeArrowLight : Self.shapeArrow,
                                x: Self.normalizedU16(nx), y: Self.normalizedU16(ny))
        }
        if state != last {
            last = state
            change(state)
        }
    }
}
