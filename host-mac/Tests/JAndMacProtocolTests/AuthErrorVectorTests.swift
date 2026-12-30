import Foundation
import XCTest
@testable import jandmac

/// Shared test helpers for the V1 protocol vectors (docs/PROTOCOL-TEST-VECTORS.md).
enum VectorHex {
    static func bytes(_ hex: String) -> Data {
        let cleaned = hex.split(whereSeparator: { $0.isWhitespace }).joined()
        var out = Data()
        var i = cleaned.startIndex
        while i < cleaned.endIndex {
            let next = cleaned.index(i, offsetBy: 2)
            out.append(UInt8(cleaned[i..<next], radix: 16)!)
            i = next
        }
        return out
    }

    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}

let testToken: [UInt8] = Array(0x00...0x1F)

final class AuthErrorVectorTests: XCTestCase {
    func testAuthVector1_11ExactBytes() {
        let expected = VectorHex.bytes(
            "06 00 00 00 23 01 00 20 00 01 02 03 04 05 06 07 08 09 0A 0B 0C 0D 0E 0F " +
            "10 11 12 13 14 15 16 17 18 19 1A 1B 1C 1D 1E 1F"
        )
        let actual = authMessage(testToken)
        XCTAssertEqual(actual.count, 40)
        XCTAssertEqual(VectorHex.hex(actual), VectorHex.hex(expected))
        XCTAssertEqual(actual.prefix(5), VectorHex.bytes("06 00 00 00 23"))

        let parsed = try! parseAuth(payload: Data(actual.dropFirst(5)))
        XCTAssertEqual(parsed.method, 1)
        XCTAssertEqual(parsed.tokenLength, 32)
        XCTAssertEqual(parsed.token, testToken)
    }

    func testErrorVector1_12HostToClientExactBytes() {
        let msg = errorMessage(type: .errorToClient, code: .authFailed, message: "auth failed")
        XCTAssertEqual(VectorHex.hex(msg), "83 00 00 00 0F 00 02 00 0B 61 75 74 68 20 66 61 69 6C 65 64")
        let parsed = try! parseError(type: MsgType.errorToClient.rawValue, payload: Data(msg.dropFirst(5)))
        XCTAssertEqual(parsed.code, ProtocolErrorCode.authFailed.rawValue)
        XCTAssertEqual(parsed.message, "auth failed")
    }

    func testErrorVector1_12ClientToHostExactBytes() {
        let msg = errorMessage(type: .errorFromClient, code: .decoderConfigureFailed, message: "avc configure failed")
        XCTAssertEqual(VectorHex.hex(msg),
            "07 00 00 00 18 00 20 00 14 61 76 63 20 63 6F 6E 66 69 67 75 72 65 20 66 61 69 6C 65 64")
        let parsed = try! parseError(type: MsgType.errorFromClient.rawValue, payload: Data(msg.dropFirst(5)))
        XCTAssertEqual(parsed.code, ProtocolErrorCode.decoderConfigureFailed.rawValue)
        XCTAssertEqual(parsed.message, "avc configure failed")
    }

    func testAuthMalformedSizesAndFields() {
        let badLengths: [Int] = [0, 1, 3, 34, 36, 40]
        for n in badLengths {
            XCTAssertThrowsError(try parseAuth(payload: Data(repeating: 0, count: n)), "length \(n)") { err in
                XCTAssertEqual((err as? ProtocolError)?.code, ProtocolErrorCode.malformedMessage.rawValue)
            }
        }
        var badMethod = Data(authMessage(testToken).dropFirst(5))
        badMethod[0] = 2
        XCTAssertThrowsError(try parseAuth(payload: badMethod))
        var badTokenLength = Data(authMessage(testToken).dropFirst(5))
        badTokenLength[1] = 0; badTokenLength[2] = 31
        XCTAssertThrowsError(try parseAuth(payload: badTokenLength))
    }

    func testErrorMessageLengthBoundaries() {
        for size in [0, 1, 512] {
            let text = String(repeating: "a", count: size)
            let msg = errorMessage(type: .errorToClient, code: .internalError, message: text)
            XCTAssertEqual(msg.count, 5 + 4 + size)
            let parsed = try! parseError(type: MsgType.errorToClient.rawValue, payload: Data(msg.dropFirst(5)))
            XCTAssertEqual(parsed.message, text)
        }
        // 513 UTF-8 bytes must be rejected by the encoder precondition and parser.
        let tooLong = String(repeating: "a", count: 513)
        let payload = Data([0x00, 0x50, 0x02, 0x01]) + Data(repeating: 0x61, count: 513)
        XCTAssertThrowsError(try parseError(type: MsgType.errorToClient.rawValue, payload: payload))
        XCTAssertFalse(tooLong.utf8.count <= maxErrorMessageLength)
    }

    func testErrorInvalidUTF8() {
        let payload = Data([0x00, 0x50, 0x00, 0x02, 0xFF, 0xFE])
        XCTAssertThrowsError(try parseError(type: MsgType.errorToClient.rawValue, payload: payload)) { err in
            XCTAssertEqual((err as? ProtocolError)?.code, ProtocolErrorCode.malformedMessage.rawValue)
        }
    }

    func testErrorDirectionAndCodeValidation() {
        // A->H ERROR carrying an H->A-only code must be rejected.
        let wrongDir = Data([0x00, 0x02, 0x00, 0x00])
        XCTAssertThrowsError(try parseError(type: MsgType.errorFromClient.rawValue, payload: wrongDir))
        // H->A ERROR carrying an A->H-only code must be rejected.
        let wrongDir2 = Data([0x00, 0x20, 0x00, 0x00])
        XCTAssertThrowsError(try parseError(type: MsgType.errorToClient.rawValue, payload: wrongDir2))
        // Undefined code.
        let unknown = Data([0x00, 0x99, 0x00, 0x00])
        XCTAssertThrowsError(try parseError(type: MsgType.errorToClient.rawValue, payload: unknown))
        // Non-ERROR type.
        XCTAssertThrowsError(try parseError(type: MsgType.hello.rawValue, payload: Data()))
        // Truncated header / trailing message bytes.
        XCTAssertThrowsError(try parseError(type: MsgType.errorToClient.rawValue, payload: Data([0x00, 0x50])))
        let trailing = errorMessage(type: .errorToClient, code: .internalError, message: "x")
        XCTAssertThrowsError(try parseError(type: MsgType.errorToClient.rawValue, payload: Data(trailing.dropFirst(5)) + Data([0x00])))
    }

    func testHeaderEndianness() {
        let msg = errorMessage(type: .errorToClient, code: .authFailed, message: "auth failed")
        XCTAssertEqual(Array(msg[1..<5]), [0x00, 0x00, 0x00, 0x0F])
    }
}
