package com.example.airpaste

import android.accessibilityservice.AccessibilityService
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.SystemClock
import android.view.accessibility.AccessibilityEvent
import java.util.concurrent.atomic.AtomicBoolean

class ClipboardSentinel : AccessibilityService() {

    companion object {
        private const val TAG = "ClipboardSentinel"
        private const val CLIP_DEBOUNCE_MS = 350L

        // Static guard to prevent Activity Storm and multiple parallel Reader Activity launches
        val isReaderLaunching = AtomicBoolean(false)
    }

    private var clipboardManager: ClipboardManager? = null
    private var clipListener: ClipboardManager.OnPrimaryClipChangedListener? = null
    private var lastClipTime = 0L
    private var lastWatchdogCheck = 0L

    override fun onServiceConnected() {
        super.onServiceConnected()
        AppLogger.i(TAG, "Accessibility Service Connected")
        clipboardManager = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager

        // Ensure SentinelService is alive when accessibility service connects
        ensureSentinelServiceAlive()

        // Register native primary clip change listener
        clipListener = ClipboardManager.OnPrimaryClipChangedListener {
            handlePrimaryClipChanged()
        }
        clipboardManager?.addPrimaryClipChangedListener(clipListener)
        AppLogger.i(TAG, "Direct ClipboardManager listener registered")
    }

    private fun handlePrimaryClipChanged() {
        val now = SystemClock.elapsedRealtime()
        if (now - lastClipTime < CLIP_DEBOUNCE_MS) {
            AppLogger.d(TAG) { "Clip change debounced (${now - lastClipTime}ms < ${CLIP_DEBOUNCE_MS}ms)" }
            return
        }
        lastClipTime = now

        // Check if reader is already running or launching
        if (!isReaderLaunching.compareAndSet(false, true)) {
            AppLogger.d(TAG) { "Reader Activity is already launching, ignoring clip change event" }
            return
        }

        AppLogger.i(TAG, "Primary clip changed natively! Launching ClipboardReaderActivity...")
        launchReader()
    }

    private fun launchReader() {
        try {
            val intent = Intent(this, ClipboardReaderActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                addFlags(Intent.FLAG_ACTIVITY_NO_ANIMATION)
                addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP)
            }
            startActivity(intent)
        } catch (e: Exception) {
            isReaderLaunching.set(false)
            AppLogger.e(TAG, "Failed to launch ClipboardReaderActivity (check background popup permission on Xiaomi)", e)
        }
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        val now = SystemClock.elapsedRealtime()
        if (now - lastWatchdogCheck > 15_000L) {
            lastWatchdogCheck = now
            ensureSentinelServiceAlive()
        }
    }

    private fun ensureSentinelServiceAlive() {
        try {
            val intent = Intent(this, SentinelService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(intent)
            } else {
                startService(intent)
            }
        } catch (e: Exception) {
            AppLogger.e(TAG, "Watchdog: failed to ensure SentinelService alive", e)
        }
    }

    override fun onInterrupt() {
        AppLogger.w(TAG, "Accessibility Service Interrupted")
    }

    override fun onDestroy() {
        super.onDestroy()
        AppLogger.i(TAG, "Accessibility Service Destroyed")
        try {
            clipListener?.let { clipboardManager?.removePrimaryClipChangedListener(it) }
        } catch (e: Exception) {
            // Ignore
        }
        clipListener = null
        isReaderLaunching.set(false)
    }
}
