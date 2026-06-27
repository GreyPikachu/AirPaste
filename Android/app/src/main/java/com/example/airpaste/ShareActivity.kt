package com.example.airpaste

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.util.Log
import android.widget.Toast

class ShareActivity : Activity() {

    companion object {
        private const val TAG = "ShareActivity"
        const val ACTION_SHARE_DATA = "com.example.airpaste.SHARE_DATA"
        const val EXTRA_URIS = "extra_uris"
        const val EXTRA_TEXT = "extra_text"
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            overrideActivityTransition(OVERRIDE_TRANSITION_OPEN, 0, 0)
            overrideActivityTransition(OVERRIDE_TRANSITION_CLOSE, 0, 0)
        } else {
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
        }

        handleIntent(intent)
        finish()
    }

    private fun handleIntent(intent: Intent) {
        val action = intent.action
        val type = intent.type

        if (Intent.ACTION_SEND == action && type != null) {
            if ("text/plain" == type) {
                val sharedText = intent.getStringExtra(Intent.EXTRA_TEXT)
                if (sharedText != null) {
                    sendToService(text = sharedText)
                }
            } else {
                val imageUri = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
                }
                if (imageUri != null) {
                    sendToService(uris = arrayListOf(imageUri.toString()))
                }
            }
        } else if (Intent.ACTION_SEND_MULTIPLE == action && type != null) {
            val imageUris = if (Build.VERSION.SDK_INT >= Build.VERSION.SDK_INT) {
                intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
            }
            if (imageUris != null) {
                val uriStrings = imageUris.map { it.toString() }
                sendToService(uris = ArrayList(uriStrings))
            }
        }
    }

    private fun sendToService(text: String? = null, uris: ArrayList<String>? = null) {
        val intent = Intent(ACTION_SHARE_DATA).apply {
            `package` = packageName
            if (text != null) putExtra(EXTRA_TEXT, text)
            if (uris != null) putStringArrayListExtra(EXTRA_URIS, uris)
        }
        sendBroadcast(intent)
        Log.i(TAG, "Sent broadcast to SentinelService with shared data")
        Toast.makeText(this, "Отправка через AirPaste...", Toast.LENGTH_SHORT).show()
    }
}
