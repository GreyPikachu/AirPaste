import Foundation
import Network
import os
import UserNotifications
import Combine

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
        let transfer = Transfer(filename: filename, expectedSize: expectedSize)
        
        DispatchQueue.main.async {
            self.activeTransfers.append(transfer)
            NotificationCenter.default.post(name: .transferDidStart, object: nil)
        }
        
        var destinationURL = saveDirectory.appendingPathComponent(filename)
        var counter = 1
        while FileManager.default.fileExists(atPath: destinationURL.path) {
            let nameExt = (filename as NSString).pathExtension
            let nameBase = (filename as NSString).deletingPathExtension
            let newName = nameExt.isEmpty ? "\(nameBase) (\(counter))" : "\(nameBase) (\(counter)).\(nameExt)"
            destinationURL = saveDirectory.appendingPathComponent(newName)
            counter += 1
        }
        
        // Staging file for Two-Phase Atomic Commit
        let stagingURL = saveDirectory.appendingPathComponent(".\(filename).airpaste_staging_\(transfer.id.uuidString)")
        FileManager.default.createFile(atPath: stagingURL.path, contents: nil, attributes: nil)
        guard let fileHandle = try? FileHandle(forWritingTo: stagingURL) else {
            logger.error("Failed to open file handle for writing: \(stagingURL.path)")
            connection.cancel()
            DispatchQueue.main.async {
                self.activeTransfers.removeAll { $0.id == transfer.id }
            }
            return
        }
        
        transferQueue.async {
            self.activeConnections[transfer.id] = connection
            self.activeFileHandles[transfer.id] = fileHandle
            self.activeStagingURLs[transfer.id] = stagingURL
            self.activeDestinationURLs[transfer.id] = destinationURL
            self.resetWatchdog(for: transfer.id, filename: filename)
        }
        
        receiveChunk(connection: connection, transferId: transfer.id, fileHandle: fileHandle, expectedSize: expectedSize, receivedSize: 0)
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
            
            if success, let staging = stagingURL, let destination = destinationURL {
                do {
                    if FileManager.default.fileExists(atPath: destination.path) {
                        try FileManager.default.removeItem(at: destination)
                    }
                    try FileManager.default.moveItem(at: staging, to: destination)
                    self.logger.info("Successfully committed staging file to: \(destination.path)")
                } catch {
                    self.logger.error("Failed to commit staging file: \(error.localizedDescription)")
                }
            } else if let staging = stagingURL {
                try? FileManager.default.removeItem(at: staging)
                self.logger.info("Cleaned up uncommitted staging file: \(staging.path)")
            }
            
            self.lastUIUpdate.removeValue(forKey: transferId)
            connection.cancel()
            
            DispatchQueue.main.async {
                if let index = self.activeTransfers.firstIndex(where: { $0.id == transferId }) {
                    let filename = self.activeTransfers[index].filename
                    let finalURL = destinationURL ?? self.saveDirectory.appendingPathComponent(filename)
                    self.activeTransfers.remove(at: index)
                    
                    if success {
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
