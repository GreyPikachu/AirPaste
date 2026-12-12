package audit

import com.example.airpaste.transport.AirWireCodec
import com.example.airpaste.transport.PersistentLanSession
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.net.Socket
import java.net.ServerSocket
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import javax.crypto.spec.SecretKeySpec

class PersistentLanSessionIdleReadTimeoutTest {
    private val key = SecretKeySpec(ByteArray(32) { 0x42 }, "AES")
    private val transferId = java.util.UUID.fromString("00112233-4455-6677-8899-aabbccddeeff")

    @Test(timeout = 75_000)
    fun idleTimeoutAfterThirtySecondsClosesSocketThenLaterTransferReconnectsAndReceivesAck() {
        runBlocking {
            IdleAckServer(ackFrame()).use { server ->
                val ackReceived = CountDownLatch(1)
                val receivedHeader = AtomicReference<AirWireCodec.FrameHeader?>()
                val session = PersistentLanSession(
                    scope = this,
                    secretKeyProvider = { key },
                    onControlFrameFromMac = { header, _ ->
                        receivedHeader.set(header)
                        ackReceived.countDown()
                    }
                )
                try {
                    assertTrue(session.sendFrameOverPersistentLan("127.0.0.1", server.port, clientFrame(0)))
                    assertTrue("server must accept the socket", server.firstAccepted.await(3, TimeUnit.SECONDS))

                    val idleSocket = activeSocket(session)
                    assertTrue("first connection must be live before idle timeout", idleSocket != null)
                    assertFalse(idleSocket!!.isClosed)

                    val idleStartedNs = System.nanoTime()
                    awaitCondition(
                        timeoutMs = 38_000,
                        message = "the 30s read timeout must close the idle socket instead of leaving it live with a dead ACK reader"
                    ) { activeSocket(session) == null }
                    val idleMs = (System.nanoTime() - idleStartedNs) / 1_000_000
                    assertTrue("expected > 30s idle period before recovery, observed ${idleMs}ms", idleMs >= 29_000)

                    assertTrue("timed-out client socket must be closed", idleSocket.isClosed)
                    assertNull("output stream must not outlive the ACK reader", outputStream(session))
                    assertTrue(
                        "readerJob must not be left alive for the dead socket",
                        readerJob(session)?.isCompleted ?: true
                    )

                    // Same target: a later transfer must create a fresh socket and a fresh ACK reader.
                    assertTrue(session.sendFrameOverPersistentLan("127.0.0.1", server.port, clientFrame(16)))
                    assertTrue("server must accept the reconnected socket", server.secondAccepted.await(10, TimeUnit.SECONDS))
                    assertTrue("later transfer must receive its ACK", ackReceived.await(10, TimeUnit.SECONDS))

                    assertEquals(AirWireCodec.TYPE_ACK, receivedHeader.get()?.frameType)
                    val reconnectedSocket = activeSocket(session)
                    assertTrue("reconnected socket must be live", reconnectedSocket != null && !reconnectedSocket.isClosed)
                    assertNotSame("reconnect must not reuse the timed-out socket", idleSocket, reconnectedSocket)
                    assertTrue(
                        "a live socket must always have a live ACK reader",
                        readerJob(session)?.isActive == true
                    )
                } finally {
                    session.close()
                }
            }
        }
    }

    @Test(timeout = 15_000)
    fun socketTimeoutClosesSocketAndClearsLiveOutputBeforeReconnect() {
        runBlocking {
            IdleAckServer(ackFrame()).use { server ->
                val session = PersistentLanSession(
                    scope = this,
                    secretKeyProvider = { key },
                    onControlFrameFromMac = { _, _ -> },
                    readTimeoutMs = 250
                )
                try {
                    assertTrue(session.sendFrameOverPersistentLan("127.0.0.1", server.port, clientFrame(0)))
                    assertTrue(server.firstAccepted.await(3, TimeUnit.SECONDS))

                    val timedOutSocket = activeSocket(session)
                    val timedOutReader = readerJob(session)
                    assertTrue(timedOutSocket != null && timedOutReader != null)

                    awaitCondition(
                        timeoutMs = 3_000,
                        message = "short idle read timeout must tear down the session state"
                    ) { activeSocket(session) == null }

                    assertTrue("client socket must be closed by the timeout handler", timedOutSocket!!.isClosed)
                    assertTrue("reader job must complete when its socket dies", timedOutReader!!.isCompleted)
                    assertNull("no output stream may remain after reader death", outputStream(session))

                    assertTrue(
                        "a send after idle timeout must reconnect instead of writing to the dead socket",
                        session.sendFrameOverPersistentLan("127.0.0.1", server.port, clientFrame(16))
                    )
                    assertTrue(server.secondAccepted.await(5, TimeUnit.SECONDS))
                } finally {
                    session.close()
                }
            }
        }
    }

    @Test(timeout = 15_000)
    fun closeCancelsReaderAndDoesNotLeakSocketOrJob() {
        runBlocking {
            IdleAckServer(ackFrame()).use { server ->
                val session = PersistentLanSession(
                    scope = this,
                    secretKeyProvider = { key },
                    onControlFrameFromMac = { _, _ -> }
                )
                assertTrue(session.sendFrameOverPersistentLan("127.0.0.1", server.port, clientFrame(0)))
                assertTrue(server.firstAccepted.await(3, TimeUnit.SECONDS))

                val socket = activeSocket(session)
                val reader = readerJob(session)
                assertTrue(socket != null && reader != null)

                session.close()
                withTimeout(5_000) { reader!!.join() }
                session.close() // idempotent close must not resurrect or leak anything

                assertTrue("reader must terminate on close", reader!!.isCompleted)
                assertTrue("socket must be closed on close", socket!!.isClosed)
                assertNull("activeSocket must be released", activeSocket(session))
                assertNull("outputStream must be released", outputStream(session))
                assertNull("readerJob must be released", readerJob(session))
            }
        }
    }

    private fun clientFrame(offset: Long): ByteArray {
        val masterKey = requireNotNull(key.encoded)
        return AirWireCodec.encodeFrame(
            sessionKey = AirWireCodec.deriveSessionKey(masterKey, transferId),
            frameType = AirWireCodec.TYPE_FILE_CHUNK,
            transferId = transferId,
            byteOffset = offset,
            payload = ByteArray(16) { (offset + it).toByte() }
        )
    }

    private fun ackFrame(): ByteArray = AirWireCodec.buildControlFrame(
        frameType = AirWireCodec.TYPE_ACK,
        transferId = transferId,
        byteOffset = 16,
        masterKey = requireNotNull(key.encoded)
    )

    private fun activeSocket(session: PersistentLanSession): Socket? =
        privateField<Socket>(session, "activeSocket")

    private fun outputStream(session: PersistentLanSession): java.io.OutputStream? =
        privateField<java.io.OutputStream>(session, "outputStream")

    private fun readerJob(session: PersistentLanSession): Job? =
        privateField<Job>(session, "readerJob")

    @Suppress("UNCHECKED_CAST")
    private fun <T> privateField(session: PersistentLanSession, name: String): T? =
        PersistentLanSession::class.java
            .getDeclaredField(name)
            .apply { isAccessible = true }
            .get(session) as? T

    private suspend fun awaitCondition(timeoutMs: Long, message: String, condition: () -> Boolean) {
        val deadline = System.nanoTime() + timeoutMs * 1_000_000
        while (System.nanoTime() < deadline) {
            if (condition()) return
            delay(25)
        }
        if (!condition()) fail(message)
    }

    /**
     * First connection: consume client bytes but never send an ACK, then wait until the client
     * closes it (the idle timeout). Second connection: send exactly one valid ACK control frame.
     */
    private class IdleAckServer(private val ackFrame: ByteArray) : AutoCloseable {
        private val server = ServerSocket(0)
        val firstAccepted = CountDownLatch(1)
        val secondAccepted = CountDownLatch(1)

        @Volatile
        private var firstSocket: Socket? = null

        @Volatile
        private var secondSocket: Socket? = null

        private val thread = Thread {
            try {
                server.accept().use { socket ->
                    firstSocket = socket
                    firstAccepted.countDown()
                    drainUntilClosed(socket)
                }
                server.accept().use { socket ->
                    secondSocket = socket
                    secondAccepted.countDown()
                    socket.getOutputStream().apply {
                        write(ackFrame)
                        flush()
                    }
                    drainUntilClosed(socket)
                }
            } catch (_: Exception) {
                // Test teardown closes the server socket.
            }
        }.apply { isDaemon = true }

        init {
            thread.start()
        }

        val port: Int
            get() = server.localPort

        override fun close() {
            runCatching { server.close() }
            runCatching { firstSocket?.close() }
            runCatching { secondSocket?.close() }
            runCatching { thread.join(1_000) }
        }

        private fun drainUntilClosed(socket: Socket) {
            val buffer = ByteArray(4 * 1024)
            val input = socket.getInputStream()
            while (input.read(buffer) != -1) {
                // Intentionally idle: the server never sends an ACK on the first connection.
            }
        }
    }
}
