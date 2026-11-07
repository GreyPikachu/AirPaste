# Архитектура транспортного ядра AirPaste (AirWire v3 — KISS + Iroh QUIC P2P)

Данный документ описывает эталонную промышленную архитектуру передачи данных **AirWire v3**, устраняющую все 12 критических векторов отказа, выявленных в ходе трех раундов состязательного Red-Team аудита (Архитектор, Прагматик, Критик).

В основу AirWire v3 положены принципы **KISS (Keep It Simple, Stupid)**:
1. Единый бинарный контракт кадра с абсолютным байтовым смещением **`ByteOffset: UInt64 BE`** и единым размером чанка **64 КБ (`65 536` байт)**.
2. Сессионные подключи через **HKDF-SHA256 (RFC 5869)** для защиты от коллизий 96-битных nonce AES-GCM при гигабайтных передачах.
3. Полноценная поддержка всех 4 сценариев передачи:
   * **Сценарий 1 (LAN Wi-Fi):** Долгоживущий потоковый TCP-сокет (`PersistentLanSession`) со скоростью до 100 МБ/с.
   * **Сценарий 2 (Вне дома, без своего VPS):** **[Iroh QUIC P2P (`iroh-ffi`)](https://github.com/n0-computer/iroh-ffi)** с автоматическим UDP Hole Punching и бесплатными релеями `n0.computer` без абонентской платы.
   * **Сценарий 3 (Вне дома, со своим сервером):** Опциональный быстрый WebSocket Relay (`server/relay.go`).
   * **Сценарий 4 (Серверный буфер обмена и Rendezvous):** Firebase Firestore (текст буфера обмена < 50 КБ и 2-уровневое сопряжение через компактный 55-символьный QR-код).

---

## 1. Сводная таблица устранённых архитектурных уязвимостей v2

| Уязвимость v2 | Причина отказа в реальном мире (Proof-of-Flaw) | Решение в AirWire v3 | Модуль документации |
| :--- | :--- | :--- | :--- |
| **1. Зоопарк размеров чанков (64 / 32 / 512 КБ)** | При смене сети позиция `seek()` рассчитывалась как `chunkIndex * size`, что приводило к сдвигу на десятки МБ и дырам из нулей. | Единый размер чанка 64 КБ во всех каналах + явное 8-байтное поле `ByteOffset: UInt64 BE` в заголовке кадра. | [01_CODEC](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/01_CODEC_AND_STREAM_FRAMING_FSM.md) |
| **2. Риск коллизии 96-битного Nonce AES-GCM** | Передача 10 ГБ файла одним мастер-ключом на случайных nonce приближала вероятность коллизии (Birthday paradox) к критической черте. | Деривация уникального сессионного подключа для каждого файла через **HKDF-SHA256**: `sessionKey = HKDF(masterKey, transferUUID)`. | [01_CODEC](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/01_CODEC_AND_STREAM_FRAMING_FSM.md) |
| **3. Попытка качать файлы через Firestore Ring Buffer** | Лимит Firestore 1 запись/сек на документ ограничивал скорость до 512 КБ/с, а 5 передач выжигали суточную квоту Spark (20 000 записей). | **Ампутация передачи файлов через Firestore.** Firestore используется **строго** для текста, QR-рандеву и превью < 50 КБ. | [03_FIRESTORE](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/03_SERVERLESS_FIRESTORE_RING_BUFFER.md) |
| **4. Провал WebRTC без TURN между 4G и Wi-Fi** | Прямой UDP-пробив через STUN между мобильным CGNAT и Symmetric NAT роутера падает в 95% случаев, а библиотека `libwebrtc` весит 30+ МБ. | **Переход на Iroh QUIC P2P (`iroh-ffi`):** прямой QUIC Hole Punching + встроенные бесплатные релеи `n0.computer` из коробки. | [04_IROH_QUIC](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/04_IROH_QUIC_P2P_STREAMING.md) |
| **5. Открытие QUIC-потока `openBi()` на каждый чанк** | Создание стрима на каждый 64 КБ чанк добавляло 1 RTT задержки и упиралось в лимит стримов QUIC, ограничивая скорость до 640 КБ/с. | **Stream-per-Transfer:** один непрерывный QUIC-стрим на всю передачу файла с прокачкой байтов на полной скорости канала. | [04_IROH_QUIC](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/04_IROH_QUIC_P2P_STREAMING.md) |
| **6. Постоянная работа Iroh в фоне высаживала батарею (15%/ночь)** | Keepalive-пингы QUIC будили радиомодуль смартфона в режиме Doze, приводя к разряду аккумулятора. | **On-Demand узел:** мобильный узел Iroh спит (`endpoint = null`) и просыпается по сигналу из Firestore только в момент передачи. | [04_IROH_QUIC](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/04_IROH_QUIC_P2P_STREAMING.md) |
| **7. Новый `Socket()` на каждый чанк в LAN (`TIME_WAIT`)** | На 1 ГБ создавалось 16 384 сокета, что исчерпывало порты Linux за 40 секунд (`BindException`) и роняло скорость. | **Долгоживущий сокет `PersistentLanSession`** с потоковым чтением кадров и Circuit Breaker при выходе из домашней сети. | [05_ANDROID_SERVICE](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/05_ANDROID_SERVICE_AND_DOZE_LIFECYCLE.md) |
| **8. Копирование файлов в `/cache` и зависание UI на SHA-256** | Копирование 2 ГБ видео требовало 2 ГБ флеш-памяти, а предварительный хэш на 2 минуты намертво вешал Share Sheet. | **Zero-Copy стриминг из `ContentResolver.openFileDescriptor`** с расчётом SHA-256 на лету в фоновом потоке. | [05_ANDROID_SERVICE](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/05_ANDROID_SERVICE_AND_DOZE_LIFECYCLE.md) |
| **9. Чёрная дыра для файлов в `AirWireReceiverActor.swift`** | Проверка `if header.totalChunks == 1` выбрасывала все чанки файлов > 64 КБ, возвращая ложный `ACK` отправителю. | Полный роутинг `0x05 FILE_META` и `0x06 FILE_CHUNK` в `FileTransferResumeTracker` с отправкой ACK **строго после записи на диск**. | [06_MACOS_RECEIVER](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/06_MACOS_RECEIVER_PAIRING_AND_GO_RELAY.md) |
| **10. Нечитаемый QR-код на 300+ символов** | В QR-код пытались впихнуть все сетевые IP и билеты Iroh, из-за чего камера телефона не могла сфокусироваться. | **2-Tier Rendezvous:** QR содержит 55 символов (`airpaste3://pair?k=...&s=...`), а тяжёлые билеты забираются из зашифрованного Firestore-документа. | [06_MACOS_RECEIVER](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/06_MACOS_RECEIVER_PAIRING_AND_GO_RELAY.md) |

---

## 2. Архитектурная диаграмма потоков данных AirWire v3

```text
┌───────────────────────────────────────────────────────────────────────────────────────────────┐
│                                    AirWire v3 Data Plane                                      │
└───────────────────────────────────────────────────────────────────────────────────────────────┘

  [ Отправитель: Android / macOS ]
                 │
                 ├── 1. Текст, QR-рандеву, превью < 50 КБ (Приоритет P0)
                 │      │
                 │      ├─► [ LAN Persistent TCP ] ──(0-120 мс)──► [ Получатель ]
                 │      │
                 │      └─► [ Staggered Happy Eyeballs fallback ]
                 │             ├─► [ Iroh QUIC P2P / Go Relay ] ─► [ Получатель ]
                 │             └─► [ Firebase Firestore Relay ] ──► [ Получатель ]
                 │
                 └── 2. Файлы и полноразмерные медиа (Приоритет P1, чанки 64 КБ)
                        │
                        ├─► Дома (одна Wi-Fi сеть):
                        │   └── [ PersistentLanSession ] ──(Потоковый TCP, 100 МБ/с)──► [ Диск получателя ]
                        │
                        └─► Вне дома (LTE ↔ Wi-Fi / Мобильный интернет):
                            ├── Основной канал:
                            │   └── [ Iroh QUIC P2P Stream ] ──(QUIC P2P / n0 Relays)─► [ Диск получателя ]
                            │
                            └── Резервный канал (если поднят личный VPS):
                                └── [ Go WebSocket Relay ] ──(Потоковые WS фреймы)────► [ Диск получателя ]

  [ Обратная связь: Потоковый ACK (0xFE), ACK_FINAL (0xFD) и NACK_RESUME (0xFF) с ByteOffset ]
```

---

## 3. Единый 30-байтный заголовок кадра AirWire v3

Все транспорты передают бинарные кадры с единым фиксированным 30-байтным заголовком, аутентифицированным через AAD в AES-256-GCM:

```text
 0                   1                   2                   3
 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|Version| Flags |   FrameType   |                               | (0..1: 2 байта)
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+                               +
|                                                               |
+                         TransferUUID                          + (2..17: 16 байт / 128 бит)
|                                                               |
+                               +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                               |                               |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+                               +
|                   ByteOffset (UInt64 BE, 8 байт)              | (18..25: 8 байт, точное смещение в файле)
|                               +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                               |                               |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+     PlaintextLen (UInt32 BE)  + (26..29: 4 байта, длина чанка <= 65536)
|                               |                               |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                                                               |
~               EncryptedBody (AES-256-GCM)                     ~ (30..N: PlaintextLen + 28 байт)
|        [12B Nonce/IV][Ciphertext][16B GCM Auth Tag]           |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
```

* **`Version` (4 бита):** `0x3` (AirWire v3).
* **`Flags` (4 бита):** `0x1` = `FLAG_URGENT` (P0), `0x2` = `FLAG_FINAL_CHUNK` (последний чанк файла).
* **`FrameType` (1 байт):**
  * `0x01` — `TYPE_PAIR_HANDSHAKE` (`__PAIR_SUCCESS__:<DeviceName>:<IrohTicket>`).
  * `0x02` — `TYPE_CLIPBOARD_TEXT` (UTF-8 текст буфера обмена).
  * `0x03` — `TYPE_MEDIA_IMAGE` (сжатое изображение/превью).
  * `0x04` — `TYPE_MEDIA_SCREENSHOT` (скриншот).
  * `0x05` — `TYPE_FILE_META` (JSON метаданные: имя, размер, sha256).
  * `0x06` — `TYPE_FILE_CHUNK` (бинарный чанк 64 КБ, записываемый на диск по смещению `ByteOffset`).
  * `0xFD` — `TYPE_ACK_FINAL` (финальное подтверждение: файл собран и его `SHA-256` подтверждён).
  * `0xFE` — `TYPE_ACK` (подтверждение доставки фрейма или запись чанка на диск).
  * `0xFF` — `TYPE_NACK_RESUME` (запрос докачки файла с 8-байтным `resumeByteOffset: UInt64 BE` в теле).

---

## 4. Навигация по детальным модулям спецификации (`docs/airwire_v2/`)

Все модули содержат готовый к реализации код с обработкой ошибок и ссылками на исходный код:

1. **[01_CODEC_AND_STREAM_FRAMING_FSM.md](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/01_CODEC_AND_STREAM_FRAMING_FSM.md)**
   * Кодек `AirWireCodec.kt` с 64-битным `ByteOffset: UInt64`.
   * Деривация сессионных подключа через HKDF-SHA256 (RFC 5869).
   * Потоковый конечный автомат `StreamFrameParser.swift` с защитой от рассинхронизации.
2. **[02_OUTBOX_ROUTER_AND_RESUMPTION.md](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/02_OUTBOX_ROUTER_AND_RESUMPTION.md)**
   * Диспетчер исходящих очередей `ResumableOutboxEngine.kt` (раздельные корутины для текста и файлов, sliding window 512 КБ).
   * Полноценный актор возобновления и сборки файлов `FileTransferResumeTracker.swift` на macOS.
3. **[03_SERVERLESS_FIRESTORE_RING_BUFFER.md](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/03_SERVERLESS_FIRESTORE_RING_BUFFER.md)**
   * Релей сигналов и текстового буфера обмена `FirebaseClipboardAndSignalRelay.kt`.
   * 2-уровневый протокол сопряжения (2-Tier Rendezvous) без перегрузки QR-кода.
4. **[04_IROH_QUIC_P2P_STREAMING.md](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/04_IROH_QUIC_P2P_STREAMING.md)**
   * Интеграция Iroh QUIC P2P (`iroh-ffi`) на Android и macOS.
   * Протокол Stream-per-Transfer для прокачки гигабайтных файлов на полной скорости.
   * On-Demand жизненный цикл узла (0 мА в режиме покоя).
   * Руководство по сборке нативных `.so` библиотек под Android с выравниванием страниц 16 КБ.
5. **[05_ANDROID_SERVICE_AND_DOZE_LIFECYCLE.md](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/05_ANDROID_SERVICE_AND_DOZE_LIFECYCLE.md)**
   * Долгоживущий сокет `PersistentLanSession.kt` с Circuit Breaker.
   * Защита питания `TransferPowerGuard.kt` (безопасный WakeLock со сторожевым таймером и поддержка Android 15 `Service.onTimeout`).
   * Zero-Copy стриминг из `ContentResolver.openFileDescriptor` с расчётом SHA-256 на лету.
   * Полная фабричная сборка в `SentinelService.kt`.
6. **[06_MACOS_RECEIVER_PAIRING_AND_GO_RELAY.md](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/06_MACOS_RECEIVER_PAIRING_AND_GO_RELAY.md)**
   * Исправленный приёмник `AirWireReceiverActor.swift` (устранение ошибки с `totalChunks == 1`).
   * Реализация 2-Tier Rendezvous в `PairingView.swift` и гарантированное закрытие окна.
   * Исправленный сервер ретрансляции `server/relay.go` на библиотеке `coder/websocket`.
   * Интеграционная матрица MCP-серверов и Agent Skills.
