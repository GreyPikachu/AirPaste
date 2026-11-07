//
//  StreamFrameParserTests.swift
//  AirPasteTests
//
//  Created for AirWire v3 transport core.
//

import XCTest
import CryptoKit
@testable import AirPaste

final class StreamFrameParserTests: XCTestCase {

    var masterKey: SymmetricKey!

    override func setUp() {
        super.setUp()
        masterKey = SymmetricKey(size: .bits256)
    }

    func testHkdfSessionKeyDerivationDeterministic() {
        let transferId = UUID()
        let key1 = AirWireHkdf.deriveSessionKey(masterKey: masterKey, transferId: transferId)
        let key2 = AirWireHkdf.deriveSessionKey(masterKey: masterKey, transferId: transferId)

        let data1 = key1.withUnsafeBytes { Data($0) }
        let data2 = key2.withUnsafeBytes { Data($0) }
        XCTAssertEqual(data1, data2)
        XCTAssertEqual(data1.count, 32)

        let otherId = UUID()
        let keyOther = AirWireHkdf.deriveSessionKey(masterKey: masterKey, transferId: otherId)
        let dataOther = keyOther.withUnsafeBytes { Data($0) }
        XCTAssertNotEqual(data1, dataOther)
    }

    func testEncodeDecodeClipboardText() throws {
        let transferId = UUID()
        let sessionKey = AirWireHkdf.deriveSessionKey(masterKey: masterKey, transferId: transferId)
        let testString = "Тестовый буфер обмена macOS 🚀"
        let payload = Data(testString.utf8)

        let encoded = try StreamFrameParser.encodeFrame(
            sessionKey: sessionKey,
            frameType: StreamFrameParser.typeClipboardText,
            transferId: transferId,
            byteOffset: 0,
            payload: payload,
            flags: StreamFrameParser.flagUrgent
        )

        XCTAssertEqual(encoded.count, StreamFrameParser.headerSize + StreamFrameParser.gcmOverhead + payload.count)

        let decoded = try StreamFrameParser.decodeSingleFrame(encoded, using: sessionKey)
        XCTAssertEqual(decoded.header.frameType, StreamFrameParser.typeClipboardText)
        XCTAssertEqual(decoded.header.transferId, transferId)
        XCTAssertEqual(decoded.header.byteOffset, 0)
        XCTAssertTrue(decoded.header.isUrgent)
        XCTAssertFalse(decoded.header.isFinalChunk)

        let decodedString = String(data: decoded.payload, encoding: .utf8)
        XCTAssertEqual(decodedString, testString)
    }

    func testLargeByteOffsetAbove4GB() throws {
        let transferId = UUID()
        let sessionKey = AirWireHkdf.deriveSessionKey(masterKey: masterKey, transferId: transferId)
        let chunk = Data(repeating: 0x42, count: 64 * 1024)
        let largeOffset: UInt64 = 8_589_934_592 // 8 GB

        let encoded = try StreamFrameParser.encodeFrame(
            sessionKey: sessionKey,
            frameType: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            byteOffset: largeOffset,
            payload: chunk,
            flags: StreamFrameParser.flagFinalChunk
        )

        let decoded = try StreamFrameParser.decodeSingleFrame(encoded, using: sessionKey)
        XCTAssertEqual(decoded.header.byteOffset, largeOffset)
        XCTAssertTrue(decoded.header.isFinalChunk)
        XCTAssertEqual(decoded.payload, chunk)
    }

    func testAadTamperingFailsDecryption() throws {
        let transferId = UUID()
        let sessionKey = AirWireHkdf.deriveSessionKey(masterKey: masterKey, transferId: transferId)
        let payload = Data("Секретные данные".utf8)

        var encoded = try StreamFrameParser.encodeFrame(
            sessionKey: sessionKey,
            frameType: StreamFrameParser.typeClipboardText,
            transferId: transferId,
            byteOffset: 0,
            payload: payload
        )

        // Изменяем байт типа фрейма в заголовке AAD
        encoded[1] = 0x05

        XCTAssertThrowsError(try StreamFrameParser.decodeSingleFrame(encoded, using: sessionKey)) { error in
            // Должна произойти ошибка аутентификации тега GCM
            XCTAssertNotNil(error)
        }
    }

    func testStreamFsmFragmentationAndConcatenation() throws {
        let transferId = UUID()
        let sessionKey = AirWireHkdf.deriveSessionKey(masterKey: masterKey, transferId: transferId)

        let frame1 = try StreamFrameParser.encodeFrame(
            sessionKey: sessionKey,
            frameType: StreamFrameParser.typeAck,
            transferId: transferId,
            byteOffset: 65536,
            payload: Data()
        )

        let frame2 = try StreamFrameParser.encodeFrame(
            sessionKey: sessionKey,
            frameType: StreamFrameParser.typeClipboardText,
            transferId: transferId,
            byteOffset: 0,
            payload: Data("Привет из потока".utf8)
        )

        let combined = frame1 + frame2
        let parser = StreamFrameParser()
        var parsedFrames: [(AirWireHeader, Data)] = []

        // Скармливаем по 10 байт за раз для проверки фрагментации
        let chunkSize = 10
        var offset = 0
        while offset < combined.count {
            let nextLength = min(chunkSize, combined.count - offset)
            let chunk = combined.subdata(in: offset..<(offset + nextLength))
            parser.feed(chunk, onFrameParsed: { header, data in
                parsedFrames.append((header, data))
            }, onError: { error in
                XCTFail("Unexpected FSM error: \(error)")
            })
            offset += nextLength
        }

        XCTAssertEqual(parsedFrames.count, 2)
        XCTAssertEqual(parsedFrames[0].0.frameType, StreamFrameParser.typeAck)
        XCTAssertEqual(parsedFrames[0].0.byteOffset, 65536)

        XCTAssertEqual(parsedFrames[1].0.frameType, StreamFrameParser.typeClipboardText)
        let decoded2 = try StreamFrameParser.decodeSingleFrame(parsedFrames[1].1, using: sessionKey)
        XCTAssertEqual(String(data: decoded2.payload, encoding: .utf8), "Привет из потока")
    }

    func testResetClearsAccumulator() throws {
        let parser = StreamFrameParser()
        // Скармливаем мусорные 15 байт
        parser.feed(Data([0x00, 0x01, 0x02]), onFrameParsed: { _, _ in }, onError: { _ in })
        parser.reset()

        // После reset скармливаем валидный фрейм
        let transferId = UUID()
        let sessionKey = AirWireHkdf.deriveSessionKey(masterKey: masterKey, transferId: transferId)
        let validFrame = try StreamFrameParser.encodeFrame(
            sessionKey: sessionKey,
            frameType: StreamFrameParser.typeAck,
            transferId: transferId,
            byteOffset: 0,
            payload: Data()
        )

        var parsed = false
        parser.feed(validFrame, onFrameParsed: { header, _ in
            parsed = true
            XCTAssertEqual(header.frameType, StreamFrameParser.typeAck)
        }, onError: { error in
            XCTFail("Should not error on valid frame: \(error)")
        })

        XCTAssertTrue(parsed)
    }
}
