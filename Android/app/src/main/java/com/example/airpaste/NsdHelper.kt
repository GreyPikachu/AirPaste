package com.example.airpaste

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.util.Log

class NsdHelper(
    context: Context,
    private val onServiceFound: (NsdServiceInfo) -> Unit,
    private val onServiceLost: ((NsdServiceInfo) -> Unit)? = null
) {

    companion object {
        private const val TAG = "NsdHelper"
        private const val SERVICE_TYPE = "_airpaste._tcp."
    }

    private val nsdManager: NsdManager = context.getSystemService(Context.NSD_SERVICE) as NsdManager
    private var discoveryListener: NsdManager.DiscoveryListener? = null
    private var isDiscovering = false

    fun startDiscovery() {
        if (isDiscovering) {
            Log.w(TAG, "Already discovering, stopping first...")
            stopDiscovery()
        }
        
        Log.i(TAG, ">>> Starting NSD discovery for service type: $SERVICE_TYPE")
        
        discoveryListener = object : NsdManager.DiscoveryListener {
            override fun onStartDiscoveryFailed(serviceType: String?, errorCode: Int) {
                Log.e(TAG, "!!! Discovery FAILED to start. errorCode=$errorCode, serviceType=$serviceType")
                isDiscovering = false
            }

            override fun onStopDiscoveryFailed(serviceType: String?, errorCode: Int) {
                Log.e(TAG, "!!! Discovery FAILED to stop. errorCode=$errorCode")
                try {
                    nsdManager.stopServiceDiscovery(this)
                } catch (e: Exception) {
                    Log.e(TAG, "Error force-stopping discovery", e)
                }
                isDiscovering = false
            }

            override fun onDiscoveryStarted(serviceType: String?) {
                Log.i(TAG, ">>> Discovery STARTED successfully! Listening for: $serviceType")
                isDiscovering = true
            }

            override fun onDiscoveryStopped(serviceType: String?) {
                Log.i(TAG, ">>> Discovery STOPPED. serviceType=$serviceType")
                isDiscovering = false
            }

            override fun onServiceFound(serviceInfo: NsdServiceInfo?) {
                Log.i(TAG, ">>> Service FOUND! name='${serviceInfo?.serviceName}' type='${serviceInfo?.serviceType}'")
                
                // Android NsdManager returns type with or without trailing dot inconsistently.
                val foundType = serviceInfo?.serviceType?.removeSuffix(".")?.trim() ?: ""
                val expectedType = SERVICE_TYPE.removeSuffix(".").trim()
                
                Log.d(TAG, "    Comparing types: found='$foundType' vs expected='$expectedType'")
                
                if (foundType == expectedType) {
                    Log.i(TAG, "    Type MATCHES! Resolving service...")
                    nsdManager.resolveService(serviceInfo, object : NsdManager.ResolveListener {
                        override fun onResolveFailed(serviceInfo: NsdServiceInfo?, errorCode: Int) {
                            Log.e(TAG, "!!! Resolve FAILED for '${serviceInfo?.serviceName}'. errorCode=$errorCode")
                        }

                        override fun onServiceResolved(resolvedInfo: NsdServiceInfo?) {
                            val host = resolvedInfo?.host?.hostAddress
                            val port = resolvedInfo?.port
                            Log.i(TAG, ">>> Service RESOLVED! host=$host port=$port name='${resolvedInfo?.serviceName}'")
                            resolvedInfo?.let { this@NsdHelper.onServiceFound(it) }
                        }
                    })
                } else {
                    Log.w(TAG, "    Type MISMATCH, ignoring. found='$foundType' expected='$expectedType'")
                }
            }

            override fun onServiceLost(serviceInfo: NsdServiceInfo?) {
                Log.w(TAG, ">>> Service LOST: name='${serviceInfo?.serviceName}' type='${serviceInfo?.serviceType}'")
                serviceInfo?.let { onServiceLost?.invoke(it) }
            }
        }

        try {
            nsdManager.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, discoveryListener)
            Log.i(TAG, ">>> discoverServices() called successfully")
        } catch (e: Exception) {
            Log.e(TAG, "!!! Exception calling discoverServices()", e)
            isDiscovering = false
        }
    }

    fun stopDiscovery() {
        discoveryListener?.let {
            try {
                nsdManager.stopServiceDiscovery(it)
                Log.d(TAG, "stopServiceDiscovery() called")
            } catch (e: Exception) {
                Log.w(TAG, "Error stopping discovery (may be already stopped): ${e.message}")
            }
        }
        discoveryListener = null
        isDiscovering = false
    }
}
