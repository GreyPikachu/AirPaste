# Задача TASK-013: Ликвидация бага зависшей загрузки в FileTransferManager и редизайн SettingsView по 10 эвристикам Нильсона

## 1. Ссылки на контекст Memory Bank
* Синтез мозгового штурма Сессии 03: [consensus_synthesis.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/brainstorms/session_03_ux_redesign_and_transfer_resilience/consensus_synthesis.md)
* Системные паттерны: [systemPatterns.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/systemPatterns.md)
* Спецификация UI SwiftUI: [swiftui-modern-ui SKILL.md](file:///Users/test/.gemini/config/plugins/modern-web-guidance-plugin/skills/swiftui-modern-ui/SKILL.md)
* Реестр задач: [_index.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/tasks/_index.md)

---

## 2. Что конкретно нужно реализовать

### Часть 1: Исправление `macOS/AirPaste/FileTransferManager.swift` (Ликвидация зависшей загрузки)
1. **Реестр активных сокетов и дескрипторов:**
   Добавить в `FileTransferManager`:
   ```swift
   private var activeConnections: [UUID: NWConnection] = [:]
   private var activeFileHandles: [UUID: FileHandle] = [:]
   private var activeStagingURLs: [UUID: URL] = [:]
   private var activeWatchdogs: [UUID: DispatchWorkItem] = [:]
   private let transferQueue = DispatchQueue(label: "com.gp.AirPaste.transferQueue", qos: .userInitiated)
   ```
2. **Мгновенный Cancel в `cancelTransfer(id: UUID)`:**
   При вызове `cancelTransfer`:
   * Отменить watchdog: `activeWatchdogs[id]?.cancel()`.
   * Немедленно закрыть сокет: `activeConnections[id]?.cancel()`.
   * Закрыть `FileHandle`: `try? activeFileHandles[id]?.close()`.
   * Удалить временный staging-файл с диска: `try? FileManager.default.removeItem(at: stagingURL)`.
   * Очистить словари сессии.
   * На `DispatchQueue.main` немедленно удалить трансфер из `activeTransfers` (0 мс задержки).
3. **Устранение дедлока `isTransferCancelled`:**
   Удалить `DispatchQueue.main.sync`. Проверять отмену по наличию сессии в `activeConnections` на очереди `transferQueue`.
4. **Watchdog неактивности (Idle Timeout 15 сек):**
   При старте и после каждого полученного чанка планировать `DispatchWorkItem` с задержкой 15 секунд. Если в течение 15 секунд чанки не поступают — автоматически вызывать `cancelTransfer(id:)` и показывать уведомление: *«Передача файла \(filename\) прервана по таймауту»*.
5. **Two-Phase Commit (Staging `.part`):**
   Писать во временный файл `.\(filename).airpaste_staging`. Перемещать в целевую папку только при 100% успехе (`FileManager.default.moveItem`).

---

### Часть 2: Изоляция и редизайн `macOS/AirPaste/SettingsView.swift` (10 эвристик Нильсона и Liquid Glass)
1. **Создание `macOS/AirPaste/SettingsViewModel.swift`:**
   * Вынести всё состояние настроек в `@MainActor class SettingsViewModel: ObservableObject`.
   * Обернуть взаимодействие с `BookmarkManager.shared`, `DeviceManager.shared`, `HistoryManager.shared`, `UserDefaults`.
   * Обеспечить полную сохранность существующих публичных методов бэкенда.
2. **Редизайн `SettingsView.swift` на базе `NavigationSplitView`:**
   * Внедрить стиль Liquid Glass по спецификации: `.background(.ultraThinMaterial)`, карточная верстка, SF Symbols.
   * Реализовать 5 разделов в боковом меню:
     1. **Основные (General):** Имя устройства с валидацией, папка сохранения с кнопкой «Показать в Finder», переключатель сохранения истории, кнопка «Сбросить по умолчанию» (Эвристики #2, #3, #5).
     2. **Устройства (Devices):** Список сопряженных устройств с иконками платформ, статусом последнего подключения, подтверждением удаления (Эвристики #5, #6).
     3. **История буфера (History):** Степпер лимита, статистика, кнопка очистки с подтверждением `confirmationDialog` (Эвристики #1, #3).
     4. **Сеть и статус (Network):** Индикаторы готовности сетевого слушателя, IP-адрес, порт, статус mDNS (Эвристика #1).
     5. **О программе (About):** Информация о шифровании AES-GCM-256, используемые порты для фаервола, кнопка перехода к логам (Эвристика #10).
3. **Обновление `macOS/AirPaste/ActiveTransfersView.swift`:**
   * Плавная анимация появления/исчезновения плашки прогресса (`withAnimation`).
   * Кнопка отмены `xmark.circle.fill` с мгновенным визуальным откликом.

---

## 3. Требования к Разработчику (Coder)
* Писать код небольшими модулями.
* Никаких прямых мутаций сетевых сокетов из View — только через `FileTransferManager` и `SettingsViewModel`.
* Строгий запрет на самостоятельное тестирование: Разработчик только пишет и компилирует код (`xcodebuild`).
* После успешной компиляции обновить `progress.md` и передать задачу Тестировщику (QA Tester).

---

## 4. Статус выполнения: ЗАВЕРШЕНО И ВЕРИФИЦИРОВАНО
* [x] Реализованы механизмы безопасного прерывания `FileTransferManager` (hard cancel сокета, закрытие дескрипторов, staging commit, 15с таймаут).
* [x] Создан архитектурный слой `SettingsViewModel.swift` с полной изоляцией бэкенда.
* [x] Выполнен редизайн `SettingsView.swift` по 10 эвристикам Нильсона на `NavigationSplitView` с Liquid Glass.
* [x] Обновлен `ActiveTransfersView.swift` для мгновенной отмены и форматирования байт.
* [x] Устранена ошибка компиляции вызова `IPUtils.getLocalIPAddress()` -> `getLocalIPAddress()`.
* [x] Верифицировано QA Tester: чистая сборка таргета macOS `AirPaste` успешна (**BUILD SUCCEEDED**, код 0).

