import CoreMedia
import Foundation
import VideoToolbox

/// Hardware HEVC/H.264 encoder tuned for low latency: no B-frames, real-time, capped bitrate.
final class Encoder {
    let codec: Codec
    let width: Int, height: Int
    /// Mbps actually configured. `bitrateMbps == 0` in Config means "pick from resolution × fps".
    let effectiveBitrateMbps: Double
    private var session: VTCompressionSession?
    private let lock = NSLock()
    private var forceKey = true // first frame is always a keyframe
    /// Called on a VideoToolbox thread with each encoded frame.
    var onOutput: ((CMSampleBuffer) -> Void)?
    /// Called when a submitted frame produced no output, so the latest-frame gate can release.
    var onFailure: (() -> Void)?

    /// Rule-of-thumb bitrate for high-motion desktop content at about 0.18 bits per pixel.
    /// 1080p60 ≈ 22 Mbit/s, 1600p60 ≈ 44 Mbit/s, 4K60 capped at 80 Mbit/s.
    static func autoBitrateMbps(width: Int, height: Int, fps: Int) -> Double {
        let raw = 0.18 * Double(width) * Double(height) * Double(fps) / 1_000_000
        return Swift.min(80, Swift.max(12, raw))
    }

    init?(codec: Codec, width: Int, height: Int, fps: Int, bitrateMbps: Double) {
        self.codec = codec
        self.width = width
        self.height = height
        let effective = bitrateMbps > 0 ? bitrateMbps : Self.autoBitrateMbps(width: width, height: height, fps: fps)
        self.effectiveBitrateMbps = effective
        let type = codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        var spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
        ]
        var s: VTCompressionSession?
        var status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: type,
                                                encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
                                                compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        var lowLatency = true
        if status != noErr { // low-latency rate control isn't offered for every codec: retry without it
            spec.removeValue(forKey: kVTVideoEncoderSpecification_EnableLowLatencyRateControl)
            lowLatency = false
            status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: type,
                                                encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
                                                compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        }
        guard status == noErr, let s else {
            Log.error("VTCompressionSessionCreate(\(codec.rawValue), \(width)x\(height)) failed: \(status)")
            return nil
        }
        session = s
        let bitrate = Int(effective * 1_000_000)
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber)
        set(kVTCompressionPropertyKey_AverageBitRate, bitrate as CFNumber)
        // Allow short bursts (fast scrolling, window drags) while keeping the average near target.
        set(kVTCompressionPropertyKey_DataRateLimits, [Double(bitrate) * 2.0 / 8, 1.0] as CFArray)
        // A shorter GOP bounds recovery time after loss; 2 s at 60 fps.
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, Swift.max(1, fps * 2) as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 2.0 as CFNumber)
        set(kVTCompressionPropertyKey_ProfileLevel,
            codec == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
        VTCompressionSessionPrepareToEncodeFrames(s)
        let source = bitrateMbps > 0 ? "manual" : "auto"
        Log.info(String(format: "encoder: %@ %dx%d @ %d fps, %.1f Mbit/s (%@), hardware, low-latency RC %@",
                        codec.rawValue, width, height, fps, effective, source, lowLatency ? "on" : "off"))
    }

    private func set(_ key: CFString, _ value: CFTypeRef?) {
        guard let session else { return }
        let st = VTSessionSetProperty(session, key: key, value: value)
        if st != noErr { Log.info("encoder: property \(key) not accepted (\(st)), continuing") }
    }

    func requestKeyframe() { lock.lock(); forceKey = true; lock.unlock() }

    func encode(_ pb: CVPixelBuffer, pts: CMTime) {
        guard let session else { onFailure?(); return }
        lock.lock(); let key = forceKey; forceKey = false; lock.unlock()
        let props = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: pts, duration: .invalid,
                                                     frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sb in
            guard status == noErr, let sb else {
                if status != noErr { Log.error("encode callback status \(status)") }
                self?.onFailure?()
                return
            }
            self?.onOutput?(sb)
        }
        if status != noErr {
            Log.error("VTCompressionSessionEncodeFrame failed: \(status)")
            requestKeyframe()
            onFailure?()
        }
    }

    /// Blocks until queued frames are out (selftest).
    func flush() { if let session { VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid) } }

    func invalidate() {
        guard let s = session else { return }
        session = nil
        VTCompressionSessionInvalidate(s)
    }

    deinit { invalidate() }

    static func hardwareAvailable(_ codec: Codec) -> Bool {
        let type = codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        var encoderID: CFString?
        var props: CFDictionary?
        return VTCopySupportedPropertyDictionaryForEncoder(width: 1920, height: 1080, codecType: type, encoderSpecification: spec,
                                                           encoderIDOut: &encoderID, supportedPropertiesOut: &props) == noErr
    }
}
