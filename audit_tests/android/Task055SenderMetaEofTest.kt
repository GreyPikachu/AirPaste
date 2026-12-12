package audit

import com.example.airpaste.transport.AirWireCodec
import com.example.airpaste.transport.ResumableOutboxEngine
import com.example.airpaste.transport.StreamingFileReader
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.spec.SecretKeySpec

/**
 * TASK-055: sender-side FILE_META / FILE_EOF contract.
 *
 * The tests exercise the same AirWireCodec + StreamingFileReader + outbox frame
 * sequence the production sender uses, then decode every frame with the frozen
 * v3 codec to prove the bytes on the wire stay decodable.
 */
class Task055SenderMetaEofTest {
    private val masterBytes = ByteArray(32) { (0x30 + it).toByte() }
    private val masterKey = SecretKeySpec(masterBytes, "AES")
    private val transferId = UUID.fromString("00112233-4455-6677-8899-aabbccddeeff")
    private val sessionKey = AirWireCodec.deriveSessionKey(masterBytes, transferId)

    private data class SentFrame(val offset: Long, val raw: ByteArray)
    private data class SendResult(val frames: List<SentFrame>, val success: Boolean)

    @Test
    fun canonicalMetaEscapesQuotesCyrillicAndSpaces() {
        val cases = listOf(
            "a\"b.m4a" to "{\"v\":1,\"name\":\"a\\\"b.m4a\",\"size\":3,\"sha256\":null}",
            "Кириллица — файл (1).m4a" to
                "{\"v\":1,\"name\":\"Кириллица — файл (1).m4a\",\"size\":3,\"sha256\":null}",
            "  file name  .m4a" to
                "{\"v\":1,\"name\":\"  file name  .m4a\",\"size\":3,\"sha256\":null}"
        )

        for ((name, expectedJson) in cases) {
            val result = sendFile(name, byteArrayOf(1, 2, 3))
            assertTrue("transfer for $name must complete", result.success)

            val decoded = decode(result.frames)
            assertEquals(AirWireCodec.TYPE_FILE_META, decoded.first().header.frameType)
            assertEquals(expectedJson, String(decoded.first().payload, Charsets.UTF_8))
        }
    }

    @Test
    fun canonicalMetaEscapesControlAndBackslashCharacters() {
        val name = "a\\b\nc\t\"d\u0001.m4a"
        val json = String(
            AirWireCodec.encodeFileMetaJson(name, 9L, sha256 = null),
            Charsets.UTF_8
        )
        assertEquals(
            "{\"v\":1,\"name\":\"a\\\\b\\nc\\t\\\"d\\u0001.m4a\",\"size\":9,\"sha256\":null}",
            json
        )
    }

    @Test
    fun eofJsonContainsSizeAndLowercaseStreamingDigest() {
        assertEquals(0x07.toByte(), AirWireCodec.TYPE_FILE_EOF)
        val digest = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        val json = String(AirWireCodec.encodeFileEofJson(70_001L, digest), Charsets.UTF_8)
        assertEquals("{\"v\":1,\"size\":70001,\"sha256\":\"$digest\"}", json)
    }

    @Test
    fun senderEmitsMetaChunksThenEncryptedEofWithHashForMultiChunkFile() {
        val data = ByteArray(70_001) { (it % 251).toByte() }
        val result = sendFile("multi chunk — Кириллица.m4a", data)
        assertTrue("multi-chunk transfer must complete", result.success)

        val decoded = decode(result.frames)
        assertEquals(
            listOf(
                AirWireCodec.TYPE_FILE_META,
                AirWireCodec.TYPE_FILE_CHUNK,
                AirWireCodec.TYPE_FILE_CHUNK,
                AirWireCodec.TYPE_FILE_EOF
            ),
            decoded.map { it.header.frameType }
        )

        val chunks = decoded.filter { it.header.frameType == AirWireCodec.TYPE_FILE_CHUNK }
        assertEquals(65_536, chunks[0].payload.size)
        assertEquals(4_465, chunks[1].payload.size)
        assertEquals(0L, chunks[0].header.byteOffset)
        assertEquals(65_536L, chunks[1].header.byteOffset)
        assertFalse(chunks[0].header.isFinalChunk)
        assertTrue(chunks[1].header.isFinalChunk)
        assertArrayEquals(data, chunks.flatMap { it.payload.toList() }.toByteArray())

        val eof = decoded.last()
        assertEquals(AirWireCodec.TYPE_FILE_EOF, eof.header.frameType)
        assertEquals(data.size.toLong(), eof.header.byteOffset)
        assertEquals(
            "{\"v\":1,\"size\":70001,\"sha256\":\"${sha256Hex(data)}\"}",
            String(eof.payload, Charsets.UTF_8)
        )

        // The EOF frame must carry the encrypted body, not the plaintext JSON.
        val eofRawBody = result.frames.last().raw.copyOfRange(AirWireCodec.HEADER_SIZE, result.frames.last().raw.size)
        assertFalse(
            "FILE_EOF payload must be encrypted",
            eofRawBody.toString(Charsets.ISO_8859_1).contains("\"sha256\"")
        )
    }

    @Test
    fun senderHandlesZeroByteFileAsMetaThenEofOnly() {
        val result = sendFile("empty.m4a", ByteArray(0))
        assertTrue("zero-byte transfer must complete", result.success)

        val decoded = decode(result.frames)
        assertEquals(
            listOf(AirWireCodec.TYPE_FILE_META, AirWireCodec.TYPE_FILE_EOF),
            decoded.map { it.header.frameType }
        )
        assertEquals(
            "{\"v\":1,\"name\":\"empty.m4a\",\"size\":0,\"sha256\":null}",
            String(decoded[0].payload, Charsets.UTF_8)
        )
        assertEquals(
            "{\"v\":1,\"size\":0,\"sha256\":\"${sha256Hex(ByteArray(0))}\"}",
            String(decoded[1].payload, Charsets.UTF_8)
        )
    }

    @Test
    fun senderHandlesOneByteFileAndMarksOnlyFinalDataChunk() {
        val data = byteArrayOf(0x7f)
        val result = sendFile("one.m4a", data)
        assertTrue("one-byte transfer must complete", result.success)

        val decoded = decode(result.frames)
        assertEquals(
            listOf(AirWireCodec.TYPE_FILE_META, AirWireCodec.TYPE_FILE_CHUNK, AirWireCodec.TYPE_FILE_EOF),
            decoded.map { it.header.frameType }
        )
        assertArrayEquals(data, decoded[1].payload)
        assertTrue(decoded[1].header.isFinalChunk)
        assertEquals(0L, decoded[1].header.byteOffset)
        assertEquals(
            "{\"v\":1,\"size\":1,\"sha256\":\"${sha256Hex(data)}\"}",
            String(decoded[2].payload, Charsets.UTF_8)
        )
    }

    @Test
    fun streamingReaderHashesBoundaryFiles() = runBlocking {
        for (size in listOf(0, 1, 65_536, 65_537, 70_001)) {
            val data = ByteArray(size) { (it * 31 + 7).toByte() }
            val file = writeTempFile("reader-$size", data)
            try {
                StreamingFileReader(file).use { reader ->
                    assertEquals(size.toLong(), reader.open())

                    var offset = 0L
                    while (offset < size) {
                        val chunk = reader.readChunk(offset)
                        assertTrue(chunk.isNotEmpty())
                        assertArrayEquals(
                            data.copyOfRange(offset.toInt(), offset.toInt() + chunk.size),
                            chunk
                        )
                        offset += chunk.size
                    }

                    assertEquals(size.toLong(), reader.getDigestedByteCount())
                    assertEquals(sha256Hex(data), reader.getFinalDigestHex())
                }
            } finally {
                file.delete()
            }
        }
    }

    @Test
    fun streamingReaderRecomputesDigestAfterNackRewind() = runBlocking {
        val data = ByteArray(100_000) { (it % 239).toByte() }
        val file = writeTempFile("rewind", data)
        try {
            StreamingFileReader(file).use { reader ->
                assertEquals(data.size.toLong(), reader.open())
                assertEquals(65_536, reader.readChunk(0L).size)
                assertEquals(34_464, reader.readChunk(65_536L).size)

                // Simulate NACK_RESUME(32768): the digest must be rebuilt from 0.
                assertEquals(65_536, reader.readChunk(32_768L).size)
                assertEquals(1_696, reader.readChunk(98_304L).size)

                assertEquals(data.size.toLong(), reader.getDigestedByteCount())
                assertEquals(sha256Hex(data), reader.getFinalDigestHex())
            }
        } finally {
            file.delete()
        }
    }

    private fun sendFile(fileName: String, data: ByteArray): SendResult = runBlocking {
        val file = writeTempFile("sender", data)
        try {
            val frames = CopyOnWriteArrayList<SentFrame>()
            val confirmed = AtomicLong(0L)
            lateinit var engine: ResumableOutboxEngine
            engine = ResumableOutboxEngine(
                scope = this,
                contentResolver = null,
                secretKeyProvider = { masterKey },
                streamFileChunkViaLan = { offset, frame ->
                    frames.add(SentFrame(offset, frame))
                    val header = AirWireCodec.parseHeader(frame)
                    when (header.frameType) {
                        AirWireCodec.TYPE_FILE_CHUNK -> {
                            val payload = AirWireCodec.decodeFrame(sessionKey, frame).payload
                            confirmed.set(offset + payload.size)
                        }
                        AirWireCodec.TYPE_FILE_EOF -> {
                            // TASK-053: completion is signalled by ACK_FINAL, not by
                            // a data ACK reaching the total size.
                            engine.onControlFrameReceived(
                                header.copy(frameType = AirWireCodec.TYPE_ACK_FINAL),
                                byteArrayOf(0x01)
                            )
                        }
                    }
                    true
                }
            )
            try {
                StreamingFileReader(file).use { reader ->
                    val success = engine.streamFileFromReader(
                        transferId = transferId,
                        fileName = fileName,
                        expectedSize = data.size.toLong(),
                        reader = reader,
                        sessionKey = sessionKey,
                        confirmed = confirmed
                    )
                    SendResult(frames.toList(), success)
                }
            } finally {
                engine.shutdown()
            }
        } finally {
            file.delete()
        }
    }

    private fun decode(frames: List<SentFrame>): List<AirWireCodec.DecodedFrame> =
        frames.map { AirWireCodec.decodeFrame(sessionKey, it.raw) }

    private fun writeTempFile(prefix: String, data: ByteArray): File {
        val file = File.createTempFile("airpaste-055-$prefix-", ".bin")
        FileOutputStream(file).use { it.write(data) }
        return file
    }

    private fun sha256Hex(data: ByteArray): String =
        MessageDigest.getInstance("SHA-256")
            .digest(data)
            .joinToString("") { "%02x".format(it) }
}
