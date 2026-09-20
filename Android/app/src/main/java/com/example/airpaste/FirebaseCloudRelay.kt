package com.example.airpaste

import android.util.Base64
import android.util.Log
import org.json.JSONObject
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.util.concurrent.Executors

class FirebaseCloudRelay(
    private val sharedSecretKey: ByteArray,
    private val projectId: String,
    private val apiKey: String = ""
) : DataRelay {

    companion object {
        private const val TAG = "FirebaseCloudRelay"
    }

    private val roomId: String
    private val executor = Executors.newSingleThreadExecutor()

    init {
        // Hash the AES key to create a unique room ID
        val md = MessageDigest.getInstance("SHA-256")
        val hash = md.digest(sharedSecretKey)
        roomId = hash.joinToString("") { "%02x".format(it) }.take(32)
        
        Log.i(TAG, "Initialized FirebaseCloudRelay (REST API) for room: $roomId, project: $projectId")
    }

    override val isAvailable: Boolean
        get() = projectId.isNotEmpty()

    override fun send(type: Byte, data: ByteArray, onResult: (Boolean) -> Unit) {
        if (!isAvailable) {
            onResult(false)
            return
        }
        executor.execute {
            try {
                val base64Data = Base64.encodeToString(data, Base64.NO_WRAP)
                
                // Build Firestore REST API JSON payload
                val json = JSONObject().apply {
                    put("fields", JSONObject().apply {
                        put("type", JSONObject().put("integerValue", type.toInt().toString()))
                        put("data", JSONObject().put("stringValue", base64Data))
                        put("sender", JSONObject().put("stringValue", "android"))
                        put("timestamp", JSONObject().put("integerValue", System.currentTimeMillis().toString()))
                    })
                }

                val baseUrl = "https://firestore.googleapis.com/v1/projects/$projectId/databases/(default)/documents/airpaste/$roomId"
                val urlString = if (apiKey.isNotEmpty()) "$baseUrl?key=$apiKey" else baseUrl
                val url = URL(urlString)
                val connection = url.openConnection() as HttpURLConnection
                try {
                    connection.connectTimeout = 10000
                    connection.readTimeout = 10000
                    connection.requestMethod = "PATCH" // Firestore uses PATCH for create/update
                    connection.setRequestProperty("Content-Type", "application/json")
                    connection.doOutput = true

                    OutputStreamWriter(connection.outputStream).use { writer ->
                        writer.write(json.toString())
                        writer.flush()
                    }

                    val responseCode = connection.responseCode
                    if (responseCode in 200..299) {
                        Log.i(TAG, "Successfully sent data to Cloud Relay via REST (type=$type, len=${data.size})")
                        onResult(true)
                    } else {
                        val errorStream = connection.errorStream?.bufferedReader()?.use { it.readText() }
                        Log.e(TAG, "Failed to send data. HTTP $responseCode: $errorStream")
                        onResult(false)
                    }
                } finally {
                    connection.disconnect()
                }
            } catch (e: Exception) {
                Log.e(TAG, "Exception while sending data via REST", e)
                onResult(false)
            }
        }
    }
}
