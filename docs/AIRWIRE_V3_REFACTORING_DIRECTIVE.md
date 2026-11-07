# Техническое задание и директива по переработке архитектуры: AirWire v3 (KISS + Iroh QUIC P2P)

> **Назначение:** Документ-директива для Агента-Архитектора по исправлению архитектурных спецификаций в папке `docs/airwire_v2/` и корневом `TRANSPORT_ARCHITECTURE_V2.md`.  
> **Основание:** Результаты состязательного Red-Team аудита (12 подтвержденных уязвимостей) и решение о переходе на стек **Iroh QUIC P2P**.

---

## 1. Реестр обязательных входных файлов для изучения Агентом

Перед внесением любых изменений Агент-Архитектор ОБЯЗАН прочитать следующие файлы:

### А. Материалы Red-Team аудита (Почему текущая версия сломана):
1. `file:///Users/test/.gemini/antigravity-cli/brain/125fb398-2ffb-4fd7-9927-cd6864b779f6/AIRWIRE_V2_REDTEAM_AUDIT_REPORT.md` — Сводный отчет с 12 подтвержденными атаками (Proof-of-Flaw).
2. `file:///Users/test/LittleProjects/AirPaste/.memory_bank/brainstorms/session_09_airwire_v2_redteam/round_1_architect.md` — Архитектурные дыры, FSM-десинхронизация, утечки сокетов.
3. `file:///Users/test/LittleProjects/AirPaste/.memory_bank/brainstorms/session_09_airwire_v2_redteam/round_1_pragmatist.md` — Оверинжиниринг, лимиты Firestore (1 op/sec), провал WebRTC без TURN (95-100%).
4. `file:///Users/test/LittleProjects/AirPaste/.memory_bank/brainstorms/session_09_airwire_v2_redteam/round_1_critic.md` — Точные сценарии крашей: `header.totalChunks == 1`, пустой `activeStates`, каст `NSNumber`.

### Б. Исходная документация, подлежащая переработке:
1. `file:///Users/test/LittleProjects/AirPaste/TRANSPORT_ARCHITECTURE_V2.md`
2. `file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/01_CODEC_AND_STREAM_FRAMING_FSM.md`
3. `file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/02_OUTBOX_ROUTER_AND_RESUMPTION.md`
4. `file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/03_SERVERLESS_FIRESTORE_RING_BUFFER.md` (удаляется или заменяется)
5. `file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/04_WEBRTC_SCTP_FLOW_CONTROL.md` (заменяется на Iroh QUIC)
6. `file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/05_ANDROID_SERVICE_AND_DOZE_LIFECYCLE.md`
7. `file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/06_MACOS_RECEIVER_PAIRING_AND_GO_RELAY.md`

---

## 2. Ключевые изменения архитектуры: что кардинально меняем

### 1. Внедрение Iroh QUIC P2P (Решение проблемы передачи вне дома без VPS)
* **Технология:** [Iroh](https://github.com/n0-computer/iroh) и мобильные биндинги [iroh-ffi](https://github.com/n0-computer/iroh-ffi) (Swift / Kotlin).
* **Принцип работы:** 
  - Zero-Config для пользователя: никаких регистраций, аккаунтов и API-ключей.
  - Каждое устройство имеет свой публичный ключ `NodeId` (Ed25519).
  - Сквозное шифрование (E2EE) через Noise Protocol / QUIC (TLS 1.3).
  - Автоматический выбор пути: прямое P2P-соединение (если пробивается NAT), либо автоматическая ретрансляция через публичные бесплатные релеи `n0.computer` (обход 4G CGNAT и Symmetric NAT без собственного сервера).
* **Что должен сделать Архитектор:** 
  - Заменить документ `04_WEBRTC_SCTP_FLOW_CONTROL.md` на `04_IROH_QUIC_P2P_STREAMING.md`.
  - Описать интеграцию `iroh-ffi` в `build.gradle.kts` (Android) и SPM / Package.swift (macOS).
  - Привести готовые примеры кода инициализации ноды Iroh, передачи потока данных (QUIC Streams) и отслеживания прогресса для Kotlin и Swift.

### 2. Полная ампутация Firestore Ring Buffer для файлов
* **Причина:** Лимит базы 1 запись в секунду, потолок скорости 512 КБ/с и исчерпание суточных квот Spark.
* **Новое правило:** **Firestore используется ИСКЛЮЧИТЕЛЬНО для:**
  - Текстового буфера обмена (быстрая передача).
  - QR-сопряжения и обмена `NodeId` устройств.
  - Маленьких картинок/превью низкого качества (до 30–50 КБ).
* **Действие:** Документ `03_SERVERLESS_FIRESTORE_RING_BUFFER.md` перепрофилировать или упразднить, оставив Firestore только легкую роль сигналов и буфера обмена.

### 3. Исправление критических программных багов в остальных модулях

| Модуль | Обнаруженный дефект | Обязательное исправление Архитектора |
| :--- | :--- | :--- |
| **01 (Codec & FSM)** | Отсутствие абсолютного смещения и разные размеры чанков | 1. Зафиксировать **ЕДИНЫЙ размер чанка 64 КБ** для всех сетевых каналов.<br>2. Добавить в заголовок `ByteOffset: UInt64` (8 байт).<br>3. Очищать `accumulator` при ошибках заголовка `reset()`. |
| **02 (Outbox & Router)** | `executeResumableFileStream` блокирует `urgentQueue` текста | Вынести стриминг файлов в отдельную корутину. Очередь текста `urgentQueue` обрабатывается монопольно без задержек. |
| **02 (Resumption)** | Преждевременное удаление исходного файла | Удалять кэш только после получения финального `TYPE_ACK_FINAL` с совпадением SHA-256. |
| **05 (Android Service)** | `new Socket()` на каждый чанк (TIME_WAIT) | Реализовать постоянный потоковый TCP-сокет на время передачи файла. |
| **05 (ContentResolver)** | Копирование всего файла в `/cache` | Убрать двойное копирование. Читать чанки потоково из дескриптора `ContentResolver` со сдвигом через `FileChannel`. |
| **06 (macOS Actor)** | `header.totalChunks == 1` отбрасывает файлы | Убрать условие. Для `0x05 FILE_META` регистрировать сессию в `FileTransferResumeTracker`, для `0x06 FILE_CHUNK` писать чанк на диск и только потом слать ACK. |
| **06 (Resume Tracker)** | Словарь `activeStates` пуст (нет фабрики) | Добавить публичный метод `registerTransfer(header, metaPayload, saveDirectory)`. |
| **06 (Swift Casts)** | `obj["size"] as? Int64` возвращает `nil` | Заменить на `(obj["size"] as? NSNumber)?.int64Value`. |

---

## 3. Итоговая матрица транспортов AirWire v3

```
┌─────────────────────────────────────────────────────────────────┐
│                    AirWire v3 Transport Core                    │
├───────────────────────────────┬─────────────────────────────────┤
│ Слой управления и текста      │ Firebase Firestore              │
│ (Мгновенно, P0)               │ (Текст, Превью <50КБ, QR-пинг)  │
├───────────────────────────────┼─────────────────────────────────┤
│ Передача файлов в локальной   │ Persistent Streaming TCP Socket │
│ сети (LAN Wi-Fi)              │ (Чанки 64 КБ, до 100 МБ/с)      │
├───────────────────────────────┼─────────────────────────────────┤
│ Передача файлов вне дома      │ Iroh QUIC P2P (iroh-ffi)        │
│ (LTE ↔ Wi-Fi, без своего VPS) │ (Прямой P2P + бесплатные релеи) │
├───────────────────────────────┼─────────────────────────────────┤
│ Резервный канал (опционально) │ Пользовательский Go Relay       │
│ (Если поднят личный VPS)      │ (WebSocket, server/relay.go)    │
└───────────────────────────────┴─────────────────────────────────┘
```

---

## 4. Требования к оформлению переработанных документов
1. Обновить все примеры кода на Kotlin и Swift (никаких псевдокодов).
2. Добавить исчерпывающие комментарии к контрактам данных и структурам заголовков.
3. Сохранить интеграционную таблицу навыков (Skills) и MCP-серверов в Модуле 06.
