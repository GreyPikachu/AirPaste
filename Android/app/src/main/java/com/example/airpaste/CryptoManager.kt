@file:Suppress("DEPRECATION") // EncryptedSharedPreferences is the storage required by the frozen contract.

package com.example.airpaste

import android.content.Context
import android.content.SharedPreferences
import android.util.Log
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey
import java.security.KeyStore
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * AES-256-GCM encryption manager for AirPaste.
 *
 * The AES master key is stored in Android Keystore-backed
 * [EncryptedSharedPreferences]. Installations that still have the key in the old
 * plaintext `airpaste_crypto` preferences are migrated once on first access; the
 * plaintext copy is removed after the encrypted write is verified.
 *
 * Wire format of encrypted payload:
 * ```
 * [IV_LENGTH (1 byte)] [IV (12 bytes)] [CIPHERTEXT + GCM_TAG (N bytes)]
 * ```
 */
class CryptoManager(context: Context) {

    companion object {
        private const val TAG = "CryptoManager"

        // Old plaintext store. Kept only so existing installations can migrate.
        private const val LEGACY_PREFS_NAME = "airpaste_crypto"

        // Keystore-backed encrypted store. A separate file avoids opening the
        // legacy plaintext XML as if it already contained encrypted values.
        private const val PREFS_NAME = "airpaste_crypto_secure"
        private const val MASTER_KEY_ALIAS = "airpaste_crypto_master_key"
        private const val KEY_SHARED_SECRET = "shared_secret"

        private const val ALGORITHM = "AES"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        private const val GCM_IV_LENGTH = 12 // 96 bits, recommended for GCM
        private const val GCM_TAG_LENGTH = 128 // bits
        private const val AES_KEY_BYTES = 32
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"

        private val secureStorageLock = Any()

        @Volatile
        private var cachedSecurePrefs: SharedPreferences? = null

        @Volatile
        private var migrationCompleted = false

        private fun getOrCreateSecurePrefs(context: Context): SharedPreferences {
            cachedSecurePrefs?.let { return it }
            return synchronized(secureStorageLock) {
                cachedSecurePrefs ?: createEncryptedPrefs(context.applicationContext).also {
                    cachedSecurePrefs = it
                }
            }
        }

        private fun createEncryptedPrefs(context: Context): SharedPreferences {
            val masterKey = MasterKey.Builder(context, MASTER_KEY_ALIAS)
                .setKeyScheme(MasterKey.KeyScheme.AES256_GCM)
                .build()

            return EncryptedSharedPreferences.create(
                context,
                PREFS_NAME,
                masterKey,
                EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
                EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM
            )
        }

        private fun invalidateSecureStorage() {
            synchronized(secureStorageLock) {
                cachedSecurePrefs = null
                migrationCompleted = false
            }
        }
    }

    private val appContext: Context = context.applicationContext
    private var cachedKey: SecretKeySpec? = null

    init {
        reloadKey()
    }

    /**
     * Reloads the key from secure storage. Useful if the key was updated by another component.
     */
    fun reloadKey() {
        cachedKey = null

        val persistence = try {
            persistenceWithMigration()
        } catch (e: Exception) {
            Log.e(TAG, "Keystore-backed key storage unavailable: ${e.javaClass.simpleName}")
            return
        }

        if (persistence == null) {
            Log.w(TAG, "Keystore-backed key storage unavailable; device treated as unpaired")
            return
        }

        try {
            val base64Key = persistence.readSecureKey()
            if (base64Key == null) {
                Log.d(TAG, "No shared secret key found (device not paired)")
                return
            }

            val keyBytes = decodeAesKeyOrNull(base64Key)
            if (keyBytes == null) {
                Log.e(TAG, "Stored key is invalid and was removed")
                return
            }

            cachedKey = SecretKeySpec(keyBytes, ALGORITHM)
            Log.d(TAG, "Loaded existing shared secret key")
        } catch (e: Exception) {
            Log.e(TAG, "Failed to load stored key: ${e.javaClass.simpleName}")
        }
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
        val keyBytes = ByteArray(AES_KEY_BYTES) // 256 bits
        SecureRandom().nextBytes(keyBytes)
        val base64Key = Base64.getEncoder().encodeToString(keyBytes)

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
        val normalizedKey = base64Key.trim()
        return try {
            val keyBytes = decodeAesKeyOrNull(normalizedKey)
            if (keyBytes == null) {
                Log.e(TAG, "Invalid key format or length (expected 32 bytes)")
                return false
            }

            storeKey(normalizedKey)
            Log.i(TAG, "Successfully imported AES-256 key")
            true
        } catch (e: Exception) {
            Log.e(TAG, "Failed to import key: ${e.javaClass.simpleName}")
            false
        }
    }

    /**
     * Clears the stored key (unpairs the device).
     *
     * Removes both the encrypted preference entry and the backing Keystore key,
     * and deletes the old plaintext preference file if it still exists.
     */
    fun clearKey() {
        cachedKey = null

        try {
            val securePrefs = cachedSecurePrefs
            if (securePrefs != null) {
                MasterKeyPersistence(
                    legacyStore = SharedPreferencesMasterKeyStore {
                        appContext.getSharedPreferences(LEGACY_PREFS_NAME, Context.MODE_PRIVATE)
                    },
                    secureStore = SharedPreferencesMasterKeyStore { securePrefs },
                    keyName = KEY_SHARED_SECRET
                ).clear()
            } else {
                appContext.getSharedPreferences(LEGACY_PREFS_NAME, Context.MODE_PRIVATE)
                    .edit()
                    .clear()
                    .commit()
            }
        } catch (e: Exception) {
            Log.w(TAG, "Unable to clear key storage: ${e.javaClass.simpleName}")
        }

        try {
            appContext.deleteSharedPreferences(PREFS_NAME)
        } catch (e: Exception) {
            Log.w(TAG, "Unable to delete secure preferences: ${e.javaClass.simpleName}")
        }
        deleteLegacyPrefs()
        invalidateSecureStorage()
        deleteKeystoreMasterKey()

        Log.i(TAG, "Shared secret key cleared (unpaired)")
    }

    fun getSharedSecretBytes(): ByteArray? {
        return cachedKey?.encoded
    }

    fun getSharedSecretKey(): javax.crypto.SecretKey? {
        return cachedKey
    }

    private fun persistenceWithMigration(): MasterKeyPersistence? {
        val securePrefs = getOrCreateSecurePrefs(appContext)
        val persistence = MasterKeyPersistence(
            legacyStore = SharedPreferencesMasterKeyStore {
                appContext.getSharedPreferences(LEGACY_PREFS_NAME, Context.MODE_PRIVATE)
            },
            secureStore = SharedPreferencesMasterKeyStore { securePrefs },
            keyName = KEY_SHARED_SECRET
        )

        if (migrationCompleted) {
            return persistence
        }

        synchronized(secureStorageLock) {
            if (migrationCompleted) {
                return persistence
            }

            when (persistence.migrate()) {
                MasterKeyMigrationResult.MIGRATED_FROM_PLAINTEXT -> {
                    deleteLegacyPrefs()
                    migrationCompleted = true
                    Log.i(TAG, "Migrated AES master key to Keystore-backed storage")
                }

                MasterKeyMigrationResult.ALREADY_SECURE -> {
                    deleteLegacyPrefs()
                    migrationCompleted = true
                }

                MasterKeyMigrationResult.NO_KEY -> {
                    deleteLegacyPrefs()
                    migrationCompleted = true
                }

                MasterKeyMigrationResult.SECURE_STORE_FAILED -> {
                    Log.e(TAG, "Secure key write failed; legacy key retained")
                    return null
                }
            }
        }

        return persistence
    }

    private fun deleteLegacyPrefs() {
        try {
            appContext.deleteSharedPreferences(LEGACY_PREFS_NAME)
        } catch (e: Exception) {
            Log.w(TAG, "Unable to delete legacy crypto preferences: ${e.javaClass.simpleName}")
        }
    }

    private fun deleteKeystoreMasterKey() {
        try {
            val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
            if (keyStore.containsAlias(MASTER_KEY_ALIAS)) {
                keyStore.deleteEntry(MASTER_KEY_ALIAS)
            }
        } catch (e: Exception) {
            Log.w(TAG, "Unable to delete Keystore master key: ${e.javaClass.simpleName}")
        }
    }

    private fun storeKey(base64Key: String) {
        val keyBytes = decodeAesKeyOrNull(base64Key)
            ?: throw IllegalArgumentException("Invalid AES key")

        val persistence = persistenceWithMigration()
            ?: throw IllegalStateException("Keystore-backed key storage unavailable")

        persistence.writeSecureKey(base64Key)
        cachedKey = SecretKeySpec(keyBytes, ALGORITHM)
    }
}

/**
 * Minimal key/value abstraction used so migration and clearing can be tested
 * without Android Keystore or an emulator.
 */
internal interface MasterKeyStore {
    fun get(key: String): String?
    fun put(key: String, value: String)
    fun remove(key: String)
    fun clear()
}

internal enum class MasterKeyMigrationResult {
    MIGRATED_FROM_PLAINTEXT,
    ALREADY_SECURE,
    NO_KEY,
    SECURE_STORE_FAILED
}

/**
 * Moves a master key from the legacy plaintext store to secure storage exactly
 * once, and provides the clear behavior used when the device is unpaired.
 */
internal class MasterKeyPersistence(
    private val legacyStore: MasterKeyStore,
    private val secureStore: MasterKeyStore,
    private val keyName: String,
    private val isValidKey: (String) -> Boolean = ::isValidBase64AesKey
) {
    fun migrate(): MasterKeyMigrationResult {
        val secureKey = secureStore.get(keyName)
        if (secureKey != null && isValidKey(secureKey)) {
            removeLegacyCopy()
            return MasterKeyMigrationResult.ALREADY_SECURE
        }

        if (secureKey != null) {
            secureStore.remove(keyName)
        }

        val legacyKey = legacyStore.get(keyName) ?: return MasterKeyMigrationResult.NO_KEY
        if (!isValidKey(legacyKey)) {
            removeLegacyCopy()
            return MasterKeyMigrationResult.NO_KEY
        }

        return try {
            secureStore.put(keyName, legacyKey)
            if (secureStore.get(keyName) == legacyKey) {
                removeLegacyCopy()
                MasterKeyMigrationResult.MIGRATED_FROM_PLAINTEXT
            } else {
                secureStore.remove(keyName)
                MasterKeyMigrationResult.SECURE_STORE_FAILED
            }
        } catch (e: Exception) {
            MasterKeyMigrationResult.SECURE_STORE_FAILED
        }
    }

    fun readSecureKey(): String? {
        val secureKey = secureStore.get(keyName) ?: return null
        if (isValidKey(secureKey)) {
            return secureKey
        }

        secureStore.remove(keyName)
        return null
    }

    fun writeSecureKey(base64Key: String) {
        require(isValidKey(base64Key)) { "Invalid AES key" }
        secureStore.put(keyName, base64Key)
        if (secureStore.get(keyName) != base64Key) {
            throw IllegalStateException("Secure key write verification failed")
        }
        removeLegacyCopy()
    }

    fun clear() {
        try {
            secureStore.clear()
        } finally {
            legacyStore.clear()
        }
    }

    private fun removeLegacyCopy() {
        try {
            legacyStore.remove(keyName)
            if (legacyStore.get(keyName) != null) {
                legacyStore.clear()
            }
        } catch (e: Exception) {
            // The caller deletes the legacy preferences file after migration.
        }
    }
}

private class SharedPreferencesMasterKeyStore(
    private val prefsProvider: () -> SharedPreferences
) : MasterKeyStore {
    override fun get(key: String): String? = prefsProvider().getString(key, null)

    override fun put(key: String, value: String) {
        check(prefsProvider().edit().putString(key, value).commit()) {
            "Failed to write secure key"
        }
    }

    override fun remove(key: String) {
        check(prefsProvider().edit().remove(key).commit()) {
            "Failed to remove secure key"
        }
    }

    override fun clear() {
        check(prefsProvider().edit().clear().commit()) {
            "Failed to clear secure key store"
        }
    }
}

internal fun decodeAesKeyOrNull(base64Key: String): ByteArray? {
    return try {
        Base64.getDecoder().decode(base64Key).takeIf { it.size == 32 }
    } catch (e: IllegalArgumentException) {
        null
    }
}

internal fun isValidBase64AesKey(base64Key: String): Boolean =
    decodeAesKeyOrNull(base64Key) != null
