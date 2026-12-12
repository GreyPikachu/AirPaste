import Foundation
import CryptoKit
import OSLog
import Security

class SecurityManager {
    static let shared = SecurityManager()

    private static let legacyUserDefaultsKey = "AirPasteSharedKey"
    private static let keyByteCount = 32

    private let logger = AppLogger(category: "SecurityManager")
    private let keychainService: String
    private let keychainAccount: String
    private let userDefaults: UserDefaults
    
    private var sharedKey: SymmetricKey?
    
    var currentKey: SymmetricKey? {
        return sharedKey
    }
    
    // Имя устройства для отображения в QR/Хендшейке
    let deviceName = Host.current().localizedName ?? "Mac"
    
    init(
        keychainService: String = "com.gp.AirPaste",
        keychainAccount: String = "AirPasteSharedKey",
        userDefaults: UserDefaults = .standard
    ) {
        self.keychainService = keychainService
        self.keychainAccount = keychainAccount
        self.userDefaults = userDefaults
        restoreSharedKey()
    }
    
    // MARK: - Key Management (compatible with Android CryptoManager)
    
    /// Sets up a shared key from a Base64-encoded 32-byte key string.
    /// This matches Android's CryptoManager.importKey(base64Key) format.
    func setupSharedKey(fromBase64 base64Key: String) {
        guard let keyData = Data(base64Encoded: base64Key), keyData.count == 32 else {
            logger.error("Invalid Base64 key (expected 32 bytes)")
            return
        }
        establishSharedKey(SymmetricKey(data: keyData))
        logger.info("Shared key established from Base64 (32 bytes)")
    }
    
    /// Legacy: Sets up a key from a pairing code by hashing it.
    /// NOTE: This is NOT compatible with Android's key format.
    /// Use setupSharedKey(fromBase64:) for Android compatibility.
    func setupSharedKey(from pairingCode: String) {
        // First try to interpret as Base64 raw key (Android format)
        if let keyData = Data(base64Encoded: pairingCode), keyData.count == 32 {
            establishSharedKey(SymmetricKey(data: keyData))
            logger.info("Shared key established from Base64 key (Android format)")
            return
        }
        
        // Fallback: hash the pairing code (legacy behavior)
        let data = pairingCode.data(using: .utf8)!
        let hash = SHA256.hash(data: data)
        establishSharedKey(SymmetricKey(data: hash))
        logger.info("Shared key established from pairing code hash (legacy)")
    }
    
    // MARK: - Decryption (compatible with Android CryptoManager wire format)
    //
    // Android wire format:
    //   [IV_LEN: 1 byte (always 12)] [IV: 12 bytes] [CIPHERTEXT + GCM_TAG (16 bytes)]
    //
    // CryptoKit SealedBox(combined:) expects:
    //   [NONCE: 12 bytes] [CIPHERTEXT] [TAG: 16 bytes]
    //
    // So we just strip the first byte (IV_LEN) and pass the rest to CryptoKit.
    
    func decrypt(data: Data) -> Data? {
        guard let key = sharedKey else {
            logger.warning("No shared key established. Decryption skipped.")
            return nil
        }
        
        guard data.count > 13 else { // 1 (IV_LEN) + 12 (IV) minimum
            logger.error("Encrypted payload too short: \(data.count) bytes")
            return nil
        }
        
        do {
            // Check if this looks like Android format (first byte = 12 = IV length)
            let ivLength = Int(data[data.startIndex])
            
            if ivLength == 12 && data.count > 1 + ivLength {
                // Android format: strip IV_LEN byte, rest is [NONCE][CIPHERTEXT][TAG]
                let sealedBoxData = data.subdata(in: (data.startIndex + 1)..<data.endIndex)
                let sealedBox = try AES.GCM.SealedBox(combined: sealedBoxData)
                let decryptedData = try AES.GCM.open(sealedBox, using: key)
                return decryptedData
            } else {
                // Try direct CryptoKit format (for local testing / Mac-to-Mac)
                let sealedBox = try AES.GCM.SealedBox(combined: data)
                let decryptedData = try AES.GCM.open(sealedBox, using: key)
                return decryptedData
            }
        } catch {
            logger.error("Decryption error: \(error.localizedDescription)")
            return nil
        }
    }
    
    func isPairingEstablished() -> Bool {
        return sharedKey != nil
    }
    
    /// Generates a random 32-byte AES-256 key and returns it as Base64.
    /// This is displayed as a QR code for the Android device to scan.
    /// Compatible with Android's CryptoManager.importKey(base64Key).
    func generatePairingCode() -> String {
        let key = SymmetricKey(size: .bits256)
        let keyData = key.withUnsafeBytes { Data($0) }
        let base64Key = keyData.base64EncodedString()
        
        // Also set this as our shared key
        establishSharedKey(key)
        logger.info("Generated new AES-256 pairing key")
        
        return base64Key
    }
    
    /// Returns the existing pairing key as Base64, or generates a new one if it doesn't exist.
    /// This prevents breaking existing pairings when adding a new device.
    func getCurrentOrGeneratePairingCode() -> String {
        if let key = sharedKey {
            let keyData = key.withUnsafeBytes { Data($0) }
            return keyData.base64EncodedString()
        } else {
            return generatePairingCode()
        }
    }
    
    /// Clears the stored key (unpairs the device).
    func clearKey() {
        sharedKey = nil
        let status = deleteKeychainItem()
        removeLegacyUserDefaultsKey()
        if status == errSecSuccess || status == errSecItemNotFound {
            logger.info("Shared key cleared (unpaired)")
        } else {
            logger.error("Shared key was cleared in memory, but Keychain deletion failed with status \(status)")
        }
    }

    // MARK: - Keychain persistence

    private enum KeychainLoadResult {
        case found(SymmetricKey)
        case notFound
        case invalid
        case failure(OSStatus)
    }

    private func restoreSharedKey() {
        switch loadKeyFromKeychain() {
        case .found(let key):
            sharedKey = key
            removeLegacyUserDefaultsKey()
            logger.info("Loaded shared key from Keychain")
        case .notFound:
            migrateLegacyUserDefaultsKey()
        case .invalid:
            logger.error("Ignoring invalid shared key in Keychain")
            deleteKeychainItem()
            migrateLegacyUserDefaultsKey()
        case .failure(let status):
            logger.error("Failed to load shared key from Keychain (status \(status))")
        }
    }

    private func migrateLegacyUserDefaultsKey() {
        guard let base64Key = userDefaults.string(forKey: Self.legacyUserDefaultsKey) else {
            return
        }
        guard let keyData = Data(base64Encoded: base64Key),
              keyData.count == Self.keyByteCount else {
            logger.error("Discarding invalid legacy shared key from UserDefaults")
            removeLegacyUserDefaultsKey()
            return
        }
        guard saveKeyDataToKeychain(keyData) else {
            logger.error("Failed to migrate shared key to Keychain; legacy value was left unchanged")
            return
        }

        sharedKey = SymmetricKey(data: keyData)
        removeLegacyUserDefaultsKey()
        logger.info("Migrated shared key from UserDefaults to Keychain")
    }

    private func establishSharedKey(_ key: SymmetricKey) {
        sharedKey = key
        if !saveKeyToKeychain(key) {
            logger.error("Shared key is active for this session but could not be persisted in Keychain")
        }
        removeLegacyUserDefaultsKey()
    }

    private func removeLegacyUserDefaultsKey() {
        guard userDefaults.object(forKey: Self.legacyUserDefaultsKey) != nil else {
            return
        }
        userDefaults.removeObject(forKey: Self.legacyUserDefaultsKey)
        userDefaults.synchronize()
    }

    private func keychainBaseQuery() -> [String: Any] {
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
    }

    private func loadKeyFromKeychain() -> KeychainLoadResult {
        var query = keychainBaseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let keyData = result as? Data, keyData.count == Self.keyByteCount else {
                return .invalid
            }
            return .found(SymmetricKey(data: keyData))
        case errSecItemNotFound:
            return .notFound
        default:
            return .failure(status)
        }
    }

    private func saveKeyToKeychain(_ key: SymmetricKey) -> Bool {
        let keyData = key.withUnsafeBytes { Data($0) }
        return saveKeyDataToKeychain(keyData)
    }

    private func saveKeyDataToKeychain(_ keyData: Data) -> Bool {
        guard keyData.count == Self.keyByteCount else {
            logger.error("Refusing to store a shared key with invalid length")
            return false
        }

        let query = keychainBaseQuery()
        let attributes: [String: Any] = [
            kSecValueData as String: keyData,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        guard updateStatus == errSecItemNotFound else {
            logger.error("Failed to update shared key in Keychain (status \(updateStatus))")
            return false
        }

        var addQuery = query
        addQuery[kSecValueData as String] = keyData
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            let retryStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            if retryStatus == errSecSuccess {
                return true
            }
            logger.error("Failed to update duplicate shared key in Keychain (status \(retryStatus))")
            return false
        }
        guard addStatus == errSecSuccess else {
            logger.error("Failed to add shared key to Keychain (status \(addStatus))")
            return false
        }
        return true
    }

    @discardableResult
    private func deleteKeychainItem() -> OSStatus {
        let status = SecItemDelete(keychainBaseQuery() as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            logger.error("Failed to delete shared key from Keychain (status \(status))")
        }
        return status
    }
}
