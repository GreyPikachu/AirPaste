package com.example.airpaste

import android.util.Base64
import android.util.Log
import org.json.JSONObject
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.util.concurrent.Executors

class FirebaseCloudRelay(private val sharedSecretKey: ByteArray) : DataRelay {

    companion object {
        private const val TAG = "FirebaseCloudRelay"
        private const val PROJECT_ID = "airpaste-relay-1e99b"
    }

    private val roomId: String
    private val executor = Executors.newSingleThreadExecutor()

    init {
        // Hash the AES key to create a unique room ID
        val md = MessageDigest.getInstance("SHA-256")
        val hash = md.digest(sharedSecretKey)
        roomId = hash.joinToString("") { "%02x".format(it) }.take(32)
        
        Log.i(TAG, "Initialized FirebaseCloudRelay (REST API) for room: $roomId")
    }

    override val isAvailable: Boolean
        get() = true

    override fun send(type: Byte, data: ByteArray, onResult: (Boolean) -> Unit) {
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

                val urlString = "https://firestore.googleapis.com/v1/projects/$PROJECT_ID/databases/(default)/documents/airpaste/$roomId"
                val url = URL(urlString)
                val connection = url.openConnection() as HttpURLConnection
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
            } catch (e: Exception) {
                Log.e(TAG, "Exception while sending data via REST", e)
                onResult(false)
            }
        }
    }
}
