package com.example.airpaste.transport

import android.content.ContentResolver
import android.net.Uri
import android.util.Log
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.sync.Semaphore
import java.io.FileInputStream
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.SecretKey

/**
 * Отказоустойчивый неблокирующий диспетчер исходящих очередей AirWire v3.
 *
 * Архитектурные гарантии:
 * 1. Изоляция P0 и P1: Срочный текст буфера обмена (P0) отправляется мгновенно в выделенной корутине,
 *    никогда не ожидая завершения передачи гигабайтных файлов (ликвидация Head-of-Line Blocking).
 * 2. Скользящее кредитное окно (Sliding Window): В полете находится не более 512 КБ (8 чанков по 64 КБ),
 *    что защищает процесс от OutOfMemoryError.
 * 3. Монотонность ACK и докачка: При получении NACK_RESUME смещение потока перемотается
 *    на указанный байт без перезапуска файла с нуля.
 */
class ResumableOutboxEngine(
    private val scope: CoroutineScope,
    private val contentResolver: ContentResolver? = null,
    private val secretKeyProvider: () -> SecretKey?,
    private val sendUrgentViaLan: suspend (ByteArray) -> Boolean = { false },
    private val sendUrgentViaIrohOrRelay: suspend (ByteArray) -> Boolean = { false },
    private val sendUrgentViaFirestore: suspend (ByteArray) -> Boolean = { false },
    private val streamFileChunkViaLan: suspend (Long, ByteArray) -> Boolean = { _, _ -> false },
    private val streamFileChunkViaIrohOrRelay: suspend (Long, ByteArray) -> Boolean = { _, _ -> false }
) {
    companion object {
        private const val TAG = "ResumableOutbox"
        const val MAX_IN_FLIGHT_BYTES = 1024L * 1024L // 1 МБ (16 кредитов по 64 КБ)
        const val CHUNK_SIZE = AirWireCodec.MAX_CHUNK_SIZE // 64 КБ
        const val MAX_IN_FLIGHT_CREDITS = (MAX_IN_FLIGHT_BYTES / CHUNK_SIZE).toInt() // 16 кредитов
        const val STAGGERED_HAPPY_EYEBALLS_MS = 120L // Таймаут перед подключением резервных каналов
    }

    data class UrgentItem(
        val frame: ByteArray,
        val onCompleted: ((Boolean) -> Unit)? = null
    )

    data class FileTransferTask(
        val transferId: UUID,
        val sourceUri: Uri,
        val fileName: String,
        val totalSize: Long,
        val onProgress: (Int) -> Unit,
        val onComplete: (Boolean) -> Unit
    )

    private val urgentQueue = Channel<UrgentItem>(Channel.UNLIMITED)
    private val fileQueue = Channel<FileTransferTask>(Channel.UNLIMITED)

    // Подтвержденные смещения от получателя
    private val confirmedByteOffsets = ConcurrentHashMap<UUID, AtomicLong>()
    private val activeTasks = ConcurrentHashMap<UUID, FileTransferTask>()
    private val isPaused = AtomicBoolean(false)

    // Кредитный семафор на скользящее окно
    private val windowCredits = Semaphore(MAX_IN_FLIGHT_CREDITS)

    private var urgentJob: Job? = null
    private var fileJob: Job? = null

    init {
        startWorkers()
    }

    private fun startWorkers() {
        // Корутина P0: Мгновенная доставка текста буфера обмена и сигналов
        urgentJob = scope.launch(Dispatchers.IO) {
            for (item in urgentQueue) {
                try {
                    val success = dispatchUrgentWithHappyEyeballs(item.frame)
                    item.onCompleted?.invoke(success)
                } catch (e: Exception) {
                    if (e is CancellationException) throw e
                    Log.e(TAG, "Error in urgent dispatcher: ${e.message}", e)
                    item.onCompleted?.invoke(false)
                }
            }
        }

        // Корутина P1: Потоковый стриминг файлов со скользящим окном
        fileJob = scope.launch(Dispatchers.IO) {
            for (task in fileQueue) {
                try {
                    activeTasks[task.transferId] = task
                    executeFileStreaming(task)
                } catch (e: Exception) {
                    if (e is CancellationException) throw e
                    Log.e(TAG, "Error streaming file ${task.fileName}: ${e.message}", e)
                    task.onComplete(false)
                } finally {
                    activeTasks.remove(task.transferId)
                    confirmedByteOffsets.remove(task.transferId)
                }
            }
        }
    }

    /**
     * P0 алгоритм Staggered Happy Eyeballs: пробует быстрый LAN,
     * при задержке более 120 мс параллельно подключает резервный транспорт.
     */
    private suspend fun dispatchUrgentWithHappyEyeballs(frame: ByteArray): Boolean =
        coroutineScope {
            val lanAttempt = async {
                try {
                    sendUrgentViaLan(frame)
                } catch (e: Exception) {
                    if (e is CancellationException) throw e
                    false
                }
            }

            val lanResult = withTimeoutOrNull(STAGGERED_HAPPY_EYEBALLS_MS) {
                lanAttempt.await()
            }

            if (lanResult == true) {
                return@coroutineScope true
            }

            // LAN не ответил за 120 мс или упал: подключаем Iroh QUIC / Custom Relay
            val irohResult = try {
                sendUrgentViaIrohOrRelay(frame)
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                false
            }

            if (irohResult) {
                return@coroutineScope true
            }

            // Последний рубеж: Firestore
            try {
                sendUrgentViaFirestore(frame)
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                false
            }
        }

    /**
     * Постановка срочного текста/сигнала в очередь P0.
     */
    fun enqueueUrgentFrame(frame: ByteArray, onCompleted: ((Boolean) -> Unit)? = null) {
        urgentQueue.trySend(UrgentItem(frame, onCompleted))
    }

    /**
     * Постановка файла в очередь P1.
     */
    fun enqueueFileTransfer(
        sourceUri: Uri,
        fileName: String,
        totalSize: Long,
        onProgress: (Int) -> Unit = {},
        onComplete: (Boolean) -> Unit = {}
    ): UUID {
        val transferId = UUID.randomUUID()
        val task = FileTransferTask(
            transferId = transferId,
            sourceUri = sourceUri,
            fileName = fileName,
            totalSize = totalSize,
            onProgress = onProgress,
            onComplete = onComplete
        )
        fileQueue.trySend(task)
        return transferId
    }

    /**
     * Обработка обратного кадра от получателя (ACK, ACK_FINAL, NACK_RESUME).
     */
    fun onControlFrameReceived(header: AirWireCodec.FrameHeader, payload: ByteArray) {
        val transferId = header.transferId
        val confirmed = confirmedByteOffsets[transferId] ?: return

        when (header.frameType) {
            AirWireCodec.TYPE_ACK -> {
                // Монотонный сдвиг подтверждения
                val prevOffset = confirmed.get()
                if (header.byteOffset > prevOffset) {
                    confirmed.set(header.byteOffset)
                    // Освобождаем кредит скользящего окна
                    windowCredits.release()
                }
            }

            AirWireCodec.TYPE_NACK_RESUME -> {
                // Запрос докачки: приёмник просит перемотать на указанное смещение
                val requestedOffset = if (payload.size >= 8) {
                    ByteBuffer.wrap(payload).long
                } else {
                    header.byteOffset
                }
                Log.w(TAG, "Received NACK_RESUME for $transferId, rewinding from ${confirmed.get()} to $requestedOffset")
                confirmed.set(requestedOffset)
                // Сбрасываем кредиты для продолжения отправки с новой позиции
                while (windowCredits.availablePermits < MAX_IN_FLIGHT_CREDITS) {
                    windowCredits.release()
                }
            }

            AirWireCodec.TYPE_ACK_FINAL -> {
                confirmed.set(header.byteOffset)
                while (windowCredits.availablePermits < MAX_IN_FLIGHT_CREDITS) {
                    windowCredits.release()
                }
            }
        }
    }

    /**
     * Потоковая передача файла со скользящим окном без промежуточного копирования на диск.
     */
    private suspend fun executeFileStreaming(task: FileTransferTask) {
        val masterKey = secretKeyProvider()?.encoded ?: run {
            Log.e(TAG, "Cannot stream file: SecretKey is not available")
            task.onComplete(false)
            return
        }

        val sessionKey = AirWireCodec.deriveSessionKey(masterKey, task.transferId)
        val confirmed = confirmedByteOffsets.getOrPut(task.transferId) { AtomicLong(0L) }

        // 1. Отправляем метаданные TYPE_FILE_META (0x05)
        val metaJson = "{\"name\":\"${task.fileName}\",\"size\":${task.totalSize}}"
        val metaFrame = AirWireCodec.encodeFrame(
            sessionKey = sessionKey,
            frameType = AirWireCodec.TYPE_FILE_META,
            transferId = task.transferId,
            byteOffset = 0L,
            payload = metaJson.toByteArray(Charsets.UTF_8),
            flags = AirWireCodec.FLAG_URGENT
        )

        val metaSent = streamFileChunkViaLan(0L, metaFrame) || streamFileChunkViaIrohOrRelay(0L, metaFrame)
        if (!metaSent) {
            Log.e(TAG, "Failed to send FILE_META for ${task.fileName}")
            task.onComplete(false)
            return
        }

        // 2. Читаем и стримим чанки по 64 КБ из системного дескриптора
        val pfd = try {
            contentResolver?.openFileDescriptor(task.sourceUri, "r")
        } catch (e: Exception) {
            Log.e(TAG, "Cannot open FileDescriptor for ${task.sourceUri}: ${e.message}")
            null
        } ?: run {
            task.onComplete(false)
            return
        }

        pfd.use { descriptor ->
            FileInputStream(descriptor.fileDescriptor).use { fis ->
                val channel = fis.channel
                val buffer = ByteArray(CHUNK_SIZE)
                var currentSentOffset = confirmed.get()

                while (currentSentOffset < task.totalSize) {
                    if (isPaused.get()) {
                        delay(200)
                        continue
                    }

                    // Скользящее окно: ждем свободный кредит, если в полете уже 512 КБ
                    windowCredits.acquire()

                    // Проверяем актуальное подтвержденное смещение (в случае NACK перемотки)
                    val ackOffset = confirmed.get()
                    if (ackOffset < currentSentOffset && (currentSentOffset - ackOffset) >= MAX_IN_FLIGHT_BYTES) {
                        currentSentOffset = ackOffset
                    }

                    channel.position(currentSentOffset)
                    val bytesRead = fis.read(buffer)
                    if (bytesRead <= 0) break

                    val isLast = (currentSentOffset + bytesRead >= task.totalSize)
                    val chunkPayload = if (bytesRead == CHUNK_SIZE) buffer else buffer.copyOf(bytesRead)

                    val chunkFrame = AirWireCodec.encodeFrame(
                        sessionKey = sessionKey,
                        frameType = AirWireCodec.TYPE_FILE_CHUNK,
                        transferId = task.transferId,
                        byteOffset = currentSentOffset,
                        payload = chunkPayload,
                        flags = if (isLast) AirWireCodec.FLAG_FINAL_CHUNK else 0
                    )

                    val sentOk = streamFileChunkViaLan(currentSentOffset, chunkFrame) ||
                            streamFileChunkViaIrohOrRelay(currentSentOffset, chunkFrame)

                    if (!sentOk) {
                        Log.w(TAG, "Chunk write failed at $currentSentOffset, backing off to ${confirmed.get()}")
                        windowCredits.release()
                        delay(500)
                        currentSentOffset = confirmed.get()
                        continue
                    }

                    currentSentOffset += bytesRead
                    val progressPct = ((confirmed.get().toDouble() / task.totalSize.toDouble()) * 100).toInt()
                    task.onProgress(progressPct.coerceIn(0, 100))
                }

                // Ожидаем подтверждения последних байтов получателем
                val finalTimeoutMs = 15_000L
                val startTime = System.currentTimeMillis()
                while (confirmed.get() < task.totalSize && (System.currentTimeMillis() - startTime) < finalTimeoutMs) {
                    delay(50)
                }

                val isSuccess = confirmed.get() >= task.totalSize
                task.onProgress(100)
                task.onComplete(isSuccess)
            }
        }
    }

    fun pauseAllActiveTransfers() {
        isPaused.set(true)
    }

    fun resumeAllActiveTransfers() {
        isPaused.set(false)
    }

    fun shutdown() {
        urgentJob?.cancel()
        fileJob?.cancel()
        urgentQueue.close()
        fileQueue.close()
    }
}
