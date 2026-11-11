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

        Log.i(TAG, "handleIntent: action=$action, type=$type, data=${intent.data}, clipItemCount=${intent.clipData?.itemCount ?: 0}")

        if (Intent.ACTION_SEND == action && type != null) {
            if ("text/plain" == type) {
                val sharedText = intent.getStringExtra(Intent.EXTRA_TEXT)
                if (sharedText != null) {
                    sendToService(text = sharedText)
                    return
                }
            }

            // 1. Try to extract from Intent.EXTRA_STREAM
            val streamUri = try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
                }
            } catch (e: Exception) {
                Log.w(TAG, "Failed to extract EXTRA_STREAM as Uri: ${e.message}")
                null
            }

            // 2. If null, fallback to intent.clipData (crucial for Sound Recorder, Gallery, Files)
            val clipUri = if (streamUri == null && intent.clipData != null && intent.clipData!!.itemCount > 0) {
                intent.clipData!!.getItemAt(0)?.uri
            } else null

            // 3. Fallback to intent.data
            val targetUri = streamUri ?: clipUri ?: intent.data

            if (targetUri != null) {
                Log.i(TAG, "Extracted share target URI: $targetUri (fromStream=${streamUri != null}, fromClip=${clipUri != null})")
                sendToService(uris = arrayListOf(targetUri.toString()))
            } else {
                val textFallback = intent.getStringExtra(Intent.EXTRA_TEXT)
                if (textFallback != null) {
                    sendToService(text = textFallback)
                } else {
                    Log.w(TAG, "No valid URI or text payload found in ACTION_SEND intent")
                }
            }
        } else if (Intent.ACTION_SEND_MULTIPLE == action && type != null) {
            val resolvedUris = ArrayList<String>()

            try {
                val streamUris = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
                }
                if (streamUris != null) {
                    resolvedUris.addAll(streamUris.map { it.toString() })
                }
            } catch (e: Exception) {
                Log.w(TAG, "Failed to extract EXTRA_STREAM list: ${e.message}")
            }

            // Fallback to ClipData items
            if (resolvedUris.isEmpty() && intent.clipData != null) {
                val clip = intent.clipData!!
                for (i in 0 until clip.itemCount) {
                    clip.getItemAt(i)?.uri?.let { resolvedUris.add(it.toString()) }
                }
            }

            if (resolvedUris.isNotEmpty()) {
                Log.i(TAG, "Extracted ${resolvedUris.size} URIs from ACTION_SEND_MULTIPLE")
                sendToService(uris = resolvedUris)
            } else {
                Log.w(TAG, "No URIs found in ACTION_SEND_MULTIPLE intent")
            }
        }
    }

    private fun sendToService(text: String? = null, uris: ArrayList<String>? = null) {
        val serviceIntent = Intent(this, SentinelService::class.java).apply {
            action = ACTION_SHARE_DATA
            if (text != null) putExtra(EXTRA_TEXT, text)
            if (uris != null && uris.isNotEmpty()) {
                putStringArrayListExtra(EXTRA_URIS, uris)
                
                try {
                    val clipData = android.content.ClipData.newRawUri("SharedMedia", Uri.parse(uris[0]))
                    for (i in 1 until uris.size) {
                        clipData.addItem(android.content.ClipData.Item(Uri.parse(uris[i])))
                    }
                    this.clipData = clipData
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                } catch (e: Exception) {
                    Log.w(TAG, "Failed to build ClipData with grant flags: ${e.message}")
                }
            }
        }
        
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(serviceIntent)
            } else {
                startService(serviceIntent)
            }
            Log.i(TAG, "Successfully started SentinelService with shared data (uris=${uris?.size}, hasText=${text != null})")
            Toast.makeText(this, "Отправка через AirPaste...", Toast.LENGTH_SHORT).show()
        } catch (e: SecurityException) {
            Log.w(TAG, "SecurityException starting service with grant flags: ${e.message}. Retrying without flags...")
            try {
                serviceIntent.flags = 0
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    startForegroundService(serviceIntent)
                } else {
                    startService(serviceIntent)
                }
                Toast.makeText(this, "Отправка через AirPaste...", Toast.LENGTH_SHORT).show()
            } catch (e2: Exception) {
                Log.e(TAG, "Fatal failure starting SentinelService: ${e2.message}", e2)
                Toast.makeText(this, "Ошибка доступа к файлу", Toast.LENGTH_LONG).show()
            }
        } catch (e: Exception) {
            Log.e(TAG, "Failed to start SentinelService: ${e.message}", e)
            Toast.makeText(this, "Ошибка отправки: ${e.message}", Toast.LENGTH_LONG).show()
        }
    }
}
