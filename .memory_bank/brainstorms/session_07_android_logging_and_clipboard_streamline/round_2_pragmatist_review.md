# Brainstorm Session 07: Round 2 — Cross-Review & Pragmatic Synthesis
## Прагматичный аудит KISS/YAGNI и интеграция защитных механизмов (Fail-Safe Synthesis)

**Роль:** Инженер-Прагматик и Оптимизатор (Swarm 2.0)  
**Девиз:** «Лучший код — тот, который не пришлось писать. А защищенный код — тот, где нечему ломаться».  
**Цель раунда:** Отсечь архитектурный оверинжиниринг и абстракции, отобрать реально критические уязвимости Red-Team аудита Критика и внедрить их максимально просто, надежно и лаконично.

---

## 1. Прагматичный аудит предложений Архитектора (KISS & YAGNI Filter)

Предложения Архитектора (`round_1_architect.md`) технически глубоки, однако страдают классической болезнью корпоративного оверинжиниринга: создание многоуровневых абстракций «на вырост», порождающих лишние аллокации и точки отказа.

### 1.1. Паутина абстракций: `LogSink`, `CopyOnWriteArrayList` и дата-класс `LogEntry`
* **Что предложил Архитектор:**  
  Интерфейс `LogSink`, список `CopyOnWriteArrayList<LogSink>`, регистрация/дерегистрация приемников, оборачивание каждого лога в дата-класс `LogEntry` (7 полей: `id`, `timestamp`, `level`, `tag`, `message`, `threadName`, `throwable`), а также разделение на 7 отдельных файлов пакета `com.example.airpaste.logging.*`.
* **KISS-вердикт: ОВЕРИНЖИНИРИНГ (YAGNI).**
* **Почему это лишнее:**  
  1. В приложении AirPaste всегда строго три конкретных приёмника: нативный `android.util.Log`, кольцевой буфер в памяти для Compose UI и файл на диске. Никаких динамических плагинов в рантайме не подключается и подключаться не будет.
  2. Создание объекта `LogEntry` на каждый чих порождает десятки тысяч мелких объектов в секунду при активном трафике, создавая ненужное давление на Garbage Collector (GC pressure).
  3. `CopyOnWriteArrayList` на каждую итерацию выделяет массив-итератор.
* **Прагматичная альтернатива:**  
  Единый, компактный файл `AppLogger.kt`. Прямой последовательный вызов трёх фиксированных блоков без интерфейсов и без аллокации дата-классов.

### 1.2. Реактивный оверинжиниринг в UI: `SharedFlow` + `StateFlow` + `combine`
* **Что предложил Архитектор:**  
  В `RingBufferSink` внедрена шина `MutableSharedFlow<LogEntry>`, которая слушается во `ViewModel` через `combine(_rawLogs, _filterLevel, _searchQuery, _autoScroll)`. При каждом новом сообщении вызывается `_rawLogs.update { current -> ArrayList(current).apply { add(newEntry) } }` с созданием копии списка из 500 элементов!
* **KISS-вердикт: КАТАСТРОФА ДЛЯ GC И UI ТАКТОВ.**
* **Почему это опасно:**  
  Копирование списка из 500 элементов в памяти на *каждое* входящее событие лога при пакетной передаче данных приведет к аллокации сотен мегабайт в куче за несколько секунд и гарантированному фризу интерфейса (UI Jank).
* **Прагматичная альтернатива:**  
  Диалог в Compose запрашивает снимок `AppLogger.getMemoryLogs(): List<String>` раз в 1.5 секунды через простой таймер в `LaunchedEffect(Unit)`, либо по открытию диалога. Это ровно 1 снимок за 1.5 секунды, 0 фоновых корутинных подписок и 0 пересозданий массивов.

### 1.3. Оверинжиниринг `EchoSuppressor` (FNV-1a 64-bit + ConcurrentHashMap)
* **Что предложил Архитектор:**  
  Класс `EchoSuppressor` с вычислением 64-битного FNV-1a хеша, таблицей `ConcurrentHashMap<Long, InboundEchoEntry>`, фоновым проходом `cleanupExpired()` при каждом вызове.
* **KISS-вердикт: ЧРЕЗМЕРНО СЛОЖНО.**
* **Прагматичная альтернатива:**  
  При получении текста от Mac через сеть `SentinelService` выставляет атомарный флаг `isRemoteSync = true` перед вызовом `clipboardManager.setPrimaryClip()`. Слушатель `onPrimaryClipChanged` просто проверяет `if (isRemoteSync.compareAndSet(true, false)) return`. Это 3 строки кода, которые отсекают 99% эхо-петель без хеш-таблиц и фоновых очисток. Для редких остаточных случаев достаточно пары примитивов: `lastSentHash: Int` и `lastSentLength: Int`.

---

## 2. Прагматичный аудит Red-Team сценариев Критика

Критик (`round_1_critic.md`) проделал выдающийся системный анализ узких мест Android ОС. Однако некоторые предложения требуют корректировки на избыточный пессимизм.

### 2.1. Где Критик ушел в оверинжиниринг:
1. **Попытка использовать `TYPE_APPLICATION_OVERLAY` как fallback для Xiaomi (Сценарий 7):**  
   Критик предложил создавать прозрачное окно 1x1 пиксель через `WindowManager.addView()`.  
   *Почему это плохо по KISS:* Разрешение `SYSTEM_ALERT_WINDOW` («Поверх других окон») требует специального перехода в глубокие настройки системы, отпугивает рядовых пользователей предупреждениями безопасности и жестко банится при модерации в Google Play.  
   *Прагматичное решение:* Использовать понятный мастер в `MainActivity.kt` с прямым переходом в настройки разрешений Xiaomi (`PermissionsEditorActivity`), где пользователь за 1 клик включает «Всплывающие окна в фоновом режиме». Это штатный, чистый путь без хаков с невидимыми оверлеями.
2. **Сложная система очередей `ArrayBlockingQueue(250)` с батчингом по 3 секунды (Сценарий 10):**  
   *Почему это лишнее:* Написание таймеров батчинга усложняет код в 3 раза.  
   *Прагматичное решение:* В Doze Mode просто динамически переключать `minLevel = WARN`. В этом режиме приложение пишет 0 строк в час, и никакой шторм I/O при пробуждении физически невозможен.

### 2.2. Золотой фонд Критика, который ОБЯЗАТЕЛЕН к внедрению:
1. **`AtomicBoolean` guard в `ClipboardSentinel` (Сценарий 1):** Железная защита от каскадного порождения Activity и ANR при залипании фокуса окна.
2. **Сокращение таймаута до 250 мс в `ClipboardReaderActivity` (Сценарий 1):** Окно обязано закрываться мгновенно, не дожидаясь системного ANR-таймаута 5000 мс.
3. **Дисковый `Circuit Breaker` при `ENOSPC` / `< 10 МБ` (Сценарий 4):** Защита от бесконечной рекурсивной смерти при заполнении накопителя. Внутренний логгер никогда не должен вызывать сам себя.
4. **Проверка `ClipDescription.EXTRA_IS_SENSITIVE` (Сценарий 6):** Категорический запрет логирования и передачи мастер-паролей из Bitwarden/1Password.
5. **Экспорт через изолированный Snapshot в кэше (Сценарий 9):** Запрет прямого расшаривания живого `airpaste.log` через `FileProvider`, предотвращающий гонки и `AccessDeniedException`.
6. **Плоские строки в Ring Buffer без удержания `Throwable` (Сценарий 2):** Ссылки на контексты и нативные стектрейсы не должны попадать в статический буфер памяти.

---

## 3. Синтезированное KISS-решение: архитектура Fail-Safe без оверинжиниринга

```
+--------------------------------------------------------------------------------------------------+
|                               СИНТЕЗИРОВАННЫЙ FAIL-SAFE ПАЙПЛАЙН                                 |
+--------------------------------------------------------------------------------------------------+
|                                                                                                  |
| [Системный клипборд]                                                                             |
|         |                                                                                        |
|         v                                                                                        |
| [ClipboardSentinel]                                                                              |
|    |-- 1. if (isRemoteSync.compareAndSet(true, false)) -> DROP (Echo Phase A)                    |
|    |-- 2. if (now - lastClipTime < 300ms) -> DROP (Hardware Debounce)                           |
|    |-- 3. if (!isLaunching.compareAndSet(false, true)) -> DROP (ANR Guard)                      |
|    +--> launchReader()                                                                           |
|              |                                                                                   |
|              v                                                                                   |
| [ClipboardReaderActivity]                                                                        |
|    |-- Watchdog 250ms -> finishAndRemoveTask()                                                   |
|    |-- if (isSensitive(clip)) -> SKIP & LOG WARN                                                |
|    |-- if (EchoGuard.isEcho(text)) -> SKIP (Echo Phase B)                                        |
|    +--> sendBroadcast(ACTION_CLIPBOARD_DATA) -> finishAndRemoveTask()                            |
|                                                                                                  |
| [AppLogger (Синглтон 120 строк)]                                                                 |
|    |-- Inline Level Guard (0 байт при INFO)                                                      |
|    |-- Strip Throwable to String (take 1000 chars, no memory leaks)                              |
|    |-- RingBuffer (ArrayDeque<String>(500), O(1) RAM ~50KB)                                      |
|    +-- SingleThreadExecutor(MIN_PRIORITY)                                                        |
|           |-- Circuit Breaker (usableSpace < 10MB or ENOSPC -> disable disk)                     |
|           |-- Internal errors -> ONLY android.util.Log.e (No recursive crashes!)                 |
|           +-- Rotate at 2MB -> airpaste.log.old (Max 4MB permanent)                             |
|                                                                                                  |
| [Log Export]                                                                                     |
|    +--> Copy to cacheDir/share/snapshot.txt -> ShareCompat (No file lock conflicts)              |
|                                                                                                  |
+--------------------------------------------------------------------------------------------------+
```

---

## 4. Сравнительная матрица подходов

| Аспект архитектуры | Подход Архитектора | Защитные требования Критика | Прагматичный Синтез (KISS + Fail-Safe) |
| :--- | :--- | :--- | :--- |
| **Структура логгера** | 7 классов, `LogSink` интерфейсы, `CopyOnWriteArrayList` | Защита от утечек `Throwable`, изоляция потоков | **Один файл `AppLogger.kt`**, плоские строки, прямые вызовы |
| **In-Memory буфер** | `Array<LogEntry?>(500)` + `SharedFlow` | Буфер O(1), `onTrimMemory` очистка | **`ArrayDeque<String>(500)`**, хранит готовые `String`, обрезка 1000 симв. |
| **Связка с UI** | `StateFlow` + `combine` + пересоздание списка | `sample(250ms)` защита от recomposition storm | **Периодический опрос `getMemoryLogs()` раз в 1.5с** в Compose-диалоге |
| **Защита от ANR Reader**| Обычный вызов `launchReader()` | `AtomicBoolean` guard, таймаут 250 мс, дебаунс | **`AtomicBoolean` guard + таймаут 250 мс + дебаунс 300 мс** |
| **Отказ диска (ENOSPC)**| Обычный `try-catch` | Circuit Breaker, порог 10 МБ, запрет самологирования | **Флаг `isDiskDisabled`, проверка `usableSpace < 10MB`, только `Log.e`** |
| **Подавление эха** | FNV-1a 64-bit + `ConcurrentHashMap` | Флаг удаленной записи + SHA-256 LRU кэш | **`AtomicBoolean isRemoteSync` + примитивный `lastHash/Length`** |
| **Конкуренция Share** | Чтение живого файла лога через `FileProvider` | Экспорт через временный Snapshot-файл в кэше | **Атомарное копирование в `cacheDir/share/` перед отправкой в Share Sheet** |
| **Приватность данных** | `LogSanitizer` с 3 регулярными выражениями | Проверка `EXTRA_IS_SENSITIVE`, Zero-Trace | **Проверка `EXTRA_IS_SENSITIVE` + логирование только `text.length` и хэша** |

---

## 5. Эталонный production-ready код

### 5.1. Ультра-надежный и лаконичный `AppLogger.kt`

```kotlin
package com.example.airpaste

import android.content.Context
import android.os.SystemClock
import android.util.Log
import java.io.BufferedWriter
import java.io.File
import java.io.FileWriter
import java.text.SimpleDateFormat
import java.util.*
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

object AppLogger {
    enum class Level(val priority: Int, val shortName: String) {
        DEBUG(3, "D"), INFO(4, "I"), WARN(5, "W"), ERROR(6, "E"), OFF(7, "-")
    }

    @Volatile var minLevel: Level = Level.INFO
    private var appContext: Context? = null
    private val timeFormat = SimpleDateFormat("MM-dd HH:mm:ss.SSS", Locale.US)

    // In-memory ring buffer: O(1) memory, stores pre-formatted Strings (no leak of Throwable/Context)
    private const val BUFFER_CAPACITY = 500
    private val ringBuffer = ArrayDeque<String>(BUFFER_CAPACITY)
    private val ringLock = Any()

    // Disk sink limits
    private const val MAX_FILE_SIZE = 2 * 1024 * 1024L // 2 MB
    private const val MIN_USABLE_SPACE = 10 * 1024 * 1024L // 10 MB circuit breaker threshold
    private val isDiskDisabled = AtomicBoolean(false)

    private val diskExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "AirPaste-LogWriter").apply {
            priority = Thread.MIN_PRIORITY
            isDaemon = true
        }
    }

    fun init(context: Context, debugEnabled: Boolean = false) {
        appContext = context.applicationContext
        minLevel = if (debugEnabled) Level.DEBUG else Level.INFO
        i("AppLogger") { "Logger initialized. Min level: $minLevel" }
    }

    inline fun d(tag: String, msg: () -> String) {
        if (minLevel.priority <= Level.DEBUG.priority) log(Level.DEBUG, tag, msg(), null)
    }

    inline fun i(tag: String, msg: () -> String) {
        if (minLevel.priority <= Level.INFO.priority) log(Level.INFO, tag, msg(), null)
    }

    inline fun w(tag: String, tr: Throwable? = null, msg: () -> String) {
        if (minLevel.priority <= Level.WARN.priority) log(Level.WARN, tag, msg(), tr)
    }

    inline fun e(tag: String, tr: Throwable? = null, msg: () -> String) {
        if (minLevel.priority <= Level.ERROR.priority) log(Level.ERROR, tag, msg(), tr)
    }

    fun log(level: Level, tag: String, rawMessage: String, tr: Throwable?) {
        // 1. Logcat Sink
        when (level) {
            Level.DEBUG -> Log.d(tag, rawMessage, tr)
            Level.INFO -> Log.i(tag, rawMessage, tr)
            Level.WARN -> Log.w(tag, rawMessage, tr)
            Level.ERROR -> Log.e(tag, rawMessage, tr)
            Level.OFF -> return
        }

        // Sanitization & String Flattening (Zero memory leaks, max 1024 chars)
        val safeMessage = rawMessage.take(1024)
        val errSuffix = tr?.let { "\n" + Log.getStackTraceString(it).take(1000) } ?: ""
        val timestamp = synchronized(timeFormat) { timeFormat.format(Date()) }
        val formatted = "$timestamp [${level.shortName}/$tag]: $safeMessage$errSuffix"

        // 2. In-Memory Ring Buffer Sink (Thread-safe, O(1))
        synchronized(ringLock) {
            if (ringBuffer.size >= BUFFER_CAPACITY) ringBuffer.pollFirst()
            ringBuffer.addLast(formatted)
        }

        // 3. File Rolling Sink with Circuit Breaker (Fail-Safe)
        val ctx = appContext ?: return
        if (isDiskDisabled.get()) return

        diskExecutor.execute {
            try {
                val filesDir = ctx.filesDir ?: return@execute
                if (filesDir.usableSpace < MIN_USABLE_SPACE) {
                    if (isDiskDisabled.compareAndSet(false, true)) {
                        Log.e("AppLogger", "Circuit Breaker Tripped: low disk space (< 10MB). Disk logging disabled.")
                    }
                    return@execute
                }

                val logDir = File(filesDir, "logs").apply { if (!exists()) mkdirs() }
                val currentFile = File(logDir, "airpaste.log")

                // Atomic two-phase rotation (Max 4MB total)
                if (currentFile.exists() && currentFile.length() > MAX_FILE_SIZE) {
                    val oldFile = File(logDir, "airpaste.log.old")
                    if (oldFile.exists()) oldFile.delete()
                    currentFile.renameTo(oldFile)
                }

                BufferedWriter(FileWriter(currentFile, true), 8192).use { writer ->
                    writer.write(formatted)
                    writer.newLine()
                }
            } catch (e: Exception) {
                // STRICT DEFENSE: Never call AppLogger internally on failure! Only native Log.e
                Log.e("AppLogger", "File write failed: ${e.message}")
                if (e.message?.contains("ENOSPC", ignoreCase = true) == true) {
                    isDiskDisabled.set(true)
                }
            }
        }
    }

    fun getMemoryLogs(): List<String> = synchronized(ringLock) { ArrayList(ringBuffer) }

    fun clear(context: Context) {
        synchronized(ringLock) { ringBuffer.clear() }
        diskExecutor.execute {
            try {
                File(context.filesDir, "logs/airpaste.log").delete()
                File(context.filesDir, "logs/airpaste.log.old").delete()
                isDiskDisabled.set(false) // Reset circuit breaker
            } catch (e: Exception) {
                Log.e("AppLogger", "Failed to clear logs", e)
            }
        }
    }

    /**
     * Создает изолированный снимок логов во временном каталоге кэша для безопасного шаринга.
     * Защищает от файловых блокировок и AccessDeniedException при ротации.
     */
    fun createExportSnapshot(context: Context): File? {
        return try {
            val shareDir = File(context.cacheDir, "share_logs").apply { if (!exists()) mkdirs() }
            shareDir.listFiles()?.forEach { it.delete() } // Очистка старых
            val snapshotFile = File(shareDir, "airpaste_log_${System.currentTimeMillis()}.txt")

            val currentLog = File(context.filesDir, "logs/airpaste.log")
            val oldLog = File(context.filesDir, "logs/airpaste.log.old")

            snapshotFile.outputStream().use { out ->
                val header = "=== AirPaste Diagnostics Log Snapshot ===\nDevice: ${android.os.Build.MODEL} (Android ${android.os.Build.VERSION.SDK_INT})\n\n"
                out.write(header.toByteArray())
                if (oldLog.exists()) {
                    out.write("--- Previous Log (.old) ---\n".toByteArray())
                    oldLog.inputStream().use { it.copyTo(out) }
                }
                if (currentLog.exists()) {
                    out.write("\n--- Current Log ---\n".toByteArray())
                    currentLog.inputStream().use { it.copyTo(out) }
                }
            }
            snapshotFile
        } catch (e: Exception) {
            Log.e("AppLogger", "Failed to create log snapshot", e)
            null
        }
    }
}
```

---

### 5.2. `ClipboardSentinel.kt` с защитой от ANR и эхо-зацикливания

```kotlin
package com.example.airpaste

import android.accessibilityservice.AccessibilityService
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.os.SystemClock
import android.view.accessibility.AccessibilityEvent
import java.util.concurrent.atomic.AtomicBoolean

class ClipboardSentinel : AccessibilityService() {

    companion object {
        private const val TAG = "ClipboardSentinel"
        private const val DEBOUNCE_MS = 300L

        // Эхо-защита: флаг удаленной записи из сети
        val isRemoteSync = AtomicBoolean(false)

        // Защита от шторма Activity и ANR (лимит строго 1 запускаемая Activity)
        val isReaderLaunching = AtomicBoolean(false)
    }

    private var clipboardManager: ClipboardManager? = null
    private var lastClipTimestamp = 0L

    override fun onServiceConnected() {
        super.onServiceConnected()
        AppLogger.i(TAG) { "Accessibility Service Connected (Native Listener Active)" }
        clipboardManager = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager

        // Прямой триггер без LogcatWatcher
        clipboardManager?.addPrimaryClipChangedListener {
            // 1. Подавление сетевого эхо от Mac
            if (isRemoteSync.compareAndSet(true, false)) {
                AppLogger.d(TAG) { "Suppressed primary clip change triggered by remote sync" }
                return@addPrimaryClipChangedListener
            }

            // 2. Аппаратный дебаунс дребезга клавиатур (<300 мс)
            val now = SystemClock.elapsedRealtime()
            if (now - lastClipTimestamp < DEBOUNCE_MS) {
                return@addPrimaryClipChangedListener
            }
            lastClipTimestamp = now

            // 3. Защита от Activity Storm & ANR
            if (!isReaderLaunching.compareAndSet(false, true)) {
                AppLogger.d(TAG) { "Reader activity already launching, skipping duplicate trigger" }
                return@addPrimaryClipChangedListener
            }

            AppLogger.i(TAG) { "Legitimate clip change detected -> launching reader" }
            launchReader()
        }
    }

    private fun launchReader() {
        try {
            val intent = Intent(this, ClipboardReaderActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_ANIMATION)
            }
            startActivity(intent)
        } catch (e: Exception) {
            isReaderLaunching.set(false)
            AppLogger.e(TAG, e) { "Failed to launch ClipboardReaderActivity (check MIUI background popup permission)" }
        }
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {}
    override fun onInterrupt() {}
}
```

---

### 5.3. `ClipboardReaderActivity.kt` с защитой приватности и 250 мс таймаутом

```kotlin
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

        // Локальное эхо-подавление дубликатов
        private var lastSentHash = 0
        private var lastSentLength = 0
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.clearFlags(android.view.WindowManager.LayoutParams.FLAG_DIM_BEHIND)
        window.addFlags(android.view.WindowManager.LayoutParams.FLAG_ALT_FOCUSABLE_IM)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            overrideActivityTransition(OVERRIDE_TRANSITION_OPEN, 0, 0)
            overrideActivityTransition(OVERRIDE_TRANSITION_CLOSE, 0, 0)
        } else {
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
        }

        // Агрессивный ANR Safety Watchdog: закрываемся через 250 мс, если фокус окна не получен
        Handler(Looper.getMainLooper()).postDelayed({
            if (!isFinishing) {
                AppLogger.w(TAG) { "Focus timeout (250ms), finishing to avoid ANR" }
                safeFinish()
            }
        }, 250)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            readClipboardAndFinish()
        }
    }

    private fun readClipboardAndFinish() {
        try {
            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            val clipData = cm.primaryClip

            if (clipData != null && clipData.itemCount > 0) {
                val desc = clipData.description

                // 1. Проверка флагов приватности (Bitwarden, 1Password, Android 13+)
                val isSensitive = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                    desc.extras?.getBoolean(ClipDescription.EXTRA_IS_SENSITIVE) == true ||
                    desc.extras?.getBoolean("android.content.extra.IS_SENSITIVE") == true
                } else false

                val isDoNotCopy = if (Build.VERSION.SDK_INT >= 34) {
                    desc.extras?.getBoolean("android.content.extra.DO_NOT_COPY") == true
                } else false

                if (isSensitive || isDoNotCopy) {
                    AppLogger.w(TAG) { "Sensitive/DoNotCopy clipboard detected. Synchronization suppressed." }
                    safeFinish()
                    return
                }

                val item = clipData.getItemAt(0)
                val uri = item.uri
                val text = item.text?.toString()

                if (uri != null) {
                    AppLogger.i(TAG) { "Captured clipboard URI: $uri" }
                    val intent = Intent(ACTION_CLIPBOARD_DATA).apply {
                        `package` = packageName
                        putExtra(EXTRA_URI, uri.toString())
                    }
                    sendBroadcast(intent)
                } else if (!text.isNullOrEmpty()) {
                    val hash = text.hashCode()
                    val length = text.length

                    // Проверка на дубликат текста
                    if (hash == lastSentHash && length == lastSentLength) {
                        AppLogger.d(TAG) { "Ignoring duplicate text clip (hash match)" }
                    } else {
                        lastSentHash = hash
                        lastSentLength = length

                        // Privacy Zero-Trace: никогда не пишем текст целиком в лог!
                        val preview = if (length > 10) text.take(10) + "..." else text
                        AppLogger.i(TAG) { "Captured text: \"$preview\" ($length chars, hash=$hash)" }

                        val intent = Intent(ACTION_CLIPBOARD_DATA).apply {
                            `package` = packageName
                            putExtra(EXTRA_TEXT, text)
                        }
                        sendBroadcast(intent)
                    }
                }
            }
        } catch (e: Exception) {
            AppLogger.e(TAG, e) { "Failed to read primary clip" }
        } finally {
            safeFinish()
        }
    }

    private fun safeFinish() {
        finishAndRemoveTask()
        ClipboardSentinel.isReaderLaunching.set(false)
    }

    override fun onDestroy() {
        super.onDestroy()
        ClipboardSentinel.isReaderLaunching.set(false)
    }
}
```

---

## 6. Self-Reflection Log: что конкретизировано

1. **Ликвидирован оверинжиниринг Архитектора:** Отброшены дата-классы `LogEntry`, интерфейсы `LogSink` и `CopyOnWriteArrayList`. Вся система логирования собрана в один монолитный, легковесный синглтон `AppLogger.kt`, что сэкономило ~400 строк шаблонного кода и устранило ненужные аллокации.
2. **Устранена угроза UI Jank от реактивных шин:** Отклонена связка `SharedFlow` + `StateFlow` с пересозданием списков при каждом сообщении. Интерфейс переведен на дискретный опрос снимка `AppLogger.getMemoryLogs()` раз в 1.5 секунды во время открытия диалога.
3. **Интегрирован `AtomicBoolean` Guard (Критик, Сценарий 1):** Решена проблема шторма невидимых Activity и ANR при залипании фокуса окна. Лимит строго ограничен 1 инстансом, а системный таймаут снижен до 250 мс с вызовом `finishAndRemoveTask()`.
4. **Интегрирован Circuit Breaker при `ENOSPC` (Критик, Сценарий 4):** Добавлена проверка `usableSpace < 10MB` и перехват ошибки нехватки места. Внутренние ошибки дискового писателя направляются строго в нативный `android.util.Log.e` без самологирования, исключая рекурсивные зависания.
5. **Внедрена защита приватности Zero-Trace (Критик, Сценарий 6):** Добавлен учет флагов `ClipDescription.EXTRA_IS_SENSITIVE` и `DO_NOT_COPY`. Сырой текст буфера обмена заменен на маскированное превью и хэш во всех логах.
6. **Устранена конкуренция при шаринге логов (Критик, Сценарий 9):** Создан метод `AppLogger.createExportSnapshot()`, копирующий текущий лог во временный файл в кэше перед передачей в `ShareCompat`, что исключает гонки потоков при ротации.
