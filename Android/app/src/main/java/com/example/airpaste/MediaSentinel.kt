package com.example.airpaste

import android.content.ContentUris
import android.content.Context
import android.database.ContentObserver
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.util.Log
import java.util.LinkedHashSet
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * Отказоустойчивый наблюдатель за медиа-хранилищем Android (MediaStore).
 *
 * Особенности:
 * 1. Защита от гонки IS_PENDING на Android 10+ (SystemUI пишет скриншот асинхронно).
 * 2. Debounce и проверка размера потока (> 0 байт) перед передачей в компрессор.
 * 3. Фильтрация старых медиа-файлов (> 30 секунд от момента создания).
 * 4. LRU-дедупликация (исключение повторной отправки одного скриншота).
 * 5. Разрешение generic URI коллекции в конкретный Uri элемента.
 *
 * ContentObserver работает на main looper и только проверяет URI/ставит задачу.
 * Все запросы к MediaStore, cursor reads и проверки потока выполняются на
 * [ioDispatcher], поэтому main looper не блокируется.
 */
class MediaSentinel(
    private val context: Context,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val onMediaCaptured: (Uri, Boolean) -> Unit
) : ContentObserver(Handler(Looper.getMainLooper())) {

    companion object {
        private const val TAG = "MediaSentinel"
        private const val MAX_RETRIES = 6
        private const val RETRY_DELAY_MS = 300L
        private const val MAX_AGE_SECONDS = 30L
        private const val LRU_CAPACITY = 25
    }

    private val processingScope = CoroutineScope(SupervisorJob() + ioDispatcher)
    private val processingMutex = Mutex()
    private val stateLock = Any()
    private val processedIds = LinkedHashSet<Long>()
    private val activeRetries = mutableSetOf<Long>()

    override fun onChange(selfChange: Boolean, uri: Uri?) {
        super.onChange(selfChange, uri)
        if (uri == null) return

        val uriString = uri.toString()
        if (!uriString.contains(MediaStore.Images.Media.EXTERNAL_CONTENT_URI.toString())) {
            return
        }

        Log.d(TAG, "Media change detected: $uri")
        // ContentObserver runs on the main looper. Only enqueue detection here;
        // MediaStore queries and stream checks must stay off the UI thread.
        processingScope.launch {
            processMediaUri(uri, retryCount = 0)
        }
    }

    private suspend fun processMediaUri(uri: Uri, retryCount: Int, retryId: Long? = null) = processingMutex.withLock {
        if (retryId != null) {
            synchronized(stateLock) { activeRetries.remove(retryId) }
        }
        processMediaUriLocked(uri, retryCount)
    }

    private fun processMediaUriLocked(uri: Uri, retryCount: Int) {
        if (retryCount >= MAX_RETRIES) {
            Log.w(TAG, "Max retries reached for media: $uri, dropping")
            return
        }

        try {
            // Определяем, передан конкретный элемент или вся коллекция
            val isSpecificItem = uri != MediaStore.Images.Media.EXTERNAL_CONTENT_URI &&
                    uri.lastPathSegment?.toLongOrNull() != null

            val targetUri = if (isSpecificItem) uri else MediaStore.Images.Media.EXTERNAL_CONTENT_URI
            val sortOrder = if (isSpecificItem) null else "${MediaStore.Images.Media.DATE_ADDED} DESC"

            val projection = mutableListOf(
                MediaStore.Images.Media._ID,
                MediaStore.Images.Media.DATE_ADDED,
                MediaStore.Images.Media.SIZE,
                MediaStore.Images.Media.DISPLAY_NAME
            ).apply {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    add(MediaStore.Images.Media.IS_PENDING)
                    add(MediaStore.Images.Media.RELATIVE_PATH)
                }
                @Suppress("DEPRECATION")
                add(MediaStore.Images.Media.DATA)
            }.toTypedArray()

            context.contentResolver.query(targetUri, projection, null, null, sortOrder)?.use { cursor ->
                if (!cursor.moveToFirst()) {
                    Log.d(TAG, "Empty cursor for URI: $targetUri")
                    return
                }

                val id = cursor.getLong(cursor.getColumnIndexOrThrow(MediaStore.Images.Media._ID))
                val specificUri = ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, id)

                // 1. Дедупликация: не обрабатывать повторно уже отправленные медиа
                if (synchronized(stateLock) { processedIds.contains(id) }) {
                    Log.d(TAG, "Media item $id already processed, skipping")
                    return
                }

                // 2. Временной фильтр: игнорировать файлы старше 30 секунд (защита от старых фото при старте)
                val dateAddedSec = cursor.getLong(cursor.getColumnIndexOrThrow(MediaStore.Images.Media.DATE_ADDED))
                val nowSec = System.currentTimeMillis() / 1000
                if (nowSec - dateAddedSec > MAX_AGE_SECONDS) {
                    Log.d(TAG, "Ignoring old media item $id: age=${nowSec - dateAddedSec}s > ${MAX_AGE_SECONDS}s")
                    return
                }

                // 3. Защита от гонки IS_PENDING (Android 10+): SystemUI еще пишет PNG на диск
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    val pendingIndex = cursor.getColumnIndex(MediaStore.Images.Media.IS_PENDING)
                    if (pendingIndex != -1 && cursor.getInt(pendingIndex) != 0) {
                        Log.d(TAG, "Media item $id has IS_PENDING=1 (writing in progress), retry in ${RETRY_DELAY_MS}ms...")
                        scheduleRetry(specificUri, id, retryCount + 1)
                        return
                    }
                }

                // 4. Проверка размера файла: размер должен быть строго больше 0
                val sizeIndex = cursor.getColumnIndex(MediaStore.Images.Media.SIZE)
                val size = if (sizeIndex != -1) cursor.getLong(sizeIndex) else 0L
                if (size <= 0L) {
                    Log.d(TAG, "Media item $id has size=$size bytes, retry in ${RETRY_DELAY_MS}ms...")
                    scheduleRetry(specificUri, id, retryCount + 1)
                    return
                }

                // 5. Проверка доступности входного потока
                try {
                    val stream = context.contentResolver.openInputStream(specificUri)
                    if (stream == null || stream.available() <= 0) {
                        stream?.close()
                        Log.d(TAG, "Media item $id stream not yet available, retry in ${RETRY_DELAY_MS}ms...")
                        scheduleRetry(specificUri, id, retryCount + 1)
                        return
                    }
                    stream.close()
                } catch (e: Exception) {
                    Log.d(TAG, "Media item $id stream open failed: ${e.message}, retry in ${RETRY_DELAY_MS}ms...")
                    scheduleRetry(specificUri, id, retryCount + 1)
                    return
                }

                // 6. Определение, является ли изображение скриншотом
                val name = cursor.getString(cursor.getColumnIndexOrThrow(MediaStore.Images.Media.DISPLAY_NAME)) ?: ""
                @Suppress("DEPRECATION")
                val path = cursor.getString(cursor.getColumnIndexOrThrow(MediaStore.Images.Media.DATA)) ?: ""
                var relPath = ""
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    val relIndex = cursor.getColumnIndex(MediaStore.Images.Media.RELATIVE_PATH)
                    if (relIndex != -1) {
                        relPath = cursor.getString(relIndex) ?: ""
                    }
                }

                val isScreenshot = name.contains("screenshot", ignoreCase = true) ||
                        path.contains("screenshot", ignoreCase = true) ||
                        relPath.contains("screenshot", ignoreCase = true)

                // 7. Добавление в LRU кэш
                synchronized(stateLock) {
                    activeRetries.remove(id)
                    if (processedIds.size >= LRU_CAPACITY) {
                        val oldest = processedIds.iterator().next()
                        processedIds.remove(oldest)
                    }
                    processedIds.add(id)
                }

                Log.i(TAG, "Media ready for capture: id=$id, uri=$specificUri, size=$size bytes, isScreenshot=$isScreenshot")
                onMediaCaptured(specificUri, isScreenshot)
            }
        } catch (e: Exception) {
            Log.e(TAG, "Error querying MediaStore for $uri", e)
        }
    }

    private fun scheduleRetry(uri: Uri, id: Long, nextRetry: Int) {
        val scheduled = synchronized(stateLock) {
            if (activeRetries.contains(id)) {
                false
            } else {
                activeRetries.add(id)
                true
            }
        }
        if (!scheduled) return

        processingScope.launch {
            delay(RETRY_DELAY_MS)
            processMediaUri(uri, nextRetry, retryId = id)
        }
    }

    fun start() {
        context.contentResolver.registerContentObserver(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            true,
            this
        )
        Log.d(TAG, "Media monitoring started with IS_PENDING protection and debounce")
    }

    fun stop() {
        processingScope.cancel()
        synchronized(stateLock) { activeRetries.clear() }
        context.contentResolver.unregisterContentObserver(this)
        Log.d(TAG, "Media monitoring stopped")
    }
}
