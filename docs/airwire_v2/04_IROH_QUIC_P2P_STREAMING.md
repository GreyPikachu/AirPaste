# Модуль 04: [BACKLOG / НЕ РЕАЛИЗОВАНО] Iroh QUIC P2P (`iroh-ffi` для Kotlin и Swift)

> **СТАТУС: BACKLOG, НЕ РЕАЛИЗОВАНО (TASK-042 — To Do).**
> В репозитории нет `IrohOnDemandNode.kt`, `IrohP2PTransport.kt` или
> `IrohNodeManager.swift`; Android/macOS не подключают `iroh-ffi`/`IrohLib`.
> Текущие вне-домашние каналы: Custom Go WebSocket relay и legacy
> WebRTC/Firebase. Ниже — спецификация для будущей реализации, а не описание
> текущего поведения. Не ссылайтесь на этот модуль как на реализованную функцию
> и не считайте Iroh-тесты выполненными.

> **Инструкция для Планировщика и Разработчика:**
> * **Когда обращаться к этому файлу:** при реализации передачи файлов любого размера (от 50 КБ до 10 ГБ+) между разными сетями (4G/5G LTE ↔ домашний/офисный Wi-Fi) или внутри изолированного корпоративного Wi-Fi (`AP Isolation`) **без собственного VPS-сервера**.
> * **Ключевой протокол:** **Stream-per-Transfer** — на передачу всего файла открывается **ровно один двунаправленный QUIC-стрим**.
> * **Энергосбережение:** **On-Demand Lifecycle** — в режиме ожидания мобильная нода спит (0 мА, сотовый модем в `RRC_IDLE`), пробуждаясь за 150 мс только при начале передачи.

---

## 1. Сборка и подключение `iroh-ffi` (Android & macOS)

### 1.1. Android (`Android/app/build.gradle.kts`) — план, зависимости пока не добавлены
Для предотвращения ошибки `UnsatisfiedLinkError` и соблюдения требования Google Play к выравниванию страниц памяти 16 КБ (Android 15+):

```kotlin
android {
    defaultConfig {
        ndk {
            abiFilters += setOf("arm64-v8a", "x86_64")
        }
    }
    packaging {
        jniLibs {
            useLegacyPackaging = false
        }
    }
}

dependencies {
    // Официальные Kotlin биндинги Iroh
    implementation("computer.iroh:iroh:1.2.0")
    // Хранилище постоянного ключа узла Ed25519
    implementation("androidx.security:security-crypto:1.1.0-alpha06")
}
```

> **Скрипт локальной сборки (план; в текущем репозитории отсутствует):**
> Предполагаемый `scripts/build_iroh_android.sh` нужно будет добавить вместе с
> реализацией TASK-042. Сейчас такого файла нет:
> ```bash
> cargo ndk -t arm64-v8a -t x86_64 -o Android/app/src/main/jniLibs build --release
> ```

### 1.2. macOS (`Xcode / Swift Package Manager`) — план, пакет пока не подключён
1. Подключите SwiftPM пакет `https://github.com/n0-computer/iroh-ffi` (таргет `IrohLib`).
2. В таргете проекта добавьте системные фреймворки `SystemConfiguration.framework` и `CoreWLAN.framework`.

---

## 2. On-Demand жизненный цикл и постоянный ключ Ed25519 на Android (`IrohOnDemandNode.kt`) — целевой код

Этот класс предотвращает разряд батареи: в режиме покоя нода закрыта, keepalive-пинги отсутствуют. Постоянный `SecretKey` исключает сброс сопряжения при перезапуске приложения:

```kotlin
package com.example.airpaste.transport

import android.content.Context
import android.util.Log
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey
import computer.iroh.*
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.security.SecureRandom

class IrohOnDemandNode(private val context: Context) {
    companion object {
        private const val TAG = "IrohOnDemandNode"
        val AIRWIRE_ALPN: ByteArray = "airpaste/airwire/v3".toByteArray(Charsets.UTF_8)
        private const val PREF_KEY_SECRET = "iroh_ed25519_secret_v3"
        private const val IDLE_TIMEOUT_MS = 45_000L // Засыпаем через 45 сек неактивности
    }

    private val mutex = Mutex()
    private var endpoint: Endpoint? = null
    private var idleJob: Job? = null
    private val scope = CoroutineScope(Dispatchers.IO + SupervisorJob())

    /**
     * Извлекает постоянный 32-байтный сид ключа из EncryptedSharedPreferences или создает новый.
     */
    private fun getOrCreateSecretKey(): ByteArray {
        val masterKey = MasterKey.Builder(context).setKeyScheme(MasterKey.KeyScheme.AES256_GCM).build()
        val prefs = EncryptedSharedPreferences.create(
            context, "airpaste_iroh_secure", masterKey,
            EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
            EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM
        )
        val existing = prefs.getString(PREF_KEY_SECRET, null)
        if (existing != null) {
            return android.util.Base64.decode(existing, android.util.Base64.DEFAULT)
        }
        val newKey = ByteArray(32).also { SecureRandom().nextBytes(it) }
        prefs.edit().putString(PREF_KEY_SECRET, android.util.Base64.encodeToString(newKey, android.util.Base64.DEFAULT)).apply()
        return newKey
    }

    /**
     * Мгновенно пробуждает или возвращает активный эндпоинт Iroh.
     */
    suspend fun acquireEndpoint(): Endpoint = mutex.withLock {
        idleJob?.cancel()
        endpoint?.let { return it }

        val secretKeyBytes = getOrCreateSecretKey()
        val options = EndpointOptions(
            preset = presetN0(), // Подключает бесплатные публичные релеи n0.computer
            alpns = listOf(AIRWIRE_ALPN),
            secretKey = secretKeyBytes
        )
        val bound = Endpoint.bind(options)
        endpoint = bound
        Log.i(TAG, "Iroh Endpoint online. NodeId: ${bound.id()}")
        bound
    }

    /**
     * Продлевает таймер активности или усыпляет ноду по завершении передачи.
     */
    fun releaseEndpoint() {
        idleJob?.cancel()
        idleJob = scope.launch {
            delay(IDLE_TIMEOUT_MS)
            mutex.withLock {
                endpoint?.let {
                    Log.i(TAG, "Idle timeout reached. Shutting down Iroh node to save battery (0 mA).")
                    it.shutdown()
                    endpoint = null
                }
            }
        }
    }
}
```

---

## 3. Полнодуплексный стриминг файлов на Android (`IrohP2PTransport.kt`) — целевой код

Реализует паттерн **Stream-per-Transfer**: файл передается непрерывно в одном QUIC-стриме, а кадры `TYPE_ACK` принимаются из обратного канала асинхронно:

```kotlin
package com.example.airpaste.transport

import android.content.Context
import android.util.Log
import computer.iroh.*
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.util.UUID

class IrohP2PTransport(
    private val onDemandNode: IrohOnDemandNode
) {
    companion object {
        private const val TAG = "IrohP2PTransport"
    }

    /**
     * Открывает соединение к Mac и возвращает единый двунаправленный стрим для файла.
     */
    suspend fun openTransferStream(macTicketString: String): BiStream = withContext(Dispatchers.IO) {
        val ep = onDemandNode.acquireEndpoint()
        // В UniFFI биндингах iroh метод называется строго fromString!
        val ticket = EndpointTicket.fromString(macTicketString.trim())
        val conn = ep.connect(ticket.endpointAddr(), IrohOnDemandNode.AIRWIRE_ALPN)
        val biStream = conn.openBi()
        Log.i(TAG, "Opened single QUIC TransferStream to Mac.")
        biStream
    }

    /**
     * Потоковая передача чанка 64 КБ в открытый QUIC-стрим.
     */
    suspend fun streamChunk(stream: BiStream, rawFrame: ByteArray) = withContext(Dispatchers.IO) {
        stream.send().writeAll(rawFrame)
    }

    /**
     * Асинхронное чтение входящих кадров подтверждения (ACK) из встречного потока QUIC.
     */
    suspend fun readControlReply(stream: BiStream, sizeLimit: Long = 1024L): ByteArray = withContext(Dispatchers.IO) {
        stream.recv().readToEnd(sizeLimit.toULong())
    }

    suspend fun finishStream(stream: BiStream) = withContext(Dispatchers.IO) {
        stream.send().finish()
        onDemandNode.releaseEndpoint()
    }
}
```

---

## 4. Приёмник QUIC-стримов на macOS (`IrohNodeManager.swift`) — целевой код

На macOS узел Iroh поднимается заблаговременно (при старте приложения), сохраняет постоянный ключ в Keychain и обрабатывает входящие подключения через **двухфазный handshake**:

```swift
import Foundation
import IrohLib
import CryptoKit
import OSLog

@MainActor
final class IrohNodeManager: ObservableObject {
    static let shared = IrohNodeManager()

    private let logger = Logger(subsystem: "com.gp.AirPaste", category: "IrohNodeManager")
    private let alpn = Data("airpaste/airwire/v3".utf8)

    @Published private(set) var localTicketString: String = ""
    @Published private(set) var isListening: Bool = false

    private var endpoint: Endpoint?
    private var acceptLoopTask: Task<Void, Never>?

    func startNode() {
        guard acceptLoopTask == nil else { return }

        acceptLoopTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self = self else { return }
            do {
                let options = EndpointOptions(
                    preset: presetN0(),
                    alpns: [self.alpn]
                )
                let ep = try await Endpoint.bind(options: options)
                let ticket = try EndpointTicket(addr: ep.addr()).description

                await MainActor.run {
                    self.endpoint = ep
                    self.localTicketString = ticket
                    self.isListening = true
                }
                self.logger.info("macOS Iroh QUIC Node ready. Local Ticket: \(ticket)")

                // Главный цикл приёма входящих подключений
                while !Task.isCancelled, let incoming = try await ep.acceptNext() {
                    Task.detached(priority: .userInitiated) {
                        await self.handleIncomingHandshake(incoming)
                    }
                }
            } catch {
                self.logger.error("Failed to bind Iroh Endpoint: \(error.localizedDescription)")
            }
        }
    }

    /// Двухфазный Handshake в Swift UniFFI: incoming.accept() -> accepting.connect() -> Connection
    private nonisolated func handleIncomingHandshake(_ incoming: Incoming) async {
        do {
            let accepting = try await incoming.accept()
            let connection = try await accepting.connect()

            // Принимаем стрим передачи файла (Stream-per-Transfer)
            while !Task.isCancelled {
                let bi = try await connection.acceptBi()
                Task.detached(priority: .userInitiated) {
                    await self.processTransferStream(bi)
                }
            }
        } catch {
            // Соединение закрыто после завершения передачи
        }
    }

    /// Непрерывная обработка фреймов файла внутри одного QUIC-стрима
    private nonisolated func processTransferStream(_ bi: BiStream) async {
        let parser = StreamFrameParser()
        let saveDir = URL(
            fileURLWithPath: UserDefaults.standard.string(forKey: "save_directory")
                ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("AirPaste").path
        )

        do {
            while !Task.isCancelled {
                // Читаем порции байтов из стрима (до 66 КБ за чтение)
                let chunkBytes = try await bi.recv().read(size: 66 * 1024)
                if chunkBytes.isEmpty { break } // Конец стрима

                guard let masterKey = SecurityManager.shared.currentKey else { break }

                parser.feed(Data(chunkBytes), onFrameParsed: { header, rawFrame in
                    Task {
                        // Выводим сессионный ключ через HKDF для данного файла
                        let sessionKey = AirWireHkdf.deriveSessionKey(masterKey: masterKey, transferId: header.transferId)
                        if let decoded = try? StreamFrameParser.decodeSingleFrame(rawFrame, using: sessionKey) {
                            if let reply = await AirWireReceiverActor.shared.processIncomingFrame(
                                header: decoded.header,
                                payload: decoded.payload,
                                saveDirectory: saveDir
                            ) {
                                try? await bi.send().writeAll(buf: reply)
                            }
                        }
                    }
                }, onError: { error in
                    self.logger.error("Parser framing error: \(error.localizedDescription)")
                })
            }
        } catch {
            logger.warning("Transfer stream closed: \(error.localizedDescription)")
        }
    }
}
```
