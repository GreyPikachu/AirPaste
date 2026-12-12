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
    private var startGeneration = 0
    
    private var lastProcessedTimestamp: Int64 {
        get { Int64(UserDefaults.standard.double(forKey: "cloudRelayLastTimestamp_\(roomId ?? "")")) }
        set { UserDefaults.standard.set(Double(newValue), forKey: "cloudRelayLastTimestamp_\(roomId ?? "")") }
    }

    private var lastSharedSecret: SymmetricKey?

    init() {
        configureFirebaseIfNeeded()
        
        NotificationCenter.default.addObserver(forName: Notification.Name("CloudRelayConfigChanged"), object: nil, queue: .main) { [weak self] _ in
            self?.handleConfigChanged()
        }
    }
    
    private func configureFirebaseIfNeeded() {
        if FirebaseApp.app() == nil {
            let relay = CloudRelayManager.shared
            if !relay.projectId.isEmpty && !relay.apiKey.isEmpty {
                let options = FirebaseOptions(googleAppID: "1:290119471573:ios:c92e5168027bf9cfb46d5c", gcmSenderID: "290119471573")
                options.projectID = relay.projectId
                options.apiKey = relay.apiKey
                options.storageBucket = "\(relay.projectId).firebasestorage.app"
                FirebaseApp.configure(options: options)
                logger.info("Firebase configured with dynamic credentials for project: \(relay.projectId)")
            } else if let filePath = Bundle.main.path(forResource: "GoogleService-Info", ofType: "plist"),
                      let options = FirebaseOptions(contentsOfFile: filePath) {
                FirebaseApp.configure(options: options)
                logger.info("Firebase configured from bundled GoogleService-Info.plist")
            } else {
                logger.info("Firebase not configured: credentials not provided in settings")
            }
        }
        
        do {
            try Auth.auth().useUserAccessGroup(nil)
        } catch {
            logger.error("Failed to disable keychain sharing: \(error.localizedDescription)")
        }
    }

    func start(sharedSecret: SymmetricKey, onDataReceived: @escaping (UInt8, Data) -> Void) {
        self.onDataReceived = onDataReceived
        self.lastSharedSecret = sharedSecret
        
        configureFirebaseIfNeeded()
        
        guard CloudRelayManager.shared.isEnabled, FirebaseApp.app() != nil else {
            self.logger.info("Cloud Relay is disabled or not configured. Idle.")
            return
        }

        listenerRegistration?.remove()
        listenerRegistration = nil
        startGeneration += 1
        let generation = startGeneration

        self.db = Firestore.firestore()
        
        // Calculate roomId: SHA-256 of the symmetric key
        let keyData = sharedSecret.withUnsafeBytes { Data(Array($0)) }
        let hash = SHA256.hash(data: keyData)
        self.roomId = hash.compactMap { String(format: "%02x", $0) }.joined().prefix(32).description

        self.logger.info("Listening to Cloud Relay room: \(self.roomId!)")

        ensureAnonymousAuth { [weak self] result in
            guard let self = self, self.startGeneration == generation else { return }

            switch result {
            case .failure(let error):
                self.logger.error("Cloud Relay authentication failed: \(error.localizedDescription). Enable Authentication → Anonymous in Firebase Console.")
            case .success(let uid):
                self.ensureRoomMembership(uid: uid) { [weak self] error in
                    guard let self = self, self.startGeneration == generation else { return }
                    if let error = error {
                        self.logger.error("Cloud Relay room membership failed: \(error.localizedDescription). Deploy the secure Firestore rules.")
                        return
                    }
                    self.listenToRelay()
                }
            }
        }
    }
    
    func stop() {
        startGeneration += 1
        listenerRegistration?.remove()
        listenerRegistration = nil
        db = nil
        logger.info("Stopped listening to Cloud Relay")
    }

    private func ensureAnonymousAuth(completion: @escaping (Result<String, Error>) -> Void) {
        if let uid = Auth.auth().currentUser?.uid {
            completion(.success(uid))
            return
        }

        Auth.auth().signInAnonymously { result, error in
            if let error = error {
                completion(.failure(error))
                return
            }
            guard let uid = result?.user.uid else {
                let error = NSError(
                    domain: "AirPaste.FirebaseCloudRelay",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Anonymous Firebase Auth returned no user"]
                )
                completion(.failure(error))
                return
            }
            self.logger.info("Firebase anonymous authentication ready")
            completion(.success(uid))
        }
    }

    private func ensureRoomMembership(uid: String, completion: @escaping (Error?) -> Void) {
        guard let db = db, let roomId = roomId else {
            completion(NSError(
                domain: "AirPaste.FirebaseCloudRelay",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Cloud Relay room is not initialized"]
            ))
            return
        }

        db.collection("users").document(uid).collection("rooms").document(roomId)
            .setData([
                "roomId": roomId,
                "ownerUid": uid,
                "updatedAt": FieldValue.serverTimestamp()
            ], merge: true) { error in
                completion(error)
            }
    }
    
    private func handleConfigChanged() {
        stop()
        let relay = CloudRelayManager.shared
        guard relay.isEnabled, !relay.projectId.isEmpty, !relay.apiKey.isEmpty else {
            logger.info("Cloud Relay disabled or credentials cleared.")
            return
        }
        
        if let currentApp = FirebaseApp.app(),
           (currentApp.options.projectID != relay.projectId || currentApp.options.apiKey != relay.apiKey) {
            logger.info("Re-configuring FirebaseApp for updated project credentials: \(relay.projectId)")
            currentApp.delete { [weak self] _ in
                DispatchQueue.main.async {
                    self?.reconnectWithNewConfig()
                }
            }
        } else {
            reconnectWithNewConfig()
        }
    }
    
    private func reconnectWithNewConfig() {
        if let secret = lastSharedSecret, let onData = onDataReceived {
            start(sharedSecret: secret, onDataReceived: onData)
        }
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

                guard base64Data.utf8.count <= FirestorePayloadLimits.maxBase64FieldBytes else {
                    self.logger.error("Rejecting Cloud Relay document: Base64 field exceeds Firestore payload limit")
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

                guard FirestorePayloadLimits.acceptsRawPayload(payload.count) else {
                    self.logger.error("Rejecting Cloud Relay payload: \(payload.count) raw bytes expand past the Firestore document limit")
                    return
                }
                
                self.logger.info("Received data from Cloud Relay! type=\(typeInt) size=\(payload.count)")
                
                // Pass to callback
                self.onDataReceived?(UInt8(typeInt), payload)
            }
    }
}
