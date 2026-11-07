package com.example.airpaste.transport

import org.junit.Assert.*
import org.junit.Test
import java.io.ByteArrayInputStream
import java.security.SecureRandom
import java.util.UUID
import javax.crypto.AEADBadTagException
import javax.crypto.spec.SecretKeySpec

class AirWireCodecTest {

    private val testMasterKey = ByteArray(32).apply {
        SecureRandom().nextBytes(this)
    }

    @Test
    fun testHkdfSessionKeyDerivationDeterministic() {
        val transferId = UUID.randomUUID()
        val key1 = AirWireCodec.deriveSessionKey(testMasterKey, transferId)
        val key2 = AirWireCodec.deriveSessionKey(testMasterKey, transferId)

        assertEquals(32, key1.size)
        assertArrayEquals(key1, key2)

        // Разные transferId должны давать разные сессионные ключи
        val otherId = UUID.randomUUID()
        val keyOther = AirWireCodec.deriveSessionKey(testMasterKey, otherId)
        assertFalse(key1.contentEquals(keyOther))
    }

    @Test
    fun testEncodeDecodeClipboardText() {
        val transferId = UUID.randomUUID()
        val sessionKey = AirWireCodec.deriveSessionKey(testMasterKey, transferId)
        val originalText = "Привет, мир! AirWire v3 работает 🚀"
        val payload = originalText.toByteArray(Charsets.UTF_8)

        val encoded = AirWireCodec.encodeFrame(
            sessionKey = sessionKey,
            frameType = AirWireCodec.TYPE_CLIPBOARD_TEXT,
            transferId = transferId,
            byteOffset = 0L,
            payload = payload,
            flags = AirWireCodec.FLAG_URGENT
        )

        assertEquals(AirWireCodec.HEADER_SIZE + AirWireCodec.GCM_OVERHEAD + payload.size, encoded.size)

        val decoded = AirWireCodec.decodeFrame(sessionKey, encoded)
        assertEquals(AirWireCodec.TYPE_CLIPBOARD_TEXT, decoded.header.frameType)
        assertEquals(transferId, decoded.header.transferId)
        assertEquals(0L, decoded.header.byteOffset)
        assertTrue(decoded.header.isUrgent)
        assertFalse(decoded.header.isFinalChunk)
        assertEquals(originalText, String(decoded.payload, Charsets.UTF_8))
    }

    @Test
    fun testLargeByteOffsetAbove4GB() {
        val transferId = UUID.randomUUID()
        val sessionKey = AirWireCodec.deriveSessionKey(testMasterKey, transferId)
        val chunk = ByteArray(64 * 1024).apply {
            fill(0x7A.toByte())
        }
        val largeOffset = 10_000_000_000L // 10 GB offset

        val encoded = AirWireCodec.encodeFrame(
            sessionKey = sessionKey,
            frameType = AirWireCodec.TYPE_FILE_CHUNK,
            transferId = transferId,
            byteOffset = largeOffset,
            payload = chunk,
            flags = AirWireCodec.FLAG_FINAL_CHUNK
        )

        val decoded = AirWireCodec.decodeFrame(sessionKey, encoded)
        assertEquals(largeOffset, decoded.header.byteOffset)
        assertTrue(decoded.header.isFinalChunk)
        assertArrayEquals(chunk, decoded.payload)
    }

    @Test(expected = Exception::class)
    fun testAadTamperingThrowsAuthenticationException() {
        val transferId = UUID.randomUUID()
        val sessionKey = AirWireCodec.deriveSessionKey(testMasterKey, transferId)
        val payload = "Секретные данные".toByteArray(Charsets.UTF_8)

        val encoded = AirWireCodec.encodeFrame(
            sessionKey = sessionKey,
            frameType = AirWireCodec.TYPE_CLIPBOARD_TEXT,
            transferId = transferId,
            byteOffset = 0L,
            payload = payload
        )

        // Модифицируем 1 байт в заголовке AAD (например, байт типа фрейма)
        encoded[1] = 0x05.toByte()

        // Декодирование должно с треском упасть из-за несовпадения GCM Auth Tag
        AirWireCodec.decodeFrame(sessionKey, encoded)
    }

    @Test
    fun testBuildControlFrame() {
        val transferId = UUID.randomUUID()
        val ackOffset = 131072L // 128 KB ACK

        val ackFrame = AirWireCodec.buildControlFrame(
            frameType = AirWireCodec.TYPE_ACK,
            transferId = transferId,
            byteOffset = ackOffset,
            masterKey = testMasterKey
        )

        val sessionKey = AirWireCodec.deriveSessionKey(testMasterKey, transferId)
        val decoded = AirWireCodec.decodeFrame(sessionKey, ackFrame)

        assertEquals(AirWireCodec.TYPE_ACK, decoded.header.frameType)
        assertEquals(ackOffset, decoded.header.byteOffset)
        assertEquals(0, decoded.payload.size)
        assertTrue(decoded.header.isUrgent)
    }

    @Test
    fun testStreamFrameReaderMultipleFrames() {
        val transferId = UUID.randomUUID()
        val masterSecretKey = SecretKeySpec(testMasterKey, "AES")

        val frame1 = AirWireCodec.buildControlFrame(
            frameType = AirWireCodec.TYPE_ACK,
            transferId = transferId,
            byteOffset = 65536L,
            masterKey = testMasterKey
        )

        val sessionKey = AirWireCodec.deriveSessionKey(testMasterKey, transferId)
        val frame2 = AirWireCodec.encodeFrame(
            sessionKey = sessionKey,
            frameType = AirWireCodec.TYPE_CLIPBOARD_TEXT,
            transferId = transferId,
            byteOffset = 0L,
            payload = "Второй кадр".toByteArray(Charsets.UTF_8)
        )

        val combinedStream = ByteArrayInputStream(frame1 + frame2)

        val read1 = StreamFrameReader.readNextFrameBlocking(combinedStream, masterSecretKey)
        assertEquals(AirWireCodec.TYPE_ACK, read1.header.frameType)
        assertEquals(65536L, read1.header.byteOffset)

        val read2 = StreamFrameReader.readNextFrameBlocking(combinedStream, masterSecretKey)
        assertEquals(AirWireCodec.TYPE_CLIPBOARD_TEXT, read2.header.frameType)
        assertEquals("Второй кадр", String(read2.payload, Charsets.UTF_8))
    }
}
