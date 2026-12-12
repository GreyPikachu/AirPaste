package com.example.airpaste

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.BroadcastReceiver
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import androidx.core.app.NotificationCompat
import com.example.airpaste.transport.FileTransferOutcome
import com.example.airpaste.transport.PersistentLanSession
import com.example.airpaste.transport.ResumableOutboxEngine
import com.example.airpaste.transport.TransferPowerGuard
import com.example.airpaste.transport.AirWireCodec
import java.util.UUID
import java.util.concurrent.atomic.AtomicInteger
import java.net.Inet4Address
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.withContext

/**
 * Applies the safe file cascade after one AirWire attempt.
 *
 * Only [FileTransferOutcome.RETRYABLE_NO_TRANSPORT] may start the encrypted
 * legacy/WebRTC fallback, and it may do so at most once. Success and terminal
 * failures complete the caller without any resend to avoid duplicate files.
 */
internal class FileCascadeCoordinator(
    private val tryLegacyFallback: () -> Unit,
    private val complete: (Boolean) -> Unit
) {
    private companion object {
        const val OPEN = 0
        const val TERMINAL_SUCCESS = 1
        const val TERMINAL_FAILURE = 2
        const val FALLBACK_STARTED = 3
    }

    private val state = AtomicInteger(OPEN)

    fun onTransferOutcome(outcome: FileTransferOutcome) {
        when (outcome) {
            FileTransferOutcome.SUCCESS -> {
                if (state.compareAndSet(OPEN, TERMINAL_SUCCESS)) complete(true)
            }
            FileTransferOutcome.TERMINAL_FAILURE -> {
                if (state.compareAndSet(OPEN, TERMINAL_FAILURE)) complete(false)
            }
            FileTransferOutcome.RETRYABLE_NO_TRANSPORT -> {
                if (state.compareAndSet(OPEN, FALLBACK_STARTED)) tryLegacyFallback()
            }
        }
    }
}

class SentinelService : Service() {

    companion object {
        private const val TAG = "SentinelService"
        private const val CHANNEL_ID = "sentinel_channel"
        private const val NOTIFICATION_ID = 1
        private const val BATCH_TARGET_WAIT_MS = 2_500L
        private const val TARGET_POLL_INTERVAL_MS = 100L
        const val ACTION_CANCEL_TRANSFER = "com.example.airpaste.ACTION_CANCEL_TRANSFER"
    }

    private var mediaSentinel: MediaSentinel? = null
    private var nsdHelper: NsdHelper? = null
    private val networkClient = NetworkClient()
    private val imageCompressor = ImageCompressor()
    private val mediaScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private lateinit var cloudRelay: DataRelay
    private var customServerRelay: CustomServerRelay? = null
    private lateinit var cryptoManager: CryptoManager
    private var webRtcClient: WebRTCSignalingClient? = null
    private lateinit var powerGuard: TransferPowerGuard
    private var persistentLanSession: PersistentLanSession? = null
    private var resumableOutboxEngine: ResumableOutboxEngine? = null
    private var clipListener: ClipboardManager.OnPrimaryClipChangedListener? = null
    
    private data class DiscoveredTarget(
        val endpoint: LanEndpoint,
        val serviceName: String?
    )

    private data class WifiNetworkState(
        val active: Boolean,
        val subnet: WifiSubnet?
    )

    private val targetLock = Any()
    @Volatile private var discoveredTarget: DiscoveredTarget? = null
    @Volatile private var directEndpoint: LanEndpoint? = null
    private var lastNotifiedEndpoint: LanEndpoint? = null
    private val endpointChanges = Channel<LanEndpoint>(Channel.CONFLATED)
    
    // MulticastLock needed for mDNS to work on WiFi
    private var multicastLock: WifiManager.MulticastLock? = null
    
    // Network change monitoring
    private var connectivityManager: ConnectivityManager? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private val handler = Handler(Looper.getMainLooper())
    private var nsdRestartRunnable: Runnable? = null
    private var lastDirectClipText: String? = null
    private var lastDirectClipTime = 0L
    
    private val clipboardReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action == ClipboardReaderActivity.ACTION_CLIPBOARD_DATA || intent?.action == ShareActivity.ACTION_SHARE_DATA) {
                val text = intent.getStringExtra(ClipboardReaderActivity.EXTRA_TEXT)
                val uriStr = intent.getStringExtra(ClipboardReaderActivity.EXTRA_URI)
                val uris = intent.getStringArrayListExtra(ShareActivity.EXTRA_URIS)
                
                if (uris != null && uris.isNotEmpty()) {
                    Log.i(TAG, "Received shared uris: ${uris.size}")
                    sendFileBatch(uris.map { android.net.Uri.parse(it) })
                } else if (uriStr != null) {
                    val uri = android.net.Uri.parse(uriStr)
                    Log.i(TAG, "Received clipboard/shared uri: $uri")
                    sendFileOrMedia(uri)
                } else if (text != null) {
                    if (text != lastDirectClipText) {
                        lastDirectClipText = text
                        Log.i(TAG, "Received clipboard/shared text: ${text.take(20)}...")
                        sendText(text)
                    } else {
                        Log.d(TAG, "Ignoring duplicate text from receiver")
                    }
                }
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        Log.i(TAG, "=== SentinelService onCreate() ===")
        cryptoManager = CryptoManager(this)
        networkClient.cryptoManager = cryptoManager
        
        val secretBytes = cryptoManager.getSharedSecretBytes()
        val prefs = getSharedPreferences("airpaste_prefs", Context.MODE_PRIVATE)
        val relayEnabled = prefs.getBoolean("cloud_relay_enabled", false)
        val relayProj = prefs.getString("cloud_relay_project_id", "") ?: ""
        val relayKey = prefs.getString("cloud_relay_api_key", "") ?: ""
        
        if (secretBytes != null && relayEnabled && relayProj.isNotEmpty()) {
            cloudRelay = FirebaseCloudRelay(secretBytes, relayProj, relayKey)
            webRtcClient = WebRTCSignalingClient(secretBytes, this, relayProj, relayKey)
            webRtcClient?.connect()
        } else {
            cloudRelay = CloudRelayStub()
        }

        // Initialize and start Custom Server Relay (TASK-034)
        customServerRelay = CustomServerRelay(this, cryptoManager).also { relay ->
            relay.onAirWireControlFrame = { header, payload ->
                resumableOutboxEngine?.onControlFrameReceived(header, payload)
            }
            relay.start { type, payload ->
                handleRelayedData(type, payload)
            }
        }

        // Initialize AirWire v3 Transport Core (TASK-043)
        powerGuard = TransferPowerGuard(this)
        persistentLanSession = PersistentLanSession(
            scope = CoroutineScope(Dispatchers.IO + SupervisorJob()),
            secretKeyProvider = { cryptoManager.getSharedSecretKey() },
            onControlFrameFromMac = { header, payload ->
                resumableOutboxEngine?.onControlFrameReceived(header, payload)
            }
        )
        mediaScope.launch {
            for (endpoint in endpointChanges) {
                try {
                    persistentLanSession?.onEndpointChanged(endpoint.host, endpoint.port)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    Log.w(TAG, "Failed to apply validated endpoint ${endpoint.host}:${endpoint.port}", e)
                }
            }
        }
        resumableOutboxEngine = ResumableOutboxEngine(
            scope = CoroutineScope(Dispatchers.IO + SupervisorJob()),
            contentResolver = contentResolver,
            secretKeyProvider = { cryptoManager.getSharedSecretKey() },
            sendUrgentViaLan = { frame ->
                val (host, port) = getTargetHostAndPort()
                if (host != null && port != null) {
                    persistentLanSession?.sendFrameOverPersistentLan(host, port, frame) ?: false
                } else false
            },
            sendUrgentViaIrohOrRelay = { frame ->
                val custom = customServerRelay
                if (custom != null && custom.isAvailable) {
                    custom.sendRawBinary(frame)
                } else false
            },
            sendUrgentViaFirestore = { frame ->
                var success = false
                val latch = java.util.concurrent.CountDownLatch(1)
                cloudRelay.send(NetworkClient.TYPE_TEXT, frame) { res ->
                    success = res
                    latch.countDown()
                }
                latch.await(5, java.util.concurrent.TimeUnit.SECONDS)
                success
            },
            streamFileChunkViaLan = { _, frame ->
                powerGuard.touch()
                val (host, port) = getTargetHostAndPort()
                if (host != null && port != null) {
                    persistentLanSession?.sendFrameOverPersistentLan(host, port, frame) ?: false
                } else false
            },
            streamFileChunkViaIrohOrRelay = { _, frame ->
                powerGuard.touch()
                val custom = customServerRelay
                if (custom != null && custom.isAvailable) {
                    custom.sendRawBinary(frame)
                } else false
            }
        )
        createNotificationChannel()
        acquireMulticastLock()
        setupMediaMonitoring()
        registerClipboardReceiver()
        setupDirectClipboardMonitoring()
        loadDirectConnectionInfo()
        setupNsd()
        setupNetworkChangeMonitor()
        Log.i(TAG, "Encryption: ${if (cryptoManager.isKeyAvailable) "ENABLED" else "DISABLED (not paired)"}")
    }

    // ======== MulticastLock — essential for mDNS on WiFi ========

    private fun acquireMulticastLock() {
        try {
            val wifiManager = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            multicastLock = wifiManager.createMulticastLock("AirPaste_mDNS").apply {
                setReferenceCounted(false)
                acquire()
            }
            Log.i(TAG, "MulticastLock acquired — mDNS will work on WiFi")
        } catch (e: Exception) {
            Log.e(TAG, "Failed to acquire MulticastLock", e)
        }
    }

    // ======== Network change detection ========

    private fun setupNetworkChangeMonitor() {
        connectivityManager = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .build()
        
        networkCallback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                Log.i(TAG, ">>> NETWORK AVAILABLE: WiFi connected. Restarting mDNS discovery and Custom Relay...")
                // Clear old discovered target since network changed
                clearDiscoveredTarget()
                customServerRelay?.reconnect()
                // Delay slightly to let the network settle
                scheduleNsdRestart(2000)
            }

            override fun onLost(network: Network) {
                Log.w(TAG, ">>> NETWORK LOST: WiFi disconnected. Clearing discovered target.")
                clearDiscoveredTarget()
                nsdHelper?.stopDiscovery()
            }

            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                // Network capabilities changed (e.g., gained internet)
                if (discoveredTarget == null) {
                    Log.i(TAG, ">>> NETWORK CAPABILITIES CHANGED. Re-trying mDNS discovery...")
                    scheduleNsdRestart(1500)
                }
            }
        }
        
        connectivityManager?.registerNetworkCallback(request, networkCallback!!)
        Log.i(TAG, "Network change monitor registered")
    }

    private fun scheduleNsdRestart(delayMs: Long) {
        nsdRestartRunnable?.let { handler.removeCallbacks(it) }
        val runnable = Runnable {
            nsdRestartRunnable = null
            setupNsd(restartDiscovery = true)
        }
        nsdRestartRunnable = runnable
        handler.postDelayed(runnable, delayMs)
    }

    // ======== Direct connection info from QR code ========

    private fun loadDirectConnectionInfo() {
        val prefs = getSharedPreferences("airpaste_prefs", Context.MODE_PRIVATE)
        val ip = prefs.getString("direct_ip", null)
        val port = prefs.getInt("direct_port", 0)
        directEndpoint = LanEndpoint.of(ip, port)
        directEndpoint?.let {
            Log.i(TAG, "Loaded direct connection info: ${it.host}:${it.port}")
        }
    }

    private var pendingRetryUri: android.net.Uri? = null

    // ======== NSD Discovery ========

    private fun setupNsd(restartDiscovery: Boolean = false) {
        val existing = nsdHelper
        if (existing == null) {
            Log.i(TAG, "=== setupNsd() creating the single discovery owner ===")
            val helper = NsdHelper(
                this,
                onServiceFound = { info -> handleServiceFound(info) },
                onServiceLost = { info -> handleServiceLost(info) }
            )
            nsdHelper = helper
            helper.startDiscovery()
        } else if (restartDiscovery) {
            Log.i(TAG, "=== setupNsd() restarting discovery (serialized) ===")
            existing.restartDiscovery()
        } else {
            // startDiscovery() is a no-op while the same owner is starting/active.
            existing.startDiscovery()
        }
    }

    private fun handleServiceFound(info: NsdServiceInfo) {
        try {
            val endpoint = endpointFromNsdInfo(info) ?: run {
                Log.w(TAG, "Ignoring resolved mDNS service with an invalid endpoint: ${info.serviceName}")
                return
            }
            synchronized(targetLock) {
                discoveredTarget = DiscoveredTarget(endpoint, info.serviceName)
            }
            Log.i(
                TAG,
                "!!! TARGET DISCOVERED via mDNS: ${endpoint.host}:${endpoint.port} " +
                    "(name=${info.serviceName}) !!!"
            )
            publishEndpointChange(endpoint)

            val retryUri = pendingRetryUri
            if (retryUri != null) {
                pendingRetryUri = null
                Log.i(TAG, "Retrying pending file: $retryUri")
                handler.post {
                    android.widget.Toast.makeText(
                        this@SentinelService,
                        "Mac найден, отправка файла...",
                        android.widget.Toast.LENGTH_SHORT
                    ).show()
                    sendFileOrMedia(retryUri)
                }
            }
        } catch (e: Exception) {
            Log.e(TAG, "Exception handling resolved mDNS service", e)
        }
    }

    private fun handleServiceLost(info: NsdServiceInfo) {
        val lostEndpoint = endpointFromNsdInfo(info)
        var cleared = false
        synchronized(targetLock) {
            val current = discoveredTarget
            if (current != null && NsdTargetOwnership.lostServiceMatchesActive(
                    activeServiceName = current.serviceName,
                    activeEndpoint = current.endpoint,
                    lostServiceName = info.serviceName,
                    lostEndpoint = lostEndpoint
                )
            ) {
                discoveredTarget = null
                lastNotifiedEndpoint = null
                cleared = true
            }
        }
        if (cleared) {
            Log.w(TAG, "TARGET LOST via mDNS: ${info.serviceName}. Clearing discovered target.")
        } else {
            Log.i(TAG, "Ignoring late service-lost for '${info.serviceName}'; a newer target is active.")
        }
    }

    private fun endpointFromNsdInfo(info: NsdServiceInfo): LanEndpoint? =
        LanEndpoint.of(info.host?.hostAddress, info.port)

    private fun clearDiscoveredTarget() {
        synchronized(targetLock) {
            discoveredTarget = null
            lastNotifiedEndpoint = null
        }
    }

    private fun publishEndpointChange(endpoint: LanEndpoint) {
        val changed = synchronized(targetLock) {
            if (lastNotifiedEndpoint == endpoint) {
                false
            } else {
                lastNotifiedEndpoint = endpoint
                true
            }
        }
        if (changed) {
            val result = endpointChanges.trySend(endpoint)
            if (result.isFailure) {
                Log.w(TAG, "Failed to queue validated endpoint ${endpoint.host}:${endpoint.port}")
            }
        }
    }

    private fun currentWifiState(): WifiNetworkState {
        return try {
            val cm = connectivityManager
                ?: getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            val network = cm?.activeNetwork ?: return WifiNetworkState(false, null)
            val caps = cm.getNetworkCapabilities(network) ?: return WifiNetworkState(false, null)
            if (!caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                return WifiNetworkState(false, null)
            }

            val localIpv4 = cm.getLinkProperties(network)?.linkAddresses?.firstOrNull {
                it.address is Inet4Address && !it.address.isLoopbackAddress
            }
            val subnet = localIpv4?.let {
                val address = it.address.hostAddress
                if (address.isNullOrBlank()) null else WifiSubnet(address, it.prefixLength)
            }
            WifiNetworkState(true, subnet)
        } catch (e: Exception) {
            Log.w(TAG, "Failed to inspect active Wi-Fi subnet", e)
            WifiNetworkState(false, null)
        }
    }

    private fun getSelectedLanEndpoint(): LanEndpoint? {
        synchronized(targetLock) {
            val discovered = discoveredTarget?.endpoint?.takeIf { it.isValid() }
            if (discovered != null) {
                publishEndpointChange(discovered)
                return discovered
            }
        }

        val wifi = currentWifiState()

        // Re-check under the ownership lock before publishing a direct-IP
        // fallback so a fresher mDNS target can never be overwritten by a
        // stale selection computed a moment earlier.
        synchronized(targetLock) {
            val discovered = discoveredTarget?.endpoint?.takeIf { it.isValid() }
            val endpoint = discovered ?: LanTargetSelectionPolicy.select(
                discovered = null,
                direct = directEndpoint,
                wifiActive = wifi.active,
                wifiSubnet = wifi.subnet
            ).endpoint
            if (endpoint == null) {
                lastNotifiedEndpoint = null
                return null
            }
            publishEndpointChange(endpoint)
            return endpoint
        }
    }

    private suspend fun awaitResolvedLanTargetOnce(
        timeoutMs: Long = BATCH_TARGET_WAIT_MS
    ): LanEndpoint? {
        getSelectedLanEndpoint()?.let { return it }
        return withTimeoutOrNull(timeoutMs) {
            var endpoint = getSelectedLanEndpoint()
            while (endpoint == null) {
                delay(TARGET_POLL_INTERVAL_MS)
                endpoint = getSelectedLanEndpoint()
            }
            endpoint
        }
    }

    // ======== Send data ========

    private fun getTargetHostAndPort(): Pair<String?, Int?> {
        val endpoint = getSelectedLanEndpoint() ?: return Pair(null, null)
        return Pair(endpoint.host, endpoint.port)
    }

    private fun sendText(text: String, overrideHost: String? = null, overridePort: Int? = null) {
        val masterKey = cryptoManager.getSharedSecretBytes()
        val engine = resumableOutboxEngine
        if (masterKey != null && engine != null) {
            try {
                val transferId = UUID.randomUUID()
                val sessionKey = AirWireCodec.deriveSessionKey(masterKey, transferId)
                val payload = text.toByteArray(Charsets.UTF_8)
                val frame = AirWireCodec.encodeFrame(
                    sessionKey = sessionKey,
                    frameType = AirWireCodec.TYPE_CLIPBOARD_TEXT,
                    transferId = transferId,
                    byteOffset = 0L,
                    payload = payload,
                    flags = AirWireCodec.FLAG_URGENT
                )
                Log.i(TAG, "Enqueuing urgent text frame via AirWire v3 (transferId=$transferId, ${payload.size}B)")
                engine.enqueueUrgentFrame(frame) { success ->
                    if (!success) {
                        Log.w(TAG, "AirWire v3 urgent delivery failed, trying legacy dispatch...")
                        dispatchTextFallback(payload)
                    } else {
                        Log.i(TAG, "AirWire v3 urgent text delivered successfully!")
                    }
                }
                return
            } catch (e: Exception) {
                Log.e(TAG, "Failed to encode/enqueue AirWire v3 urgent text frame", e)
            }
        }

        val (host, port) = if (!overrideHost.isNullOrEmpty() && (overridePort ?: 0) > 0) {
            Pair(overrideHost, overridePort)
        } else {
            getTargetHostAndPort()
        }
        Log.i(TAG, "sendText() legacy fallback called. host=$host port=$port textLen=${text.length}")
        val dataBytes = text.toByteArray()
        if (host != null && port != null) {
            Log.i(TAG, "Sending text to $host:$port (${dataBytes.size} bytes)")
            networkClient.sendData(host, port, NetworkClient.TYPE_TEXT, dataBytes) { success ->
                if (!success) {
                    Log.w(TAG, "Direct sendText failed to $host:$port. Dispatching fallback...")
                    dispatchTextFallback(dataBytes)
                }
            }
        } else {
            Log.w(TAG, "No direct target for sendText. Dispatching fallback...")
            dispatchTextFallback(dataBytes)
        }
    }

    private fun dispatchTextFallback(dataBytes: ByteArray) {
        val custom = customServerRelay
        if (custom != null && custom.isAvailable) {
            Log.i(TAG, "Sending text via Custom Server Relay...")
            custom.send(NetworkClient.TYPE_TEXT, dataBytes) { relaySuccess ->
                if (relaySuccess) {
                    Log.i(TAG, "Text sent via Custom Server Relay")
                } else if (cloudRelay.isAvailable) {
                    Log.w(TAG, "Custom Relay failed, falling back to Firebase Cloud Relay...")
                    cloudRelay.send(NetworkClient.TYPE_TEXT, dataBytes) { fbSuccess ->
                        if (fbSuccess) Log.i(TAG, "Text sent via Firebase Cloud Relay")
                        else Log.e(TAG, "Firebase Cloud Relay failed to send text")
                    }
                }
            }
        } else if (cloudRelay.isAvailable) {
            Log.i(TAG, "No Custom Relay available, using Firebase Cloud Relay for text")
            cloudRelay.send(NetworkClient.TYPE_TEXT, dataBytes) { success ->
                if (success) Log.i(TAG, "Text sent via Firebase Cloud Relay")
                else Log.e(TAG, "Firebase Cloud Relay failed to send text")
            }
        } else {
            Log.w(TAG, "Cannot send text: No receiver discovered, Custom Relay and Cloud Relay unavailable")
        }
    }

    private fun sendFileBatch(uris: List<android.net.Uri>) {
        if (uris.isEmpty()) return
        val totalFiles = uris.size
        handler.post {
            android.widget.Toast.makeText(
                this,
                "Начало отправки $totalFiles файлов...",
                android.widget.Toast.LENGTH_SHORT
            ).show()
        }

        mediaScope.launch {
            // One bounded wait for the whole batch. Individual chunks never poll.
            val target = awaitResolvedLanTargetOnce()
            if (target != null) {
                Log.i(TAG, "Batch target ready: ${target.host}:${target.port}")
            } else {
                Log.w(TAG, "Batch target wait expired; relay/fallback channels will be used")
            }

            val completed = AtomicInteger(0)
            val successes = AtomicInteger(0)
            for (uri in uris) {
                sendFileOrMedia(
                    uri = uri,
                    onComplete = { success ->
                        if (success) successes.incrementAndGet()
                        if (completed.incrementAndGet() == totalFiles) {
                            val successCount = successes.get()
                            val failCount = totalFiles - successCount
                            handler.post {
                                val msg = if (failCount == 0) {
                                    "Успешно отправлено $totalFiles файлов"
                                } else {
                                    "Отправлено $successCount из $totalFiles. Ошибок: $failCount"
                                }
                                android.widget.Toast.makeText(
                                    this@SentinelService,
                                    msg,
                                    android.widget.Toast.LENGTH_LONG
                                ).show()
                                Log.i(TAG, "Batch transfer finished. $msg")
                            }
                        }
                    },
                    waitForTarget = false
                )
            }
        }
    }

    private fun sendFileOrMedia(
        uri: android.net.Uri,
        onComplete: ((Boolean) -> Unit)? = null,
        waitForTarget: Boolean = true
    ) {
        if (waitForTarget) {
            mediaScope.launch {
                val target = awaitResolvedLanTargetOnce()
                if (target == null) {
                    Log.w(TAG, "No validated LAN target before sending $uri; using fallback channels")
                }
                sendFileOrMedia(uri, onComplete, waitForTarget = false)
            }
            return
        }
        try {
            contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
        } catch (e: SecurityException) {
            Log.d(TAG, "Persistable permission not grantable for $uri: ${e.message}")
        } catch (e: Exception) {
            Log.d(TAG, "Exception taking persistable permission for $uri: ${e.message}")
        }
        val mimeType = getMimeType(uri)
        Log.i(TAG, "sendFileOrMedia: uri=$uri, mimeType=$mimeType")
        if (mimeType?.startsWith("image/") == true) {
            mediaScope.launch {
                sendMedia(uri, isScreenshot = false, onComplete = onComplete)
            }
        } else {
            sendFile(uri, onComplete = onComplete)
        }
    }

    private fun getMimeType(uri: android.net.Uri): String? {
        return if (uri.scheme == android.content.ContentResolver.SCHEME_CONTENT) {
            contentResolver.getType(uri)
        } else {
            android.webkit.MimeTypeMap.getFileExtensionFromUrl(uri.toString())?.let {
                android.webkit.MimeTypeMap.getSingleton().getMimeTypeFromExtension(it.lowercase())
            }
        }
    }

    private fun getFileInfo(uri: android.net.Uri): Pair<String, Long> {
        var name = "file"
        var size = 0L
        try {
            if (uri.scheme == "file") {
                val file = java.io.File(uri.path ?: "")
                name = file.name
                size = file.length()
            } else {
                try {
                    contentResolver.query(uri, null, null, null, null)?.use { cursor ->
                        if (cursor.moveToFirst()) {
                            val nameIndex = cursor.getColumnIndex(android.provider.OpenableColumns.DISPLAY_NAME)
                            val sizeIndex = cursor.getColumnIndex(android.provider.OpenableColumns.SIZE)
                            if (nameIndex != -1) name = cursor.getString(nameIndex) ?: "file"
                            if (sizeIndex != -1) size = cursor.getLong(sizeIndex)
                        }
                    }
                } catch (e: Exception) {
                    Log.w(TAG, "ContentResolver.query failed for uri=$uri: ${e.message}")
                }

                if (size <= 0) {
                    try {
                        contentResolver.openFileDescriptor(uri, "r")?.use { pfd ->
                            val statSize = pfd.statSize
                            if (statSize > 0) size = statSize
                        }
                    } catch (e: Exception) {
                        Log.e(TAG, "Failed to get statSize for uri=$uri", e)
                    }
                }
            }
        } catch (e: Exception) {
            Log.e(TAG, "Failed to get file info", e)
        }

        // Deduce extension if missing
        if (!name.contains(".")) {
            val mime = getMimeType(uri)
            if (!mime.isNullOrEmpty()) {
                val ext = android.webkit.MimeTypeMap.getSingleton().getExtensionFromMimeType(mime)
                if (!ext.isNullOrEmpty()) {
                    name = "$name.$ext"
                }
            }
        }

        return Pair(name, size)
    }

    private fun sendFile(uri: android.net.Uri, onComplete: ((Boolean) -> Unit)? = null) {
        val (name, size) = getFileInfo(uri)
        val engine = resumableOutboxEngine
        if (engine != null && size > 0) {
            Log.i(TAG, "AirWire v3 Zero-Copy streaming file: $name ($size bytes) from $uri")
            updateProgressNotification(0, name)
            val cascade = FileCascadeCoordinator(
                tryLegacyFallback = {
                    Log.w(
                        TAG,
                        "AirWire v3 sent no frame for $name (no target/transport); " +
                            "trying encrypted legacy fallback once"
                    )
                    sendEncryptedLegacyFile(uri, name, size) { success ->
                        onComplete?.invoke(success)
                    }
                },
                complete = { success ->
                    if (success) {
                        Log.i(TAG, "AirWire v3 file transfer completed: $name")
                    } else {
                        // A frame (or ACK_FINAL failure) may already have reached the
                        // receiver. Never resend the same file through another
                        // transport: doing so can duplicate a committed file.
                        Log.e(
                            TAG,
                            "AirWire v3 file transfer failed after frames were sent for $name; " +
                                "not resending"
                        )
                    }
                    onComplete?.invoke(success)
                }
            )
            engine.enqueueFileTransfer(
                sourceUri = uri,
                fileName = name,
                totalSize = size,
                onProgress = { progress ->
                    updateProgressNotification(progress, name)
                },
                onComplete = { outcome ->
                    restoreDefaultNotification()
                    cascade.onTransferOutcome(outcome)
                }
            )
            return
        }
        sendEncryptedLegacyFile(uri, name, size, onComplete)
    }

    private fun sendEncryptedLegacyFile(uri: android.net.Uri, name: String, size: Long, onComplete: ((Boolean) -> Unit)? = null) {
        val cachedFile = copyUriToCache(uri, name)
        if (cachedFile == null) {
            Log.e(TAG, "Failed to cache file, cannot send")
            handler.post {
                android.widget.Toast.makeText(this, "Не удалось прочитать файл", android.widget.Toast.LENGTH_LONG).show()
            }
            onComplete?.invoke(false)
            return
        }
        val finalSize = if (size > 0) size else cachedFile.length()

        val (host, port) = getTargetHostAndPort()
        if (host != null && port != null) {
            try {
                val inputStream = cachedFile.inputStream()
                networkClient.sendFileStream(host, port, name, finalSize, inputStream, onProgress = { progress ->
                    updateProgressNotification(progress, name)
                }) { success ->
                    restoreDefaultNotification()
                    if (!success) {
                        Log.e(TAG, "Encrypted local file send failed for $name")
                        cachedFile.delete()
                        onComplete?.invoke(false)
                    } else {
                        cachedFile.delete() // Очищаем кэш после успешной отправки
                        onComplete?.invoke(true)
                    }
                }
            } catch (e: Exception) {
                Log.e(TAG, "Failed to open cached file stream", e)
                restoreDefaultNotification()
                onComplete?.invoke(false)
            }
        } else {
            // Mac не найден в локальной сети — сразу пробуем WebRTC P2P
            Log.w(TAG, "No local receiver found, trying WebRTC P2P...")
            handler.post {
                android.widget.Toast.makeText(this, "Mac не в локальной сети, устанавливаю P2P туннель...", android.widget.Toast.LENGTH_SHORT).show()
            }
            sendFileViaWebRTC(cachedFile, name, finalSize, onComplete)
        }
    }

    /**
     * Копирует файл из Uri в кэш приложения, пока Uri-разрешение активно.
     * Возвращает null если не удалось прочитать файл.
     */
    private fun copyUriToCache(uri: android.net.Uri, name: String): java.io.File? {
        return try {
            val cacheDir = java.io.File(cacheDir, "webrtc_queue").also { it.mkdirs() }
            val uniquePrefix = java.util.UUID.randomUUID().toString().substring(0, 8)
            val dest = java.io.File(cacheDir, "${uniquePrefix}_${name.replace("/", "_")}")
            contentResolver.openInputStream(uri)?.use { input ->
                dest.outputStream().use { output -> input.copyTo(output) }
            }
            Log.i(TAG, "Cached file for transfer: ${dest.path} (${dest.length()} bytes)")
            dest
        } catch (e: Exception) {
            Log.e(TAG, "Failed to copy uri to cache: $uri", e)
            null
        }
    }

    /**
     * Этап 5: Отправка файла через WebRTC P2P туннель как фоллбэк.
     * Принимает уже скопированный File из кэша — разрешения не нужны.
     */
    private fun sendFileViaWebRTC(cachedFile: java.io.File, name: String, size: Long, onComplete: ((Boolean) -> Unit)? = null) {
        val secretBytes = cryptoManager.getSharedSecretBytes()
        if (secretBytes == null) {
            Log.e(TAG, "WebRTC P2P failed: no pairing key available")
            handler.post {
                android.widget.Toast.makeText(this, "P2P недоступен: устройства не сопряжены", android.widget.Toast.LENGTH_LONG).show()
            }
            cachedFile.delete()
            onComplete?.invoke(false)
            return
        }

        if (webRtcClient == null) {
            val prefs = getSharedPreferences("airpaste_prefs", Context.MODE_PRIVATE)
            val relayProj = prefs.getString("cloud_relay_project_id", "") ?: ""
            val relayKey = prefs.getString("cloud_relay_api_key", "") ?: ""
            if (relayProj.isNotEmpty()) {
                webRtcClient = WebRTCSignalingClient(secretBytes, this, relayProj, relayKey)
                webRtcClient?.connect()
            }
        }

        webRtcClient?.sendFile(
            inputStream = cachedFile.inputStream(),
            fileName = name,
            fileSize = size,
            onProgress = { progress ->
                handler.post { updateProgressNotification((progress * 100).toInt(), name) }
            },
            onComplete = { success ->
                handler.post {
                    restoreDefaultNotification()
                    cachedFile.delete() // Очищаем кэш
                    if (success) {
                        Log.i(TAG, "File sent successfully via WebRTC P2P!")
                        android.widget.Toast.makeText(this@SentinelService, "Файл отправлен через P2P туннель ✓", android.widget.Toast.LENGTH_SHORT).show()
                    } else {
                        Log.e(TAG, "WebRTC P2P transfer failed")
                        android.widget.Toast.makeText(this@SentinelService, "Файл не отправлен: P2P туннель не удалось установить", android.widget.Toast.LENGTH_LONG).show()
                    }
                    onComplete?.invoke(success)
                }
            }
        ) ?: run {
            onComplete?.invoke(false)
        }
    }

    private suspend fun sendMedia(uri: android.net.Uri, isScreenshot: Boolean, onComplete: ((Boolean) -> Unit)? = null) {
        val (host, port) = getTargetHostAndPort()
        val type = if (isScreenshot) NetworkClient.TYPE_SCREENSHOT else NetworkClient.TYPE_IMAGE
        val isLossless = customServerRelay?.isLosslessMediaEnabled
            ?: getSharedPreferences(CustomServerRelay.PREFS_NAME, Context.MODE_PRIVATE)
                .getBoolean(CustomServerRelay.KEY_LOSSLESS_MEDIA_ENABLED, false)

        val hasLocal = host != null && port != null
        val custom = customServerRelay
        val hasCustom = custom != null && custom.isAvailable

        if (isLossless && (hasLocal || hasCustom)) {
            Log.i(TAG, "Lossless photo mode active. Loading uncompressed media from $uri")
            val rawBytes = try {
                imageCompressor.readBytesAsync(contentResolver, uri)
            } catch (e: Exception) {
                Log.e(TAG, "Failed to read raw media bytes for lossless transfer", e)
                null
            }

            if (rawBytes != null && rawBytes.size <= 50 * 1024 * 1024) {
                Log.i(TAG, "Raw media loaded: ${rawBytes.size / 1024}KB (uncompressed)")
                if (hasLocal) {
                    networkClient.sendData(host!!, port!!, type, rawBytes) { success ->
                        if (!success) {
                            Log.w(TAG, "Local TCP send failed for lossless media, falling back to relay...")
                            dispatchMediaFallback(type, rawBytes, uri, onComplete)
                        } else {
                            onComplete?.invoke(success)
                        }
                    }
                } else {
                    dispatchMediaFallback(type, rawBytes, uri, onComplete)
                }
                return
            } else if (rawBytes != null) {
                Log.w(TAG, "Raw media exceeds 50MB limit (${rawBytes.size} bytes). Falling back to compression.")
            }
        }

        // Standard path: WebP compression
        val compressed = imageCompressor.compressAsync(contentResolver, uri)
        if (compressed != null) {
            val masterKey = cryptoManager.getSharedSecretBytes()
            val engine = resumableOutboxEngine
            if (masterKey != null && engine != null && compressed.bytes.size <= AirWireCodec.MAX_CHUNK_SIZE) {
                try {
                    val transferId = UUID.randomUUID()
                    val sessionKey = AirWireCodec.deriveSessionKey(masterKey, transferId)
                    val frameType = if (isScreenshot) AirWireCodec.TYPE_MEDIA_SCREENSHOT else AirWireCodec.TYPE_MEDIA_IMAGE
                    val frame = AirWireCodec.encodeFrame(
                        sessionKey = sessionKey,
                        frameType = frameType,
                        transferId = transferId,
                        byteOffset = 0L,
                        payload = compressed.bytes,
                        flags = AirWireCodec.FLAG_URGENT
                    )
                    Log.i(TAG, "Sending compressed image via AirWire v3 urgent queue (${compressed.compressedSize / 1024}KB, transferId=$transferId)")
                    engine.enqueueUrgentFrame(frame) { success ->
                        if (success) {
                            Log.i(TAG, "AirWire v3 urgent image delivered successfully")
                            onComplete?.invoke(true)
                        } else {
                            Log.w(TAG, "AirWire v3 urgent media send failed. Falling back to legacy dispatch...")
                            dispatchMediaFallback(type, compressed.bytes, uri, onComplete)
                        }
                    }
                    return
                } catch (e: Exception) {
                    Log.e(TAG, "Failed to encode AirWire v3 media frame", e)
                }
            }

            if (hasLocal) {
                Log.i(TAG, "Sending compressed image: ${compressed.compressedSize / 1024}KB " +
                        "(${compressed.width}x${compressed.height}), " +
                        "compressed in ${compressed.compressionTimeMs}ms")
                networkClient.sendData(host!!, port!!, type, compressed.bytes) { success ->
                    if (!success) {
                        dispatchMediaFallback(type, compressed.bytes, uri, onComplete)
                    } else {
                        onComplete?.invoke(success)
                    }
                }
            } else {
                dispatchMediaFallback(type, compressed.bytes, uri, onComplete)
            }
        } else {
            if (hasLocal) {
                // Fallback: send raw stream
                Log.w(TAG, "Compression failed, falling back to raw stream for: $uri")
                try {
                    val inputStream = withContext(Dispatchers.IO) {
                        contentResolver.openInputStream(uri)
                    }
                    if (inputStream != null) {
                        val size = withContext(Dispatchers.IO) { inputStream.available().toLong() }
                        networkClient.sendStream(host!!, port!!, type, size, inputStream) {
                            onComplete?.invoke(it)
                        }
                    } else {
                        onComplete?.invoke(false)
                    }
                } catch (e: Exception) {
                    Log.e(TAG, "Failed to open media stream (fallback)", e)
                    onComplete?.invoke(false)
                }
            } else {
                Log.e(TAG, "Cannot send raw stream over Cloud/Relay without compression")
                onComplete?.invoke(false)
            }
        }
    }

    private fun dispatchMediaFallback(
        type: Byte,
        bytes: ByteArray,
        uri: android.net.Uri? = null,
        onComplete: ((Boolean) -> Unit)? = null
    ) {
        val custom = customServerRelay
        if (custom != null && custom.isAvailable) {
            Log.i(TAG, "Sending media via Custom Server Relay (${bytes.size / 1024}KB)...")
            custom.send(type, bytes) { relaySuccess ->
                if (relaySuccess) {
                    Log.i(TAG, "Media sent via Custom Server Relay")
                    onComplete?.invoke(true)
                } else if (cloudRelay.isAvailable) {
                    Log.w(TAG, "Custom Relay failed, falling back to Firebase Cloud Relay...")
                    sendFirebaseWithSafetyCompression(type, bytes, uri, onComplete)
                } else {
                    onComplete?.invoke(false)
                }
            }
        } else if (cloudRelay.isAvailable) {
            Log.i(TAG, "No Custom Relay available, using Firebase Cloud Relay for media")
            sendFirebaseWithSafetyCompression(type, bytes, uri, onComplete)
        } else {
            Log.w(TAG, "No local receiver, Custom Relay, or Cloud Relay available for media")
            onComplete?.invoke(false)
        }
    }

    private fun sendFirebaseWithSafetyCompression(
        type: Byte,
        bytes: ByteArray,
        uri: android.net.Uri?,
        onComplete: ((Boolean) -> Unit)?
    ) {
        mediaScope.launch {
            val payloadToSend = if (bytes.size > 900_000 && uri != null) {
                Log.i(TAG, "Payload size (${bytes.size} bytes) exceeds Cloud Relay 1MB limit. Compressing to WebP for fallback...")
                imageCompressor.compressAsync(contentResolver, uri)?.bytes
            } else {
                bytes
            }

            if (payloadToSend != null && payloadToSend.size <= 1_000_000) {
                cloudRelay.send(type, payloadToSend) { fbSuccess ->
                    if (fbSuccess) Log.i(TAG, "Media sent via Firebase Cloud Relay")
                    else Log.e(TAG, "Firebase Cloud Relay failed to send media")
                    onComplete?.invoke(fbSuccess)
                }
            } else {
                Log.e(TAG, "Media payload too large for Cloud Relay (>1MB) and compression failed")
                onComplete?.invoke(false)
            }
        }
    }

    // ======== Monitoring setup ========

    private fun setupMediaMonitoring() {
        mediaSentinel = MediaSentinel(this, Dispatchers.IO) { uri, isScreenshot ->
            Log.d(TAG, "New media to sync: $uri, isScreenshot=$isScreenshot")
            mediaScope.launch {
                sendMedia(uri, isScreenshot)
            }
        }
        mediaSentinel?.start()
    }

    private fun setupDirectClipboardMonitoring() {
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return
        clipListener = ClipboardManager.OnPrimaryClipChangedListener {
            val now = System.currentTimeMillis()
            if (now - lastDirectClipTime < 350L) {
                return@OnPrimaryClipChangedListener
            }
            lastDirectClipTime = now
            Log.i(TAG, ">>> Primary clip changed listener triggered in SentinelService! Triggering ClipboardSentinel reader... <<<")
            launchClipboardReader()
        }
        cm.addPrimaryClipChangedListener(clipListener)
        Log.i(TAG, "SentinelService clipListener registered successfully")
    }

    private fun launchClipboardReader() {
        try {
            val intent = Intent(ClipboardSentinel.ACTION_TRIGGER_READER).apply {
                `package` = packageName
            }
            sendBroadcast(intent)
            Log.i(TAG, "ACTION_TRIGGER_READER broadcast dispatched from SentinelService to ClipboardSentinel")
        } catch (e: Exception) {
            Log.e(TAG, "Failed to dispatch ACTION_TRIGGER_READER from SentinelService", e)
        }
    }

    private fun registerClipboardReceiver() {
        val filter = IntentFilter().apply {
            addAction(ClipboardReaderActivity.ACTION_CLIPBOARD_DATA)
            addAction(ShareActivity.ACTION_SHARE_DATA)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(clipboardReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(clipboardReceiver, filter)
        }
    }

    // ======== Service lifecycle ========

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        Log.i(TAG, "=== onStartCommand() called. intent=$intent flags=$flags startId=$startId ===")
        
        // Reload crypto key and cloud relay settings in case it was updated via QR pairing
        cryptoManager.reloadKey()
        val secretBytes = cryptoManager.getSharedSecretBytes()
        val prefs = getSharedPreferences("airpaste_prefs", Context.MODE_PRIVATE)
        val relayEnabled = prefs.getBoolean("cloud_relay_enabled", false)
        val relayProj = prefs.getString("cloud_relay_project_id", "") ?: ""
        val relayKey = prefs.getString("cloud_relay_api_key", "") ?: ""

        cloudRelay = if (secretBytes != null && relayEnabled && relayProj.isNotEmpty()) {
            FirebaseCloudRelay(secretBytes, relayProj, relayKey)
        } else {
            CloudRelayStub()
        }
        
        if (intent?.action == ACTION_CANCEL_TRANSFER) {
            Log.i(TAG, "Cancel transfer requested")
            networkClient.cancelTransfer()
            restoreDefaultNotification()
            return START_STICKY
        }
        
        loadDirectConnectionInfo()

        // Ensure the single discovery owner is running before any transfer wait starts.
        if (discoveredTarget == null) {
            setupNsd()
        }
        
        if (intent?.action == "ACTION_PAIRING_SCANNED") {
            Log.i(TAG, "Pairing scanned, updating direct connection info and clearing mDNS cache")
            val explicitIp = intent.getStringExtra("ip")
            val explicitPort = intent.getIntExtra("port", 0)
            val explicitRelayUrl = intent.getStringExtra("custom_relay_url")
            if (!explicitIp.isNullOrEmpty() && explicitPort > 0) {
                directEndpoint = LanEndpoint.of(explicitIp, explicitPort)
                Log.i(TAG, "Direct connection info updated from pairing intent: $explicitIp:$explicitPort")
            }
            if (!explicitRelayUrl.isNullOrEmpty()) {
                Log.i(TAG, "Custom relay URL configured from pairing intent: $explicitRelayUrl")
            }
            clearDiscoveredTarget()
            
            // Перезапуск WebRTC клиента с новым ключом для P2P
            val newSecretBytes = cryptoManager.getSharedSecretBytes()
            if (newSecretBytes != null && relayEnabled && relayProj.isNotEmpty()) {
                webRtcClient?.cleanup()
                webRtcClient = WebRTCSignalingClient(newSecretBytes, this, relayProj, relayKey)
                webRtcClient?.connect()
                Log.i(TAG, "WebRTC client restarted with new key after pairing")
            }
            customServerRelay?.reconnect(force = true)
        }
        
        if (intent?.action == "ACTION_RECONNECT_RELAY") {
            Log.i(TAG, "ACTION_RECONNECT_RELAY received: reloading prefs and reconnecting CustomServerRelay...")
            customServerRelay?.reconnect(force = true)
        }
        
        if (intent?.action == "ACTION_SEND_TEXT") {
            val text = intent.getStringExtra("text")
            val explicitIp = intent.getStringExtra("ip")
            val explicitPort = intent.getIntExtra("port", 0)
            if (text != null) {
                if (!explicitIp.isNullOrEmpty() && explicitPort > 0) {
                    sendText(text, explicitIp, explicitPort)
                } else {
                    sendText(text)
                }
            }
        } else if (intent?.action == ShareActivity.ACTION_SHARE_DATA) {
            val text = intent.getStringExtra(ShareActivity.EXTRA_TEXT)
            val uris = intent.getStringArrayListExtra(ShareActivity.EXTRA_URIS)
            if (uris != null && uris.isNotEmpty()) {
                Log.i(TAG, "Received shared uris in onStartCommand: ${uris.size}")
                sendFileBatch(uris.map { android.net.Uri.parse(it) })
            } else if (text != null) {
                Log.i(TAG, "Received shared text in onStartCommand")
                sendText(text)
            }
        }
        
        val notification = createNotification()
        
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIFICATION_ID, 
                notification, 
                ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }

        return START_STICKY
    }

    private fun createNotification(): Notification {
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("AirPaste Active")
            .setContentText("Sentinel is monitoring clipboard and media.")
            .setSmallIcon(android.R.drawable.ic_menu_share)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setOngoing(true)
            .build()
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val serviceChannel = NotificationChannel(
                CHANNEL_ID,
                "Sentinel Service Channel",
                NotificationManager.IMPORTANCE_HIGH
            ).apply {
                description = "Monitoring clipboard and media for AirPaste"
            }
            val manager = getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(serviceChannel)
        }
    }

    private fun updateProgressNotification(progress: Int, fileName: String) {
        val cancelIntent = Intent(this, SentinelService::class.java).apply {
            action = ACTION_CANCEL_TRANSFER
        }
        val cancelPendingIntent = android.app.PendingIntent.getService(
            this, 0, cancelIntent, android.app.PendingIntent.FLAG_UPDATE_CURRENT or android.app.PendingIntent.FLAG_IMMUTABLE
        )

        val notification = NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("Sending: $fileName")
            .setContentText("$progress%")
            .setSmallIcon(android.R.drawable.ic_menu_share)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setOngoing(true)
            .setProgress(100, progress, false)
            .addAction(android.R.drawable.ic_menu_close_clear_cancel, "Отменить", cancelPendingIntent)
            .build()
            
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        manager.notify(NOTIFICATION_ID, notification)
    }

    private fun restoreDefaultNotification() {
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        manager.notify(NOTIFICATION_ID, createNotification())
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        super.onTimeout(startId, fgsType)
        Log.w(TAG, "Foreground service timeout reached for type: $fgsType. Performing graceful stop.")
        try {
            resumableOutboxEngine?.pauseAllActiveTransfers()
            powerGuard.releaseAllLocks()
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf(startId)
        } catch (e: Exception) {
            Log.e(TAG, "Failed to stop foreground service gracefully on timeout", e)
            stopSelf()
        }
    }

    override fun onBind(intent: Intent?): IBinder? {
        return null
    }

    override fun onDestroy() {
        Log.d(TAG, "Service stopping...")
        mediaSentinel?.stop()
        mediaScope.cancel()
        nsdHelper?.stopDiscovery()
        handler.removeCallbacksAndMessages(null)

        clipListener?.let { listener ->
            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
            cm?.removePrimaryClipChangedListener(listener)
        }
        clipListener = null
        persistentLanSession?.close()
        resumableOutboxEngine?.shutdown()
        powerGuard.releaseAllLocks()
        
        // Release multicast lock
        multicastLock?.let {
            if (it.isHeld) {
                it.release()
                Log.i(TAG, "MulticastLock released")
            }
        }
        
        // Unregister network callback
        networkCallback?.let {
            try {
                connectivityManager?.unregisterNetworkCallback(it)
            } catch (e: Exception) {
                Log.e(TAG, "Error unregistering network callback", e)
            }
        }
        
        try {
            unregisterReceiver(clipboardReceiver)
        } catch (e: Exception) {
            Log.e(TAG, "Error unregistering receiver", e)
        }
        customServerRelay?.stop()
        webRtcClient?.cleanup()
        super.onDestroy()
    }

    // ======== Relayed Data Handling (TASK-034) ========

    private fun handleRelayedData(type: Byte, payload: ByteArray) {
        Log.i(TAG, "handleRelayedData: type=$type, size=${payload.size} bytes")
        when (type) {
            NetworkClient.TYPE_TEXT -> {
                val text = String(payload, Charsets.UTF_8)
                handler.post {
                    try {
                        val clipManager = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                        val clip = android.content.ClipData.newPlainText("AirPaste", text)
                        lastDirectClipText = text // Prevent echo loop!
                        clipManager.setPrimaryClip(clip)
                        android.widget.Toast.makeText(this, "Текст скопирован из AirPaste", android.widget.Toast.LENGTH_SHORT).show()
                    } catch (e: Exception) {
                        Log.e(TAG, "Failed to write relayed text to clipboard", e)
                    }
                }
            }
            NetworkClient.TYPE_IMAGE, NetworkClient.TYPE_SCREENSHOT, NetworkClient.TYPE_FILE -> {
                saveIncomingRelayedFile(type, payload)
            }
        }
    }

    private fun saveIncomingRelayedFile(type: Byte, payload: ByteArray) {
        handler.post {
            try {
                val downloadsDir = android.os.Environment.getExternalStoragePublicDirectory(android.os.Environment.DIRECTORY_DOWNLOADS)
                val airPasteDir = java.io.File(downloadsDir, "AirPaste").also { it.mkdirs() }
                val timestamp = java.text.SimpleDateFormat("yyyyMMdd_HHmmss", java.util.Locale.US).format(java.util.Date())
                val ext = if (type == NetworkClient.TYPE_IMAGE || type == NetworkClient.TYPE_SCREENSHOT) "jpg" else "bin"
                val file = java.io.File(airPasteDir, "AirPaste_$timestamp.$ext")
                file.writeBytes(payload)
                Log.i(TAG, "Saved incoming relayed file to ${file.absolutePath}")
                android.widget.Toast.makeText(this, "Получен файл в Загрузки/AirPaste", android.widget.Toast.LENGTH_SHORT).show()
            } catch (e: Exception) {
                Log.e(TAG, "Failed to save incoming relayed file", e)
            }
        }
    }
}
