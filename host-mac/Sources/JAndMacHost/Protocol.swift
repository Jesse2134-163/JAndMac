import Foundation

/// Wire protocol v3: [u8 type][u32 length][payload], big-endian.
/// V1 official baseline: Host v3 <-> Android v3 only; no unauthenticated legacy channel.
enum MsgType: UInt8 {
    case hello = 0x01, resize = 0x02, touch = 0x03, keyframeRequest = 0x04, ping = 0x05
    case auth = 0x06
    case errorFromClient = 0x07
    case config = 0x81, frame = 0x82
    case errorToClient = 0x83
    case pong = 0x85, bye = 0x86, cursor = 0x87

    /// Direction: true for Android -> Host messages.
    var isClientToHost: Bool {
        switch self {
        case .hello, .resize, .touch, .keyframeRequest, .ping, .auth, .errorFromClient: return true
        case .config, .frame, .errorToClient, .pong, .bye, .cursor: return false
        }
    }
}

/// Frozen V1 error codes (docs/PROTOCOL.md §5.11). Do not renumber or invent codes.
enum ProtocolErrorCode: UInt16 {
    case authRequired = 0x0001
    case authFailed = 0x0002
    case authTimeout = 0x0003
    case authInProgress = 0x0004
    case unsupportedVersion = 0x0010
    case malformedMessage = 0x0011
    case unexpectedMessage = 0x0012
    case messageTooLarge = 0x0013
    case decoderConfigureFailed = 0x0020
    case decoderRuntimeFailed = 0x0021
    case encoderInitFailed = 0x0030
    case encoderRuntimeFailed = 0x0031
    case captureFailed = 0x0040
    case displayTerminated = 0x0041
    case internalError = 0x0050

    /// True when this code may be carried by H->A ERROR (0x83).
    var isHostToClient: Bool {
        switch self {
        case .authRequired, .authFailed, .authTimeout, .authInProgress, .unsupportedVersion,
             .malformedMessage, .unexpectedMessage, .messageTooLarge,
             .encoderInitFailed, .encoderRuntimeFailed, .captureFailed, .displayTerminated,
             .internalError: return true
        case .decoderConfigureFailed, .decoderRuntimeFailed: return false
        }
    }

    /// True when this code may be carried by A->H ERROR (0x07).
    var isClientToHost: Bool {
        switch self {
        case .malformedMessage, .messageTooLarge, .decoderConfigureFailed,
             .decoderRuntimeFailed, .internalError: return true
        default: return false
        }
    }
}

let protocolVersion3 = 3
let maxMessagePayload = 16 * 1024 * 1024
let tokenLength = 32
let authMethodBearer = 1
let authPayloadLength = 3 + tokenLength // 35; complete AUTH message = 40 bytes
let maxErrorMessageLength = 512
let errorHeaderLength = 4

/// HELLO capabilities (protocol v3, byte after codecMask).
let capabilityCursorOverlay: UInt8 = 1 << 0

struct Hello { let version, width, height, dpi: Int; let maxFps: Int; let codecMask: UInt8; let capabilities: UInt8 }
struct Touch { let action, pointerId, pointerCount: Int; let x, y: Int } // x/y: 0...65535
struct CursorState: Equatable { let visible: Bool; let shape: UInt8; let x, y: UInt16 }

/// AUTH payload: method=1, tokenLength=32, token[32] raw bytes (never logged).
struct AuthPayload: Equatable {
    let method: UInt8
    let tokenLength: UInt16
    let token: [UInt8]
}

/// ERROR payload: u16 code + u16 messageLength + UTF-8 message (<= 512 bytes, token-free).
struct ErrorPayload: Equatable {
    let code: UInt16
    let message: String
}

enum Incoming {
    case hello(Hello)
    case resize(width: Int, height: Int, dpi: Int)
    case touch(Touch)
    case keyframeRequest
    case ping(UInt64)
}

struct ProtocolError: Error, CustomStringConvertible {
    let description: String
    let code: UInt16?
    init(description: String, code: UInt16? = nil) {
        self.description = description
        self.code = code
    }
    init(description: String, code: ProtocolErrorCode) {
        self.description = description
        self.code = code.rawValue
    }
}

/// Reads big-endian integers from a payload; throws a ProtocolError on any bounds violation.
struct PayloadReader {
    private let data: [UInt8]
    private var pos = 0
    init(_ data: Data) { self.data = [UInt8](data) }
    var remaining: Int { data.count - pos }

    private func short(_ what: String) -> ProtocolError {
        ProtocolError(description: "payload too short for \(what)", code: .malformedMessage)
    }
    private func malformed(_ what: String) -> ProtocolError {
        ProtocolError(description: "malformed \(what)", code: .malformedMessage)
    }

    mutating func u8() throws -> UInt8 {
        guard pos < data.count else { throw short("u8") }
        defer { pos += 1 }
        return data[pos]
    }
    mutating func u16() throws -> Int { Int(try u8()) << 8 | Int(try u8()) }
    mutating func u32() throws -> UInt32 {
        var v: UInt32 = 0
        for _ in 0..<4 { v = v << 8 | UInt32(try u8()) }
        return v
    }
    mutating func u64() throws -> UInt64 {
        var v: UInt64 = 0
        for _ in 0..<8 { v = v << 8 | UInt64(try u8()) }
        return v
    }
    mutating func bytes(_ count: Int) throws -> [UInt8] {
        guard count >= 0, remaining >= count else { throw short("\(count) bytes") }
        defer { pos += count }
        return Array(data[pos..<(pos + count)])
    }
    mutating func requireExactLength(_ expected: Int, _ what: String) throws {
        guard data.count == expected else { throw malformed("\(what) length \(data.count), expected \(expected)") }
    }
    mutating func requireMinLength(_ minimum: Int, _ what: String) throws {
        guard data.count >= minimum else { throw malformed("\(what) length \(data.count), minimum \(minimum)") }
    }
    mutating func requireEmpty() throws {
        guard remaining == 0 else { throw malformed("trailing bytes (\(remaining))") }
    }
    mutating func require(_ condition: Bool, _ what: String) throws {
        guard condition else { throw malformed(what) }
    }
}

/// Parses a 35-byte AUTH payload; rejects any deviation as MALFORMED_MESSAGE.
func parseAuth(payload: Data) throws -> AuthPayload {
    guard payload.count == authPayloadLength else {
        throw ProtocolError(description: "AUTH length \(payload.count), expected \(authPayloadLength)", code: .malformedMessage)
    }
    var r = PayloadReader(payload)
    let method = try r.u8()
    let tokenLen = try r.u16()
    guard method == Int(authMethodBearer), tokenLen == tokenLength else {
        throw ProtocolError(description: "AUTH method/tokenLength invalid", code: .malformedMessage)
    }
    let token = try r.bytes(tokenLength)
    try r.requireEmpty()
    return AuthPayload(method: method, tokenLength: UInt16(tokenLen), token: token)
}

/// Encodes a complete 40-byte AUTH message (5-byte header + 35-byte payload).
func authMessage(_ token: [UInt8]) -> Data {
    precondition(token.count == tokenLength, "AUTH token must be \(tokenLength) bytes")
    var p = Data(capacity: authPayloadLength)
    p.append(UInt8(authMethodBearer))
    p.appendBE(UInt16(tokenLength))
    p.append(contentsOf: token)
    return encodeMessage(.auth, p)
}

/// Parses a 4+M byte ERROR payload for the given direction (0x07 A->H, 0x83 H->A).
func parseError(type: UInt8, payload: Data) throws -> ErrorPayload {
    guard let msgType = MsgType(rawValue: type),
          (msgType == .errorFromClient || msgType == .errorToClient) else {
        throw ProtocolError(description: "not an ERROR type 0x\(String(type, radix: 16))", code: .malformedMessage)
    }
    guard payload.count >= errorHeaderLength else {
        throw ProtocolError(description: "ERROR payload too short", code: .malformedMessage)
    }
    var r = PayloadReader(payload)
    let code = try r.u16()
    let msgLen = try r.u16()
    guard msgLen <= maxErrorMessageLength, msgLen == r.remaining else {
        throw ProtocolError(description: "ERROR messageLength mismatch", code: .malformedMessage)
    }
    guard let known = ProtocolErrorCode(rawValue: UInt16(code)),
          (msgType == .errorToClient ? known.isHostToClient : known.isClientToHost) else {
        throw ProtocolError(description: "ERROR code 0x\(String(code, radix: 16)) invalid for direction", code: .malformedMessage)
    }
    let bytes = try r.bytes(msgLen)
    guard let text = String(data: Data(bytes), encoding: .utf8) else {
        throw ProtocolError(description: "ERROR message is not valid UTF-8", code: .malformedMessage)
    }
    try r.requireEmpty()
    return ErrorPayload(code: UInt16(code), message: text)
}

/// Encodes a complete ERROR message. Callers must never place tokens or sensitive content in `message`.
func errorMessage(type: MsgType, code: ProtocolErrorCode, message: String = "") -> Data {
    precondition(type == .errorFromClient || type == .errorToClient, "ERROR type/direction mismatch")
    precondition((type == .errorToClient ? code.isHostToClient : code.isClientToHost), "ERROR code/direction mismatch")
    let utf8 = Data(message.utf8)
    precondition(utf8.count <= maxErrorMessageLength, "ERROR message too long")
    var p = Data(capacity: errorHeaderLength + utf8.count)
    p.appendBE(code.rawValue)
    p.appendBE(UInt16(utf8.count))
    p.append(utf8)
    return encodeMessage(type, p)
}

/// Strict v3 parsing of client-to-host messages (AUTH/ERROR are parsed separately by their own entry points).
func parseIncoming(type: UInt8, payload: Data) throws -> Incoming {
    var r = PayloadReader(payload)
    switch MsgType(rawValue: type) {
    case .hello:
        try r.requireMinLength(2, "HELLO")
        let version = try r.u16()
        guard version == protocolVersion3 else {
            throw ProtocolError(description: "unsupported HELLO version \(version)", code: .unsupportedVersion)
        }
        try r.requireExactLength(11, "HELLO")
        let width = try r.u16(), height = try r.u16(), dpi = try r.u16()
        let maxFps = Int(try r.u8()), codecMask = try r.u8(), capabilities = try r.u8()
        try r.require((64...8192).contains(width), "HELLO.width out of range")
        try r.require((64...8192).contains(height), "HELLO.height out of range")
        try r.require((72...1000).contains(dpi), "HELLO.dpi out of range")
        try r.require((1...240).contains(maxFps), "HELLO.maxFps out of range")
        try r.require(codecMask == 1 || codecMask == 2 || codecMask == 3, "HELLO.codecMask invalid")
        try r.require(capabilities == 0 || capabilities == 1, "HELLO.capabilities invalid")
        try r.requireEmpty()
        return .hello(Hello(version: version, width: width, height: height, dpi: dpi,
                            maxFps: maxFps, codecMask: codecMask, capabilities: capabilities))
    case .resize:
        try r.requireExactLength(6, "RESIZE")
        let width = try r.u16(), height = try r.u16(), dpi = try r.u16()
        try r.require((64...8192).contains(width), "RESIZE.width out of range")
        try r.require((64...8192).contains(height), "RESIZE.height out of range")
        try r.require((72...1000).contains(dpi), "RESIZE.dpi out of range")
        try r.requireEmpty()
        return .resize(width: width, height: height, dpi: dpi)
    case .touch:
        try r.requireExactLength(7, "TOUCH")
        let action = Int(try r.u8()), pointerId = Int(try r.u8()), pointerCount = Int(try r.u8())
        let x = try r.u16(), y = try r.u16()
        try r.require((0...3).contains(action), "TOUCH.action out of range")
        try r.require((0...31).contains(pointerId), "TOUCH.pointerId out of range")
        try r.require((1...10).contains(pointerCount), "TOUCH.pointerCount out of range")
        try r.requireEmpty()
        return .touch(Touch(action: action, pointerId: pointerId, pointerCount: pointerCount, x: x, y: y))
    case .keyframeRequest:
        try r.requireExactLength(0, "KEYFRAME_REQUEST")
        return .keyframeRequest
    case .ping:
        try r.requireExactLength(8, "PING")
        return .ping(try r.u64())
    case .auth, .errorFromClient:
        throw ProtocolError(description: "unexpected client-to-host type 0x\(String(type, radix: 16))", code: .unexpectedMessage)
    default:
        throw ProtocolError(description: "unknown message type 0x\(String(type, radix: 16))", code: .malformedMessage)
    }
}

struct ConfigMessage: Equatable {
    let codec: Int, width: Int, height: Int, fps: Int
    let displayWidthPt: Int, displayHeightPt: Int
    let parameterSets: Data
}

struct FrameMessage: Equatable {
    let keyframe: Bool, ptsMicros: UInt64, accessUnit: Data
}

enum HostMessage: Equatable {
    case config(ConfigMessage)
    case frame(FrameMessage)
    case pong(UInt64)
    case bye
    case cursor(CursorState)
    case error(ErrorPayload)
}

/// True when Annex B bytes begin with a 3- or 4-byte start code.
func hasAnnexBStartCode(_ bytes: [UInt8]) -> Bool {
    guard bytes.count >= 3 else { return false }
    if bytes[0] == 0 && bytes[1] == 0 && bytes[2] == 1 { return true }
    return bytes.count >= 4 && bytes[0] == 0 && bytes[1] == 0 && bytes[2] == 0 && bytes[3] == 1
}

/// Strict v3 parsing of host-to-client messages (pure, network-independent).
func parseHostMessage(type: UInt8, payload: Data) throws -> HostMessage {
    var r = PayloadReader(payload)
    switch MsgType(rawValue: type) {
    case .config:
        try r.requireMinLength(11, "CONFIG")
        let codec = Int(try r.u8())
        let width = try r.u16(), height = try r.u16(), fps = Int(try r.u8())
        let ptW = try r.u16(), ptH = try r.u16()
        try r.require(codec == 1 || codec == 2, "CONFIG.codec invalid")
        try r.require((64...8192).contains(width), "CONFIG.width out of range")
        try r.require((64...8192).contains(height), "CONFIG.height out of range")
        try r.require((1...240).contains(fps), "CONFIG.fps out of range")
        try r.require((0...8192).contains(ptW), "CONFIG.displayWidthPt out of range")
        try r.require((0...8192).contains(ptH), "CONFIG.displayHeightPt out of range")
        let parameterSets = try r.bytes(r.remaining)
        try r.require(!parameterSets.isEmpty && hasAnnexBStartCode(parameterSets), "CONFIG parameter sets invalid")
        return .config(ConfigMessage(codec: codec, width: width, height: height, fps: fps,
                                     displayWidthPt: ptW, displayHeightPt: ptH, parameterSets: Data(parameterSets)))
    case .frame:
        try r.requireMinLength(10, "FRAME")
        let flag = try r.u8()
        try r.require(flag == 0 || flag == 1, "FRAME.keyframe invalid")
        let pts = try r.u64()
        let au = try r.bytes(r.remaining)
        try r.require(hasAnnexBStartCode(au), "FRAME access unit invalid")
        return .frame(FrameMessage(keyframe: flag == 1, ptsMicros: pts, accessUnit: Data(au)))
    case .cursor:
        try r.requireExactLength(6, "CURSOR")
        let visible = try r.u8(), shape = try r.u8()
        try r.require(visible == 0 || visible == 1, "CURSOR.visible invalid")
        try r.require(shape == 0 || shape == 1, "CURSOR.shape invalid")
        let x = try r.u16(), y = try r.u16()
        try r.requireEmpty()
        return .cursor(CursorState(visible: visible == 1, shape: UInt8(shape), x: UInt16(x), y: UInt16(y)))
    case .pong:
        try r.requireExactLength(8, "PONG")
        return .pong(try r.u64())
    case .bye:
        try r.requireExactLength(0, "BYE")
        return .bye
    case .errorToClient:
        return .error(try parseError(type: type, payload: payload))
    default:
        throw ProtocolError(description: "unexpected host-to-client type 0x\(String(type, radix: 16))", code: .unexpectedMessage)
    }
}

/// Strict 5-byte header + Length framed reader over a TCP byte stream (pure, socket-independent).
struct MessageFramer {
    private var buffer: [UInt8] = []
    var bufferedBytes: Int { buffer.count }

    mutating func append(_ bytes: [UInt8]) { buffer.append(contentsOf: bytes) }
    mutating func append(_ data: Data) { buffer.append(contentsOf: data) }
    mutating func reset() { buffer.removeAll(keepingCapacity: true) }

    /// Returns nil while more bytes are needed. Throws MESSAGE_TOO_LARGE before any payload allocation.
    mutating func nextMessage() throws -> (type: UInt8, payload: Data)? {
        guard buffer.count >= 5 else { return nil }
        let type = buffer[0]
        let length = Int(buffer[1]) << 24 | Int(buffer[2]) << 16 | Int(buffer[3]) << 8 | Int(buffer[4])
        guard length <= maxMessagePayload else {
            throw ProtocolError(description: "message too large (\(length) bytes)", code: .messageTooLarge)
        }
        guard buffer.count >= 5 + length else { return nil }
        let payload = Data(buffer[5..<(5 + length)])
        buffer.removeFirst(5 + length)
        return (type, payload)
    }

    /// Call at EOF: any leftover bytes are an incomplete message.
    func finish() throws {
        guard buffer.isEmpty else {
            throw ProtocolError(description: "truncated message (\(buffer.count) buffered bytes)", code: .malformedMessage)
        }
    }
}

extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}

/// Frames a message: header + payload.
func encodeMessage(_ type: MsgType, _ payload: Data = Data()) -> Data {
    precondition(payload.count <= maxMessagePayload, "payload exceeds 16 MiB")
    var d = Data(capacity: 5 + payload.count)
    d.append(type.rawValue)
    d.appendBE(UInt32(payload.count))
    d.append(payload)
    return d
}

/// CONFIG v3: codec, width, height, fps, virtual display point size, Annex B parameter sets.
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
