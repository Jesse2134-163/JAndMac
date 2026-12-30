import Foundation

/// Wire protocol v2: [u8 type][u32 length][payload], big-endian.
/// v1 is still accepted so an older phone app keeps working (without the client cursor overlay).
enum MsgType: UInt8 {
    case hello = 0x01, resize = 0x02, touch = 0x03, keyframeRequest = 0x04, ping = 0x05
    case config = 0x81, frame = 0x82, pong = 0x85, bye = 0x86, cursor = 0x87
}

/// HELLO capabilities (protocol v2, byte after codecMask).
let capabilityCursorOverlay: UInt8 = 1 << 0

struct Hello { let version, width, height, dpi: Int; let maxFps: Int; let codecMask: UInt8; let capabilities: UInt8 }
struct Touch { let action, pointerId, pointerCount: Int; let x, y: Int } // x/y: 0...65535
struct CursorState: Equatable { let visible: Bool; let shape: UInt8; let x, y: UInt16 }

enum Incoming {
    case hello(Hello)
    case resize(width: Int, height: Int, dpi: Int)
    case touch(Touch)
    case keyframeRequest
    case ping(UInt64)
}

struct ProtocolError: Error, CustomStringConvertible { let description: String }

/// Reads big-endian integers from a payload; throws if it runs short.
struct PayloadReader {
    private let data: [UInt8]
    private var pos = 0
    init(_ data: Data) { self.data = [UInt8](data) }
    var remaining: Int { data.count - pos }

    mutating func u8() throws -> UInt8 {
        guard pos < data.count else { throw ProtocolError(description: "payload too short") }
        defer { pos += 1 }
        return data[pos]
    }
    mutating func u16() throws -> Int { Int(try u8()) << 8 | Int(try u8()) }
    mutating func u64() throws -> UInt64 {
        var v: UInt64 = 0
        for _ in 0..<8 { v = v << 8 | UInt64(try u8()) }
        return v
    }
}

func parseIncoming(type: UInt8, payload: Data) throws -> Incoming {
    var r = PayloadReader(payload)
    switch MsgType(rawValue: type) {
    case .hello:
        let version = try r.u16()
        let width = try r.u16(), height = try r.u16(), dpi = try r.u16()
        let maxFps = Int(try r.u8()), codecMask = try r.u8()
        let capabilities = r.remaining > 0 ? try r.u8() : 0
        return .hello(Hello(version: version, width: width, height: height, dpi: dpi,
                            maxFps: maxFps, codecMask: codecMask, capabilities: capabilities))
    case .resize: return .resize(width: try r.u16(), height: try r.u16(), dpi: try r.u16())
    case .touch:
        return .touch(Touch(action: Int(try r.u8()), pointerId: Int(try r.u8()), pointerCount: Int(try r.u8()),
                            x: try r.u16(), y: try r.u16()))
    case .keyframeRequest: return .keyframeRequest
    case .ping: return .ping(try r.u64())
    default: throw ProtocolError(description: "unknown message type 0x\(String(type, radix: 16))")
    }
}

extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}

/// Frames a message: header + payload.
func encodeMessage(_ type: MsgType, _ payload: Data = Data()) -> Data {
    var d = Data(capacity: 5 + payload.count)
    d.append(type.rawValue)
    d.appendBE(UInt32(payload.count))
    d.append(payload)
    return d
}

/// CONFIG. v2 adds the stream fps after the size so the phone can match its display refresh rate.
/// v3 adds the virtual display's point size so the phone draws the cursor overlay at the Mac's
/// proportion (the arrow is 28×40 pt on the display).
func configMessage(codec: Codec, width: Int, height: Int, fps: Int, parameterSets: Data, protocolVersion: Int,
                   displayWidthPt: Int = 0, displayHeightPt: Int = 0) -> Data {
    var p = Data()
    p.append(codec == .hevc ? 2 : 1)
    p.appendBE(UInt16(width))
    p.appendBE(UInt16(height))
    if protocolVersion >= 2 { p.append(UInt8(clamping: fps)) }
    if protocolVersion >= 3 {
        p.appendBE(UInt16(displayWidthPt))
        p.appendBE(UInt16(displayHeightPt))
    }
    p.append(parameterSets)
    return encodeMessage(.config, p)
}

func frameMessage(keyframe: Bool, ptsMicros: UInt64, accessUnit: Data) -> Data {
    var p = Data(capacity: 9 + accessUnit.count)
    p.append(keyframe ? 1 : 0)
    p.appendBE(ptsMicros)
    p.append(accessUnit)
    return encodeMessage(.frame, p)
}

func pongMessage(_ echoed: UInt64) -> Data {
    var p = Data()
    p.appendBE(echoed)
    return encodeMessage(.pong, p)
}

/// CURSOR: visible, shape (0 = arrow), normalized x/y 0...65535. Always the latest absolute position.
func cursorMessage(_ cursor: CursorState) -> Data {
    var p = Data(capacity: 6)
    p.append(cursor.visible ? 1 : 0)
    p.append(cursor.shape)
    p.appendBE(cursor.x)
    p.appendBE(cursor.y)
    return encodeMessage(.cursor, p)
}
