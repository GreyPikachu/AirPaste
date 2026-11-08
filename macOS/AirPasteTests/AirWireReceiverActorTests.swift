//
//  AirWireReceiverActorTests.swift
//  AirPasteTests
//
//  Created for AirWire v3 transport core.
//

import XCTest
import CryptoKit
@testable import AirPaste

final class AirWireReceiverActorTests: XCTestCase {

    var tempDir: URL!
    var masterKey: SymmetricKey!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        masterKey = SymmetricKey(size: .bits256)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    func testProcessTextFrameReturnsAck() async throws {
        let actor = AirWireReceiverActor()
        let transferId = UUID()
        let message = "Hello AirWire v3!"
        let payload = Data(message.utf8)

        let header = AirWireHeader(
            frameType: StreamFrameParser.typeClipboardText,
            transferId: transferId,
            byteOffset: 0,
            plaintextLength: UInt32(payload.count)
        )

        var receivedText: String?
        let responseData = await actor.processIncomingFrame(
            header: header,
            payload: payload,
            saveDirectory: tempDir,
            masterKey: masterKey,
            onTextDecoded: { text in
                receivedText = text
            }
        )

        XCTAssertNotNil(responseData, "Must return an ACK frame")
        XCTAssertEqual(receivedText, message, "Text callback must receive decoded string")

        let sessionKey = AirWireHkdf.deriveSessionKey(masterKey: masterKey, transferId: transferId)
        let (ackHeader, ackPayload) = try StreamFrameParser.decodeSingleFrame(responseData!, using: sessionKey)
        XCTAssertEqual(ackHeader.frameType, StreamFrameParser.typeAck)
        XCTAssertEqual(ackHeader.transferId, transferId)
        XCTAssertEqual(ackHeader.byteOffset, 0)
        XCTAssertTrue(ackPayload.isEmpty)
    }

    func testProcessImageFrameReturnsAck() async throws {
        let actor = AirWireReceiverActor()
        let transferId = UUID()
        let imageData = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        let header = AirWireHeader(
            frameType: StreamFrameParser.typeMediaScreenshot,
            transferId: transferId,
            byteOffset: 0,
            plaintextLength: UInt32(imageData.count)
        )

        var receivedData: Data?
        var receivedIsScreenshot: Bool?
        let responseData = await actor.processIncomingFrame(
            header: header,
            payload: imageData,
            saveDirectory: tempDir,
            masterKey: masterKey,
            onImageDecoded: { data, isScreenshot in
                receivedData = data
                receivedIsScreenshot = isScreenshot
            }
        )

        XCTAssertNotNil(responseData)
        XCTAssertEqual(receivedData, imageData)
        XCTAssertEqual(receivedIsScreenshot, true)

        let sessionKey = AirWireHkdf.deriveSessionKey(masterKey: masterKey, transferId: transferId)
        let (ackHeader, _) = try StreamFrameParser.decodeSingleFrame(responseData!, using: sessionKey)
        XCTAssertEqual(ackHeader.frameType, StreamFrameParser.typeAck)
        XCTAssertEqual(ackHeader.transferId, transferId)
    }

    func testDuplicateSingleFrameDedup() async throws {
        let actor = AirWireReceiverActor()
        let transferId = UUID()
        let payload = Data("Unique once".utf8)

        let header = AirWireHeader(
            frameType: StreamFrameParser.typeClipboardText,
            transferId: transferId,
            byteOffset: 0,
            plaintextLength: UInt32(payload.count)
        )

        var callCount = 0
        let resp1 = await actor.processIncomingFrame(
            header: header,
            payload: payload,
            saveDirectory: tempDir,
            masterKey: masterKey,
            onTextDecoded: { _ in callCount += 1 }
        )
        let resp2 = await actor.processIncomingFrame(
            header: header,
            payload: payload,
            saveDirectory: tempDir,
            masterKey: masterKey,
            onTextDecoded: { _ in callCount += 1 }
        )

        XCTAssertNotNil(resp1)
        XCTAssertNotNil(resp2)
        XCTAssertEqual(callCount, 1, "Duplicate frame with same transferId must NOT trigger callback again")
    }

    func testProcessFileTransferFullLifecycle() async throws {
        let actor = AirWireReceiverActor()
        let transferId = UUID()
        let fileName = "sample.dat"
        let part1 = Data(repeating: 0x11, count: 500)
        let part2 = Data(repeating: 0x22, count: 300)
        let fullData = part1 + part2
        let sha256Hex = SHA256.hash(data: fullData).map { String(format: "%02x", $0) }.joined()

        let metaJson = "{\"name\":\"\(fileName)\",\"size\":\(fullData.count),\"sha256\":\"\(sha256Hex)\"}".data(using: .utf8)!
        let metaHeader = AirWireHeader(
            frameType: StreamFrameParser.typeFileMeta,
            transferId: transferId,
            byteOffset: 0,
            plaintextLength: UInt32(metaJson.count)
        )

        // 1. Send FileMeta
        let metaResp = await actor.processIncomingFrame(
            header: metaHeader,
            payload: metaJson,
            saveDirectory: tempDir,
            masterKey: masterKey
        )
        XCTAssertNotNil(metaResp)
        let sessionKey = AirWireHkdf.deriveSessionKey(masterKey: masterKey, transferId: transferId)
        let (metaAck, _) = try StreamFrameParser.decodeSingleFrame(metaResp!, using: sessionKey)
        XCTAssertEqual(metaAck.frameType, StreamFrameParser.typeAck)
        XCTAssertEqual(metaAck.byteOffset, 0)

        // 2. Send Chunk 1
        let chunk1Header = AirWireHeader(
            flags: 0,
            frameType: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            byteOffset: 0,
            plaintextLength: UInt32(part1.count)
        )
        let chunk1Resp = await actor.processIncomingFrame(
            header: chunk1Header,
            payload: part1,
            saveDirectory: tempDir,
            masterKey: masterKey
        )
        XCTAssertNotNil(chunk1Resp)
        let (chunk1Ack, _) = try StreamFrameParser.decodeSingleFrame(chunk1Resp!, using: sessionKey)
        XCTAssertEqual(chunk1Ack.frameType, StreamFrameParser.typeAck)
        XCTAssertEqual(chunk1Ack.byteOffset, 500)

        // 3. Send Chunk 2 (Final)
        let chunk2Header = AirWireHeader(
            flags: StreamFrameParser.flagFinalChunk,
            frameType: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            byteOffset: 500,
            plaintextLength: UInt32(part2.count)
        )
        let chunk2Resp = await actor.processIncomingFrame(
            header: chunk2Header,
            payload: part2,
            saveDirectory: tempDir,
            masterKey: masterKey
        )
        XCTAssertNotNil(chunk2Resp)
        let (finalAck, finalPayload) = try StreamFrameParser.decodeSingleFrame(chunk2Resp!, using: sessionKey)
        XCTAssertEqual(finalAck.frameType, StreamFrameParser.typeAckFinal)
        XCTAssertEqual(finalPayload, Data([0x01]), "Final ACK payload must be 0x01 (success)")

        // 4. Verify target file exists and content matches
        let savedFilePath = tempDir.appendingPathComponent(fileName).path
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedFilePath))
        let savedData = try Data(contentsOf: URL(fileURLWithPath: savedFilePath))
        XCTAssertEqual(savedData, fullData)
    }

    func testProcessFileChunkMissingSessionReturnsNack() async throws {
        let actor = AirWireReceiverActor()
        let transferId = UUID()
        let chunkData = Data(repeating: 0x99, count: 128)

        let chunkHeader = AirWireHeader(
            flags: 0,
            frameType: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            byteOffset: 0,
            plaintextLength: UInt32(chunkData.count)
        )

        let resp = await actor.processIncomingFrame(
            header: chunkHeader,
            payload: chunkData,
            saveDirectory: tempDir,
            masterKey: masterKey
        )

        XCTAssertNotNil(resp, "Must return a NACK_RESUME frame")
        let sessionKey = AirWireHkdf.deriveSessionKey(masterKey: masterKey, transferId: transferId)
        let (nackHeader, _) = try StreamFrameParser.decodeSingleFrame(resp!, using: sessionKey)
        XCTAssertEqual(nackHeader.frameType, StreamFrameParser.typeNackResume)
        XCTAssertEqual(nackHeader.byteOffset, 0)
    }
}
