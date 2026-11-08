//
//  FileTransferResumeTrackerTests.swift
//  AirPasteTests
//
//  Created for AirWire v3 transport core.
//

import XCTest
import CryptoKit
@testable import AirPaste

final class FileTransferResumeTrackerTests: XCTestCase {

    var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    func testRegisterTransferCreatesStagingFile() async throws {
        let tracker = FileTransferResumeTracker.shared
        let transferId = UUID()
        let header = AirWireHeader(
            frameType: StreamFrameParser.typeFileMeta,
            transferId: transferId,
            byteOffset: 0,
            plaintextLength: 0
        )

        let metaJson = "{\"name\":\"test.txt\",\"size\":100}".data(using: .utf8)!
        try await tracker.registerTransfer(header: header, metaPayload: metaJson, saveDirectory: tempDir)

        let stagingPath = tempDir.appendingPathComponent(".airpaste_staging_\(transferId.uuidString)").path
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagingPath), "Staging file must be created on disk")
        await tracker.cancelTransfer(transferId: transferId)
    }

    func testSequentialChunksAndFinalizeWithSha256() async throws {
        let tracker = FileTransferResumeTracker.shared
        let transferId = UUID()
        let fileName = "video.mp4"
        let data1 = Data(repeating: 0xAA, count: 64 * 1024)
        let data2 = Data(repeating: 0xBB, count: 32 * 1024)
        let fullData = data1 + data2
        let expectedSha256 = SHA256.hash(data: fullData).map { String(format: "%02x", $0) }.joined()

        let metaJson = "{\"name\":\"\(fileName)\",\"size\":\(fullData.count),\"sha256\":\"\(expectedSha256)\"}".data(using: .utf8)!
        let metaHeader = AirWireHeader(
            frameType: StreamFrameParser.typeFileMeta,
            transferId: transferId,
            byteOffset: 0,
            plaintextLength: UInt32(metaJson.count)
        )
        try await tracker.registerTransfer(header: metaHeader, metaPayload: metaJson, saveDirectory: tempDir)

        // Чанк 1: 64 КБ
        let chunk1Header = AirWireHeader(
            flags: 0,
            frameType: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            byteOffset: 0,
            plaintextLength: UInt32(data1.count)
        )
        let res1 = await tracker.writeChunkAndCheckProgress(header: chunk1Header, decryptedChunk: data1)
        if case .writtenNeedMore(let ack) = res1 {
            XCTAssertEqual(ack, UInt64(data1.count))
        } else {
            XCTFail("Expected .writtenNeedMore, got \(res1)")
        }

        // Чанк 2: 32 КБ (финальный)
        let chunk2Header = AirWireHeader(
            flags: StreamFrameParser.flagFinalChunk,
            frameType: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            byteOffset: UInt64(data1.count),
            plaintextLength: UInt32(data2.count)
        )
        let res2 = await tracker.writeChunkAndCheckProgress(header: chunk2Header, decryptedChunk: data2)
        if case .completed(let success, let finalURL, let name) = res2 {
            XCTAssertTrue(success, "SHA-256 validation must succeed")
            XCTAssertEqual(name, fileName)
            XCTAssertNotNil(finalURL)
            XCTAssertTrue(FileManager.default.fileExists(atPath: finalURL!.path))

            let diskData = try Data(contentsOf: finalURL!)
            XCTAssertEqual(diskData, fullData)
        } else {
            XCTFail("Expected .completed, got \(res2)")
        }
    }

    func testGapDetectionReturnsMissingSessionOrGap() async throws {
        let tracker = FileTransferResumeTracker.shared
        let transferId = UUID()
        let header = AirWireHeader(
            frameType: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            byteOffset: 65536, // Пришел 2-й чанк без первого
            plaintextLength: 65536
        )

        let result = await tracker.writeChunkAndCheckProgress(header: header, decryptedChunk: Data(count: 65536))
        if case .missingSessionOrGap(let expected) = result {
            XCTAssertEqual(expected, 0, "Must request rewinding to 0 for missing session")
        } else {
            XCTFail("Expected .missingSessionOrGap, got \(result)")
        }
    }

    func testOverlapProtectionPreservesSha256() async throws {
        let tracker = FileTransferResumeTracker.shared
        let transferId = UUID()
        let fileName = "overlap_test.bin"

        let part1 = Data([0x01, 0x02, 0x03, 0x04, 0x05])
        let part2 = Data([0x04, 0x05, 0x06, 0x07]) // Перехлест на байтах [0x04, 0x05]
        let expectedFull = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])
        let expectedHash = SHA256.hash(data: expectedFull).map { String(format: "%02x", $0) }.joined()

        let metaJson = "{\"name\":\"\(fileName)\",\"size\":\(expectedFull.count),\"sha256\":\"\(expectedHash)\"}".data(using: .utf8)!
        let metaHeader = AirWireHeader(
            frameType: StreamFrameParser.typeFileMeta,
            transferId: transferId,
            byteOffset: 0,
            plaintextLength: UInt32(metaJson.count)
        )
        try await tracker.registerTransfer(header: metaHeader, metaPayload: metaJson, saveDirectory: tempDir)

        // Записываем первые 5 байт (смещение 0..4)
        let h1 = AirWireHeader(frameType: StreamFrameParser.typeFileChunk, transferId: transferId, byteOffset: 0, plaintextLength: 5)
        _ = await tracker.writeChunkAndCheckProgress(header: h1, decryptedChunk: part1)

        // Записываем повторно со смещения 3 (перехлест 2 байта)
        let h2 = AirWireHeader(
            flags: StreamFrameParser.flagFinalChunk,
            frameType: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            byteOffset: 3,
            plaintextLength: 4
        )
        let res = await tracker.writeChunkAndCheckProgress(header: h2, decryptedChunk: part2)

        if case .completed(let success, _, _) = res {
            XCTAssertTrue(success, "Overlap protection must correctly calculate SHA-256 without double-hashing")
        } else {
            XCTFail("Expected .completed, got \(res)")
        }
    }
}
