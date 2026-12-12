package com.example.airpaste

import android.accessibilityservice.AccessibilityService
import android.content.BroadcastReceiver
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import java.util.concurrent.atomic.AtomicBoolean

/*
 * ====================================================================================================
 * СИНХРОНИЗАЦИЯ ТЕКСТА НА ANDROID 10+ ЧЕРЕЗ ACCESSIBILITY SERVICE
 * ====================================================================================================
 * Начиная с Android 10 фоновым службам системно запрещено свободно читать буфер обмена.
 * Рабочий путь использует только AccessibilityService, без мониторинга системного лога
 * и дополнительных разрешений:
 * 1. ClipboardSentinel (AccessibilityService) слушает AccessibilityEvent о нажатиях,
 *    контекстных меню и уведомлениях и распознаёт действия копирования.
 * 2. После короткой задержки он запускает прозрачную ClipboardReaderActivity.
 * 3. ClipboardReaderActivity получает фокус окна, читает ClipboardManager и отправляет
 *    ACTION_CLIPBOARD_DATA в SentinelService.
 * 4. SentinelService доставляет текст на Mac через AirWire.
 *
 * Дополнительно OnPrimaryClipChangedListener (bait) обрабатывает копирование внутри
 * самого приложения, а ACTION_TRIGGER_READER — внутренний триггер от SentinelService.
 * Внешнего мониторинга системного лога нет.
 * ====================================================================================================
 */
class ClipboardSentinel : AccessibilityService() {

    companion object {
        private const val TAG = "ClipboardSentinel"
        const val ACTION_TRIGGER_READER = "com.example.airpaste.TRIGGER_READER"

        // Атомарный предохранитель для предотвращения шторма повторных запусков Activity
        val isReaderLaunching = AtomicBoolean(false)
    }

    private var clipboardManager: ClipboardManager? = null
    private var baitClipListener: ClipboardManager.OnPrimaryClipChangedListener? = null
    private var lastWatchdogCheck = 0L
    private var lastLaunchTime = 0L
    private val mainHandler = Handler(Looper.getMainLooper())
    private val scheduledReaderLaunch = Runnable { launchReader() }

    private val triggerReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action == ACTION_TRIGGER_READER) {
                Log.i(TAG, ">>> ACTION_TRIGGER_READER received from internal trigger! Launching reader... <<<")
                launchReader()
            }
        }
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        Log.i(TAG, "Accessibility Service Connected — Initializing Clipboard Pipeline")
        clipboardManager = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
        
        // Гарантируем, что SentinelService жив
        ensureSentinelServiceAlive()

        // Регистрируем слушатель для копирования внутри самого приложения (Bait Listener).
        // В фоне копирования из других приложений обрабатываются через AccessibilityEvent выше.
        baitClipListener = ClipboardManager.OnPrimaryClipChangedListener {
            Log.d(TAG, "Bait clipListener triggered directly (if in-app)")
            launchReader()
        }
        try {
            clipboardManager?.addPrimaryClipChangedListener(baitClipListener)
            Log.i(TAG, "Bait OnPrimaryClipChangedListener registered successfully")
        } catch (e: Exception) {
            Log.w(TAG, "Failed to register bait clip listener: ${e.message}")
        }

        // Регистрируем приёмник внутренних триггеров от SentinelService.
        val filter = IntentFilter(ACTION_TRIGGER_READER)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(triggerReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(triggerReceiver, filter)
        }
        Log.i(TAG, "ACTION_TRIGGER_READER BroadcastReceiver registered successfully")
    }

    private fun launchReader() {
        val now = SystemClock.elapsedRealtime()
        if (now - lastLaunchTime < 350L) {
            Log.d(TAG, "Reader Activity launched recently (${now - lastLaunchTime}ms), skipping duplicate")
            return
        }

        if (!isReaderLaunching.compareAndSet(false, true)) {
            Log.d(TAG, "Reader Activity is already launching, ignoring duplicate event")
            return
        }
        lastLaunchTime = now

        // Предохранительный таймаут на сброс флага (если Activity не смогла запуститься)
        mainHandler.postDelayed({
            isReaderLaunching.set(false)
        }, 1200L)

        try {
            val intent = Intent(this, ClipboardReaderActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                addFlags(Intent.FLAG_ACTIVITY_NO_ANIMATION)
                addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP)
            }
            startActivity(intent)
            Log.i(TAG, "startActivity(ClipboardReaderActivity) dispatched successfully from AccessibilityService")
        } catch (e: Exception) {
            isReaderLaunching.set(false)
            Log.e(TAG, "Failed to launch ClipboardReaderActivity (check 'Display pop-up windows in background' permission on Xiaomi/MIUI)", e)
        }
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null) return

        val now = SystemClock.elapsedRealtime()
        if (now - lastWatchdogCheck > 15_000L) {
            lastWatchdogCheck = now
            ensureSentinelServiceAlive()
        }

        when (event.eventType) {
            AccessibilityEvent.TYPE_VIEW_CLICKED,
            AccessibilityEvent.TYPE_VIEW_CONTEXT_CLICKED,
            AccessibilityEvent.TYPE_NOTIFICATION_STATE_CHANGED -> {
                if (isCopyAction(event)) {
                    Log.i(TAG, ">>> Native Accessibility Copy Trigger detected! type=${event.eventType}, text=${event.text} <<<")
                    // Небольшая задержка 120 мс, чтобы приложение успело записать данные в ClipboardManager
                    mainHandler.removeCallbacks(scheduledReaderLaunch)
                    mainHandler.postDelayed(scheduledReaderLaunch, 120L)
                }
            }
        }
    }

    private fun isCopyAction(event: AccessibilityEvent): Boolean {
        // 1. Проверка текста кликнутого элемента или тоста
        for (item in event.text) {
            val textStr = item?.toString()?.lowercase() ?: continue
            if (textStr.contains("копир") || textStr.contains("скопир") || 
                textStr.contains("copy") || textStr.contains("буфер") || textStr.contains("clipboard")) {
                return true
            }
        }

        // 2. Проверка описания контента (Content Description)
        val contentDesc = event.contentDescription?.toString()?.lowercase()
        if (contentDesc != null && (contentDesc.contains("копир") || contentDesc.contains("copy") || contentDesc.contains("буфер"))) {
            return true
        }

        // 3. Проверка ID ресурса кнопки
        try {
            val source = event.source
            if (source != null) {
                val viewId = source.viewIdResourceName?.lowercase()
                if (viewId != null && (viewId.contains("copy") || viewId.contains("clipboard"))) {
                    return true
                }
                val nodeText = source.text?.toString()?.lowercase()
                if (nodeText != null && (nodeText.contains("копир") || nodeText.contains("copy"))) {
                    return true
                }
                val nodeDesc = source.contentDescription?.toString()?.lowercase()
                if (nodeDesc != null && (nodeDesc.contains("копир") || nodeDesc.contains("copy"))) {
                    return true
                }
            }
        } catch (ignored: Exception) {}

        // 4. Проверка действия ACTION_COPY
        if (event.action == AccessibilityNodeInfo.ACTION_COPY) {
            return true
        }

        return false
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
        Log.w(TAG, "ClipboardSentinel service interrupted")
    }

    override fun onDestroy() {
        super.onDestroy()
        Log.i(TAG, "ClipboardSentinel service destroying...")
        try {
            unregisterReceiver(triggerReceiver)
        } catch (ignored: Exception) {}

        try {
            baitClipListener?.let { clipboardManager?.removePrimaryClipChangedListener(it) }
        } catch (ignored: Exception) {}

        baitClipListener = null
        mainHandler.removeCallbacksAndMessages(null)
        isReaderLaunching.set(false)
    }
}
