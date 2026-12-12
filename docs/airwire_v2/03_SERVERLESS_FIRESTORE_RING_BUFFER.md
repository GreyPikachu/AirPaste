# Модуль 03: Облегчённый сигнальный, буферный и Rendezvous контур Firestore (`FirebaseClipboardAndRendezvousRelay` — строго до 50 КБ)

> **Статус на 2026-12-12.** Firestore используется для текста/сигналов. Поле
> `irohTicket` в схеме Rendezvous — **зарезервировано под backlog TASK-042**;
> Iroh в текущем коде нет. Текущий `PairingView.swift` кладёт в QR строку
> `airpaste3://pair?k=...&s=...&ip=...&port=...&name=...&relay=...` и не
> публикует отдельный зашифрованный Rendezvous-документ с тяжёлыми билетами.
> Relay URL из QR должен быть `wss://` в production и сопровождаться токеном;
> cleartext `ws://` допустим только как debug/локальный сценарий.

> **Инструкция для Планировщика и Разработчика:**
> * **Когда обращаться к этому файлу:** при настройке синхронизации текстового
>   буфера обмена, обмена лёгкими превью (< 50 КБ) и **будущего** двухфазного
>   Rendezvous-сопряжения. Текущий QR уже содержит LAN IP/порт/имя/relay URL;
>   компактный 55-символьный QR и обмен Iroh-билетами — backlog TASK-042.
> * **Архитектурный вердикт:** Кольцевой буфер для тяжёлых файлов в Firestore **полностью ликвидирован**. Попытка качать файлы через Firestore вызывала бан суточных квот (20 000 записей Spark) и потолок скорости 512 КБ/с. Firestore выполняет строго роль мгновенного облачного сигнального релея.

---

## 1. Схема двухфазного сопряжения (Rendezvous Protocol)

Целевая схема (не реализована полностью): QR содержит ультракороткую строку,
а тяжёлая сетевая информация (будущий Iroh EndpointTicket, адреса LAN IP и
WebSocket Relay) передаётся через зашифрованный документ Firestore. В текущем
коде LAN IP, порт, имя и relay URL уже находятся в QR.

```text
1. Mac: Генерирует MasterKey + SessionUUID
2. Mac: Пишет в Firestore документ airpaste_pair/{SessionUUID}:
   {
     "payload": AES_GCM_Encrypt(MasterKey, JSON {
        "irohTicket": "endpoint... (reserved; TASK-042 backlog, currently unused)",
        "lan": ["192.168.1.5:54321"],
        "relayUrl": "wss://..."
     }),
     "createdAt": ServerTimestamp()
   }
3. Mac: Показывает QR-код (55 символов):
   airpaste3://pair?k=<MasterKeyBase64>&s=<SessionUUID>
4. Android: Сканирует лёгкий QR (Level H, 29x29 модулей)
5. Android: Читает airpaste_pair/{SessionUUID}, расшифровывает и сразу получает все сетевые координаты!
6. Android: Удаляет airpaste_pair/{SessionUUID} из Firestore.
```

---

## 2. Реализация отправки сигналов и текста на Android (`FirebaseSignalRelay.kt`)

```kotlin
package com.example.airpaste.transport

import android.util.Base64
import android.util.Log
import com.example.airpaste.crypto.AirWireCodec
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.URL

class FirebaseSignalRelay(
    private val projectId: String,
    private val apiKey: String,
    private val roomId: String
) {
    companion object {
        private const val TAG = "FirebaseSignalRelay"
        const val MAX_ALLOWED_RAW_BYTES = 50 * 1024 // Жёсткий лимит 50 КБ для защиты квот Spark
    }

    suspend fun sendRawFrameSuspend(rawFrame: ByteArray): Boolean = withContext(Dispatchers.IO) {
        if (rawFrame.size > MAX_ALLOWED_RAW_BYTES) {
            Log.w(TAG, "Frame of ${rawFrame.size} bytes rejected: Firestore is limited to <= 50 KB!")
            return@withContext false
        }

        val base64Frame = Base64.encodeToString(rawFrame, Base64.NO_WRAP)
        val fields = JSONObject().apply {
            put("frame", JSONObject().put("stringValue", base64Frame))
            put("sender", JSONObject().put("stringValue", "android"))
            put("updatedAt", JSONObject().put("integerValue", System.currentTimeMillis().toString()))
        }
        val body = JSONObject().put("fields", fields).toString()

        try {
            val url = URL("https://firestore.googleapis.com/v1/projects/$projectId/databases/(default)/documents/airpaste/$roomId?updateMask.fieldPaths=frame&updateMask.fieldPaths=sender&updateMask.fieldPaths=updatedAt&key=$apiKey")
            val conn = (url.openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                setRequestProperty("X-HTTP-Method-Override", "PATCH")
                setRequestProperty("Content-Type", "application/json; charset=UTF-8")
                doOutput = true
                connectTimeout = 3000
                readTimeout = 3000
            }

            OutputStreamWriter(conn.outputStream, "UTF-8").use { it.write(body) }
            val code = conn.responseCode
            conn.disconnect()
            code in 200..299
        } catch (e: Exception) {
            Log.w(TAG, "Firestore signal write failed: ${e.message}")
            false
        }
    }
}
```

---

## 3. Приёмник сигналов и текста на macOS (`FirebaseSignalReceiver.swift`)

Слушает изменения документа `airpaste/\(roomId)` через Firebase iOS/macOS SDK, безопасно приводит типы через `NSNumber` и передаёт входящие фреймы в единый актор:

```swift
import Foundation
import FirebaseFirestore
import CryptoKit
import OSLog

final class FirebaseSignalReceiver {
    private let logger = Logger(subsystem: "com.gp.AirPaste", category: "FirebaseReceiver")
    private var listenerRegistration: ListenerRegistration?
    private var lastSeenTimestamp: Int64 = 0

    func startListening(
        roomId: String,
        symmetricKeyProvider: @escaping () -> SymmetricKey?,
        onFrameReceived: @escaping (Data) -> Void
    ) {
        stopListening()
        let db = Firestore.firestore()
        let docRef = db.document("airpaste/\(roomId)")

        listenerRegistration = docRef.addSnapshotListener { [weak self] snapshot, error in
            guard let self = self, let snapshot = snapshot, snapshot.exists,
                  let data = snapshot.data() else { return }

            // Безопасное извлечение sender и timestamp через NSNumber
            guard let sender = data["sender"] as? String, sender != "macos" else { return }

            let timestamp = (data["updatedAt"] as? NSNumber)?.int64Value ?? 0
            guard timestamp > self.lastSeenTimestamp else { return }
            self.lastSeenTimestamp = timestamp

            guard let base64Frame = data["frame"] as? String,
                  let rawFrame = Data(base64Encoded: base64Frame) else { return }

            onFrameReceived(rawFrame)
        }
        logger.info("Firestore signal listener active on room: \(roomId)")
    }

    func stopListening() {
        listenerRegistration?.remove()
        listenerRegistration = nil
    }
}
```
