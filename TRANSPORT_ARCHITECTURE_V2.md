# Архитектура транспортного ядра AirPaste (AirWire v3; Iroh/QUIC — backlog)

> **Статус на 2026-12-12.** Документ синхронизирован с замороженными контрактами
> `.memory_bank/contracts/` и фактическим кодом. Слово «контракт» ниже означает
> обязательное поведение; «текущая реализация» — то, что реально есть в репозитории.
>
> - **Реализовано:** 30-байтный кодек AirWire v3, HKDF-SHA256, чанки 64 КБ,
>   `PersistentLanSession` (один TCP-сокет), Custom Go WebSocket relay,
>   Firestore для текста/сигналов, legacy TCP/WebRTC как совместимый fallback.
> - **Backlog, не реализовано:** Iroh/QUIC P2P (TASK-042 в статусе To Do).
>   Исходников `IrohOnDemandNode.kt`/`IrohNodeManager.swift` в репозитории нет.
> - **File integrity:** `FILE_EOF 0x07` отправляется Android и проверяется macOS;
>   `ACK_FINAL.byteOffset` равен итоговому размеру файла, status byte терминален
>   (TASK-052/053/055/056).
> - **LogcatWatcher:** удалён (TASK-075): `LogcatWatcher.kt` отсутствует,
>   `READ_LOGS` нет в manifest/UI, `SentinelService` его не запускает.
> - **Relay:** fail-closed token, token-file и Origin allowlist реализованы
>   (TASK-065..067). WSS обеспечивается reverse proxy; сам relay слушает HTTP/WS.
>   Клиенты больше не имеют публичного default: relay URL задаётся явно, Release
>   требует `wss://` (TASK-076).

Данный документ описывает целевую архитектуру передачи данных **AirWire v3** и
отмечает, какие её части уже реализованы, а какие остаются backlog.

В основу AirWire v3 положены принципы **KISS (Keep It Simple, Stupid)**:
1. Единый бинарный контракт кадра с абсолютным байтовым смещением **`ByteOffset: UInt64 BE`** и единым размером чанка **64 КБ (`65 536` байт)**.
2. Сессионные подключи через **HKDF-SHA256 (RFC 5869)** для защиты от коллизий 96-битных nonce AES-GCM при гигабайтных передачах.
3. Сценарии передачи:
   * **Сценарий 1 (LAN Wi-Fi):** долгоживущий потоковый TCP-сокет
     (`PersistentLanSession`) — реализовано.
   * **Сценарий 2 (Вне дома, без своего VPS):** Iroh QUIC P2P — **backlog,
     не реализовано (TASK-042)**. Фактический fallback вне дома: Custom Go
     WebSocket relay, затем Firebase/legacy WebRTC.
   * **Сценарий 3 (Вне дома, со своим сервером):** WebSocket relay
     (`server/relay.go`) — реализован с fail-closed token, token-file и Origin
     allowlist; WSS — через reverse proxy.
   * **Сценарий 4 (Серверный буфер обмена и Rendezvous):** Firebase Firestore
     для текста/сигналов; Rendezvous-схема с тяжёлыми билетами Iroh пока не
     реализована.

---

## 1. Сводная таблица устранённых архитектурных уязвимостей v2

| Уязвимость v2 | Причина отказа в реальном мире (Proof-of-Flaw) | Решение в AirWire v3 | Модуль документации |
| :--- | :--- | :--- | :--- |
| **1. Зоопарк размеров чанков (64 / 32 / 512 КБ)** | При смене сети позиция `seek()` рассчитывалась как `chunkIndex * size`, что приводило к сдвигу на десятки МБ и дырам из нулей. | Единый размер чанка 64 КБ во всех каналах + явное 8-байтное поле `ByteOffset: UInt64 BE` в заголовке кадра. | [01_CODEC](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/01_CODEC_AND_STREAM_FRAMING_FSM.md) |
| **2. Риск коллизии 96-битного Nonce AES-GCM** | Передача 10 ГБ файла одним мастер-ключом на случайных nonce приближала вероятность коллизии (Birthday paradox) к критической черте. | Деривация уникального сессионного подключа для каждого файла через **HKDF-SHA256**: `sessionKey = HKDF(masterKey, transferUUID)`. | [01_CODEC](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/01_CODEC_AND_STREAM_FRAMING_FSM.md) |
| **3. Попытка качать файлы через Firestore Ring Buffer** | Лимит Firestore 1 запись/сек на документ ограничивал скорость до 512 КБ/с, а 5 передач выжигали суточную квоту Spark (20 000 записей). | **Ампутация передачи файлов через Firestore.** Firestore используется **строго** для текста, QR-рандеву и превью < 50 КБ. | [03_FIRESTORE](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/03_SERVERLESS_FIRESTORE_RING_BUFFER.md) |
| **4. Провал WebRTC без TURN между 4G и Wi-Fi** | Прямой UDP-пробив через STUN между мобильным CGNAT и Symmetric NAT роутера падает в 95% случаев, а библиотека `libwebrtc` весит 30+ МБ. | **Backlog (TASK-042, не реализовано):** переход на Iroh QUIC P2P. Сейчас вне дома используются Custom Go relay и legacy WebRTC/Firebase. | [04_IROH_QUIC](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/04_IROH_QUIC_P2P_STREAMING.md) |
| **5. Открытие QUIC-потока `openBi()` на каждый чанк** | Создание стрима на каждый 64 КБ чанк добавляло 1 RTT задержки и упиралось в лимит стримов QUIC, ограничивая скорость до 640 КБ/с. | **Backlog (TASK-042):** Stream-per-Transfer. В реализованном AirWire v3 один постоянный LAN TCP-сокет и один relay-канал на передачу. | [04_IROH_QUIC](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/04_IROH_QUIC_P2P_STREAMING.md) |
| **6. Постоянная работа Iroh в фоне высаживала батарею (15%/ночь)** | Keepalive-пинги QUIC будили радиомодуль смартфона в режиме Doze, приводя к разряду аккумулятора. | **Backlog (TASK-042):** On-Demand узел Iroh. В текущем коде Iroh-узла нет. | [04_IROH_QUIC](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/04_IROH_QUIC_P2P_STREAMING.md) |
| **7. Новый `Socket()` на каждый чанк в LAN (`TIME_WAIT`)** | На 1 ГБ создавалось 16 384 сокета, что исчерпывало порты Linux за 40 секунд (`BindException`) и роняло скорость. | **Долгоживущий сокет `PersistentLanSession`** с потоковым чтением кадров и Circuit Breaker при выходе из домашней сети. | [05_ANDROID_SERVICE](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/05_ANDROID_SERVICE_AND_DOZE_LIFECYCLE.md) |
| **8. Копирование файлов в `/cache` и зависание UI на SHA-256** | Копирование 2 ГБ видео требовало 2 ГБ флеш-памяти, а предварительный хэш на 2 минуты намертво вешал Share Sheet. | **Реализовано:** Zero-Copy чтение из `ContentResolver.openFileDescriptor`; потоковый SHA-256 передаётся в `FILE_EOF` без pre-read (TASK-055/056). | [05_ANDROID_SERVICE](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/05_ANDROID_SERVICE_AND_DOZE_LIFECYCLE.md) |
| **9. Чёрная дыра для файлов в `AirWireReceiverActor.swift`** | Проверка `if header.totalChunks == 1` выбрасывала все чанки файлов > 64 КБ, возвращая ложный `ACK` отправителю. | Полный роутинг `0x05 FILE_META` и `0x06 FILE_CHUNK` в `FileTransferResumeTracker` с отправкой ACK **строго после записи на диск**. | [06_MACOS_RECEIVER](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/06_MACOS_RECEIVER_PAIRING_AND_GO_RELAY.md) |
| **10. Нечитаемый QR-код на 300+ символов** | В QR-код пытались впихнуть все сетевые IP и билеты Iroh, из-за чего камера телефона не могла сфокусироваться. | **Не реализовано как 2-Tier.** Текущий `PairingView.swift` формирует `airpaste3://pair?k=...&s=...&ip=...&port=...&name=...&relay=...`; Iroh-билеты в QR не добавляются. | [06_MACOS_RECEIVER](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/06_MACOS_RECEIVER_PAIRING_AND_GO_RELAY.md) |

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
                 │      ├─► [ Custom Go WebSocket Relay ] ──────► [ Получатель ]
                 │      └─► [ Firebase Firestore Relay ] ───────► [ Получатель ]
                 │
                 └── 2. Файлы и полноразмерные медиа (Приоритет P1, чанки 64 КБ)
                        │
                        ├─► Дома (одна Wi-Fi сеть):
                        │   └── [ PersistentLanSession ] ──(Потоковый TCP)──► [ Диск получателя ]
                        │
                        └─► Вне дома (LTE ↔ Wi-Fi / Мобильный интернет):
                            ├── Текущий основной канал:
                            │   └── [ Custom Go WebSocket Relay ] ──(токен/WSS)──► [ Диск получателя ]
                            │
                            └── Legacy fallback:
                                └── [ legacy TCP / WebRTC / Firebase ] ────────► [ Диск получателя ]

  [ Iroh QUIC P2P: backlog TASK-042, в текущих потоках не участвует ]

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

* **`Version` (4 бита):** контракт требует `0x3` (AirWire v3). Текущий код
  исторически отправляет `0x22`/`0x23` и принимает оба варианта как совместимые;
  это переходное состояние, а не новый контракт.
* **`Flags` (4 бита):** `0x1` = `FLAG_URGENT` (P0), `0x2` = `FLAG_FINAL_CHUNK`
  (последние данные файла, **не** подтверждение целостности).
* **`FrameType` (1 байт):**
  * `0x01` — `TYPE_PAIR_HANDSHAKE` (`__PAIR_SUCCESS__:<DeviceName>`; IrohTicket — backlog).
  * `0x02` — `TYPE_CLIPBOARD_TEXT` (UTF-8 текст буфера обмена).
  * `0x03` — `TYPE_MEDIA_IMAGE` (сжатое изображение/превью).
  * `0x04` — `TYPE_MEDIA_SCREENSHOT` (скриншот).
  * `0x05` — `TYPE_FILE_META` (канонический JSON: `v`, `name`, `size`,
    опциональный `sha256`; sender передаёт `sha256:null` и итоговый digest в EOF).
  * `0x06` — `TYPE_FILE_CHUNK` (бинарный чанк 64 КБ, записываемый на диск по смещению `ByteOffset`).
  * `0x07` — `TYPE_FILE_EOF` (терминальное доказательство: итоговый размер +
    SHA-256). Реализовано в Android и macOS (TASK-055/056).
  * `0xFD` — `TYPE_ACK_FINAL` (терминальный результат). `byteOffset` по
    контракту равен **итоговому размеру файла**, `payload[0] == 0x01` — успех,
    `0x00` — терминальная ошибка. Реализовано (TASK-052/053).
  * `0xFE` — `TYPE_ACK` (подтверждение доставки фрейма или запись чанка на диск).
  * `0xFF` — `TYPE_NACK_RESUME` (запрос докачки файла с 8-байтным `resumeByteOffset: UInt64 BE` в теле).

### 3.1. META/EOF и commit-семантика (замороженный контракт)

`FILE_META` v1 — канонический UTF-8 JSON без дубликатов ключей:

```json
{"v":1,"name":"Кириллица — файл (1).m4a","size":123456789,"sha256":null}
```

`FILE_EOF` v1 отправляется после последнего data-чанка:

```json
{"v":1,"size":123456789,"sha256":"<64 lowercase hex chars>"}
```

Получатель **не коммитит** файл только по `FLAG_FINAL_CHUNK`. Commit требует
одновременно: `contiguousBytesWritten == meta.size == eof.size`, совпадения
потокового SHA-256 с `eof.sha256`, успешного переименования staging и
collision-safe выбора имени без перезаписи.

Текущее расхождение: Android отправляет `{"name":...,"size":...}` без `v`/`sha256`
и не отправляет `0x07`; macOS финализирует по `FLAG_FINAL_CHUNK`/размеру и
проверяет SHA-256 только если он пришёл в META. Это исправляют TASK-055 (sender)
и TASK-056 (receiver). Пока это не исправлено, передачу нельзя считать
SHA-256-verified.

---

## 4. Навигация по детальным модулям спецификации (`docs/airwire_v2/`)

Модули содержат как реализованные части, так и целевые/reference-фрагменты. Статус
указан в начале каждого модуля.

1. **[01_CODEC_AND_STREAM_FRAMING_FSM.md](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/01_CODEC_AND_STREAM_FRAMING_FSM.md)**
   * Кодек `AirWireCodec.kt` с 64-битным `ByteOffset: UInt64`.
   * Деривация сессионных подключа через HKDF-SHA256 (RFC 5869).
   * Потоковый конечный автомат `StreamFrameParser.swift` с защитой от рассинхронизации.
2. **[02_OUTBOX_ROUTER_AND_RESUMPTION.md](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/02_OUTBOX_ROUTER_AND_RESUMPTION.md)**
   * Диспетчер исходящих очередей `ResumableOutboxEngine.kt` (раздельные корутины
     для текста и файлов; текущее окно — **1 МБ = 16 чанков по 64 КБ**, не 512 КБ).
   * Полноценный актор возобновления и сборки файлов `FileTransferResumeTracker.swift` на macOS.
3. **[03_SERVERLESS_FIRESTORE_RING_BUFFER.md](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/03_SERVERLESS_FIRESTORE_RING_BUFFER.md)**
   * Релей сигналов и текстового буфера обмена `FirebaseClipboardAndSignalRelay.kt`.
   * Целевой 2-уровневый Rendezvous (backlog): текущий QR уже содержит
     `k/s/ip/port/name/relay`, отдельный тяжёлый rendezvous не реализован.
4. **[04_IROH_QUIC_P2P_STREAMING.md](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/04_IROH_QUIC_P2P_STREAMING.md)**
   * **Backlog, не реализовано (TASK-042).** Спецификация Iroh QUIC P2P и
     Stream-per-Transfer для будущей реализации; в текущих потоках не участвует.
5. **[05_ANDROID_SERVICE_AND_DOZE_LIFECYCLE.md](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/05_ANDROID_SERVICE_AND_DOZE_LIFECYCLE.md)**
   * Долгоживущий сокет `PersistentLanSession.kt` с Circuit Breaker.
   * Защита питания `TransferPowerGuard.kt` (безопасный WakeLock со сторожевым таймером и поддержка Android 15 `Service.onTimeout`).
   * Zero-Copy стриминг из `ContentResolver.openFileDescriptor`; потоковый
     SHA-256 подключён к `FILE_EOF`.
   * Полная фабричная сборка в `SentinelService.kt`.
6. **[06_MACOS_RECEIVER_PAIRING_AND_GO_RELAY.md](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/06_MACOS_RECEIVER_PAIRING_AND_GO_RELAY.md)**
   * Текущий приёмник `AirWireReceiverActor.swift` (ошибка с `totalChunks == 1`
     устранена; `FILE_EOF`/end-offset ACK реализованы).
   * Текущий `PairingView.swift` формирует QR с `k/s/ip/port/name/relay`;
     Iroh-билеты и тяжёлый Firestore-rendezvous пока не реализованы.
   * Исправленный сервер ретрансляции `server/relay.go` на библиотеке `coder/websocket`.
   * Интеграционная матрица MCP-серверов и Agent Skills.
