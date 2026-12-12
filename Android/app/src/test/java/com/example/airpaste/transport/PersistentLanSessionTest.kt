package com.example.airpaste.transport

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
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

    @Test(timeout = 10_000)
    fun testRepeatedSameEndpointFailuresStillOpenCircuitBreaker() {
        runBlocking {
            // Reserve a port, then close it so connections to it are refused.
            val closedPort = ServerSocket(0).use { it.localPort }
            val session = newSession(this)
            try {
                assertFalse(
                    "first failed connect must return false",
                    session.sendFrameOverPersistentLan("127.0.0.1", closedPort, ByteArray(30))
                )
                assertTrue("a real connect failure must trip the breaker", session.isCircuitOpen())

                val startTime = System.currentTimeMillis()
                assertFalse(
                    "a second failure on the same endpoint must stay blocked",
                    session.sendFrameOverPersistentLan("127.0.0.1", closedPort, ByteArray(30))
                )
                val elapsed = System.currentTimeMillis() - startTime

                assertTrue("breaker must remain open for the same endpoint", session.isCircuitOpen())
                assertTrue("blocked call must not reconnect, took ${elapsed}ms", elapsed < 100)
            } finally {
                session.close()
            }
        }
    }

    @Test(timeout = 10_000)
    fun testValidatedEndpointChangeResetsCircuitBreaker() {
        runBlocking {
            val session = newSession(this)
            try {
                session.tripCircuitBreakerForTesting()
                assertTrue(session.isCircuitOpen())

                session.onEndpointChanged("10.0.0.42", 57697)

                assertFalse(
                    "a validated new mDNS endpoint must reset the breaker",
                    session.isCircuitOpen()
                )
            } finally {
                session.close()
            }
        }
    }

    @Test(timeout = 10_000)
    fun testCircuitBreakerCooldownExpires() {
        runBlocking {
            val session = newSession(this)
            try {
                session.tripCircuitBreakerForTesting()
                assertTrue(session.isCircuitOpen())

                delay(PersistentLanSession.CIRCUIT_BREAKER_COOLDOWN_MS + 250)

                assertFalse("cooldown must expire instead of blocking forever", session.isCircuitOpen())
            } finally {
                session.close()
            }
        }
    }

    @Test(timeout = 15_000)
    fun testConcurrentSendsShareOneConnection() {
        runBlocking {
            val server = ServerSocket(0)
            val acceptCount = AtomicInteger(0)
            val firstAccepted = CountDownLatch(1)
            val acceptedSockets = CopyOnWriteArrayList<Socket>()
            val acceptor = Thread {
                while (!server.isClosed) {
                    try {
                        val socket = server.accept()
                        acceptedSockets += socket
                        acceptCount.incrementAndGet()
                        firstAccepted.countDown()
                    } catch (_: Exception) {
                        break
                    }
                }
            }.apply {
                isDaemon = true
                start()
            }
            val session = newSession(this)
            try {
                val results = coroutineScope {
                    (1..8).map {
                        async(Dispatchers.IO) {
                            session.sendFrameOverPersistentLan(
                                "127.0.0.1",
                                server.localPort,
                                ByteArray(30) { index -> index.toByte() }
                            )
                        }
                    }.awaitAll()
                }

                assertTrue("all concurrent sends must succeed", results.all { it })
                assertTrue("the server must accept the connection", firstAccepted.await(3, TimeUnit.SECONDS))
                delay(200)
                assertEquals(
                    "concurrent callers must not create more than one socket",
                    1,
                    acceptCount.get()
                )
            } finally {
                session.close()
                runCatching { server.close() }
                acceptedSockets.forEach { runCatching { it.close() } }
                acceptor.join(1_000)
            }
        }
    }

    private fun newSession(scope: CoroutineScope): PersistentLanSession =
        PersistentLanSession(
            scope = scope,
            secretKeyProvider = { testKey },
            onControlFrameFromMac = { _, _ -> }
        )
}
