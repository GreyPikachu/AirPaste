//
//  LegacyEncryptedFileTests.swift
//  AirPasteTests
//
//  Tests for the encrypted legacy file channel (TASK-073).
//

import XCTest
import CryptoKit
@testable import AirPaste

final class LegacyEncryptedFileTests: XCTestCase {

    func testEncryptedFrameDoesNotContainPlaintextAndRoundTrips() throws {
        let key = SymmetricKey(size: .bits256)
        let plaintext = Data("top-secret-file-body".utf8)
        let sealedBox = try AES.GCM.seal(plaintext, using: key)
        let combined = try XCTUnwrap(sealedBox.combined)

        var frame = Data([12])
        frame.append(combined)

        XCTAssertNil(
            frame.range(of: plaintext),
            "encrypted legacy file frame must not contain plaintext bytes"
        )
        XCTAssertEqual(
            LegacyEncryptedFileChunk.decrypt(frame, using: key),
            plaintext
        )
    }

    func testChunkLengthIsBoundedAndBigEndian() {
        XCTAssertEqual(
            LegacyEncryptedFileChunk.decodeLength(Data([0x00, 0x00, 0x01, 0x00])),
            256
        )
        XCTAssertNil(LegacyEncryptedFileChunk.decodeLength(Data([0x00, 0x00, 0x00, 0x00])))
        XCTAssertNil(
            LegacyEncryptedFileChunk.decodeLength(
                Data([0x7F, 0xFF, 0xFF, 0xFF])
            )
        )
    }

    func testTamperedFrameIsRejected() throws {
        let key = SymmetricKey(size: .bits256)
        let plaintext = Data("authenticated".utf8)
        let sealedBox = try AES.GCM.seal(plaintext, using: key)
        var frame = Data([12])
        frame.append(try XCTUnwrap(sealedBox.combined))
        frame[frame.index(before: frame.endIndex)] ^= 0x01

        XCTAssertNil(LegacyEncryptedFileChunk.decrypt(frame, using: key))
    }

    func testPlaintextLegacyFilePacketTypeIsRejected() {
        XCTAssertFalse(NetworkService.isAllowedLegacyFilePacket(.file))
        XCTAssertTrue(NetworkService.isAllowedLegacyFilePacket(.fileEncrypted))
    }
}
