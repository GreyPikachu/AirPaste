package com.example.airpaste

import android.content.Context
import android.content.Intent
import android.util.Log
import java.io.BufferedReader
import java.io.InputStreamReader
import kotlin.concurrent.thread

class LogcatWatcher(
    private val context: Context
) {
    companion object {
        private const val TAG = "LogcatWatcher"
        private const val TARGET_LOG = "Denying clipboard access to com.example.airpaste"
        private const val DEBOUNCE_MS = 1000L
    }

    private var process: Process? = null
    private var isRunning = false
    private var lastTriggerTime = 0L

    fun start() {
        if (isRunning) return
        isRunning = true

        thread(start = true, name = "LogcatWatcherThread") {
            Log.d(TAG, "Starting logcat watcher with debounce and auto-reconnect...")
            while (isRunning) {
                try {
                    val command = arrayOf("logcat", "-T", "1", "-b", "system", "-v", "raw")
                    process = Runtime.getRuntime().exec(command)
                    
                    val reader = BufferedReader(InputStreamReader(process?.inputStream))
                    
                    while (isRunning) {
                        val line = reader.readLine() ?: break
                        if (line.contains(TARGET_LOG)) {
                            val currentTime = System.currentTimeMillis()
                            if (currentTime - lastTriggerTime > DEBOUNCE_MS) {
                                lastTriggerTime = currentTime
                                Log.i(TAG, "Caught system denial! Sending trigger broadcast.")
                                sendTriggerBroadcast()
                            } else {
                                Log.d(TAG, "Ignoring duplicate log trigger (debounce)")
                            }
                        }
                    }
                } catch (e: Exception) {
                    Log.e(TAG, "Logcat watcher stream error", e)
                } finally {
                    process?.destroy()
                    process = null
                }

                if (isRunning) {
                    Log.w(TAG, "Logcat process stream terminated unexpectedly. Reconnecting in 2000ms...")
                    try {
                        Thread.sleep(2000)
                    } catch (e: InterruptedException) {
                        break
                    }
                }
            }
            Log.d(TAG, "Logcat watcher thread exited gracefully.")
        }
    }

    private fun sendTriggerBroadcast() {
        val intent = Intent(ClipboardSentinel.ACTION_TRIGGER_READER).apply {
            `package` = context.packageName
        }
        context.sendBroadcast(intent)
    }

    fun stop() {
        isRunning = false
        process?.destroy()
        process = null
        Log.d(TAG, "Logcat watcher stopped.")
    }
}
