import Foundation
import XCTest
@testable import jandmac

/// Legal vectors 1.1–1.12, illegal vectors N1–N24, trailing bytes and field boundaries.
final class StrictProtocolTests: XCTestCase {
    private func v(_ hex: String) -> Data { VectorHex.bytes(hex) }

    private func assertMalformed(_ body: () throws -> Void, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try body(), file: file, line: line) { err in
            XCTAssertEqual((err as? ProtocolError)?.code, ProtocolErrorCode.malformedMessage.rawValue, file: file, line: line)
        }
    }

    // MARK: - Legal vectors 1.1–1.12

    func testLegalVectors() throws {
        let hello = try parseIncoming(type: 0x01, payload: v("00 03 09 60 0D 40 01 A4 90 03 01"))
        guard case .hello(let h) = hello else { return XCTFail("HELLO") }
        XCTAssertEqual(h.version, 3); XCTAssertEqual(h.width, 2400); XCTAssertEqual(h.height, 3392)
        XCTAssertEqual(h.dpi, 420); XCTAssertEqual(h.maxFps, 144); XCTAssertEqual(h.codecMask, 3); XCTAssertEqual(h.capabilities, 1)

        let resize = try parseIncoming(type: 0x02, payload: v("0D 40 09 60 01 A4"))
        guard case .resize(let w, let ht, let dpi) = resize else { return XCTFail("RESIZE") }
        XCTAssertEqual([w, ht, dpi], [3392, 2400, 420])

        let touch = try parseIncoming(type: 0x03, payload: v("00 00 01 80 00 40 00"))
        guard case .touch(let t) = touch else { return XCTFail("TOUCH") }
        XCTAssertEqual([t.action, t.pointerId, t.pointerCount, t.x, t.y], [0, 0, 1, 0x8000, 0x4000])

        guard case .keyframeRequest = try parseIncoming(type: 0x04, payload: Data()) else { return XCTFail("KEYFRAME_REQUEST") }
        guard case .ping(let micros) = try parseIncoming(type: 0x05, payload: v("00 00 00 00 00 0F 42 40")) else { return XCTFail("PING") }
        XCTAssertEqual(micros, 1_000_000)

        guard case .config(let cfg) = try parseHostMessage(type: 0x81, payload: v("02 09 60 0D 40 3C 03 92 05 0C 00 00 00 01 40 01 0C 01")) else {
            return XCTFail("CONFIG")
        }
        XCTAssertEqual([cfg.codec, cfg.width, cfg.height, cfg.fps, cfg.displayWidthPt, cfg.displayHeightPt], [2, 2400, 3392, 60, 914, 1292])
        XCTAssertEqual(cfg.parameterSets, v("00 00 00 01 40 01 0C 01"))

        guard case .frame(let frame) = try parseHostMessage(type: 0x82, payload: v("01 00 00 00 00 00 0F 42 40 00 00 00 01 26 01")) else {
            return XCTFail("FRAME")
        }
        XCTAssertTrue(frame.keyframe); XCTAssertEqual(frame.ptsMicros, 1_000_000)
        XCTAssertEqual(frame.accessUnit, v("00 00 00 01 26 01"))

        guard case .bye = try parseHostMessage(type: 0x86, payload: Data()) else { return XCTFail("BYE") }
        guard case .cursor(let cursor) = try parseHostMessage(type: 0x87, payload: v("01 00 80 00 40 00")) else { return XCTFail("CURSOR") }
        XCTAssertEqual(cursor.visible, true)
        XCTAssertEqual([Int(cursor.shape), Int(cursor.x), Int(cursor.y)], [0, 0x8000, 0x4000])
        guard case .pong(let echoed) = try parseHostMessage(type: 0x85, payload: v("00 00 00 00 00 0F 42 40")) else { return XCTFail("PONG") }
        XCTAssertEqual(echoed, 1_000_000)

        // 1.2: v1/v2 clients are no longer promised in V1; must reject (no unauthenticated legacy channel).
        XCTAssertThrowsError(try parseIncoming(type: 0x01, payload: v("00 02 09 60 0D 40 01 A4 90 03 01"))) { err in
            XCTAssertEqual((err as? ProtocolError)?.code, ProtocolErrorCode.unsupportedVersion.rawValue)
        }
        XCTAssertThrowsError(try parseIncoming(type: 0x01, payload: v("00 01 09 60 0D 40 01 A4 90 03"))) { err in
            XCTAssertEqual((err as? ProtocolError)?.code, ProtocolErrorCode.unsupportedVersion.rawValue)
        }

        // 1.11 / 1.12 already covered in AuthErrorVectorTests; verify parse entry points here too.
        let auth = try parseAuth(payload: Data(authMessage(testToken).dropFirst(5)))
        XCTAssertEqual(auth.token, testToken)
        let err = try parseError(type: 0x83, payload: v("00 02 00 0B 61 75 74 68 20 66 61 69 6C 65 64"))
        XCTAssertEqual(err.message, "auth failed")
    }

    // MARK: - Illegal vectors N1–N24

    func testIllegalVectors() {
        // N1: short header, N2: >16 MiB, N3: short payload — handled by MessageFramer tests.
        assertMalformed { _ = try parseIncoming(type: 0x01, payload: v("00 03 09 60 0D 40 01 A4 90 03 01 FF")) } // N4
        assertMalformed { _ = try parseIncoming(type: 0x99, payload: Data()) } // N5
        assertMalformed { _ = try parseAuth(payload: Data()) } // N6
        XCTAssertThrowsError(try parseIncoming(type: 0x01, payload: v("00 04 09 60 0D 40 01 A4 90 03 01"))) { err in
            XCTAssertEqual((err as? ProtocolError)?.code, ProtocolErrorCode.unsupportedVersion.rawValue) // N7
        }
        assertMalformed { _ = try parseIncoming(type: 0x01, payload: v("00 03 00 00 0D 40 01 A4 90 03 01")) } // N8
        assertMalformed { _ = try parseIncoming(type: 0x01, payload: v("00 03 09 60 0D 40 01 A4 90 00 01")) } // N9
        assertMalformed { _ = try parseIncoming(type: 0x01, payload: v("00 03 09 60 0D 40 01 A4 90 03 03")) } // N10
        assertMalformed { _ = try parseIncoming(type: 0x02, payload: v("0D 40 09 60 00 00")) } // N11
        assertMalformed { _ = try parseIncoming(type: 0x03, payload: v("04 00 01 80 00 40 00")) } // N12
        assertMalformed { _ = try parseIncoming(type: 0x03, payload: v("00 00 00 80 00 40 00")) } // N13
        assertMalformed { _ = try parseIncoming(type: 0x04, payload: v("00")) } // N14
        assertMalformed { _ = try parseIncoming(type: 0x05, payload: v("00 00 00 01")) } // N15
        assertMalformed { _ = try parseHostMessage(type: 0x81, payload: v("02 09 60 0D 40 3C 03 92 05 0C")) } // N16
        assertMalformed { _ = try parseHostMessage(type: 0x81, payload: v("03 09 60 0D 40 3C 03 92 05 0C 00 00 00 01 40 01 0C 01")) } // N17
        assertMalformed { _ = try parseHostMessage(type: 0x82, payload: v("01 00 00 00 00 00 0F 42 40")) } // N18
        assertMalformed { _ = try parseHostMessage(type: 0x82, payload: v("02 00 00 00 00 00 0F 42 40 00 00 00 01 26 01")) } // N19
        assertMalformed { _ = try parseHostMessage(type: 0x87, payload: v("02 00 80 00 40 00")) } // N20
        assertMalformed { _ = try parseHostMessage(type: 0x87, payload: v("01 02 80 00 40 00")) } // N21
        assertMalformed { _ = try parseError(type: 0x83, payload: v("00 02 00 05")) } // N22
        assertMalformed { _ = try parseError(type: 0x83, payload: v("00 99 00 00")) } // N23
        assertMalformed { _ = try parseError(type: 0x07, payload: v("00 20 00 FF 61 62")) } // N24
    }

    // MARK: - Trailing bytes on every fixed-length message

    func testTrailingBytesRejected() {
        let cases: [(UInt8, Data, Bool)] = [ // (type, payload, isHostToClient)
            (0x01, v("00 03 09 60 0D 40 01 A4 90 03 01"), false),
            (0x02, v("0D 40 09 60 01 A4"), false),
            (0x03, v("00 00 01 80 00 40 00"), false),
            (0x04, Data(), false),
            (0x05, v("00 00 00 00 00 0F 42 40"), false),
            (0x81, v("02 09 60 0D 40 3C 03 92 05 0C 00 00 00 01 40 01 0C 01"), true),
            (0x82, v("01 00 00 00 00 00 0F 42 40 00 00 00 01 26 01"), true),
            (0x85, v("00 00 00 00 00 0F 42 40"), true),
            (0x86, Data(), true),
            (0x87, v("01 00 80 00 40 00"), true),
            (0x83, v("00 02 00 0B 61 75 74 68 20 66 61 69 6C 65 64"), true),
        ]
        for (type, payload, fromHost) in cases {
            // Fixed-length messages must reject one extra byte; CONFIG/FRAME are variable-length and skip this check.
            if type == 0x81 || type == 0x82 { continue }
            let extra = payload + Data([0xFF])
            if fromHost {
                XCTAssertThrowsError(try parseHostMessage(type: type, payload: extra), "type 0x\(String(type, radix: 16))")
            } else if type == 0x01 || type == 0x02 || type == 0x03 || type == 0x04 || type == 0x05 {
                assertMalformed { _ = try parseIncoming(type: type, payload: extra) }
            }
        }
        // AUTH trailing byte.
        assertMalformed { _ = try parseAuth(payload: Data(authMessage(testToken).dropFirst(5)) + Data([0xFF])) }
        // AUTH routed through parseIncoming is rejected as unexpected.
        XCTAssertThrowsError(try parseIncoming(type: 0x06, payload: Data(authMessage(testToken).dropFirst(5))))
    }

    // MARK: - Field range boundaries

    func testFieldBoundaries() throws {
        // HELLO valid extremes + codecMask/capabilities variants.
        for mask in [1, 2, 3] {
            for cap in [0, 1] {
                var p = Data([0x00, 0x03])
                p.appendBE(UInt16(64)); p.appendBE(UInt16(8192)); p.appendBE(UInt16(72))
                p.append(1); p.append(UInt8(mask)); p.append(UInt8(cap))
                guard case .hello = try parseIncoming(type: 0x01, payload: p) else { XCTFail(); return }
            }
        }
        var p = Data([0x00, 0x03])
        p.appendBE(UInt16(8192)); p.appendBE(UInt16(64)); p.appendBE(UInt16(1000))
        p.append(240); p.append(3); p.append(1)
        _ = try parseIncoming(type: 0x01, payload: p)

        for bad in [(0x00, 0x03, 63, 64, 72, 1, 1, 0), (0x00, 0x03, 64, 8193, 72, 1, 1, 0),
                    (0x00, 0x03, 64, 64, 71, 1, 1, 0), (0x00, 0x03, 64, 64, 72, 0, 1, 0),
                    (0x00, 0x03, 64, 64, 72, 241, 1, 0), (0x00, 0x03, 64, 64, 72, 1, 4, 0),
                    (0x00, 0x03, 64, 64, 72, 1, 1, 2)] {
            var q = Data([UInt8(bad.0), UInt8(bad.1)])
            q.appendBE(UInt16(bad.2)); q.appendBE(UInt16(bad.3)); q.appendBE(UInt16(bad.4))
            q.append(UInt8(bad.5)); q.append(UInt8(bad.6)); q.append(UInt8(bad.7))
            assertMalformed { _ = try parseIncoming(type: 0x01, payload: q) }
        }

        // RESIZE extremes and boundary violations.
        var rOk = Data(); rOk.appendBE(UInt16(64)); rOk.appendBE(UInt16(8192)); rOk.appendBE(UInt16(1000))
        _ = try parseIncoming(type: 0x02, payload: rOk)
        var rBad = Data(); rBad.appendBE(UInt16(8193)); rBad.appendBE(UInt16(64)); rBad.appendBE(UInt16(72))
        assertMalformed { _ = try parseIncoming(type: 0x02, payload: rBad) }

        // TOUCH extremes and boundary violations.
        let tOk = Data([3, 31, 10, 0xFF, 0xFF, 0x00, 0x00])
        guard case .touch(let tt) = try parseIncoming(type: 0x03, payload: tOk) else { return XCTFail() }
        XCTAssertEqual([tt.action, tt.pointerId, tt.pointerCount, tt.x, tt.y], [3, 31, 10, 65535, 0])
        assertMalformed { _ = try parseIncoming(type: 0x03, payload: Data([0, 32, 1, 0, 0, 0, 0])) }
        assertMalformed { _ = try parseIncoming(type: 0x03, payload: Data([0, 0, 11, 0, 0, 0, 0])) }

        // PING / PONG u64 extremes.
        _ = try parseIncoming(type: 0x05, payload: Data(repeating: 0xFF, count: 8))
        guard case .pong(let maxEcho) = try parseHostMessage(type: 0x85, payload: Data(repeating: 0xFF, count: 8)) else {
            return XCTFail()
        }
        XCTAssertEqual(maxEcho, UInt64.max)

        // CONFIG extremes: pt=0 and pt=8192, H.264, fps=1/240.
        for fps in [1, 240] {
            var c = Data([1]); c.appendBE(UInt16(64)); c.appendBE(UInt16(8192)); c.append(UInt8(fps))
            c.appendBE(UInt16(0)); c.appendBE(UInt16(8192)); c.append(contentsOf: [0x00, 0x00, 0x01, 0x67])
            guard case .config(let cfg) = try parseHostMessage(type: 0x81, payload: c) else { return XCTFail() }
            XCTAssertEqual(cfg.fps, fps); XCTAssertEqual(cfg.displayWidthPt, 0); XCTAssertEqual(cfg.displayHeightPt, 8192)
        }
        var cBad = Data([1]); cBad.appendBE(UInt16(64)); cBad.appendBE(UInt16(64)); cBad.append(241)
        cBad.appendBE(UInt16(0)); cBad.appendBE(UInt16(0)); cBad.append(contentsOf: [0x00, 0x00, 0x01, 0x67])
        assertMalformed { _ = try parseHostMessage(type: 0x81, payload: cBad) }
        var cNoStart = Data([1]); cNoStart.appendBE(UInt16(64)); cNoStart.appendBE(UInt16(64)); cNoStart.append(60)
        cNoStart.appendBE(UInt16(0)); cNoStart.appendBE(UInt16(0)); cNoStart.append(contentsOf: [0x67, 0x42])
        assertMalformed { _ = try parseHostMessage(type: 0x81, payload: cNoStart) }

        // FRAME / CURSOR extremes.
        var f = Data([0]) + Data(repeating: 0xFF, count: 8) + Data([0x00, 0x00, 0x01, 0x68])
        guard case .frame(let fm) = try parseHostMessage(type: 0x82, payload: f) else { return XCTFail() }
        XCTAssertFalse(fm.keyframe); XCTAssertEqual(fm.ptsMicros, UInt64.max)
        f[0] = 2
        assertMalformed { _ = try parseHostMessage(type: 0x82, payload: f) }
        let cur = Data([1, 1, 0xFF, 0xFF, 0x00, 0x00])
        guard case .cursor(let cs) = try parseHostMessage(type: 0x87, payload: cur) else { return XCTFail() }
        XCTAssertEqual(cs.visible, true)
        XCTAssertEqual([Int(cs.shape), Int(cs.x), Int(cs.y)], [1, 65535, 0])
        assertMalformed { _ = try parseHostMessage(type: 0x87, payload: Data([0, 2, 0, 0, 0, 0])) }
    }
}
