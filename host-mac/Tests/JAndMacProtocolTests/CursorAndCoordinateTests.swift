import CoreGraphics
import Foundation
import XCTest
@testable import jandmac

/// Audit E.2 host-side checks: P1-5 forced cursor resend and P3-3 coordinate normalization.
final class CursorAndCoordinateTests: XCTestCase {

    // MARK: P3-3 normalization vectors (mirrored by TouchNormalizationTest.kt on Android)

    /// Same vector table as the Android test: 16-bit round-half-up over 0...65535, clamped.
    func testNormalizedU16Vectors() {
        let vectors: [(Double, UInt16)] = [
            (0.0, 0),
            (0.001, 66),      // 65.535 rounds to 66 (truncation would give 65)
            (0.25, 16384),    // 16383.75
            (0.5, 32768),     // 32767.5 rounds half away from zero
            (1.0 / 3.0, 21845),
            (2.0 / 3.0, 43690),
            (1.0, 65535),
            (-0.25, 0),       // clamped
            (1.25, 65535),    // clamped
        ]
        for (fraction, expected) in vectors {
            XCTAssertEqual(CursorTracker.normalizedU16(fraction), expected, "fraction \(fraction)")
        }
    }

    func testTouchDisplayPointIsInverseOfNormalization() {
        let bounds = CGRect(x: -1200, y: 0, width: 1200, height: 1696)
        let origin = InputInjector.displayPoint(x: 0, y: 0, bounds: bounds)
        XCTAssertEqual(origin.x, -1200, accuracy: 1e-9)
        XCTAssertEqual(origin.y, 0, accuracy: 1e-9)
        let far = InputInjector.displayPoint(x: 65535, y: 65535, bounds: bounds)
        XCTAssertEqual(far.x, 0, accuracy: 1e-9)
        XCTAssertEqual(far.y, 1696, accuracy: 1e-9)
        let center = InputInjector.displayPoint(x: 32768, y: 32768, bounds: bounds)
        XCTAssertEqual(center.x, -600, accuracy: 0.05)
        XCTAssertEqual(center.y, 848, accuracy: 0.05)
    }

    // MARK: P1-5 forced CURSOR after Surface rebuild

    /// A static pointer must be re-sent when the phone asks for a keyframe after rebuilding its
    /// Surface; the 8 ms poll normally suppresses unchanged states.
    func testForceSendReemitsUnchangedPointerState() {
        let tracker = CursorTracker(pointerProvider: { CGPoint(x: 150, y: 50) })
        let first = expectation(description: "initial cursor state")
        let forced = expectation(description: "forced cursor resend")
        let lock = NSLock()
        var count = 0
        var states: [CursorState] = []

        defer { tracker.stop() }
        tracker.start(bounds: CGRect(x: 0, y: 0, width: 300, height: 100)) { state in
            lock.lock()
            count += 1
            let n = count
            states.append(state)
            lock.unlock()
            if n == 1 { first.fulfill() } else if n == 2 { forced.fulfill() }
        }

        wait(for: [first], timeout: 2.0)
        // The timer keeps polling every 8 ms, but the unchanged state must not be re-emitted.
        Thread.sleep(forTimeInterval: 0.1)
        lock.lock()
        let beforeForce = count
        lock.unlock()
        XCTAssertEqual(beforeForce, 1, "unchanged pointer must not resend without forceSend")

        tracker.forceSend()
        wait(for: [forced], timeout: 2.0)

        lock.lock()
        let snapshot = states
        let total = count
        lock.unlock()
        XCTAssertEqual(total, 2)
        XCTAssertEqual(snapshot.last?.visible, true)
        XCTAssertEqual(snapshot.last?.x, 32768)
        XCTAssertEqual(snapshot.last?.y, 32768)
        XCTAssertEqual(snapshot.first, snapshot.last, "forced resend must repeat the exact current state")
    }
}
