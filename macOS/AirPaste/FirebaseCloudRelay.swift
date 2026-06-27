import Foundation
import FirebaseCore
import FirebaseFirestore
import FirebaseAuth
import CryptoKit
import OSLog

class FirebaseCloudRelay {
    private let logger = Logger(subsystem: "com.gp.AirPaste", category: "FirebaseCloudRelay")
    private var db: Firestore?
    private var listenerRegistration: ListenerRegistration?
    private var roomId: String?
    private var onDataReceived: ((UInt8, Data) -> Void)?
    
    private var lastProcessedTimestamp: Int64 {
        get { Int64(UserDefaults.standard.double(forKey: "cloudRelayLastTimestamp_\(roomId ?? "")")) }
        set { UserDefaults.standard.set(Double(newValue), forKey: "cloudRelayLastTimestamp_\(roomId ?? "")") }
    }

    init() {
        if FirebaseApp.app() == nil {
            FirebaseApp.configure()
            logger.info("Firebase configured")
        }
        
        do {
            try Auth.auth().useUserAccessGroup(nil)
        } catch {
            logger.error("Failed to disable keychain sharing: \(error.localizedDescription)")
        }
    }

    func start(sharedSecret: SymmetricKey, onDataReceived: @escaping (UInt8, Data) -> Void) {
        self.onDataReceived = onDataReceived
        self.db = Firestore.firestore()
        
        // Calculate roomId: SHA-256 of the symmetric key
        let keyData = sharedSecret.withUnsafeBytes { Data(Array($0)) }
        let hash = SHA256.hash(data: keyData)
        self.roomId = hash.compactMap { String(format: "%02x", $0) }.joined().prefix(32).description
        
        self.logger.info("Listening to Cloud Relay room: \(self.roomId!)")
        self.listenToRelay()
    }

    private func listenToRelay() {
        guard let roomId = roomId, let db = db else { return }
        
        // Listen to the single document
        listenerRegistration = db.collection("airpaste").document(roomId)
            .addSnapshotListener { [weak self] documentSnapshot, error in
                guard let self = self else { return }
                
                if let error = error {
                    self.logger.error("Error listening to Firestore: \(error.localizedDescription)")
                    return
                }
                
                guard let document = documentSnapshot else {
                    self.logger.error("Document is nil!")
                    return
                }
                
                if !document.exists {
                    self.logger.info("Document does not exist yet (room: \(roomId))")
                    return
                }
                
                guard let data = document.data() else {
                    self.logger.error("Document has no data!")
                    return
                }
                
                self.logger.info("Snapshot received: \(data.keys)")
                
                // Read fields safely
                guard let typeNum = data["type"] as? NSNumber,
                      let base64Data = data["data"] as? String,
                      let sender = data["sender"] as? String else {
                    self.logger.error("Failed to parse document fields: type=\(data["type"] != nil), data=\(data["data"] != nil), sender=\(data["sender"] != nil)")
                    return
                }
                
                guard sender == "android" else {
                    self.logger.info("Ignoring message from sender: \(sender)")
                    return
                }
                
                // Проверяем метку времени, чтобы не дублировать старые сообщения при перезапуске
                // Firestore SDK возвращает integerValue как NSNumber, REST API может вернуть String
                let timestamp: Int64
                if let ts = data["timestamp"] as? NSNumber {
                    timestamp = ts.int64Value
                } else if let ts = data["timestamp"] as? String, let parsed = Int64(ts) {
                    timestamp = parsed
                } else {
                    self.logger.warning("Could not parse timestamp field. Raw value: \(String(describing: data["timestamp"])), type: \(type(of: data["timestamp"]))")
                    timestamp = 0
                }
                
                if timestamp == 0 {
                    self.logger.info("Ignoring legacy message without timestamp.")
                    return
                }
                
                if timestamp <= self.lastProcessedTimestamp {
                    self.logger.info("Ignoring old message from Cloud Relay (timestamp: \(timestamp))")
                    return
                }
                
                self.lastProcessedTimestamp = timestamp
                
                let typeInt = typeNum.intValue
                
                // Decode base64
                guard let payload = Data(base64Encoded: base64Data) else {
                    self.logger.error("Failed to decode base64 from Firestore")
                    return
                }
                
                self.logger.info("Received data from Cloud Relay! type=\(typeInt) size=\(payload.count)")
                
                // Pass to callback
                self.onDataReceived?(UInt8(typeInt), payload)
            }
    }

    func stop() {
        listenerRegistration?.remove()
        listenerRegistration = nil
        logger.info("Stopped listening to Cloud Relay")
    }
}
