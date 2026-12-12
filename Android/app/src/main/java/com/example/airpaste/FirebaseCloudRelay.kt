package com.example.airpaste

import android.util.Base64
import android.util.Log
import com.google.firebase.auth.FirebaseAuth
import org.json.JSONObject
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * Firestore document-size accounting for the Base64-encoded relay field.
 *
 * Firestore limits a document to 1 MiB. The payload is stored as Base64, so
 * the raw byte limit must be derived from `ceil(raw * 4 / 3)`, with a small
 * reserve for the JSON field envelope.
 */
internal object FirestorePayloadLimit {
    const val DOCUMENT_LIMIT_BYTES = 1_048_576
    const val ENVELOPE_RESERVE_BYTES = 1_024
    const val MAX_BASE64_FIELD_BYTES = DOCUMENT_LIMIT_BYTES - ENVELOPE_RESERVE_BYTES
    const val MAX_RAW_PAYLOAD_BYTES = (MAX_BASE64_FIELD_BYTES / 4) * 3

    /** `ceil(raw * 4 / 3)` without floating-point rounding. */
    fun base64ExpandedLength(rawBytes: Int): Long {
        if (rawBytes <= 0) return 0L
        return (rawBytes.toLong() * 4L + 2L) / 3L
    }

    /** Actual Base64 output length, including the `=` padding characters. */
    fun paddedBase64Length(rawBytes: Int): Long {
        if (rawBytes <= 0) return 0L
        return ((rawBytes.toLong() + 2L) / 3L) * 4L
    }

    fun acceptsRawPayload(rawBytes: Int): Boolean {
        if (rawBytes < 0 || rawBytes > MAX_RAW_PAYLOAD_BYTES) return false
        val expanded = maxOf(base64ExpandedLength(rawBytes), paddedBase64Length(rawBytes))
        return expanded <= MAX_BASE64_FIELD_BYTES
    }
}

class FirebaseCloudRelay(
    private val sharedSecretKey: ByteArray,
    private val projectId: String,
    private val apiKey: String = ""
) : DataRelay {

    companion object {
        private const val TAG = "FirebaseCloudRelay"
    }

    private data class AuthSession(val uid: String, val idToken: String)

    private val roomId: String
    private val executor = Executors.newSingleThreadExecutor()
    @Volatile private var membershipUid: String? = null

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

        if (!FirestorePayloadLimit.acceptsRawPayload(data.size)) {
            Log.w(TAG, "Rejecting payload: ${data.size} raw bytes expand past the Firestore document limit")
            onResult(false)
            return
        }

        executor.execute {
            try {
                val session = ensureAuthenticatedSession()
                if (session == null) {
                    Log.e(TAG, "Firebase authentication failed; enable Anonymous sign-in in Firebase Console")
                    onResult(false)
                    return@execute
                }

                if (!ensureRoomMembership(session)) {
                    Log.e(TAG, "Could not register room membership; deploy the secure Firestore rules")
                    onResult(false)
                    return@execute
                }

                val base64Data = Base64.encodeToString(data, Base64.NO_WRAP)
                if (base64Data.length > FirestorePayloadLimit.MAX_BASE64_FIELD_BYTES) {
                    Log.w(TAG, "Base64 payload exceeds the Firestore payload limit")
                    onResult(false)
                    return@execute
                }
                
                // Build Firestore REST API JSON payload
                val json = JSONObject().apply {
                    put("fields", JSONObject().apply {
                        put("type", JSONObject().put("integerValue", type.toInt().toString()))
                        put("data", JSONObject().put("stringValue", base64Data))
                        put("sender", JSONObject().put("stringValue", "android"))
                        put("timestamp", JSONObject().put("integerValue", System.currentTimeMillis().toString()))
                    })
                }

                val url = URL(firestoreUrl("airpaste/$roomId"))
                val connection = url.openConnection() as HttpURLConnection
                try {
                    connection.connectTimeout = 10000
                    connection.readTimeout = 10000
                    connection.requestMethod = "PATCH" // Firestore uses PATCH for create/update
                    connection.setRequestProperty("Content-Type", "application/json")
                    connection.setRequestProperty("Authorization", "Bearer ${session.idToken}")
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

    private fun firestoreUrl(path: String): String {
        val baseUrl = "https://firestore.googleapis.com/v1/projects/$projectId/databases/(default)/documents/$path"
        return if (apiKey.isNotEmpty()) "$baseUrl?key=$apiKey" else baseUrl
    }

    private fun ensureAuthenticatedSession(): AuthSession? {
        return try {
            val auth = FirebaseAuth.getInstance()
            var user = auth.currentUser

            if (user == null) {
                val signInLatch = CountDownLatch(1)
                var signInError: Exception? = null
                auth.signInAnonymously().addOnCompleteListener { task ->
                    if (!task.isSuccessful) {
                        signInError = task.exception
                    }
                    signInLatch.countDown()
                }

                if (!signInLatch.await(15, TimeUnit.SECONDS)) {
                    Log.e(TAG, "Timed out while signing in anonymously")
                    return null
                }
                if (signInError != null) {
                    Log.e(TAG, "Anonymous sign-in failed", signInError)
                    return null
                }
                user = auth.currentUser
            }

            val currentUser = user ?: return null
            val tokenLatch = CountDownLatch(1)
            var token: String? = null
            currentUser.getIdToken(false).addOnCompleteListener { task ->
                if (task.isSuccessful) {
                    token = task.result?.token
                }
                tokenLatch.countDown()
            }

            if (!tokenLatch.await(15, TimeUnit.SECONDS)) {
                Log.e(TAG, "Timed out while fetching Firebase ID token")
                return null
            }

            val idToken = token ?: return null
            AuthSession(currentUser.uid, idToken)
        } catch (e: Exception) {
            Log.e(TAG, "Firebase Auth is unavailable", e)
            null
        }
    }

    private fun ensureRoomMembership(session: AuthSession): Boolean {
        if (membershipUid == session.uid) return true

        return try {
            val json = JSONObject().apply {
                put("fields", JSONObject().apply {
                    put("roomId", JSONObject().put("stringValue", roomId))
                    put("ownerUid", JSONObject().put("stringValue", session.uid))
                    put("updatedAt", JSONObject().put("integerValue", System.currentTimeMillis().toString()))
                })
            }

            val url = URL(firestoreUrl("users/${session.uid}/rooms/$roomId"))
            val connection = url.openConnection() as HttpURLConnection
            try {
                connection.connectTimeout = 10000
                connection.readTimeout = 10000
                connection.requestMethod = "PATCH"
                connection.setRequestProperty("Content-Type", "application/json")
                connection.setRequestProperty("Authorization", "Bearer ${session.idToken}")
                connection.doOutput = true

                OutputStreamWriter(connection.outputStream).use { writer ->
                    writer.write(json.toString())
                    writer.flush()
                }

                val responseCode = connection.responseCode
                if (responseCode in 200..299) {
                    membershipUid = session.uid
                    true
                } else {
                    val errorStream = connection.errorStream?.bufferedReader()?.use { it.readText() }
                    Log.e(TAG, "Room membership write failed. HTTP $responseCode: $errorStream")
                    false
                }
            } finally {
                connection.disconnect()
            }
        } catch (e: Exception) {
            Log.e(TAG, "Exception while registering room membership", e)
            false
        }
    }
}
