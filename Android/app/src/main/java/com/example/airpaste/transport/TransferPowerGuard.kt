package com.example.airpaste.transport

import android.content.Context
import android.net.wifi.WifiManager
import android.os.Build
import android.os.PowerManager
import android.util.Log

/**
 * Сторожевой менеджер питания и Doze Mode для фоновых передач AirWire v3.
 *
 * Архитектурные свойства:
 * 1. Захватывает PARTIAL_WAKE_LOCK с жестким таймаутом 3 минуты (защита от бана в Google Play за вечный WakeLock).
 * 2. Метод touch() продлевает таймаут на 3 минуты при успешной прокачке каждого 64 КБ чанка.
 * 3. Использует энергоэффективный WIFI_MODE_FULL_LOW_LATENCY на Android 10+ (API 29+).
 * 4. Полный сброс блокировок при завершении всех передач или вызове Service.onTimeout.
 */
class TransferPowerGuard(context: Context? = null) {
    companion object {
        private const val TAG = "TransferPowerGuard"
        const val WAKELOCK_TIMEOUT_MS = 3 * 60 * 1000L // 3 минуты макс без прогресса
    }

    private val powerManager = try {
        context?.getSystemService(Context.POWER_SERVICE) as? PowerManager
    } catch (e: Exception) {
        null
    }

    private val wifiManager = try {
        context?.applicationContext?.getSystemService(Context.WIFI_SERVICE) as? WifiManager
    } catch (e: Exception) {
        null
    }

    private val wakeLock: PowerManager.WakeLock? = try {
        powerManager?.newWakeLock(
            PowerManager.PARTIAL_WAKE_LOCK,
            "AirPaste:TransferPowerGuardWakeLock"
        )?.apply {
            setReferenceCounted(false)
        }
    } catch (e: Exception) {
        Log.w(TAG, "Failed to create wakeLock: ${e.message}")
        null
    }

    private val wifiLock: WifiManager.WifiLock? = try {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            wifiManager?.createWifiLock(
                WifiManager.WIFI_MODE_FULL_LOW_LATENCY,
                "AirPaste:TransferWifiLock"
            )
        } else {
            @Suppress("DEPRECATION")
            wifiManager?.createWifiLock(
                WifiManager.WIFI_MODE_FULL_HIGH_PERF,
                "AirPaste:TransferWifiLock"
            )
        }?.apply {
            setReferenceCounted(false)
        }
    } catch (e: Exception) {
        Log.w(TAG, "Failed to create wifiLock: ${e.message}")
        null
    }

    private var activeTransfersCount = 0

    val currentActiveTransfers: Int
        @Synchronized get() = activeTransfersCount

    val isWakeLockHeld: Boolean
        get() = wakeLock?.isHeld == true

    val isWifiLockHeld: Boolean
        get() = wifiLock?.isHeld == true

    @Synchronized
    fun acquireForTransfer() {
        activeTransfersCount++
        if (activeTransfersCount == 1) {
            try {
                wakeLock?.acquire(WAKELOCK_TIMEOUT_MS)
                wifiLock?.acquire()
                Log.d(TAG, "TransferPowerGuard locks acquired (activeTransfers=1)")
            } catch (e: Exception) {
                Log.w(TAG, "Failed to acquire locks: ${e.message}")
            }
        }
    }

    /**
     * Вызывается при успешной отправке/приёме каждого 64 КБ чанка — продлевает жизнь WakeLock на 3 мин.
     */
    @Synchronized
    fun touch() {
        try {
            if (wakeLock?.isHeld == true) {
                wakeLock.acquire(WAKELOCK_TIMEOUT_MS)
            }
        } catch (e: Exception) {
            Log.w(TAG, "Failed to refresh wakeLock: ${e.message}")
        }
    }

    @Synchronized
    fun releaseForTransfer() {
        if (activeTransfersCount > 0) {
            activeTransfersCount--
        }
        if (activeTransfersCount == 0) {
            releaseAllLocks()
        }
    }

    @Synchronized
    fun releaseAllLocks() {
        activeTransfersCount = 0
        try {
            if (wakeLock?.isHeld == true) {
                wakeLock.release()
            }
        } catch (ignored: Exception) {}

        try {
            if (wifiLock?.isHeld == true) {
                wifiLock.release()
            }
        } catch (ignored: Exception) {}

        Log.d(TAG, "TransferPowerGuard all locks released")
    }
}
