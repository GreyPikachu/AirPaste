package com.example.airpaste.transport

import android.util.Log
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.io.BufferedOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.SecretKey

/**
 * Долгоживущий потоковый TCP-клиент для локальной сети AirWire v3.
 *
 * Архитектурные свойства:
 * 1. Удерживает один постоянный TCP сокет на всё время передачи (ликвидация TIME_WAIT сокетов).
 * 2. Читает встречные кадры управления (ACK, ACK_FINAL, NACK_RESUME) в фоновой корутине.
 * 3. Circuit Breaker: при сбое подключения блокирует попытки LAN на 15 секунд, позволяя мгновенно переключаться на резерв.
 */
class PersistentLanSession(
    private val scope: CoroutineScope,
    private val secretKeyProvider: () -> SecretKey?,
    private val onControlFrameFromMac: (AirWireCodec.FrameHeader, ByteArray) -> Unit
) {
    companion object {
        private const val TAG = "PersistentLanSession"
        private const val CONNECT_TIMEOUT_MS = 800       // Быстрый таймаут LAN (800 мс)
        private const val READ_TIMEOUT_MS = 30_000       // 30 с между кадрами
        const val CIRCUIT_BREAKER_COOLDOWN_MS = 15_000L
    }

    private val writeMutex = Mutex()
    private var activeSocket: Socket? = null
    private var outputStream: OutputStream? = null
    private var activeHost: String? = null
    private var activePort: Int = 0
    private var readerJob: Job? = null

    // Circuit Breaker: если LAN недоступен (пользователь на 4G LTE), не тратим 800 мс на каждый чанк!
    private val circuitOpenUntilMs = AtomicLong(0L)

    fun resetCircuitBreaker() {
        circuitOpenUntilMs.set(0L)
    }

    fun isCircuitOpen(): Boolean {
        return System.currentTimeMillis() < circuitOpenUntilMs.get()
    }

    fun tripCircuitBreakerForTesting() {
        circuitOpenUntilMs.set(System.currentTimeMillis() + CIRCUIT_BREAKER_COOLDOWN_MS)
    }

    /**
     * Отправляет зашифрованный кадр AirWire v3 в уже открытый потоковый TCP-сокет (0 мс на handshake со 2-го чанка!).
     */
    suspend fun sendFrameOverPersistentLan(host: String, port: Int, rawFrame: ByteArray): Boolean =
        withContext(Dispatchers.IO) {
            val now = System.currentTimeMillis()
            if (now < circuitOpenUntilMs.get()) {
                return@withContext false // Circuit Breaker открыт: мгновенный переход на резерв!
            }

            writeMutex.withLock {
                try {
                    val out = ensureConnectedLocked(host, port) ?: return@withLock false
                    out.write(rawFrame)
                    out.flush()
                    true
                } catch (e: Exception) {
                    if (e is CancellationException) throw e
                    Log.w(TAG, "LAN stream write failed to $host:$port (${e.message}), tripping circuit breaker")
                    closeLocked()
                    circuitOpenUntilMs.set(System.currentTimeMillis() + CIRCUIT_BREAKER_COOLDOWN_MS)
                    false
                }
            }
        }

    private fun ensureConnectedLocked(host: String, port: Int): OutputStream? {
        val current = activeSocket
        if (current != null && current.isConnected && !current.isClosed && activeHost == host && activePort == port) {
            return outputStream
        }

        closeLocked()
        return try {
            val sock = Socket()
            sock.tcpNoDelay = true
            sock.keepAlive = true
            sock.soTimeout = READ_TIMEOUT_MS
            sock.sendBufferSize = 128 * 1024
            sock.receiveBufferSize = 64 * 1024
            sock.connect(InetSocketAddress(host, port), CONNECT_TIMEOUT_MS)

            val out = BufferedOutputStream(sock.getOutputStream(), 64 * 1024)
            activeSocket = sock
            outputStream = out
            activeHost = host
            activePort = port

            startBackgroundReader(sock.getInputStream())
            Log.i(TAG, "Persistent LAN TCP session established to $host:$port")
            out
        } catch (e: Exception) {
            Log.w(TAG, "Failed to connect LAN socket to $host:$port: ${e.message}")
            circuitOpenUntilMs.set(System.currentTimeMillis() + CIRCUIT_BREAKER_COOLDOWN_MS)
            null
        }
    }

    /**
     * Фоновый чтец встречных кадров ACK (0xFE), ACK_FINAL (0xFD) и NACK_RESUME (0xFF) из того же TCP-сокета.
     */
    private fun startBackgroundReader(inputStream: InputStream) {
        readerJob?.cancel()
        readerJob = scope.launch(Dispatchers.IO) {
            try {
                while (isActive) {
                    val key = secretKeyProvider() ?: break
                    val decoded = StreamFrameReader.readNextFrameBlocking(inputStream, key)
                    onControlFrameFromMac(decoded.header, decoded.payload)
                }
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                // Сокет закрыт или разорван
                Log.d(TAG, "LAN reader ended: ${e.message}")
            }
        }
    }

    fun close() {
        scope.launch(Dispatchers.IO) {
            writeMutex.withLock { closeLocked() }
        }
    }

    private fun closeLocked() {
        readerJob?.cancel()
        readerJob = null
        runCatching { outputStream?.close() }
        runCatching { activeSocket?.close() }
        outputStream = null
        activeSocket = null
        activeHost = null
        activePort = 0
    }
}
