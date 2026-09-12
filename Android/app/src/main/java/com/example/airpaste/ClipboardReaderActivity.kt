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
        AppLogger.d(TAG) { "onCreate: Activity started" }

        // Remove dimming and keep focusability
        window.clearFlags(android.view.WindowManager.LayoutParams.FLAG_DIM_BEHIND)
        window.addFlags(android.view.WindowManager.LayoutParams.FLAG_ALT_FOCUSABLE_IM)

        // Remove animations
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            overrideActivityTransition(OVERRIDE_TRANSITION_OPEN, 0, 0)
            overrideActivityTransition(OVERRIDE_TRANSITION_CLOSE, 0, 0)
        } else {
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
        }

        // ANR Safety Timeout: 250ms hard limit
        watchdogHandler.postDelayed({
            if (!hasHandled && !isFinishing) {
                AppLogger.w(TAG, "Timeout waiting for window focus (250ms). Dismissing Activity.")
                safeFinish()
            }
        }, 250L)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        AppLogger.d(TAG) { "onWindowFocusChanged: hasFocus = $hasFocus" }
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

            if (clipData != null && clipData.itemCount > 0) {
                val description = clipData.description

                // Sensitive data check (passwords, OTP)
                val isSensitive = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                    description.extras?.getBoolean(ClipDescription.EXTRA_IS_SENSITIVE) == true
                } else false

                if (isSensitive) {
                    AppLogger.w(TAG, "ClipData marked EXTRA_IS_SENSITIVE, skipping sync for security")
                } else {
                    val item = clipData.getItemAt(0)
                    val uri = item.uri
                    val text = item.text?.toString()

                    if (uri != null) {
                        AppLogger.i(TAG, "Legitimately read URI via Activity focus: $uri")
                        val intent = Intent(ACTION_CLIPBOARD_DATA).apply {
                            `package` = packageName
                            putExtra(EXTRA_URI, uri.toString())
                        }
                        sendBroadcast(intent)
                    } else if (!text.isNullOrEmpty()) {
                        // Check echo suppression before broadcasting
                        if (EchoSuppressor.shouldSuppress(text)) {
                            AppLogger.d(TAG) { "Text suppressed by EchoSuppressor (remote echo): ${LogSanitizer.sanitize(TAG, text)}" }
                        } else {
                            AppLogger.i(TAG, "Legitimately read text via Activity focus: ${LogSanitizer.sanitize(TAG, text)}")
                            val intent = Intent(ACTION_CLIPBOARD_DATA).apply {
                                `package` = packageName
                                putExtra(EXTRA_TEXT, text)
                            }
                            sendBroadcast(intent)
                        }
                    }
                }
            } else {
                AppLogger.d(TAG) { "No clip data available even with focus" }
            }
        } catch (e: Exception) {
            AppLogger.e(TAG, "Error reading primary clip", e)
        } finally {
            safeFinish()
        }
    }

    private fun safeFinish() {
        hasHandled = true
        watchdogHandler.removeCallbacksAndMessages(null)
        ClipboardSentinel.isReaderLaunching.set(false)
        if (!isFinishing) {
            finishAndRemoveTask()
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
