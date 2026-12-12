import CryptoKit
import Foundation

private struct AuditFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        throw AuditFailure(message: message)
    }
}

private func requireEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) throws {
    if actual != expected {
        throw AuditFailure(message: "\(message): expected \(expected), got \(actual)")
    }
}

private final class Report {
    var passed = 0
    var failed = 0

    func record(_ name: String, error: Error?) {
        if let error {
            failed += 1
            print("FAIL  \(name)\n      \(error)")
        } else {
            passed += 1
            print("PASS  \(name)")
        }
    }
}

private func airWireFrame(
    masterKey: SymmetricKey,
    transferId: UUID,
    frameType: UInt8,
    payload: Data,
    flags: UInt8 = 0
) throws -> Data {
    let sessionKey = AirWireHkdf.deriveSessionKey(masterKey: masterKey, transferId: transferId)
    return try StreamFrameParser.encodeFrame(
        sessionKey: sessionKey,
        frameType: frameType,
        transferId: transferId,
        byteOffset: 0,
        payload: payload,
        flags: flags
    )
}

private func legacyTextPacket(_ text: String) -> Data {
    let payload = Data(text.utf8)
    var packet = Data([0x01])
    var size = UInt32(payload.count).bigEndian
    withUnsafeBytes(of: &size) { packet.append(contentsOf: $0) }
    packet.append(payload)
    return packet
}

private func testAirWireHeaderFragmentBoundaries() throws {
    let masterKey = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let frame = try airWireFrame(
        masterKey: masterKey,
        transferId: transferId,
        frameType: StreamFrameParser.typeClipboardText,
        payload: Data("fragment-boundary".utf8)
    )
    let header = Data(frame.prefix(StreamFrameParser.headerSize))

    for firstFragmentSize in [1, 10, 20, 29] {
        let detector = ProtocolDetector()
        let firstFragment = Data(header.prefix(firstFragmentSize))
        let firstResult = detector.receive(firstFragment)
        try requireEqual(
            firstResult,
            .buffering,
            "a \(firstFragmentSize)-byte AirWire fragment must not be classified yet"
        )
        try requireEqual(
            detector.bufferedByteCount,
            firstFragmentSize,
            "the detector must retain the \(firstFragmentSize)-byte fragment"
        )

        let remainder = Data(header.dropFirst(firstFragmentSize))
        let result = detector.receive(remainder)
        try requireEqual(
            result,
            .detected(.airWire, header),
            "the \(firstFragmentSize)-byte fragment plus the remaining header must select AirWire without byte loss"
        )
    }

    let detector = ProtocolDetector()
    let result = detector.receive(header)
    try requireEqual(
        result,
        .detected(.airWire, header),
        "a complete 30-byte first fragment must select AirWire immediately"
    )
}

private func testAirWireMarkerFragments() throws {
    for marker: UInt8 in [0x22, 0x23] {
        var header = Data(repeating: 0x00, count: StreamFrameParser.headerSize)
        header[0] = marker

        let detector = ProtocolDetector()
        try requireEqual(
            detector.receive(Data(header.prefix(29))),
            .buffering,
            "0x\(String(marker, radix: 16)) fragments shorter than 30 bytes must still buffer"
        )
        try requireEqual(
            detector.receive(Data(header.suffix(1))),
            .detected(.airWire, header),
            "0x\(String(marker, radix: 16)) must be classified as AirWire and preserve the header"
        )
    }
}

private func testFragmentedFrameParsesAfterDetection() throws {
    let masterKey = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let payload = Data("fragmented-airwire-payload".utf8)
    let frame = try airWireFrame(
        masterKey: masterKey,
        transferId: transferId,
        frameType: StreamFrameParser.typeClipboardText,
        payload: payload
    )
    let sessionKey = AirWireHkdf.deriveSessionKey(masterKey: masterKey, transferId: transferId)

    for fragmentSize in [1, 10, 20, 29, 30] {
        let detector = ProtocolDetector()
        let parser = StreamFrameParser()
        var detectedBytes: Data?
        var parsedHeaders: [AirWireHeader] = []
        var parsedPayloads: [Data] = []
        var parseError: Error?

        var offset = 0
        while offset < frame.count {
            let end = min(offset + fragmentSize, frame.count)
            let fragment = Data(frame[offset..<end])

            if detectedBytes == nil {
                switch detector.receive(fragment) {
                case .buffering:
                    break
                case let .detected(transport, preserved):
                    try requireEqual(
                        transport,
                        .airWire,
                        "\(fragmentSize)-byte chunks of an AirWire frame must select AirWire"
                    )
                    detectedBytes = preserved
                    parser.feed(preserved, onFrameParsed: { header, rawFrame in
                        do {
                            let (_, decodedPayload) = try StreamFrameParser.decodeSingleFrame(rawFrame, using: sessionKey)
                            parsedHeaders.append(header)
                            parsedPayloads.append(decodedPayload)
                        } catch {
                            parseError = error
                        }
                    }, onError: { error in
                        parseError = error
                    })
                }
            } else {
                parser.feed(fragment, onFrameParsed: { header, rawFrame in
                    do {
                        let (_, decodedPayload) = try StreamFrameParser.decodeSingleFrame(rawFrame, using: sessionKey)
                        parsedHeaders.append(header)
                        parsedPayloads.append(decodedPayload)
                    } catch {
                        parseError = error
                    }
                }, onError: { error in
                    parseError = error
                })
            }

            offset = end
        }

        try require(detectedBytes != nil, "\(fragmentSize)-byte chunks must eventually select a protocol")
        try require(parseError == nil, "\(fragmentSize)-byte chunks must parse without error: \(String(describing: parseError))")
        try requireEqual(parsedHeaders.count, 1, "\(fragmentSize)-byte chunks must produce exactly one frame")
        try requireEqual(parsedPayloads, [payload], "\(fragmentSize)-byte chunks must preserve the payload")
        try requireEqual(
            parsedHeaders.first?.transferId,
            transferId,
            "\(fragmentSize)-byte chunks must preserve the transfer id"
        )
        try require(
            (detectedBytes?.count ?? 0) >= StreamFrameParser.headerSize,
            "\(fragmentSize)-byte chunks must hand at least one complete header to the parser"
        )
    }
}

private func testCoalescedFramesArePreserved() throws {
    let masterKey = SymmetricKey(size: .bits256)
    let firstTransferId = UUID()
    let secondTransferId = UUID()
    let firstPayload = Data("coalesced-first".utf8)
    let secondPayload = Data(repeating: 0x5A, count: 40)

    let firstFrame = try airWireFrame(
        masterKey: masterKey,
        transferId: firstTransferId,
        frameType: StreamFrameParser.typeClipboardText,
        payload: firstPayload
    )
    let secondFrame = try airWireFrame(
        masterKey: masterKey,
        transferId: secondTransferId,
        frameType: StreamFrameParser.typeMediaImage,
        payload: secondPayload
    )
    let coalesced = firstFrame + secondFrame

    let detector = ProtocolDetector()
    try requireEqual(
        detector.receive(Data(coalesced.prefix(29))),
        .buffering,
        "a coalesced stream shorter than the header must still buffer"
    )
    let result = detector.receive(Data(coalesced.dropFirst(29)))
    let preserved: Data
    switch result {
    case let .detected(transport, bytes):
        try requireEqual(transport, .airWire, "coalesced AirWire frames must select AirWire")
        preserved = bytes
    case .buffering:
        throw AuditFailure(message: "coalesced AirWire frames must be detected once 30 bytes are available")
    }
    try requireEqual(preserved, coalesced, "coalesced frames must be preserved byte-for-byte")

    let parser = StreamFrameParser()
    var headers: [AirWireHeader] = []
    var parseError: Error?
    parser.feed(preserved, onFrameParsed: { header, _ in
        headers.append(header)
    }, onError: { error in
        parseError = error
    })

    try require(parseError == nil, "coalesced frames must not produce a parser error: \(String(describing: parseError))")
    try requireEqual(headers.count, 2, "coalesced frames must produce exactly two frames")
    try requireEqual(headers.first?.transferId, firstTransferId, "first coalesced transfer id")
    try requireEqual(headers.last?.transferId, secondTransferId, "second coalesced transfer id")
    try requireEqual(headers.first?.plaintextLength, UInt32(firstPayload.count), "first coalesced payload length")
    try requireEqual(headers.last?.plaintextLength, UInt32(secondPayload.count), "second coalesced payload length")
}

private func testLegacyTextPacketBuffersUntilEOF() throws {
    let payload = Data("hello".utf8)
    let packet = legacyTextPacket("hello")
    try requireEqual(packet.count, 10, "fixture must be a 10-byte legacy text packet")

    let detector = ProtocolDetector()
    for fragmentSize in [1, 4, 5] {
        let offset = detector.bufferedByteCount
        let end = min(offset + fragmentSize, packet.count)
        try requireEqual(
            detector.receive(Data(packet[offset..<end])),
            .buffering,
            "a legacy packet shorter than 30 bytes must wait for EOF"
        )
    }
    try requireEqual(detector.bufferedByteCount, packet.count, "the full legacy packet must be buffered")

    let result = detector.finishAtEOF()
    try requireEqual(
        result,
        .detected(.legacy, packet),
        "EOF must select legacy and preserve every buffered byte"
    )

    let type = packet[packet.startIndex]
    let size = packet.subdata(in: 1..<5).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
    try requireEqual(type, UInt8(0x01), "legacy text type")
    try requireEqual(Int(size), payload.count, "legacy size field")
    try requireEqual(Data(packet.dropFirst(5)), payload, "legacy payload")
}

private func testLegacyPacketAtThirtyBytesIsPreserved() throws {
    let payload = Data(repeating: 0x41, count: 25)
    var packet = Data([0x01])
    var size = UInt32(payload.count).bigEndian
    withUnsafeBytes(of: &size) { packet.append(contentsOf: $0) }
    packet.append(payload)
    try requireEqual(packet.count, 30, "fixture must be a 30-byte legacy packet")

    let detector = ProtocolDetector()
    try requireEqual(
        detector.receive(Data(packet.prefix(29))),
        .buffering,
        "a legacy packet of 29 bytes must still buffer"
    )
    try requireEqual(
        detector.receive(Data(packet.suffix(1))),
        .detected(.legacy, packet),
        "a 30-byte legacy packet must select legacy and preserve every byte"
    )
}

private func testLegacyFileMarkerStreamsImmediately() throws {
    for marker: UInt8 in [0x04, 0x14] {
        let detector = ProtocolDetector()
        let firstByte = Data([marker])
        try requireEqual(
            detector.receive(firstByte),
            .detected(.legacy, firstByte),
            "legacy file marker 0x\(String(marker, radix: 16)) must route immediately so FileTransferManager can read the stream"
        )
        try requireEqual(detector.bufferedByteCount, 0, "an immediate legacy file decision must not retain bytes")
    }
}

@main
struct ProtocolDetectorAudit {
    static func main() {
        let report = Report()

        func run(_ name: String, _ body: () throws -> Void) {
            do {
                try body()
                report.record(name, error: nil)
            } catch {
                report.record(name, error: error)
            }
        }

        run("AirWire header fragments of 1/10/20/29/30 bytes") {
            try testAirWireHeaderFragmentBoundaries()
        }
        run("0x22/0x23 AirWire markers also buffer before detection") {
            try testAirWireMarkerFragments()
        }
        run("Fragmented AirWire frame parses after detection") {
            try testFragmentedFrameParsesAfterDetection()
        }
        run("Coalesced AirWire frames are preserved") {
            try testCoalescedFramesArePreserved()
        }
        run("Legacy text packet buffers until EOF") {
            try testLegacyTextPacketBuffersUntilEOF()
        }
        run("30-byte legacy packet is preserved") {
            try testLegacyPacketAtThirtyBytesIsPreserved()
        }
        run("Legacy file markers stream immediately") {
            try testLegacyFileMarkerStreamsImmediately()
        }

        print("\nProtocol detector audit summary: \(report.passed) passed, \(report.failed) failed")
        if report.failed > 0 {
            exit(1)
        }
    }
}
