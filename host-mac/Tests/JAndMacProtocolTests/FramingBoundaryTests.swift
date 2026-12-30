import Foundation
import XCTest
@testable import jandmac

final class FramingBoundaryTests: XCTestCase {
    private func v(_ hex: String) -> Data { VectorHex.bytes(hex) }

    func testShortHeaderThenPayload() throws {
        var f = MessageFramer()
        f.append([0x01, 0x00])
        XCTAssertNil(try f.nextMessage())
        f.append([0x00, 0x00, 0x0B])
        XCTAssertNil(try f.nextMessage())
        f.append(Array(v("00 03 09 60 0D 40 01 A4 90 03 01")))
        let msg = try f.nextMessage()
        XCTAssertEqual(msg?.type, 0x01)
        XCTAssertEqual(msg?.payload, v("00 03 09 60 0D 40 01 A4 90 03 01"))
        try f.finish()
    }

    func testShortPayloadOneByteAtATime() throws {
        let frame = v("01 00 00 00 0B 00 03 09 60 0D 40 01 A4 90 03 01")
        var f = MessageFramer()
        for i in 0..<(frame.count - 1) {
            f.append([frame[i]])
            XCTAssertNil(try f.nextMessage())
        }
        f.append([frame[frame.count - 1]])
        let msg = try f.nextMessage()
        XCTAssertEqual(msg?.type, 0x01)
        XCTAssertEqual(msg?.payload.count, 11)
        try f.finish()
    }

    func testStickyPackets() throws {
        let hello = v("01 00 00 00 0B 00 03 09 60 0D 40 01 A4 90 03 01")
        let resize = v("02 00 00 00 06 0D 40 09 60 01 A4")
        var f = MessageFramer()
        f.append(hello + resize)
        let first = try f.nextMessage()
        let second = try f.nextMessage()
        XCTAssertEqual(first?.type, 0x01); XCTAssertEqual(first?.payload, hello.dropFirst(5))
        XCTAssertEqual(second?.type, 0x02); XCTAssertEqual(second?.payload, resize.dropFirst(5))
        XCTAssertNil(try f.nextMessage())
        try f.finish()
    }

    func testCrossPacket() throws {
        let touch = v("03 00 00 00 07 00 00 01 80 00 40 00")
        var f = MessageFramer()
        f.append(Array(touch.prefix(5)))
        XCTAssertNil(try f.nextMessage())
        f.append(Array(touch[5..<7]))
        XCTAssertNil(try f.nextMessage())
        f.append(Array(touch[7...]))
        let msg = try f.nextMessage()
        XCTAssertEqual(msg?.type, 0x03)
        XCTAssertEqual(msg?.payload, v("00 00 01 80 00 40 00"))
        try f.finish()
    }

    func testZeroLengthBackToBack() throws {
        var f = MessageFramer()
        f.append(v("04 00 00 00 00 86 00 00 00 00 04 00 00 00 00"))
        XCTAssertEqual(try f.nextMessage()?.type, 0x04)
        XCTAssertEqual(try f.nextMessage()?.type, 0x86)
        XCTAssertEqual(try f.nextMessage()?.type, 0x04)
        XCTAssertNil(try f.nextMessage())
        try f.finish()
    }

    func test16MiBBoundaryAcceptsIncompletePayload() throws {
        // Legal boundary: Length = 0x01000000 (16 MiB) must not throw, be rejected, nor allocated.
        var f = MessageFramer()
        f.append([0x06, 0x01, 0x00, 0x00, 0x00])
        let incomplete = try f.nextMessage()
        XCTAssertNil(incomplete)
        XCTAssertEqual(f.bufferedBytes, 5)
    }

    func test16MiBPlusOneRejectedAsTooLarge() {
        // Overflow: Length = 0x01000001 (16 MiB + 1) is rejected before payload allocation.
        var g = MessageFramer()
        g.append([0x01, 0x01, 0x00, 0x00, 0x01])
        XCTAssertThrowsError(try g.nextMessage()) { err in
            XCTAssertEqual((err as? ProtocolError)?.code, ProtocolErrorCode.messageTooLarge.rawValue)
        }
    }

    func testEOFAndTruncatedMessage() throws {
        var f = MessageFramer()
        f.append([0x01, 0x00, 0x00])
        XCTAssertThrowsError(try f.finish()) { err in
            XCTAssertEqual((err as? ProtocolError)?.code, ProtocolErrorCode.malformedMessage.rawValue)
        }
        var g = MessageFramer()
        g.append(v("03 00 00 00 07 00 00 01 80 00 40"))
        let partial = try g.nextMessage()
        XCTAssertNil(partial)
        XCTAssertThrowsError(try g.finish())
    }

    func testHeaderSizeAndEndianness() {
        let frame = encodeMessage(.auth, Data(authMessage(testToken).dropFirst(5)))
        XCTAssertEqual(frame.count, 40)
        XCTAssertEqual(Array(frame[1..<5]), [0x00, 0x00, 0x00, 0x23])
        let empty = encodeMessage(.bye)
        XCTAssertEqual(empty, v("86 00 00 00 00"))
    }
}
