import Foundation
import Network
import CryptoKit
import os
import UserNotifications
import Combine

// MARK: - Incoming File Destination

/// Shared filename, containment, staging and collision policy for the legacy
/// TCP and WebRTC receivers. Both receivers route every network-provided name
/// through `prepare` and commit staging through `commit`.
enum IncomingFileDestination {
    struct Prepared {
        let transferId: UUID
        let filename: String
        let stagingURL: URL
        let destinationURL: URL
        let fileHandle: FileHandle
    }

    /// Applies `SafeFilename`, verifies containment and opens a staging file.
    static func prepare(rawName: String, transferId: UUID, saveDirectory: URL) throws -> Prepared {
        let safeName = SafeFilename.sanitize(rawName, transferId: transferId)
        guard let destination = SafeFilename.destination(for: safeName, in: saveDirectory) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }

        try FileManager.default.createDirectory(at: saveDirectory, withIntermediateDirectories: true)
        let staging = stagingURL(for: transferId, in: saveDirectory)
        if !FileManager.default.fileExists(atPath: staging.path) {
            FileManager.default.createFile(atPath: staging.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: staging)
        return Prepared(
            transferId: transferId,
            filename: safeName,
            stagingURL: staging,
            destinationURL: destination,
            fileHandle: handle
        )
    }

    static func stagingURL(for transferId: UUID, in saveDirectory: URL) -> URL {
        saveDirectory.appendingPathComponent(".airpaste_staging_\(transferId.uuidString)")
    }

    /// Atomically moves staging into the first free collision-safe name.
    /// A failed no-overwrite move is the serialization point, so concurrent
    /// commits cannot both claim the same destination.
    static func commit(stagingURL: URL, preferredName: String, saveDirectory: URL) throws -> URL {
        guard let firstCandidate = SafeFilename.destination(for: preferredName, in: saveDirectory) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }

        var candidate = firstCandidate
        var suffix = 0
        while true {
            do {
                try FileManager.default.moveItem(at: stagingURL, to: candidate)
                return candidate
            } catch {
                guard isDestinationExistsError(error) else { throw error }
                suffix += 1
                let nextName = suffixedName(preferredName, suffix: suffix)
                guard let next = SafeFilename.destination(for: nextName, in: saveDirectory) else {
                    throw CocoaError(.fileWriteInvalidFileName)
                }
                candidate = next
            }
        }
    }

    private static func suffixedName(_ name: String, suffix: Int) -> String {
        let nsName = name as NSString
        let ext = nsName.pathExtension
        let base = nsName.deletingPathExtension
        let suffixText = " (\(suffix))"
        let extensionText = ext.isEmpty ? "" : ".\(ext)"
        let fixedBytes = suffixText.utf8.count + extensionText.utf8.count

        guard fixedBytes < SafeFilename.maxUTF8Bytes else {
            // Pathological extension: keep the unique suffix instead of overflowing.
            let suffixOnly = "file\(suffixText)"
            let baseBudget = SafeFilename.maxUTF8Bytes - suffixOnly.utf8.count
            return utf8Prefix(base, maxBytes: baseBudget) + suffixOnly
        }

        let baseBudget = SafeFilename.maxUTF8Bytes - fixedBytes
        let basePrefix = utf8Prefix(base, maxBytes: baseBudget)
        return basePrefix + suffixText + extensionText
    }

    private static func utf8Prefix(_ value: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        var result = ""
        var usedBytes = 0
        for character in value {
            let bytes = String(character).utf8.count
            if usedBytes + bytes > maxBytes { break }
            result.append(character)
            usedBytes += bytes
        }
        return result
    }

    private static func isDestinationExistsError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteFileExistsError {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain,
           underlying.code == Int(EEXIST) {
            return true
        }
        return false
    }
}

/// Parser/decryptor for the encrypted legacy file channel (type 0x14).
///
/// Android sends repeated [encrypted frame length: 4 bytes][AES-GCM frame].
/// Each AES-GCM frame is [IV length: 1 byte][IV: 12 bytes][ciphertext + tag].
enum LegacyEncryptedFileChunk {
    static let maxEncryptedChunkBytes = 64 * 1024 + 64

    static func decodeLength(_ data: Data) -> Int? {
        guard data.count == 4 else { return nil }
        let length = data.withUnsafeBytes {
            Int($0.loadUnaligned(as: UInt32.self).bigEndian)
        }
        guard length > 0 && length <= maxEncryptedChunkBytes else { return nil }
        return length
    }

    static func decrypt(_ frame: Data, using key: SymmetricKey) -> Data? {
        guard frame.count > 1, frame[frame.startIndex] == 12 else { return nil }
        let combined = frame.subdata(in: (frame.startIndex + 1)..<frame.endIndex)
        do {
            let sealedBox = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(sealedBox, using: key)
        } catch {
            return nil
        }
    }
}

class FileTransferManager: ObservableObject {
    static let shared = FileTransferManager()
    
    private let logger = AppLogger(category: "FileTransferManager")
    
    @Published var activeTransfers: [Transfer] = []
    
    struct Transfer: Identifiable {
        let id: UUID
        let filename: String
        let expectedSize: Int64
        var receivedSize: Int64 = 0
        var isCancelled: Bool = false
        var progress: Double {
            guard expectedSize > 0 else { return 0 }
            return Double(receivedSize) / Double(expectedSize)
        }

        init(id: UUID = UUID(), filename: String, expectedSize: Int64, receivedSize: Int64 = 0, isCancelled: Bool = false) {
            self.id = id
            self.filename = filename
            self.expectedSize = expectedSize
            self.receivedSize = receivedSize
            self.isCancelled = isCancelled
        }
    }
    
    private var lastUIUpdate: [UUID: Date] = [:]
    
    // Active session tracking for cancellation and cleanup
    private var activeConnections: [UUID: NWConnection] = [:]
    private var activeFileHandles: [UUID: FileHandle] = [:]
    private var activeStagingURLs: [UUID: URL] = [:]
    private var activeDestinationURLs: [UUID: URL] = [:]
    private var activeWatchdogs: [UUID: DispatchWorkItem] = [:]
    private let transferQueue = DispatchQueue(label: "com.gp.AirPaste.transferQueue", qos: .userInitiated)
    
    public var saveDirectory: URL {
        if let bookmarkedUrl = BookmarkManager.shared.restoreBookmark() {
            if !FileManager.default.fileExists(atPath: bookmarkedUrl.path) {
                try? FileManager.default.createDirectory(at: bookmarkedUrl, withIntermediateDirectories: true)
            }
            return bookmarkedUrl
        }
        
        let defaultDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!.appendingPathComponent("AirPaste")
        let dirPath = UserDefaults.standard.string(forKey: "save_directory") ?? defaultDir.path
        let dirUrl = URL(fileURLWithPath: dirPath)
        if !FileManager.default.fileExists(atPath: dirUrl.path) {
            try? FileManager.default.createDirectory(at: dirUrl, withIntermediateDirectories: true)
        }
        return dirUrl
    }
    
    func startTransfer(connection: NWConnection, filename: String, expectedSize: Int64, type: NetworkService.PacketType) {
        let transferId = UUID()
        let prepared: IncomingFileDestination.Prepared
        do {
            prepared = try IncomingFileDestination.prepare(
                rawName: filename,
                transferId: transferId,
                saveDirectory: saveDirectory
            )
        } catch {
            logger.error("Rejected unsafe incoming filename \(filename.debugDescription): \(error.localizedDescription)")
            connection.cancel()
            return
        }

        // Validated destination component.
        let safeFilename = prepared.destinationURL.lastPathComponent
        let transfer = Transfer(id: prepared.transferId, filename: safeFilename, expectedSize: expectedSize)
        
        DispatchQueue.main.async {
            self.activeTransfers.append(transfer)
            NotificationCenter.default.post(name: .transferDidStart, object: nil)
        }
        
        // Staging file for Two-Phase Atomic Commit, derived only from the transfer id.
        let fileHandle = prepared.fileHandle
        let stagingURL = prepared.stagingURL
        let destinationURL = prepared.destinationURL
        
        transferQueue.async {
            self.activeConnections[transfer.id] = connection
            self.activeFileHandles[transfer.id] = fileHandle
            self.activeStagingURLs[transfer.id] = stagingURL
            self.activeDestinationURLs[transfer.id] = destinationURL
            self.resetWatchdog(for: transfer.id, filename: safeFilename)
        }
        
        if type == .fileEncrypted {
            if expectedSize <= 0 {
                finishTransfer(transferId: transfer.id, fileHandle: fileHandle, connection: connection, success: true)
            } else {
                receiveEncryptedChunk(
                    connection: connection,
                    transferId: transfer.id,
                    fileHandle: fileHandle,
                    expectedSize: expectedSize,
                    receivedSize: 0
                )
            }
        } else if type == .file {
            logger.error("Refusing plaintext legacy file transfer for \(filename.debugDescription)")
            finishTransfer(transferId: transfer.id, fileHandle: fileHandle, connection: connection, success: false)
        } else {
            receiveChunk(connection: connection, transferId: transfer.id, fileHandle: fileHandle, expectedSize: expectedSize, receivedSize: 0)
        }
    }
    
    private func resetWatchdog(for transferId: UUID, filename: String) {
        activeWatchdogs[transferId]?.cancel()
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.logger.warning("Transfer watchdog triggered for: \(filename) (15s idle timeout)")
            self.cancelTransfer(id: transferId, reason: "Таймаут соединения (15с)")
        }
        activeWatchdogs[transferId] = watchdog
        transferQueue.asyncAfter(deadline: .now() + 15.0, execute: watchdog)
    }
    
    private func receiveChunk(connection: NWConnection, transferId: UUID, fileHandle: FileHandle, expectedSize: Int64, receivedSize: Int64) {
        if expectedSize > 0 {
            let remaining = expectedSize - receivedSize
            if remaining <= 0 {
                finishTransfer(transferId: transferId, fileHandle: fileHandle, connection: connection, success: true)
                return
            }
            
            // Read in chunks of 32KB to 1MB max
            let chunkSize = min(remaining, 1024 * 1024)
            
            connection.receive(minimumIncompleteLength: 1, maximumLength: Int(chunkSize)) { [weak self] content, _, isComplete, error in
                self?.handleReceivedData(content: content, isComplete: isComplete, error: error, connection: connection, transferId: transferId, fileHandle: fileHandle, expectedSize: expectedSize, receivedSize: receivedSize)
            }
        } else {
            // Unknown size, read until complete
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1024 * 1024) { [weak self] content, _, isComplete, error in
                self?.handleReceivedData(content: content, isComplete: isComplete, error: error, connection: connection, transferId: transferId, fileHandle: fileHandle, expectedSize: expectedSize, receivedSize: receivedSize)
            }
        }
    }

    private func receiveEncryptedChunk(
        connection: NWConnection,
        transferId: UUID,
        fileHandle: FileHandle,
        expectedSize: Int64,
        receivedSize: Int64
    ) {
        if receivedSize >= expectedSize {
            finishTransfer(transferId: transferId, fileHandle: fileHandle, connection: connection, success: true)
            return
        }

        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] content, _, isComplete, error in
            guard let self = self else { return }

            guard let lengthData = content,
                  let encryptedLength = LegacyEncryptedFileChunk.decodeLength(lengthData) else {
                if let error = error {
                    self.logger.error("Encrypted file length receive error: \(error.localizedDescription)")
                } else if isComplete {
                    self.logger.error("Encrypted file stream ended while reading chunk length")
                } else {
                    self.logger.error("Invalid encrypted file chunk length")
                }
                self.finishTransfer(transferId: transferId, fileHandle: fileHandle, connection: connection, success: false)
                return
            }

            connection.receive(minimumIncompleteLength: encryptedLength, maximumLength: encryptedLength) { [weak self] content, _, isComplete, error in
                guard let self = self else { return }

                guard let encryptedFrame = content, encryptedFrame.count == encryptedLength else {
                    if let error = error {
                        self.logger.error("Encrypted file chunk receive error: \(error.localizedDescription)")
                    } else if isComplete {
                        self.logger.error("Encrypted file stream ended inside a chunk")
                    }
                    self.finishTransfer(transferId: transferId, fileHandle: fileHandle, connection: connection, success: false)
                    return
                }

                guard let key = SecurityManager.shared.currentKey,
                      let plaintext = LegacyEncryptedFileChunk.decrypt(encryptedFrame, using: key),
                      !plaintext.isEmpty else {
                    self.logger.error("Failed to decrypt legacy file chunk for transfer \(transferId.uuidString)")
                    self.finishTransfer(transferId: transferId, fileHandle: fileHandle, connection: connection, success: false)
                    return
                }

                let remaining = expectedSize - receivedSize
                guard Int64(plaintext.count) <= remaining else {
                    self.logger.error("Encrypted file chunk exceeds declared size for \(transferId.uuidString)")
                    self.finishTransfer(transferId: transferId, fileHandle: fileHandle, connection: connection, success: false)
                    return
                }

                do {
                    try fileHandle.write(contentsOf: plaintext)
                } catch {
                    self.logger.error("Failed to write decrypted file chunk: \(error.localizedDescription)")
                    self.finishTransfer(transferId: transferId, fileHandle: fileHandle, connection: connection, success: false)
                    return
                }

                let newReceivedSize = receivedSize + Int64(plaintext.count)
                self.touchTransfer(transferId)
                let now = Date()
                let lastUpdate = self.lastUIUpdate[transferId] ?? .distantPast
                if now.timeIntervalSince(lastUpdate) > 0.1 || newReceivedSize >= expectedSize {
                    self.lastUIUpdate[transferId] = now
                    DispatchQueue.main.async {
                        if let index = self.activeTransfers.firstIndex(where: { $0.id == transferId }) {
                            self.activeTransfers[index].receivedSize = newReceivedSize
                        }
                    }
                }

                if newReceivedSize >= expectedSize {
                    self.finishTransfer(transferId: transferId, fileHandle: fileHandle, connection: connection, success: true)
                } else {
                    self.receiveEncryptedChunk(
                        connection: connection,
                        transferId: transferId,
                        fileHandle: fileHandle,
                        expectedSize: expectedSize,
                        receivedSize: newReceivedSize
                    )
                }
            }
        }
    }

    private func touchTransfer(_ transferId: UUID) {
        transferQueue.async { [weak self] in
            guard let self = self, self.activeConnections[transferId] != nil else { return }
            if let transfer = self.activeTransfers.first(where: { $0.id == transferId }) {
                self.resetWatchdog(for: transferId, filename: transfer.filename)
            }
        }
    }
    
    private func handleReceivedData(content: Data?, isComplete: Bool, error: NWError?, connection: NWConnection, transferId: UUID, fileHandle: FileHandle, expectedSize: Int64, receivedSize: Int64) {
        // Reset watchdog on each received packet
        transferQueue.async { [weak self] in
            guard let self = self, self.activeConnections[transferId] != nil else { return }
            if let transfer = self.activeTransfers.first(where: { $0.id == transferId }) {
                self.resetWatchdog(for: transferId, filename: transfer.filename)
            }
        }
        
        var newReceivedSize = receivedSize
        if let data = content, !data.isEmpty {
            do {
                if #available(macOS 10.15.4, *) {
                    try fileHandle.write(contentsOf: data)
                } else {
                    fileHandle.write(data)
                }
            } catch {
                logger.error("Failed to write data chunk: \(error.localizedDescription)")
                self.finishTransfer(transferId: transferId, fileHandle: fileHandle, connection: connection, success: false)
                return
            }
            newReceivedSize += Int64(data.count)
            
            let now = Date()
            let lastUpdate = self.lastUIUpdate[transferId] ?? .distantPast
            if now.timeIntervalSince(lastUpdate) > 0.1 || newReceivedSize >= expectedSize {
                self.lastUIUpdate[transferId] = now
                DispatchQueue.main.async {
                    if let index = self.activeTransfers.firstIndex(where: { $0.id == transferId }) {
                        self.activeTransfers[index].receivedSize = newReceivedSize
                    }
                }
            }
        }
        
        if expectedSize > 0 && newReceivedSize >= expectedSize {
            self.finishTransfer(transferId: transferId, fileHandle: fileHandle, connection: connection, success: true)
            return
        }
        
        if isComplete {
            // End of stream reached (which is success for unknown size)
            self.finishTransfer(transferId: transferId, fileHandle: fileHandle, connection: connection, success: true)
        } else if error != nil {
            self.finishTransfer(transferId: transferId, fileHandle: fileHandle, connection: connection, success: false)
        } else {
            self.receiveChunk(connection: connection, transferId: transferId, fileHandle: fileHandle, expectedSize: expectedSize, receivedSize: newReceivedSize)
        }
    }
    
    private func finishTransfer(transferId: UUID, fileHandle: FileHandle, connection: NWConnection, success: Bool) {
        transferQueue.async { [weak self] in
            guard let self = self else { return }
            self.activeWatchdogs[transferId]?.cancel()
            self.activeWatchdogs.removeValue(forKey: transferId)
            self.activeConnections.removeValue(forKey: transferId)
            self.activeFileHandles.removeValue(forKey: transferId)
            let stagingURL = self.activeStagingURLs.removeValue(forKey: transferId)
            let destinationURL = self.activeDestinationURLs.removeValue(forKey: transferId)
            
            do {
                if #available(macOS 10.15, *) {
                    try fileHandle.close()
                } else {
                    fileHandle.closeFile()
                }
            } catch {
                self.logger.error("Error closing file handle: \(error.localizedDescription)")
            }
            
            var committedURL: URL?
            if success, let staging = stagingURL, let destination = destinationURL {
                do {
                    let committed = try IncomingFileDestination.commit(
                        stagingURL: staging,
                        preferredName: destination.lastPathComponent,
                        saveDirectory: destination.deletingLastPathComponent()
                    )
                    committedURL = committed
                    self.logger.info("Successfully committed staging file to: \(committed.path)")
                } catch {
                    self.logger.error("Failed to commit staging file: \(error.localizedDescription)")
                    try? FileManager.default.removeItem(at: staging)
                }
            } else if let staging = stagingURL {
                try? FileManager.default.removeItem(at: staging)
                self.logger.info("Cleaned up uncommitted staging file: \(staging.path)")
            }
            
            self.lastUIUpdate.removeValue(forKey: transferId)
            connection.cancel()
            
            let finalURL = committedURL
            DispatchQueue.main.async {
                if let index = self.activeTransfers.firstIndex(where: { $0.id == transferId }) {
                    let filename = self.activeTransfers[index].filename
                    self.activeTransfers.remove(at: index)
                    
                    if success, let finalURL = finalURL {
                        NotificationCenter.default.post(name: .didUpdateClipboardHistory, object: HistoryItem(text: "Файл: \(filename)", fileURL: finalURL))
                        self.showNotification(title: "Файл получен", body: filename)
                    } else {
                        self.showNotification(title: "Ошибка", body: "Передача файла \(filename) прервана")
                    }
                }
            }
        }
    }
    
    func cancelTransfer(id: UUID, reason: String? = nil) {
        transferQueue.async { [weak self] in
            guard let self = self else { return }
            self.logger.info("Cancelling transfer \(id.uuidString)")
            self.activeWatchdogs[id]?.cancel()
            self.activeWatchdogs.removeValue(forKey: id)
            
            if let conn = self.activeConnections.removeValue(forKey: id) {
                conn.cancel()
            }
            
            if let handle = self.activeFileHandles.removeValue(forKey: id) {
                try? handle.close()
            }
            
            if let stagingURL = self.activeStagingURLs.removeValue(forKey: id) {
                try? FileManager.default.removeItem(at: stagingURL)
                self.logger.info("Removed staging file on cancellation: \(stagingURL.path)")
            }
            self.activeDestinationURLs.removeValue(forKey: id)
            self.lastUIUpdate.removeValue(forKey: id)
            
            DispatchQueue.main.async {
                if let index = self.activeTransfers.firstIndex(where: { $0.id == id }) {
                    let filename = self.activeTransfers[index].filename
                    self.activeTransfers.remove(at: index)
                    self.showNotification(title: "Передача отменена", body: reason ?? filename)
                }
            }
            Task {
                await FileTransferResumeTracker.shared.cancelTransfer(transferId: id)
            }
        }
    }

    // MARK: - AirWire v3 Transfer Lifecycle

    func registerAirWireTransfer(id: UUID, filename: String, expectedSize: Int64) {
        DispatchQueue.main.async {
            if !self.activeTransfers.contains(where: { $0.id == id }) {
                let transfer = Transfer(id: id, filename: filename, expectedSize: expectedSize)
                self.activeTransfers.append(transfer)
                NotificationCenter.default.post(name: .transferDidStart, object: nil)
                let formattedSize = ByteCountFormatter.string(fromByteCount: expectedSize, countStyle: .file)
                self.showNotification(title: "Прием файла...", body: "\(filename) (\(formattedSize))")
            }
        }
    }

    func updateAirWireProgress(id: UUID, receivedSize: Int64) {
        let now = Date()
        let lastUpdate = self.lastUIUpdate[id] ?? .distantPast
        let expected = self.activeTransfers.first(where: { $0.id == id })?.expectedSize ?? 0
        if now.timeIntervalSince(lastUpdate) >= 0.1 || (expected > 0 && receivedSize >= expected) {
            self.lastUIUpdate[id] = now
            DispatchQueue.main.async {
                if let index = self.activeTransfers.firstIndex(where: { $0.id == id }) {
                    self.activeTransfers[index].receivedSize = receivedSize
                }
            }
        }
    }

    func completeAirWireTransfer(id: UUID, success: Bool, finalURL: URL?, fileName: String) {
        self.lastUIUpdate.removeValue(forKey: id)
        DispatchQueue.main.async {
            self.activeTransfers.removeAll { $0.id == id || $0.filename == fileName }
            if success, let url = finalURL {
                NotificationCenter.default.post(
                    name: .didUpdateClipboardHistory,
                    object: HistoryItem(text: "Файл: \(fileName)", fileURL: url)
                )
                self.showNotification(title: "Файл получен", body: fileName)
            } else if !success {
                self.showNotification(title: "Ошибка", body: "Передача файла \(fileName) прервана")
            }
        }
    }
    
    private func showNotification(title: String, body: String) {
        let content = UserNotifications.UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        
        let request = UserNotifications.UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UserNotifications.UNUserNotificationCenter.current().add(request)
    }
}

extension NSNotification.Name {
    static let transferDidStart = NSNotification.Name("transferDidStart")
}
