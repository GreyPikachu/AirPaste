package audit

import com.example.airpaste.transport.AirWireCodec
import com.example.airpaste.transport.StreamFrameReader
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.util.UUID
import javax.crypto.spec.SecretKeySpec

class AuditProtocolTest {
    private val masterBytes = ByteArray(32) { it.toByte() }
    private val masterKey = SecretKeySpec(masterBytes, "AES")
    private val transferId = UUID.fromString("00112233-4455-6677-8899-aabbccddeeff")

    @Test
    fun hkdfMatchesSwiftGoldenVector() {
        val key = AirWireCodec.deriveSessionKey(masterBytes, transferId)
        assertEquals(
            "f333a11f4dd5db102f978946adcf3526ed98115a9f70f44ede46f31c9e967ffc",
            key.joinToString("") { "%02x".format(it) }
        )
    }

    @Test
    fun decodesSwiftProducedGoldenFrame() {
        val frame = GOLDEN_FRAME_HEX.hexToBytes()
        val decoded = StreamFrameReader.readNextFrameBlocking(ByteArrayInputStream(frame), masterKey)

        assertEquals(AirWireCodec.TYPE_FILE_CHUNK, decoded.header.frameType)
        assertEquals(transferId, decoded.header.transferId)
        assertEquals(4_294_967_296L, decoded.header.byteOffset)
        assertTrue(decoded.header.isFinalChunk)
        assertEquals("Привет AirWire v3 ✓", String(decoded.payload, Charsets.UTF_8))
    }

    @Test
    fun handlesZeroAndOneBytePayloads() {
        val sessionKey = AirWireCodec.deriveSessionKey(masterBytes, transferId)
        for (payload in listOf(ByteArray(0), byteArrayOf(0x42))) {
            val encoded = AirWireCodec.encodeFrame(
                sessionKey = sessionKey,
                frameType = AirWireCodec.TYPE_FILE_CHUNK,
                transferId = transferId,
                byteOffset = 0,
                payload = payload,
                flags = if (payload.isEmpty()) 0 else AirWireCodec.FLAG_FINAL_CHUNK
            )
            val decoded = AirWireCodec.decodeFrame(sessionKey, encoded)
            assertArrayEquals(payload, decoded.payload)
        }
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsChunkLargerThan64KiBHeaderLength() {
        val header = ByteArray(AirWireCodec.HEADER_SIZE)
        header[0] = 0x30
        header[1] = AirWireCodec.TYPE_FILE_CHUNK
        header[26] = 0x00
        header[27] = 0x01
        header[28] = 0x00
        header[29] = 0x01 // 65537
        AirWireCodec.parseHeader(header)
    }

    @Test
    fun acceptsUnicodeAndWhitespaceInNamesAsUtf8() {
        val sessionKey = AirWireCodec.deriveSessionKey(masterBytes, transferId)
        val name = "  Кириллица — файл (1).m4a  "
        val encoded = AirWireCodec.encodeFrame(
            sessionKey = sessionKey,
            frameType = AirWireCodec.TYPE_FILE_META,
            transferId = transferId,
            byteOffset = 0,
            payload = name.toByteArray(Charsets.UTF_8)
        )
        val decoded = AirWireCodec.decodeFrame(sessionKey, encoded)
        assertEquals(name, String(decoded.payload, Charsets.UTF_8))
    }

    private fun String.hexToBytes(): ByteArray =
        chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    companion object {
        // Filled from the Swift/CryptoKit generator in audit_tests/swift/generate_golden_vector.swift.
        private const val GOLDEN_FRAME_HEX =
            "320600112233445566778899aabbccddeeff00000001000000000000001b000102030405060708090a0b" +
            "954ba623d517e887a8a27397d856b53ce3ab0e03fc7f8bc251314ce502fb4e9599e35a0561915862a117cb"
    }
}
