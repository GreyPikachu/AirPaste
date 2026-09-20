package com.example.airpaste

import android.accessibilityservice.AccessibilityService
import android.content.BroadcastReceiver
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.util.Log
import android.view.accessibility.AccessibilityEvent

class ClipboardSentinel : AccessibilityService() {

    companion object {
        private const val TAG = "ClipboardSentinel"
        const val ACTION_TRIGGER_READER = "com.example.airpaste.TRIGGER_READER"
    }

    private var clipboardManager: ClipboardManager? = null
    
    private val triggerReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action == ACTION_TRIGGER_READER) {
                Log.d(TAG, "Trigger received, launching ClipboardReaderActivity")
                launchReader()
            }
        }
    }

    private var lastWatchdogCheck = 0L

    override fun onServiceConnected() {
        super.onServiceConnected()
        Log.d(TAG, "Accessibility Service Connected")
        clipboardManager = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        
        // Ensure SentinelService is alive when accessibility service connects
        ensureSentinelServiceAlive()

        // We still need the listener to trigger the "Denying clipboard access" log
        clipboardManager?.addPrimaryClipChangedListener {
            Log.d(TAG, "Bait listener triggered in Accessibility Service")
        }

        val filter = IntentFilter(ACTION_TRIGGER_READER)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(triggerReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(triggerReceiver, filter)
        }
    }

    private fun launchReader() {
        try {
            val intent = Intent(this, ClipboardReaderActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                addFlags(Intent.FLAG_ACTIVITY_NO_ANIMATION)
            }
            startActivity(intent)
        } catch (e: Exception) {
            Log.e(TAG, "Failed to launch ClipboardReaderActivity (check background popup permission on Xiaomi)", e)
        }
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        val now = System.currentTimeMillis()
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
            Log.e(TAG, "Watchdog: failed to ensure SentinelService alive", e)
        }
    }

    override fun onInterrupt() {
        Log.d(TAG, "Service Interrupted")
        try {
            unregisterReceiver(triggerReceiver)
        } catch (e: Exception) {
            // Ignore
        }
    }

    override fun onDestroy() {
        super.onDestroy()
        try {
            unregisterReceiver(triggerReceiver)
        } catch (e: Exception) {
            // Ignore
        }
    }
}
