package com.example.airpaste

import android.util.Log

/**
 * Interface for relaying data when devices are not on the same local network.
 *
 * When mDNS discovery fails (e.g., phone on LTE, Mac on home Wi-Fi),
 * data can be relayed through a cloud service instead of a direct socket connection.
 *
 * The primary implementation will use Firebase (FCM for signaling + Cloud Storage for data),
 * but this interface allows other relay backends to be plugged in.
 */
interface DataRelay {

    /**
     * Whether this relay is configured and ready to send data.
     */
    val isAvailable: Boolean

    /**
     * Send data through the cloud relay.
     *
     * @param type The data type (e.g., [NetworkClient.TYPE_TEXT], [NetworkClient.TYPE_IMAGE]).
     * @param data The payload bytes to send.
     * @param onResult Callback with success/failure result.
     */
    fun send(type: Byte, data: ByteArray, onResult: (Boolean) -> Unit)
}

/**
 * Stub implementation of [DataRelay] that logs a warning.
 *
 * This is used when no cloud relay backend (e.g., Firebase) is configured.
 * Replace with [FirebaseCloudRelay] once a Firebase project is set up and
 * `google-services.json` is added to the project.
 */
class CloudRelayStub : DataRelay {

    companion object {
        private const val TAG = "CloudRelay"
    }

    override val isAvailable: Boolean = false

    override fun send(type: Byte, data: ByteArray, onResult: (Boolean) -> Unit) {
        Log.w(TAG, "Cloud Relay is not configured. " +
                "To enable remote transfer, set up a Firebase project and replace " +
                "CloudRelayStub with FirebaseCloudRelay. " +
                "Data size: ${data.size} bytes, type: $type")
        onResult(false)
    }
}
