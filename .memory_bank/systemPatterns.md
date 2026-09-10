# System Patterns & Architecture: AirPaste

## 1. Общая архитектурная диаграмма

```mermaid
graph TD
    subgraph Android_Sentinel ["Android: The Sentinel"]
        CS[ClipboardSentinel<br/>Accessibility Service] -->|Bait Listener| LW[LogcatWatcher<br/>Event Monitor]
        LW -->|Trigger| CRA[ClipboardReaderActivity<br/>Invisible Focus Window]
        CRA -->|ClipData| SS[SentinelService<br/>Foreground Service: dataSync]
        
        MS[MediaSentinel<br/>ContentObserver] -->|Raw Image URI| IC[ImageCompressor<br/>WebP In-Memory]
        IC -->|Compressed WebP| SS
        
        SA[ShareActivity<br/>Send Sheet] -->|FLAG_GRANT_READ_URI| SS
        
        SS --> NSD[NsdHelper<br/>mDNS Discovery]
        SS --> CM_A[CryptoManager<br/>AES-256-GCM]
        
        SS --> NC[NetworkClient<br/>Local TCP Socket]
        SS --> WSC[WebRTCSignalingClient<br/>P2P DataChannel]
        SS --> FCR_A[FirebaseCloudRelay<br/>Firestore REST]
    end

    subgraph Network_Transports ["Каскадный сетевой слой"]
        NC -.->|1. Локальный Wi-Fi (mDNS)| NS
        WSC -.->|2. P2P NAT Traversal| WRM
        FCR_A -.->|3. Облачный резерв| FCR_M
    end

    subgraph macOS_Receiver ["macOS: The Receiver"]
        NS[NetworkService<br/>NWListener: _airpaste._tcp] --> APA[AirPasteApp<br/>AppDelegate Dispatcher]
        WRM[WebRTCManager<br/>LiveKitWebRTC] --> APA
        FCR_M[FirebaseCloudRelay<br/>Firestore SDK] --> APA
        
        APA --> SM[SecurityManager<br/>CryptoKit AES.GCM]
        APA --> CBM[ClipboardManager<br/>NSPasteboard.general]
        APA --> FTM[FileTransferManager<br/>Downloads/AirPaste]
        APA --> HM[HistoryManager<br/>HistoryItem + UI]
        APA --> BM[BookmarkManager<br/>Security-Scoped Bookmarks]
    end
```

---

## 2. Компоненты Android (The Sentinel)

### `SentinelService.kt`
* **Роль:** Центральный координатор фонового процесса.
* **Тип службы:** `foregroundServiceType="dataSync"` (строгое соответствие требованиям Android 14/15).
* **Сетевые блокировки:** Захватывает `WifiManager.MulticastLock`, без которого Android блокирует входящие mDNS-мультикаст пакеты.
* **Мониторинг соединений:** `ConnectivityManager.NetworkCallback` отслеживает переключение сетей (Wi-Fi/Cellular) и перезапускает процедуру mDNS-обнаружения.
* **Очередь файлов:** Кэширует входящие URI в каталог `webrtc_queue/` с генерацией префикса `UUID.randomUUID().toString().substring(0, 8)` для предотвращения гонок и перезаписи одинаковых имен при пакетной отправке.

### Скрытый обход ограничений буфера обмена (Android 10–15)
Так как Android запрещает фоновым приложениям читать `ClipboardManager`, применен комбинированный механизм:
1. `ClipboardSentinel.kt`: Регистрируется как системная `AccessibilityService`. В ней создается фиктивный `addPrimaryClipChangedListener`.
2. При копировании текста система генерирует в системном логе запись `Denying clipboard access to com.example.airpaste...`.
3. `LogcatWatcher.kt`: Постоянно слушает поток логов (`Runtime.getRuntime().exec("logcat -v brief ...")`), фиксирует denial-сигнал и отправляет интент `ACTION_TRIGGER_READER`.
4. `ClipboardReaderActivity.kt`: Запускается как `singleInstance` с прозрачной темой (`Theme.Invisible`) и без анимации (`OVERRIDE_TRANSITION_OPEN, 0, 0`). Получив фокус окна (`onWindowFocusChanged(hasFocus = true)`), законно считывает `primaryClip`, пересылает его в службу через широковещательный интент и немедленно вызывает `finish()` с таймаутом безопасности 500 мс (защита от ANR).

### `ImageCompressor.kt`
* **In-Memory пайплайн:** Никаких временных файлов на диске.
* **Bounds Decoding:** Сначала декодируются только границы (`inJustDecodeBounds = true`), рассчитывается `inSampleSize`.
* **Auto-Resize:** Изображения больше 1600px по широкой стороне масштабируются с сохранением пропорций.
* **WebP Lossy:** Сжатие в WebP (качество 60), гарантирующее средний вес скриншота в диапазоне 100–300 КБ.

### `CryptoManager.kt`
* **Спецификация:** AES-256 в режиме Galois/Counter Mode (`AES/GCM/NoPadding`).
* **Параметры:** IV = 12 байт (96 бит), Authentication Tag = 128 бит.
* **Формат шифропакета (Wire Format):**
  `[IV_LENGTH (1 байт = 0x0C)][IV (12 байт)][CIPHERTEXT + TAG (N байт)]`

---

## 3. Компоненты macOS (The Receiver)

### `AirPasteApp.swift` / `AppDelegate`
* **UI-архитектура:** Чистое Menu Bar приложение (`NSStatusItem`) без стандартного `WindowGroup`.
* **Анимация иконки:** При получении данных иконка бумажного самолетика в Menu Bar кратковременно переключается на `paperplane.circle.fill`.
* **Диспетчеризация уведомлений:** Маршрутизирует данные из 3 транспортов (`NetworkService`, `WebRTCManager`, `FirebaseCloudRelay`) в `ClipboardManager` и `FileTransferManager`.

### `NetworkService.swift`
* **Транспорт:** Apple `Network.framework` (`NWListener` и `NWConnection`).
* **Сервис обнаружения:** Объявляет Bonjour-сервис типа `_airpaste._tcp` на динамически выделяемом порту.
* **Парсер протокола:** Конечный автомат (FSM), читающий сетевой поток строго побайтово:
  1. Чтение 1 байта типа пакета.
  2. Чтение 4 байт длины (Big-Endian).
  3. Чтение ровно N байт полезной нагрузки.

### `SecurityManager.swift`
* **Крипто-ядро:** Apple `CryptoKit` (`AES.GCM`).
* **Совместимость с Android:** Распознает первый байт длины IV (`0x0C`), отсекает его и инициализирует `AES.GCM.SealedBox(combined:)`, мгновенно валидируя GCM-тег аутентичности.

### `ClipboardManager.swift`
* **Интеграция с ОС:** Запись в `NSPasteboard.general`.
* **Маркеры приватности:** Если в настройках выключено сохранение истории, элементам присваиваются системные типы `org.nspasteboard.TransientType` и `org.nspasteboard.AutoGeneratedType`, скрывающие буфер от сторонних утилит (Alfred, Raycast, Paste).

### `FileTransferManager.swift`
* **Потоковая запись:** Запись входящих байтов напрямую в открытый `FileHandle` порциями по 32 КБ – 1 МБ.
* **Защита от перезаписи (Collision Avoidance):** Проверяет существование файла в `Downloads/AirPaste` и при совпадении автоматически добавляет счетчик: `Image (1).png`, `Image (2).png`.

---

## 4. Спецификация бинарного сетевого протокола (Wire Protocol)

### Коды типов пакетов:
| Код | Тип | Шифрование | Описание |
|---|---|---|---|
| `0x01` | `TYPE_TEXT` | Нет | Текстовый буфер (UTF-8) |
| `0x02` | `TYPE_IMAGE` | Нет | Скопированное изображение |
| `0x03` | `TYPE_SCREENSHOT` | Нет | Автоматический скриншот |
| `0x04` | `TYPE_FILE` | Нет | Стриминг произвольного файла |
| `0x11` | `TYPE_TEXT_ENCRYPTED` | AES-GCM | Зашифрованный текст |
| `0x12` | `TYPE_IMAGE_ENCRYPTED` | AES-GCM | Зашифрованное изображение |
| `0x13` | `TYPE_SCREENSHOT_ENCRYPTED` | AES-GCM | Зашифрованный скриншот |
| `0x14` | `TYPE_FILE_ENCRYPTED` | AES-GCM | Зашифрованный файл |

### Структура базового фрейма:
```
+---------------+----------------------+-----------------------------------+
| Type (1 byte) | Size (4 bytes, BE)   | Payload (Size bytes)             |
+---------------+----------------------+-----------------------------------+
```

### Структура файлового фрейма (`TYPE_FILE`):
```
+---------------+----------------------+--------------------+--------------------+----------------------+
| Type (1 byte) | NameLen (2 bytes BE) | Filename (NameLen) | FileSize (8 bytes) | Stream bytes (N...) |
+---------------+----------------------+--------------------+--------------------+----------------------+
```

---

## 5. Архитектурные инварианты и защитные паттерны (Результаты аудита Swarm 2.0)

### 5.1. Безопасность и хранение ключей
* **Защита мастер-ключей (Hardware Enclave / Keystore):** Запрет хранения симметричных ключей в `UserDefaults` и обычных `SharedPreferences`. На macOS используется Apple Keychain (`kSecClassGenericPassword`), на Android — `EncryptedSharedPreferences` с мастер-ключом в AndroidKeyStore.
* **Шифрование файлового стриминга (`TYPE_FILE_ENCRYPTED = 0x14`):** Передача файлов блоками по 64 КБ с независимым 12-байтным Nonce (`SessionPrefix(4B) + Counter(8B)`) для каждого блока. Исключает утечку открытых данных по Wi-Fi.
* **Санитизация путей (Path Traversal Protection):** Имя файла нормализуется через `(filename as NSString).lastPathComponent` с проверкой выхода за пределы `saveDirectory`.

### 5.2. Сетевая оптимизация и устранение 1-КБ аномалии
* **`TCP_NODELAY`:** Принудительное отключение алгоритма Нагла (`socket.tcpNoDelay = true` / `NWParameters.tcp.noDelay = true`) для немедленной отправки мелких текстовых пакетов без ожидания заполнения буфера TCP.
* **Системные буферы сокетов:** Установка `SO_SNDBUF` и `SO_RCVBUF` в 65 536 байт (64 КБ) на клиенте и сервере.
* **Защита от зависаний (Deadlock Prevention):** Обязательный `socket.soTimeout = 10000` (10 с) на Android для предотвращения вечной блокировки рабочего потока при тихом обрыве связи.

### 5.3. Живучесть и обход лимитов Android 14/15
* **On-Demand FGS Elevation:** Служба `SentinelService` находится в легком режиме, опираясь на постоянную `AccessibilityService`. Тип `dataSync` поднимается динамически только на время активной отправки элементов из очереди и снимается сразу после завершения, что полностью устраняет риск срабатывания 6-часового лимита `ForegroundServiceTimeoutException`.
* **Последовательная очередь передачи (Concurrency = 1):** Пакетная отправка файлов обрабатывается строго последовательно через `kotlinx.coroutines.channels.Channel`, исключая переполнение памяти и гонки за сетевой сокет.

### 5.4. Двунаправленная архитектура (Mac -> Android) и EchoGuard
* **Легковесный Android Listener:** `ServerSocket(0)` поднимается в `SentinelService`, передавая назначенный эфемерный порт в первичном рукопожатии на Mac.
* **Подавление эхо-петель (EchoGuard):** Хэш переданного текста (`SHA-256`) кэшируется на 8 секунд. При обратном получении совпадающего хэша буфер не перезаписывается.

