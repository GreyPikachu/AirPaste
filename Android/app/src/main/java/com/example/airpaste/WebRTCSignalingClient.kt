package com.example.airpaste

import android.util.Base64
import android.util.Log
import org.json.JSONObject
import org.webrtc.*
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Этап 2 и 3/4: WebRTC Signaling + P2P отправка файла с Android
 *
 * Схема работы:
 * 1. Android генерирует OFFER (SDP) и ICE-кандидаты
 * 2. Оба отправляются в Firestore (уже зашифрованный канал)
 * 3. Mac читает их, отвечает ANSWER + своими ICE-кандидатами
 * 4. Туннель поднят! Передаём файл кусками по 16 КБ
 */
class WebRTCSignalingClient(
    private val sharedSecretKey: ByteArray,
    private val context: android.content.Context,
    private val projectId: String,
    private val apiKey: String = ""
) {
    companion object {
        private const val TAG = "WebRTCSignaling"
        private const val CHUNK_SIZE = 16 * 1024 // 16 КБ — безопасный размер для SCTP
        private const val BUFFER_THRESHOLD = 512 * 1024L // 512 КБ — порог паузы отправки
        
        private var isWebRtcInitialized = false
        private var globalPeerConnectionFactory: PeerConnectionFactory? = null
    }

    // Типы сигнальных сообщений (отдельный документ "signaling" внутри комнаты)
    private object SignalType {
        const val OFFER = "webrtc_offer"
        const val ANSWER = "webrtc_answer"
        const val ICE_CANDIDATE = "webrtc_ice"
    }

    private val roomId: String
    private val executor = Executors.newSingleThreadExecutor()
    private var peerConnection: PeerConnection? = null
    private var dataChannel: DataChannel? = null

    // Отслеживание буфера и отправки
    private var sendingStream: java.io.InputStream? = null
    private var totalFileSize: Long = 0L
    private var bytesSent: Long = 0L
    private var onProgress: ((Float) -> Unit)? = null
    private var onComplete: ((Boolean) -> Unit)? = null
    private var isPaused = false
    @Volatile private var transferCompleted = false
    private val cleanedUp = AtomicBoolean(false)

    init {
        val md = MessageDigest.getInstance("SHA-256")
        val hash = md.digest(sharedSecretKey)
        roomId = hash.joinToString("") { "%02x".format(it) }.take(32)
        Log.i(TAG, "WebRTCSignalingClient initialized for room: $roomId")
    }

    /**
     * Предварительно поднять туннель (до отправки файла).
     */
    fun connect() {
        if (dataChannel?.state() == DataChannel.State.OPEN || isWebRtcInitialized) {
            return
        }
        Log.i(TAG, "Preemptively connecting WebRTC tunnel...")
        initWebRTC()
        createOfferAndConnect()
    }

    /**
     * Основной метод: начать P2P передачу файла.
     * Если туннель ещё не поднят — начинает подключение. Если поднят — сразу шлёт.
     */
    fun sendFile(
        inputStream: java.io.InputStream,
        fileName: String,
        fileSize: Long,
        onProgress: (Float) -> Unit,
        onComplete: (Boolean) -> Unit
    ) {
        this.sendingStream = inputStream
        this.totalFileSize = fileSize
        this.bytesSent = 0L
        this.onProgress = onProgress
        this.onComplete = onComplete
        this.transferCompleted = false
        this.isPaused = false
        this.cleanedUp.set(false)

        if (dataChannel?.state() == DataChannel.State.OPEN) {
            // Если туннель уже жив, сразу шлём метаданные
            Log.i(TAG, "Reusing existing WebRTC tunnel for ${fileName}!")
            sendFileMetadata(fileName, fileSize)
        } else {
            // Если нет — инициализируем и ждём (событие onStateChange(OPEN) само вызовет sendFileMetadata)
            this.pendingFileName = fileName
            this.pendingFileSize = fileSize
            initWebRTC()
            createOfferAndConnect()
        }
    }
    
    private var pendingFileName: String? = null
    private var pendingFileSize: Long? = null

    private fun initWebRTC() {
        if (!isWebRtcInitialized) {
            PeerConnectionFactory.initialize(
                PeerConnectionFactory.InitializationOptions
                    .builder(context.applicationContext)
                    .createInitializationOptions()
            )
            isWebRtcInitialized = true
        }

        if (globalPeerConnectionFactory == null) {
            globalPeerConnectionFactory = PeerConnectionFactory.builder()
                .setOptions(PeerConnectionFactory.Options())
                .createPeerConnectionFactory()
        }
    }

    private fun createOfferAndConnect() {
        val iceServers = listOf(
            // Бесплатные публичные STUN серверы Google
            PeerConnection.IceServer.builder("stun:stun.l.google.com:19302").createIceServer(),
            PeerConnection.IceServer.builder("stun:stun1.l.google.com:19302").createIceServer()
        )

        val rtcConfig = PeerConnection.RTCConfiguration(iceServers).apply {
            sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN
            continualGatheringPolicy = PeerConnection.ContinualGatheringPolicy.GATHER_ONCE
        }

        peerConnection = globalPeerConnectionFactory?.createPeerConnection(rtcConfig, object : PeerConnection.Observer {
            override fun onIceCandidate(candidate: IceCandidate) {
                Log.d(TAG, "New ICE candidate: ${candidate.sdp}")
                // We don't send candidates individually anymore. They are bundled in the final SDP.
            }

            override fun onDataChannel(dc: DataChannel) {
                Log.d(TAG, "DataChannel received (unexpected on offerer)")
            }

            override fun onConnectionChange(newState: PeerConnection.PeerConnectionState) {
                Log.i(TAG, "Connection state: $newState")
                if (newState == PeerConnection.PeerConnectionState.CONNECTED) {
                    Log.i(TAG, "P2P tunnel established! Starting file transfer.")
                }
                if (newState == PeerConnection.PeerConnectionState.FAILED ||
                    newState == PeerConnection.PeerConnectionState.DISCONNECTED) {
                    if (!transferCompleted) {
                        transferCompleted = true
                        onComplete?.invoke(false)
                    }
                    cleanup()
                }
            }

            override fun onIceConnectionChange(p0: PeerConnection.IceConnectionState?) {}
            override fun onIceConnectionReceivingChange(p0: Boolean) {}
            override fun onIceGatheringChange(state: PeerConnection.IceGatheringState?) {
                Log.d(TAG, "ICE gathering state: $state")
                if (state == PeerConnection.IceGatheringState.COMPLETE) {
                    val finalSdp = peerConnection?.localDescription?.description ?: return
                    Log.i(TAG, "ICE gathering complete, sending OFFER to Mac...")
                    val offerTime = System.currentTimeMillis()
                    sendSignal(SignalType.OFFER, finalSdp)
                    listenForAnswer(offerTime)
                }
            }
            override fun onSignalingChange(p0: PeerConnection.SignalingState?) {}
            override fun onAddStream(p0: MediaStream?) {}
            override fun onRemoveStream(p0: MediaStream?) {}
            override fun onRenegotiationNeeded() {}
            override fun onAddTrack(p0: RtpReceiver?, p1: Array<out MediaStream>?) {}
            override fun onIceCandidatesRemoved(p0: Array<out IceCandidate>?) {}
        })

        // Создаём DataChannel с гарантированной доставкой
        val dcInit = DataChannel.Init().apply {
            ordered = true      // Порядок чанков гарантирован
            // maxRetransmits = -1 по умолчанию = переотправлять до победного
        }
        dataChannel = peerConnection?.createDataChannel("fileTransfer", dcInit)
        dataChannel?.registerObserver(object : DataChannel.Observer {
            override fun onStateChange() {
                val state = dataChannel?.state()
                Log.i(TAG, "DataChannel state: $state")
                if (state == DataChannel.State.OPEN) {
                    // Канал открыт
                    if (pendingFileName != null && pendingFileSize != null) {
                        Log.i(TAG, "P2P Tunnel OPEN. Sending metadata for pending file...")
                        sendFileMetadata(pendingFileName!!, pendingFileSize!!)
                        pendingFileName = null
                        pendingFileSize = null
                    } else {
                        Log.i(TAG, "P2P Tunnel OPEN and ready for future files.")
                    }
                }
            }

            override fun onMessage(buffer: DataChannel.Buffer) {
                // Ждём ACK от Mac: {"type":"ack"}
                if (!buffer.data.hasRemaining()) return
                if (!buffer.binary) {
                    val bytes = ByteArray(buffer.data.remaining())
                    buffer.data.get(bytes)
                    val text = String(bytes, Charsets.UTF_8)
                    try {
                        val json = org.json.JSONObject(text)
                        if (json.optString("type") == "ack") {
                            Log.i(TAG, "Received ACK from Mac! Starting file transfer...")
                            sendNextChunk()
                        }
                    } catch (e: Exception) {
                        Log.w(TAG, "Unexpected message from Mac: $text")
                    }
                }
            }

            override fun onBufferedAmountChange(previousAmount: Long) {
                val currentAmount = dataChannel?.bufferedAmount() ?: 0L
                if (isPaused && currentAmount < BUFFER_THRESHOLD / 2) {
                    // Буфер освободился — возобновляем отправку
                    isPaused = false
                    Log.d(TAG, "Buffer cleared ($currentAmount bytes), resuming...")
                    sendNextChunk()
                }
            }
        })

        // Создаём OFFER
        peerConnection?.createOffer(object : SdpObserver {
            override fun onCreateSuccess(sdp: SessionDescription) {
                peerConnection?.setLocalDescription(object : SdpObserver {
                    override fun onSetSuccess() {
                        Log.i(TAG, "Local SDP set, waiting for ICE gathering...")
                    }
                    override fun onSetFailure(error: String?) = onComplete?.invoke(false) ?: Unit
                    override fun onCreateSuccess(p0: SessionDescription?) {}
                    override fun onCreateFailure(p0: String?) {}
                }, sdp)
            }
            override fun onCreateFailure(error: String?) {
                Log.e(TAG, "Failed to create offer: $error")
                onComplete?.invoke(false)
            }
            override fun onSetSuccess() {}
            override fun onSetFailure(p0: String?) {}
        }, MediaConstraints())
    }

    /** Отправляем метаданные файла как текстовое JSON-сообщение (первое сообщение в канале) */
    private fun sendFileMetadata(fileName: String, fileSize: Long) {
        val meta = JSONObject().apply {
            put("type", "metadata")
            put("name", fileName)
            put("size", fileSize)
        }.toString()
        val buf = java.nio.ByteBuffer.wrap(meta.toByteArray(Charsets.UTF_8))
        dataChannel?.send(DataChannel.Buffer(buf, false)) // false = текст
    }

    /** Рекурсивно отправляем чанки, следя за буфером */
    private fun sendNextChunk() {
        val stream = sendingStream ?: run { onComplete?.invoke(true); cleanup(); return }
        val buffer = ByteArray(CHUNK_SIZE)
        val bytesRead = stream.read(buffer)

        if (bytesRead == -1) {
            // Файл полностью передан в буфер.
            Log.i(TAG, "File sent to buffer ($bytesSent bytes). Waiting for SCTP buffer to flush...")
            
            executor.execute {
                var amount = dataChannel?.bufferedAmount() ?: 0L
                while (amount > 0L && dataChannel?.state() == DataChannel.State.OPEN) {
                    Thread.sleep(50)
                    amount = dataChannel?.bufferedAmount() ?: 0L
                }
                
                // Отправляем EOF, чтобы Mac знал, что всё доставлено
                Log.i(TAG, "Buffer flushed. Sending EOF signal.")
                val eofJson = org.json.JSONObject().apply {
                    put("type", "eof")
                }.toString()
                val bb = java.nio.ByteBuffer.wrap(eofJson.toByteArray(Charsets.UTF_8))
                dataChannel?.send(DataChannel.Buffer(bb, false)) // false = text
                
                Log.i(TAG, "File transfer flow complete. Keeping tunnel ALIVE for next files.")
                if (!transferCompleted) {
                    transferCompleted = true
                    onComplete?.invoke(true)
                }
                
                // Очищаем только стрим текущего файла, НЕ закрываем DataChannel!
                sendingStream?.close()
                sendingStream = null
            }
            return
        }

        val chunk = if (bytesRead < CHUNK_SIZE) buffer.copyOf(bytesRead) else buffer
        val bb = java.nio.ByteBuffer.wrap(chunk)
        dataChannel?.send(DataChannel.Buffer(bb, true)) // true = binary

        bytesSent += bytesRead
        onProgress?.invoke(bytesSent.toFloat() / totalFileSize.toFloat())

        // Проверяем буфер — если переполнен, ставим на паузу
        val bufferedAmount = dataChannel?.bufferedAmount() ?: 0L
        if (bufferedAmount > BUFFER_THRESHOLD) {
            Log.d(TAG, "Buffer full ($bufferedAmount bytes), pausing...")
            isPaused = true
            return // onBufferedAmountChange возобновит
        }

        // Продолжаем отправку в следующем кадре
        executor.execute { sendNextChunk() }
    }

    /** Слушаем ответ от Mac через Firestore (REST long-poll) */
    private fun listenForAnswer(offerTime: Long) {
        executor.execute {
            try {
                // Пинг раз в секунду первые 15 раз, потом раз в 5 секунд — бесконечно, пока не подключимся
                var attempts = 0
                while (!cleanedUp.get() && (dataChannel?.state() != DataChannel.State.OPEN)) {
                    Thread.sleep(if (attempts < 15) 1000 else 5000)
                    attempts++
                    
                    val answer = fetchSignal(SignalType.ANSWER, offerTime)
                    if (answer != null) {
                        Log.i(TAG, "Received ANSWER from Mac!")
                        val sdp = SessionDescription(SessionDescription.Type.ANSWER, answer)
                        peerConnection?.setRemoteDescription(object : SdpObserver {
                            override fun onSetSuccess() { Log.i(TAG, "Remote SDP set!") }
                            override fun onSetFailure(e: String?) { Log.e(TAG, "setRemoteDescription failed: $e") }
                            override fun onCreateSuccess(p0: SessionDescription?) {}
                            override fun onCreateFailure(p0: String?) {}
                        }, sdp)
                        return@execute
                    }
                }
            } catch (e: Exception) {
                Log.e(TAG, "Error listening for answer", e)
                onComplete?.invoke(false)
            }
        }
    }

    /** Отправка сигнального сообщения через Firestore REST */
    private fun sendSignal(signalType: String, payload: String) {
        executor.execute {
            try {
                val base64 = Base64.encodeToString(payload.toByteArray(Charsets.UTF_8), Base64.NO_WRAP)
                val json = JSONObject().apply {
                    put("fields", JSONObject().apply {
                        put("type", JSONObject().put("stringValue", signalType))
                        put("data", JSONObject().put("stringValue", base64))
                        put("sender", JSONObject().put("stringValue", "android"))
                        put("timestamp", JSONObject().put("integerValue", System.currentTimeMillis().toString()))
                    })
                }
                val baseUrl = "https://firestore.googleapis.com/v1/projects/$projectId/databases/(default)/documents/airpaste_signaling/${roomId}_${signalType}"
                val urlString = if (apiKey.isNotEmpty()) "$baseUrl?key=$apiKey" else baseUrl
                val url = URL(urlString)
                val conn = url.openConnection() as HttpURLConnection
                try {
                    conn.connectTimeout = 10000
                    conn.readTimeout = 10000
                    conn.requestMethod = "PATCH"
                    conn.setRequestProperty("Content-Type", "application/json")
                    conn.doOutput = true
                    OutputStreamWriter(conn.outputStream).use { it.write(json.toString()) }
                    val code = conn.responseCode
                    Log.i(TAG, "Sent signal '$signalType': HTTP $code")
                } finally {
                    conn.disconnect()
                }
            } catch (e: Exception) {
                Log.e(TAG, "Failed to send signal '$signalType'", e)
            }
        }
    }

    /** Чтение сигнального сообщения из Firestore REST */
    private fun fetchSignal(signalType: String, minTimestamp: Long = 0L): String? {
        var conn: HttpURLConnection? = null
        return try {
            val baseUrl = "https://firestore.googleapis.com/v1/projects/$projectId/databases/(default)/documents/airpaste_signaling/${roomId}_${signalType}"
            val urlString = if (apiKey.isNotEmpty()) "$baseUrl?key=$apiKey" else baseUrl
            val url = URL(urlString)
            conn = url.openConnection() as HttpURLConnection
            conn.connectTimeout = 10000
            conn.readTimeout = 10000
            conn.requestMethod = "GET"
            if (conn.responseCode == 200) {
                val body = conn.inputStream.bufferedReader().readText()
                val json = JSONObject(body)
                val fields = json.getJSONObject("fields")
                val base64 = fields.getJSONObject("data").getString("stringValue")
                
                val sender = fields.optJSONObject("sender")?.optString("stringValue")
                val timestampStr = fields.optJSONObject("timestamp")?.optString("integerValue")
                val timestamp = timestampStr?.toLongOrNull() ?: 0L
                
                // Проверяем, что это от Mac, и ответ свежее нашего OFFER'а
                if (sender != "android" && timestamp >= minTimestamp) {
                    String(Base64.decode(base64, Base64.NO_WRAP), Charsets.UTF_8)
                } else null
            } else null
        } catch (e: Exception) {
            null
        } finally {
            conn?.disconnect()
        }
    }

    /** Очистка ресурсов после завершения (idempotent, thread-safe) */
    fun cleanup() {
        if (!cleanedUp.compareAndSet(false, true)) {
            Log.d(TAG, "cleanup() already called, skipping")
            return
        }
        try {
            dataChannel?.dispose()
        } catch (e: Exception) {
            Log.w(TAG, "Error disposing dataChannel", e)
        }
        dataChannel = null

        try {
            peerConnection?.dispose()
        } catch (e: Exception) {
            Log.w(TAG, "Error disposing peerConnection", e)
        }
        peerConnection = null
        
        // DO NOT dispose globalPeerConnectionFactory here, we reuse it!
        
        sendingStream?.close()
        sendingStream = null
        Log.i(TAG, "WebRTC resources cleaned up")
    }
}
