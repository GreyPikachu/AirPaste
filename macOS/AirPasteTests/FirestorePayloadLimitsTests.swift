//
//  FirestorePayloadLimitsTests.swift
//  AirPasteTests
//

import XCTest
@testable import AirPaste

final class FirestorePayloadLimitsTests: XCTestCase {

    func testBase64ExpansionRoundsUpAfterMultiplication() {
        XCTAssertEqual(FirestorePayloadLimits.base64ExpandedLength(forRawBytes: 0), 0)
        XCTAssertEqual(FirestorePayloadLimits.base64ExpandedLength(forRawBytes: 1), 2)
        XCTAssertEqual(FirestorePayloadLimits.base64ExpandedLength(forRawBytes: 2), 3)
        XCTAssertEqual(FirestorePayloadLimits.base64ExpandedLength(forRawBytes: 3), 4)
        XCTAssertEqual(FirestorePayloadLimits.base64ExpandedLength(forRawBytes: 4), 6)
        XCTAssertEqual(FirestorePayloadLimits.base64ExpandedLength(forRawBytes: 850_000), 1_133_334)
    }

    func testPayloadLimitAccountsForBase64Expansion() {
        XCTAssertFalse(FirestorePayloadLimits.acceptsRawPayload(850_000))
    }

    func testMaximumAcceptedRawPayloadFitsButNextByteDoesNot() {
        let maximum = FirestorePayloadLimits.maxRawPayloadBytes
        XCTAssertTrue(FirestorePayloadLimits.acceptsRawPayload(maximum))
        XCTAssertFalse(FirestorePayloadLimits.acceptsRawPayload(maximum + 1))
        XCTAssertLessThanOrEqual(
            FirestorePayloadLimits.paddedBase64Length(forRawBytes: maximum),
            FirestorePayloadLimits.maxBase64FieldBytes
        )
        XCTAssertGreaterThan(
            FirestorePayloadLimits.paddedBase64Length(forRawBytes: maximum + 1),
            FirestorePayloadLimits.maxBase64FieldBytes
        )
    }

    func testEnvelopeReserveKeepsDocumentUnderFirestoreLimit() {
        XCTAssertLessThanOrEqual(
            FirestorePayloadLimits.maxBase64FieldBytes + FirestorePayloadLimits.envelopeReserveBytes,
            FirestorePayloadLimits.documentLimitBytes
        )
    }
}
