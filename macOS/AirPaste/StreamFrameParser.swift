//
//  StreamFrameParser.swift
//  AirPaste
//
//  Created for AirWire v3 transport core.
//

import Foundation
import CryptoKit

/// Деривация уникального сессионного подключа через HKDF-SHA256 (RFC 5869).
public enum AirWireHkdf {
    /// Выводит 256-битный (32 байта) сессионный ключ для конкретной передачи.
    /// PRK = HMAC-SHA256(salt = transferId, IKM = masterKey)
    /// OKM = HMAC-SHA256(PRK, info = "airwire-v3-transfer" || 0x01)
    public static func deriveSessionKey(masterKey: SymmetricKey, transferId: UUID) -> SymmetricKey {
        var salt = Data(capacity: 16)
        withUnsafeBytes(of: transferId.uuid) { salt.append(contentsOf: $0) }
        let info = Data("airwire-v3-transfer".utf8)

        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterKey,
            salt: salt,
            info: info,
            outputByteCount: 32
        )
    }
}

/// 30-байтный фиксированный заголовок кадра AirWire v3.
public struct AirWireHeader: Sendable, Equatable {
    public let version: UInt8
    public let flags: UInt8
    public let frameType: UInt8
    public let transferId: UUID
    public let byteOffset: UInt64
    public let plaintextLength: UInt32

    public var isUrgent: Bool { (flags & 0x01) != 0 }
    public var isFinalChunk: Bool { (flags & 0x02) != 0 }

    public var totalFrameLength: Int {
        StreamFrameParser.headerSize + StreamFrameParser.gcmOverhead + Int(plaintextLength)
    }

    public init(
        version: UInt8 = 3,
        flags: UInt8 = 0,
        frameType: UInt8,
        transferId: UUID,
        byteOffset: UInt64,
        plaintextLength: UInt32
    ) {
        self.version = version
        self.flags = flags
        self.frameType = frameType
        self.transferId = transferId
        self.byteOffset = byteOffset
        self.plaintextLength = plaintextLength
    }
}

/// Потоковый конечный автомат (FSM) и кодек кадров AirWire v3 на macOS.
public final class StreamFrameParser: @unchecked Sendable {

    private enum State {
        case waitingHeader
        case waitingPayload(AirWireHeader)
    }

    public static let headerSize = 30
    public static let gcmIvSize = 12
    public static let gcmTagSize = 16
    public static let gcmOverhead = gcmIvSize + gcmTagSize // 28 байт
    public static let maxChunkSize: UInt32 = 64 * 1024 // 65 536 байт

    // Флаги кадра
    public static let flagUrgent: UInt8 = 0x01
    public static let flagFinalChunk: UInt8 = 0x02

    // Типы кадров AirWire v3
    public static let typePairHandshake: UInt8 = 0x01
    public static let typeClipboardText: UInt8 = 0x02
    public static let typeMediaImage: UInt8 = 0x03
    public static let typeMediaScreenshot: UInt8 = 0x04
    public static let typeFileMeta: UInt8 = 0x05
    public static let typeFileChunk: UInt8 = 0x06
    public static let typeAckFinal: UInt8 = 0xFD
    public static let typeAck: UInt8 = 0xFE
    public static let typeNackResume: UInt8 = 0xFF

    private var state: State = .waitingHeader
    private var accumulator = Data()
    private let lock = NSLock()

    public init() {}

    /// Сбрасывает состояние аккумулятора при разрыве или сбоях потока.
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        accumulator.removeAll(keepingCapacity: true)
        state = .waitingHeader
    }

    /// Скармливает входящие фрагменты байтов TCP/QUIC сокета конечному автомату.
    public func feed(
        _ incomingBytes: Data,
        onFrameParsed: (AirWireHeader, Data) -> Void,
        onError: (Error) -> Void
    ) {
        lock.lock()
        accumulator.append(incomingBytes)

        while true {
            switch state {
            case .waitingHeader:
                guard accumulator.count >= Self.headerSize else {
                    lock.unlock()
                    return
                }

                let headerBytes = Data(accumulator.prefix(Self.headerSize))
                do {
                    let header = try Self.parseHeader(headerBytes)
                    state = .waitingPayload(header)
                } catch {
                    accumulator.removeAll(keepingCapacity: true)
                    state = .waitingHeader
                    lock.unlock()
                    onError(error)
                    return
                }

            case .waitingPayload(let header):
                guard accumulator.count >= header.totalFrameLength else {
                    lock.unlock()
                    return
                }

                let frameData = Data(accumulator.prefix(header.totalFrameLength))
                accumulator.removeFirst(header.totalFrameLength)
                state = .waitingHeader

                // Разблокируем перед коллбэком для исключения дедлоков
                lock.unlock()
                onFrameParsed(header, frameData)
                lock.lock()
            }
        }
    }

    /// Парсит 30-байтный заголовок кадра.
    public static func parseHeader(_ bytes: Data) throws -> AirWireHeader {
        guard bytes.count >= headerSize else {
            throw NSError(
                domain: "AirWireCodec",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Header too short: \(bytes.count) < \(headerSize)"]
            )
        }

        let byte0 = bytes[0]
        let version = (byte0 >> 4) & 0x0F
        let flags = byte0 & 0x0F

        // Валидация версии (поддерживаем версию 3, а также legacy маркеры 0x22 / 0x23)
        guard version == 3 || byte0 == 0x22 || byte0 == 0x23 else {
            throw NSError(
                domain: "AirWireCodec",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Invalid protocol version: 0x\(String(byte0, radix: 16))"]
            )
        }

        let frameType = bytes[1]

        // UUID: 16 байт
        let uuidBytes = bytes.subdata(in: 2..<18)
        let transferId = uuidBytes.withUnsafeBytes { rawPtr in
            rawPtr.load(as: uuid_t.self)
        }
        let uuid = UUID(uuid: transferId)

        // ByteOffset: 8 байт UInt64 Big-Endian
        let offset = bytes.subdata(in: 18..<26).withUnsafeBytes { rawPtr in
            rawPtr.load(as: UInt64.self).bigEndian
        }

        // PlaintextLength: 4 байта UInt32 Big-Endian
        let plainLen = bytes.subdata(in: 26..<30).withUnsafeBytes { rawPtr in
            rawPtr.load(as: UInt32.self).bigEndian
        }

        guard plainLen <= maxChunkSize else {
            throw NSError(
                domain: "AirWireCodec",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Plaintext length \(plainLen) exceeds limit \(maxChunkSize)"]
            )
        }

        let normalizedFlags = (byte0 == 0x23) ? flagUrgent : flags
        return AirWireHeader(
            version: (version == 3) ? 3 : 3,
            flags: normalizedFlags,
            frameType: frameType,
            transferId: uuid,
            byteOffset: offset,
            plaintextLength: plainLen
        )
    }

    /// Шифрует и упаковывает кадр AirWire v3 с 30-байтным заголовком (AAD).
    public static func encodeFrame(
        sessionKey: SymmetricKey,
        frameType: UInt8,
        transferId: UUID,
        byteOffset: UInt64,
        payload: Data,
        flags: UInt8 = 0
    ) throws -> Data {
        guard payload.count <= Int(maxChunkSize) else {
            throw NSError(
                domain: "AirWireCodec",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Payload exceeds max chunk size"]
            )
        }

        // 1. Формируем 30-байтный заголовок
        var header = Data(capacity: headerSize)
        let byte0 = ((UInt8(3) & 0x0F) << 4) | (flags & 0x0F)
        header.append(byte0)
        header.append(frameType)

        withUnsafeBytes(of: transferId.uuid) { rawPtr in
            header.append(contentsOf: rawPtr)
        }

        var offsetBe = byteOffset.bigEndian
        withUnsafeBytes(of: &offsetBe) { header.append(contentsOf: $0) }

        var plainLenBe = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &plainLenBe) { header.append(contentsOf: $0) }

        // 2. Шифруем тело через AES-256-GCM с заголовком в качестве AAD
        let nonce = AES.GCM.Nonce()
        let sealedBox = try AES.GCM.seal(payload, using: sessionKey, nonce: nonce, authenticating: header)

        // 3. Собираем [30B Header][12B Nonce][Ciphertext][16B Tag]
        var fullFrame = Data(capacity: headerSize + gcmOverhead + payload.count)
        fullFrame.append(header)
        fullFrame.append(contentsOf: nonce)
        fullFrame.append(sealedBox.ciphertext)
        fullFrame.append(sealedBox.tag)

        return fullFrame
    }

    /// Декодирует одиночный кадр, валидируя целостность заголовка через AAD.
    public static func decodeSingleFrame(
        _ rawFrame: Data,
        using sessionKey: SymmetricKey
    ) throws -> (header: AirWireHeader, payload: Data) {
        guard rawFrame.count >= headerSize + gcmOverhead else {
            throw NSError(
                domain: "AirWireCodec",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Raw frame too short: \(rawFrame.count)"]
            )
        }

        let headerData = Data(rawFrame.prefix(headerSize))
        let header = try parseHeader(headerData)

        let expectedLength = header.totalFrameLength
        guard rawFrame.count == expectedLength else {
            throw NSError(
                domain: "AirWireCodec",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "Frame length mismatch: expected \(expectedLength), got \(rawFrame.count)"]
            )
        }

        let ivData = rawFrame.subdata(in: headerSize..<(headerSize + gcmIvSize))
        let nonce = try AES.GCM.Nonce(data: ivData)

        let ciphertextAndTag = rawFrame.suffix(from: headerSize + gcmIvSize)
        let tag = ciphertextAndTag.suffix(gcmTagSize)
        let ciphertext = ciphertextAndTag.dropLast(gcmTagSize)

        let sealedBox = try AES.GCM.SealedBox(nonce: nonce, ciphertext: Data(ciphertext), tag: Data(tag))
        let decrypted = try AES.GCM.open(sealedBox, using: sessionKey, authenticating: headerData)

        return (header, decrypted)
    }

    /// Вспомогательный метод сборки контрольных кадров (ACK, ACK_FINAL, NACK_RESUME).
    public static func buildControlFrame(
        frameType: UInt8,
        transferId: UUID,
        byteOffset: UInt64,
        payload: Data = Data(),
        using masterKey: SymmetricKey
    ) -> Data? {
        let sessionKey = AirWireHkdf.deriveSessionKey(masterKey: masterKey, transferId: transferId)
        return try? encodeFrame(
            sessionKey: sessionKey,
            frameType: frameType,
            transferId: transferId,
            byteOffset: byteOffset,
            payload: payload,
            flags: flagUrgent
        )
    }
}
