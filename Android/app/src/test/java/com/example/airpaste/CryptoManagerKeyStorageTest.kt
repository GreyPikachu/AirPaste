package com.example.airpaste

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.util.Base64

class CryptoManagerKeyStorageTest {

    private val keyA = base64Key(1)
    private val keyB = base64Key(2)

    @Test
    fun migratesLegacyPlaintextKeyAndRemovesIt() {
        val legacy = InMemoryStore(mapOf(KEY_NAME to keyA))
        val secure = InMemoryStore()
        val persistence = MasterKeyPersistence(legacy, secure, KEY_NAME)

        assertEquals(MasterKeyMigrationResult.MIGRATED_FROM_PLAINTEXT, persistence.migrate())
        assertEquals(MasterKeyMigrationResult.ALREADY_SECURE, persistence.migrate())
        assertEquals(keyA, secure.get(KEY_NAME))
        assertNull(legacy.get(KEY_NAME))
    }

    @Test
    fun existingSecureKeyWinsOverLegacyCopy() {
        val legacy = InMemoryStore(mapOf(KEY_NAME to keyB))
        val secure = InMemoryStore(mapOf(KEY_NAME to keyA))
        val persistence = MasterKeyPersistence(legacy, secure, KEY_NAME)

        assertEquals(MasterKeyMigrationResult.ALREADY_SECURE, persistence.migrate())
        assertEquals(keyA, secure.get(KEY_NAME))
        assertNull(legacy.get(KEY_NAME))
    }

    @Test
    fun invalidLegacyKeyIsDiscarded() {
        val legacy = InMemoryStore(mapOf(KEY_NAME to "not-an-aes-key"))
        val secure = InMemoryStore()
        val persistence = MasterKeyPersistence(legacy, secure, KEY_NAME)

        assertEquals(MasterKeyMigrationResult.NO_KEY, persistence.migrate())
        assertNull(legacy.get(KEY_NAME))
        assertNull(secure.get(KEY_NAME))
    }

    @Test
    fun invalidSecureKeyIsReplacedFromLegacy() {
        val legacy = InMemoryStore(mapOf(KEY_NAME to keyA))
        val secure = InMemoryStore(mapOf(KEY_NAME to "corrupt"))
        val persistence = MasterKeyPersistence(legacy, secure, KEY_NAME)

        assertEquals(MasterKeyMigrationResult.MIGRATED_FROM_PLAINTEXT, persistence.migrate())
        assertEquals(keyA, secure.get(KEY_NAME))
        assertNull(legacy.get(KEY_NAME))
    }

    @Test
    fun failedSecureWriteKeepsLegacyKey() {
        val legacy = InMemoryStore(mapOf(KEY_NAME to keyA))
        val secure = InMemoryStore(failOnPut = true)
        val persistence = MasterKeyPersistence(legacy, secure, KEY_NAME)

        assertEquals(MasterKeyMigrationResult.SECURE_STORE_FAILED, persistence.migrate())
        assertEquals(keyA, legacy.get(KEY_NAME))
        assertNull(secure.get(KEY_NAME))
    }

    @Test
    fun writeSecureKeyRemovesLegacyCopy() {
        val legacy = InMemoryStore(mapOf(KEY_NAME to keyA))
        val secure = InMemoryStore()
        val persistence = MasterKeyPersistence(legacy, secure, KEY_NAME)

        persistence.writeSecureKey(keyB)

        assertEquals(keyB, secure.get(KEY_NAME))
        assertNull(legacy.get(KEY_NAME))
    }

    @Test
    fun clearRemovesSecureAndLegacyStores() {
        val legacy = InMemoryStore(mapOf(KEY_NAME to keyB))
        val secure = InMemoryStore(mapOf(KEY_NAME to keyA))
        val persistence = MasterKeyPersistence(legacy, secure, KEY_NAME)

        persistence.clear()

        assertNull(secure.get(KEY_NAME))
        assertNull(legacy.get(KEY_NAME))
    }

    @Test
    fun readSecureKeyDropsCorruptValue() {
        val secure = InMemoryStore(mapOf(KEY_NAME to "corrupt"))
        val persistence = MasterKeyPersistence(InMemoryStore(), secure, KEY_NAME)

        assertNull(persistence.readSecureKey())
        assertNull(secure.get(KEY_NAME))
    }

    @Test
    fun decodesOnly32ByteAesKeys() {
        assertEquals(32, decodeAesKeyOrNull(keyA)?.size)
        assertNull(decodeAesKeyOrNull("not-base64"))
        assertNull(decodeAesKeyOrNull(Base64.getEncoder().encodeToString(ByteArray(16))))
    }

    private companion object {
        const val KEY_NAME = "shared_secret"

        fun base64Key(fill: Int): String =
            Base64.getEncoder().encodeToString(ByteArray(32) { fill.toByte() })
    }
}

private class InMemoryStore(
    initial: Map<String, String> = emptyMap(),
    private val failOnPut: Boolean = false
) : MasterKeyStore {
    private val values = LinkedHashMap(initial)

    override fun get(key: String): String? = values[key]

    override fun put(key: String, value: String) {
        if (failOnPut) throw IllegalStateException("simulated secure store failure")
        values[key] = value
    }

    override fun remove(key: String) {
        values.remove(key)
    }

    override fun clear() {
        values.clear()
    }
}
