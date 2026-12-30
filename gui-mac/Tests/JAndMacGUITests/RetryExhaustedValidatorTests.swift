import Foundation
import XCTest
@testable import JAndMacGUI

/// Strict validation of the Android retry-exhausted notice file content
/// (M5-007D-02B-03-02A): exactly `sessionID + "\n"`, 17 UTF-8 bytes, no trimming or relaxation.
final class RetryExhaustedValidatorTests: XCTestCase {
    private let validSessionID = "0123456789abcdef"

    // MARK: Valid

    func testAcceptsValidSessionIDAndSingleLf() {
        XCTAssertTrue(RetryExhaustedValidator.matches(content: validSessionID + "\n",
                                                       sessionID: validSessionID))
        XCTAssertTrue(RetryExhaustedValidator.matches(content: "fedcba9876543210\n",
                                                       sessionID: "fedcba9876543210"))
    }

    // MARK: Invalid content

    func testRejectsMissingLf() {
        XCTAssertFalse(RetryExhaustedValidator.matches(content: validSessionID,
                                                        sessionID: validSessionID))
    }

    func testRejectsCrlf() {
        XCTAssertFalse(RetryExhaustedValidator.matches(content: validSessionID + "\r\n",
                                                        sessionID: validSessionID))
    }

    func testRejectsExtraLf() {
        XCTAssertFalse(RetryExhaustedValidator.matches(content: validSessionID + "\n\n",
                                                        sessionID: validSessionID))
    }

    func testRejectsSurroundingSpaces() {
        XCTAssertFalse(RetryExhaustedValidator.matches(content: " " + validSessionID + "\n",
                                                        sessionID: validSessionID))
        XCTAssertFalse(RetryExhaustedValidator.matches(content: validSessionID + " \n",
                                                        sessionID: validSessionID))
        XCTAssertFalse(RetryExhaustedValidator.matches(content: validSessionID + "\n ",
                                                        sessionID: validSessionID))
    }

    func testRejectsUppercaseHex() {
        XCTAssertFalse(RetryExhaustedValidator.matches(content: "0123456789ABCDEF\n",
                                                        sessionID: validSessionID))
        XCTAssertFalse(RetryExhaustedValidator.matches(content: "0123456789ABCDEF\n",
                                                        sessionID: "0123456789ABCDEF"))
    }

    func testRejectsNonHexCharacter() {
        XCTAssertFalse(RetryExhaustedValidator.matches(content: "0123456789abcdeg\n",
                                                        sessionID: validSessionID))
        XCTAssertFalse(RetryExhaustedValidator.matches(content: "0123456789abczef\n",
                                                        sessionID: "0123456789abczef"))
    }

    func testRejectsShortSessionID() {
        XCTAssertFalse(RetryExhaustedValidator.matches(content: "0123456789abcde\n",
                                                        sessionID: "0123456789abcde"))
        XCTAssertFalse(RetryExhaustedValidator.matches(content: "0123456789abcde\n",
                                                        sessionID: validSessionID))
    }

    func testRejectsLongSessionID() {
        XCTAssertFalse(RetryExhaustedValidator.matches(content: "0123456789abcdef0\n",
                                                        sessionID: "0123456789abcdef0"))
        XCTAssertFalse(RetryExhaustedValidator.matches(content: "0123456789abcdef0\n",
                                                        sessionID: validSessionID))
    }

    func testRejectsUtf8Bom() {
        XCTAssertFalse(RetryExhaustedValidator.matches(content: "\u{FEFF}" + validSessionID + "\n",
                                                        sessionID: validSessionID))
    }

    func testRejectsLeadingCharacter() {
        XCTAssertFalse(RetryExhaustedValidator.matches(content: "x" + validSessionID + "\n",
                                                        sessionID: validSessionID))
        XCTAssertFalse(RetryExhaustedValidator.matches(content: "\n" + validSessionID + "\n",
                                                        sessionID: validSessionID))
    }

    func testRejectsTrailingCharacter() {
        XCTAssertFalse(RetryExhaustedValidator.matches(content: validSessionID + "\nx",
                                                        sessionID: validSessionID))
    }

    func testRejectsContentContainingToken() {
        let tokenHex = String(repeating: "ab", count: 32)
        XCTAssertFalse(RetryExhaustedValidator.matches(content: validSessionID + "\n" + tokenHex,
                                                        sessionID: validSessionID))
        XCTAssertFalse(RetryExhaustedValidator.matches(content: validSessionID + "\n" + tokenHex + "\n",
                                                        sessionID: validSessionID))
    }

    func testRejectsEmptyContent() {
        XCTAssertFalse(RetryExhaustedValidator.matches(content: "", sessionID: validSessionID))
        XCTAssertFalse(RetryExhaustedValidator.matches(content: "\n", sessionID: validSessionID))
    }

    func testRejectsMismatchedSessionID() {
        XCTAssertFalse(RetryExhaustedValidator.matches(content: "ffffffffffffffff\n",
                                                        sessionID: validSessionID))
    }

    func testRejectsInvalidSessionIDArgument() {
        XCTAssertFalse(RetryExhaustedValidator.matches(content: "not-a-session-id\n",
                                                        sessionID: "not-a-session-id"))
        XCTAssertFalse(RetryExhaustedValidator.matches(content: "",
                                                        sessionID: ""))
        XCTAssertFalse(RetryExhaustedValidator.matches(content: "0123456789abcde\n",
                                                        sessionID: "0123456789abcde"))
        XCTAssertFalse(RetryExhaustedValidator.matches(content: "0123456789abcdef0\n",
                                                        sessionID: "0123456789abcdef0"))
        XCTAssertFalse(RetryExhaustedValidator.matches(content: "0123456789ABCDEF\n",
                                                        sessionID: "0123456789ABCDEF"))
    }
}
