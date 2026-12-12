package com.example.airpaste.transport

import android.util.Log
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.io.BufferedOutputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketTimeoutException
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
    private val onControlFrameFromMac: (AirWireCodec.FrameHeader, ByteArray) -> Unit,
    private val readTimeoutMs: Int = READ_TIMEOUT_MS
) {
    companion object {
        private const val TAG = "PersistentLanSession"
        private const val CONNECT_TIMEOUT_MS = 800       // Быстрый таймаут LAN (800 мс)
        private const val READ_TIMEOUT_MS = 30_000       // 30 с между кадрами
        const val CIRCUIT_BREAKER_COOLDOWN_MS = 3_000L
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
     * Явно сообщает о новом проверенном endpoint'е (например, после успешного mDNS-резолва).
     *
     * Circuit Breaker сбрасывается только здесь, а не при каждом сравнении host/port в
     * [sendFrameOverPersistentLan]. Если endpoint действительно сменился, старое соединение
     * закрывается под тем же mutex, чтобы следующий send не писал в устаревший сокет.
     */
    suspend fun onEndpointChanged(host: String, port: Int) {
        writeMutex.withLock {
            if (activeHost != host || activePort != port) {
                closeLocked()
            }
            circuitOpenUntilMs.set(0L)
        }
    }

    /**
     * Отправляет зашифрованный кадр AirWire v3 в уже открытый потоковый TCP-сокет (0 мс на handshake со 2-го чанка!).
     */
    suspend fun sendFrameOverPersistentLan(host: String, port: Int, rawFrame: ByteArray): Boolean =
        withContext(Dispatchers.IO) {
            // Быстрый путь: не ждём mutex, если breaker уже открыт.
            if (isCircuitOpen()) return@withContext false

            writeMutex.withLock {
                // Повторная проверка под mutex сериализует send с onEndpointChanged().
                if (System.currentTimeMillis() < circuitOpenUntilMs.get()) {
                    return@withLock false // Circuit Breaker открыт: мгновенный переход на резерв!
                }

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
        if (current != null && current.isConnected && !current.isClosed &&
            activeHost == host && activePort == port && readerJob?.isActive == true
        ) {
            return outputStream
        }

        closeLocked()
        return try {
            val sock = Socket()
            sock.tcpNoDelay = true
            sock.keepAlive = true
            sock.soTimeout = readTimeoutMs
            sock.sendBufferSize = 128 * 1024
            sock.receiveBufferSize = 64 * 1024
            sock.connect(InetSocketAddress(host, port), CONNECT_TIMEOUT_MS)

            val out = BufferedOutputStream(sock.getOutputStream(), 64 * 1024)
            activeSocket = sock
            outputStream = out
            activeHost = host
            activePort = port

            startBackgroundReader(sock)
            circuitOpenUntilMs.set(0L)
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
     *
     * Любое завершение чтеца, включая idle SocketTimeoutException, означает потерю соединения.
     * Сокет и output stream закрываются, чтобы следующий send гарантированно пересоздал соединение
     * и запустил новый ACK-reader, а не писал в сокет с уже мёртвым чтецом.
     */
    private fun startBackgroundReader(socket: Socket) {
        readerJob?.cancel()
        readerJob = scope.launch(Dispatchers.IO) {
            try {
                val inputStream = socket.getInputStream()
                while (isActive) {
                    val key = secretKeyProvider()
                    if (key == null) {
                        Log.w(TAG, "LAN reader stopping: shared key unavailable")
                        break
                    }
                    val decoded = StreamFrameReader.readNextFrameBlocking(inputStream, key)
                    onControlFrameFromMac(decoded.header, decoded.payload)
                }
                if (isActive) {
                    closeAfterReaderEnded(socket, "stream ended")
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: SocketTimeoutException) {
                if (isActive) {
                    Log.i(TAG, "LAN ACK reader idle timeout after ${readTimeoutMs}ms; closing socket for reconnect")
                    closeAfterReaderEnded(socket, "idle timeout")
                }
            } catch (e: Exception) {
                if (isActive) {
                    // Сокет закрыт или разорван
                    Log.d(TAG, "LAN reader ended: ${e.message}; closing socket for reconnect")
                    closeAfterReaderEnded(socket, "reader failure")
                }
            }
        }
    }

    /**
     * Закрывает отказавший сокет сразу (это разблокирует возможного писателя), затем под mutex
     * очищает состояние только если этот сокет всё ещё активен. Проверка identity не позволяет
     * запоздавшему старому reader'у закрыть новое соединение после реконнекта.
     */
    private suspend fun closeAfterReaderEnded(failedSocket: Socket, reason: String) {
        runCatching { failedSocket.close() }
        writeMutex.withLock {
            if (activeSocket === failedSocket) {
                Log.i(TAG, "Closing persistent LAN session after ACK reader loss ($reason)")
                closeLocked()
            }
        }
    }

    fun close() {
        scope.launch(Dispatchers.IO) {
            writeMutex.withLock { closeLocked() }
        }
    }

    private fun closeLocked() {
        val socket = activeSocket
        val output = outputStream

        activeSocket = null
        outputStream = null
        activeHost = null
        activePort = 0

        readerJob?.cancel()
        readerJob = null

        // Закрываем сокет, чтобы разблокировать чтение reader'а. Output закрывается вместе с ним.
        runCatching { output?.close() }
        runCatching { socket?.close() }
    }
}
