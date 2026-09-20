# Задачи и Дорожная Карта: AirPaste

## Реестр задач разработки (Сформирован по результатам Swarm 2.0)

### Эпик 0: Живучесть и фоновый режим 24/7 (P0 — Background Persistence)
- [x] **TASK-000:** Ликвидация 6-часового таймаута Android 14/15: переход с `dataSync` на `FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE`, вызов `ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`, безопасный `onTimeout`, авто-переподключение логов и устранение сброса разрешений буфера обмена на Xiaomi MIUI/HyperOS.

### Эпик 1: Безопасность и устранение критических уязвимостей (P0 — Security)
- [ ] **TASK-001:** Внедрить `TYPE_FILE_ENCRYPTED = 0x14` в `NetworkClient.kt` и `NetworkService.swift` (поблочный AES-256-GCM по 64 КБ для файлового стриминга).
- [ ] **TASK-002:** Миграция хранения мастер-ключа из открытых `UserDefaults` / `SharedPreferences` в macOS Keychain и AndroidKeyStore (`EncryptedSharedPreferences`).
- [ ] **TASK-003:** Санитизация имен файлов (`.lastPathComponent`) в `FileTransferManager.swift` для предотвращения Path Traversal.

### Эпик 2: Сетевая стабилизация и устранение задержек (P1 — Networking & Performance)
- [ ] **TASK-004:** Устранить 1-КБ аномалию сокетов: включить `TCP_NODELAY`, установить системные буферы `SO_SNDBUF`/`SO_RCVBUF` в 65 536 байт и задать `socket.soTimeout = 10000`.
- [ ] **TASK-005:** Устранить потенциальные дедлоки UI на Mac: перенести прием пакетов в `NetworkService.swift` на фоновую очередь `DispatchQueue(qos: .userInitiated)`.
- [ ] **TASK-006:** Ликвидация паразитного дискового ввода-вывода: удалить `copyUriToCache` в `SentinelService.kt`, переведя отправку на прямой стриминг из `ContentResolver`.
- [ ] **TASK-007:** Последовательная очередь пакетной отправки: внедрить `Channel` с `concurrency = 1` в `SentinelService.kt` для исключения гонок при шаринге пачки фото.

### Эпик 3: Двунаправленная передача Mac -> Android и Drop-Target в Menu Bar (P1 — Bidirectional Sync & Drag-and-Drop)
- [ ] **TASK-024:** Двунаправленная передача Mac -> Android, плавающее Hover Drop Window в Menu Bar, клиент отправки NWConnection с обработкой Doze Mode/Sleep/обрывов и сервер приема на Android (`Downloads/AirPaste`).
- [ ] **TASK-010:** Внедрить алгоритм `EchoGuard` (SHA-256 кэш на 8 секунд) для предотвращения зацикливания буфера обмена.

### Эпик 4: Упрощение архитектуры и отказ от WebRTC (P3 — Architecture Cleanup)
- [ ] **TASK-011:** Полное удаление `LiveKitWebRTC.xcframework` и `WebRTCSignalingClient.kt` (облегчение проекта на 60 МБ, экономия до 70 МБ RAM).
- [ ] **TASK-012:** Упрощение каскада: Локальный прямой TCP (основной) $\rightarrow$ Firebase Cloud Relay (быстрый резервный канал при разных сетях).

### Эпик 5: Отказоустойчивость загрузок и редизайн настроек (P0/P1 — macOS UI & Transfer Resilience)
- [x] **TASK-013:** Ликвидация бага зависшей загрузки в `FileTransferManager.swift` (хранение `activeConnections`, мгновенный `cancelTransfer`, 15-секундный Watchdog, Staging `.part` файлы, устранение дедлока `DispatchQueue.main.sync`).
- [x] **TASK-014:** Редизайн окна настроек `SettingsView.swift` по 10 эвристикам Нильсона и Liquid Glass на базе `NavigationSplitView` с изоляцией через `SettingsViewModel`.
- [x] **TASK-015:** Обновление `ActiveTransfersView.swift` (индикация байт через `ByteCountFormatter`, плавная анимация, мгновенный отклик при отмене).

### Эпик 6: Редизайн Menu Bar и окна «Вся история» (P1 — Native macOS UI/UX & Nielsen Heuristics)
- [x] **TASK-016:** Редизайн интерфейса строки состояния Menu Bar (симметричные SF Symbols, эстетичный Empty State, сквозная локализация, восстановление кнопки подключения устройств) и полная переработка окна «Вся история» (`HistoryWindowView.swift`) на нативном `NavigationSplitView` с фильтрами, системным поиском и устранением паразитного блюра.

### Эпик 7: Finder Reveal, Превью изображений, Окно QR и Полировка Настроек (P1 — UI/UX & Media Pipeline)
- [x] **TASK-017:** Reveal in Finder при клике по фото/файлу в Menu Bar без загрязнения буфера обмена (`AirPasteApp.swift`, `HistoryMenuItemView.swift`).
- [x] **TASK-018:** Транскодирование входящих WebP в валидный Baseline JPEG и атомарная запись для мгновенных миниатюр в Finder (`ClipboardManager.swift`).
- [x] **TASK-019:** Полный редизайн окна сопряжения и QR-кода на Liquid Glass с тактильным откликом и защитой от утечек GPU (`PairingView.swift`, `AirPasteApp.swift`).
- [x] **TASK-020:** Выравнивание ширины карточек в `SettingsView.swift` и стилизация Liquid Glass (`SCR-20260912-typz.png`).

### Эпик 8: Отказоустойчивое логирование и диагностика (P1 — Resilient Logging & Diagnostics)
- [x] **TASK-021:** Отказоустойчивый файл-логгер и система диагностики для macOS (`FileLogger.swift`, `AppLogger.swift`, `SettingsView.swift`).
- [x] **TASK-022:** Устранение состояния гонки при захвате скриншотов на Android (`MediaSentinel.kt`, `IS_PENDING`, debounce, deduplication).
- [x] **TASK-026:** Отказоустойчивый логгер Android (`AppLogger.kt`, кольцевой буфер 500 записей, файл-логгер 2 МБ, тумблер Debug Mode, просмотрщик логов в `MainActivity.kt`) и нативный триггер буфера обмена без `LogcatWatcher`.

### Эпик 9: Полная переработка интерфейса Android и исследование UI/UX MCP (P2 — Future Modern Android UI & Chat Feed)
- [ ] **TASK-023:** Исследование UI/UX MCP инструментов, редизайн интерфейса Android (Jetpack Compose, анимации, чаты устройств, настройки и встроенные логи).

### Эпик 10: Автономная активация и онбординг Android (P2 — On-Device ADB Activation & Zero-PC Setup)
- [ ] **TASK-025:** Автономная локальная активация разрешений на Android (On-Device Wireless ADB / Self-Pairing без ПК и Shizuku) с однократной персистентной фиксацией прав.

### Эпик 11: Бесшовная непрерывность контекста (P2 — AirPaste Handoff & Context Continuity)
- [ ] **TASK-027:** [Бесшовная передача контекста активности (AirPaste Handoff: YouTube, Web-браузеры, активные вкладки) без ручного шеринга](file:///Users/test/LittleProjects/AirPaste/.memory_bank/tasks/027-airpaste-handoff-active-context-continuity.md) с отображением карточки продолжения в строке меню macOS.

### Эпик 12: Настраиваемый Cloud Relay и изоляция секретов (P1 — BYOK Cloud Relay & Secret Isolation)
- [x] **TASK-028:** [Настраиваемый Cloud Relay (BYOK), изоляция ключей, валидатор подключения и интерактивное руководство](file:///Users/test/LittleProjects/AirPaste/.memory_bank/tasks/028-custom-cloud-relay-byok-and-secret-isolation.md)


