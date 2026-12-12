# Модуль 02: Приоритетный диспетчер `Outbox`, скользящее окно подтверждений и математическая докачка (`NACK_RESUME`)

> **Статус на 2026-12-12.** Текущий `ResumableOutboxEngine.kt` использует окно
> **1 МБ (1024 КБ = 16 кредитов по 64 КБ)**, а не 512 КБ. `FILE_META` сейчас
> собирается интерполяцией только из `name` и `size` (без `v` и `sha256`),
> `FILE_EOF 0x07` отсутствует, а `ACK_FINAL` обрабатывается как
> `confirmed = header.byteOffset`. Это расходится с замороженным контрактом;
> исправления — TASK-053/055. Фрагменты кода ниже — **целевой reference**, а не
> дословная копия текущего файла. Iroh/QUIC — backlog (TASK-042), фактический
> fallback — Custom Go relay / legacy.

> **Инструкция для Планировщика и Разработчика:**
> * **Когда обращаться к этому файлу:** при реализации очереди отправки задач, параллельной обработки срочного текста буфера обмена (P0) и тяжёлых файлов, управления подтверждениями смещений (`confirmedByteOffset`) и возобновления прерванного стриминга на Android и macOS.
> * **Какие Agent Skills активировать:**
>   * `claude-android-ninja` (локально в `.agents/skills/claude-android-ninja`).
>   * `swift-concurrency-pro` (локально в `.agents/skills/swift-concurrency-pro`).

---

## 1. Архитектура неблокирующего диспетчера `Outbox`

Главная архитектурная проблема v2 заключалась в блокировке цикла `select` во время передачи файла (Head-of-Line Blocking). В AirWire v3 обработка срочного текста буфера обмена (`urgentQueue`) и стриминг файлов (`fileTransferQueue`) **полностью изолированы в параллельных корутинах**:

```mermaid
flowchart TD
    UserCopy["Пользователь копирует текст"] --> UrgentQueue["UrgentQueue (Channel.UNLIMITED)"]
    UrgentQueue --> UrgentWorker["UrgentDispatcher (Coroutine P0)"]
    UrgentWorker --> FastLan{"LAN сокет готов?"}
    FastLan -- "Да (0-5 мс)" --> SendLan["Отправка кадра 0x02 в LAN TCP"]
    FastLan -- "Нет" --> SendCloud["Параллельно: Go Relay WSS + Firestore (<50KB)"]

    UserShare["Пользователь отправляет файл"] --> FileQueue["FileTransferQueue (Channel.BUFFERED)"]
    FileQueue --> FileWorker["FileStreamingWorker (Изолированная Coroutine)"]
    FileWorker --> SlidingWindow["Sliding Window Engine (In-Flight <= 1 MB)"]
    SlidingWindow --> StreamLan{"LAN доступен?"}
    StreamLan -- "Да" --> PersistentTcp["Persistent LAN TCP Stream"]
    StreamLan -- "Нет" --> Relay["Custom Go WebSocket Relay / legacy fallback<br/>(Iroh — backlog, не реализовано)"]
```

---

## 2. Скользящее окно отправки и подтверждений на Android (`ResumableOutboxEngine.kt`)

```kotlin
package com.example.airpaste.transport

import android.content.Context
import android.net.Uri
import android.util.Log
import com.example.airpaste.crypto.AirWireCodec
import com.example.airpaste.crypto.AirWireHkdf
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import java.io.FileInputStream
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong

class ResumableOutboxEngine(
    private val context: Context,
    private val masterKeyProvider: () -> ByteArray?,
    private val streamViaPersistentLan: suspend (ByteArray) -> Boolean,
    private val streamViaRelayOrLegacy: suspend (ByteArray, (AirWireCodec.FrameHeader, ByteArray) -> Unit) -> Boolean,
    private val sendViaCustomRelay: suspend (ByteArray) -> Boolean,
    private val sendViaFirestoreSignal: suspend (ByteArray) -> Boolean,
    private val isLanReady: () -> Boolean,
    private val isCustomRelayReady: () -> Boolean
) {
    companion object {
        private const val TAG = "ResumableOutbox"
        const val MAX_IN_FLIGHT_BYTES = 1024L * 1024L // Текущее окно: 1 МБ (16 чанков)
        const val CHUNK_SIZE = AirWireCodec.STANDARD_CHUNK_SIZE // 64 КБ
    }

    private val scope = CoroutineScope(Dispatchers.IO + SupervisorJob())
    private val urgentQueue = Channel<ByteArray>(Channel.UNLIMITED)
    private val fileTransferQueue = Channel<FileJob>(Channel.BUFFERED)

    // Математически строгие счетчики подтверждений от приёмника
    private val confirmedOffsets = ConcurrentHashMap<UUID, AtomicLong>()

    data class FileJob(
        val transferId: UUID,
        val fileUri: Uri,
        val fileName: String,
        val totalSize: Long,
        val onProgress: (Long, Long) -> Unit,
        val onComplete: (Boolean) -> Unit
    )

    init {
        startUrgentWorker()
        startFileTransferWorker()
    }

    /**
     * P0 Worker: Немедленная отправка текста буфера обмена без единой миллисекунды задержки.
     */
    private fun startUrgentWorker() = scope.launch {
        for (urgentFrame in urgentQueue) {
            try {
                var sent = false
                if (isLanReady()) {
                    sent = streamViaPersistentLan(urgentFrame)
                }
                if (!sent && isCustomRelayReady()) {
                    sent = sendViaCustomRelay(urgentFrame)
                }
                if (!sent) {
                    sendViaFirestoreSignal(urgentFrame)
                }
            } catch (e: Exception) {
                Log.w(TAG, "Urgent dispatch error: ${e.message}")
            }
        }
    }

    /**
     * File Worker: Изолированный стриминг файлов со скользящим окном и потоковым SHA-256.
     */
    private fun startFileTransferWorker() = scope.launch {
        for (job in fileTransferQueue) {
            executeResumableStream(job)
        }
    }

    fun enqueueUrgentFrame(frame: ByteArray) {
        urgentQueue.trySend(frame)
    }

    fun enqueueFileJob(job: FileJob) {
        fileTransferQueue.trySend(job)
    }

    /**
     * Вызывается транспортом при получении обратного кадра подтверждения (TYPE_ACK / TYPE_ACK_FINAL).
     */
    fun onAckReceived(transferId: UUID, ackByteOffset: Long) {
        val current = confirmedOffsets[transferId] ?: return
        // Инвариант 1: Монотонность подтверждения
        current.updateAndGet { prev -> maxOf(prev, ackByteOffset) }
    }

    private suspend fun executeResumableStream(job: FileJob) {
        val masterKey = masterKeyProvider() ?: run {
            job.onComplete(false)
            return
        }
        val sessionKey = AirWireHkdf.deriveSessionKey(masterKey, job.transferId)
        val confirmed = confirmedOffsets.getOrPut(job.transferId) { AtomicLong(0L) }

        val pfd = context.contentResolver.openFileDescriptor(job.fileUri, "r") ?: run {
            job.onComplete(false)
            return
        }

        FileInputStream(pfd.fileDescriptor).use { fis ->
            val channel = fis.channel
            val digest = MessageDigest.getInstance("SHA-256")
            val buffer = ByteArray(CHUNK_SIZE)
            var sentOffset = confirmed.get()

            while (sentOffset < job.totalSize) {
                // Скользящее окно (Flow Control): ждем, пока in-flight байты не уменьшатся
                while ((sentOffset - confirmed.get()) >= MAX_IN_FLIGHT_BYTES) {
                    delay(10)
                }

                channel.position(sentOffset)
                val bytesRead = fis.read(buffer)
                if (bytesRead <= 0) break

                val chunkBytes = if (bytesRead == CHUNK_SIZE) buffer else buffer.copyOf(bytesRead)
                digest.update(chunkBytes)

                val frame = AirWireCodec.encodeFrame(
                    sessionKey = sessionKey,
                    frameType = 0x06.toByte(), // TYPE_FILE_CHUNK
                    transferId = job.transferId,
                    byteOffset = sentOffset,
                    payload = chunkBytes
                )

                // Отправляем чанк в активный транспорт (LAN TCP -> Custom Relay -> legacy)
                val sentOk = if (isLanReady()) {
                    streamViaPersistentLan(frame)
                } else {
                    streamViaRelayOrLegacy(frame) { header, payload ->
                        if (header.frameType == 0xFE.toByte()) {
                            onAckReceived(header.transferId, header.byteOffset)
                        }
                    }
                }

                if (!sentOk) {
                    Log.w(TAG, "Stream paused at offset $sentOffset. Reconnecting...")
                    delay(500)
                    sentOffset = confirmed.get() // Откатываемся к последнему подтвержденному приёмником
                    continue
                }

                sentOffset += bytesRead
                job.onProgress(confirmed.get(), job.totalSize)
            }

            // Ждем финального подтверждения всех байтов
            withTimeoutOrNull(10000L) {
                while (confirmed.get() < job.totalSize) { delay(20) }
            }

            // Отправляем финальный кадр EOF с посчитанным на лету хэшем SHA-256
            val finalHash = digest.digest()
            val eofFrame = AirWireCodec.encodeFrame(
                sessionKey = sessionKey,
                frameType = 0x07.toByte(), // TYPE_FILE_EOF
                transferId = job.transferId,
                byteOffset = job.totalSize,
                payload = finalHash
            )

            if (isLanReady()) streamViaPersistentLan(eofFrame) else streamViaRelayOrLegacy(eofFrame) { _, _ -> }
            job.onComplete(true)
        }
    }
}
```

> **ACK_FINAL в контракте:** `byteOffset` = итоговый размер файла, `payload[0]`
> = `0x01` (успех) или `0x00` (терминальная ошибка). Android завершает transfer
> по `ACK_FINAL` и не запускает legacy resend после терминального результата
> (TASK-052/053).

---

## 3. Приёмник файлов с защитой от десинхронизации хеша (`FileTransferResumeTracker.swift`)

В текущем классе есть overlap-protection для потокового хэшера и **Watchdog
Reaper**. SHA-256 проверяется по `FILE_EOF` до atomic commit (TASK-055/056).

```swift
import Foundation
import CryptoKit
import OSLog

public actor FileTransferResumeTracker {
    public static let shared = FileTransferResumeTracker()

    private let logger = Logger(subsystem: "com.gp.AirPaste", category: "ResumeTracker")

    public struct TransferState {
        public let transferId: UUID
        public let fileName: String
        public let totalSize: UInt64
        public let stagingURL: URL
        public let destinationURL: URL
        public let fileHandle: FileHandle
        public var contiguousBytesWritten: UInt64
        public var streamingHasher: SHA256
        public var lastActivity: Date
    }

    private var activeStates: [UUID: TransferState] = [:]
    private var completedTransfers: [UUID: Bool] = [:] // Защита от Zombie Rewind

    private init() {
        // Watchdog Reaper: каждые 60 секунд очищает сессии, неактивные более 10 минут
        Task.detached(priority: .background) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)
                await self?.reapStaleSessions()
            }
        }
    }

    /// Регистрирует входящую сессию файла при получении кадра 0x05 TYPE_FILE_META.
    public func registerTransfer(
        header: AirWireHeader,
        fileName: String,
        totalSize: UInt64,
        saveDirectory: URL
    ) throws {
        if completedTransfers[header.transferId] == true { return }
        if activeStates[header.transferId] != nil { return }

        let stagingURL = saveDirectory.appendingPathComponent(".airpaste_staging_\(header.transferId.uuidString)")
        if !FileManager.default.fileExists(atPath: stagingURL.path) {
            FileManager.default.createFile(atPath: stagingURL.path, contents: nil)
        }

        let handle = try FileHandle(forWritingTo: stagingURL)
        let destinationURL = saveDirectory.appendingPathComponent(fileName)

        activeStates[header.transferId] = TransferState(
            transferId: header.transferId,
            fileName: fileName,
            totalSize: totalSize,
            stagingURL: stagingURL,
            destinationURL: destinationURL,
            fileHandle: handle,
            contiguousBytesWritten: 0,
            streamingHasher: SHA256(),
            lastActivity: Date()
        )
        logger.info("Registered file transfer session: \(fileName) (\(totalSize) bytes)")
    }

    /// Записывает чанк 64 КБ строго по его ByteOffset с защитой от двойного хеширования.
    public func writeChunk(
        header: AirWireHeader,
        payload: Data
    ) throws -> (ackOffset: UInt64, isComplete: Bool) {
        if completedTransfers[header.transferId] == true {
            return (header.byteOffset + UInt64(payload.count), true)
        }

        guard var state = activeStates[header.transferId] else {
            // Если сессия не найдена, требуем начать с 0
            return (0, false)
        }

        state.lastActivity = Date()

        // Записываем чанк на диск по его абсолютному смещению
        try state.fileHandle.seek(toOffset: header.byteOffset)
        try state.fileHandle.write(contentsOf: payload)

        // Защита SHA-256 от перекрывающихся байтов при перемотке (докачке):
        // Скармливаем в хешер только байты, превышающие уже непрерывно записанные!
        if header.byteOffset + UInt64(payload.count) > state.contiguousBytesWritten {
            let overlap = state.contiguousBytesWritten > header.byteOffset
                ? Int(state.contiguousBytesWritten - header.byteOffset)
                : 0
            let freshBytes = payload.dropFirst(overlap)
            if !freshBytes.isEmpty {
                state.streamingHasher.update(data: freshBytes)
                state.contiguousBytesWritten += UInt64(freshBytes.count)
            }
        }

        activeStates[header.transferId] = state
        return (state.contiguousBytesWritten, state.contiguousBytesWritten >= state.totalSize)
    }

    /// Финализирует файл при получении кадра 0x07 TYPE_FILE_EOF со сверкой хэша.
    public func finalizeTransfer(transferId: UUID, expectedHash: Data) throws -> Bool {
        guard let state = activeStates[transferId] else {
            return completedTransfers[transferId] == true
        }

        guard state.contiguousBytesWritten == state.totalSize else {
            logger.error("Refusing commit: size mismatch for \(state.fileName)")
            return false
        }

        try? state.fileHandle.close()
        let computedHash = Data(state.streamingHasher.finalize())

        if computedHash != expectedHash {
            logger.error("SHA-256 Mismatch for \(state.fileName)! Staging file preserved for inspection.")
            return false
        }

        // Контракт: collision-safe атомарный rename (RENAME_EXCL),
        // существующий destination не удаляется и не перезаписывается.
        let finalURL = try commitStagingFile(
            stagingURL: state.stagingURL,
            requestedName: state.fileName,
            saveDirectory: state.destinationURL.deletingLastPathComponent()
        )

        activeStates.removeValue(forKey: transferId)
        completedTransfers[transferId] = true
        logger.info("Transfer completed (target reference; hash verified only when META/EOF supplied): \(finalURL.path)")
        return true
    }

    public func cancelTransfer(transferId: UUID) {
        guard let state = activeStates.removeValue(forKey: transferId) else { return }
        try? state.fileHandle.close()
        try? FileManager.default.removeItem(at: state.stagingURL)
        logger.warning("Cancelled transfer: \(transferId)")
    }

    private func reapStaleSessions() {
        let now = Date()
        for (id, state) in activeStates {
            if now.timeIntervalSince(state.lastActivity) > 600 { // 10 минут таймаут
                logger.warning("Reaping stale transfer session: \(id)")
                try? state.fileHandle.close()
                try? FileManager.default.removeItem(at: state.stagingURL)
                activeStates.removeValue(forKey: id)
            }
        }
    }
}
```
