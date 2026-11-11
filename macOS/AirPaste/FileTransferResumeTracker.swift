//
//  FileTransferResumeTracker.swift
//  AirPaste
//
//  Created for AirWire v3 transport core.
//

import Foundation
import CryptoKit
import OSLog

/// Актор сборки файлов с защитой от рассинхронизации SHA-256 и поддержкой докачки по ByteOffset.
public actor FileTransferResumeTracker {
    public static let shared = FileTransferResumeTracker()

    private let logger = Logger(subsystem: "com.gp.AirPaste", category: "ResumeTracker")

    public struct TransferState {
        public let transferId: UUID
        public let fileName: String
        public let totalSize: UInt64
        public let expectedSha256: String?
        public let stagingURL: URL
        public let destinationURL: URL
        public let fileHandle: FileHandle
        public var contiguousBytesWritten: UInt64
        public var streamingHasher: SHA256
        public var lastActivity: Date
    }

    public enum WriteResult: Sendable {
        case writtenNeedMore(ackByteOffset: UInt64)
        case missingSessionOrGap(expectedByteOffset: UInt64)
        case completed(success: Bool, finalURL: URL?, fileName: String)
    }

    private var activeStates: [UUID: TransferState] = [:]
    private var completedTransfers: [UUID: Bool] = [:]

    private init() {
        // Watchdog Reaper: каждые 60 секунд очищает сессии, неактивные более 10 минут
        Task.detached(priority: .background) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)
                await self?.reapStaleSessions()
            }
        }
    }

    /// Регистрирует сессию входящего файла при получении кадра TYPE_FILE_META (0x05).
    @discardableResult
    public func registerTransfer(
        header: AirWireHeader,
        metaPayload: Data,
        saveDirectory: URL
    ) throws -> (fileName: String, totalSize: UInt64) {
        let transferId = header.transferId

        // Парсинг JSON метаданных: {"name":"...", "size":12345, "sha256":"..."}
        var fileName = "airpaste_file_\(transferId.uuidString.prefix(8))"
        var totalSize: UInt64 = 0
        var expectedHash: String? = nil

        if let json = try? JSONSerialization.jsonObject(with: metaPayload) as? [String: Any] {
            if let name = json["name"] as? String, !name.isEmpty {
                // Санитизация имени файла от Path Traversal
                fileName = URL(fileURLWithPath: name).lastPathComponent
            }
            if let size = json["size"] as? UInt64 {
                totalSize = size
            } else if let sizeNum = json["size"] as? NSNumber {
                totalSize = sizeNum.uint64Value
            }
            expectedHash = json["sha256"] as? String
        }

        if completedTransfers[transferId] == true {
            return (fileName, totalSize)
        }
        if let existing = activeStates[transferId] {
            return (existing.fileName, existing.totalSize)
        }

        // Создаем временный файл .airpaste_staging
        try FileManager.default.createDirectory(at: saveDirectory, withIntermediateDirectories: true)
        let stagingURL = saveDirectory.appendingPathComponent(".airpaste_staging_\(transferId.uuidString)")

        if !FileManager.default.fileExists(atPath: stagingURL.path) {
            FileManager.default.createFile(atPath: stagingURL.path, contents: nil)
        }

        let handle = try FileHandle(forWritingTo: stagingURL)
        let destinationURL = saveDirectory.appendingPathComponent(fileName)

        activeStates[transferId] = TransferState(
            transferId: transferId,
            fileName: fileName,
            totalSize: totalSize,
            expectedSha256: expectedHash,
            stagingURL: stagingURL,
            destinationURL: destinationURL,
            fileHandle: handle,
            contiguousBytesWritten: 0,
            streamingHasher: SHA256(),
            lastActivity: Date()
        )

        logger.info("Registered file transfer session: \(fileName) (\(totalSize) bytes, id: \(transferId))")
        return (fileName, totalSize)
    }

    /// Записывает чанк 64 КБ на диск и обновляет потоковый хэш со срезом перехлеста (dropFirst).
    public func writeChunkAndCheckProgress(
        header: AirWireHeader,
        decryptedChunk: Data
    ) -> WriteResult {
        let transferId = header.transferId

        if completedTransfers[transferId] == true {
            return .completed(success: true, finalURL: nil, fileName: "")
        }

        guard var state = activeStates[transferId] else {
            // Сессия не зарегистрирована: просим отправителя начать с 0
            logger.warning("No active session for \(transferId), requesting resync from 0")
            return .missingSessionOrGap(expectedByteOffset: 0)
        }

        state.lastActivity = Date()

        // Проверка на пропуск чанков (gap):
        // Если пришло смещение больше, чем мы непрерывно записали, запрашиваем перемотку
        if header.byteOffset > state.contiguousBytesWritten {
            logger.warning("Gap detected for \(state.fileName): got \(header.byteOffset), expected \(state.contiguousBytesWritten)")
            return .missingSessionOrGap(expectedByteOffset: state.contiguousBytesWritten)
        }

        do {
            try state.fileHandle.seek(toOffset: header.byteOffset)
            try state.fileHandle.write(contentsOf: decryptedChunk)
        } catch {
            logger.error("Disk write error for \(state.fileName) at \(header.byteOffset): \(error.localizedDescription)")
            return .missingSessionOrGap(expectedByteOffset: state.contiguousBytesWritten)
        }

        // Защита SHA-256 от перекрывающихся байтов при докачке (Overlap Protection):
        // Скармливаем в хэшер только те байты, которые превышают уже непрерывно записанный предел
        let chunkEndOffset = header.byteOffset + UInt64(decryptedChunk.count)
        if chunkEndOffset > state.contiguousBytesWritten {
            let overlap = state.contiguousBytesWritten > header.byteOffset
                ? Int(state.contiguousBytesWritten - header.byteOffset)
                : 0

            let freshBytes = decryptedChunk.dropFirst(overlap)
            if !freshBytes.isEmpty {
                state.streamingHasher.update(data: freshBytes)
                state.contiguousBytesWritten += UInt64(freshBytes.count)
            }
        }

        activeStates[transferId] = state

        // Проверка завершения: получен флаг FLAG_FINAL_CHUNK или достигнут ожидаемый размер
        let isFinal = header.isFinalChunk || (state.totalSize > 0 && state.contiguousBytesWritten >= state.totalSize)
        if isFinal {
            return finalizeTransfer(state: state)
        }

        return .writtenNeedMore(ackByteOffset: state.contiguousBytesWritten)
    }

    /// Завершает передачу, проверяет SHA-256 и атомарно перемещает файл.
    private func finalizeTransfer(state: TransferState) -> WriteResult {
        try? state.fileHandle.close()

        let computedHashHex = state.streamingHasher.finalize().map { String(format: "%02x", $0) }.joined()

        if let expected = state.expectedSha256, !expected.isEmpty {
            if computedHashHex.lowercased() != expected.lowercased() {
                logger.error("SHA-256 mismatch for \(state.fileName): expected \(expected), computed \(computedHashHex)")
                return .completed(success: false, finalURL: nil, fileName: state.fileName)
            }
        }

        // Атомарное перемещение из .airpaste_staging в целевой файл
        let destURL = state.destinationURL
        do {
            if FileManager.default.fileExists(atPath: destURL.path) {
                try FileManager.default.removeItem(at: destURL)
            }
            try FileManager.default.moveItem(at: state.stagingURL, to: destURL)
        } catch {
            logger.error("Failed to rename staging file to \(destURL.path): \(error.localizedDescription)")
            return .completed(success: false, finalURL: nil, fileName: state.fileName)
        }

        activeStates.removeValue(forKey: state.transferId)
        completedTransfers[state.transferId] = true
        logger.info("Transfer verified and finalized: \(destURL.path) (SHA-256: \(computedHashHex))")

        return .completed(success: true, finalURL: destURL, fileName: state.fileName)
    }

    /// Формирует контрольный кадр TYPE_NACK_RESUME (0xFF) со смещением докачки.
    public func buildNackResumeFrame(
        for transferId: UUID,
        expectedByteOffset: UInt64,
        using symmetricKey: SymmetricKey
    ) -> Data? {
        var offsetBe = expectedByteOffset.bigEndian
        let payload = Data(bytes: &offsetBe, count: MemoryLayout<UInt64>.size)

        return StreamFrameParser.buildControlFrame(
            frameType: StreamFrameParser.typeNackResume,
            transferId: transferId,
            byteOffset: expectedByteOffset,
            payload: payload,
            using: symmetricKey
        )
    }

    public func cancelTransfer(transferId: UUID) {
        guard let state = activeStates.removeValue(forKey: transferId) else { return }
        try? state.fileHandle.close()
        try? FileManager.default.removeItem(at: state.stagingURL)
        logger.warning("Cancelled and purged transfer: \(transferId)")
    }

    private func reapStaleSessions() {
        let now = Date()
        for (id, state) in activeStates {
            if now.timeIntervalSince(state.lastActivity) > 600 { // 10 минут
                logger.warning("Reaping stale transfer session: \(id)")
                try? state.fileHandle.close()
                try? FileManager.default.removeItem(at: state.stagingURL)
                activeStates.removeValue(forKey: id)
            }
        }
    }
}
