import CoreMedia
import Foundation
import ScreenCaptureKit

/// Captures one display with ScreenCaptureKit as NV12 (what the hardware encoder wants).
/// Idle screens produce no frames; `lastBuffer` lets us re-send a keyframe when asked.
final class Capturer: NSObject, SCStreamOutput, SCStreamDelegate {
    let queue = DispatchQueue(label: "jandmac.capture")
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    private(set) var lastBuffer: CVPixelBuffer? // only touched on `queue`
    private var stream: SCStream?

    func start(displayID: CGDirectDisplayID, width: Int, height: Int, fps: Int, showsCursor: Bool) async throws {
        let display = try await findDisplay(displayID)
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.width = width
        cfg.height = height
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.queueDepth = 2 // keep the capture-side buffer shallow; the session coalesces to the latest frame
        // v2 phones draw the pointer locally, so it must not be burned into the video. v1 phones get
        // the old behaviour (pointer composited into the frame).
        cfg.showsCursor = showsCursor
        cfg.capturesAudio = false
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
        Log.info("capture started: display \(displayID) → \(width)x\(height) NV12 @ \(fps) fps, cursor \(showsCursor ? "in video" : "client overlay")")
    }

    func stop() async {
        guard let s = stream else { return }
        stream = nil
        try? await s.stopCapture()
        queue.sync { lastBuffer = nil }
        Log.info("capture stopped")
    }

    /// Re-delivers the last captured image (for KEYFRAME_REQUEST while the screen is idle).
    func redeliverLast() {
        queue.async { [self] in
            guard let pb = lastBuffer else { return }
            onFrame?(pb, CMClockGetTime(CMClockGetHostTimeClock()))
        }
    }

    /// Average luma (0…1) of a patch under the pointer in the latest frame; drives the phone-side
    /// adaptive cursor color (dark arrow on light content, light arrow on dark content — macOS
    /// adapts the pointer the same way). `nx`/`ny` are the pointer's normalized position inside the
    /// video, matching the CURSOR message. Returns nil when no frame is available.
    func luminance(nx: Double, ny: Double) -> Double? {
        guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return nil }
        return queue.sync { [self] in
            guard let pb = lastBuffer else { return nil }
            let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
            // Patch centered a little right-down of the tip, where the arrow body sits.
            let side = max(8.0, Double(min(w, h)) * 0.035)
            let cx = nx * Double(w) + side * 0.3
            let cy = ny * Double(h) + side * 0.5
            let x0 = max(0, Int(cx - side / 2)), y0 = max(0, Int(cy - side / 2))
            let x1 = min(w - 1, Int(cx + side / 2)), y1 = min(h - 1, Int(cy + side / 2))
            guard x1 > x0, y1 > y0 else { return nil }
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return nil }
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let p = base.assumingMemoryBound(to: UInt8.self)
            var total = 0
            var count = 0
            var y = y0
            while y <= y1 { // step 2 px: the patch is small, every other pixel is plenty
                let row = y * stride
                var x = x0
                while x <= x1 {
                    total += Int(p[row + x])
                    count += 1
                    x += 2
                }
                y += 2
            }
            guard count > 0 else { return nil }
            // Video-range Y: 16 (black) … 235 (white).
            return (Double(total) / Double(count) - 16.0) / 219.0
        }
    }

    private func findDisplay(_ id: CGDirectDisplayID) async throws -> SCDisplay {
        for _ in 0..<20 { // the new display can take a moment to show up in SCShareableContent
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            if let d = content.displays.first(where: { $0.displayID == id }) { return d }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw ProtocolError(description: "display \(id) not visible to ScreenCaptureKit")
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid, let pb = sb.imageBuffer else { return }
        // Only .complete frames carry a new image; .idle etc. mean "nothing changed".
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete else { return }
        lastBuffer = pb
        onFrame?(pb, sb.presentationTimeStamp)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Log.error("capture stopped by system: \(error.localizedDescription)")
    }
}
