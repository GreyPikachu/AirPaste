package com.example.airpaste.transport

import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import javax.crypto.spec.SecretKeySpec

class PersistentLanSessionTest {

    private val testKey = SecretKeySpec(ByteArray(32) { 0x42.toByte() }, "AES")

    @Test
    fun testCircuitBreakerTripsAndBlocksCalls() {
        runBlocking {
            val session = PersistentLanSession(
                scope = this,
                secretKeyProvider = { testKey },
                onControlFrameFromMac = { _, _ -> }
            )

            assertFalse("Circuit breaker must initially be closed", session.isCircuitOpen())

            // Trip the circuit breaker
            session.tripCircuitBreakerForTesting()
            assertTrue("Circuit breaker must be open after tripping", session.isCircuitOpen())

            // While open, sending frames must return false immediately (0 ms timeout)
            val startTime = System.currentTimeMillis()
            val result = session.sendFrameOverPersistentLan("192.168.1.100", 8765, ByteArray(30))
            val elapsed = System.currentTimeMillis() - startTime

            assertFalse("Send must fail immediately when circuit is open", result)
            assertTrue("Call must return in under 50 ms without network blocking, took ${elapsed}ms", elapsed < 100)

            // Reset circuit breaker
            session.resetCircuitBreaker()
            assertFalse("Circuit breaker must be closed after reset", session.isCircuitOpen())

            session.close()
        }
    }
}
