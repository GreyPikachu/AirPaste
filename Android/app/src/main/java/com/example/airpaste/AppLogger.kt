package com.example.airpaste

import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.os.SystemClock
import android.util.Log
import androidx.core.content.FileProvider
import java.io.BufferedWriter
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.OutputStreamWriter
import java.nio.channels.FileChannel
import java.text.SimpleDateFormat
import java.util.ArrayDeque
import java.util.Date
import java.util.Locale
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.locks.ReentrantReadWriteLock
import kotlin.concurrent.read
import kotlin.concurrent.write

enum class LogLevel(val priority: Int, val code: String) {
    VERBOSE(2, "V"),
    DEBUG(3, "D"),
    INFO(4, "I"),
    WARN(5, "W"),
    ERROR(6, "E"),
    OFF(7, "OFF")
}

data class LogEntry(
    val id: Long,
    val timestamp: Long,
    val level: LogLevel,
    val tag: String,
    val message: String,
    val errorSnippet: String? = null
) {
    fun formatLine(): String {
        val dateFormat = SimpleDateFormat("yyyy-MM-dd HH:mm:ss.SSS", Locale.US)
        val timeStr = dateFormat.format(Date(timestamp))
        val errorPart = if (errorSnippet != null) " | EXCEPTION: $errorSnippet" else ""
        return "[$timeStr] [${level.code}/$tag] $message$errorPart\n"
    }
}

object LogSanitizer {
    fun sanitize(tag: String, text: String): String {
        if (text.length <= 40) return text
        val preview = text.take(12).replace("\n", " ").trim()
        val hash = fnv1a64(text)
        return "$preview... (len=${text.length}, hash=${hash.toString(16).takeLast(6)})"
    }

    fun fnv1a64(str: String): Long {
        var hash = -0x340d631b7bdddcdbL
        for (i in 0 until str.length) {
            hash = hash xor str[i].code.toLong()
            hash *= 0x100000001b3L
        }
        return hash
    }
}

object EchoSuppressor {
    private val isWritingFromRemote = AtomicBoolean(false)
    private val recentRemoteHashes = ArrayDeque<Pair<Long, Long>>() // hash to timestamp
    private const val TTL_MS = 6000L
    private const val MAX_HASHES = 16

    fun setWritingFromRemote(writing: Boolean) {
        isWritingFromRemote.set(writing)
    }

    fun recordRemotePayload(text: String) {
        val hash = LogSanitizer.fnv1a64(text)
        val now = SystemClock.elapsedRealtime()
        synchronized(recentRemoteHashes) {
            cleanExpired(now)
            if (recentRemoteHashes.size >= MAX_HASHES) {
                recentRemoteHashes.pollFirst()
            }
            recentRemoteHashes.addLast(hash to now)
        }
    }

    fun shouldSuppress(text: String): Boolean {
        if (isWritingFromRemote.compareAndSet(true, false)) {
            AppLogger.d("EchoSuppressor") { "Suppressed local clip: isWritingFromRemote was true" }
            return true
        }

        val hash = LogSanitizer.fnv1a64(text)
        val now = SystemClock.elapsedRealtime()
        synchronized(recentRemoteHashes) {
            cleanExpired(now)
            for (entry in recentRemoteHashes) {
                if (entry.first == hash) {
                    AppLogger.d("EchoSuppressor") { "Suppressed local clip: matched recent remote hash ${hash.toString(16)}" }
                    return true
                }
            }
        }
        return false
    }

    private fun cleanExpired(now: Long) {
        while (recentRemoteHashes.isNotEmpty() && (now - recentRemoteHashes.first.second > TTL_MS)) {
            recentRemoteHashes.pollFirst()
        }
    }
}

object TransferProgressThrottler {
    private val lastLogTimes = ConcurrentHashMap<String, Long>()
    private val lastPercentages = ConcurrentHashMap<String, Int>()

    fun shouldLog(transferId: String, currentBytes: Long, totalBytes: Long): Boolean {
        if (totalBytes <= 0) return false
        val now = SystemClock.elapsedRealtime()
        val percent = ((currentBytes * 100) / totalBytes).toInt()
        val lastTime = lastLogTimes[transferId] ?: 0L
        val lastPercent = lastPercentages[transferId] ?: -1

        if (percent >= 100 || (percent - lastPercent >= 25) || (now - lastTime >= 500L && percent != lastPercent)) {
            lastLogTimes[transferId] = now
            lastPercentages[transferId] = percent
            if (percent >= 100) {
                lastLogTimes.remove(transferId)
                lastPercentages.remove(transferId)
            }
            return true
        }
        return false
    }
}

object AppLogger {
    private const val TAG = "AppLogger"
    private const val PREFS_NAME = "airpaste_prefs"
    private const val KEY_DEBUG_LOGGING = "debug_logging_enabled"
    private const val MAX_FILE_SIZE = 2 * 1024 * 1024L // 2 MB
    private const val MIN_USABLE_SPACE = 10 * 1024 * 1024L // 10 MB Circuit Breaker
    private const val RING_BUFFER_CAPACITY = 500

    private val entryCounter = AtomicLong(0)
    private var appContext: Context? = null
    private var prefs: SharedPreferences? = null

    @Volatile
    var isDebugEnabled: Boolean = false
        private set

    @Volatile
    var currentThreshold: LogLevel = LogLevel.INFO
        private set

    // Circuit Breaker for disk writes
    @Volatile
    private var circuitBreakerUntil = 0L

    // In-memory ring buffer
    private val ringBuffer = ArrayDeque<LogEntry>(RING_BUFFER_CAPACITY)
    private val ringLock = ReentrantReadWriteLock()

    // File writer executor
    private val diskQueue = ArrayBlockingQueue<Runnable>(250)
    private val diskExecutor = ThreadPoolExecutor(
        1, 1,
        0L, TimeUnit.MILLISECONDS,
        diskQueue,
        { r ->
            Thread(r, "AirPaste-FileLogger").apply {
                priority = Thread.MIN_PRIORITY
            }
        },
        ThreadPoolExecutor.DiscardOldestPolicy()
    )

    private var logFile: File? = null
    private var oldLogFile: File? = null
    private var bufferedWriter: BufferedWriter? = null
    private var currentFileLength = 0L

    fun init(context: Context) {
        if (appContext != null) return
        val app = context.applicationContext
        appContext = app
        prefs = app.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

        isDebugEnabled = prefs?.getBoolean(KEY_DEBUG_LOGGING, false) == true
        currentThreshold = if (isDebugEnabled) LogLevel.DEBUG else LogLevel.INFO

        try {
            val logsDir = File(app.filesDir, "logs")
            if (!logsDir.exists()) logsDir.mkdirs()

            logFile = File(logsDir, "airpaste.log")
            oldLogFile = File(logsDir, "airpaste.log.old")

            if (logFile?.exists() == true) {
                currentFileLength = logFile!!.length()
            }
            openWriter()
        } catch (e: Exception) {
            Log.e(TAG, "Failed to initialize FileLogger", e)
        }

        i(TAG, "AppLogger initialized. DebugMode=$isDebugEnabled Threshold=$currentThreshold")
    }

    fun setDebugEnabled(enabled: Boolean) {
        isDebugEnabled = enabled
        currentThreshold = if (enabled) LogLevel.DEBUG else LogLevel.INFO
        prefs?.edit()?.putBoolean(KEY_DEBUG_LOGGING, enabled)?.apply()
        i(TAG, "Debug logging toggled: $enabled (Threshold=$currentThreshold)")
    }

    private fun openWriter() {
        try {
            val file = logFile ?: return
            val fos = FileOutputStream(file, true)
            bufferedWriter = BufferedWriter(OutputStreamWriter(fos, Charsets.UTF_8), 8192)
            currentFileLength = file.length()
        } catch (e: Exception) {
            Log.e(TAG, "Failed to open BufferedWriter", e)
            bufferedWriter = null
        }
    }

    private fun checkRotation() {
        if (currentFileLength < MAX_FILE_SIZE) return
        try {
            bufferedWriter?.flush()
            bufferedWriter?.close()
            bufferedWriter = null

            val cur = logFile
            val old = oldLogFile
            if (cur != null && cur.exists() && old != null) {
                if (old.exists()) old.delete()
                cur.renameTo(old)
            }
            currentFileLength = 0L
            openWriter()
        } catch (e: Exception) {
            Log.e(TAG, "Failed to rotate log file", e)
        }
    }

    @PublishedApi
    internal fun logInternal(level: LogLevel, tag: String, message: String, throwable: Throwable?) {
        // Early exit if below threshold
        if (level.priority < currentThreshold.priority) return

        // 1. Android Logcat mirror
        when (level) {
            LogLevel.VERBOSE -> Log.v(tag, message, throwable)
            LogLevel.DEBUG -> Log.d(tag, message, throwable)
            LogLevel.INFO -> Log.i(tag, message, throwable)
            LogLevel.WARN -> Log.w(tag, message, throwable)
            LogLevel.ERROR -> Log.e(tag, message, throwable)
            LogLevel.OFF -> {}
        }

        // 2. Prepare immutable LogEntry
        val errorSnippet = throwable?.let {
            val msg = it.message ?: it.javaClass.simpleName
            val stack = Log.getStackTraceString(it)
            "$msg | ${stack.take(800)}"
        }
        val entry = LogEntry(
            id = entryCounter.incrementAndGet(),
            timestamp = System.currentTimeMillis(),
            level = level,
            tag = tag,
            message = message,
            errorSnippet = errorSnippet
        )

        // 3. Ring buffer append (O(1) memory)
        ringLock.write {
            if (ringBuffer.size >= RING_BUFFER_CAPACITY) {
                ringBuffer.pollFirst()
            }
            ringBuffer.addLast(entry)
        }

        // 4. File disk sink dispatch
        val now = SystemClock.elapsedRealtime()
        if (now < circuitBreakerUntil) return

        diskExecutor.execute {
            writeEntryToDisk(entry)
        }
    }

    private fun writeEntryToDisk(entry: LogEntry) {
        val app = appContext ?: return
        if (app.filesDir.usableSpace < MIN_USABLE_SPACE) {
            Log.e(TAG, "Circuit breaker tripped: usable disk space < 10MB. Pausing file logs for 60s.")
            circuitBreakerUntil = SystemClock.elapsedRealtime() + 60_000L
            return
        }

        try {
            checkRotation()
            val writer = bufferedWriter ?: run {
                openWriter()
                bufferedWriter
            } ?: return

            val line = entry.formatLine()
            writer.write(line)
            currentFileLength += line.toByteArray(Charsets.UTF_8).size

            if (entry.level == LogLevel.ERROR) {
                writer.flush()
            }
        } catch (e: IOException) {
            circuitBreakerUntil = SystemClock.elapsedRealtime() + 60_000L
            Log.e(TAG, "File write failed (ENOSPC or IO error), cooling down disk logger for 60s", e)
        } catch (e: Exception) {
            Log.e(TAG, "Unexpected error in writeEntryToDisk", e)
        }
    }

    // Public logging API
    fun v(tag: String, message: String) = logInternal(LogLevel.VERBOSE, tag, message, null)
    inline fun v(tag: String, message: () -> String) {
        if (currentThreshold.priority <= LogLevel.VERBOSE.priority) {
            logInternal(LogLevel.VERBOSE, tag, message(), null)
        }
    }

    fun d(tag: String, message: String) = logInternal(LogLevel.DEBUG, tag, message, null)
    inline fun d(tag: String, message: () -> String) {
        if (currentThreshold.priority <= LogLevel.DEBUG.priority) {
            logInternal(LogLevel.DEBUG, tag, message(), null)
        }
    }

    fun i(tag: String, message: String) = logInternal(LogLevel.INFO, tag, message, null)
    inline fun i(tag: String, message: () -> String) {
        if (currentThreshold.priority <= LogLevel.INFO.priority) {
            logInternal(LogLevel.INFO, tag, message(), null)
        }
    }

    fun w(tag: String, message: String, throwable: Throwable? = null) = logInternal(LogLevel.WARN, tag, message, throwable)
    inline fun w(tag: String, throwable: Throwable? = null, message: () -> String) {
        if (currentThreshold.priority <= LogLevel.WARN.priority) {
            logInternal(LogLevel.WARN, tag, message(), throwable)
        }
    }

    fun e(tag: String, message: String, throwable: Throwable? = null) = logInternal(LogLevel.ERROR, tag, message, throwable)
    inline fun e(tag: String, throwable: Throwable? = null, message: () -> String) {
        if (currentThreshold.priority <= LogLevel.ERROR.priority) {
            logInternal(LogLevel.ERROR, tag, message(), throwable)
        }
    }

    // UI Diagnostics Access
    fun getSnapshot(): List<LogEntry> {
        return ringLock.read {
            ringBuffer.toList()
        }
    }

    fun getLogFileSize(): Long {
        return logFile?.let { if (it.exists()) it.length() else 0L } ?: 0L
    }

    fun clear() {
        ringLock.write {
            ringBuffer.clear()
        }
        diskExecutor.execute {
            try {
                bufferedWriter?.close()
                bufferedWriter = null
                logFile?.delete()
                oldLogFile?.delete()
                currentFileLength = 0L
                openWriter()
            } catch (e: Exception) {
                Log.e(TAG, "Failed to clear log files", e)
            }
        }
        i(TAG, "Logs cleared by user")
    }

    fun exportLogs(context: Context): File? {
        val src = logFile ?: return null
        if (!src.exists() || src.length() == 0L) return null

        val shareDir = File(context.cacheDir, "share_logs")
        if (!shareDir.exists()) shareDir.mkdirs()

        val timeTag = SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(Date())
        val dst = File(shareDir, "airpaste_log_$timeTag.txt")

        return try {
            bufferedWriter?.flush()
            FileInputStream(src).channel.use { inChannel ->
                FileOutputStream(dst).channel.use { outChannel ->
                    inChannel.transferTo(0, inChannel.size(), outChannel)
                }
            }
            dst
        } catch (e: Exception) {
            Log.e(TAG, "Failed to export logs snapshot", e)
            null
        }
    }

    fun shareLogs(context: Context) {
        diskExecutor.execute {
            val exportFile = exportLogs(context)
            if (exportFile == null) {
                e(TAG, "Cannot share logs: log file is empty or export failed")
                return@execute
            }

            try {
                val uri = FileProvider.getUriForFile(
                    context,
                    "${context.packageName}.fileprovider",
                    exportFile
                )
                val shareIntent = Intent(Intent.ACTION_SEND).apply {
                    type = "text/plain"
                    putExtra(Intent.EXTRA_STREAM, uri)
                    putExtra(Intent.EXTRA_SUBJECT, "AirPaste Android Diagnostics")
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                context.startActivity(Intent.createChooser(shareIntent, "Поделиться логами").apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                })
            } catch (e: Exception) {
                Log.e(TAG, "Failed to launch share intent", e)
            }
        }
    }
}
