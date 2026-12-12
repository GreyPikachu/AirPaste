package audit

import com.example.airpaste.transport.AirWireCodec
import com.example.airpaste.transport.ResumableOutboxEngine
import com.example.airpaste.transport.StreamingFileReader
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.io.FileOutputStream
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.spec.SecretKeySpec

/**
 * TASK-053: ACK_FINAL is terminal.
 *
 * These tests drive the same [ResumableOutboxEngine.streamFileFromReader] path
 * used by the production P1 outbox. The fake receiver acknowledges FILE_EOF with
 * the status byte that the frozen v3 contract defines.
 */
class Task053AckFinalTerminalTest {
    private val masterBytes = ByteArray(32) { (0x50 + it).toByte() }
    private val masterKey = SecretKeySpec(masterBytes, "AES")
    private val transferId = UUID.fromString("00112233-4455-6677-8899-aabbccddeeff")
    private val sessionKey = AirWireCodec.deriveSessionKey(masterBytes, transferId)

    private data class RunResult(
        val success: Boolean,
        val elapsedMs: Long,
        val confirmed: Long,
        val frameTypes: List<Byte>,
        val rawFrames: List<ByteArray>
    )

    @Test
    fun successAckFinalCompletesMultiChunkTransferImmediately() {
        val data = ByteArray(70_001) { (it % 251).toByte() }

        val result = runTransfer(data, finalPayload = byteArrayOf(0x01))

        assertTrue("ACK_FINAL success must complete the transfer", result.success)
        assertTrue(
            "ACK_FINAL success must not wait for the 15s timeout (took ${result.elapsedMs}ms)",
            result.elapsedMs < 2_000
        )
        assertEquals("confirmed offset must be the total file size", data.size.toLong(), result.confirmed)
        assertEquals(
            listOf(
                AirWireCodec.TYPE_FILE_META,
                AirWireCodec.TYPE_FILE_CHUNK,
                AirWireCodec.TYPE_FILE_CHUNK,
                AirWireCodec.TYPE_FILE_EOF
            ),
            result.frameTypes
        )
        assertEquals(
            data.size.toLong(),
            AirWireCodec.parseHeader(result.rawFrames.last()).byteOffset
        )
    }

    @Test
    fun successAckFinalSetsTotalOffsetEvenWhenHeaderOffsetIsStale() {
        val data = ByteArray(70_001) { (it * 17).toByte() }

        val result = runTransfer(
            data,
            finalPayload = byteArrayOf(0x01),
            finalHeaderOffset = 65_536L,
            confirmDataChunks = false
        )

        assertTrue("status 0x01 is authoritative terminal success", result.success)
        assertEquals(
            "success must set confirmed offset to total size, not header.byteOffset",
            data.size.toLong(),
            result.confirmed
        )
        assertTrue(result.elapsedMs < 2_000)
    }

    @Test
    fun failureAckFinalFailsImmediatelyAndNeverBecomesSuccess() {
        val data = ByteArray(70_001) { (it % 239).toByte() }

        val result = runTransfer(
            data,
            finalPayload = byteArrayOf(0x00),
            // A stale/late success must never turn a terminal failure into success.
            duplicatePayloads = listOf(byteArrayOf(0x01))
        )

        assertFalse("ACK_FINAL failure must fail the transfer", result.success)
        assertTrue(
            "ACK_FINAL failure must not wait for the 15s timeout (took ${result.elapsedMs}ms)",
            result.elapsedMs < 2_000
        )
    }

    @Test
    fun emptyAndMalformedAckFinalPayloadsAreTerminalFailures() {
        val data = ByteArray(4_096) { (it % 127).toByte() }
        val malformedPayloads = listOf(
            ByteArray(0),
            byteArrayOf(0x02),
            byteArrayOf(0x01, 0x00)
        )

        for (payload in malformedPayloads) {
            val result = runTransfer(data, finalPayload = payload)
            assertFalse(
                "malformed ACK_FINAL payload (${payload.joinToString("") { "%02x".format(it) }}) " +
                    "must be a terminal failure",
                result.success
            )
            assertTrue(
                "malformed ACK_FINAL must fail immediately (took ${result.elapsedMs}ms)",
                result.elapsedMs < 2_000
            )
        }
    }

    @Test
    fun duplicateSuccessAckFinalDoesNotReplayOrChangeCompletion() {
        val data = ByteArray(70_001) { (it % 211).toByte() }

        val result = runTransfer(
            data,
            finalPayload = byteArrayOf(0x01),
            duplicatePayloads = listOf(byteArrayOf(0x01), byteArrayOf(0x00))
        )

        assertTrue("first terminal ACK_FINAL success wins", result.success)
        assertEquals(data.size.toLong(), result.confirmed)
    }

    @Test
    fun airWireFileOutcomeUsesSafeCascadeWithoutDuplicateResend() {
        val service = readSource("SentinelService.kt")
        val sendFile = functionSlice(
            service,
            "private fun sendFile(",
            "private fun sendEncryptedLegacyFile("
        )

        assertTrue("AirWire file path must still be present", sendFile.contains("engine.enqueueFileTransfer"))
        assertTrue(
            "AirWire completion must route the explicit outcome through the safe cascade coordinator",
            sendFile.contains("FileCascadeCoordinator") &&
                sendFile.contains("cascade.onTransferOutcome(outcome)")
        )

        val airWireCompletion = sendFile.substringAfter("engine.enqueueFileTransfer(")
        assertFalse(
            "AirWire completion must not directly invoke WebRTC resend",
            airWireCompletion.contains("sendFileViaWebRTC")
        )
        assertFalse(
            "AirWire completion must not directly invoke the legacy stream sender",
            airWireCompletion.contains("networkClient.sendFileStream")
        )
        assertTrue(
            "Retryable no-frame failures must use exactly one documented legacy fallback",
            sendFile.contains("trying encrypted legacy fallback once")
        )
        assertTrue(
            "Terminal failures must explicitly document the no-resend policy",
            sendFile.contains("not resending")
        )
    }

    private fun runTransfer(
        data: ByteArray,
        finalPayload: ByteArray,
        finalHeaderOffset: Long? = null,
        confirmDataChunks: Boolean = true,
        duplicatePayloads: List<ByteArray> = emptyList()
    ): RunResult = runBlocking {
        val file = writeTempFile(data)
        val rawFrames = CopyOnWriteArrayList<ByteArray>()
        val confirmed = AtomicLong(0L)

        lateinit var engine: ResumableOutboxEngine
        engine = ResumableOutboxEngine(
            scope = this,
            contentResolver = null,
            secretKeyProvider = { masterKey },
            streamFileChunkViaLan = { offset, frame ->
                rawFrames.add(frame)
                val header = AirWireCodec.parseHeader(frame)
                when (header.frameType) {
                    AirWireCodec.TYPE_FILE_CHUNK -> {
                        if (confirmDataChunks) {
                            val payload = AirWireCodec.decodeFrame(sessionKey, frame).payload
                            confirmed.set(offset + payload.size)
                        }
                    }
                    AirWireCodec.TYPE_FILE_EOF -> {
                        val ackHeader = header.copy(
                            frameType = AirWireCodec.TYPE_ACK_FINAL,
                            byteOffset = finalHeaderOffset ?: header.byteOffset
                        )
                        engine.onControlFrameReceived(ackHeader, finalPayload)
                        for (duplicate in duplicatePayloads) {
                            engine.onControlFrameReceived(ackHeader, duplicate)
                        }
                    }
                }
                true
            }
        )

        try {
            val startedNs = System.nanoTime()
            val success = StreamingFileReader(file).use { reader ->
                engine.streamFileFromReader(
                    transferId = transferId,
                    fileName = "task053.bin",
                    expectedSize = data.size.toLong(),
                    reader = reader,
                    sessionKey = sessionKey,
                    confirmed = confirmed
                )
            }
            val elapsedMs = (System.nanoTime() - startedNs) / 1_000_000
            RunResult(
                success = success,
                elapsedMs = elapsedMs,
                confirmed = confirmed.get(),
                frameTypes = rawFrames.map { AirWireCodec.parseHeader(it).frameType },
                rawFrames = rawFrames.toList()
            )
        } finally {
            engine.shutdown()
            file.delete()
        }
    }

    private fun functionSlice(text: String, startMarker: String, endMarker: String): String {
        val start = text.indexOf(startMarker)
        assertTrue("missing source marker: $startMarker", start >= 0)
        val end = text.indexOf(endMarker, start + startMarker.length)
        assertTrue("missing end marker: $endMarker", end >= 0)
        return text.substring(start, end)
    }

    private fun readSource(fileName: String): String {
        val relative = "app/src/main/java/com/example/airpaste/$fileName"
        val workingDir = System.getProperty("user.dir") ?: "."
        var dir: File? = File(workingDir).absoluteFile
        while (dir != null) {
            val candidates = listOf(File(dir, relative), File(dir, "Android/$relative"))
            candidates.firstOrNull { it.isFile }?.let { return it.readText() }
            dir = dir.parentFile
        }
        throw AssertionError("Could not locate $relative from $workingDir")
    }

    private fun writeTempFile(data: ByteArray): File {
        val file = File.createTempFile("airpaste-053-", ".bin")
        FileOutputStream(file).use { it.write(data) }
        return file
    }
}
