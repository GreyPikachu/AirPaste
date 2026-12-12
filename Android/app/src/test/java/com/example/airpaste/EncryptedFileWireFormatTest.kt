package com.example.airpaste

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class EncryptedFileWireFormatTest {

    private val key = SecretKeySpec(ByteArray(32) { 0x33 }, "AES")

    @Test
    fun encryptedChunkFrameDoesNotContainPlaintextFileBytes() {
        val plaintext = "top-secret-file-body".toByteArray()
        val output = ByteArrayOutputStream()
        val encryptedLength = writeEncryptedChunk(DataOutputStream(output), plaintext)

        val wire = output.toByteArray()
        assertEquals(encryptedLength + 4, wire.size)
        assertFalse("ciphertext frame must not contain plaintext bytes", wire.containsSubArray(plaintext))

        val input = DataInputStream(ByteArrayInputStream(wire))
        val declaredLength = input.readInt()
        val encryptedFrame = ByteArray(declaredLength)
        input.readFully(encryptedFrame)
        assertArrayEquals(plaintext, decryptAndroidFormat(encryptedFrame))
    }

    @Test
    fun metadataCarriesOnlyNameAndDeclaredPlaintextSize() {
        val output = ByteArrayOutputStream()
        EncryptedFileWireFormat.writeMetadata(DataOutputStream(output), "report.pdf", 123_456L)

        val input = DataInputStream(ByteArrayInputStream(output.toByteArray()))
        val nameLength = input.readUnsignedShort()
        val name = ByteArray(nameLength)
        input.readFully(name)

        assertEquals("report.pdf", name.toString(Charsets.UTF_8))
        assertEquals(123_456L, input.readLong())
        assertEquals(0, input.available())
    }

    @Test
    fun encryptionFailureFailsClosedWithoutWritingLengthOrPlaintext() {
        val output = ByteArrayOutputStream()
        val written = EncryptedFileWireFormat.writeEncryptedChunk(
            outputStream = DataOutputStream(output),
            plaintext = "must-not-leak".toByteArray()
        ) { null }

        assertFalse(written)
        assertEquals(0, output.size())
    }

    private fun writeEncryptedChunk(output: DataOutputStream, plaintext: ByteArray): Int {
        val encrypted = encryptAndroidFormat(plaintext)
        assertTrue(
            EncryptedFileWireFormat.writeEncryptedChunk(output, plaintext) { encrypted }
        )
        return encrypted.size
    }

    private fun encryptAndroidFormat(plaintext: ByteArray): ByteArray {
        val iv = ByteArray(12) { index -> (index + 1).toByte() }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(128, iv))
        val ciphertextAndTag = cipher.doFinal(plaintext)
        return byteArrayOf(iv.size.toByte()) + iv + ciphertextAndTag
    }

    private fun decryptAndroidFormat(payload: ByteArray): ByteArray {
        val ivLength = payload[0].toInt() and 0xFF
        val iv = payload.copyOfRange(1, 1 + ivLength)
        val ciphertextAndTag = payload.copyOfRange(1 + ivLength, payload.size)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, iv))
        return cipher.doFinal(ciphertextAndTag)
    }

    private fun ByteArray.containsSubArray(needle: ByteArray): Boolean {
        if (needle.isEmpty() || needle.size > size) return false
        for (start in 0..(size - needle.size)) {
            if (needle.indices.all { this[start + it] == needle[it] }) return true
        }
        return false
    }
}
