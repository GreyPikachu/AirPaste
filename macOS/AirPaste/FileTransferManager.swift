import Foundation
import Network
import os
import UserNotifications
import Combine

class FileTransferManager: ObservableObject {
    static let shared = FileTransferManager()
    
    private let logger = Logger(subsystem: "com.gp.AirPaste", category: "FileTransferManager")
    
    @Published var activeTransfers: [Transfer] = []
    
    struct Transfer: Identifiable {
        let id = UUID()
        let filename: String
        let expectedSize: Int64
        var receivedSize: Int64 = 0
        var isCancelled: Bool = false
        var progress: Double {
            guard expectedSize > 0 else { return 0 }
            return Double(receivedSize) / Double(expectedSize)
        }
    }
    
    private var lastUIUpdate: [UUID: Date] = [:]
    
    private var saveDirectory: URL {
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
        
        FileManager.default.createFile(atPath: destinationURL.path, contents: nil, attributes: nil)
        guard let fileHandle = try? FileHandle(forWritingTo: destinationURL) else {
            logger.error("Failed to open file handle for writing: \(destinationURL.path)")
            connection.cancel()
            return
        }
        
        receiveChunk(connection: connection, transferId: transfer.id, fileHandle: fileHandle, expectedSize: expectedSize, receivedSize: 0)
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
        // Check if cancelled
        if self.isTransferCancelled(id: transferId) {
            self.finishTransfer(transferId: transferId, fileHandle: fileHandle, connection: connection, success: false)
            return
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
            if now.timeIntervalSince(lastUpdate) > 0.05 || newReceivedSize >= expectedSize {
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
        do {
            if #available(macOS 10.15, *) {
                try fileHandle.close()
            } else {
                fileHandle.closeFile()
            }
        } catch {
            logger.error("Error closing file handle: \(error.localizedDescription)")
        }
        
        self.lastUIUpdate.removeValue(forKey: transferId)
        
        DispatchQueue.main.async {
            if let index = self.activeTransfers.firstIndex(where: { $0.id == transferId }) {
                let filename = self.activeTransfers[index].filename
                self.activeTransfers.remove(at: index)
                
                if success {
                    let destinationURL = self.saveDirectory.appendingPathComponent(filename)
                    NotificationCenter.default.post(name: .didUpdateClipboardHistory, object: HistoryItem(text: "Файл: \(filename)", fileURL: destinationURL))
                    self.showNotification(title: "Файл получен", body: filename)
                } else if !self.isTransferCancelled(id: transferId) {
                    self.showNotification(title: "Ошибка", body: "Передача файла \(filename) прервана")
                }
            }
        }
        
        connection.cancel()
    }
    
    func cancelTransfer(id: UUID) {
        DispatchQueue.main.async {
            if let index = self.activeTransfers.firstIndex(where: { $0.id == id }) {
                self.activeTransfers[index].isCancelled = true
            }
        }
    }
    
    private func isTransferCancelled(id: UUID) -> Bool {
        if Thread.isMainThread {
            return activeTransfers.first(where: { $0.id == id })?.isCancelled ?? false
        }
        var cancelled = false
        DispatchQueue.main.sync {
            if let transfer = activeTransfers.first(where: { $0.id == id }) {
                cancelled = transfer.isCancelled
            }
        }
        return cancelled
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
