# Progress & Status: AirPaste

## 1. Что УЖЕ реализовано и работает (Verified Status)

### Базовый функционал и компиляция
- [x] **Полная сборка проектов:** Оба проекта компилируются без ошибок на чистом коммите `7810b3c` (`./build_android.sh` — SUCCESSFUL, `xcodebuild` — BUILD SUCCEEDED).
- [x] **Сквозное шифрование (E2EE):** AES-256-GCM в `CryptoManager.kt` (Android) и `SecurityManager.swift` (macOS). Полная совместимость wire-формата пакетов.
- [x] **Скрытый перехват буфера на Android 10–15:** Связка `ClipboardSentinel` (Accessibility) + `LogcatWatcher` (чтение системного лога отказа) + `ClipboardReaderActivity` (прозрачное окно для легального фокуса).
- [x] **Автоматический перехват скриншотов:** `MediaSentinel` отслеживает изменения в `MediaStore.Images` и идентифицирует скриншоты по ключевому слову `Screenshot` в пути.
- [x] **In-Memory оптимизация медиа:** `ImageCompressor.kt` быстро сжимает изображения в WebP (качество 60) с масштабированием до 1600px без промежуточной записи на диск.
- [x] **Пакетная передача файлов (Android Share Sheet):** `ShareActivity.kt` передает временные разрешения ОС через `ClipData` и флаг `FLAG_GRANT_READ_URI_PERMISSION`, предотвращая сбои при отзыве разрешений у неактивного приложения.
- [x] **Защита от перезаписи одинаковых файлов на Mac:** `FileTransferManager.swift` и `ClipboardManager.swift` инкрементируют имена `(1)`, `(2)` при коллизиях.
- [x] **macOS Menu Bar интерфейс:** Выпадающее меню со статусом сети, последними элементами истории, ссылкой на папку загрузок и анимацией иконки самолетика.
- [x] **Окно истории буфера обмена (macOS):** `HistoryWindowView.swift` с превью скриншотов, сниппетами текста и синхронизацией с файловой системой (`cleanupMissingFiles`).
- [x] **Плитка быстрых настроек:** `SentinelTileService.kt` для мгновенной паузы синхронизации из шторки уведомлений Android.
- [x] **Локальное обнаружение:** `NsdHelper.kt` находит Bonjour-сервис `_airpaste._tcp` и извлекает IP/порт.
- [x] **Резервные каналы:** 
  - WebRTC P2P туннель (`WebRTCSignalingClient.kt` / `WebRTCManager.swift`) через Firestore сигналинг.
  - Резервный Cloud Relay через документ `airpaste/{roomId}` в Firestore.

---

## 2. Выявленные уязвимости и технический долг (Результаты Red-Team аудита)

### Критические уязвимости (P0 — Security & Stability)
1. **Передача файлов в открытом виде по Wi-Fi (Cleartext Wire Leak):** `NetworkClient.sendFileStream` передавал байты без шифрования (`TYPE_FILE = 0x04`). Требуется внедрение `TYPE_FILE_ENCRYPTED = 0x14` с нарезкой на чанки по 64 КБ с независимым Nonce.
2. **Хранение мастер-ключа в открытом виде (Plaintext Key Persistence):** `SecurityManager.swift` пишет ключ в `UserDefaults.plist`, а `CryptoManager.kt` — в незашифрованный `shared_prefs/airpaste_crypto.xml`. Необходима миграция в macOS Keychain и AndroidKeyStore.
3. **Deadlock и блокировка UI на macOS:** `FileTransferManager.swift` вызывал `DispatchQueue.main.sync` внутри коллбэков, а `NetworkService.swift` слушал сокет на `queue: .main`. Требуется перенос сетевого ввода-вывода на фоновую очередь `DispatchQueue(qos: .userInitiated)`.
4. **Уязвимость Path Traversal в имени файла:** Отсутствие санитизации `filename` в `FileTransferManager.swift` и `WebRTCManager.swift`. Требуется нормализация через `.lastPathComponent`.
5. **Вечное зависание сокетов при обрыве TCP:** В `NetworkClient.kt` отсутствовал `socket.soTimeout`, что приводило к бессрочной блокировке единственного потока `newSingleThreadExecutor`. Требуется `socket.soTimeout = 10000`.

### Архитектурные узкие места (P1 — Performance & Architecture)
6. **Аномалия задержки и буферизации по 1 КБ:** Работа алгоритма Нагла на неотконфигурированном сокете. Устраняется через `socket.tcpNoDelay = true` и буферы `SO_SNDBUF`/`SO_RCVBUF` по 64 КБ.
7. **Гонки параллельной пакетной отправки:** В `SentinelService.kt` цикл `for` запускал конкурентные стримы без очереди, забивая диск и память. Требуется строгая последовательная очередь `Channel(capacity = UNLIMITED)` с `concurrency = 1`.
8. **Паразитный дисковый I/O в `copyUriToCache`:** Копирование 50 МБ файлов во временный каталог на флеш-память перед отправкой. Устраняется прямым стримингом из `ContentResolver.openInputStream()`.
9. **Однонаправленность:** В коде на `main` реализована отправка только Android -> macOS. Отсутствует сервер на Android и клиент на Mac.
10. **Нестабильность и оверинжиниринг WebRTC:** Долгий ICE-хендшейк (до 20 с), разрывы SCTP и тяжелый бинарный вес (60 МБ). Рекомендован полный отказ от WebRTC в пользу прямого нативного TCP (mDNS) с быстрым облачным фоллбэком.

---

## 4. Реализация TASK-013 (Ветка `feature/transfer-resilience-and-settings-redesign`)
* **Дата реализации:** 2026-09-10
* **Базовый коммит:** `7810b3c` (помечен тегом `local-transfer-stable-7810b3c`).
* **Реализованные компоненты:**
  1. **Ликвидация бага зависшей загрузки в `FileTransferManager.swift`:**
     - Добавлены таблицы активных ресурсов: `activeConnections: [UUID: NWConnection]`, `activeFileHandles: [UUID: FileHandle]`, `activeStagingURLs: [UUID: URL]`, `activeWatchdogs: [UUID: DispatchWorkItem]`.
     - Метод `cancelTransfer(id:)` переведен на выделенную очередь `transferQueue`: мгновенно вызывает `conn.cancel()`, закрывает дескриптор файла, удаляет временный файл `.airpaste_staging` и очищает UI за < 2 мс.
     - Внедрен 15-секундный Idle Watchdog: автоматический сброс соединения при отсутствии чанков > 15 секунд с уведомлением пользователя.
     - Устранен скрытый дедлок: удален блокирующий вызов `DispatchQueue.main.sync` из `isTransferCancelled`.
     - Внедрен двухфазный коммит (Staging `.part`): файлы пишутся во временный скрытый файл и перемещаются атомарно только при 100% успехе.
  2. **Изоляция архитектуры (MVVM):**
     - Создан класс `SettingsViewModel.swift`, оборачивающий все настройки и сервисы (`BookmarkManager`, `DeviceManager`, `HistoryManager`, `UserDefaults`) без прямого доступа из View к сокетам или криптографии.
  3. **Редизайн `SettingsView.swift` по 10 эвристикам Нильсона:**
     - Архитектура на базе `NavigationSplitView` со стилем Liquid Glass (`.ultraThinMaterial`, тонкие контуры, иерархические SF Symbols).
     - 5 разделов: Основные, Устройства, История, Сеть и статус, О программе.
     - Закрыты эвристики: видимость статуса системы (живые индикаторы IP/mDNS/порта), соответствие реальному миру (кнопка «Показать в Finder», `ByteCountFormatter`), свобода и контроль (сброс настроек по умолчанию, подтверждения очистки), предотвращение ошибок (проверка прав на запись в директорию `isWritableFile`).
  4. **Обновление `ActiveTransfersView.swift`:**
     - Индикация переданных байт в реальном времени, плавная анимация появления/исчезновения плашки, кнопка отмены `xmark.circle.fill`.
* **Краевые случаи и защита (Try-Catch):**
  - Обернуты все вызовы `try fileHandle.write(contentsOf:)`, `try fileHandle.close()`, `try FileManager.default.removeItem`, `try FileManager.default.moveItem`.
  - Защита от дедлоков и гонок при одновременной отмене и приходе EOF.
* **Статус тестирования и сборки:**
  - QA Tester выполнил чистую сборку `xcodebuild -project macOS/AirPaste.xcodeproj -scheme AirPaste -configuration Debug clean build CODE_SIGNING_ALLOWED=NO`.
  - Результат: **BUILD SUCCEEDED**, код выхода 0. Все модули скомпилированы и согласованы.

---

## 5. Реализация TASK-000 (Ветка `feature/transfer-resilience-and-settings-redesign`)
* **Дата реализации:** 2026-09-13
* **Компоненты:**
  1. **Ликвидация 6-часового таймаута FGS (Android 14/15):**
     - В [`AndroidManifest.xml`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/AndroidManifest.xml) заменено разрешение `FOREGROUND_SERVICE_DATA_SYNC` на `FOREGROUND_SERVICE_CONNECTED_DEVICE`.
     - Служба [`SentinelService`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/SentinelService.kt) переведена на `android:foregroundServiceType="connectedDevice"`.
     - В [`SentinelService.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/SentinelService.kt) вызовы `startForeground` обновлены на `ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE`.
     - Устранен краш в `onTimeout()`: удален запрещенный перезапуск FGS, реализован корректный graceful stop (`stopForeground(STOP_FOREGROUND_REMOVE)` + `stopSelf()`).
  2. **Защита от сброса и блокировки буфера обмена (Xiaomi MIUI/HyperOS + AOSP):**
     - В [`MainActivity.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/MainActivity.kt) добавлен автоматический запрос исключения из оптимизации батареи (`ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`) в `onCreate()`.
     - Внедрен компонент `XiaomiSetupCard` с диплинками в систему безопасности MIUI/HyperOS (Автозапуск, Всплывающие окна в фоне / Буфер обмена, Контроль активности: Без ограничений).
     - Добавлена команда ADB для фиксации постоянных прав: `appops set com.example.airpaste AUTO_REVOKE_PERMISSIONS_IF_UNUSED ignore`, `10020 allow`, `10008 allow`, `10017 allow`.
  3. **Отказоустойчивость потока логов и надзор службы специальных возможностей:**
     - В [`LogcatWatcher.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/LogcatWatcher.kt) реализован цикл авто-переподключения с задержкой 2 с при обрыве потока чтения `logcat`.
     - В [`ClipboardSentinel.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ClipboardSentinel.kt) добавлен супервизор `ensureSentinelServiceAlive()` с проверкой при событиях доступности и подключении службы.
     - В [`SentinelService.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/SentinelService.kt) добавлен безопасный вызов `takePersistableUriPermission` с перехватом `SecurityException`.
* **Статус компиляции:**
  - `./gradlew assembleDebug`: **BUILD SUCCESSFUL in 13s**, код выхода 0.

---

## 6. Реализация TASK-028 (Настраиваемый Cloud Relay BYOK, изоляция секретов и интерактивное руководство)
* **Дата реализации:** 2026-09-20
* **Ветка:** `feature/transfer-resilience-and-settings-redesign`
* **Реализованные компоненты:**
  1. **Полная изоляция секретов от Git:**
     - В [`.gitignore`](file:///Users/test/LittleProjects/AirPaste/.gitignore) добавлены `local_secrets.json`, [`macOS/AirPaste/GoogleService-Info.plist`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/GoogleService-Info.plist) и [`Android/app/google-services.json`](file:///Users/test/LittleProjects/AirPaste/Android/app/google-services.json).
     - Секретные файлы с реальными ключами сняты с отслеживания репозитория (`git rm --cached`).
     - Созданы публичные шаблоны [`macOS/AirPaste/GoogleService-Info.plist.example`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/GoogleService-Info.plist.example) и [`Android/app/google-services.json.example`](file:///Users/test/LittleProjects/AirPaste/Android/app/google-services.json.example).
  2. **Локальный сидинг ключей для разработчика:**
     - Локальный конфигуратор [`local_secrets.json`](file:///Users/test/LittleProjects/AirPaste/local_secrets.json) автоматически инициализирует параметры в `UserDefaults` на macOS без необходимости ручного ввода.
  3. **Настройки Cloud Relay в macOS ([`SettingsView.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/SettingsView.swift) и [`SettingsViewModel.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/SettingsViewModel.swift)):**
     - Добавлена карточка «Облачный ретранслятор (Cloud Relay)» со строгим системным дизайном Apple HIG без эмодзи.
     - Поля ввода `Project ID`, `API Key` (с маскированием SecureField) и тумблер включения/выключения.
     - Кнопка «Протестировать и сохранить» с асинхронным запросом к Firestore REST API и индикатором статуса.
     - Модальное окно [`CloudRelayGuideSheet`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/SettingsView.swift#L740) с пошаговым руководством по настройке проекта в Firebase Console и кнопкой копирования готовых правил Firestore Rules.
  4. **Динамическая реконфигурация Firebase ([`FirebaseCloudRelay.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FirebaseCloudRelay.swift) и [`WebRTCManager.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/WebRTCManager.swift)):**
     - Безопасное удаление активного экземпляра через `currentApp.delete` перед повторной конфигурацией с новыми параметрами проекта.
     - Реакция на изменение настроек через уведомления `CloudRelayConfigChanged`.
  5. **Сквозная передача через QR-код сопряжения:**
     - В [`PairingView.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/PairingView.swift) параметры Cloud Relay добавляются в строку сопряжения.
     - В [`MainActivity.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/MainActivity.kt) реализован безопасный парсинг с конца массива, устойчивый к двоеточиям в имени устройства.
  6. **Отказоустойчивость сокетов на Android ([`FirebaseCloudRelay.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/FirebaseCloudRelay.kt) и [`WebRTCSignalingClient.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/WebRTCSignalingClient.kt)):**
     - Установлены таймауты `connectTimeout = 10000` и `readTimeout = 10000`.
     - Все вызовы `disconnect()` защищены блоками `finally`.
  7. **Полировка эргономики и симметрии настроек ([`SettingsView.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/SettingsView.swift)):**
     - Симметрия тумблеров: контейнер `HStack(alignment: .center)` со `Spacer()` и `.labelsHidden()` прижимает переключатель Cloud Relay и переключатель режима отладки строго к правому краю карточек по одной вертикали.
     - Оптимизация кнопок: текст сокращен до «Протестировать» и «Инструкция», исключив усечение надписей многоточием (`...`).
* **Результаты верификации QA:**
  - macOS сборка: **BUILD SUCCEEDED**.
  - Развертывание: обновлено в `/Applications/AirPaste Beta.app`.
  - Визуальный контроль: проверено скриншотом в реальном окне приложения.
  - Android сборка: **BUILD SUCCESSFUL**.
  - Модульные тесты: **testDebugUnitTest SUCCESSFUL**.
