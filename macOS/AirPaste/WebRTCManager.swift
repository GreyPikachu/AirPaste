import Foundation
import LiveKitWebRTC
import FirebaseCore
import FirebaseFirestore
import CryptoKit
import OSLog
import Combine

/**
 * Этап 2, 3: WebRTC Signaling + P2P приём файла на Mac
 *
 * Использует LiveKitWebRTC (livekit/webrtc-xcframework) — поддерживает macOS 10.15+
 * Все классы имеют префикс LKRTC вместо RTC.
 *
 * Схема работы:
 * 1. Mac слушает Firestore коллекцию "airpaste_signaling"
 * 2. Когда Android присылает OFFER — Mac отвечает ANSWER
 * 3. После обмена ICE-кандидатами туннель поднят
 * 4. Файл принимается кусками (chunking) и пишется прямо на диск
 */
class WebRTCManager: NSObject {
    static let shared = WebRTCManager()
    private let logger = Logger(subsystem: "com.gp.AirPaste", category: "WebRTCManager")
    
    @Published var isConnected: Bool = false
    
    private var db: Firestore?
    private var roomId: String?
    private var listeners: [ListenerRegistration] = []
    
    private var peerConnectionFactory: LKRTCPeerConnectionFactory?
    private var peerConnection: LKRTCPeerConnection?
    private var dataChannel: LKRTCDataChannel?
    
    // Буфер для сборки файла
    private var incomingFileName: String?
    private var incomingFileSize: Int64 = 0
    private var receivedBytes: Int64 = 0
    private var fileHandle: FileHandle?
    private var destinationURL: URL?
    private var stagingURL: URL?
    private var webrtcTransferId: UUID?
    
    private override init() {
        super.init()
        LKRTCInitializeSSL()
        let encoderFactory = LKRTCDefaultVideoEncoderFactory()
        let decoderFactory = LKRTCDefaultVideoDecoderFactory()
        peerConnectionFactory = LKRTCPeerConnectionFactory(
            encoderFactory: encoderFactory,
            decoderFactory: decoderFactory
        )
    }
    
    private var lastUIUpdate = Date.distantPast
    
    // MARK: - Setup
    
    func start(sharedKey: SymmetricKey) {
        guard CloudRelayManager.shared.isEnabled, FirebaseApp.app() != nil else {
            logger.info("WebRTCManager: Cloud Relay is disabled or Firebase not configured. Skipping cloud signaling.")
            return
        }
        
        // Вычисляем roomId так же, как Android
        let keyData = sharedKey.withUnsafeBytes { Data(Array($0)) }
        let hash = SHA256.hash(data: keyData)
        self.roomId = hash.compactMap { String(format: "%02x", $0) }.joined().prefix(32).description
        self.db = Firestore.firestore()
        
        logger.info("WebRTCManager started, room: \(self.roomId!)")
        listenForOffer()
    }
    
    func stop() {
        listeners.forEach { $0.remove() }
        listeners.removeAll()
        cleanup()
    }
    
    // MARK: - Signaling: Слушаем OFFER от Android
    
    private func listenForOffer() {
        guard let roomId = roomId, let db = db else { return }
        
        let docPath = "airpaste_signaling/\(roomId)_\(SignalType.offer)"
        let listener = db.document(docPath).addSnapshotListener { [weak self] snapshot, error in
            guard let self = self else { return }
            guard let data = snapshot?.data(),
                  let base64 = data["data"] as? String,
                  let sender = data["sender"] as? String,
                  sender == "android",
                  let payloadData = Data(base64Encoded: base64),
                  let sdpString = String(data: payloadData, encoding: .utf8) else { return }
            
            self.logger.info("Received WebRTC OFFER from Android")
            self.handleOffer(sdpString: sdpString)
        }
        listeners.append(listener)
        
    }
    
    // MARK: - Signaling: ICE listeners removed as we bundle candidates into SDP
    
    // MARK: - WebRTC: Создаём PeerConnection и отвечаем ANSWER
    
    private func handleOffer(sdpString: String) {
        createPeerConnection()
        
        let sdp = LKRTCSessionDescription(type: .offer, sdp: sdpString)
        peerConnection?.setRemoteDescription(sdp, completionHandler: { [weak self] error in
            guard let self = self else { return }
            if let error = error {
                self.logger.error("setRemoteDescription failed: \(error.localizedDescription)")
                return
            }
            self.logger.info("Remote SDP (OFFER) set. Creating ANSWER...")
            self.createAnswer()
        })
    }
    
    private func createPeerConnection() {
        let iceServers = [
            LKRTCIceServer(urlStrings: ["stun:stun.l.google.com:19302"]),
            LKRTCIceServer(urlStrings: ["stun:stun1.l.google.com:19302"])
        ]
        
        let config = LKRTCConfiguration()
        config.iceServers = iceServers
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherOnce
        
        let constraints = LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        peerConnection = peerConnectionFactory?.peerConnection(with: config, constraints: constraints, delegate: self)
    }
    
    private func createAnswer() {
        let constraints = LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        peerConnection?.answer(for: constraints, completionHandler: { [weak self] sdp, error in
            guard let self = self, let sdp = sdp else {
                self?.logger.error("createAnswer failed: \(error?.localizedDescription ?? "unknown")")
                return
            }
            self.peerConnection?.setLocalDescription(sdp, completionHandler: { [weak self] error in
                guard let self = self else { return }
                if let error = error {
                    self.logger.error("setLocalDescription failed: \(error.localizedDescription)")
                    return
                }
                self.logger.info("Local SDP set. Waiting for ICE gathering to complete...")
            })
        })
    }
    
    // MARK: - Signaling: Отправляем ANSWER в Firestore
    
    private func sendAnswer(sdp: String) {
        guard let roomId = roomId else { return }
        let base64 = Data(sdp.utf8).base64EncodedString()
        let docPath = "airpaste_signaling/\(roomId)_\(SignalType.answer)"
        db?.document(docPath).setData([
            "type": SignalType.answer,
            "data": base64,
            "sender": "mac",
            "timestamp": Int(Date().timeIntervalSince1970 * 1000)
        ]) { [weak self] error in
            if let error = error {
                self?.logger.error("Failed to send ANSWER: \(error.localizedDescription)")
            } else {
                self?.logger.info("ANSWER sent to Firestore successfully!")
            }
        }
    }
    
    // MARK: - Приём файла по DataChannel
    
    private func handleIncomingMessage(_ buffer: LKRTCDataBuffer) {
        if !buffer.isBinary, let text = String(data: buffer.data, encoding: .utf8) {
            handleMetadata(text)
        } else {
            handleChunk(buffer.data)
        }
    }
    
    private func handleMetadata(_ json: String) {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            logger.error("Failed to parse file metadata: \(json)")
            return
        }
        
        if let type = obj["type"] as? String, type == "eof" {
            logger.info("Received EOF signal from Android. Finishing transfer.")
            finishReceiving(success: true)
            return
        }
        
        guard let name = obj["name"] as? String,
              let size = obj["size"] as? Int64 else {
            logger.error("Missing name or size in metadata: \(json)")
            return
        }

        let saveDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AirPaste", isDirectory: true)
        let transferId = UUID()
        let prepared: IncomingFileDestination.Prepared
        do {
            prepared = try IncomingFileDestination.prepare(
                rawName: name,
                transferId: transferId,
                saveDirectory: saveDir
            )
        } catch {
            logger.error("Rejected unsafe WebRTC filename \(name.debugDescription): \(error.localizedDescription)")
            return
        }

        // Use the validated destination component, not the raw network name.
        let safeFilename = prepared.destinationURL.lastPathComponent
        incomingFileName = safeFilename
        incomingFileSize = size
        receivedBytes = 0
        destinationURL = prepared.destinationURL
        stagingURL = prepared.stagingURL
        fileHandle = prepared.fileHandle
        
        // Register with FileTransferManager for UI progress
        let transfer = FileTransferManager.Transfer(id: transferId, filename: safeFilename, expectedSize: size)
        webrtcTransferId = transfer.id
        DispatchQueue.main.async {
            FileTransferManager.shared.activeTransfers.append(transfer)
            NotificationCenter.default.post(name: .transferDidStart, object: nil)
        }
        
        logger.info("Ready to receive file via P2P: \(safeFilename) (\(size) bytes)")
        
        // Send ACK back to Android so it starts sending chunks
        let ackJson = "{\"type\":\"ack\"}"
        if let ackData = ackJson.data(using: .utf8) {
            let ackBuffer = LKRTCDataBuffer(data: ackData, isBinary: false)
            dataChannel?.sendData(ackBuffer)
            logger.info("ACK sent to Android — ready to receive chunks")
        }
    }
    
    private func handleChunk(_ data: Data) {
        guard let handle = fileHandle else { return }
        
        if #available(macOS 10.15.4, *) {
            try? handle.write(contentsOf: data)
        } else {
            handle.write(data)
        }
        receivedBytes += Int64(data.count)
        
        // Update progress in FileTransferManager (throttled to 20 fps)
        let now = Date()
        if now.timeIntervalSince(lastUIUpdate) > 0.05 || (incomingFileSize > 0 && receivedBytes >= incomingFileSize) {
            lastUIUpdate = now
            if let transferId = webrtcTransferId {
                let currentBytes = receivedBytes
                DispatchQueue.main.async {
                    if let index = FileTransferManager.shared.activeTransfers.firstIndex(where: { $0.id == transferId }) {
                        FileTransferManager.shared.activeTransfers[index].receivedSize = currentBytes
                    }
                }
            }
        }
        
        if incomingFileSize > 0 && receivedBytes >= incomingFileSize {
            finishReceiving(success: true)
        }
    }
    
    private func finishReceiving(success: Bool) {
        guard fileHandle != nil || stagingURL != nil else { return }

        if #available(macOS 10.15, *) {
            try? fileHandle?.close()
        } else {
            fileHandle?.closeFile()
        }
        fileHandle = nil

        var committedURL: URL?
        if success, let staging = stagingURL, let destination = destinationURL {
            do {
                committedURL = try IncomingFileDestination.commit(
                    stagingURL: staging,
                    preferredName: destination.lastPathComponent,
                    saveDirectory: destination.deletingLastPathComponent()
                )
            } catch {
                logger.error("Failed to commit WebRTC staging file: \(error.localizedDescription)")
                try? FileManager.default.removeItem(at: staging)
            }
        } else if let staging = stagingURL {
            try? FileManager.default.removeItem(at: staging)
        }
        stagingURL = nil
        destinationURL = nil

        let receivedName = incomingFileName
        incomingFileSize = 0
        receivedBytes = 0

        if let url = committedURL, let name = receivedName {
            logger.info("File received via WebRTC P2P: \(name)")
            DispatchQueue.main.async { [weak self] in
                // Remove from active transfers
                if let transferId = self?.webrtcTransferId,
                   let index = FileTransferManager.shared.activeTransfers.firstIndex(where: { $0.id == transferId }) {
                    FileTransferManager.shared.activeTransfers.remove(at: index)
                }
                self?.webrtcTransferId = nil
                
                NotificationCenter.default.post(
                    name: .didUpdateClipboardHistory,
                    object: HistoryItem(text: "Файл (P2P): \(name)", fileURL: url)
                )
            }
        } else {
            // Failed transfer: remove from UI
            DispatchQueue.main.async { [weak self] in
                if let transferId = self?.webrtcTransferId,
                   let index = FileTransferManager.shared.activeTransfers.firstIndex(where: { $0.id == transferId }) {
                    FileTransferManager.shared.activeTransfers.remove(at: index)
                }
                self?.webrtcTransferId = nil
            }
        }
    }
    
    // MARK: - Cleanup
    
    /// Clean up only the connection (PeerConnection + DataChannel), keep Firestore listeners alive
    private func cleanupConnection() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.dataChannel?.close()
            self.dataChannel = nil
            self.peerConnection?.close()
            self.peerConnection = nil
            self.incomingFileName = nil
            self.incomingFileSize = 0
            self.receivedBytes = 0
            self.fileHandle = nil
            if let staging = self.stagingURL {
                try? FileManager.default.removeItem(at: staging)
            }
            self.stagingURL = nil
            self.destinationURL = nil
            self.logger.info("WebRTC connection cleaned up (listeners still active)")
        }
    }
    
    /// Full cleanup — also removes Firestore listeners
    private func cleanup() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.dataChannel?.close()
            self.dataChannel = nil
            self.peerConnection?.close()
            self.peerConnection = nil
            // DO NOT set peerConnectionFactory = nil, we reuse it!
            self.incomingFileName = nil
            self.incomingFileSize = 0
            self.receivedBytes = 0
            self.fileHandle = nil
            if let staging = self.stagingURL {
                try? FileManager.default.removeItem(at: staging)
            }
            self.stagingURL = nil
            self.destinationURL = nil
            self.logger.info("WebRTC resources cleaned up")
        }
    }
    
    // MARK: - Constants
    
    private enum SignalType {
        static let offer = "webrtc_offer"
        static let answer = "webrtc_answer"
        static let ice = "webrtc_ice"
    }
}

// MARK: - LKRTCPeerConnectionDelegate

extension WebRTCManager: LKRTCPeerConnectionDelegate {
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange stateChanged: LKRTCSignalingState) {
        logger.info("Signaling state: \(stateChanged.rawValue)")
    }
    
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didAdd stream: LKRTCMediaStream) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove stream: LKRTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: LKRTCPeerConnection) {}
    
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceConnectionState) {
        logger.info("ICE connection state: \(newState.rawValue)")
    }
    
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceGatheringState) {
        logger.info("ICE gathering state: \(newState.rawValue)")
        if newState == .complete {
            if let finalSdp = peerConnection.localDescription?.sdp {
                self.logger.info("ICE gathering complete. Sending bundled ANSWER to Android.")
                self.sendAnswer(sdp: finalSdp)
            }
        }
    }
    
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didGenerate candidate: LKRTCIceCandidate) {
        // We do not send candidates individually; they are bundled in the SDP when gathering completes.
    }
    
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove candidates: [LKRTCIceCandidate]) {}
    
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didOpen dataChannel: LKRTCDataChannel) {
        logger.info("DataChannel opened by Android!")
        self.dataChannel = dataChannel
        dataChannel.delegate = self
    }
    
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCPeerConnectionState) {
        logger.info("P2P connection state: \(newState.rawValue)")
        DispatchQueue.main.async { [weak self] in
            switch newState {
            case .connected:
                self?.isConnected = true
            case .disconnected, .failed, .closed:
                self?.isConnected = false
                self?.cleanupConnection()
            default:
                break
            }
        }
    }
}

// MARK: - LKRTCDataChannelDelegate

extension WebRTCManager: LKRTCDataChannelDelegate {
    func dataChannelDidChangeState(_ dataChannel: LKRTCDataChannel) {
        logger.info("DataChannel state changed: \(dataChannel.readyState.rawValue)")
    }
    
    func dataChannel(_ dataChannel: LKRTCDataChannel, didReceiveMessageWith buffer: LKRTCDataBuffer) {
        handleIncomingMessage(buffer)
    }
}
