import Foundation
import Network
import Combine
import OSLog
import CryptoKit

class NetworkService: ObservableObject {
    private var listener: NWListener?
    private let logger = AppLogger(category: "NetworkService")
    private var pathMonitor: NWPathMonitor?
    private var lastNetworkSnapshot: NetworkSnapshot?
    private var restartWorkItem: DispatchWorkItem?
    private var connectionParsers: [ObjectIdentifier: StreamFrameParser] = [:]
    private var connectionDetectors: [ObjectIdentifier: ProtocolDetector] = [:]
    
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

    /// Plain legacy file packets (0x04) are no longer accepted. Only the
    /// AES-256-GCM framed file channel (0x14) may carry file bytes.
    static func isAllowedLegacyFilePacket(_ type: PacketType) -> Bool {
        type == .fileEncrypted
    }

    func start() {
        restartWorkItem?.cancel()
        restartWorkItem = nil
        if listener == nil {
            startListener(using: .preferred(NetworkRecoveryPolicy.preferredPort))
        }
        startMonitoringNetworkChanges()
    }

    private func startListener(using selection: ListenerPortSelection) {
        do {
            // TCP вместо QUIC — совместимость с Android java.net.Socket
            let parameters = NWParameters.tcp

            // Создание слушателя на стабильном порту 57697 с фоллбэком на динамический.
            // Occupied ports can also surface asynchronously as .waiting/.failed;
            // that path is handled in handleListenerState below.
            let listener: NWListener
            let activeSelection: ListenerPortSelection
            switch selection {
            case .preferred(let preferredPort):
                do {
                    listener = try NWListener(
                        using: parameters,
                        on: NWEndpoint.Port(rawValue: preferredPort)!
                    )
                    activeSelection = selection
                } catch {
                    logger.warning("Port \(preferredPort) unavailable, using dynamic port: \(error.localizedDescription)")
                    listener = try NWListener(using: parameters)
                    activeSelection = .dynamic
                }
            case .dynamic:
                listener = try NWListener(using: parameters)
                activeSelection = selection
            }

            // Настройка Bonjour (mDNS) — тип должен совпадать с Android NsdHelper
            listener.service = NWListener.Service(type: "_airpaste._tcp")
            self.listener = listener

            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let listener else { return }
                DispatchQueue.main.async {
                    self?.handleListenerState(
                        state,
                        listener: listener,
                        portSelection: activeSelection
                    )
                }
            }

            listener.newConnectionHandler = { [weak self] connection in
                self?.handleNewConnection(connection)
            }

            listener.start(queue: .main)
        } catch {
            listener = nil
            self.status = "Failed to start"
            logger.error("Could not start NWListener: \(error.localizedDescription)")
        }
    }

    private func handleListenerState(
        _ state: NWListener.State,
        listener: NWListener,
        portSelection: ListenerPortSelection
    ) {
        // Ignore late callbacks from a listener that was already replaced.
        guard self.listener === listener else { return }

        switch state {
        case .ready:
            status = "Активен (Готов)"
            logger.info("NWListener ready on port \(listener.port?.rawValue ?? 0)")

        case .waiting(let error):
            switch NetworkRecoveryPolicy.decision(for: state, portSelection: portSelection) {
            case .fallbackToDynamicPort:
                fallBackToDynamicPort(from: listener, error: error)
            case .ignore, .reportFailure:
                status = "Ожидание..."
                logger.warning("NWListener waiting: \(error.localizedDescription)")
            }

        case .failed(let error):
            switch NetworkRecoveryPolicy.decision(for: state, portSelection: portSelection) {
            case .fallbackToDynamicPort:
                fallBackToDynamicPort(from: listener, error: error)
            case .ignore, .reportFailure:
                status = "Ошибка: \(error.localizedDescription)"
                logger.error("NWListener failed: \(error.localizedDescription)")
            }

        case .cancelled:
            logger.info("NWListener cancelled")

        case .setup:
            break

        @unknown default:
            break
        }
    }

    private func fallBackToDynamicPort(from listener: NWListener, error: NWError) {
        guard self.listener === listener else { return }

        logger.warning(
            "Port \(NetworkRecoveryPolicy.preferredPort) became unavailable asynchronously; " +
            "retrying on a dynamic port: \(error.localizedDescription)"
        )
        self.listener = nil
        listener.stateUpdateHandler = nil
        listener.newConnectionHandler = nil
        listener.cancel()

        status = "Порт занят, используется динамический..."
        startListener(using: .dynamic)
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
                self?.connectionDetectors.removeValue(forKey: connId)
            case .cancelled:
                self?.logger.info("Connection cancelled")
                self?.connectionParsers.removeValue(forKey: connId)
                self?.connectionDetectors.removeValue(forKey: connId)
            default:
                break
            }
        }
        connection.start(queue: .main)
    }

    private func startReceiving(from connection: NWConnection) {
        let connId = ObjectIdentifier(connection)

        // Peek at the first byte so legacy file packets continue to stream
        // straight into FileTransferManager without pre-buffered payload bytes.
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] content, _, isComplete, error in
            guard let self = self else { return }
            if let error = error {
                self.logger.error("Initial receive error: \(error.localizedDescription)")
                self.cleanupConnection(connId)
                connection.cancel()
                return
            }

            guard let data = content, !data.isEmpty else {
                if isComplete {
                    self.cleanupConnection(connId)
                    connection.cancel()
                } else {
                    self.startReceiving(from: connection)
                }
                return
            }

            let detector = ProtocolDetector()
            self.connectionDetectors[connId] = detector
            let result = detector.receive(data)
            self.applyDetectionResult(
                result,
                isComplete: isComplete,
                from: connection,
                connId: connId,
                detector: detector
            )
        }
    }

    private func continueProtocolDetection(from connection: NWConnection, connId: ObjectIdentifier) {
        guard let detector = connectionDetectors[connId] else { return }

        // Buffer up to a complete AirWire header before handing bytes to the
        // stream parser. If the peer closes first, the partial buffer is still
        // classified and preserved.
        connection.receive(minimumIncompleteLength: StreamFrameParser.headerSize, maximumLength: 65536) { [weak self] content, _, isComplete, error in
            guard let self = self else { return }
            if let error = error {
                self.logger.error("Protocol detection receive error: \(error.localizedDescription)")
                self.cleanupConnection(connId)
                connection.cancel()
                return
            }

            var result: ProtocolDetector.Result?
            if let data = content, !data.isEmpty {
                result = detector.receive(data)
            }

            self.applyDetectionResult(
                result,
                isComplete: isComplete,
                from: connection,
                connId: connId,
                detector: detector
            )
        }
    }

    private func applyDetectionResult(
        _ result: ProtocolDetector.Result?,
        isComplete: Bool,
        from connection: NWConnection,
        connId: ObjectIdentifier,
        detector: ProtocolDetector
    ) {
        if let result = result {
            switch result {
            case .buffering:
                if isComplete {
                    connectionDetectors.removeValue(forKey: connId)
                    if let finalResult = detector.finishAtEOF() {
                        routeDetected(finalResult, from: connection, connId: connId)
                    } else {
                        cleanupConnection(connId)
                        connection.cancel()
                    }
                } else {
                    continueProtocolDetection(from: connection, connId: connId)
                }

            case .detected:
                connectionDetectors.removeValue(forKey: connId)
                routeDetected(result, from: connection, connId: connId)
            }
            return
        }

        if isComplete {
            connectionDetectors.removeValue(forKey: connId)
            if let finalResult = detector.finishAtEOF() {
                routeDetected(finalResult, from: connection, connId: connId)
            } else {
                cleanupConnection(connId)
                connection.cancel()
            }
        } else {
            continueProtocolDetection(from: connection, connId: connId)
        }
    }

    private func routeDetected(_ result: ProtocolDetector.Result, from connection: NWConnection, connId: ObjectIdentifier) {
        guard case let .detected(transport, bufferedBytes) = result else { return }

        switch transport {
        case .airWire:
            let parser = self.connectionParsers[connId] ?? {
                let newParser = StreamFrameParser()
                self.connectionParsers[connId] = newParser
                return newParser
            }()
            self.processAirWireBytes(bufferedBytes, from: connection, parser: parser)

        case .legacy:
            // Legacy packet format
            self.handleLegacyPacket(bufferedBytes, from: connection)
        }
    }

    private func cleanupConnection(_ connId: ObjectIdentifier) {
        connectionParsers.removeValue(forKey: connId)
        connectionDetectors.removeValue(forKey: connId)
    }

    private func processAirWireBytes(_ data: Data, from connection: NWConnection, parser: StreamFrameParser) {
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
                    let saveDir = FileTransferManager.shared.saveDirectory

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

        if packetType == .file {
            logger.error("Refusing plaintext legacy file packet (0x04)")
            connection.cancel()
            return
        }

        if packetType == .fileEncrypted {
            self.receiveFileMetadata(from: connection, type: packetType)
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

        self.receiveStandardHeader(from: connection, type: packetType)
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
            
            if packetType == .file {
                self.logger.error("Refusing plaintext legacy file packet (0x04)")
                connection.cancel()
                return
            }

            if packetType == .fileEncrypted {
                self.receiveFileMetadata(from: connection, type: packetType)
                return
            }

            self.receiveStandardHeader(from: connection, type: packetType)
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
        guard type != .file else {
            logger.error("Refusing to process plaintext legacy file payload")
            return
        }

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
        restartWorkItem?.cancel()
        restartWorkItem = nil
        stopListener()
        pathMonitor?.cancel()
        pathMonitor = nil
        lastNetworkSnapshot = nil
    }

    private func stopListener() {
        let current = listener
        listener = nil
        current?.stateUpdateHandler = nil
        current?.newConnectionHandler = nil
        current?.cancel()
    }
    
    /// Restart the listener when network changes (e.g., switching from hotspot to WiFi)
    func restart() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.restart()
            }
            return
        }

        logger.info("Restarting NetworkService listener due to network change...")
        restartWorkItem?.cancel()
        stopListener()
        status = "Перезапуск..."

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.restartWorkItem = nil
            self.startListener(using: .preferred(NetworkRecoveryPolicy.preferredPort))
        }
        restartWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: workItem)
    }
    
    private func startMonitoringNetworkChanges() {
        // Restarts only replace the listener, so this monitor must be
        // created exactly once per service start.
        guard pathMonitor == nil else { return }

        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            guard monitor != nil else { return }
            let snapshot = NetworkRecoveryPolicy.snapshot(
                for: path,
                addresses: NetworkRecoveryPolicy.currentInterfaceAddresses()
            )
            DispatchQueue.main.async { [weak self, weak monitor] in
                guard let self, let monitor, self.pathMonitor === monitor else { return }
                self.handleNetworkSnapshot(snapshot)
            }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
        logger.info("Network path monitor started")
    }

    private func handleNetworkSnapshot(_ snapshot: NetworkSnapshot) {
        guard let previous = lastNetworkSnapshot else {
            lastNetworkSnapshot = snapshot
            return
        }

        let shouldRestart = NetworkRecoveryPolicy.requiresRestart(
            previous: previous,
            current: snapshot
        )
        lastNetworkSnapshot = snapshot

        guard shouldRestart else { return }
        logger.info(
            "Physical network change detected: " +
            "\(previous.physicalInterfaceAddresses.description) → " +
            "\(snapshot.physicalInterfaceAddresses.description)"
        )
        restart()
    }
}

// Separate notifications for text vs image (replaces generic didReceiveClipboardData)
extension NSNotification.Name {
    static let didReceiveClipboardData = NSNotification.Name("didReceiveClipboardData")
    static let didReceiveTextData = NSNotification.Name("didReceiveTextData")
    static let didReceiveImageData = NSNotification.Name("didReceiveImageData")
}
