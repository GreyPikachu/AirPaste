# Задача TASK-021: Отказоустойчивый файл-логгер и система диагностики для macOS

## 1. Ссылки на контекст Memory Bank
* Синтез мозгового штурма Сессии 06: [consensus_synthesis.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/brainstorms/session_06_resilient_logging_and_diagnostics/consensus_synthesis.md)
* Реестр задач: [_index.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/tasks/_index.md)

---

## 2. Что конкретно реализуется
* **Файлы:**
  - `macOS/AirPaste/FileLogger.swift` (Новый: легковесный потокобезопасный файл-логгер с ротацией).
  - `macOS/AirPaste/AppLogger.swift` (Новый: фасад с Dual Sink `os.Logger` + `FileLogger`, in-memory кэш уровня, early-exit).
  - `macOS/AirPaste/NetworkService.swift`, `ClipboardManager.swift`, `FileTransferManager.swift` (подключение `AppLogger`).
  - `macOS/AirPaste/SettingsView.swift` (карточка «Диагностика и Логирование» с переключателем Debug Mode и кнопкой открытия логов в Finder).

* **Архитектурные требования:**
  1. Лог пишется в `~/Library/Logs/AirPaste/airpaste.log` без системного маскирования `<private>`.
  2. Фоновая serial GCD очередь (`qos: .utility`) — 0% задержки UI или сетевых сокетов.
  3. O(1) размер файла в памяти и ротация при достижении 2 МБ (хранится только 1 архивный файл `.old`, суммарно не более 4 МБ).
  4. Early-exit через `@autoclosure`: 0 аллокаций памяти при отключенном уровне.
  5. Санитизация приватных данных (не логировать текст буфера и криптоключи).

---

## 3. Критерии приемки QA
- [x] 1. Файл `~/Library/Logs/AirPaste/airpaste.log` создается при запуске приложения и наполняется форматированными записями (`[TIMESTAMP] [LEVEL] [CATEGORY] Message`).
- [x] 2. В логе видны реальные технические данные (IP-адреса, порты, размеры байт, типы пакетов) без тега `<private>`.
- [x] 3. При отключенном Debug Mode в лог пишутся только INFO, WARNING, ERROR; при включенном — подробные DEBUG-записи сокетов и чанков.
- [x] 4. Кнопка в Настройках открывает лог-файл в Finder с его выделением.
- [x] 5. Проект собирается начисто через `xcodebuild` (Exit Code 0).

---

## 4. Отчет о верификации QA (QA Tester)
* **Сборка и установка:** Собрано через `xcodebuild` (Exit Code 0), установлено в `/Applications/AirPaste Beta.app`, подписано ad-hoc.
* **Проверка файла лога:** Файл [`/Users/test/Library/Logs/AirPaste/airpaste.log`](file:///Users/test/Library/Logs/AirPaste/airpaste.log) успешно создан и наполняется записями всех системных сервисов:
  ```
  [2026-09-13 00:06:02.478] [INFO] [AppDelegate] AirPaste macOS started (Debug logging: false)
  [2026-09-13 00:06:02.699] [INFO] [NetworkService] Network path monitor started
  [2026-09-13 00:06:02.700] [INFO] [SecurityManager] Loaded persisted shared key
  [2026-09-13 00:06:02.784] [INFO] [NetworkService] NWListener ready on port Optional(57657)
  ```
* **Проверка отсутствия `<private>`:** Порты, имена файлов, размеры байт и расширения записываются открытым текстом без маскирования Darwin Unified Log.
* **Проверка интерфейса Настроек:** Вкладка «Сеть и диагностика» содержит карточку «Диагностика и Логирование» с переключателем Debug Mode, индикатором размера файла («2 KB») и кнопками управления.
* **Проверка Reveal in Finder:** Нажатие кнопки «Показать в Finder» активирует Finder и выделяет [`airpaste.log`](file:///Users/test/Library/Logs/AirPaste/airpaste.log) (`selection: Macintosh HD:Users:test:Library:Logs:AirPaste:airpaste.log`).
* **Вердикт QA:** Приемка пройдена на 100%. Готово к коммиту интегратором.
