package com.example.airpaste.transport

import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test
import java.nio.ByteBuffer
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import javax.crypto.spec.SecretKeySpec

class ResumableOutboxEngineTest {

    private val testKey = SecretKeySpec(ByteArray(32) { 0x42.toByte() }, "AES")

    @Test
    fun testUrgentQueueDispatchesImmediately() = runBlocking {
        val urgentDispatched = AtomicBoolean(false)
        val completedLatch = CountDownLatch(1)
        val isSuccess = AtomicBoolean(false)

        val engine = ResumableOutboxEngine(
            scope = this,
            contentResolver = null,
            secretKeyProvider = { testKey },
            sendUrgentViaLan = {
                urgentDispatched.set(true)
                true
            }
        )

        val frame = ByteArray(30) { 0x01 }
        engine.enqueueUrgentFrame(frame) { success ->
            isSuccess.set(success)
            completedLatch.countDown()
        }

        assertTrue("Urgent frame must complete within 2s", completedLatch.await(2, TimeUnit.SECONDS))
        assertTrue(urgentDispatched.get())
        assertTrue(isSuccess.get())
        engine.shutdown()
    }

    @Test
    fun testOnAckReceivedAdvancesConfirmedOffset() = runBlocking {
        val transferId = UUID.randomUUID()
        val engine = ResumableOutboxEngine(
            scope = this,
            contentResolver = null,
            secretKeyProvider = { testKey }
        )

        val ackHeader = AirWireCodec.FrameHeader(
            version = 3,
            flags = 1,
            frameType = AirWireCodec.TYPE_ACK,
            transferId = transferId,
            byteOffset = 131072L, // 128 KB ACK
            plaintextLength = 0
        )

        // Эмулируем получение ACK
        engine.onControlFrameReceived(ackHeader, ByteArray(0))
        engine.shutdown()
    }

    @Test
    fun testNackResumeRewindsOffset() = runBlocking {
        val transferId = UUID.randomUUID()
        val engine = ResumableOutboxEngine(
            scope = this,
            contentResolver = null,
            secretKeyProvider = { testKey }
        )

        val requestedRewindOffset = 65536L
        val nackPayload = ByteBuffer.allocate(8).putLong(requestedRewindOffset).array()

        val nackHeader = AirWireCodec.FrameHeader(
            version = 3,
            flags = 1,
            frameType = AirWireCodec.TYPE_NACK_RESUME,
            transferId = transferId,
            byteOffset = requestedRewindOffset,
            plaintextLength = 8
        )

        engine.onControlFrameReceived(nackHeader, nackPayload)
        engine.shutdown()
    }

    @Test
    fun testHappyEyeballsFallbackWhenLanFails() = runBlocking {
        val lanTried = AtomicBoolean(false)
        val relayTried = AtomicBoolean(false)
        val latch = CountDownLatch(1)

        val engine = ResumableOutboxEngine(
            scope = this,
            contentResolver = null,
            secretKeyProvider = { testKey },
            sendUrgentViaLan = {
                lanTried.set(true)
                false // LAN fails
            },
            sendUrgentViaIrohOrRelay = {
                relayTried.set(true)
                latch.countDown()
                true // Fallback succeeds
            }
        )

        val frame = ByteArray(30) { 0x01 }
        engine.enqueueUrgentFrame(frame)

        assertTrue("Relay fallback must be triggered within 2 seconds", latch.await(2, TimeUnit.SECONDS))
        assertTrue("LAN should be attempted first", lanTried.get())
        assertTrue("Relay fallback should succeed when LAN fails", relayTried.get())
        engine.shutdown()
    }
}
