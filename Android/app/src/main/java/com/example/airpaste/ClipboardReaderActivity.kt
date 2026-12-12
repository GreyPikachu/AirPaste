package com.example.airpaste

import android.app.Activity
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log

/*
 * ====================================================================================================
 * ЧТЕНИЕ БУФЕРА ОБМЕНА НА ANDROID 10+ ЧЕРЕЗ ACCESSIBILITY SERVICE
 * ====================================================================================================
 * Прозрачная Activity запускается только из ClipboardSentinel (AccessibilityService).
 * Она кратковременно получает фокус окна, читает ClipboardManager и отправляет
 * ACTION_CLIPBOARD_DATA в SentinelService. Мониторинга системного лога и дополнительных
 * разрешений нет.
 * ====================================================================================================
 */
class ClipboardReaderActivity : Activity() {

    companion object {
        private const val TAG = "ClipboardReader"
        const val ACTION_CLIPBOARD_DATA = "com.example.airpaste.CLIPBOARD_DATA"
        const val EXTRA_TEXT = "extra_text"
        const val EXTRA_URI = "extra_uri"
    }

    private var hasHandled = false
    private val watchdogHandler = Handler(Looper.getMainLooper())

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Log.d(TAG, "onCreate: Activity started")

        // Correctly handle window flags to prevent dimming, but keep focusability
        window.clearFlags(android.view.WindowManager.LayoutParams.FLAG_DIM_BEHIND)
        window.addFlags(android.view.WindowManager.LayoutParams.FLAG_ALT_FOCUSABLE_IM)

        // Set transparent background and remove animations
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            overrideActivityTransition(OVERRIDE_TRANSITION_OPEN, 0, 0)
            overrideActivityTransition(OVERRIDE_TRANSITION_CLOSE, 0, 0)
        } else {
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
        }

        // ANR Safety Timeout: If we don't get focus within 350ms, close anyway
        watchdogHandler.postDelayed({
            if (!hasHandled && !isFinishing) {
                Log.w(TAG, "Timeout waiting for focus (350ms), finishing to prevent ANR")
                safeFinish()
            }
        }, 350L)
    }

    override fun onResume() {
        super.onResume()
        Log.d(TAG, "onResume: Activity visible, waiting for window focus")
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        Log.d(TAG, "onWindowFocusChanged: hasFocus = $hasFocus")
        if (hasFocus && !hasHandled) {
            hasHandled = true
            watchdogHandler.removeCallbacksAndMessages(null)
            readClipboardAndFinish()
        }
    }

    private fun readClipboardAndFinish() {
        try {
            val clipboardManager = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
            val clipData = clipboardManager?.primaryClip

            Log.d(TAG, "readClipboardAndFinish: clipData itemCount = ${clipData?.itemCount ?: 0}")

            if (clipData != null && clipData.itemCount > 0) {
                val description = clipData.description
                Log.d(TAG, "readClipboardAndFinish: Label = ${description.label}, MimeTypes = ${description.filterMimeTypes("*/*")?.joinToString()}")

                // Check for sensitive data
                val isSensitive = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                    description.extras?.getBoolean(ClipDescription.EXTRA_IS_SENSITIVE) == true
                } else false

                if (!isSensitive) {
                    val item = clipData.getItemAt(0)
                    val uri = item.uri
                    val text = item.text?.toString()

                    Log.d(TAG, "readClipboardAndFinish: uri = $uri, text length = ${text?.length ?: 0}")
                    
                    if (uri != null) {
                        Log.i(TAG, "Legitimately read uri via Activity focus: $uri")
                        val intent = Intent(ACTION_CLIPBOARD_DATA).apply {
                            `package` = packageName
                            putExtra(EXTRA_URI, uri.toString())
                        }
                        sendBroadcast(intent)
                        Log.d(TAG, "readClipboardAndFinish: Broadcast sent for uri")
                    } else if (!text.isNullOrEmpty()) {
                        Log.i(TAG, "Legitimately read text via Activity focus: ${text.take(20)}...")
                        val intent = Intent(ACTION_CLIPBOARD_DATA).apply {
                            `package` = packageName
                            putExtra(EXTRA_TEXT, text)
                        }
                        sendBroadcast(intent)
                        Log.d(TAG, "readClipboardAndFinish: Broadcast sent for text")
                    }
                } else {
                    Log.w(TAG, "Sensitive data, skipping")
                }
            } else {
                Log.w(TAG, "No clip data available even with focus")
            }
        } catch (e: Exception) {
            Log.e(TAG, "Error reading clipboard in Activity", e)
        } finally {
            safeFinish()
        }
    }

    private fun safeFinish() {
        hasHandled = true
        watchdogHandler.removeCallbacksAndMessages(null)
        ClipboardSentinel.isReaderLaunching.set(false)
        if (!isFinishing) {
            finish()
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
        }
    }

    override fun onDestroy() {
        super.onDestroy()
        watchdogHandler.removeCallbacksAndMessages(null)
        ClipboardSentinel.isReaderLaunching.set(false)
    }
}
