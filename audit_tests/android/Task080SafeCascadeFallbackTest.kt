package audit

import com.example.airpaste.transport.AirWireCodec
import com.example.airpaste.transport.FileTransferOutcome
import com.example.airpaste.transport.ResumableOutboxEngine
import com.example.airpaste.transport.StreamingFileReader
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.io.FileOutputStream
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.spec.SecretKeySpec

/**
 * TASK-080: restore a safe cascade fallback.
 *
 * The engine must expose an explicit outcome so SentinelService can distinguish
 * terminal completion/failure from a truly zero-send, no-transport failure.
 */
class Task080SafeCascadeFallbackTest {
    private val masterBytes = ByteArray(32) { (0x60 + it).toByte() }
    private val masterKey = SecretKeySpec(masterBytes, "AES")
    private val transferId = UUID.fromString("00112233-4455-6677-8899-aabbccddeeff")
    private val sessionKey = AirWireCodec.deriveSessionKey(masterBytes, transferId)

    private data class OutcomeRun(
        val outcome: FileTransferOutcome,
        val acceptedFrameTypes: List<Byte>,
        val acceptedFrameCount: Int
    )

    @Test
    fun ackFinalSuccessIsTerminalSuccess() {
        val data = ByteArray(70_001) { (it % 251).toByte() }

        val run = runTransfer(
            data,
            onAccepted = { engine, header ->
                if (header.frameType == AirWireCodec.TYPE_FILE_EOF) {
                    engine.onControlFrameReceived(
                        header.copy(frameType = AirWireCodec.TYPE_ACK_FINAL),
                        byteArrayOf(0x01)
                    )
                }
            }
        )

        assertEquals(FileTransferOutcome.SUCCESS, run.outcome)
        assertEquals(
            listOf(
                AirWireCodec.TYPE_FILE_META,
                AirWireCodec.TYPE_FILE_CHUNK,
                AirWireCodec.TYPE_FILE_CHUNK,
                AirWireCodec.TYPE_FILE_EOF
            ),
            run.acceptedFrameTypes
        )
    }

    @Test
    fun ackFinalFailureIsTerminalFailure() {
        val data = ByteArray(70_001) { (it % 239).toByte() }

        val run = runTransfer(
            data,
            onAccepted = { engine, header ->
                if (header.frameType == AirWireCodec.TYPE_FILE_EOF) {
                    engine.onControlFrameReceived(
                        header.copy(frameType = AirWireCodec.TYPE_ACK_FINAL),
                        byteArrayOf(0x00)
                    )
                }
            }
        )

        assertEquals(FileTransferOutcome.TERMINAL_FAILURE, run.outcome)
    }

    @Test
    fun malformedAckFinalIsTerminalFailure() {
        val data = ByteArray(4_096) { (it % 127).toByte() }
        val malformedPayloads = listOf(
            ByteArray(0),
            byteArrayOf(0x02),
            byteArrayOf(0x01, 0x00)
        )

        for (payload in malformedPayloads) {
            val run = runTransfer(
                data,
                onAccepted = { engine, header ->
                    if (header.frameType == AirWireCodec.TYPE_FILE_EOF) {
                        engine.onControlFrameReceived(
                            header.copy(frameType = AirWireCodec.TYPE_ACK_FINAL),
                            payload
                        )
                    }
                }
            )

            assertEquals(
                "malformed ACK_FINAL (${payload.size} bytes) must never be retryable",
                FileTransferOutcome.TERMINAL_FAILURE,
                run.outcome
            )
        }
    }

    @Test
    fun eofSendFailureAfterDataIsTerminalFailure() {
        val data = ByteArray(70_001) { (it % 211).toByte() }

        val run = runTransfer(
            data,
            lanDecision = { header, _ ->
                header.frameType != AirWireCodec.TYPE_FILE_EOF
            }
        )

        assertEquals(FileTransferOutcome.TERMINAL_FAILURE, run.outcome)
        assertEquals(
            listOf(
                AirWireCodec.TYPE_FILE_META,
                AirWireCodec.TYPE_FILE_CHUNK,
                AirWireCodec.TYPE_FILE_CHUNK
            ),
            run.acceptedFrameTypes
        )
    }

    @Test
    fun zeroFrameNoTargetFailureIsRetryable() {
        val data = ByteArray(70_001) { (it % 197).toByte() }

        val run = runTransfer(
            data,
            lanDecision = { _, _ -> false },
            relayDecision = { _, _ -> false }
        )

        assertEquals(FileTransferOutcome.RETRYABLE_NO_TRANSPORT, run.outcome)
        assertEquals(0, run.acceptedFrameCount)
        assertTrue(run.acceptedFrameTypes.isEmpty())
    }

    @Test
    fun exceptionAfterPartialSendIsTerminalFailure() {
        val data = ByteArray(70_001) { (it % 181).toByte() }
        var chunkAttempts = 0

        val run = runTransfer(
            data,
            lanDecision = { header, _ ->
                when (header.frameType) {
                    AirWireCodec.TYPE_FILE_META -> true
                    AirWireCodec.TYPE_FILE_CHUNK -> {
                        chunkAttempts++
                        if (chunkAttempts == 1) {
                            true
                        } else {
                            throw java.io.IOException("link lost after partial send")
                        }
                    }
                    else -> true
                }
            }
        )

        assertEquals(FileTransferOutcome.TERMINAL_FAILURE, run.outcome)
        assertEquals(
            listOf(AirWireCodec.TYPE_FILE_META, AirWireCodec.TYPE_FILE_CHUNK),
            run.acceptedFrameTypes
        )
        assertEquals(2, chunkAttempts)
    }

    private fun runTransfer(
        data: ByteArray,
        lanDecision: (AirWireCodec.FrameHeader, Int) -> Boolean = { _, _ -> true },
        relayDecision: (AirWireCodec.FrameHeader, Int) -> Boolean = { _, _ -> false },
        onAccepted: (ResumableOutboxEngine, AirWireCodec.FrameHeader) -> Unit = { _, _ -> }
    ): OutcomeRun = runBlocking {
        val file = writeTempFile(data)
        val acceptedFrames = CopyOnWriteArrayList<ByteArray>()
        val confirmed = AtomicLong(0L)
        var lanAttempt = 0
        var relayAttempt = 0

        lateinit var engine: ResumableOutboxEngine
        engine = ResumableOutboxEngine(
            scope = this,
            contentResolver = null,
            secretKeyProvider = { masterKey },
            streamFileChunkViaLan = { _, frame ->
                val header = AirWireCodec.parseHeader(frame)
                val accepted = lanDecision(header, lanAttempt++)
                if (accepted) {
                    acceptedFrames.add(frame)
                    onAccepted(engine, header)
                }
                accepted
            },
            streamFileChunkViaIrohOrRelay = { _, frame ->
                val header = AirWireCodec.parseHeader(frame)
                val accepted = relayDecision(header, relayAttempt++)
                if (accepted) {
                    acceptedFrames.add(frame)
                    onAccepted(engine, header)
                }
                accepted
            }
        )

        try {
            val outcome = StreamingFileReader(file).use { reader ->
                engine.streamFileFromReaderWithOutcome(
                    transferId = transferId,
                    fileName = "task080.bin",
                    expectedSize = data.size.toLong(),
                    reader = reader,
                    sessionKey = sessionKey,
                    confirmed = confirmed
                )
            }
            OutcomeRun(
                outcome = outcome,
                acceptedFrameTypes = acceptedFrames.map {
                    AirWireCodec.parseHeader(it).frameType
                },
                acceptedFrameCount = acceptedFrames.size
            )
        } finally {
            engine.shutdown()
            file.delete()
        }
    }

    private fun writeTempFile(data: ByteArray): File {
        val file = File.createTempFile("airpaste-080-", ".bin")
        FileOutputStream(file).use { it.write(data) }
        return file
    }
}
