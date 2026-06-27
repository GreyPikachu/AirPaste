import Foundation
import CryptoKit
import OSLog

class SecurityManager {
    static let shared = SecurityManager()
    private let logger = Logger(subsystem: "com.gp.AirPaste", category: "SecurityManager")
    
    private var sharedKey: SymmetricKey?
    
    var currentKey: SymmetricKey? {
        return sharedKey
    }
    
    // Имя устройства для отображения в QR/Хендшейке
    let deviceName = Host.current().localizedName ?? "Mac"
    
    private init() {
        if let base64Key = UserDefaults.standard.string(forKey: "AirPasteSharedKey"),
           let keyData = Data(base64Encoded: base64Key) {
            sharedKey = SymmetricKey(data: keyData)
            logger.info("Loaded persisted shared key")
        }
    }
    
    // MARK: - Key Management (compatible with Android CryptoManager)
    
    /// Sets up a shared key from a Base64-encoded 32-byte key string.
    /// This matches Android's CryptoManager.importKey(base64Key) format.
    func setupSharedKey(fromBase64 base64Key: String) {
        guard let keyData = Data(base64Encoded: base64Key), keyData.count == 32 else {
            logger.error("Invalid Base64 key (expected 32 bytes)")
            return
        }
        sharedKey = SymmetricKey(data: keyData)
        UserDefaults.standard.set(base64Key, forKey: "AirPasteSharedKey")
        logger.info("Shared key established from Base64 (32 bytes)")
    }
    
    /// Legacy: Sets up a key from a pairing code by hashing it.
    /// NOTE: This is NOT compatible with Android's key format.
    /// Use setupSharedKey(fromBase64:) for Android compatibility.
    func setupSharedKey(from pairingCode: String) {
        // First try to interpret as Base64 raw key (Android format)
        if let keyData = Data(base64Encoded: pairingCode), keyData.count == 32 {
            sharedKey = SymmetricKey(data: keyData)
            UserDefaults.standard.set(pairingCode, forKey: "AirPasteSharedKey")
            logger.info("Shared key established from Base64 key (Android format)")
            return
        }
        
        // Fallback: hash the pairing code (legacy behavior)
        let data = pairingCode.data(using: .utf8)!
        let hash = SHA256.hash(data: data)
        sharedKey = SymmetricKey(data: hash)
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
        sharedKey = key
        UserDefaults.standard.set(base64Key, forKey: "AirPasteSharedKey")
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
        UserDefaults.standard.removeObject(forKey: "AirPasteSharedKey")
        logger.info("Shared key cleared (unpaired)")
    }
}
