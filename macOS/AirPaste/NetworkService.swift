import Foundation
import Network
import Combine
import OSLog
import CryptoKit

class NetworkService: ObservableObject {
    private var listener: NWListener?
    private let logger = AppLogger(category: "NetworkService")
    private var pathMonitor: NWPathMonitor?
    private var lastPath: NWPath?
    private var connectionParsers: [ObjectIdentifier: StreamFrameParser] = [:]
    
    @Published var status: String = "Starting..."
    var currentPort: UInt16? {
        return listener?.port?.rawValue
    }
    
    // Android binary header type codes
    enum PacketType: UInt8 {
        case text           = 0x01
        case image          = 0x02
        case screenshot     = 0x03
        case file           = 0x04
        case textEncrypted  = 0x11
        case imageEncrypted = 0x12
        case screenshotEncrypted = 0x13
        case fileEncrypted  = 0x14
        
        var isEncrypted: Bool {
            return self == .textEncrypted || self == .imageEncrypted || self == .screenshotEncrypted || self == .fileEncrypted
        }
        
        var isImage: Bool {
            return self == .image || self == .imageEncrypted || self == .screenshot || self == .screenshotEncrypted
        }
        
        var isScreenshot: Bool {
            return self == .screenshot || self == .screenshotEncrypted
        }
    }

    func start() {
        do {
            // TCP вместо QUIC — совместимость с Android java.net.Socket
            let parameters = NWParameters.tcp
            
            // Создание слушателя на случайном порту
            listener = try NWListener(using: parameters)
            
            // Настройка Bonjour (mDNS) — тип должен совпадать с Android NsdHelper
            listener?.service = NWListener.Service(type: "_airpaste._tcp")
            
            listener?.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async {
                    switch state {
                    case .ready:
                        self?.status = "Активен (Готов)"
                        self?.logger.info("NWListener ready on port \(String(describing: self?.listener?.port))")
                    case .failed(let error):
                        self?.status = "Ошибка: \(error.localizedDescription)"
                        self?.logger.error("NWListener failed: \(error.localizedDescription)")
                    case .waiting(let error):
                        self?.status = "Ожидание..."
                        self?.logger.warning("NWListener waiting: \(error.localizedDescription)")
                    default:
                        break
                    }
                }
            }
            
            listener?.newConnectionHandler = { [weak self] connection in
                self?.handleNewConnection(connection)
            }
            
            listener?.start(queue: .main)
            startMonitoringNetworkChanges()
            
        } catch {
            self.status = "Failed to start"
            logger.error("Could not start NWListener: \(error.localizedDescription)")
        }
    }
    
    private func handleNewConnection(_ connection: NWConnection) {
        let connId = ObjectIdentifier(connection)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.logger.info("New connection ready: \(String(describing: connection.endpoint))")
                self?.startReceiving(from: connection)
            case .failed(let error):
                self?.logger.error("Connection failed: \(error.localizedDescription)")
                self?.connectionParsers.removeValue(forKey: connId)
            case .cancelled:
                self?.logger.info("Connection cancelled")
                self?.connectionParsers.removeValue(forKey: connId)
            default:
                break
            }
        }
        connection.start(queue: .main)
    }

    private func startReceiving(from connection: NWConnection) {
        let connId = ObjectIdentifier(connection)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, isComplete, error in
            guard let self = self else { return }
            if let error = error {
                self.logger.error("Connection receive error: \(error.localizedDescription)")
                self.connectionParsers.removeValue(forKey: connId)
                connection.cancel()
                return
            }

            guard let data = content, !data.isEmpty else {
                if isComplete {
                    self.connectionParsers.removeValue(forKey: connId)
                    connection.cancel()
                }
                return
            }

            let byte0 = data[0]
            let isAirWireV3 = (data.count >= StreamFrameParser.headerSize) &&
                (((byte0 >> 4) == 3) || (byte0 == 0x22) || (byte0 == 0x23))

            if isAirWireV3 {
                let parser = self.connectionParsers[connId] ?? {
                    let newParser = StreamFrameParser()
                    self.connectionParsers[connId] = newParser
                    return newParser
                }()
                self.processAirWireBytes(data, from: connection, parser: parser)
            } else {
                // Legacy packet format
                self.handleLegacyPacket(data, from: connection)
            }
        }
    }

    private func processAirWireBytes(_ data: Data, from connection: NWConnection, parser: StreamFrameParser) {
        let connId = ObjectIdentifier(connection)
        parser.feed(data, onFrameParsed: { [weak self] header, frameData in
            guard let self = self else { return }
            guard let masterKey = SecurityManager.shared.currentKey else {
                self.logger.error("No master key available to decode AirWire v3 frame")
                return
            }
            let sessionKey = AirWireHkdf.deriveSessionKey(masterKey: masterKey, transferId: header.transferId)
            do {
                let (_, decryptedPayload) = try StreamFrameParser.decodeSingleFrame(frameData, using: sessionKey)
                self.logger.info("Decoded AirWire v3 frame over LAN: type=\(header.frameType), transferId=\(header.transferId), size=\(decryptedPayload.count)B")

                Task {
                    let saveDir = BookmarkManager.shared.restoreBookmark() ??
                        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first ??
                        URL(fileURLWithPath: NSTemporaryDirectory())

                    if let controlFrame = await AirWireReceiverActor.shared.processIncomingFrame(
                        header: header,
                        payload: decryptedPayload,
                        saveDirectory: saveDir,
                        masterKey: masterKey,
                        onTextDecoded: { text in
                            NotificationCenter.default.post(
                                name: .didReceiveTextData,
                                object: text,
                                userInfo: ["source": "status_lan".localized]
                            )
                        },
                        onImageDecoded: { imgData, isScreenshot in
                            NotificationCenter.default.post(
                                name: .didReceiveImageData,
                                object: imgData,
                                userInfo: ["source": "status_lan".localized, "isScreenshot": isScreenshot]
                            )
                        }
                    ) {
                        connection.send(content: controlFrame, completion: .contentProcessed { err in
                            if let err = err {
                                self.logger.error("Failed to send ACK over LAN: \(err.localizedDescription)")
                            }
                        })
                    }
                }
            } catch {
                self.logger.error("Failed to decode AirWire v3 frame over LAN: \(error.localizedDescription)")
            }
        }, onError: { [weak self] error in
            self?.logger.error("StreamFrameParser error over LAN: \(error.localizedDescription)")
        })

        // Continue persistent streaming on the same TCP connection
        self.continueAirWireReading(from: connection, parser: parser)
    }

    private func continueAirWireReading(from connection: NWConnection, parser: StreamFrameParser) {
        let connId = ObjectIdentifier(connection)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, isComplete, error in
            guard let self = self else { return }
            if let error = error {
                self.logger.error("Persistent connection receive error: \(error.localizedDescription)")
                self.connectionParsers.removeValue(forKey: connId)
                connection.cancel()
                return
            }

            if let data = content, !data.isEmpty {
                self.processAirWireBytes(data, from: connection, parser: parser)
            } else if isComplete {
                self.connectionParsers.removeValue(forKey: connId)
                connection.cancel()
            }
        }
    }

    private func handleLegacyPacket(_ data: Data, from connection: NWConnection) {
        let typeByte = data[0]
        guard let packetType = PacketType(rawValue: typeByte) else {
            logger.error("Unknown packet type: 0x\(String(typeByte, radix: 16))")
            connection.cancel()
            return
        }

        if data.count >= 5 {
            let sizeBytes = data.subdata(in: 1..<5)
            let payloadSize = Int(sizeBytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
            let accumulated = data.subdata(in: 5..<data.count)
            if payloadSize > 0 && payloadSize < 50 * 1024 * 1024 {
                if accumulated.count >= payloadSize {
                    self.logger.info("Single-buffer legacy payload complete: \(accumulated.count) bytes")
                    self.processPacket(type: packetType, payload: accumulated)
                    connection.cancel()
                } else {
                    self.receivePayload(from: connection, type: packetType, expectedSize: payloadSize, accumulated: accumulated)
                }
                return
            }
        }

        if packetType == .file || packetType == .fileEncrypted {
            self.receiveFileMetadata(from: connection, type: packetType)
        } else {
            self.receiveStandardHeader(from: connection, type: packetType)
        }
    }
    
    // MARK: - Android Binary Protocol Parser
    //
    // Android sends: [Type: 1 byte] [Size: 4 bytes big-endian] [Payload: Size bytes]
    //
    // Step 1: Read the 1-byte type
    
    private func receivePacketType(from connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] content, _, isComplete, error in
            guard let self = self else { return }
            
            guard let typeData = content, typeData.count == 1 else {
                if let error = error {
                    self.logger.error("Type receive error: \(error.localizedDescription)")
                }
                if isComplete { connection.cancel() }
                return
            }
            
            let typeByte = typeData[typeData.startIndex]
            guard let packetType = PacketType(rawValue: typeByte) else {
                self.logger.error("Unknown packet type: 0x\(String(typeByte, radix: 16))")
                connection.cancel()
                return
            }
            
            if packetType == .file || packetType == .fileEncrypted {
                self.receiveFileMetadata(from: connection, type: packetType)
            } else {
                self.receiveStandardHeader(from: connection, type: packetType)
            }
        }
    }
    
    private func receiveStandardHeader(from connection: NWConnection, type: PacketType) {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] content, _, isComplete, error in
            guard let self = self else { return }
            
            guard let sizeBytes = content, sizeBytes.count == 4 else {
                if let error = error {
                    self.logger.error("Size receive error: \(error.localizedDescription)")
                }
                if isComplete { connection.cancel() }
                return
            }
            
            let payloadSize = Int(sizeBytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
            self.logger.info("Header parsed: type=0x\(String(type.rawValue, radix: 16)), size=\(payloadSize) bytes")
            
            guard payloadSize > 0 && payloadSize < 50 * 1024 * 1024 else { // Max 50 MB
                self.logger.error("Invalid payload size: \(payloadSize)")
                connection.cancel()
                return
            }
            
            self.receivePayload(from: connection, type: type, expectedSize: payloadSize, accumulated: Data())
        }
    }
    
    private func receiveFileMetadata(from connection: NWConnection, type: PacketType) {
        // file metadata: [2 bytes name length] + [name bytes] + [8 bytes size]
        // First read name length
        connection.receive(minimumIncompleteLength: 2, maximumLength: 2) { [weak self] content, _, isComplete, error in
            guard let self = self, let lenData = content, lenData.count == 2 else {
                connection.cancel()
                return
            }
            let nameLen = Int(lenData.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self).bigEndian })
            
            // Read name and size
            connection.receive(minimumIncompleteLength: nameLen + 8, maximumLength: nameLen + 8) { [weak self] content, _, isComplete, error in
                guard let self = self, let metaData = content, metaData.count == nameLen + 8 else {
                    connection.cancel()
                    return
                }
                
                let nameData = metaData.subdata(in: 0..<nameLen)
                let name = String(data: nameData, encoding: .utf8) ?? "UnknownFile"
                
                let sizeData = metaData.subdata(in: nameLen..<(nameLen+8))
                let size = Int64(sizeData.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian })
                
                self.logger.info("File metadata received: \(name), size: \(size) bytes")
                FileTransferManager.shared.startTransfer(connection: connection, filename: name, expectedSize: size, type: type)
            }
        }
    }
    
    // Step 2: Read payload bytes (may come in chunks over TCP)
    
    private func receivePayload(from connection: NWConnection, type: PacketType, expectedSize: Int, accumulated: Data) {
        let remaining = expectedSize - accumulated.count
        
        connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [weak self] content, _, isComplete, error in
            guard let self = self else { return }
            
            var buffer = accumulated
            if let chunk = content {
                buffer.append(chunk)
            }
            
            if buffer.count >= expectedSize {
                // All data received — process it
                self.logger.info("Payload complete: \(buffer.count) bytes")
                self.processPacket(type: type, payload: buffer)
                connection.cancel()
            } else if isComplete {
                // Connection closed before full payload
                self.logger.warning("Connection closed early: got \(buffer.count)/\(expectedSize) bytes")
                if !buffer.isEmpty {
                    self.processPacket(type: type, payload: buffer)
                }
                connection.cancel()
            } else if let error = error {
                self.logger.error("Payload receive error: \(error.localizedDescription)")
                connection.cancel()
            } else {
                // More data expected — keep reading
                self.receivePayload(from: connection, type: type, expectedSize: expectedSize, accumulated: buffer)
            }
        }
    }
    
    // MARK: - Packet Processing
    
    private func processPacket(type: PacketType, payload: Data) {
        var data = payload
        
        // Decrypt if needed
        if type.isEncrypted {
            if let decrypted = SecurityManager.shared.decrypt(data: payload) {
                self.logger.info("Decryption successful: \(payload.count) → \(decrypted.count) bytes")
                data = decrypted
            } else {
                self.logger.error("Decryption failed for encrypted packet (type=0x\(String(type.rawValue, radix: 16)))")
                return
            }
        }
        
        // Route to ClipboardManager based on type
        if type.isImage {
            self.logger.info("Processing image payload: \(data.count) bytes")
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .didReceiveImageData, object: data, userInfo: ["source": "status_local_network".localized, "isScreenshot": type.isScreenshot])
            }
        } else {
            // Text
            if let text = String(data: data, encoding: .utf8) {
                self.logger.info("Processing text payload: \(text.count) chars")
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .didReceiveTextData, object: text, userInfo: ["source": "status_local_network".localized])
                }
            } else {
                self.logger.error("Failed to decode text payload as UTF-8")
            }
        }
    }
    
    func stop() {
        listener?.cancel()
        listener = nil
        pathMonitor?.cancel()
        pathMonitor = nil
    }
    
    /// Restart the listener when network changes (e.g., switching from hotspot to WiFi)
    func restart() {
        logger.info("Restarting NetworkService due to network change...")
        stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.start()
        }
    }
    
    private func startMonitoringNetworkChanges() {
        pathMonitor = NWPathMonitor()
        pathMonitor?.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            
            // Skip the initial call
            guard let lastPath = self.lastPath else {
                self.lastPath = path
                return
            }
            
            // Check if the network actually changed
            let oldInterfaces = Set(lastPath.availableInterfaces.map { $0.name })
            let newInterfaces = Set(path.availableInterfaces.map { $0.name })
            
            if oldInterfaces != newInterfaces || lastPath.status != path.status {
                self.logger.info("Network change detected: \(oldInterfaces.description) → \(newInterfaces.description)")
                self.lastPath = path
                if path.status == .satisfied {
                    self.restart()
                }
            }
        }
        pathMonitor?.start(queue: DispatchQueue.global(qos: .utility))
        logger.info("Network path monitor started")
    }
}

// Separate notifications for text vs image (replaces generic didReceiveClipboardData)
extension NSNotification.Name {
    static let didReceiveClipboardData = NSNotification.Name("didReceiveClipboardData")
    static let didReceiveTextData = NSNotification.Name("didReceiveTextData")
    static let didReceiveImageData = NSNotification.Name("didReceiveImageData")
}
