package com.example.airpaste

import android.content.Context
import android.content.SharedPreferences
import android.util.Base64
import android.util.Log
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * AES-256-GCM encryption manager for AirPaste.
 *
 * Manages a shared secret key used to encrypt all data before transmission.
 * The key is exchanged during QR-code pairing and stored in SharedPreferences
 * (encrypted with Android's EncryptedSharedPreferences in production).
 *
 * Wire format of encrypted payload:
 * ```
 * [IV_LENGTH (1 byte)] [IV (12 bytes)] [CIPHERTEXT + GCM_TAG (N bytes)]
 * ```
 */
class CryptoManager(context: Context) {

    companion object {
        private const val TAG = "CryptoManager"
        private const val PREFS_NAME = "airpaste_crypto"
        private const val KEY_SHARED_SECRET = "shared_secret"
        private const val ALGORITHM = "AES"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        private const val GCM_IV_LENGTH = 12 // 96 bits, recommended for GCM
        private const val GCM_TAG_LENGTH = 128 // bits
    }

    private val prefs: SharedPreferences =
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    private var cachedKey: SecretKeySpec? = null

    init {
        // Load key from prefs if available
        reloadKey()
    }

    /**
     * Reloads the key from SharedPreferences. Useful if the key was updated by another component.
     */
    fun reloadKey() {
        loadKey()
    }

    /**
     * Whether a shared secret key is available for encryption.
     * Encryption is only performed when a key has been established via pairing.
     */
    val isKeyAvailable: Boolean
        get() = cachedKey != null

    /**
     * Encrypts plaintext bytes using AES-256-GCM.
     *
     * @param plainBytes The data to encrypt.
     * @return The encrypted payload (IV_LENGTH + IV + ciphertext+tag), or null if no key is available.
     */
    fun encrypt(plainBytes: ByteArray): ByteArray? {
        val key = cachedKey ?: run {
            Log.w(TAG, "Cannot encrypt: no shared secret key available")
            return null
        }

        return try {
            val cipher = Cipher.getInstance(TRANSFORMATION)
            val iv = ByteArray(GCM_IV_LENGTH)
            SecureRandom().nextBytes(iv)

            val gcmSpec = GCMParameterSpec(GCM_TAG_LENGTH, iv)
            cipher.init(Cipher.ENCRYPT_MODE, key, gcmSpec)
            val cipherText = cipher.doFinal(plainBytes)

            // Build wire format: [IV_LENGTH][IV][CIPHERTEXT+TAG]
            val result = ByteArray(1 + iv.size + cipherText.size)
            result[0] = iv.size.toByte()
            System.arraycopy(iv, 0, result, 1, iv.size)
            System.arraycopy(cipherText, 0, result, 1 + iv.size, cipherText.size)

            Log.d(TAG, "Encrypted ${plainBytes.size} bytes -> ${result.size} bytes")
            result
        } catch (e: Exception) {
            Log.e(TAG, "Encryption failed", e)
            null
        }
    }

    /**
     * Decrypts an encrypted payload produced by [encrypt].
     *
     * @param encryptedPayload The full wire-format payload (IV_LENGTH + IV + ciphertext+tag).
     * @return The decrypted plaintext bytes, or null on failure.
     */
    fun decrypt(encryptedPayload: ByteArray): ByteArray? {
        val key = cachedKey ?: run {
            Log.w(TAG, "Cannot decrypt: no shared secret key available")
            return null
        }

        return try {
            if (encryptedPayload.isEmpty()) {
                Log.e(TAG, "Empty encrypted payload")
                return null
            }

            val ivLength = encryptedPayload[0].toInt() and 0xFF
            if (encryptedPayload.size < 1 + ivLength) {
                Log.e(TAG, "Encrypted payload too short for IV")
                return null
            }

            val iv = encryptedPayload.copyOfRange(1, 1 + ivLength)
            val cipherText = encryptedPayload.copyOfRange(1 + ivLength, encryptedPayload.size)

            val cipher = Cipher.getInstance(TRANSFORMATION)
            val gcmSpec = GCMParameterSpec(GCM_TAG_LENGTH, iv)
            cipher.init(Cipher.DECRYPT_MODE, key, gcmSpec)
            val plainBytes = cipher.doFinal(cipherText)

            Log.d(TAG, "Decrypted ${encryptedPayload.size} bytes -> ${plainBytes.size} bytes")
            plainBytes
        } catch (e: Exception) {
            Log.e(TAG, "Decryption failed", e)
            null
        }
    }

    /**
     * Generates a new random AES-256 key and stores it.
     * This is used during the pairing process on the "initiator" side.
     *
     * @return The key encoded as Base64 (for embedding in a QR code).
     */
    fun generateAndStoreKey(): String {
        val keyBytes = ByteArray(32) // 256 bits
        SecureRandom().nextBytes(keyBytes)
        val base64Key = Base64.encodeToString(keyBytes, Base64.NO_WRAP)

        storeKey(base64Key)
        Log.i(TAG, "Generated and stored new AES-256 key")
        return base64Key
    }

    /**
     * Imports a shared secret key from a Base64 string.
     * This is used when the user scans a QR code from the Mac.
     *
     * @param base64Key The Base64-encoded AES-256 key.
     * @return true if the key was successfully imported.
     */
    fun importKey(base64Key: String): Boolean {
        return try {
            val keyBytes = Base64.decode(base64Key, Base64.NO_WRAP)
            if (keyBytes.size != 32) {
                Log.e(TAG, "Invalid key length: ${keyBytes.size} bytes (expected 32)")
                return false
            }
            storeKey(base64Key)
            Log.i(TAG, "Successfully imported AES-256 key")
            true
        } catch (e: Exception) {
            Log.e(TAG, "Failed to import key", e)
            false
        }
    }

    /**
     * Clears the stored key (unpairs the device).
     */
    fun clearKey() {
        prefs.edit().remove(KEY_SHARED_SECRET).apply()
        cachedKey = null
        Log.i(TAG, "Shared secret key cleared (unpaired)")
    }

    fun getSharedSecretBytes(): ByteArray? {
        return cachedKey?.encoded
    }

    fun getSharedSecretKey(): javax.crypto.SecretKey? {
        return cachedKey
    }

    private fun storeKey(base64Key: String) {
        prefs.edit().putString(KEY_SHARED_SECRET, base64Key).apply()
        val keyBytes = Base64.decode(base64Key, Base64.NO_WRAP)
        cachedKey = SecretKeySpec(keyBytes, ALGORITHM)
    }

    private fun loadKey() {
        val base64Key = prefs.getString(KEY_SHARED_SECRET, null)
        if (base64Key != null) {
            try {
                val keyBytes = Base64.decode(base64Key, Base64.NO_WRAP)
                cachedKey = SecretKeySpec(keyBytes, ALGORITHM)
                Log.d(TAG, "Loaded existing shared secret key")
            } catch (e: Exception) {
                Log.e(TAG, "Failed to load stored key, clearing", e)
                clearKey()
            }
        } else {
            Log.d(TAG, "No shared secret key found (device not paired)")
        }
    }
}
