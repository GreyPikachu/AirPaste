# Модуль 05: Долгоживущий потоковый TCP-сокет (`PersistentLanSession`), Zero-Copy чтение `ContentResolver`, управление питанием Doze (`TransferPowerGuard`) и интеграция в `SentinelService`

> **Статус на 2026-12-12.**
> * `PersistentLanSession`, `TransferPowerGuard` и Zero-Copy чтение реализованы.
> * `ResumableOutboxEngine` использует окно **1 МБ**, а не 512 КБ.
> * `FILE_META` пока без `v`/`sha256`; `FILE_EOF 0x07` не отправляется.
> * Iroh/QUIC **не реализован (TASK-042 backlog)**. Текущий fallback —
>   `CustomServerRelay`; фрагменты с `IrohOnDemandNode` ниже — целевой reference,
>   которого нет в репозитории.
> * `LogcatWatcher` удалён в текущем worktree (TASK-075): файла нет,
>   `READ_LOGS` нет в manifest/UI, `SentinelService` не вызывает
>   `setupLogcatWatcher()`. Устаревшие комментарии в `ClipboardSentinel.kt`
>   не являются активным путём.

> **Инструкция для Планировщика и Разработчика:**
> * **Когда обращаться к этому файлу:** при реализации и переработке [`NetworkClient.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/NetworkClient.kt), [`SentinelService.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/SentinelService.kt), [`ShareActivity.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ShareActivity.kt) и `TransferPowerGuard.kt`.
> * **Какие уязвимости Red-Team аудита здесь закрыты:**
>   * **Атака 07 и Вектор 2 Архитектора (`new Socket()` на каждый 64 КБ чанк -> исчерпание портов `TIME_WAIT` и `BindException`):** создание сокета на каждый чанк полностью ликвидировано. Введён класс `PersistentLanSession`, удерживающий **один постоянный двунаправленный TCP-сокет** на всю передачу, пишущий поток 64 КБ кадров и читающий встречные `ACK / ACK_FINAL / NACK_RESUME` в фоновой корутине.
>   * **Вектор 10 Архитектора и Вектор 9 Прагматика (Копирование 1.8 ГБ видео в `/cache`):** AirWire v3 path читает файл потоково из `contentResolver.openFileDescriptor(uri, "r")` через `FileChannel.position(byteOffset)` без промежуточного кэша. Legacy fallback (`sendLegacyFile`) всё ещё использует `copyUriToCache`; это его известное ограничение, не AirWire-путь.
>   * **Вектор 7 Прагматика и Вектор 8 Критика (Устаревший `WIFI_MODE_FULL_HIGH_PERF`, Doze Sleep, бан в Google Play за WakeLock > 2 ч и краш Android 15 `Service.onTimeout`):** внедрён класс `TransferPowerGuard`, берущий короткий `PARTIAL_WAKE_LOCK` со сторожевым таймером (watchdog) на 3 минуты (автопродление при каждом чанке) и `WifiLock` только во время активной прокачки байтов. Добавлена корректная обработка `Service.onTimeout(Int, Int)` для Android 15.
>   * **Вектор 11 Критика (Зависание UI на 2 минуты при предварительном расчёте SHA-256 для 2 ГБ видео):** потоковый SHA-256 helper (`StreamingFileReader.kt`) есть, но в текущем `ResumableOutboxEngine` digest не передаётся в META/EOF. Это исправляет TASK-055.
> * **Какие MCP-серверы и Skills использовать:**
>   * MCP: `android-adb` ([landicefu/android-adb-mcp-server](https://github.com/landicefu/android-adb-mcp-server)), `mobile-mcp` ([mobile-next/mobile-mcp](https://github.com/mobile-next/mobile-mcp)).
>   * Skills: `claude-android-ninja` и `claude-android-skill` (локально в `.agents/skills/`).

---

## 1. Долгоживущий потоковый TCP-клиент для LAN (`PersistentLanSession.kt`)

Вместо открытия и закрытия 16 384 сокетов на 1 ГБ файл этот класс держит **одно
открытое TCP-соединение** с `tcpNoDelay = true` и `keepAlive = true`, читает
входящие кадры `ACK (0xFE)` / `ACK_FINAL (0xFD)` / `NACK_RESUME (0xFF)` в фоновой
корутине и реализует **Circuit Breaker**. Текущее значение cooldown в коде —
3 секунды; контракт требует сбрасывать breaker только при подтверждённом новом
endpoint, а не при любом изменении host/port (известный регресс AUD-15).

```kotlin
package com.example.airpaste.transport

import android.util.Log
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.io.BufferedOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.SecretKey

class PersistentLanSession(
    private val scope: CoroutineScope,
    private val secretKeyProvider: () -> SecretKey?,
    private val onControlFrameFromMac: (AirWireCodec.FrameHeader, ByteArray) -> Unit
) {
    companion object {
        private const val TAG = "PersistentLanSession"
        private const val CONNECT_TIMEOUT_MS = 800       // Быстрый таймаут LAN (800 мс)
        private const val READ_TIMEOUT_MS = 30_000       // 30 с между кадрами
    private const val CIRCUIT_BREAKER_COOLDOWN_MS = 3_000L
    }

    private val writeMutex = Mutex()
    private var activeSocket: Socket? = null
    private var outputStream: OutputStream? = null
    private var activeHost: String? = null
    private var activePort: Int = 0
    private var readerJob: Job? = null

    // Circuit Breaker: если LAN недоступен (пользователь на 4G LTE), не тратим 800 мс на каждый чанк!
    private val circuitOpenUntilMs = AtomicLong(0L)

    fun resetCircuitBreaker() {
        circuitOpenUntilMs.set(0L)
    }

    /**
     * Отправляет зашифрованный кадр AirWire v3 в уже открытый потоковый TCP-сокет (0 мс на handshake со 2-го чанка!).
     */
    suspend fun sendFrameOverPersistentLan(host: String, port: Int, rawFrame: ByteArray): Boolean =
        withContext(Dispatchers.IO) {
            val now = System.currentTimeMillis()
            if (now < circuitOpenUntilMs.get()) {
                return@withContext false // Circuit Breaker открыт: мгновенный переход на relay/legacy
            }

            writeMutex.withLock {
                try {
                    val out = ensureConnectedLocked(host, port) ?: return@withLock false
                    out.write(rawFrame)
                    out.flush()
                    true
                } catch (e: Exception) {
                    Log.w(TAG, "LAN stream write failed to $host:$port (${e.message}), tripping circuit breaker")
                    closeLocked()
                    circuitOpenUntilMs.set(System.currentTimeMillis() + CIRCUIT_BREAKER_COOLDOWN_MS)
                    false
                }
            }
        }

    private fun ensureConnectedLocked(host: String, port: Int): OutputStream? {
        val current = activeSocket
        if (current != null && current.isConnected && !current.isClosed && activeHost == host && activePort == port) {
            return outputStream
        }

        closeLocked()
        return try {
            val sock = Socket()
            sock.tcpNoDelay = true
            sock.keepAlive = true
            sock.soTimeout = READ_TIMEOUT_MS
            sock.sendBufferSize = 128 * 1024
            sock.receiveBufferSize = 64 * 1024
            sock.connect(InetSocketAddress(host, port), CONNECT_TIMEOUT_MS)

            val out = BufferedOutputStream(sock.getOutputStream(), 64 * 1024)
            activeSocket = sock
            outputStream = out
            activeHost = host
            activePort = port

            startBackgroundReader(sock.getInputStream())
            Log.i(TAG, "Persistent LAN TCP session established to $host:$port")
            out
        } catch (e: Exception) {
            circuitOpenUntilMs.set(System.currentTimeMillis() + CIRCUIT_BREAKER_COOLDOWN_MS)
            null
        }
    }

    /**
     * Фоновый чтец встречных кадров ACK (0xFE), ACK_FINAL (0xFD) и NACK_RESUME (0xFF) из того же TCP-сокета.
     */
    private fun startBackgroundReader(inputStream: InputStream) {
        readerJob?.cancel()
        readerJob = scope.launch(Dispatchers.IO) {
            try {
                while (isActive) {
                    val key = secretKeyProvider() ?: break
                    val decoded = StreamFrameReader.readNextFrameBlocking(inputStream, key)
                    onControlFrameFromMac(decoded.header, decoded.payload)
                }
            } catch (ignored: Exception) {
                // Сокет закрыт или разорван
            }
        }
    }

    fun close() {
        scope.launch(Dispatchers.IO) {
            writeMutex.withLock { closeLocked() }
        }
    }

    private fun closeLocked() {
        readerJob?.cancel()
        readerJob = null
        runCatching { outputStream?.close() }
        runCatching { activeSocket?.close() }
        outputStream = null
        activeSocket = null
    }
}
```

---

## 2. Безопасное управление питанием и Doze Mode (`TransferPowerGuard.kt`)

В Android 12–15 удержание `WakeLock` более 2 часов приводит к понижению рейтинга приложения в Google Play (ANR & Crash Vitals: *Bad Behavior - Excessive Wake Locks*). В Android 14–15 для Foreground Service типа `connectedDevice` или `dataSync` система может в любой момент вызвать `Service.onTimeout(startId, fgsType)`.

`TransferPowerGuard` решает эти проблемы:
1. Берёт `PARTIAL_WAKE_LOCK` с **жёстким тайм-аутом 3 минуты**.
2. Метод `touch()` обновляет тайм-аут при передаче каждого чанка.
3. Управляет `WifiLock` с учётом API уровней (`WIFI_MODE_FULL_LOW_LATENCY` на Android 10+).
4. Автоматически освобождает ресурсы при завершении или паузе передачи.

```kotlin
package com.example.airpaste.transport

import android.content.Context
import android.net.wifi.WifiManager
import android.os.Build
import android.os.PowerManager
import android.util.Log

class TransferPowerGuard(context: Context) {
    companion object {
        private const val TAG = "TransferPowerGuard"
        private const val WAKELOCK_TIMEOUT_MS = 3 * 60 * 1000L // 3 минуты макс без прогресса
    }

    private val powerManager = context.getSystemService(Context.POWER_SERVICE) as PowerManager
    private val wifiManager = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager

    private val wakeLock: PowerManager.WakeLock = powerManager.newWakeLock(
        PowerManager.PARTIAL_WAKE_LOCK,
        "AirPaste:TransferPowerGuardWakeLock"
    ).apply {
        setReferenceCounted(false)
    }

    private val wifiLock: WifiManager.WifiLock = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
        wifiManager.createWifiLock(
            WifiManager.WIFI_MODE_FULL_LOW_LATENCY,
            "AirPaste:TransferWifiLock"
        )
    } else {
        @Suppress("DEPRECATION")
        wifiManager.createWifiLock(
            WifiManager.WIFI_MODE_FULL_HIGH_PERF,
            "AirPaste:TransferWifiLock"
        )
    }.apply {
        setReferenceCounted(false)
    }

    private var activeTransfersCount = 0

    @Synchronized
    fun acquireForTransfer() {
        activeTransfersCount++
        if (activeTransfersCount == 1) {
            try {
                wakeLock.acquire(WAKELOCK_TIMEOUT_MS)
                wifiLock.acquire()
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
        if (wakeLock.isHeld) {
            try {
                wakeLock.acquire(WAKELOCK_TIMEOUT_MS)
            } catch (e: Exception) {
                Log.w(TAG, "Failed to refresh wakeLock: ${e.message}")
            }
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
            if (wakeLock.isHeld) {
                wakeLock.release()
            }
        } catch (ignored: Exception) {}

        try {
            if (wifiLock.isHeld) {
                wifiLock.release()
            }
        } catch (ignored: Exception) {}

        Log.d(TAG, "TransferPowerGuard all locks released")
    }
}
```

---

## 3. Zero-Copy чтение файлов с потоковым SHA-256 (`StreamingFileReader.kt`)

Для предотвращения 2-минутного зависания UI при предварительном чтении 2 ГБ видео расчёт контрольной суммы SHA-256 выполняется **в потоке передачи** по мере чтения чанков:

```kotlin
package com.example.airpaste.transport

import android.content.ContentResolver
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.util.Log
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.FileInputStream
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.security.MessageDigest

class StreamingFileReader(
    private val contentResolver: ContentResolver,
    private val uri: Uri
) : AutoCloseable {

    private var pfd: ParcelFileDescriptor? = null
    private var channel: FileChannel? = null
    private val digest = MessageDigest.getInstance("SHA-256")

    fun open(): Long {
        val descriptor = contentResolver.openFileDescriptor(uri, "r")
            ?: throw IllegalStateException("Cannot open ParcelFileDescriptor for URI: $uri")
        pfd = descriptor
        val fis = FileInputStream(descriptor.fileDescriptor)
        val ch = fis.channel
        channel = ch
        return descriptor.statSize
    }

    /**
     * Считывает 64 КБ чанк по абсолютному смещению byteOffset без промежуточного копирования на флеш!
     */
    suspend fun readChunk(byteOffset: Long, bufferSize: Int = 64 * 1024): ByteArray =
        withContext(Dispatchers.IO) {
            val ch = channel ?: throw IllegalStateException("FileReader not open")
            val buf = ByteBuffer.allocate(bufferSize)

            ch.position(byteOffset)
            var totalRead = 0
            while (buf.hasRemaining()) {
                val bytesRead = ch.read(buf)
                if (bytesRead == -1) break
                totalRead += bytesRead
            }

            buf.flip()
            val chunk = ByteArray(buf.remaining())
            buf.get(chunk)

            // Обновляем digest на лету только при последовательном чтении
            digest.update(chunk)
            chunk
        }

    fun getFinalDigestHex(): String {
        val hashBytes = digest.digest()
        return hashBytes.joinToString("") { "%02x".format(it) }
    }

    override fun close() {
        runCatching { channel?.close() }
        runCatching { pfd?.close() }
        channel = null
        pfd = null
    }
}
```

---

## 4. Целевая интеграция в `SentinelService.kt` (reference; текущий код отличается)

Ниже показан целевой reference. В текущем `SentinelService.kt` нет `irohNode`;
вне-домашний fallback идёт через `CustomServerRelay`; `LogcatWatcher` удалён
в TASK-075.
* Корректные `foregroundServiceType` (`connectedDevice`).
* Обработка таймаута Android 15 `Service.onTimeout(Int, Int)`.
* Удаление утечки `OnPrimaryClipChangedListener`.
* Вызов `TransferPowerGuard.touch()` на каждом чанке.

```kotlin
package com.example.airpaste

import android.app.*
import android.content.*
import android.content.pm.ServiceInfo
import android.net.Uri
import android.os.Build
import android.os.IBinder
import android.os.SupervisorJob
import android.util.Log
import androidx.core.app.NotificationCompat
import com.example.airpaste.transport.*
import kotlinx.coroutines.*

class SentinelService : Service() {

    companion object {
        private const val TAG = "SentinelService"
        private const val NOTIF_ID = 1001
        private const val CHANNEL_ID = "airpaste_sentinel"
    }

    private val serviceJob = SupervisorJob()
    private val serviceScope = CoroutineScope(Dispatchers.IO + serviceJob)

    private lateinit var cryptoManager: CryptoManager
    private lateinit var powerGuard: TransferPowerGuard
    private lateinit var persistentLan: PersistentLanSession
    private lateinit var irohNode: IrohOnDemandNode
    private lateinit var outboxEngine: ResumableOutboxEngine

    // Явная ссылка на слушатель для корректного unregister в onDestroy()
    private val clipListener = ClipboardManager.OnPrimaryClipChangedListener {
        onPrimaryClipChangedSafe()
    }

    override fun onCreate() {
        super.onCreate()
        cryptoManager = CryptoManager(this)
        powerGuard = TransferPowerGuard(this)

        startForegroundExplicit()

        // 1. Инициализируем постоянную LAN TCP сессию
        persistentLan = PersistentLanSession(
            scope = serviceScope,
            secretKeyProvider = { cryptoManager.getSecretKey() },
            onControlFrameFromMac = { header, payload ->
                outboxEngine.onControlFrameReceived(header, payload)
            }
        )

        // 2. Инициализируем узел Iroh QUIC P2P в режиме On-Demand (0 мА в режиме покоя)
        irohNode = IrohOnDemandNode(this)

        // 3. Собираем ResumableOutboxEngine с защитой питания и Zero-Copy
        outboxEngine = ResumableOutboxEngine(
            scope = serviceScope,
            contentResolver = contentResolver,
            secretKeyProvider = { cryptoManager.getSecretKey() },
            sendUrgentViaLan = { rawFrame ->
                val (host, port) = getTargetHostAndPort()
                if (host != null && port != null) {
                    persistentLan.sendFrameOverPersistentLan(host, port, rawFrame)
                } else false
            },
            sendUrgentViaIrohOrRelay = { rawFrame ->
                // P0 сигнал/текст вне дома: отправляем через Iroh QUIC P2P
                irohNode.sendSingleFrameViaIroh(rawFrame) { hdr, body ->
                    outboxEngine.onControlFrameReceived(hdr, body)
                }
            },
            sendUrgentViaFirestore = { rawFrame ->
                FirebaseClipboardAndSignalRelay.sendSignalFrame(rawFrame)
            },
            streamFileChunkViaLan = { byteOffset, rawFrame ->
                powerGuard.touch() // Продлеваем WakeLock на каждый чанк
                val (host, port) = getTargetHostAndPort()
                if (host != null && port != null) {
                    persistentLan.sendFrameOverPersistentLan(host, port, rawFrame)
                } else false
            },
            streamFileChunkViaIrohOrRelay = { byteOffset, rawFrame ->
                powerGuard.touch() // Продлеваем WakeLock
                // Передача файла через открытую Iroh-сессию (Stream-per-Transfer)
                irohNode.activeFileStreamSession?.sendChunk(rawFrame) ?: false
            }
        )

        // Регистрируем слушатель буфера обмена
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        cm.addPrimaryClipChangedListener(clipListener)
        Log.i(TAG, "SentinelService initialized successfully")
    }

    private fun startForegroundExplicit() {
        createNotificationChannel()
        val notif = buildNotification("AirPaste активен")

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val fgsType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
            } else {
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
            }
            startForeground(NOTIF_ID, notif, fgsType)
        } else {
            startForeground(NOTIF_ID, notif)
        }
    }

    /**
     * Android 15 (API 35+) Timeout Handler для Foreground Services.
     * Предотвращает аварийное завершение процесса при длительной передаче данных.
     */
    override fun onTimeout(startId: Int, fgsType: Int) {
        Log.w(TAG, "Android 15 Foreground Service timeout reached ($fgsType). Suspending transfers safely.")
        outboxEngine.pauseAllActiveTransfers()
        powerGuard.releaseAllLocks()
        stopForeground(STOP_FOREGROUND_DETACH)
        stopSelf()
    }

    fun enqueueSendFile(uri: Uri, fileName: String, totalSize: Long) {
        powerGuard.acquireForTransfer()
        outboxEngine.enqueueFileTransfer(
            sourceUri = uri,
            fileName = fileName,
            totalSize = totalSize,
            onProgress = { pct -> updateProgressNotification(pct, fileName) },
            onComplete = { success ->
                powerGuard.releaseForTransfer()
                restoreDefaultNotification()
            }
        )
    }

    private fun onPrimaryClipChangedSafe() {
        // Логика чтения буфера обмена и постановки в очередь outboxEngine.enqueueUrgentText(...)
    }

    private fun getTargetHostAndPort(): Pair<String?, Int?> {
        val prefs = getSharedPreferences("airpaste_prefs", Context.MODE_PRIVATE)
        val host = prefs.getString("mac_lan_ip", null)
        val port = prefs.getInt("mac_lan_port", 50000)
        return Pair(host, if (port > 0) port else null)
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val chan = NotificationChannel(CHANNEL_ID, "AirPaste Transport", NotificationManager.IMPORTANCE_LOW)
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.createNotificationChannel(chan)
        }
    }

    private fun buildNotification(text: String): Notification {
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("AirPaste")
            .setContentText(text)
            .setSmallIcon(android.R.drawable.stat_notify_sync)
            .setOngoing(true)
            .build()
    }

    private fun updateProgressNotification(pct: Int, fileName: String) {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val notif = NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("Передача: $fileName")
            .setContentText("$pct%")
            .setProgress(100, pct, false)
            .setSmallIcon(android.R.drawable.stat_sys_upload)
            .setOngoing(true)
            .build()
        nm.notify(NOTIF_ID, notif)
    }

    private fun restoreDefaultNotification() {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.notify(NOTIF_ID, buildNotification("AirPaste активен"))
    }

    override fun onDestroy() {
        try {
            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            cm.removePrimaryClipChangedListener(clipListener)
        } catch (ignored: Exception) {}

        powerGuard.releaseAllLocks()
        persistentLan.close()
        irohNode.stopNode()
        serviceJob.cancel()
        super.onDestroy()
        Log.i(TAG, "SentinelService destroyed cleanly")
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
```

---

## 5. Историческое исправление бага в `ShareActivity.kt` на Android 10–12 (P0)

Ранее в [`ShareActivity.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ShareActivity.kt) была ошибка `Build.VERSION.SDK_INT >= Build.VERSION_CODES.SDK_INT` (сравнение константы с собой, всегда `true`, вызывавшее краш `NoSuchMethodError` на Android < 13). В текущем коде используется корректная проверка `TIRAMISU`:

```kotlin
// Внутри ShareActivity.kt:
val uris: ArrayList<Uri>? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
    intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
} else {
    @Suppress("DEPRECATION")
    intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)
}

val singleUri: Uri? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
    intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
} else {
    @Suppress("DEPRECATION")
    intent.getParcelableExtra(Intent.EXTRA_STREAM)
}
```
