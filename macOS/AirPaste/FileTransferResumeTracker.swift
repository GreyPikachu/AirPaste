//
//  FileTransferResumeTracker.swift
//  AirPaste
//
//  Created for AirWire v3 transport core.
//

import Foundation
import CryptoKit
import OSLog
import Darwin

/// Общая реализация замороженного алгоритма безопасного имени файла AirWire.
/// Возвращает только basename внутри saveDirectory либо стабильный fallback.
public enum SafeFilename {
    public static let maxUTF8Bytes = 255

    private static let reservedDeviceNames: Set<String> = [
        "CON", "PRN", "AUX", "NUL",
        "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
    ]

    /// Стабильное имя для невалидных метаданных: airpaste_file_<transferId-prefix>.
    public static func fallback(for transferId: UUID) -> String {
        "airpaste_file_\(transferId.uuidString.prefix(8))"
    }

    /// Санитизирует имя из FILE_META. Невалидное имя заменяется стабильным fallback.
    public static func sanitize(_ rawName: String, transferId: UUID) -> String {
        let fallbackName = fallback(for: transferId)

        // NFC обязателен до любых сравнений и обрезки.
        let normalized = rawName.precomposedStringWithCanonicalMapping
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmed.isEmpty, trimmed != ".", trimmed != ".." else {
            return fallbackName
        }
        guard !containsForbiddenScalar(trimmed), !isAbsolutePath(trimmed) else {
            return fallbackName
        }

        // Только после проверки абсолютного пути берём последний компонент.
        // Так ../../evil.txt безопасно превращается в evil.txt.
        let basename = finalPathComponent(of: trimmed)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !basename.isEmpty, basename != ".", basename != ".." else {
            return fallbackName
        }
        guard !containsForbiddenScalar(basename),
              !basename.contains("/"),
              !basename.contains("\\"),
              !isWindowsDeviceName(basename) else {
            return fallbackName
        }

        var capped = capToMaxUTF8Bytes(basename)
        guard !capped.isEmpty, capped != ".", capped != ".." else {
            return fallbackName
        }
        capped = capped.precomposedStringWithCanonicalMapping
        if capped.utf8.count > maxUTF8Bytes {
            capped = utf8Prefix(of: capped, maxBytes: maxUTF8Bytes)
        }
        guard !capped.isEmpty,
              !capped.contains("/"),
              !capped.contains("\\"),
              !isWindowsDeviceName(capped) else {
            return fallbackName
        }
        return capped
    }

    /// Проверяет, что destination лежит непосредственно в saveDirectory.
    public static func destination(for safeName: String, in saveDirectory: URL) -> URL? {
        // Имя должно быть одним обычным path component, а не "." или "..".
        guard !safeName.isEmpty,
              safeName != ".",
              safeName != "..",
              !safeName.contains("/"),
              !safeName.contains("\\") else {
            return nil
        }
        let candidate = saveDirectory.appendingPathComponent(safeName)
        guard candidate.deletingLastPathComponent().standardizedFileURL
            == saveDirectory.standardizedFileURL else {
            return nil
        }
        // Дополнительная проверка после стандартизации закрывает ".."-компонент,
        // который deletingLastPathComponent мог бы просто отбросить.
        guard candidate.standardizedFileURL.deletingLastPathComponent()
            == saveDirectory.standardizedFileURL else {
            return nil
        }
        return candidate
    }

    private static func containsForbiddenScalar(_ name: String) -> Bool {
        name.unicodeScalars.contains { scalar in
            // NUL и ASCII control characters (включая DEL).
            scalar.value == 0 || (0x01...0x1F).contains(scalar.value) || scalar.value == 0x7F
        }
    }

    private static func isAbsolutePath(_ name: String) -> Bool {
        if name.hasPrefix("/") || name.hasPrefix("\\") {
            return true
        }
        // Windows drive-absolute/rooted paths: C:\, C:/, and drive-relative C:name.
        let scalars = Array(name.unicodeScalars)
        if scalars.count >= 2,
           isASCIIAlpha(scalars[0]),
           scalars[1].value == 0x3A {
            return true
        }
        return false
    }

    private static func isASCIIAlpha(_ scalar: Unicode.Scalar) -> Bool {
        (0x41...0x5A).contains(scalar.value) || (0x61...0x7A).contains(scalar.value)
    }

    private static func finalPathComponent(of name: String) -> String {
        let separators = CharacterSet(charactersIn: "/\\")
        let components = name.components(separatedBy: separators).filter { !$0.isEmpty }
        return components.last ?? ""
    }

    private static func isWindowsDeviceName(_ name: String) -> Bool {
        let stem = name
            .split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init) ?? name
        let normalizedStem = stem
            .trimmingCharacters(in: .whitespaces)
            .uppercased()
        return reservedDeviceNames.contains(normalizedStem)
    }

    private static func capToMaxUTF8Bytes(_ name: String) -> String {
        guard name.utf8.count > maxUTF8Bytes else { return name }

        // Сохраняем последнее расширение, если для него хватает места.
        if let dot = name.lastIndex(of: "."), dot != name.startIndex {
            let extensionText = String(name[name.index(after: dot)...])
            if !extensionText.isEmpty {
                let suffix = "." + extensionText
                let suffixBytes = suffix.utf8.count
                if suffixBytes < maxUTF8Bytes {
                    let base = String(name[..<dot])
                    let budget = maxUTF8Bytes - suffixBytes
                    let truncatedBase = utf8Prefix(of: base, maxBytes: budget)
                    if !truncatedBase.isEmpty {
                        return truncatedBase + suffix
                    }
                }
            }
        }

        return utf8Prefix(of: name, maxBytes: maxUTF8Bytes)
    }

    private static func utf8Prefix(of name: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        var result = ""
        var usedBytes = 0
        for character in name {
            let characterBytes = String(character).utf8.count
            if usedBytes + characterBytes > maxBytes {
                break
            }
            result.append(character)
            usedBytes += characterBytes
        }
        return result
    }
}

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
        case failed(byteOffset: UInt64, fileName: String)
        case completed(success: Bool, finalURL: URL?, fileName: String)
    }

    public struct EofCommitResult: Sendable {
        public let success: Bool
        public let byteOffset: UInt64
        public let finalURL: URL?
        public let fileName: String
    }

    private struct CompletedTransfer {
        let finalURL: URL
        let fileName: String
        let totalSize: UInt64
    }

    private var activeStates: [UUID: TransferState] = [:]
    private var completedTransfers: [UUID: CompletedTransfer] = [:]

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
            if let name = json["name"] as? String {
                // Единый безопасный basename: path traversal, device names, control chars,
                // NFC и 255-byte cap обрабатываются одной функцией.
                fileName = SafeFilename.sanitize(name, transferId: transferId)
            }
            if let size = json["size"] as? UInt64 {
                totalSize = size
            } else if let sizeNum = json["size"] as? NSNumber {
                totalSize = sizeNum.uint64Value
            }
            expectedHash = json["sha256"] as? String
        }

        if let completed = completedTransfers[transferId] {
            return (completed.fileName, completed.totalSize)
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
        guard let destinationURL = SafeFilename.destination(for: fileName, in: saveDirectory) else {
            try? handle.close()
            try? FileManager.default.removeItem(at: stagingURL)
            throw CocoaError(.fileWriteInvalidFileName)
        }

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

        if let completed = completedTransfers[transferId] {
            return .completed(success: true, finalURL: completed.finalURL, fileName: completed.fileName)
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
            // Любая ошибка записи терминальна для этой сессии: удаляем staging и
            // active state, чтобы повторная попытка началась с байта 0, а не с
            // возможно испорченного или закрытого handle.
            discardTransferState(state)
            return .missingSessionOrGap(expectedByteOffset: 0)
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

        // FLAG_FINAL_CHUNK означает только «последние байты отправителя».
        // Ни финальный чанк, ни точное совпадение размера не коммитят файл:
        // это делает только FILE_EOF (0x07) после проверки размера и SHA-256.
        if state.contiguousBytesWritten > state.totalSize {
            return rejectIncompleteTransfer(
                state: state,
                reason: "chunk ended at \(state.contiguousBytesWritten) of \(state.totalSize) bytes"
            )
        }
        if header.isFinalChunk && state.contiguousBytesWritten < state.totalSize {
            return rejectIncompleteTransfer(
                state: state,
                reason: "final chunk ended at \(state.contiguousBytesWritten) of \(state.totalSize) bytes"
            )
        }

        return .writtenNeedMore(ackByteOffset: state.contiguousBytesWritten)
    }

    /// Единый путь очистки артефактов сессии: закрыть handle, удалить staging
    /// и active state. Используется всеми terminal-ошибками, cancel и reaper,
    /// чтобы последующая попытка стартовала с нового handle, а не с закрытого.
    private func discardTransferState(_ state: TransferState) {
        try? state.fileHandle.close()
        try? FileManager.default.removeItem(at: state.stagingURL)
        activeStates.removeValue(forKey: state.transferId)
    }

    /// Закрывает незавершённую сессию, удаляет staging и сообщает terminal failure.
    /// Так повторный чанк после усечённого финала не попадёт в закрытый handle.
    private func rejectIncompleteTransfer(state: TransferState, reason: String) -> WriteResult {
        logger.error("Rejecting incomplete file \(state.fileName): \(reason)")
        discardTransferState(state)
        return .failed(byteOffset: state.totalSize, fileName: state.fileName)
    }

    /// Проверяет FILE_EOF (точный размер + SHA-256) и только затем атомарно коммитит файл.
    public func verifyEofAndCommit(header: AirWireHeader, eofPayload: Data) -> EofCommitResult {
        let transferId = header.transferId

        let proof: AirWireFileEofProof
        do {
            proof = try StreamFrameParser.parseFileEofPayload(eofPayload)
        } catch {
            if let state = activeStates[transferId] {
                logger.error("Malformed FILE_EOF for \(state.fileName): \(error.localizedDescription)")
                discardTransferState(state)
                return failureResult(byteOffset: state.totalSize, fileName: state.fileName)
            }
            logger.error("Malformed FILE_EOF for unknown transfer \(transferId): \(error.localizedDescription)")
            return failureResult(byteOffset: 0, fileName: "")
        }

        if let completed = completedTransfers[transferId] {
            return EofCommitResult(
                success: true,
                byteOffset: completed.totalSize,
                finalURL: completed.finalURL,
                fileName: completed.fileName
            )
        }

        guard let state = activeStates[transferId] else {
            logger.warning("FILE_EOF for unknown transfer \(transferId)")
            return failureResult(byteOffset: 0, fileName: "")
        }

        guard proof.size == state.totalSize,
              state.contiguousBytesWritten == state.totalSize,
              proof.size == state.contiguousBytesWritten else {
            logger.error(
                "FILE_EOF size mismatch for \(state.fileName): eof=\(proof.size), written=\(state.contiguousBytesWritten), meta=\(state.totalSize)"
            )
            discardTransferState(state)
            return failureResult(byteOffset: state.totalSize, fileName: state.fileName)
        }

        if let expected = state.expectedSha256,
           !expected.isEmpty,
           expected.lowercased() != proof.sha256.lowercased() {
            logger.error("FILE_META/FILE_EOF digest disagreement for \(state.fileName): meta=\(expected), eof=\(proof.sha256)")
            discardTransferState(state)
            return failureResult(byteOffset: state.totalSize, fileName: state.fileName)
        }

        let computedHashHex = state.streamingHasher.finalize().map { String(format: "%02x", $0) }.joined()

        guard computedHashHex.lowercased() == proof.sha256.lowercased() else {
            logger.error("SHA-256 mismatch for \(state.fileName): expected \(proof.sha256), computed \(computedHashHex)")
            // Не оставляем закрытый handle и staging в active state:
            // повторный чанк должен получить NACK с offset 0.
            discardTransferState(state)
            return failureResult(byteOffset: state.totalSize, fileName: state.fileName)
        }

        do {
            try state.fileHandle.close()
        } catch {
            logger.error("Failed to close staging handle for \(state.fileName): \(error.localizedDescription)")
            discardTransferState(state)
            return failureResult(byteOffset: state.totalSize, fileName: state.fileName)
        }

        // Имя выбирается в момент коммита: между регистрацией и финалом файл
        // с таким именем мог появиться (или его мог занять параллельный transfer).
        let saveDirectory = state.destinationURL.deletingLastPathComponent()
        let finalURL: URL
        do {
            finalURL = try commitStagingFile(
                stagingURL: state.stagingURL,
                requestedName: state.fileName,
                saveDirectory: saveDirectory
            )
        } catch {
            logger.error("Failed to commit staging file for \(state.fileName): \(error.localizedDescription)")
            discardTransferState(state)
            return failureResult(byteOffset: state.totalSize, fileName: state.fileName)
        }

        activeStates.removeValue(forKey: state.transferId)
        completedTransfers[state.transferId] = CompletedTransfer(
            finalURL: finalURL,
            fileName: finalURL.lastPathComponent,
            totalSize: state.totalSize
        )
        logger.info("Transfer verified and finalized: \(finalURL.path) (SHA-256: \(computedHashHex))")

        return EofCommitResult(
            success: true,
            byteOffset: state.totalSize,
            finalURL: finalURL,
            fileName: finalURL.lastPathComponent
        )
    }

    private func failureResult(byteOffset: UInt64, fileName: String) -> EofCommitResult {
        EofCommitResult(success: false, byteOffset: byteOffset, finalURL: nil, fileName: fileName)
    }

    /// Атомарно переносит staging в первое свободное имя, никогда не перезаписывая
    /// существующий destination: name.ext -> name (1).ext -> name (2).ext.
    private func commitStagingFile(
        stagingURL: URL,
        requestedName: String,
        saveDirectory: URL
    ) throws -> URL {
        var attempt = 0
        while attempt <= Self.maxCollisionAttempts {
            let candidateName = attempt == 0
                ? requestedName
                : Self.collisionName(requestedName, index: attempt)
            guard let candidateURL = SafeFilename.destination(for: candidateName, in: saveDirectory) else {
                throw CocoaError(.fileWriteInvalidFileName)
            }

            // RENAME_EXCL — атомарный rename с отказом, если destination уже существует.
            // Никакого check-then-move: существующий файл не удаляется и не перезаписывается.
            if renamex_np(stagingURL.path, candidateURL.path, UInt32(RENAME_EXCL)) == 0 {
                return candidateURL
            }

            let errorCode = errno
            if errorCode == EEXIST {
                attempt += 1
                continue
            }
            throw POSIXError(POSIXErrorCode(rawValue: errorCode) ?? .EIO)
        }
        throw CocoaError(.fileWriteFileExists)
    }

    private static let maxCollisionAttempts = 10_000

    /// report.pdf -> "report (1).pdf", сохраняя расширение и лимит 255 UTF-8 байт.
    private static func collisionName(_ baseName: String, index: Int) -> String {
        let marker = " (\(index))"
        let nsName = baseName as NSString
        let pathExtension = nsName.pathExtension
        let stem = pathExtension.isEmpty ? baseName : nsName.deletingPathExtension
        let tail = pathExtension.isEmpty ? marker : marker + "." + pathExtension

        if tail.utf8.count < SafeFilename.maxUTF8Bytes {
            let budget = SafeFilename.maxUTF8Bytes - tail.utf8.count
            let cappedStem = utf8Prefix(of: stem, maxBytes: budget)
            if !cappedStem.isEmpty {
                return cappedStem + tail
            }
        }
        return utf8Prefix(of: baseName + marker, maxBytes: SafeFilename.maxUTF8Bytes)
    }

    private static func utf8Prefix(of name: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        var result = ""
        var usedBytes = 0
        for character in name {
            let characterBytes = String(character).utf8.count
            if usedBytes + characterBytes > maxBytes {
                break
            }
            result.append(character)
            usedBytes += characterBytes
        }
        return result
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
        guard let state = activeStates[transferId] else { return }
        logger.warning("Cancelled and purged transfer: \(transferId)")
        discardTransferState(state)
    }

    private func reapStaleSessions() {
        let now = Date()
        let staleIds = activeStates
            .filter { now.timeIntervalSince($0.value.lastActivity) > 600 } // 10 минут
            .map { $0.key }
        for id in staleIds {
            guard let state = activeStates[id] else { continue }
            logger.warning("Reaping stale transfer session: \(id)")
            discardTransferState(state)
        }
    }
}
