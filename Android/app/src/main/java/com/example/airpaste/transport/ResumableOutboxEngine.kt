package com.example.airpaste.transport

import android.content.ContentResolver
import android.net.Uri
import android.util.Log
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.sync.Semaphore
import java.nio.ByteBuffer
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.SecretKey

/**
 * Explicit result of one AirWire v3 file transfer attempt.
 *
 * The sender must use this distinction instead of a plain Boolean:
 * - [SUCCESS] means the receiver committed the file (ACK_FINAL status 0x01).
 * - [TERMINAL_FAILURE] means a frame may have reached the receiver. This covers
 *   ACK_FINAL(0x00), malformed ACK_FINAL, EOF/SHA failure, and any failure after
 *   FILE_META / FILE_CHUNK / FILE_EOF was sent. Resending through another
 *   transport can duplicate a committed file, so it is forbidden.
 * - [RETRYABLE_NO_TRANSPORT] means no frame was ever accepted by any transport
 *   (no target / no transport). A single encrypted legacy or WebRTC fallback is
 *   safe because the receiver cannot have seen any bytes for this transfer.
 */
enum class FileTransferOutcome {
    SUCCESS,
    TERMINAL_FAILURE,
    RETRYABLE_NO_TRANSPORT
}

/**
 * Tracks whether any frame left the process during one file transfer attempt.
 *
 * A transport returning `false` means it accepted nothing. An exception during
 * a send leaves the outcome unknown, which must be treated as terminal: the
 * bytes may already be on the wire.
 */
internal class TransferSendTracker {
    private val frameSent = AtomicBoolean(false)
    private val sendOutcomeUnknown = AtomicBoolean(false)

    fun markFrameSent() {
        frameSent.set(true)
    }

    fun markSendOutcomeUnknown() {
        sendOutcomeUnknown.set(true)
    }

    val anyFrameSent: Boolean get() = frameSent.get()

    fun failureOutcome(): FileTransferOutcome =
        if (anyFrameSent || sendOutcomeUnknown.get()) {
            FileTransferOutcome.TERMINAL_FAILURE
        } else {
            FileTransferOutcome.RETRYABLE_NO_TRANSPORT
        }
}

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
        val onComplete: (FileTransferOutcome) -> Unit
    ) {
        private val completionClaimed = AtomicBoolean(false)

        /** Invokes [onComplete] at most once, even if both the worker and its catch report. */
        fun completeOnce(outcome: FileTransferOutcome) {
            if (completionClaimed.compareAndSet(false, true)) {
                onComplete(outcome)
            }
        }
    }

    private val urgentQueue = Channel<UrgentItem>(Channel.UNLIMITED)
    private val fileQueue = Channel<FileTransferTask>(Channel.UNLIMITED)

    /**
     * Состояние подтверждений по transferUUID.
     *
     * [terminalResult] завершается ровно один раз: ACK_FINAL — терминальный кадр,
     * поэтому после него любые ACK/NACK и повторные ACK_FINAL игнорируются.
     */
    private data class TransferAcknowledgement(
        val confirmed: AtomicLong,
        val totalSize: Long,
        val terminalResult: CompletableDeferred<Boolean> = CompletableDeferred()
    )

    // Подтвержденные смещения и терминальный результат от получателя
    private val transferAcknowledgements = ConcurrentHashMap<UUID, TransferAcknowledgement>()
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
                    // An unexpected worker failure has an unknown wire state; never
                    // risk a duplicate by treating it as retryable.
                    task.completeOnce(FileTransferOutcome.TERMINAL_FAILURE)
                } finally {
                    activeTasks.remove(task.transferId)
                    transferAcknowledgements.remove(task.transferId)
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
        onComplete: (FileTransferOutcome) -> Unit = {}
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
        val acknowledgement = transferAcknowledgements[transferId] ?: return
        val confirmed = acknowledgement.confirmed

        when (header.frameType) {
            AirWireCodec.TYPE_ACK -> {
                if (acknowledgement.terminalResult.isCompleted) {
                    Log.d(TAG, "Ignoring ACK for already terminal transfer $transferId")
                    return
                }
                // Монотонный сдвиг подтверждения
                val prevOffset = confirmed.get()
                if (header.byteOffset > prevOffset) {
                    confirmed.set(header.byteOffset)
                    // Освобождаем кредит скользящего окна
                    windowCredits.release()
                }
            }

            AirWireCodec.TYPE_NACK_RESUME -> {
                if (acknowledgement.terminalResult.isCompleted) {
                    Log.d(TAG, "Ignoring NACK_RESUME for already terminal transfer $transferId")
                    return
                }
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
                handleFinalAck(header, payload, acknowledgement)
            }
        }
    }

    /**
     * ACK_FINAL — терминальный кадр. Успех определяется только payload[0] == 0x01;
     * пустой или malformed payload никогда не может быть success.
     */
    private fun handleFinalAck(
        header: AirWireCodec.FrameHeader,
        payload: ByteArray,
        acknowledgement: TransferAcknowledgement
    ) {
        if (acknowledgement.terminalResult.isCompleted) {
            Log.d(TAG, "Ignoring duplicate ACK_FINAL for terminal transfer ${header.transferId}")
            return
        }

        val status = if (payload.size == 1) payload[0].toInt() and 0xFF else null
        when (status) {
            0x01 -> {
                if (header.byteOffset != acknowledgement.totalSize) {
                    Log.w(
                        TAG,
                        "ACK_FINAL success offset ${header.byteOffset} differs from total " +
                            "${acknowledgement.totalSize} for ${header.transferId}; status is authoritative"
                    )
                }
                // Success is terminal: confirmed is the whole file, even if a stale
                // peer sent the last chunk offset instead of the final size.
                acknowledgement.confirmed.set(acknowledgement.totalSize)
                releaseAllWindowCredits()
                acknowledgement.terminalResult.complete(true)
                Log.i(TAG, "ACK_FINAL success for ${header.transferId}: ${acknowledgement.totalSize} bytes confirmed")
            }
            0x00 -> {
                releaseAllWindowCredits()
                acknowledgement.terminalResult.complete(false)
                Log.e(TAG, "ACK_FINAL terminal failure for ${header.transferId}")
            }
            else -> {
                releaseAllWindowCredits()
                acknowledgement.terminalResult.complete(false)
                Log.e(
                    TAG,
                    "Malformed ACK_FINAL payload (${payload.size} bytes) for ${header.transferId}; " +
                        "treating as terminal failure"
                )
            }
        }
    }

    private fun releaseAllWindowCredits() {
        while (windowCredits.availablePermits < MAX_IN_FLIGHT_CREDITS) {
            windowCredits.release()
        }
    }

    /**
     * Потоковая передача файла со скользящим окном без промежуточного копирования на диск.
     */
    private suspend fun executeFileStreaming(task: FileTransferTask): FileTransferOutcome {
        val masterKey = secretKeyProvider()?.encoded ?: run {
            Log.e(TAG, "Cannot stream file: SecretKey is not available")
            task.completeOnce(FileTransferOutcome.RETRYABLE_NO_TRANSPORT)
            return FileTransferOutcome.RETRYABLE_NO_TRANSPORT
        }

        val sessionKey = AirWireCodec.deriveSessionKey(masterKey, task.transferId)
        val confirmed = AtomicLong(0L)
        val resolver = contentResolver ?: run {
            Log.e(TAG, "Cannot stream file: ContentResolver is not available")
            task.completeOnce(FileTransferOutcome.RETRYABLE_NO_TRANSPORT)
            return FileTransferOutcome.RETRYABLE_NO_TRANSPORT
        }

        val tracker = TransferSendTracker()
        val outcome = try {
            StreamingFileReader(resolver, task.sourceUri).use { reader ->
                streamFileFromReaderWithOutcome(
                    transferId = task.transferId,
                    fileName = task.fileName,
                    expectedSize = task.totalSize,
                    reader = reader,
                    sessionKey = sessionKey,
                    confirmed = confirmed,
                    onProgress = task.onProgress,
                    tracker = tracker
                )
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.e(TAG, "Error streaming file ${task.fileName}: ${e.message}", e)
            tracker.failureOutcome()
        }

        task.onProgress(100)
        task.completeOnce(outcome)
        return outcome
    }

    /**
     * Ядро отправки файла, не зависящее от Android ContentResolver.
     *
     * 1. FILE_META: канонический JSON {"v","name","size","sha256":null}. Имя
     *    сериализуется AirWireCodec с полноценным JSON escaping (как
     *    org.json.JSONObject), а sha256 остаётся null, пока файл не прочитан.
     * 2. FILE_CHUNK: последовательное чтение по 64 КБ; digest обновляется на лету.
     * 3. FILE_EOF (0x07): после последнего data-чанка, с итоговым размером и
     *    потоковым SHA-256. Файл целиком заранее не читается и не хэшируется.
     */
    internal suspend fun streamFileFromReader(
        transferId: UUID,
        fileName: String,
        expectedSize: Long,
        reader: StreamingFileReader,
        sessionKey: ByteArray,
        confirmed: AtomicLong,
        onProgress: (Int) -> Unit = {}
    ): Boolean = streamFileFromReaderWithOutcome(
        transferId = transferId,
        fileName = fileName,
        expectedSize = expectedSize,
        reader = reader,
        sessionKey = sessionKey,
        confirmed = confirmed,
        onProgress = onProgress
    ) == FileTransferOutcome.SUCCESS

    internal suspend fun streamFileFromReaderWithOutcome(
        transferId: UUID,
        fileName: String,
        expectedSize: Long,
        reader: StreamingFileReader,
        sessionKey: ByteArray,
        confirmed: AtomicLong,
        onProgress: (Int) -> Unit = {},
        tracker: TransferSendTracker = TransferSendTracker()
    ): FileTransferOutcome {
        val openedSize = try {
            reader.open()
        } catch (e: Exception) {
            Log.e(TAG, "Cannot open FileDescriptor for $fileName: ${e.message}", e)
            return tracker.failureOutcome()
        }
        val totalSize = if (openedSize >= 0L) openedSize else expectedSize
        if (totalSize < 0L) {
            Log.e(TAG, "Cannot stream $fileName: unknown size")
            return tracker.failureOutcome()
        }
        if (openedSize >= 0L && expectedSize >= 0L && openedSize != expectedSize) {
            Log.w(TAG, "Descriptor size $openedSize differs from requested $expectedSize for $fileName; using descriptor size")
        }

        val acknowledgement = TransferAcknowledgement(confirmed, totalSize)
        transferAcknowledgements[transferId] = acknowledgement
        try {
            // 1. Отправляем метаданные TYPE_FILE_META (0x05) до чтения файла.
            val metaPayload = AirWireCodec.encodeFileMetaJson(
                fileName = fileName,
                size = totalSize,
                sha256 = null // потоковый digest ещё не известен и не требует pre-read
            )
            val metaFrame = AirWireCodec.encodeFrame(
                sessionKey = sessionKey,
                frameType = AirWireCodec.TYPE_FILE_META,
                transferId = transferId,
                byteOffset = 0L,
                payload = metaPayload,
                flags = AirWireCodec.FLAG_URGENT
            )
            if (!sendFileFrameWithRetry(0L, metaFrame, tracker)) {
                Log.e(TAG, "Failed to send FILE_META for $fileName")
                return tracker.failureOutcome()
            }
            if (acknowledgement.terminalResult.isCompleted) {
                return terminalOutcome(acknowledgement.terminalResult.await())
            }

            // 2. Читаем и стримим чанки по 64 КБ из системного дескриптора.
            var currentSentOffset = 0L
            while (currentSentOffset < totalSize) {
                if (isPaused.get()) {
                    delay(200)
                    continue
                }

                if (acknowledgement.terminalResult.isCompleted) {
                    return terminalOutcome(acknowledgement.terminalResult.await())
                }

                // Скользящее окно: ждем свободный кредит, если в полете уже 1 МБ
                windowCredits.acquire()

                if (acknowledgement.terminalResult.isCompleted) {
                    windowCredits.release()
                    return terminalOutcome(acknowledgement.terminalResult.await())
                }

                // Проверяем актуальное подтвержденное смещение (в случае NACK перемотки)
                val ackOffset = confirmed.get()
                if (ackOffset < currentSentOffset && (currentSentOffset - ackOffset) >= MAX_IN_FLIGHT_BYTES) {
                    currentSentOffset = ackOffset
                }

                val chunkPayload = reader.readChunk(currentSentOffset, CHUNK_SIZE)
                if (chunkPayload.isEmpty()) {
                    Log.e(TAG, "Descriptor ended at $currentSentOffset of $totalSize bytes for $fileName")
                    windowCredits.release()
                    return tracker.failureOutcome()
                }

                val isLast = (currentSentOffset + chunkPayload.size >= totalSize)
                val chunkFrame = AirWireCodec.encodeFrame(
                    sessionKey = sessionKey,
                    frameType = AirWireCodec.TYPE_FILE_CHUNK,
                    transferId = transferId,
                    byteOffset = currentSentOffset,
                    payload = chunkPayload,
                    flags = if (isLast) AirWireCodec.FLAG_FINAL_CHUNK else 0
                )

                val sentOk = trySendFrame(tracker) {
                    streamFileChunkViaLan(currentSentOffset, chunkFrame)
                } || trySendFrame(tracker) {
                    streamFileChunkViaIrohOrRelay(currentSentOffset, chunkFrame)
                }

                if (!sentOk) {
                    Log.w(TAG, "Chunk write failed at $currentSentOffset, backing off to ${confirmed.get()}")
                    windowCredits.release()
                    delay(500)
                    currentSentOffset = confirmed.get()
                    continue
                }

                currentSentOffset += chunkPayload.size
                val progressPct = ((confirmed.get().toDouble() / totalSize.toDouble()) * 100).toInt()
                onProgress(progressPct.coerceIn(0, 100))
            }

            if (acknowledgement.terminalResult.isCompleted) {
                return terminalOutcome(acknowledgement.terminalResult.await())
            }

            // 3. После последнего data-чанка отправляем TYPE_FILE_EOF (0x07) с итоговым
            //    размером и SHA-256, накопленным во время чтения.
            val digestedBytes = reader.getDigestedByteCount()
            if (digestedBytes != totalSize) {
                Log.e(TAG, "Streaming SHA-256 covers $digestedBytes of $totalSize bytes for $fileName")
                return tracker.failureOutcome()
            }
            val sha256 = reader.getFinalDigestHex()
            val eofPayload = AirWireCodec.encodeFileEofJson(totalSize, sha256)
            val eofFrame = AirWireCodec.encodeFrame(
                sessionKey = sessionKey,
                frameType = AirWireCodec.TYPE_FILE_EOF,
                transferId = transferId,
                byteOffset = totalSize,
                payload = eofPayload
            )
            if (!sendFileFrameWithRetry(totalSize, eofFrame, tracker)) {
                Log.e(TAG, "Failed to send FILE_EOF for $fileName")
                return tracker.failureOutcome()
            }

            // 4. ACK_FINAL — терминальный результат. Успех/провал завершает
            //    ожидание сразу; 15 секунд — только страховка от полной потери ACK.
            val finalTimeoutMs = 15_000L
            val terminal = withTimeoutOrNull(finalTimeoutMs) {
                acknowledgement.terminalResult.await()
            }
            if (terminal == null) {
                Log.e(TAG, "Timed out waiting for ACK_FINAL for $fileName")
                return tracker.failureOutcome()
            }
            return terminalOutcome(terminal)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.e(TAG, "Error streaming file $fileName: ${e.message}", e)
            releaseAllWindowCredits()
            return tracker.failureOutcome()
        } finally {
            transferAcknowledgements.remove(transferId, acknowledgement)
        }
    }

    private fun terminalOutcome(success: Boolean): FileTransferOutcome =
        if (success) FileTransferOutcome.SUCCESS else FileTransferOutcome.TERMINAL_FAILURE

    private suspend fun trySendFrame(
        tracker: TransferSendTracker,
        send: suspend () -> Boolean
    ): Boolean {
        return try {
            val sent = send()
            if (sent) tracker.markFrameSent()
            sent
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            // The lane may have written bytes before throwing. Never treat an
            // exception as a safe-to-retry no-op.
            tracker.markSendOutcomeUnknown()
            throw e
        }
    }

    private suspend fun sendFileFrameWithRetry(
        byteOffset: Long,
        frame: ByteArray,
        tracker: TransferSendTracker
    ): Boolean {
        if (trySendFrame(tracker) { streamFileChunkViaLan(byteOffset, frame) }) return true
        if (trySendFrame(tracker) { streamFileChunkViaIrohOrRelay(byteOffset, frame) }) return true
        delay(350)
        return trySendFrame(tracker) { streamFileChunkViaLan(byteOffset, frame) } ||
            trySendFrame(tracker) { streamFileChunkViaIrohOrRelay(byteOffset, frame) }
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
