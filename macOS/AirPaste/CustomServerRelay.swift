import Foundation
import CryptoKit
import OSLog
import Combine

/// Validates and normalizes a user-supplied custom relay endpoint.
///
/// Bare host names are upgraded to WSS. Cleartext `ws://` is accepted only by
/// debug builds; release builds require WSS so relay traffic is never sent in
/// clear text to a remote host.
enum RelayEndpointPolicy {
    enum ValidationError: Equatable {
        case empty
        case unsupportedScheme
        case malformed
        case queryOrFragmentNotAllowed
        case cleartextNotAllowed

        var message: String {
            switch self {
            case .empty:
                return "Укажите адрес сервера ретрансляции"
            case .unsupportedScheme:
                return "Поддерживаются только адреса ws:// и wss://"
            case .malformed:
                return "Некорректный формат адреса сервера"
            case .queryOrFragmentNotAllowed:
                return "Адрес сервера не должен содержать query или fragment"
            case .cleartextNotAllowed:
                return "Небезопасный ws:// запрещён. Используйте wss:// или локальный debug-билд."
            }
        }
    }

    struct ValidationResult {
        let normalizedURL: String?
        let error: ValidationError?

        var isValid: Bool { normalizedURL != nil }
        var message: String { error?.message ?? "" }
    }

    static var allowsCleartext: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    static func normalize(_ raw: String) -> ValidationResult {
        normalize(raw, allowCleartext: allowsCleartext)
    }

    static func normalize(_ raw: String, allowCleartext: Bool) -> ValidationResult {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ValidationResult(normalizedURL: nil, error: .empty)
        }

        let lowercased = trimmed.lowercased()
        let candidate: String
        if lowercased.hasPrefix("ws://") || lowercased.hasPrefix("wss://") {
            candidate = trimmed
        } else if trimmed.contains("://") {
            return ValidationResult(normalizedURL: nil, error: .unsupportedScheme)
        } else {
            // A bare host must never silently downgrade to cleartext.
            candidate = "wss://" + trimmed
        }

        guard let components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss",
              let host = components.host,
              !host.isEmpty else {
            return ValidationResult(normalizedURL: nil, error: .malformed)
        }

        if components.query != nil || components.fragment != nil {
            return ValidationResult(normalizedURL: nil, error: .queryOrFragmentNotAllowed)
        }

        if scheme == "ws" && !allowCleartext {
            return ValidationResult(normalizedURL: nil, error: .cleartextNotAllowed)
        }

        var normalized = candidate
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return ValidationResult(normalizedURL: normalized, error: nil)
    }
}

/// High-performance WebSocket client for AirPaste custom relay daemon (TASK-031).
/// Connects to a private Go relay server over WSS in production
/// (e.g. wss://relay.example.com/ws). There is no built-in default endpoint:
/// the user must configure one explicitly.
/// Handles presence events (peer online/offline) strictly without emojis and streams E2EE binary payloads.
class CustomServerRelay: ObservableObject {
    static let shared = CustomServerRelay()
    private let logger = Logger(subsystem: "com.gp.AirPaste", category: "CustomServerRelay")
    
    // MARK: - Published State
    @Published var isConnected: Bool = false
    @Published var isPeerOnline: Bool = false
    @Published var peerRole: String = "android"
    @Published var lastPingLatencyMs: Int? = nil
    
    // MARK: - Private Properties
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var isRunning: Bool = false
    private var roomId: String?
    private var lastSharedSecret: SymmetricKey?
    private var onDataReceived: ((UInt8, Data) -> Void)?
    
    private var reconnectAttempt: Int = 0
    private var reconnectWorkItem: DispatchWorkItem?
    private let reconnectQueue = DispatchQueue(label: "com.gp.AirPaste.CustomServerRelay.reconnect")
    
    // Configuration Keys in UserDefaults
    static let enabledKey = "custom_relay_enabled"
    static let urlKey = "custom_relay_url"
    static let tokenKey = "custom_relay_token"
    static let losslessMediaKey = "lossless_media_enabled"
    
    var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: Self.enabledKey)
    }
    
    var serverUrl: String {
        UserDefaults.standard.string(forKey: Self.urlKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    
    var authToken: String {
        UserDefaults.standard.string(forKey: Self.tokenKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    
    var isLosslessMediaEnabled: Bool {
        UserDefaults.standard.bool(forKey: Self.losslessMediaKey)
    }
    
    func saveConfig(enabled: Bool, url: String, token: String) {
        let trimmedUrl = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        UserDefaults.standard.set(trimmedUrl, forKey: Self.urlKey)
        UserDefaults.standard.set(trimmedToken, forKey: Self.tokenKey)
        
        NotificationCenter.default.post(name: Notification.Name("CustomRelayConfigChanged"), object: nil)
    }
    
    private init() {
        NotificationCenter.default.addObserver(
            forName: Notification.Name("CustomRelayConfigChanged"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleConfigChanged()
        }
    }
    
    // MARK: - Lifecycle
    
    func start(sharedSecret: SymmetricKey, onDataReceived: @escaping (UInt8, Data) -> Void) {
        self.lastSharedSecret = sharedSecret
        self.onDataReceived = onDataReceived
        
        guard isEnabled else {
            logger.info("CustomServerRelay is disabled in settings. Idle.")
            stop()
            return
        }

        let validation = RelayEndpointPolicy.normalize(serverUrl)
        guard validation.isValid else {
            logger.error("Custom relay enabled without a valid endpoint: \(validation.message)")
            stop()
            return
        }
        
        // Calculate roomId: SHA-256 of the shared key (first 32 hex chars, matching Go relay & Firebase)
        let keyData = sharedSecret.withUnsafeBytes { Data(Array($0)) }
        let hash = SHA256.hash(data: keyData)
        self.roomId = hash.compactMap { String(format: "%02x", $0) }.joined().prefix(32).description
        
        self.isRunning = true
        self.reconnectAttempt = 0
        connect()
    }
    
    func stop() {
        isRunning = false
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        
        session?.finishTasksAndInvalidate()
        session = nil
        
        DispatchQueue.main.async {
            self.isConnected = false
            self.isPeerOnline = false
            self.lastPingLatencyMs = nil
        }
        
        logger.info("CustomServerRelay stopped")
    }
    
    func restartIfRunning() {
        if let secret = lastSharedSecret, let callback = onDataReceived {
            start(sharedSecret: secret, onDataReceived: callback)
        }
    }
    
    private func handleConfigChanged() {
        logger.info("CustomServerRelay configuration changed. Re-evaluating connection...")
        if isEnabled {
            restartIfRunning()
        } else {
            stop()
        }
    }
    
    // MARK: - Connection
    
    private func connect() {
        guard isRunning, let roomId = roomId else { return }
        
        // Cancel existing task/session
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        session?.finishTasksAndInvalidate()
        
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 0
        let newSession = URLSession(configuration: config)
        self.session = newSession
        
        let validation = RelayEndpointPolicy.normalize(serverUrl)
        guard let baseStr = validation.normalizedURL else {
            logger.error("Invalid custom relay URL: \(validation.message)")
            stop()
            return
        }
        
        var queryItems = [
            URLQueryItem(name: "room", value: roomId),
            URLQueryItem(name: "role", value: "macos")
        ]
        if !authToken.isEmpty {
            queryItems.append(URLQueryItem(name: "token", value: authToken))
        }
        
        guard var components = URLComponents(string: baseStr + "/ws") else {
            logger.error("Invalid custom relay URL: \(baseStr)")
            scheduleReconnect()
            return
        }
        components.queryItems = queryItems
        
        guard let url = components.url else {
            logger.error("Failed to construct URL from components: \(components)")
            scheduleReconnect()
            return
        }
        
        logger.info("Connecting to Custom Relay: \(url.host ?? ""):\(url.port ?? 0)...")
        
        let wsTask = newSession.webSocketTask(with: url)
        wsTask.maximumMessageSize = 64 * 1024 * 1024 // 64 MB
        self.task = wsTask
        wsTask.resume()
        
        // Send initial ping to verify connection early
        sendPing()
        
        // Start read loop
        listen(for: wsTask)
    }
    
    private func listen(for currentTask: URLSessionWebSocketTask) {
        currentTask.receive { [weak self] result in
            guard let self = self else { return }
            
            // Check if this task is still the active one
            guard self.task === currentTask && self.isRunning else { return }
            
            switch result {
            case .success(let message):
                self.reconnectAttempt = 0
                if !self.isConnected {
                    DispatchQueue.main.async {
                        self.isConnected = true
                    }
                }
                
                self.handleIncomingMessage(message)
                // Continue listening
                self.listen(for: currentTask)
                
            case .failure(let error):
                self.logger.warning("Custom relay receive error: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self.isConnected = false
                    self.isPeerOnline = false
                }
                self.scheduleReconnect()
            }
        }
    }
    
    private func handleIncomingMessage(_ message: URLSessionWebSocketTask.Message) {
        autoreleasepool {
            switch message {
            case .string(let text):
                handleTextMessage(text)
            case .data(let data):
                handleBinaryMessage(data)
            @unknown default:
                break
            }
        }
    }
    
    private func handleTextMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            logger.debug("Unknown or invalid text frame: \(text)")
            return
        }
        
        switch type {
        case "init":
            let role = json["role"] as? String ?? ""
            let room = json["room"] as? String ?? ""
            logger.info("Relay handshake established. Role: \(role), Room: \(room)")
            DispatchQueue.main.async {
                self.isConnected = true
            }
            
        case "presence":
            let peer = json["peer"] as? String ?? "android"
            let status = json["status"] as? String ?? "offline"
            let isOnline = (status == "online")
            logger.info("Presence update: peer=\(peer), status=\(status)")
            
            DispatchQueue.main.async {
                self.peerRole = peer
                self.isPeerOnline = isOnline
            }
            
        case "pong":
            logger.debug("Received pong from relay")
            
        default:
            logger.debug("Unhandled text message type: \(type)")
        }
    }
    
    private func handleBinaryMessage(_ data: Data) {
        guard data.count >= 1 else { return }
        let byte0 = data[0]
        let isAirWireV3 = (data.count >= StreamFrameParser.headerSize) &&
            (((byte0 >> 4) == 3) || (byte0 == 0x22) || (byte0 == 0x23))

        if isAirWireV3, let masterKey = lastSharedSecret ?? SecurityManager.shared.currentKey {
            handleAirWireV3Frame(data, masterKey: masterKey)
            return
        }

        let packetType = data[0]
        let payload = data.subdata(in: 1..<data.count)

        logger.info("Received legacy binary payload from relay: type=\(packetType), size=\(payload.count) bytes")
        onDataReceived?(packetType, payload)
    }

    private func handleAirWireV3Frame(_ rawFrame: Data, masterKey: SymmetricKey) {
        do {
            let header = try StreamFrameParser.parseHeader(rawFrame)
            let sessionKey = AirWireHkdf.deriveSessionKey(masterKey: masterKey, transferId: header.transferId)
            let (_, decryptedPayload) = try StreamFrameParser.decodeSingleFrame(rawFrame, using: sessionKey)

            logger.info("Received AirWire v3 frame via relay: type=\(header.frameType), transferId=\(header.transferId), size=\(decryptedPayload.count) bytes")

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
                            userInfo: ["source": "status_relay".localized]
                        )
                    },
                    onImageDecoded: { imgData, isScreenshot in
                        NotificationCenter.default.post(
                            name: .didReceiveImageData,
                            object: imgData,
                            userInfo: ["source": "status_relay".localized, "isScreenshot": isScreenshot]
                        )
                    }
                ) {
                    self.sendRawBinary(controlFrame)
                }
            }
        } catch {
            logger.error("Failed to parse AirWire v3 frame from relay: \(error.localizedDescription)")
        }
    }

    // MARK: - Sending

    func sendRawBinary(_ data: Data, completion: ((Bool) -> Void)? = nil) {
        guard isConnected, let task = task else {
            completion?(false)
            return
        }

        task.send(.data(data)) { [weak self] error in
            if let error = error {
                self?.logger.error("Failed to send raw binary packet over relay: \(error.localizedDescription)")
                completion?(false)
            } else {
                completion?(true)
            }
        }
    }

    func sendData(type: UInt8, data: Data, completion: ((Bool) -> Void)? = nil) {
        guard isConnected, let task = task else {
            completion?(false)
            return
        }
        
        var packet = Data([type])
        packet.append(data)
        
        task.send(.data(packet)) { [weak self] error in
            if let error = error {
                self?.logger.error("Failed to send binary packet over relay: \(error.localizedDescription)")
                completion?(false)
            } else {
                completion?(true)
            }
        }
    }
    
    func sendPing() {
        guard let task = task else { return }
        let start = DispatchTime.now()
        task.sendPing { [weak self] error in
            guard let self = self else { return }
            if let error = error {
                self.logger.debug("Ping failed: \(error.localizedDescription)")
            } else {
                let elapsedNs = DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds
                let elapsedMs = Int(elapsedNs / 1_000_000)
                DispatchQueue.main.async {
                    self.isConnected = true
                    self.lastPingLatencyMs = elapsedMs
                }
            }
        }
    }
    
    // MARK: - Reconnection
    
    private func scheduleReconnect() {
        guard isRunning else { return }
        
        reconnectWorkItem?.cancel()
        
        reconnectAttempt += 1
        // Exponential backoff with jitter: min(30s, 1s * 2^(attempt-1)) + jitter
        let baseDelay = min(30.0, pow(2.0, Double(reconnectAttempt - 1)))
        let jitter = Double.random(in: 0.1...0.5)
        let delay = baseDelay + jitter
        
        logger.info("Scheduling reconnect attempt \(self.reconnectAttempt) in \(String(format: "%.1f", delay))s")
        
        let workItem = DispatchWorkItem { [weak self] in
            self?.connect()
        }
        self.reconnectWorkItem = workItem
        reconnectQueue.asyncAfter(deadline: .now() + delay, execute: workItem)
    }
    
    // MARK: - Connection Probe & Diagnostics (TASK-033)
    
    /// Tests connection to a custom relay server without interrupting active runtime sessions.
    /// Opens an ephemeral WebSocket probe task to the target URL, verifies handshake and ping RTT.
    static func testConnection(urlStr: String, token: String) async -> (success: Bool, latencyMs: Int?, message: String) {
        let validation = RelayEndpointPolicy.normalize(urlStr)
        guard let baseStr = validation.normalizedURL else {
            return (false, nil, validation.message)
        }
        
        var queryItems = [
            URLQueryItem(name: "room", value: "__probe__"),
            URLQueryItem(name: "role", value: "macos")
        ]
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedToken.isEmpty {
            queryItems.append(URLQueryItem(name: "token", value: trimmedToken))
        }
        
        guard var components = URLComponents(string: baseStr + "/ws") else {
            return (false, nil, "Некорректный формат адреса сервера")
        }
        components.queryItems = queryItems
        
        guard let url = components.url else {
            return (false, nil, "Не удалось сформировать адрес подключения")
        }
        
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6.0
        config.timeoutIntervalForResource = 6.0
        let probeSession = URLSession(configuration: config)
        let probeTask = probeSession.webSocketTask(with: url)
        probeTask.resume()
        
        let start = DispatchTime.now()
        
        final class SafeContinuationBox<T>: @unchecked Sendable {
            private var cont: CheckedContinuation<T, Never>?
            private let lock = NSLock()
            
            init(_ cont: CheckedContinuation<T, Never>) {
                self.cont = cont
            }
            
            func resume(returning val: T) {
                lock.lock()
                defer { lock.unlock() }
                if let c = cont {
                    cont = nil
                    c.resume(returning: val)
                }
            }
        }
        
        return await withCheckedContinuation { continuation in
            let safeBox = SafeContinuationBox(continuation)
            
            // Watchdog: prevent indefinite hanging if server doesn't respond
            DispatchQueue.global().asyncAfter(deadline: .now() + 7.0) {
                probeTask.cancel(with: .normalClosure, reason: nil)
                probeSession.finishTasksAndInvalidate()
                safeBox.resume(returning: (false, nil, "Таймаут подключения: сервер не ответил за 7 секунд"))
            }
            
            probeTask.receive { result in
                let elapsedNs = DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds
                let latencyMs = max(1, Int(elapsedNs / 1_000_000))
                
                probeTask.cancel(with: .normalClosure, reason: nil)
                probeSession.finishTasksAndInvalidate()
                
                switch result {
                case .success:
                    safeBox.resume(returning: (true, latencyMs, "Подключение успешно! Задержка: \(latencyMs) мс"))
                case .failure(let error):
                    let nsError = error as NSError
                    if nsError.domain == NSPOSIXErrorDomain && nsError.code == 61 {
                        safeBox.resume(returning: (false, nil, "Соединение отклонено (порт закрыт или сервер выключен)"))
                    } else if (nsError.domain == NSURLErrorDomain && nsError.code == -1011) || error.localizedDescription.contains("401") {
                        safeBox.resume(returning: (false, nil, "Ошибка 401: Неверный токен авторизации"))
                    } else {
                        safeBox.resume(returning: (false, nil, "Ошибка подключения: \(error.localizedDescription)"))
                    }
                }
            }
        }
    }
}
