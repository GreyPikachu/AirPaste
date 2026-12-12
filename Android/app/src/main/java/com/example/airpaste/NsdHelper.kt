package com.example.airpaste

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Handler
import android.os.Looper
import android.util.Log

/**
 * A validated LAN endpoint (mDNS resolved host:port or a QR-provided direct IP).
 */
data class LanEndpoint(val host: String, val port: Int) {
    fun isValid(): Boolean = host.isNotBlank() && port in 1..65535

    companion object {
        fun of(host: String?, port: Int?): LanEndpoint? {
            val trimmedHost = host?.trim().orEmpty()
            if (trimmedHost.isEmpty() || port == null || port !in 1..65535) return null
            return LanEndpoint(trimmedHost, port)
        }
    }
}

data class WifiSubnet(val localIp: String, val prefixLength: Int)

enum class LanTargetSource {
    MDNS,
    DIRECT_IP
}

data class LanTargetSelection(
    val endpoint: LanEndpoint?,
    val source: LanTargetSource?,
    val rejectionReason: String? = null
)

/**
 * Pure target-selection rules shared with Android unit tests.
 */
object LanTargetSelectionPolicy {
    fun isSameIpv4Subnet(candidateIp: String, localIp: String, prefixLength: Int): Boolean {
        if (prefixLength !in 0..32) return false
        val candidate = parseIpv4(candidateIp) ?: return false
        val local = parseIpv4(localIp) ?: return false
        val mask = if (prefixLength == 0) {
            0L
        } else {
            (((1L shl prefixLength) - 1L) shl (32 - prefixLength)) and 0xFFFF_FFFFL
        }
        return (candidate and mask) == (local and mask)
    }

    /**
     * mDNS always wins over a QR-provided direct IP. The direct IP is only a
     * fallback, and on active Wi-Fi it must be validated against the current
     * local IPv4 subnet. Off Wi-Fi it may be used as-is.
     */
    fun select(
        discovered: LanEndpoint?,
        direct: LanEndpoint?,
        wifiActive: Boolean,
        wifiSubnet: WifiSubnet?
    ): LanTargetSelection {
        discovered?.takeIf { it.isValid() }?.let {
            return LanTargetSelection(it, LanTargetSource.MDNS)
        }

        val directEndpoint = direct?.takeIf { it.isValid() }
            ?: return LanTargetSelection(null, null, "no valid endpoint")

        if (!wifiActive) {
            return LanTargetSelection(directEndpoint, LanTargetSource.DIRECT_IP)
        }

        if (wifiSubnet == null) {
            return LanTargetSelection(
                null,
                null,
                "direct IP rejected: local Wi-Fi subnet is unknown"
            )
        }

        if (!isSameIpv4Subnet(directEndpoint.host, wifiSubnet.localIp, wifiSubnet.prefixLength)) {
            return LanTargetSelection(
                null,
                null,
                "direct IP rejected: outside local Wi-Fi subnet"
            )
        }

        return LanTargetSelection(directEndpoint, LanTargetSource.DIRECT_IP)
    }

    private fun parseIpv4(value: String): Long? {
        val parts = value.trim().split('.')
        if (parts.size != 4) return null
        var result = 0L
        for (part in parts) {
            if (part.isEmpty() || part.length > 3 || part.any { !it.isDigit() }) return null
            val octet = part.toIntOrNull() ?: return null
            if (octet !in 0..255) return null
            result = (result shl 8) or octet.toLong()
        }
        return result
    }
}

/**
 * Pure service-instance ownership check. A loss callback may only clear the
 * active target when its resolved endpoint matches, or, when the loss payload
 * has no endpoint, when its service name matches.
 */
object NsdTargetOwnership {
    fun lostServiceMatchesActive(
        activeServiceName: String?,
        activeEndpoint: LanEndpoint,
        lostServiceName: String?,
        lostEndpoint: LanEndpoint?
    ): Boolean {
        if (lostEndpoint != null) {
            return lostEndpoint == activeEndpoint
        }
        return !lostServiceName.isNullOrBlank() && lostServiceName == activeServiceName
    }
}

class NsdHelper(
    context: Context,
    private val onServiceFound: (NsdServiceInfo) -> Unit,
    private val onServiceLost: ((NsdServiceInfo) -> Unit)? = null
) {

    companion object {
        private const val TAG = "NsdHelper"
        private const val SERVICE_TYPE = "_airpaste._tcp."
        private const val RETRY_BASE_DELAY_MS = 250L
        private const val MAX_START_RETRIES = 5
    }

    private enum class State {
        IDLE,
        STARTING,
        ACTIVE,
        STOPPING
    }

    private val nsdManager: NsdManager =
        context.getSystemService(Context.NSD_SERVICE) as NsdManager
    private val handler = Handler(Looper.getMainLooper())
    private val lock = Any()

    private var discoveryListener: NsdManager.DiscoveryListener? = null
    private var state = State.IDLE
    private var generation = 0
    private var desiredRunning = false
    private var restartRequested = false
    private var startRetryCount = 0
    private var retryRunnable: Runnable? = null

    /**
     * Ensures discovery is running. This is intentionally a no-op while a
     * discovery is starting or active so repeated onStartCommand calls cannot
     * churn the NSD stack.
     */
    fun startDiscovery() {
        synchronized(lock) {
            desiredRunning = true
            when (state) {
                State.IDLE -> startLocked()
                State.STARTING, State.ACTIVE -> Unit
                State.STOPPING -> restartRequested = true
            }
        }
    }

    /**
     * Requests a serialized stop -> start cycle. The new discovery is only
     * started after the previous listener reports onDiscoveryStopped (or fails
     * to stop), so two listeners never own the NSD stack concurrently.
     */
    fun restartDiscovery() {
        synchronized(lock) {
            desiredRunning = true
            restartRequested = true
            when (state) {
                State.IDLE -> {
                    restartRequested = false
                    startLocked()
                }
                State.ACTIVE -> stopLocked()
                State.STARTING, State.STOPPING -> Unit
            }
        }
    }

    fun stopDiscovery() {
        synchronized(lock) {
            desiredRunning = false
            restartRequested = false
            cancelRetryLocked()
            when (state) {
                State.ACTIVE -> stopLocked()
                State.STARTING -> Unit // onDiscoveryStarted/onStartDiscoveryFailed will finish the stop
                State.STOPPING, State.IDLE -> Unit
            }
        }
    }

    private fun startLocked() {
        cancelRetryLocked()
        val myGeneration = ++generation
        val listener = object : NsdManager.DiscoveryListener {
            override fun onStartDiscoveryFailed(serviceType: String?, errorCode: Int) {
                var retryDelay: Long? = null
                synchronized(lock) {
                    if (myGeneration != generation) return
                    Log.e(
                        TAG,
                        "Discovery FAILED to start. errorCode=$errorCode, serviceType=$serviceType"
                    )
                    state = State.IDLE
                    discoveryListener = null

                    if (errorCode == NsdManager.FAILURE_ALREADY_ACTIVE && desiredRunning) {
                        startRetryCount++
                        if (startRetryCount <= MAX_START_RETRIES) {
                            retryDelay = RETRY_BASE_DELAY_MS shl (startRetryCount - 1)
                            Log.w(
                                TAG,
                                "NSD is already active; retrying start in ${retryDelay}ms " +
                                    "(attempt $startRetryCount/$MAX_START_RETRIES)"
                            )
                        } else {
                            Log.e(TAG, "Giving up starting NSD after $MAX_START_RETRIES retries")
                        }
                    }
                }
                if (retryDelay != null) {
                    scheduleRetry(myGeneration, retryDelay)
                }
            }

            override fun onStopDiscoveryFailed(serviceType: String?, errorCode: Int) {
                synchronized(lock) {
                    if (myGeneration != generation) return
                    Log.e(
                        TAG,
                        "Discovery FAILED to stop. errorCode=$errorCode, serviceType=$serviceType"
                    )
                    try {
                        nsdManager.stopServiceDiscovery(this)
                    } catch (e: Exception) {
                        Log.e(TAG, "Error force-stopping discovery", e)
                    }
                    discoveryListener = null
                    state = State.IDLE
                    if (desiredRunning) {
                        restartRequested = false
                        startLocked()
                    }
                }
            }

            override fun onDiscoveryStarted(serviceType: String?) {
                synchronized(lock) {
                    if (myGeneration != generation) return
                    Log.i(TAG, "Discovery STARTED. serviceType=$serviceType")
                    state = State.ACTIVE
                    startRetryCount = 0
                    if (!desiredRunning || restartRequested) {
                        stopLocked()
                    }
                }
            }

            override fun onDiscoveryStopped(serviceType: String?) {
                synchronized(lock) {
                    if (myGeneration != generation) return
                    Log.i(TAG, "Discovery STOPPED. serviceType=$serviceType")
                    discoveryListener = null
                    state = State.IDLE
                    if (desiredRunning) {
                        restartRequested = false
                        startLocked()
                    }
                }
            }

            override fun onServiceFound(serviceInfo: NsdServiceInfo?) {
                synchronized(lock) {
                    if (myGeneration != generation || state != State.ACTIVE) return
                }
                Log.i(
                    TAG,
                    "Service FOUND! name='${serviceInfo?.serviceName}' type='${serviceInfo?.serviceType}'"
                )

                // Android NsdManager returns type with or without trailing dot inconsistently.
                val foundType = serviceInfo?.serviceType?.removeSuffix(".")?.trim() ?: ""
                val expectedType = SERVICE_TYPE.removeSuffix(".").trim()
                if (foundType != expectedType) {
                    Log.w(TAG, "Type MISMATCH, ignoring. found='$foundType' expected='$expectedType'")
                    return
                }
                if (serviceInfo == null) return

                nsdManager.resolveService(serviceInfo, object : NsdManager.ResolveListener {
                    override fun onResolveFailed(serviceInfo: NsdServiceInfo?, errorCode: Int) {
                        Log.e(
                            TAG,
                            "Resolve FAILED for '${serviceInfo?.serviceName}'. errorCode=$errorCode"
                        )
                    }

                    override fun onServiceResolved(resolvedInfo: NsdServiceInfo?) {
                        synchronized(lock) {
                            if (myGeneration != generation || state != State.ACTIVE) {
                                Log.d(TAG, "Ignoring resolution from a retired discovery owner")
                                return
                            }
                        }
                        Log.i(
                            TAG,
                            "Service RESOLVED! host=${resolvedInfo?.host?.hostAddress} " +
                                "port=${resolvedInfo?.port} name='${resolvedInfo?.serviceName}'"
                        )
                        resolvedInfo?.let { this@NsdHelper.onServiceFound(it) }
                    }
                })
            }

            override fun onServiceLost(serviceInfo: NsdServiceInfo?) {
                synchronized(lock) {
                    if (myGeneration != generation || state != State.ACTIVE) {
                        Log.d(TAG, "Ignoring service loss from a retired discovery owner")
                        return
                    }
                }
                Log.w(
                    TAG,
                    "Service LOST: name='${serviceInfo?.serviceName}' type='${serviceInfo?.serviceType}'"
                )
                serviceInfo?.let { onServiceLost?.invoke(it) }
            }
        }

        discoveryListener = listener
        state = State.STARTING
        try {
            nsdManager.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener)
            Log.i(TAG, "discoverServices() requested for $SERVICE_TYPE")
        } catch (e: Exception) {
            Log.e(TAG, "Exception calling discoverServices()", e)
            discoveryListener = null
            state = State.IDLE
        }
    }

    private fun stopLocked() {
        val listener = discoveryListener
        if (listener == null) {
            state = State.IDLE
            if (desiredRunning) startLocked()
            return
        }
        state = State.STOPPING
        try {
            nsdManager.stopServiceDiscovery(listener)
            Log.d(TAG, "stopServiceDiscovery() requested")
        } catch (e: Exception) {
            Log.w(TAG, "Error stopping discovery (may be already stopped): ${e.message}")
            discoveryListener = null
            state = State.IDLE
            if (desiredRunning) {
                restartRequested = false
                startLocked()
            }
        }
    }

    private fun scheduleRetry(myGeneration: Int, delayMs: Long) {
        synchronized(lock) {
            cancelRetryLocked()
            val runnable = Runnable {
                synchronized(lock) {
                    if (myGeneration != generation || !desiredRunning) return@Runnable
                    retryRunnable = null
                    startLocked()
                }
            }
            retryRunnable = runnable
            handler.postDelayed(runnable, delayMs)
        }
    }

    private fun cancelRetryLocked() {
        retryRunnable?.let { handler.removeCallbacks(it) }
        retryRunnable = null
    }
}
