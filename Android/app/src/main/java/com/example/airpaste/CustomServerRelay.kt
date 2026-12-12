package com.example.airpaste

import android.content.Context
import android.content.pm.ApplicationInfo
import android.os.Handler
import android.os.Looper
import android.util.Log
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okio.ByteString.Companion.toByteString
import org.json.JSONObject
import java.net.URI
import java.security.MessageDigest
import java.util.concurrent.TimeUnit
import kotlin.random.Random
import com.example.airpaste.transport.AirWireCodec

/**
 * High-performance OkHttp WebSocket client for AirPaste custom relay daemon (TASK-034).
 * Connects to a private Go relay server over WSS in production
 * (e.g. wss://relay.example.com/ws). There is no built-in default endpoint:
 * the user must configure one explicitly.
 * Implements [DataRelay] for seamless cascade fallback in [SentinelService].
 */
class CustomServerRelay(
    private val context: Context,
    private val cryptoManager: CryptoManager
) : DataRelay {

    companion object {
        private const val TAG = "CustomServerRelay"
        const val PREFS_NAME = "airpaste_prefs"
        const val KEY_CUSTOM_RELAY_ENABLED = "custom_relay_enabled"
        const val KEY_CUSTOM_RELAY_URL = "custom_relay_url"
        const val KEY_CUSTOM_RELAY_TOKEN = "custom_relay_token"
        const val KEY_LOSSLESS_MEDIA_ENABLED = "lossless_media_enabled"

        /**
         * Empty on purpose: a relay must be configured explicitly. Release
         * builds additionally reject cleartext `ws://` endpoints; use `wss://`.
         */
        const val DEFAULT_SERVER_URL = ""

        data class RelayUrlValidation(val url: String?, val error: String?) {
            val isValid: Boolean get() = url != null
        }

        /**
         * Normalizes an explicit relay endpoint. A bare host is upgraded to
         * WSS; cleartext `ws://` is only accepted when [allowCleartext] is true
         * (debug builds). Raw LAN TCP sockets are unaffected by this policy.
         */
        fun normalizeRelayUrl(
            raw: String,
            allowCleartext: Boolean
        ): RelayUrlValidation {
            val trimmed = raw.trim()
            if (trimmed.isEmpty()) {
                return RelayUrlValidation(null, "Укажите адрес сервера ретрансляции")
            }

            val lowercased = trimmed.lowercase()
            val candidate = when {
                lowercased.startsWith("ws://") || lowercased.startsWith("wss://") -> trimmed
                trimmed.contains("://") ->
                    return RelayUrlValidation(null, "Поддерживаются только адреса ws:// и wss://")
                else -> "wss://$trimmed"
            }

            val uri = try {
                URI(candidate)
            } catch (e: Exception) {
                return RelayUrlValidation(null, "Некорректный формат адреса сервера")
            }

            val scheme = uri.scheme?.lowercase()
            if (scheme != "ws" && scheme != "wss") {
                return RelayUrlValidation(null, "Поддерживаются только адреса ws:// и wss://")
            }
            if (uri.host.isNullOrEmpty()) {
                return RelayUrlValidation(null, "Некорректный формат адреса сервера")
            }
            if (uri.rawQuery != null || uri.rawFragment != null) {
                return RelayUrlValidation(null, "Адрес сервера не должен содержать query или fragment")
            }
            if (scheme == "ws" && !allowCleartext) {
                return RelayUrlValidation(
                    null,
                    "Небезопасный ws:// запрещён. Используйте wss:// или debug-сборку для локальной разработки."
                )
            }

            return RelayUrlValidation(candidate.trimEnd('/'), null)
        }

        /**
         * Standalone diagnostic test probe to verify reachability and latency of a custom relay server.
         * Opens an ephemeral WebSocket, awaits the 'init' frame, measures RTT, and closes cleanly.
         */
        fun testConnection(
            urlStr: String,
            token: String,
            // The settings UI reuses this probe for local debug relays. The
            // actual connection path (and the release network security config)
            // still rejects cleartext in production builds.
            allowCleartext: Boolean = true,
            onResult: (Boolean, Int?, String) -> Unit
        ) {
            val validation = normalizeRelayUrl(urlStr, allowCleartext)
            if (!validation.isValid) {
                onResult(false, null, validation.error ?: "Некорректный адрес сервера")
                return
            }

            val baseStr = validation.url!!

            val tokenParam = if (token.trim().isNotEmpty()) "&token=${token.trim()}" else ""
            val fullUrl = "$baseStr/ws?room=__probe__&role=android$tokenParam"

            val probeClient = OkHttpClient.Builder()
                .connectTimeout(5, TimeUnit.SECONDS)
                .readTimeout(5, TimeUnit.SECONDS)
                .build()

            val request = try {
                Request.Builder().url(fullUrl).build()
            } catch (e: Exception) {
                onResult(false, null, "Некорректный формат URL: ${e.localizedMessage}")
                return
            }

            val startTime = System.currentTimeMillis()
            var isFinished = false
            val handler = Handler(Looper.getMainLooper())

            // 7-second watchdog
            val watchdogRunnable = Runnable {
                synchronized(probeClient) {
                    if (!isFinished) {
                        isFinished = true
                        onResult(false, null, "Таймаут подключения: сервер не ответил за 7 секунд")
                    }
                }
            }
            handler.postDelayed(watchdogRunnable, 7000)

            probeClient.newWebSocket(request, object : WebSocketListener() {
                override fun onMessage(webSocket: WebSocket, text: String) {
                    synchronized(probeClient) {
                        if (isFinished) return
                        isFinished = true
                        handler.removeCallbacks(watchdogRunnable)
                    }

                    val latencyMs = (System.currentTimeMillis() - startTime).toInt().coerceAtLeast(1)
                    webSocket.close(1000, "probe complete")
                    handler.post {
                        onResult(true, latencyMs, "Подключение успешно! Задержка: $latencyMs мс")
                    }
                }

                override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                    synchronized(probeClient) {
                        if (isFinished) return
                        isFinished = true
                        handler.removeCallbacks(watchdogRunnable)
                    }

                    val code = response?.code
                    val errorMsg = when {
                        code == 401 -> "Ошибка 401: Неверный токен авторизации"
                        code == 404 -> "Ошибка 404: Эндпоинт релея не найден"
                        t.message?.contains("Failed to connect") == true || t.message?.contains("ECONNREFUSED") == true ->
                            "Соединение отклонено (порт закрыт или сервер выключен)"
                        else -> "Ошибка подключения: ${t.localizedMessage ?: t.message ?: "сбой сети"}"
                    }

                    handler.post {
                        onResult(false, null, errorMsg)
                    }
                }
            })
        }
    }

    private val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private val handler = Handler(Looper.getMainLooper())
    private val allowCleartextRelay =
        (context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0

    @Volatile
    var isConnected: Boolean = false
        private set

    @Volatile
    var isPeerOnline: Boolean = false
        private set

    val isEnabled: Boolean
        get() = prefs.getBoolean(KEY_CUSTOM_RELAY_ENABLED, false)

    val serverUrl: String
        get() = prefs.getString(KEY_CUSTOM_RELAY_URL, DEFAULT_SERVER_URL)?.trim() ?: DEFAULT_SERVER_URL

    val authToken: String
        get() = prefs.getString(KEY_CUSTOM_RELAY_TOKEN, "")?.trim() ?: ""

    val isLosslessMediaEnabled: Boolean
        get() = prefs.getBoolean(KEY_LOSSLESS_MEDIA_ENABLED, false)

    override val isAvailable: Boolean
        get() = isEnabled && isConnected && isPeerOnline

    private var client: OkHttpClient? = null
    private var webSocket: WebSocket? = null
    private var isRunning: Boolean = false
    private var roomId: String? = null
    private var onDataReceivedCallback: ((Byte, ByteArray) -> Unit)? = null
    var onAirWireControlFrame: ((AirWireCodec.FrameHeader, ByteArray) -> Unit)? = null

    private var reconnectAttempt: Int = 0
    private var reconnectRunnable: Runnable? = null

    init {
        computeRoomId()
    }

    fun computeRoomId() {
        val secretBytes = cryptoManager.getSharedSecretBytes()
        if (secretBytes != null) {
            val md = MessageDigest.getInstance("SHA-256")
            val hash = md.digest(secretBytes)
            roomId = hash.joinToString("") { "%02x".format(it) }.take(32)
            Log.i(TAG, "CustomServerRelay roomId computed: ${roomId?.take(8)}...")
        } else {
            roomId = null
            Log.w(TAG, "CustomServerRelay: No shared secret, roomId is null")
        }
    }

    /**
     * Start the custom relay connection using the paired secret key.
     */
    fun start(onDataReceived: (Byte, ByteArray) -> Unit) {
        this.onDataReceivedCallback = onDataReceived
        computeRoomId()

        if (!isEnabled) {
            Log.i(TAG, "CustomServerRelay is disabled in preferences. Standing by.")
            stop()
            return
        }

        val validation = normalizeRelayUrl(serverUrl, allowCleartextRelay)
        if (!validation.isValid) {
            Log.e(TAG, "Custom relay enabled without a valid endpoint: ${validation.error}")
            stop()
            return
        }

        if (roomId == null) {
            Log.w(TAG, "Cannot start CustomServerRelay: Device not paired (missing secret key).")
            stop()
            return
        }

        isRunning = true
        reconnectAttempt = 0
        connect()
    }

    /**
     * Stop and disconnect the custom relay client.
     */
    fun stop() {
        isRunning = false
        cancelReconnect()

        try {
            webSocket?.close(1000, "Service stopped")
        } catch (e: Exception) {
            Log.d(TAG, "Error closing websocket: ${e.message}")
        }
        webSocket = null
        client = null

        isConnected = false
        isPeerOnline = false
        Log.i(TAG, "CustomServerRelay stopped cleanly")
    }

    /**
     * Reconnect when network state changes or configuration is updated.
     */
    fun reconnect(force: Boolean = false) {
        computeRoomId()
        if (!isRunning && isEnabled) {
            start(onDataReceivedCallback ?: return)
            return
        }
        if (isRunning) {
            if (force) {
                Log.i(TAG, "Forced reconnect requested. Resetting socket and reconnecting...")
                try {
                    webSocket?.close(1000, "Forced reconnect")
                } catch (ignored: Exception) {}
                webSocket = null
                isConnected = false
                isPeerOnline = false
                cancelReconnect()
                connect()
                return
            }
            // If already connected and healthy, do not violently tear down the socket
            if (isConnected && webSocket != null) {
                Log.d(TAG, "reconnect() ignored: CustomServerRelay is already actively connected.")
                return
            }
            cancelReconnect()
            connect()
        }
    }

    private fun connect() {
        if (!isRunning || roomId == null) return
        cancelReconnect()

        // Close any lingering connection
        val oldWs = webSocket
        webSocket = null
        isConnected = false
        isPeerOnline = false
        try {
            oldWs?.cancel()
        } catch (ignored: Exception) {}

        val validation = normalizeRelayUrl(serverUrl, allowCleartextRelay)
        if (!validation.isValid) {
            Log.e(TAG, "Invalid custom relay URL: ${validation.error}")
            stop()
            return
        }
        val baseStr = validation.url!!

        val tokenParam = if (authToken.isNotEmpty()) "&token=$authToken" else ""
        val url = "$baseStr/ws?room=$roomId&role=android$tokenParam"

        Log.i(TAG, "Connecting to Custom Relay: $baseStr/ws?room=${roomId?.take(8)}...&role=android")

        val okHttpClient = OkHttpClient.Builder()
            .pingInterval(20, TimeUnit.SECONDS)
            .connectTimeout(10, TimeUnit.SECONDS)
            .readTimeout(0, TimeUnit.MILLISECONDS) // Indefinite read for persistent socket
            .build()
        this.client = okHttpClient

        val request = try {
            Request.Builder().url(url).build()
        } catch (e: Exception) {
            Log.e(TAG, "Invalid WebSocket URL: $url", e)
            scheduleReconnect()
            return
        }

        webSocket = okHttpClient.newWebSocket(request, object : WebSocketListener() {
            override fun onOpen(ws: WebSocket, response: Response) {
                if (ws !== webSocket) {
                    Log.d(TAG, "onOpen ignored for stale socket")
                    ws.close(1000, "stale socket")
                    return
                }
                Log.i(TAG, "WebSocket handshake opened to $baseStr")
                reconnectAttempt = 0
                isConnected = true
            }

            override fun onMessage(ws: WebSocket, text: String) {
                if (ws !== webSocket) return
                handleTextMessage(text)
            }

            override fun onMessage(ws: WebSocket, bytes: ByteString) {
                if (ws !== webSocket) return
                handleBinaryMessage(bytes.toByteArray())
            }

            override fun onFailure(ws: WebSocket, t: Throwable, response: Response?) {
                if (ws !== webSocket) {
                    Log.d(TAG, "onFailure ignored for stale socket: ${t.message}")
                    return
                }
                Log.w(TAG, "WebSocket connection failure: ${t.localizedMessage ?: t.message} (HTTP ${response?.code})")
                isConnected = false
                isPeerOnline = false
                scheduleReconnect()
            }

            override fun onClosed(ws: WebSocket, code: Int, reason: String) {
                if (ws !== webSocket) {
                    Log.d(TAG, "onClosed ignored for stale socket: $code / $reason")
                    return
                }
                Log.i(TAG, "WebSocket closed by remote: $code / $reason")
                isConnected = false
                isPeerOnline = false
                // Do not reconnect on normal closure (1000) or if replaced by newer peer session (1008)
                if (isRunning && code != 1000 && code != 1008) {
                    scheduleReconnect()
                }
            }
        })
    }

    private fun handleTextMessage(text: String) {
        try {
            val json = JSONObject(text)
            when (json.optString("type")) {
                "init" -> {
                    val role = json.optString("role")
                    val room = json.optString("room")
                    Log.i(TAG, "Relay initialized. Role: $role, Room: ${room.take(8)}...")
                    isConnected = true
                }
                "presence" -> {
                    val peer = json.optString("peer")
                    val status = json.optString("status")
                    val online = (status == "online")
                    Log.i(TAG, "Peer presence update: peer=$peer, status=$status")
                    if (peer == "macos") {
                        isPeerOnline = online
                    }
                }
                "pong" -> {
                    Log.d(TAG, "Received pong frame from relay")
                }
                else -> {
                    Log.d(TAG, "Unhandled text frame: $text")
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "Failed to parse text message: $text", e)
        }
    }

    private fun handleBinaryMessage(raw: ByteArray) {
        if (raw.isEmpty()) return

        if (raw.size >= AirWireCodec.HEADER_SIZE) {
            val version = (raw[0].toInt() and 0xFF) shr 4
            if (version == AirWireCodec.PROTOCOL_VERSION || raw[0] == 0x22.toByte() || raw[0] == 0x23.toByte()) {
                try {
                    val header = AirWireCodec.parseHeader(raw)
                    if (header.frameType == AirWireCodec.TYPE_ACK ||
                        header.frameType == AirWireCodec.TYPE_ACK_FINAL ||
                        header.frameType == AirWireCodec.TYPE_NACK_RESUME
                    ) {
                        Log.i(TAG, "Received AirWire v3 control frame via relay: type=${header.frameType}, offset=${header.byteOffset}")
                        onAirWireControlFrame?.invoke(header, raw)
                        return
                    }
                } catch (e: Exception) {
                    Log.d(TAG, "Not an AirWire v3 control frame: ${e.message}")
                }
            }
        }

        val type = raw[0]
        val payload = raw.copyOfRange(1, raw.size)

        try {
            val decrypted = cryptoManager.decrypt(payload) ?: payload
            val plainType = when (type) {
                NetworkClient.TYPE_TEXT_ENCRYPTED -> NetworkClient.TYPE_TEXT
                NetworkClient.TYPE_IMAGE_ENCRYPTED -> NetworkClient.TYPE_IMAGE
                NetworkClient.TYPE_SCREENSHOT_ENCRYPTED -> NetworkClient.TYPE_SCREENSHOT
                else -> type
            }
            Log.i(TAG, "Received binary payload via relay: type=$plainType (rawType=$type), size=${decrypted.size} bytes")
            onDataReceivedCallback?.invoke(plainType, decrypted)
        } catch (e: Exception) {
            Log.e(TAG, "Error decrypting relay packet", e)
        }
    }

    /**
     * Sends encrypted data packet over Custom Server Relay.
     * Wire format: [type_byte][AES-256-GCM encrypted payload].
     */
    override fun send(type: Byte, data: ByteArray, onResult: (Boolean) -> Unit) {
        if (!isAvailable) {
            Log.d(TAG, "Cannot send: CustomServerRelay is not available (enabled=$isEnabled, connected=$isConnected, peerOnline=$isPeerOnline)")
            onResult(false)
            return
        }
        val currentWs = webSocket
        if (currentWs == null) {
            Log.d(TAG, "Cannot send: CustomServerRelay webSocket is null")
            onResult(false)
            return
        }

        // Check OkHttp internal backpressure buffer (prevent OOM, allow up to 32MB for raw lossless photos)
        val currentQueue = currentWs.queueSize()
        if (currentQueue > 32 * 1024 * 1024) {
            Log.w(TAG, "WebSocket queue is congested ($currentQueue bytes). Dropping send.")
            onResult(false)
            return
        }

        try {
            val encType = when (type) {
                NetworkClient.TYPE_TEXT -> NetworkClient.TYPE_TEXT_ENCRYPTED
                NetworkClient.TYPE_IMAGE -> NetworkClient.TYPE_IMAGE_ENCRYPTED
                NetworkClient.TYPE_SCREENSHOT -> NetworkClient.TYPE_SCREENSHOT_ENCRYPTED
                else -> type
            }
            val encrypted = cryptoManager.encrypt(data)
            if (encrypted == null) {
                Log.e(TAG, "Encryption failed for payload")
                onResult(false)
                return
            }
            val packet = ByteArray(1 + encrypted.size)
            packet[0] = encType
            System.arraycopy(encrypted, 0, packet, 1, encrypted.size)

            val sent = currentWs.send(packet.toByteString())
            if (sent) {
                Log.i(TAG, "Dispatched binary packet type=$encType (${packet.size} bytes) to relay")
            } else {
                Log.w(TAG, "Failed to enqueue packet to WebSocket")
            }
            onResult(sent)
        } catch (e: Exception) {
            Log.e(TAG, "Exception encrypting/sending packet over relay", e)
            onResult(false)
        }
    }

    /**
     * Sends pre-framed raw binary payload (e.g. AirWire v3 encrypted frame) directly over WebSocket.
     */
    fun sendRawBinary(rawFrame: ByteArray): Boolean {
        if (!isAvailable) {
            Log.w(TAG, "sendRawBinary skipped: relay is not available (enabled=$isEnabled, connected=$isConnected, peerOnline=$isPeerOnline)")
            return false
        }
        val currentWs = webSocket ?: return false
        if (!isConnected) return false
        if (currentWs.queueSize() > 32 * 1024 * 1024) return false
        return try {
            currentWs.send(rawFrame.toByteString())
        } catch (e: Exception) {
            Log.e(TAG, "Error sending raw binary frame over relay", e)
            false
        }
    }

    private fun scheduleReconnect() {
        if (!isRunning) return
        cancelReconnect()

        reconnectAttempt++
        // Exponential backoff with jitter: min(30s, 1s * 2^(attempt-1)) + jitter
        val baseDelay = (1000L * (1 shl (reconnectAttempt - 1).coerceAtMost(5))).coerceAtMost(30_000L)
        val jitter = Random.nextLong(100L, 500L)
        val delay = baseDelay + jitter

        Log.i(TAG, "Scheduling Custom Relay reconnect #$reconnectAttempt in ${delay}ms")

        val runnable = Runnable {
            if (isRunning) {
                connect()
            }
        }
        reconnectRunnable = runnable
        handler.postDelayed(runnable, delay)
    }

    private fun cancelReconnect() {
        reconnectRunnable?.let { handler.removeCallbacks(it) }
        reconnectRunnable = null
    }
}
