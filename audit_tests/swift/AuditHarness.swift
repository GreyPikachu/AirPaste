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

private func tempDirectory(_ prefix: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func metaPayload(name: String, size: UInt64, sha256: String? = nil) throws -> Data {
    var json: [String: Any] = [
        "name": name,
        "size": NSNumber(value: size),
    ]
    if let sha256, !sha256.isEmpty {
        json["sha256"] = sha256
    }
    return try JSONSerialization.data(withJSONObject: json)
}

private func eofPayload(size: UInt64, sha256: String) throws -> Data {
    try JSONSerialization.data(withJSONObject: [
        "v": 1,
        "size": NSNumber(value: size),
        "sha256": sha256,
    ])
}

private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func header(
    type: UInt8,
    transferId: UUID,
    offset: UInt64,
    length: Int,
    flags: UInt8 = 0
) -> AirWireHeader {
    AirWireHeader(
        flags: flags,
        frameType: type,
        transferId: transferId,
        byteOffset: offset,
        plaintextLength: UInt32(length)
    )
}

private func decodeControl(_ raw: Data, masterKey: SymmetricKey, transferId: UUID) throws -> (AirWireHeader, Data) {
    let sessionKey = AirWireHkdf.deriveSessionKey(masterKey: masterKey, transferId: transferId)
    return try StreamFrameParser.decodeSingleFrame(raw, using: sessionKey)
}

private func sendEof(
    actor: AirWireReceiverActor,
    transferId: UUID,
    masterKey: SymmetricKey,
    saveDirectory: URL,
    payload: Data
) async throws -> (AirWireHeader, Data) {
    let response = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileEof,
            transferId: transferId,
            offset: 0,
            length: payload.count
        ),
        payload: payload,
        saveDirectory: saveDirectory,
        masterKey: masterKey
    )
    let raw = try requireUnwrap(response, "FILE_EOF must be answered with ACK_FINAL")
    return try decodeControl(raw, masterKey: masterKey, transferId: transferId)
}

private func sendEof(
    actor: AirWireReceiverActor,
    transferId: UUID,
    masterKey: SymmetricKey,
    saveDirectory: URL,
    size: UInt64,
    sha256: String
) async throws -> (AirWireHeader, Data) {
    try await sendEof(
        actor: actor,
        transferId: transferId,
        masterKey: masterKey,
        saveDirectory: saveDirectory,
        payload: eofPayload(size: size, sha256: sha256)
    )
}

private func testHkdfGoldenVector() throws {
    let master = SymmetricKey(data: Data((0..<32).map(UInt8.init)))
    let transferId = UUID(uuidString: "00112233-4455-6677-8899-aabbccddeeff")!
    let key = AirWireHkdf.deriveSessionKey(masterKey: master, transferId: transferId)
    let keyHex = key.withUnsafeBytes { Data($0) }.map { String(format: "%02x", $0) }.joined()
    try requireEqual(
        keyHex,
        "f333a11f4dd5db102f978946adcf3526ed98115a9f70f44ede46f31c9e967ffc",
        "HKDF-SHA256 must match the Android implementation and RFC 5869 vector"
    )
}

private func testParserBoundariesAndFragmentation() throws {
    let master = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let sessionKey = AirWireHkdf.deriveSessionKey(masterKey: master, transferId: transferId)

    let empty = try StreamFrameParser.encodeFrame(
        sessionKey: sessionKey,
        frameType: StreamFrameParser.typeClipboardText,
        transferId: transferId,
        byteOffset: 0,
        payload: Data()
    )
    let decodedEmpty = try StreamFrameParser.decodeSingleFrame(empty, using: sessionKey)
    try requireEqual(decodedEmpty.payload.count, 0, "zero-byte payload must round-trip")

    let one = try StreamFrameParser.encodeFrame(
        sessionKey: sessionKey,
        frameType: StreamFrameParser.typeFileChunk,
        transferId: transferId,
        byteOffset: 9_000_000_000,
        payload: Data([0x41]),
        flags: StreamFrameParser.flagFinalChunk
    )
    let decodedOne = try StreamFrameParser.decodeSingleFrame(one, using: sessionKey)
    try requireEqual(decodedOne.payload, Data([0x41]), "one-byte chunk must round-trip")
    try requireEqual(decodedOne.header.byteOffset, 9_000_000_000, "64-bit offset must round-trip")

    let frame1 = one
    let frame2 = try StreamFrameParser.encodeFrame(
        sessionKey: sessionKey,
        frameType: StreamFrameParser.typeClipboardText,
        transferId: UUID(),
        byteOffset: 0,
        payload: Data("Привет, AirWire".utf8)
    )
    let parser = StreamFrameParser()
    var count = 0
    let combined = frame1 + frame2
    var offset = 0
    while offset < combined.count {
        let length = min(7, combined.count - offset)
        parser.feed(combined.subdata(in: offset..<(offset + length)), onFrameParsed: { _, _ in
            count += 1
        }, onError: { error in
            XCTFailLike("fragmented stream must not error: \(error)")
        })
        offset += length
    }
    try requireEqual(count, 2, "fragmented/coalesced stream must produce exactly two frames")

    var oversizedHeader = Data()
    oversizedHeader.append(0x30)
    oversizedHeader.append(StreamFrameParser.typeFileChunk)
    oversizedHeader.append(contentsOf: repeatElement(0, count: 16))
    oversizedHeader.append(contentsOf: repeatElement(0, count: 8))
    var tooLarge = UInt32(StreamFrameParser.maxChunkSize + 1).bigEndian
    withUnsafeBytes(of: &tooLarge) { oversizedHeader.append(contentsOf: $0) }
    do {
        _ = try StreamFrameParser.parseHeader(oversizedHeader)
        throw AuditFailure(message: "64 KiB + 1 byte length must be rejected")
    } catch is AuditFailure {
        throw AuditFailure(message: "64 KiB + 1 byte length must be rejected")
    } catch {
        // Expected parser rejection.
    }
}

private func XCTFailLike(_ message: String) {
    print("      harness-note: \(message)")
}

private func testFinalAckCoversWholeFile() async throws {
    let directory = try tempDirectory("final-ack")
    defer { try? FileManager.default.removeItem(at: directory) }

    let master = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let chunk1 = Data(repeating: 0x11, count: 65_536)
    let chunk2 = Data(repeating: 0x22, count: 4_464)
    let full = chunk1 + chunk2

    let actor = AirWireReceiverActor()
    let meta = try metaPayload(name: "final-ack.bin", size: UInt64(full.count), sha256: sha256Hex(full))
    _ = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        payload: meta,
        saveDirectory: directory,
        masterKey: master
    )
    _ = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileChunk, transferId: transferId, offset: 0, length: chunk1.count),
        payload: chunk1,
        saveDirectory: directory,
        masterKey: master
    )
    let finalChunkResponse = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: UInt64(chunk1.count),
            length: chunk2.count,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: chunk2,
        saveDirectory: directory,
        masterKey: master
    )

    let finalChunkRaw = try requireUnwrap(finalChunkResponse, "final chunk must be acknowledged")
    let (finalChunkAck, _) = try decodeControl(finalChunkRaw, masterKey: master, transferId: transferId)
    try requireEqual(
        finalChunkAck.frameType,
        StreamFrameParser.typeAck,
        "FLAG_FINAL_CHUNK must produce a data ACK, not ACK_FINAL, before FILE_EOF"
    )
    try requireEqual(finalChunkAck.byteOffset, UInt64(full.count), "final chunk ACK must report contiguous bytes")

    let (ack, payload) = try await sendEof(
        actor: actor,
        transferId: transferId,
        masterKey: master,
        saveDirectory: directory,
        size: UInt64(full.count),
        sha256: sha256Hex(full)
    )
    try requireEqual(ack.frameType, StreamFrameParser.typeAckFinal, "final response type")
    try requireEqual(payload, Data([0x01]), "final response must report success")
    try requireEqual(
        ack.byteOffset,
        UInt64(full.count),
        "ACK_FINAL must confirm the total file size, otherwise Android waits 15 s and falls back to legacy resend"
    )
}

private func testFileEofVerifiesDigestBeforeCommit() async throws {
    let directory = try tempDirectory("file-eof")
    defer { try? FileManager.default.removeItem(at: directory) }

    let master = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let data = Data("airwire-file-eof".utf8)
    let actor = AirWireReceiverActor()

    // v3 no longer treats FLAG_FINAL_CHUNK as proof of integrity. META may omit
    // the digest, but the receiver must still wait for FILE_EOF (0x07).
    let meta = try metaPayload(name: "eof.bin", size: UInt64(data.count))
    let metaResponse = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        payload: meta,
        saveDirectory: directory,
        masterKey: master
    )
    _ = try requireUnwrap(metaResponse, "FILE_META must be acknowledged")

    _ = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: data.count,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: data,
        saveDirectory: directory,
        masterKey: master
    )

    var problems: [String] = []
    let committedURL = directory.appendingPathComponent("eof.bin")
    if FileManager.default.fileExists(atPath: committedURL.path) {
        problems.append("receiver committed the file on FLAG_FINAL_CHUNK before FILE_EOF digest verification")
    }

    do {
        let (ack, responsePayload) = try await sendEof(
            actor: actor,
            transferId: transferId,
            masterKey: master,
            saveDirectory: directory,
            size: UInt64(data.count),
            sha256: sha256Hex(data)
        )
        if ack.frameType != StreamFrameParser.typeAckFinal {
            problems.append("FILE_EOF response type \(ack.frameType) is not ACK_FINAL")
        }
        if responsePayload != Data([0x01]) {
            problems.append("FILE_EOF with a matching digest must be acknowledged as success")
        }
        if ack.byteOffset != UInt64(data.count) {
            problems.append("FILE_EOF ACK_FINAL offset must equal final size \(data.count), got \(ack.byteOffset)")
        }
    } catch {
        problems.append("FILE_EOF response failed: \(error)")
    }

    if !FileManager.default.fileExists(atPath: committedURL.path) {
        problems.append("FILE_EOF with a matching digest must commit the staged file")
    } else if (try? Data(contentsOf: committedURL)) != data {
        problems.append("FILE_EOF with a matching digest must commit a byte-identical file")
    }

    if !problems.isEmpty {
        throw AuditFailure(message: problems.joined(separator: "; "))
    }
}

private func testFileEofCanonicalPayloadValidation() throws {
    let size: UInt64 = 42
    let digest = String(repeating: "a", count: 64)

    let proof = try StreamFrameParser.parseFileEofPayload(
        try eofPayload(size: size, sha256: digest)
    )
    try requireEqual(proof.size, size, "canonical FILE_EOF size")
    try requireEqual(proof.sha256, digest, "canonical FILE_EOF digest")

    let uppercaseProof = try StreamFrameParser.parseFileEofPayload(
        try eofPayload(size: size, sha256: digest.uppercased())
    )
    try requireEqual(
        uppercaseProof.sha256.lowercased(),
        digest,
        "receiver must compare FILE_EOF digests case-insensitively"
    )

    let malformed: [(payload: Data, label: String)] = [
        (Data("{\"v\":1,\"size\":42}".utf8), "missing sha256"),
        (Data("{\"v\":1,\"size\":42,\"sha256\":\"\(String(digest.dropLast()))\"}".utf8), "short digest"),
        (Data("{\"v\":1,\"size\":42,\"sha256\":\"\(String(repeating: "g", count: 64))\"}".utf8), "non-hex digest"),
        (Data("{\"v\":1,\"size\":42,\"size\":42,\"sha256\":\"\(digest)\"}".utf8), "duplicate key"),
        (Data("{\"v\":1,\"size\":42,\"sha256\":\"\(digest)\",\"extra\":0}".utf8), "extra field"),
        (Data("{\"v\":1,\"size\":\"42\",\"sha256\":\"\(digest)\"}".utf8), "wrong size type"),
        (Data("{\"v\":2,\"size\":42,\"sha256\":\"\(digest)\"}".utf8), "wrong version"),
        (Data("not json".utf8), "not JSON"),
    ]

    for item in malformed {
        do {
            _ = try StreamFrameParser.parseFileEofPayload(item.payload)
            throw AuditFailure(message: "\(item.label) must be rejected by canonical FILE_EOF validation")
        } catch is AuditFailure {
            throw AuditFailure(message: "\(item.label) must be rejected by canonical FILE_EOF validation")
        } catch {
            // Expected rejection.
        }
    }
}

private func testMissingEofDoesNotCommitOrVerify() async throws {
    let directory = try tempDirectory("missing-eof")
    defer { try? FileManager.default.removeItem(at: directory) }

    let master = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let data = Data("missing-eof-payload".utf8)
    let actor = AirWireReceiverActor()
    let destination = directory.appendingPathComponent("missing-eof.bin")

    let meta = try metaPayload(name: "missing-eof.bin", size: UInt64(data.count), sha256: sha256Hex(data))
    _ = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        payload: meta,
        saveDirectory: directory,
        masterKey: master
    )
    let chunkResponse = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: data.count,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: data,
        saveDirectory: directory,
        masterKey: master
    )

    let raw = try requireUnwrap(chunkResponse, "final chunk without EOF must still be acknowledged")
    let (ack, _) = try decodeControl(raw, masterKey: master, transferId: transferId)
    try requireEqual(ack.frameType, StreamFrameParser.typeAck, "without FILE_EOF the response must be a data ACK")
    try requireEqual(ack.byteOffset, UInt64(data.count), "data ACK offset without FILE_EOF")
    try require(
        !FileManager.default.fileExists(atPath: destination.path),
        "missing FILE_EOF must not commit or report verified success"
    )
    let staging = directory.appendingPathComponent(".airpaste_staging_\(transferId.uuidString)")
    try requireEqual(
        try Data(contentsOf: staging),
        data,
        "the final chunk must write its bytes to staging even though it does not commit"
    )
}

private func testMalformedEofFailsWithoutCommit() async throws {
    let directory = try tempDirectory("malformed-eof")
    defer { try? FileManager.default.removeItem(at: directory) }

    let master = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let data = Data("malformed-eof-payload".utf8)
    let actor = AirWireReceiverActor()
    let meta = try metaPayload(name: "malformed-eof.bin", size: UInt64(data.count), sha256: sha256Hex(data))

    _ = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        payload: meta,
        saveDirectory: directory,
        masterKey: master
    )
    _ = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: data.count,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: data,
        saveDirectory: directory,
        masterKey: master
    )

    let (ack, payload) = try await sendEof(
        actor: actor,
        transferId: transferId,
        masterKey: master,
        saveDirectory: directory,
        payload: Data("{\"v\":1,\"size\":19}".utf8)
    )
    try requireEqual(ack.frameType, StreamFrameParser.typeAckFinal, "malformed EOF response type")
    try requireEqual(payload, Data([0x00]), "malformed EOF must report terminal failure")
    try require(
        !FileManager.default.fileExists(atPath: directory.appendingPathComponent("malformed-eof.bin").path),
        "malformed EOF must not commit a destination file"
    )
    let staging = directory.appendingPathComponent(".airpaste_staging_\(transferId.uuidString)")
    try require(
        !FileManager.default.fileExists(atPath: staging.path),
        "malformed EOF must remove staging and active state"
    )
}

private func testWrongEofDigestFailsWithoutCommit() async throws {
    let directory = try tempDirectory("wrong-eof-digest")
    defer { try? FileManager.default.removeItem(at: directory) }

    let master = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let data = Data("wrong-eof-digest-payload".utf8)
    let actor = AirWireReceiverActor()
    let meta = try metaPayload(name: "wrong-eof-digest.bin", size: UInt64(data.count), sha256: sha256Hex(data))

    _ = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        payload: meta,
        saveDirectory: directory,
        masterKey: master
    )
    _ = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: data.count,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: data,
        saveDirectory: directory,
        masterKey: master
    )

    let (ack, payload) = try await sendEof(
        actor: actor,
        transferId: transferId,
        masterKey: master,
        saveDirectory: directory,
        size: UInt64(data.count),
        sha256: String(repeating: "0", count: 64)
    )
    try requireEqual(ack.frameType, StreamFrameParser.typeAckFinal, "wrong digest response type")
    try requireEqual(payload, Data([0x00]), "wrong FILE_EOF digest must report terminal failure")
    try require(
        !FileManager.default.fileExists(atPath: directory.appendingPathComponent("wrong-eof-digest.bin").path),
        "wrong FILE_EOF digest must not commit a destination file"
    )
}

private func testExistingFileIsNotOverwritten() async throws {
    let directory = try tempDirectory("collision")
    defer { try? FileManager.default.removeItem(at: directory) }

    let existing = directory.appendingPathComponent("collision.txt")
    try Data("OLD-DATA".utf8).write(to: existing)

    let master = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let newData = Data("NEW-DATA".utf8)
    let actor = AirWireReceiverActor()

    let meta = try metaPayload(name: "collision.txt", size: UInt64(newData.count), sha256: sha256Hex(newData))
    _ = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        payload: meta,
        saveDirectory: directory,
        masterKey: master
    )
    _ = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: newData.count,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: newData,
        saveDirectory: directory,
        masterKey: master
    )
    _ = try await sendEof(
        actor: actor,
        transferId: transferId,
        masterKey: master,
        saveDirectory: directory,
        size: UInt64(newData.count),
        sha256: sha256Hex(newData)
    )

    let onDisk = try String(contentsOf: existing, encoding: .utf8)
    try requireEqual(
        onDisk,
        "OLD-DATA",
        "AirWire v3 must use collision-safe names and must not overwrite an existing received file"
    )
}

private func testCollisionUsesSuffixName() async throws {
    let directory = try tempDirectory("collision-suffix")
    defer { try? FileManager.default.removeItem(at: directory) }

    let existing = directory.appendingPathComponent("same.txt")
    try Data("OLD-DATA".utf8).write(to: existing)

    let master = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let newData = Data("NEW-DATA".utf8)
    let actor = AirWireReceiverActor()
    let meta = try metaPayload(name: "same.txt", size: UInt64(newData.count), sha256: sha256Hex(newData))

    _ = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        payload: meta,
        saveDirectory: directory,
        masterKey: master
    )
    _ = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: newData.count,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: newData,
        saveDirectory: directory,
        masterKey: master
    )
    _ = try await sendEof(
        actor: actor,
        transferId: transferId,
        masterKey: master,
        saveDirectory: directory,
        size: UInt64(newData.count),
        sha256: sha256Hex(newData)
    )

    let suffixed = directory.appendingPathComponent("same (1).txt")
    try require(
        FileManager.default.fileExists(atPath: suffixed.path),
        "collision policy must save the new file as 'same (1).txt' instead of overwriting or deleting 'same.txt'"
    )
    try requireEqual(
        try String(contentsOf: suffixed, encoding: .utf8),
        "NEW-DATA",
        "collision-safe destination must contain the new payload"
    )
}

private func commitDirect(
    name: String,
    data: Data,
    transferId: UUID = UUID(),
    saveDirectory: URL
) async throws -> FileTransferResumeTracker.EofCommitResult {
    let meta = try metaPayload(name: name, size: UInt64(data.count), sha256: sha256Hex(data))
    _ = try await FileTransferResumeTracker.shared.registerTransfer(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        metaPayload: meta,
        saveDirectory: saveDirectory
    )
    let writeResult = await FileTransferResumeTracker.shared.writeChunkAndCheckProgress(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: data.count,
            flags: StreamFrameParser.flagFinalChunk
        ),
        decryptedChunk: data
    )
    if case .failed(let byteOffset, let fileName) = writeResult {
        throw AuditFailure(message: "\(fileName): chunk write failed at \(byteOffset) before FILE_EOF")
    }

    let eof = try eofPayload(size: UInt64(data.count), sha256: sha256Hex(data))
    return await FileTransferResumeTracker.shared.verifyEofAndCommit(
        header: header(
            type: StreamFrameParser.typeFileEof,
            transferId: transferId,
            offset: UInt64(data.count),
            length: 0
        ),
        eofPayload: eof
    )
}

private func requireCommitted(
    _ result: FileTransferResumeTracker.EofCommitResult,
    _ label: String
) throws -> (url: URL, fileName: String) {
    try require(result.success, "\(label): commit must report success")
    guard let finalURL = result.finalURL else {
        throw AuditFailure(message: "\(label): a successful commit must return the actual final URL")
    }
    return (finalURL, result.fileName)
}

private func testCollisionExistingFilePreservedWithActualFinalURL() async throws {
    let directory = try tempDirectory("collision-existing-url")
    defer { try? FileManager.default.removeItem(at: directory) }

    let existing = directory.appendingPathComponent("collision.txt")
    let oldData = Data("OLD-DATA".utf8)
    try oldData.write(to: existing)
    let newData = Data("NEW-DATA".utf8)

    let result = try await commitDirect(
        name: "collision.txt",
        data: newData,
        saveDirectory: directory
    )
    let (finalURL, finalName) = try requireCommitted(result, "existing collision")

    try requireEqual(finalName, "collision (1).txt", "completed transfer must report the actual final filename")
    try requireEqual(finalURL.lastPathComponent, "collision (1).txt", "completed transfer must return the actual final URL")
    try requireEqual(
        finalURL.deletingLastPathComponent().standardizedFileURL,
        directory.standardizedFileURL,
        "actual final URL must stay inside saveDirectory"
    )
    try requireEqual(try Data(contentsOf: existing), oldData, "existing collision.txt must remain unchanged")
    try requireEqual(try Data(contentsOf: finalURL), newData, "new file must be saved as collision (1).txt")
}

private func testCollisionSequentialIdenticalNames() async throws {
    let directory = try tempDirectory("collision-sequential")
    defer { try? FileManager.default.removeItem(at: directory) }

    let requestedName = "sequential.txt"
    let expectedNames = [
        "sequential.txt",
        "sequential (1).txt",
        "sequential (2).txt",
    ]

    for (index, expectedName) in expectedNames.enumerated() {
        let payload = Data("sequential-payload-\(index)".utf8)
        let result = try await commitDirect(
            name: requestedName,
            data: payload,
            saveDirectory: directory
        )
        let (finalURL, finalName) = try requireCommitted(result, "sequential transfer #\(index)")
        try requireEqual(finalName, expectedName, "sequential transfer #\(index) final filename")
        try requireEqual(finalURL.lastPathComponent, expectedName, "sequential transfer #\(index) final URL")
        try requireEqual(try Data(contentsOf: finalURL), payload, "sequential transfer #\(index) bytes")
    }

    let committed = try FileManager.default.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: nil
    ).filter { !$0.lastPathComponent.hasPrefix(".airpaste_staging_") }
    try requireEqual(
        Set(committed.map(\.lastPathComponent)),
        Set(expectedNames),
        "sequential identical names must produce exactly sequential.txt, sequential (1).txt, sequential (2).txt"
    )
}

private func testCollisionConcurrentIdenticalNames() async throws {
    let directory = try tempDirectory("collision-concurrent")
    defer { try? FileManager.default.removeItem(at: directory) }

    let requestedName = "parallel.txt"
    let count = 8
    let payloads = (0..<count).map { Data("parallel-payload-\($0)".utf8) }

    let committed = try await withThrowingTaskGroup(
        of: (url: URL, fileName: String, payload: Data).self
    ) { group in
        for payload in payloads {
            group.addTask {
                let result = try await commitDirect(
                    name: requestedName,
                    data: payload,
                    saveDirectory: directory
                )
                let (finalURL, finalName) = try requireCommitted(result, "concurrent commit")
                return (finalURL, finalName, payload)
            }
        }

        var results: [(url: URL, fileName: String, payload: Data)] = []
        for try await result in group {
            results.append(result)
        }
        return results
    }

    try requireEqual(committed.count, count, "every concurrent transfer must commit")
    try requireEqual(
        Set(committed.map(\.url.standardizedFileURL)).count,
        count,
        "every concurrent transfer must receive a distinct final URL"
    )

    let expectedNames = Set(
        ["parallel.txt"] + (1..<count).map { "parallel (\($0)).txt" }
    )
    try requireEqual(
        Set(committed.map(\.url.lastPathComponent)),
        expectedNames,
        "concurrent identical names must fill parallel.txt, parallel (1).txt, ... without overwriting"
    )
    for item in committed {
        try requireEqual(
            item.fileName,
            item.url.lastPathComponent,
            "concurrent commit filename must match its actual final URL"
        )
        try requireEqual(try Data(contentsOf: item.url), item.payload, "each concurrent payload must survive intact")
    }

    let onDisk = try FileManager.default.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: nil
    ).filter { !$0.lastPathComponent.hasPrefix(".airpaste_staging_") }
    try requireEqual(
        Set(onDisk.map(\.lastPathComponent)),
        expectedNames,
        "concurrent identical names must leave exactly \(count) distinct files"
    )
}

private func testCollisionDestinationChosenAtCommitTime() async throws {
    let directory = try tempDirectory("collision-commit-time")
    defer { try? FileManager.default.removeItem(at: directory) }

    let requestedName = "late.txt"
    let transferId = UUID()
    let payload = Data("LATE-NEW".utf8)
    let meta = try metaPayload(name: requestedName, size: UInt64(payload.count), sha256: sha256Hex(payload))

    _ = try await FileTransferResumeTracker.shared.registerTransfer(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        metaPayload: meta,
        saveDirectory: directory
    )

    // A file with the requested name appears after registration but before commit.
    // The final destination must be selected now, not from a stale registration-time URL.
    let sentinel = directory.appendingPathComponent(requestedName)
    let sentinelData = Data("SENTINEL".utf8)
    try sentinelData.write(to: sentinel)

    let writeResult = await FileTransferResumeTracker.shared.writeChunkAndCheckProgress(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: payload.count,
            flags: StreamFrameParser.flagFinalChunk
        ),
        decryptedChunk: payload
    )
    guard case .writtenNeedMore(let ackOffset) = writeResult else {
        throw AuditFailure(message: "late collision: final chunk must only write data before FILE_EOF, got \(writeResult)")
    }
    try requireEqual(ackOffset, UInt64(payload.count), "late collision: final chunk ACK offset")

    let eof = try eofPayload(size: UInt64(payload.count), sha256: sha256Hex(payload))
    let result = await FileTransferResumeTracker.shared.verifyEofAndCommit(
        header: header(
            type: StreamFrameParser.typeFileEof,
            transferId: transferId,
            offset: UInt64(payload.count),
            length: eof.count
        ),
        eofPayload: eof
    )
    let (finalURL, finalName) = try requireCommitted(result, "late collision")

    try requireEqual(finalName, "late (1).txt", "the final filename must be chosen at commit time")
    try requireEqual(finalURL.lastPathComponent, "late (1).txt", "the actual final URL must use the commit-time name")
    try requireEqual(try Data(contentsOf: sentinel), sentinelData, "the file created after registration must remain unchanged")
    try requireEqual(try Data(contentsOf: finalURL), payload, "the late collision payload must be committed to the suffixed file")
}

private func testRootFilenameCannotDeleteSaveDirectory() async throws {
    let root = try tempDirectory("root-name")
    defer { try? FileManager.default.removeItem(at: root) }

    let saveDirectory = root.appendingPathComponent("save", isDirectory: true)
    try FileManager.default.createDirectory(at: saveDirectory, withIntermediateDirectories: true)
    let sentinel = saveDirectory.appendingPathComponent("keep-me.txt")
    try Data("keep".utf8).write(to: sentinel)

    let master = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let data = Data([1, 2, 3, 4])
    let actor = AirWireReceiverActor()
    let meta = try metaPayload(name: "/", size: UInt64(data.count), sha256: sha256Hex(data))

    _ = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        payload: meta,
        saveDirectory: saveDirectory,
        masterKey: master
    )
    _ = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: data.count,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: data,
        saveDirectory: saveDirectory,
        masterKey: master
    )
    _ = try await sendEof(
        actor: actor,
        transferId: transferId,
        masterKey: master,
        saveDirectory: saveDirectory,
        size: UInt64(data.count),
        sha256: sha256Hex(data)
    )

    try require(
        FileManager.default.fileExists(atPath: sentinel.path),
        "filename '/' must be rejected; current finalize code resolves it to saveDirectory and recursively removes the whole folder"
    )
}

private func testDotFilenameCannotDeleteSaveDirectory() async throws {
    let root = try tempDirectory("dot-name")
    defer { try? FileManager.default.removeItem(at: root) }

    let saveDirectory = root.appendingPathComponent("save", isDirectory: true)
    try FileManager.default.createDirectory(at: saveDirectory, withIntermediateDirectories: true)
    let sentinel = saveDirectory.appendingPathComponent("keep-me.txt")
    try Data("keep".utf8).write(to: sentinel)

    let master = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let data = Data([1, 2, 3, 4])
    let actor = AirWireReceiverActor()
    let meta = try metaPayload(name: ".", size: UInt64(data.count), sha256: sha256Hex(data))

    _ = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        payload: meta,
        saveDirectory: saveDirectory,
        masterKey: master
    )
    _ = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: data.count,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: data,
        saveDirectory: saveDirectory,
        masterKey: master
    )
    _ = try await sendEof(
        actor: actor,
        transferId: transferId,
        masterKey: master,
        saveDirectory: saveDirectory,
        size: UInt64(data.count),
        sha256: sha256Hex(data)
    )

    var problems: [String] = []
    if !FileManager.default.fileExists(atPath: sentinel.path) {
        problems.append("filename '.' must not remove existing files from saveDirectory")
    }
    let fallback = SafeFilename.fallback(for: transferId)
    let entries = (try? FileManager.default.contentsOfDirectory(at: saveDirectory, includingPropertiesForKeys: nil)) ?? []
    for entry in entries
        where !entry.lastPathComponent.hasPrefix(".airpaste_staging_")
        && entry.lastPathComponent != sentinel.lastPathComponent
        && entry.lastPathComponent != fallback {
        problems.append(
            "filename '.' must be rejected or mapped to the stable airpaste_file_ fallback; it produced \(entry.lastPathComponent.debugDescription)"
        )
    }
    if !problems.isEmpty {
        throw AuditFailure(message: problems.joined(separator: "; "))
    }
}

private func testDotDotFilenameCannotDeleteParent() async throws {
    let root = try tempDirectory("dotdot-name")
    defer { try? FileManager.default.removeItem(at: root) }

    let saveDirectory = root.appendingPathComponent("save", isDirectory: true)
    try FileManager.default.createDirectory(at: saveDirectory, withIntermediateDirectories: true)
    let sentinel = root.appendingPathComponent("keep-me.txt")
    try Data("keep".utf8).write(to: sentinel)

    let master = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let data = Data([5, 6, 7, 8])
    let actor = AirWireReceiverActor()
    let meta = try metaPayload(name: "..", size: UInt64(data.count), sha256: sha256Hex(data))

    _ = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        payload: meta,
        saveDirectory: saveDirectory,
        masterKey: master
    )
    _ = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: data.count,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: data,
        saveDirectory: saveDirectory,
        masterKey: master
    )
    _ = try await sendEof(
        actor: actor,
        transferId: transferId,
        masterKey: master,
        saveDirectory: saveDirectory,
        size: UInt64(data.count),
        sha256: sha256Hex(data)
    )

    var problems: [String] = []
    if !FileManager.default.fileExists(atPath: sentinel.path) {
        problems.append("filename '..' must not remove files outside saveDirectory")
    }
    let fallback = SafeFilename.fallback(for: transferId)
    let entries = (try? FileManager.default.contentsOfDirectory(at: saveDirectory, includingPropertiesForKeys: nil)) ?? []
    for entry in entries
        where !entry.lastPathComponent.hasPrefix(".airpaste_staging_")
        && entry.lastPathComponent != fallback {
        problems.append(
            "filename '..' must be rejected or mapped to the stable airpaste_file_ fallback; it produced \(entry.lastPathComponent.debugDescription)"
        )
    }
    if !problems.isEmpty {
        throw AuditFailure(message: problems.joined(separator: "; "))
    }
}

private func testTruncatedFinalChunkIsRejected() async throws {
    let directory = try tempDirectory("truncated")
    defer { try? FileManager.default.removeItem(at: directory) }

    let master = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let actor = AirWireReceiverActor()
    let meta = try metaPayload(name: "truncated.bin", size: 1_000)
    _ = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        payload: meta,
        saveDirectory: directory,
        masterKey: master
    )
    let response = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: 10,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: Data(repeating: 0x33, count: 10),
        saveDirectory: directory,
        masterKey: master
    )

    let raw = try requireUnwrap(response, "receiver must answer truncated final chunk")
    let (ack, payload) = try decodeControl(raw, masterKey: master, transferId: transferId)
    try requireEqual(ack.frameType, StreamFrameParser.typeAckFinal, "response type for truncated file")
    try requireEqual(
        payload.first,
        UInt8(0x00),
        "final chunk before totalSize must not be acknowledged as success"
    )

    let destination = directory.appendingPathComponent("truncated.bin")
    try require(
        !FileManager.default.fileExists(atPath: destination.path),
        "truncated final chunk must not commit a destination file"
    )
    let staging = directory.appendingPathComponent(".airpaste_staging_\(transferId.uuidString)")
    try require(
        !FileManager.default.fileExists(atPath: staging.path),
        "truncated final chunk must close the handle, remove staging and reset the active session"
    )
}

private func testOversizedFinalChunkIsRejected() async throws {
    let directory = try tempDirectory("oversized")
    defer { try? FileManager.default.removeItem(at: directory) }

    let master = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let actor = AirWireReceiverActor()
    let meta = try metaPayload(name: "oversized.bin", size: 6)
    _ = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        payload: meta,
        saveDirectory: directory,
        masterKey: master
    )
    let response = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: 8,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: Data(repeating: 0x55, count: 8),
        saveDirectory: directory,
        masterKey: master
    )

    let raw = try requireUnwrap(response, "receiver must answer an oversized final chunk")
    let (ack, payload) = try decodeControl(raw, masterKey: master, transferId: transferId)
    try requireEqual(ack.frameType, StreamFrameParser.typeAckFinal, "response type for oversized file")
    try requireEqual(
        payload.first,
        UInt8(0x00),
        "contiguousBytesWritten > meta.size must be rejected; commit requires exact size equality"
    )

    let destination = directory.appendingPathComponent("oversized.bin")
    try require(
        !FileManager.default.fileExists(atPath: destination.path),
        "oversized final chunk must not commit a destination file"
    )
    let staging = directory.appendingPathComponent(".airpaste_staging_\(transferId.uuidString)")
    try require(
        !FileManager.default.fileExists(atPath: staging.path),
        "oversized final chunk must close the handle, remove staging and reset the active session"
    )
}

private func testExactSizeMultiChunkCommits() async throws {
    let directory = try tempDirectory("exact-size")
    defer { try? FileManager.default.removeItem(at: directory) }

    let master = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let chunk1 = Data(repeating: 0x31, count: 65_536)
    let chunk2 = Data(repeating: 0x32, count: 4_464)
    let full = chunk1 + chunk2
    let actor = AirWireReceiverActor()

    let meta = try metaPayload(name: "exact-size.bin", size: UInt64(full.count), sha256: sha256Hex(full))
    _ = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        payload: meta,
        saveDirectory: directory,
        masterKey: master
    )
    let firstResponse = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileChunk, transferId: transferId, offset: 0, length: chunk1.count),
        payload: chunk1,
        saveDirectory: directory,
        masterKey: master
    )
    let rawFirst = try requireUnwrap(firstResponse, "non-final chunk must be acknowledged")
    let (firstAck, _) = try decodeControl(rawFirst, masterKey: master, transferId: transferId)
    try requireEqual(firstAck.frameType, StreamFrameParser.typeAck, "non-final chunk response type")
    try requireEqual(firstAck.byteOffset, UInt64(chunk1.count), "non-final ACK must report contiguous bytes")

    let finalChunkResponse = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: UInt64(chunk1.count),
            length: chunk2.count,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: chunk2,
        saveDirectory: directory,
        masterKey: master
    )
    let rawFinalChunk = try requireUnwrap(finalChunkResponse, "exact-size final chunk must be acknowledged")
    let (finalChunkAck, _) = try decodeControl(rawFinalChunk, masterKey: master, transferId: transferId)
    try requireEqual(finalChunkAck.frameType, StreamFrameParser.typeAck, "exact-size final chunk response type")
    try requireEqual(finalChunkAck.byteOffset, UInt64(full.count), "exact-size final chunk ACK offset")

    let destination = directory.appendingPathComponent("exact-size.bin")
    try require(
        !FileManager.default.fileExists(atPath: destination.path),
        "an exact-size final chunk must not commit before FILE_EOF"
    )

    let (finalAck, finalPayload) = try await sendEof(
        actor: actor,
        transferId: transferId,
        masterKey: master,
        saveDirectory: directory,
        size: UInt64(full.count),
        sha256: sha256Hex(full)
    )
    try requireEqual(finalAck.frameType, StreamFrameParser.typeAckFinal, "FILE_EOF response type")
    try requireEqual(finalPayload, Data([0x01]), "exact-size file must commit successfully")
    try requireEqual(finalAck.byteOffset, UInt64(full.count), "ACK_FINAL offset must equal total size")

    try require(FileManager.default.fileExists(atPath: destination.path), "exact-size file must be committed")
    try requireEqual(try Data(contentsOf: destination), full, "committed file must contain every chunk byte")
}

private func testZeroByteFileCommitsOnEmptyFinalChunk() async throws {
    let directory = try tempDirectory("zero-byte")
    defer { try? FileManager.default.removeItem(at: directory) }

    let master = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let empty = Data()
    let actor = AirWireReceiverActor()
    let destination = directory.appendingPathComponent("zero.bin")

    let meta = try metaPayload(name: "zero.bin", size: 0, sha256: sha256Hex(empty))
    let metaResponse = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        payload: meta,
        saveDirectory: directory,
        masterKey: master
    )
    _ = try requireUnwrap(metaResponse, "zero-byte FILE_META must be acknowledged")
    try require(
        !FileManager.default.fileExists(atPath: destination.path),
        "zero-byte file must not commit on FILE_META alone"
    )

    let emptyChunkResponse = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileChunk, transferId: transferId, offset: 0, length: 0),
        payload: empty,
        saveDirectory: directory,
        masterKey: master
    )
    let rawEmptyChunk = try requireUnwrap(emptyChunkResponse, "zero-length non-final chunk must be acknowledged")
    let (emptyChunkAck, _) = try decodeControl(rawEmptyChunk, masterKey: master, transferId: transferId)
    try requireEqual(emptyChunkAck.frameType, StreamFrameParser.typeAck, "zero-length non-final chunk response type")
    try requireEqual(emptyChunkAck.byteOffset, 0, "zero-length non-final ACK offset")
    try require(
        !FileManager.default.fileExists(atPath: destination.path),
        "zero-byte file must wait for an explicit final chunk"
    )

    let finalChunkResponse = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: 0,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: empty,
        saveDirectory: directory,
        masterKey: master
    )
    let rawFinalChunk = try requireUnwrap(finalChunkResponse, "empty final chunk must be acknowledged")
    let (finalChunkAck, _) = try decodeControl(rawFinalChunk, masterKey: master, transferId: transferId)
    try requireEqual(finalChunkAck.frameType, StreamFrameParser.typeAck, "zero-byte final chunk response type")
    try require(
        !FileManager.default.fileExists(atPath: destination.path),
        "zero-byte file must not commit on the final chunk alone"
    )

    let (finalAck, finalPayload) = try await sendEof(
        actor: actor,
        transferId: transferId,
        masterKey: master,
        saveDirectory: directory,
        size: 0,
        sha256: sha256Hex(empty)
    )
    try requireEqual(finalAck.frameType, StreamFrameParser.typeAckFinal, "zero-byte FILE_EOF response type")
    try requireEqual(finalPayload, Data([0x01]), "zero-byte file with exact size must commit successfully")
    try requireEqual(finalAck.byteOffset, 0, "zero-byte ACK_FINAL offset")
    try require(FileManager.default.fileExists(atPath: destination.path), "zero-byte destination must exist")
    try requireEqual(try Data(contentsOf: destination), empty, "zero-byte destination must be empty")
}

private func testZeroByteFileRejectsNonEmptyFinalChunk() async throws {
    let directory = try tempDirectory("zero-byte-oversized")
    defer { try? FileManager.default.removeItem(at: directory) }

    let master = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let actor = AirWireReceiverActor()
    let meta = try metaPayload(name: "zero-oversized.bin", size: 0)
    _ = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        payload: meta,
        saveDirectory: directory,
        masterKey: master
    )
    let response = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: 1,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: Data([0x01]),
        saveDirectory: directory,
        masterKey: master
    )

    let raw = try requireUnwrap(response, "receiver must answer a non-empty final chunk for a zero-byte file")
    let (ack, payload) = try decodeControl(raw, masterKey: master, transferId: transferId)
    try requireEqual(ack.frameType, StreamFrameParser.typeAckFinal, "zero-byte oversized response type")
    try requireEqual(payload, Data([0x00]), "zero-byte file must reject any non-empty final chunk")
    try require(
        !FileManager.default.fileExists(atPath: directory.appendingPathComponent("zero-oversized.bin").path),
        "non-empty final chunk must not commit a zero-byte destination"
    )
    let staging = directory.appendingPathComponent(".airpaste_staging_\(transferId.uuidString)")
    try require(
        !FileManager.default.fileExists(atPath: staging.path),
        "zero-byte size violation must remove staging"
    )
}

private func testHashMismatchResetsReceiverSession() async throws {
    let directory = try tempDirectory("hash-mismatch")
    defer { try? FileManager.default.removeItem(at: directory) }

    let master = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let data = Data(repeating: 0x44, count: 10)
    let actor = AirWireReceiverActor()

    let meta = try metaPayload(name: "bad-hash.bin", size: UInt64(data.count), sha256: sha256Hex(data))
    _ = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        payload: meta,
        saveDirectory: directory,
        masterKey: master
    )
    let chunkResponse = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: data.count,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: data,
        saveDirectory: directory,
        masterKey: master
    )
    let chunkRaw = try requireUnwrap(chunkResponse, "final chunk before EOF must be acknowledged")
    let (chunkAck, _) = try decodeControl(chunkRaw, masterKey: master, transferId: transferId)
    try requireEqual(chunkAck.frameType, StreamFrameParser.typeAck, "data chunk before EOF response type")

    // Deliberately wrong FILE_EOF digest: receiver must not commit the file.
    let wrongEof = try eofPayload(size: UInt64(data.count), sha256: String(repeating: "0", count: 64))
    let (mismatchAck, mismatchPayload) = try await sendEof(
        actor: actor,
        transferId: transferId,
        masterKey: master,
        saveDirectory: directory,
        payload: wrongEof
    )
    try requireEqual(mismatchAck.frameType, StreamFrameParser.typeAckFinal, "hash mismatch response type")
    try requireEqual(mismatchPayload, Data([0x00]), "hash mismatch must not report success")
    try require(
        !FileManager.default.fileExists(atPath: directory.appendingPathComponent("bad-hash.bin").path),
        "hash mismatch must not commit the file"
    )
    let stagingAfterMismatch = directory.appendingPathComponent(".airpaste_staging_\(transferId.uuidString)")
    try require(
        !FileManager.default.fileExists(atPath: stagingAfterMismatch.path),
        "hash mismatch must close the handle, remove staging and drop active state"
    )

    // The terminal failure must close the handle, remove staging and drop the
    // active state. A retry after that is a fresh-session request, so the
    // receiver answers NACK from byte 0 instead of writing to a closed handle.
    let retry = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: data.count,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: data,
        saveDirectory: directory,
        masterKey: master
    )
    let raw = try requireUnwrap(retry, "retry after hash mismatch must be answered")
    let (nack, _) = try decodeControl(raw, masterKey: master, transferId: transferId)
    try requireEqual(nack.frameType, StreamFrameParser.typeNackResume, "retry response type")
    try requireEqual(
        nack.byteOffset,
        0,
        "after a hash failure the receiver must discard/close the stale session and request a restart from byte 0"
    )

    // A later retry with correct metadata must start from a brand-new session.
    let goodMeta = try metaPayload(name: "bad-hash.bin", size: UInt64(data.count), sha256: sha256Hex(data))
    let metaResponse = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: goodMeta.count),
        payload: goodMeta,
        saveDirectory: directory,
        masterKey: master
    )
    _ = try requireUnwrap(metaResponse, "retry FILE_META after hash mismatch must be accepted")

    _ = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: data.count,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: data,
        saveDirectory: directory,
        masterKey: master
    )
    let (freshAck, freshPayload) = try await sendEof(
        actor: actor,
        transferId: transferId,
        masterKey: master,
        saveDirectory: directory,
        size: UInt64(data.count),
        sha256: sha256Hex(data)
    )
    try requireEqual(freshAck.frameType, StreamFrameParser.typeAckFinal, "fresh retry response type")
    try requireEqual(freshPayload, Data([0x01]), "fresh retry after mismatch must commit successfully")
    try requireEqual(freshAck.byteOffset, UInt64(data.count), "fresh retry ACK_FINAL offset")
    let committed = directory.appendingPathComponent("bad-hash.bin")
    try require(FileManager.default.fileExists(atPath: committed.path), "fresh retry must commit the file")
    try requireEqual(try Data(contentsOf: committed), data, "fresh retry must write the complete payload")
}

private func testHashMismatchRemovesStaging() async throws {
    let directory = try tempDirectory("hash-staging")
    defer { try? FileManager.default.removeItem(at: directory) }

    let master = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let data = Data(repeating: 0x66, count: 10)
    let actor = AirWireReceiverActor()
    let meta = try metaPayload(
        name: "bad-hash-staging.bin",
        size: UInt64(data.count),
        sha256: sha256Hex(data)
    )
    _ = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        payload: meta,
        saveDirectory: directory,
        masterKey: master
    )
    _ = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: data.count,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: data,
        saveDirectory: directory,
        masterKey: master
    )
    let wrongEof = try eofPayload(
        size: UInt64(data.count),
        sha256: String(repeating: "0", count: 64)
    )
    let (ack, payload) = try await sendEof(
        actor: actor,
        transferId: transferId,
        masterKey: master,
        saveDirectory: directory,
        payload: wrongEof
    )
    try requireEqual(ack.frameType, StreamFrameParser.typeAckFinal, "wrong digest response type")
    try requireEqual(payload, Data([0x00]), "wrong digest must report terminal failure")

    let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    let stagingEntries = entries.filter { $0.lastPathComponent.hasPrefix(".airpaste_staging_") }
    try require(
        stagingEntries.isEmpty,
        "SHA-256 mismatch must close the handle, remove staging and drop active state; found \(stagingEntries.map(\.lastPathComponent))"
    )
    try require(
        !FileManager.default.fileExists(atPath: directory.appendingPathComponent("bad-hash-staging.bin").path),
        "SHA-256 mismatch must not commit a destination file"
    )
}

private func testTerminalCommitFailureResetsReceiverSession() async throws {
    let directory = try tempDirectory("commit-failure")
    defer { try? FileManager.default.removeItem(at: directory) }

    let master = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let data = Data(repeating: 0x77, count: 10)
    let actor = AirWireReceiverActor()
    let staging = directory.appendingPathComponent(".airpaste_staging_\(transferId.uuidString)")

    let meta = try metaPayload(name: "commit-failure.bin", size: UInt64(data.count), sha256: sha256Hex(data))
    _ = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        payload: meta,
        saveDirectory: directory,
        masterKey: master
    )

    _ = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: data.count,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: data,
        saveDirectory: directory,
        masterKey: master
    )

    // Simulate a terminal commit failure: staging disappears before the EOF
    // commit rename. FILE_EOF verification still passes, but the atomic rename
    // fails, so no destination file may appear.
    try FileManager.default.removeItem(at: staging)

    let (ack, payload) = try await sendEof(
        actor: actor,
        transferId: transferId,
        masterKey: master,
        saveDirectory: directory,
        size: UInt64(data.count),
        sha256: sha256Hex(data)
    )
    try requireEqual(ack.frameType, StreamFrameParser.typeAckFinal, "commit failure response type")
    try requireEqual(payload, Data([0x00]), "commit failure must not report success")
    try require(
        !FileManager.default.fileExists(atPath: directory.appendingPathComponent("commit-failure.bin").path),
        "commit failure must not create a destination file"
    )

    let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    let stagingEntries = entries.filter { $0.lastPathComponent.hasPrefix(".airpaste_staging_") }
    try require(
        stagingEntries.isEmpty,
        "terminal commit failure must remove staging; found \(stagingEntries.map(\.lastPathComponent))"
    )

    let retry = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: data.count,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: data,
        saveDirectory: directory,
        masterKey: master
    )
    let retryRaw = try requireUnwrap(retry, "retry after commit failure must be answered")
    let (nack, _) = try decodeControl(retryRaw, masterKey: master, transferId: transferId)
    try requireEqual(nack.frameType, StreamFrameParser.typeNackResume, "retry after commit failure response type")
    try requireEqual(
        nack.byteOffset,
        0,
        "retry after a terminal commit failure must start from byte 0, not a closed handle"
    )
}

private func testQuotedAndCyrillicNamesRoundTrip() async throws {
    let names = [
        "a\"b.m4a",
        "Кириллица — файл.m4a",
    ]

    for name in names {
        let directory = try tempDirectory("safe-name")
        defer { try? FileManager.default.removeItem(at: directory) }

        let master = SymmetricKey(size: .bits256)
        let transferId = UUID()
        let data = Data("name-round-trip".utf8)
        let actor = AirWireReceiverActor()
        let meta = try metaPayload(name: name, size: UInt64(data.count), sha256: sha256Hex(data))

        _ = await actor.processIncomingFrame(
            header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
            payload: meta,
            saveDirectory: directory,
            masterKey: master
        )
        _ = await actor.processIncomingFrame(
            header: header(
                type: StreamFrameParser.typeFileChunk,
                transferId: transferId,
                offset: 0,
                length: data.count,
                flags: StreamFrameParser.flagFinalChunk
            ),
            payload: data,
            saveDirectory: directory,
            masterKey: master
        )
        _ = try await sendEof(
            actor: actor,
            transferId: transferId,
            masterKey: master,
            saveDirectory: directory,
            size: UInt64(data.count),
            sha256: sha256Hex(data)
        )

        let saved = directory.appendingPathComponent(name)
        try require(
            FileManager.default.fileExists(atPath: saved.path),
            "real JSON metadata must round-trip name \(name.debugDescription) without corruption"
        )
        try requireEqual(
            try Data(contentsOf: saved),
            data,
            "name \(name.debugDescription) must preserve file bytes"
        )
    }
}

private func testLongFilenameIsCapped() async throws {
    let directory = try tempDirectory("long-name")
    defer { try? FileManager.default.removeItem(at: directory) }

    let name = String(repeating: "a", count: 300) + ".m4a"
    let master = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let data = Data("long-name".utf8)
    let actor = AirWireReceiverActor()
    let meta = try metaPayload(name: name, size: UInt64(data.count), sha256: sha256Hex(data))

    let metaResponse = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        payload: meta,
        saveDirectory: directory,
        masterKey: master
    )
    try require(
        metaResponse != nil,
        "a 300-character name must be sanitized and capped, not rejected or passed to the filesystem"
    )

    _ = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: data.count,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: data,
        saveDirectory: directory,
        masterKey: master
    )
    _ = try await sendEof(
        actor: actor,
        transferId: transferId,
        masterKey: master,
        saveDirectory: directory,
        size: UInt64(data.count),
        sha256: sha256Hex(data)
    )

    let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .filter { !$0.lastPathComponent.hasPrefix(".airpaste_staging_") }
    guard let saved = files.first else {
        throw AuditFailure(message: "300-character filename produced no committed file; contract requires a <=255-byte sanitized name")
    }
    try require(
        saved.lastPathComponent.utf8.count <= 255,
        "sanitized filename must be <=255 UTF-8 bytes, got \(saved.lastPathComponent.utf8.count)"
    )
    try requireEqual(saved.pathExtension, "m4a", "length cap must preserve the extension when possible")
}

private func testSanitizedPathTraversal() async throws {
    let directory = try tempDirectory("traversal")
    defer { try? FileManager.default.removeItem(at: directory) }

    let master = SymmetricKey(size: .bits256)
    let transferId = UUID()
    let data = Data("safe".utf8)
    let actor = AirWireReceiverActor()
    let meta = try metaPayload(name: "../../evil.txt", size: UInt64(data.count), sha256: sha256Hex(data))
    _ = await actor.processIncomingFrame(
        header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
        payload: meta,
        saveDirectory: directory,
        masterKey: master
    )
    _ = await actor.processIncomingFrame(
        header: header(
            type: StreamFrameParser.typeFileChunk,
            transferId: transferId,
            offset: 0,
            length: data.count,
            flags: StreamFrameParser.flagFinalChunk
        ),
        payload: data,
        saveDirectory: directory,
        masterKey: master
    )
    _ = try await sendEof(
        actor: actor,
        transferId: transferId,
        masterKey: master,
        saveDirectory: directory,
        size: UInt64(data.count),
        sha256: sha256Hex(data)
    )

    let escaped = directory.deletingLastPathComponent().appendingPathComponent("evil.txt")
    try require(!FileManager.default.fileExists(atPath: escaped.path), "path traversal must not escape saveDirectory")
    try require(
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("evil.txt").path),
        "basename 'evil.txt' must be saved inside saveDirectory"
    )
}

private func testSafeFilenameContractVectors() throws {
    let transferId = UUID(uuidString: "00112233-4455-6677-8899-aabbccddeeff")!
    let fallback = "airpaste_file_\(transferId.uuidString.prefix(8))"

    func sanitize(_ raw: String) -> String {
        SafeFilename.sanitize(raw, transferId: transferId)
    }

    let cases: [(input: String, expected: String, label: String)] = [
        ("../../evil.txt", "evil.txt", "relative traversal keeps basename"),
        ("a/b/c.txt", "c.txt", "nested relative path keeps basename"),
        ("..\\..\\evil.txt", "evil.txt", "backslash traversal keeps basename"),
        ("/", fallback, "root slash uses stable fallback"),
        ("\\", fallback, "root backslash uses stable fallback"),
        (".", fallback, "dot uses stable fallback"),
        ("..", fallback, "dot-dot uses stable fallback"),
        ("", fallback, "empty name uses stable fallback"),
        ("   ", fallback, "whitespace-only name uses stable fallback"),
        ("/etc/passwd", fallback, "Unix absolute path is rejected"),
        ("//server/share/file.txt", fallback, "UNC-style absolute path is rejected"),
        ("\\\\server\\share\\file.txt", fallback, "Windows UNC path is rejected"),
        ("C:\\Windows\\evil.txt", fallback, "Windows absolute path is rejected"),
        ("C:evil.txt", fallback, "Windows drive-relative path is rejected"),
        ("evil\u{0000}.txt", fallback, "NUL is rejected"),
        ("evil\u{0001}.txt", fallback, "ASCII SOH control char is rejected"),
        ("evil\u{001F}.txt", fallback, "ASCII unit separator is rejected"),
        ("evil\u{007F}.txt", fallback, "DEL control char is rejected"),
        ("CON", fallback, "CON device name is rejected"),
        ("con", fallback, "device name is case-insensitive"),
        ("PRN", fallback, "PRN device name is rejected"),
        ("AUX", fallback, "AUX device name is rejected"),
        ("NUL", fallback, "NUL device name is rejected"),
        ("NUL.txt", fallback, "device name with extension is rejected"),
        ("COM1", fallback, "COM1 device name is rejected"),
        ("COM9", fallback, "COM9 device name is rejected"),
        ("LPT1", fallback, "LPT1 device name is rejected"),
        ("LPT9", fallback, "LPT9 device name is rejected"),
        ("COM10", "COM10", "COM10 is not a reserved device name"),
        ("LPT10", "LPT10", "LPT10 is not a reserved device name"),
        ("CONSOLE.txt", "CONSOLE.txt", "device-prefixed ordinary name stays valid"),
        ("a\"b.m4a", "a\"b.m4a", "quoted JSON name stays valid"),
        ("Кириллица — файл.m4a", "Кириллица — файл.m4a", "Cyrillic and spaces stay valid"),
        ("  spaced name.txt  ", "spaced name.txt", "surrounding whitespace is stripped"),
        ("e\u{0301}.txt", "é.txt", "decomposed Unicode is normalized to NFC"),
        ("\u{212B}.txt", "Å.txt", "canonical-equivalent Unicode is normalized to NFC"),
    ]

    for testCase in cases {
        try requireEqual(sanitize(testCase.input), testCase.expected, testCase.label)
    }

    for invalid in ["/", ".", "..", "NUL", "evil\u{0000}.txt", "/etc/passwd"] {
        try requireEqual(
            sanitize(invalid),
            fallback,
            "invalid input \(invalid.debugDescription) must return the stable fallback"
        )
    }

    let longName = String(repeating: "a", count: 300) + ".m4a"
    let capped = sanitize(longName)
    try require(capped.utf8.count <= 255, "300-character name must be capped at 255 UTF-8 bytes")
    try requireEqual(URL(fileURLWithPath: capped).pathExtension, "m4a", "length cap must preserve the extension")

    let longCyrillic = String(repeating: "ж", count: 200) + ".m4a"
    let cappedCyrillic = sanitize(longCyrillic)
    try require(cappedCyrillic.utf8.count <= 255, "multibyte name must be capped at 255 UTF-8 bytes")
    try requireEqual(URL(fileURLWithPath: cappedCyrillic).pathExtension, "m4a", "multibyte cap must preserve the extension")

    for valid in cases.map({ sanitize($0.input) }) {
        try require(
            !valid.contains("/") && !valid.contains("\\"),
            "sanitized names must never contain a path separator: \(valid.debugDescription)"
        )
    }

    let saveDirectory = URL(fileURLWithPath: "/tmp/airpaste-safe-name-test", isDirectory: true)
    for safe in cases.map({ sanitize($0.input) }) {
        guard let destination = SafeFilename.destination(for: safe, in: saveDirectory) else {
            throw AuditFailure(message: "containment check failed for sanitized name \(safe.debugDescription)")
        }
        try requireEqual(
            destination.deletingLastPathComponent().standardizedFileURL,
            saveDirectory.standardizedFileURL,
            "sanitized name \(safe.debugDescription) must stay directly inside saveDirectory"
        )
    }

    for unsafe in ["../evil.txt", "..", ".", "/", "sub/file.txt"] {
        try require(
            SafeFilename.destination(for: unsafe, in: saveDirectory) == nil,
            "containment check must reject unsafe destination component \(unsafe.debugDescription)"
        )
    }
}

private func testSafeFilenameMetadataIntegration() async throws {
    let cases: [(rawName: String, expectedName: String?, label: String)] = [
        ("/etc/passwd", nil, "absolute metadata path falls back inside saveDirectory"),
        ("NUL.txt", nil, "device metadata name falls back inside saveDirectory"),
        ("evil\u{0001}.txt", nil, "control-char metadata name falls back inside saveDirectory"),
        ("..\\..\\evil.txt", "evil.txt", "backslash traversal metadata keeps basename"),
        ("e\u{0301}.txt", "é.txt", "decomposed metadata name is saved as NFC"),
    ]

    for testCase in cases {
        let directory = try tempDirectory("safe-name-vector")
        defer { try? FileManager.default.removeItem(at: directory) }

        let master = SymmetricKey(size: .bits256)
        let transferId = UUID()
        let data = Data("safe-name-vector".utf8)
        let actor = AirWireReceiverActor()
        let meta = try metaPayload(name: testCase.rawName, size: UInt64(data.count), sha256: sha256Hex(data))

        _ = await actor.processIncomingFrame(
            header: header(type: StreamFrameParser.typeFileMeta, transferId: transferId, offset: 0, length: meta.count),
            payload: meta,
            saveDirectory: directory,
            masterKey: master
        )
        _ = await actor.processIncomingFrame(
            header: header(
                type: StreamFrameParser.typeFileChunk,
                transferId: transferId,
                offset: 0,
                length: data.count,
                flags: StreamFrameParser.flagFinalChunk
            ),
            payload: data,
            saveDirectory: directory,
            masterKey: master
        )
        _ = try await sendEof(
            actor: actor,
            transferId: transferId,
            masterKey: master,
            saveDirectory: directory,
            size: UInt64(data.count),
            sha256: sha256Hex(data)
        )

        let expected = testCase.expectedName
            ?? SafeFilename.fallback(for: transferId)
        let entries = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ).filter { !$0.lastPathComponent.hasPrefix(".airpaste_staging_") }

        try requireEqual(entries.count, 1, "\(testCase.label): exactly one file must be committed, got \(entries.map(\.lastPathComponent))")
        let saved = entries[0]
        try requireEqual(
            saved.lastPathComponent.precomposedStringWithCanonicalMapping,
            expected.precomposedStringWithCanonicalMapping,
            "\(testCase.label): committed filename"
        )
        try requireEqual(try Data(contentsOf: saved), data, "\(testCase.label): committed bytes")
        try requireEqual(
            saved.deletingLastPathComponent().standardizedFileURL,
            directory.standardizedFileURL,
            "\(testCase.label): committed file must stay inside saveDirectory"
        )

        if testCase.expectedName == nil {
            // The fallback must be stable and derived from the transfer id.
            try requireEqual(
                saved.lastPathComponent,
                SafeFilename.fallback(for: transferId),
                "\(testCase.label): stable fallback name"
            )
        }
    }
}

private func requireUnwrap<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else { throw AuditFailure(message: message) }
    return value
}

@main
struct AuditHarness {
    static func main() async {
        let report = Report()

        func run(_ name: String, _ body: () async throws -> Void) async {
            do {
                try await body()
                report.record(name, error: nil)
            } catch {
                report.record(name, error: error)
            }
        }

        await run("AirWire HKDF cross-platform golden vector") {
            try testHkdfGoldenVector()
        }
        await run("AirWire parser boundaries and TCP fragmentation") {
            try testParserBoundariesAndFragmentation()
        }
        await run("ACK_FINAL confirms the final byte offset") {
            try await testFinalAckCoversWholeFile()
        }
        await run("FILE_EOF verifies the digest before commit") {
            try await testFileEofVerifiesDigestBeforeCommit()
        }
        await run("FILE_EOF canonical JSON validation") {
            try testFileEofCanonicalPayloadValidation()
        }
        await run("Missing FILE_EOF never verifies or commits") {
            try await testMissingEofDoesNotCommitOrVerify()
        }
        await run("Malformed FILE_EOF fails without commit") {
            try await testMalformedEofFailsWithoutCommit()
        }
        await run("Wrong FILE_EOF digest fails without commit") {
            try await testWrongEofDigestFailsWithoutCommit()
        }
        await run("Existing file is not overwritten") {
            try await testExistingFileIsNotOverwritten()
        }
        await run("Collision-safe suffix naming") {
            try await testCollisionUsesSuffixName()
        }
        await run("Existing collision returns the actual final URL") {
            try await testCollisionExistingFilePreservedWithActualFinalURL()
        }
        await run("Sequential identical filenames get incrementing suffixes") {
            try await testCollisionSequentialIdenticalNames()
        }
        await run("Concurrent identical filenames commit without overwriting") {
            try await testCollisionConcurrentIdenticalNames()
        }
        await run("Collision destination is selected at commit time") {
            try await testCollisionDestinationChosenAtCommitTime()
        }
        await run("Root filename cannot delete save directory") {
            try await testRootFilenameCannotDeleteSaveDirectory()
        }
        await run("Dot filename is rejected or uses stable fallback") {
            try await testDotFilenameCannotDeleteSaveDirectory()
        }
        await run("Dot-dot filename is rejected or uses stable fallback") {
            try await testDotDotFilenameCannotDeleteParent()
        }
        await run("Truncated final chunk is rejected") {
            try await testTruncatedFinalChunkIsRejected()
        }
        await run("Oversized final chunk is rejected") {
            try await testOversizedFinalChunkIsRejected()
        }
        await run("Exact-size multi-chunk file commits") {
            try await testExactSizeMultiChunkCommits()
        }
        await run("Zero-byte file commits on explicit empty final chunk") {
            try await testZeroByteFileCommitsOnEmptyFinalChunk()
        }
        await run("Zero-byte file rejects non-empty final chunk") {
            try await testZeroByteFileRejectsNonEmptyFinalChunk()
        }
        await run("Hash mismatch resets the receiver session") {
            try await testHashMismatchResetsReceiverSession()
        }
        await run("Hash mismatch removes staging and active state") {
            try await testHashMismatchRemovesStaging()
        }
        await run("Terminal commit failure resets the receiver session") {
            try await testTerminalCommitFailureResetsReceiverSession()
        }
        await run("Quoted and Cyrillic filenames round-trip") {
            try await testQuotedAndCyrillicNamesRoundTrip()
        }
        await run("Long filenames are capped at 255 UTF-8 bytes") {
            try await testLongFilenameIsCapped()
        }
        await run("Path traversal basename sanitization") {
            try await testSanitizedPathTraversal()
        }
        await run("Safe filename contract vectors") {
            try testSafeFilenameContractVectors()
        }
        await run("Safe filename metadata integration") {
            try await testSafeFilenameMetadataIntegration()
        }

        print("\nSwift audit summary: \(report.passed) passed, \(report.failed) failed")
        if report.failed > 0 {
            exit(1)
        }
    }
}
