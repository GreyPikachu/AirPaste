# Red-Team аудит (Proof-of-Flaw): Отказоустойчивость передачи файлов и аудит UI по эвристикам Нильсона

**Сессия мозгового штурма:** 03 — Редизайн настроек, устойчивость передачи данных и изоляция архитектуры  
**Роль:** Brainstorm Critic / Red-Teamer (Swarm 2.0)  
**Дата:** 2026-09-10  
**Статус:** Verified & Self-Refined  

---

## 1. Введение и позиция Скептика

Главный тезис текущей ревизии AirPaste: **подсистема передачи файлов спроектирована в иллюзии «идеальной локальной сети без сбоев»**, а текущий пользовательский интерфейс настроек провоцирует фатальные регрессии сетевого бэкенда и криптографии при малейшем неосторожном рефакторинге.

Ключевые дефекты в текущей кодовой базе:
1. Кнопка отмены в [`ActiveTransfersView.swift:L43-L45`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/ActiveTransfersView.swift#L43-L45) является плацебо: сокет `NWConnection` не закрывается, дескриптор `FileHandle` не освобождается, временные файлы не удаляются.
2. В [`FileTransferManager.swift:L188`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift#L188) заложен классический дедлок через `DispatchQueue.main.sync` при фоновой обработке пакетов.
3. Дисковый ввод-вывод (`fileHandle.write(contentsOf:)`) выполняется прямо на главном потоке из-за `connection.start(queue: .main)` в [`NetworkService.swift:L97`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/NetworkService.swift#L97).
4. Редизайн настроек без архитектурного контракта неизбежно приведет к сбросу симметричного ключа AES-256 в [`SecurityManager.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/SecurityManager.swift) и шторму рестартов сокетов в [`NetworkService.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/NetworkService.swift).

---

## 2. NotebookLM Fact-Check & Citations

В ходе верификации архитектурных паттернов потоковой передачи данных и конкурентности с базой знаний (NotebookLM `490913a1-7b80-4751-b92d-48920838537f`) получены следующие нормативные выводы и подтверждения уязвимостей:

1. **Зависание ожидающих запросов при отмене (Hanging Waiters on Cancellation):**
   > *«In concurrent request deduplication strategies (such as combining in-flight network requests for the same key), cancelling a waiting request can cause the pipeline to hang indefinitely for that key if the cancellation state is not handled cleanly [5, 6].»*  
   *Источник: Coil / OkHttp Pipeline Guidelines (Changelog 3.6.2, Issue #3566; 3.4.0, Issues #2995, #3326).*  
   **Применение к AirPaste:** Неполная отмена передачи в `FileTransferManager` без уведомления и физического закрытия `NWConnection` оставляет сетевой сокет в состоянии вечного ожидания (`connection.receive`).

2. **Блокировка главного потока и дедлоки сетевых диспетчеров (Main Thread Blocking & Deadlocks):**
   > *«Forcing network stream execution onto the main thread using Dispatchers.Main.immediate causes the dispatcher to block indefinitely or throw a NetworkOnMainThreadException unless network cache policy is explicitly configured [7].»*  
   *Источник: Media/Network Pipeline Concurrency Reference [7].*  
   **Применение к AirPaste:** Привязка сокетов к `queue: .main` в [`NetworkService.swift:L97`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/NetworkService.swift#L97) в сочетании с `DispatchQueue.main.sync` в `isTransferCancelled` создают непосредственный риск взаимоблокировки при одновременном рендеринге SwiftUI.

3. **Повреждение потоков при аварийных прерываниях и отсутствие атомарных коммитов:**
   > *«Corruption on Interrupted Streams: Power loss or crashes mid-stream leave container headers unfinalized or corrupt the output [1]. Mitigation requires Write-Ahead Logging (WAL) for chunk checkpoints and two-phase atomic commits (AtomicFile) for final files [4].»*  
   *Источник: Android Offline Architecture & Constraints Reference [1, 4].*  
   **Применение к AirPaste:** Запись входящих байтов напрямую в итоговый путь `destinationURL` оставляет битый файл на диске при обрыве Wi-Fi или нажатии отмены. Необходим атомарный двухфазный коммит через временный файл.

4. **Утечки дескрипторов файлов и исчерпание системных лимитов ОС (File Descriptor Exhaustion):**
   > *«Fix log check for no available file descriptors on API 26 and 27 [8]. Memory footprint must be bounded using small circular ring buffers (<2MB) to keep memory usage at O(1) [1].»*  
   *Источник: Pipeline Resource Management [1, 8].*  
   **Применение к AirPaste:** Утечка незакрытых экземпляров `FileHandle` при зависаниях сокетов приводит к системной ошибке `EMFILE (errno 24)`.

---

## 3. Топ-10 критических сценариев отказов (Proof-of-Flaw)

### Сценарий 1: Дедлок `DispatchQueue.main.sync` в `isTransferCancelled` при рендеринге SwiftUI
* **Уязвимый код:** [`FileTransferManager.swift:L183-L194`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift#L183-L194).
```swift
private func isTransferCancelled(id: UUID) -> Bool {
    if Thread.isMainThread {
        return activeTransfers.first(where: { $0.id == id })?.isCancelled ?? false
    }
    var cancelled = false
    DispatchQueue.main.sync {
        if let transfer = activeTransfers.first(where: { $0.id == id }) {
            cancelled = transfer.isCancelled
        }
    }
    return cancelled
}
```
* **Proof-of-Flaw (Сценарий воспроизведения):**
  1. Сетевые чанки обрабатываются на фоновой очереди `NWConnection` (или при выносе парсера в фоновый поток). Метод `handleReceivedData` выполняется на потоке `Thread.isMainThread == false`.
  2. Фоновый поток вызывает `isTransferCancelled(id:)`, который блокирует поток через `DispatchQueue.main.sync { ... }`.
  3. В этот же момент главный поток (`Main Thread`) занят вычислением `body` в [`ActiveTransfersView.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/ActiveTransfersView.swift#L7-L55) или обработкой нажатия на иконку отмены.
  4. Если главный поток обращается к `FileTransferManager.shared` или ожидает завершения дисковой записи, возникает взаимная блокировка потоков (`deadlock`).
  5. Более того: вызов `try fileHandle.write(contentsOf: data)` на главном потоке (из-за `connection.start(queue: .main)` в `NetworkService.swift:L97`) блокирует UI при записи блоков по 1 МБ на медленные накопители. При задержке диска >5 секунд срабатывает сторожевой таймер macOS.
* **Сигнал ошибки ОС:** `SIGKILL` от `taskgated` / WindowServer (код `0x8badf00d` — Watchdog Timeout), стек потока фиксирует `dispatch_sync_wait` на `com.apple.main-thread`.
* **Механизм защиты:**
  - Полное удаление вызовов `DispatchQueue.main.sync`.
  - Перевод `FileTransferManager` на Swift Concurrency модель `actor FileTransferEngine` либо последовательную очередь `DispatchQueue(label: "com.airpaste.transferQueue")`.
  - Публикация состояния в UI исключительно через `@Published` на `@MainActor` без обратных синхронных блокировок.

---

### Сценарий 2: Исчерпание файловых дескрипторов (`EMFILE` / "Too many open files") при зависших сокетах
* **Уязвимый код:** [`FileTransferManager.swift:L64-L71`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift#L64-L71), [`FileTransferManager.swift:L175-L181`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift#L175-L181).
* **Proof-of-Flaw (Сценарий воспроизведения):**
  1. В `startTransfer` открывается дескриптор записи: `let fileHandle = try? FileHandle(forWritingTo: destinationURL)`.
  2. Экземпляр `FileTransferManager` **не сохраняет ссылку** на переданный `NWConnection` и `FileHandle` в реестр активных сессий.
  3. Пользователь нажимает кнопку отмены в UI. Вызывается `cancelTransfer(id:)`, который только выставляет флаг `transfer.isCancelled = true` в массиве `activeTransfers`.
  4. Физический сокет не закрывается (`connection.cancel()` не вызывается).
  5. Если на стороне телефона произошел обрыв связи (Doze Mode, уход в другую Wi-Fi сеть), `connection.receive` замирает в ожидании навсегда. Колбэк `handleReceivedData` больше не вызывается.
  6. Дескриптор файла `fileHandle` и TCP-дескриптор сокета остаются открытыми в таблице дескрипторов процесса (`lsof -p <PID>`).
  7. После серии из 150–250 прерванных или зависших передач лимит `RLIMIT_NOFILE` процесса macOS (по умолчанию 256 для оконных приложений) исчерпывается.
  8. Любая последующая операция (сохранение истории в `UserDefaults`, чтение картинок, открытие сокета mDNS) падает с ошибкой ядра.
* **Сигнал ошибки ОС:** `POSIXErrorCode(rawValue: 24)` / `NSPOSIXErrorDomain Code=24 "Too many open files"` (`EMFILE`).
* **Механизм защиты:**
  - Создание таблицы активных сессий:
    ```swift
    private struct ActiveSession {
        let connection: NWConnection
        let fileHandle: FileHandle
        let tempURL: URL
        let finalURL: URL
        var watchdogTimer: DispatchSourceTimer?
    }
    private var activeSessions: [UUID: ActiveSession] = [:]
    ```
  - Метод `cancelTransfer(id:)` обязан атомарно:
    1. Извлечь сессию из `activeSessions`.
    2. Вызвать `session.watchdogTimer?.cancel()`.
    3. Вызвать `session.connection.cancel()`.
    4. Закрыть `session.fileHandle.closeFile()`.
    5. Удалить временный файл с диска.

---

### Сценарий 3: Засорение диска битыми файлами и исчерпание дискового пространства (`ENOSPC`)
* **Уязвимый код:** [`FileTransferManager.swift:L53-L68`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift#L53-L68), [`FileTransferManager.swift:L144-L173`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift#L144-L173).
* **Proof-of-Flaw (Сценарий воспроизведения):**
  1. При старте передачи создается файл непосредственно по целевому пути: `FileManager.default.createFile(atPath: destinationURL.path, contents: nil, attributes: nil)`.
  2. Передается крупный файл (например, архив или видео 8 ГБ).
  3. На 4 ГБ передача прерывается (сбой сети, таймаут, отмена пользователем).
  4. Метод `finishTransfer(..., success: false)` закрывает `fileHandle`, но **не удаляет недокачанный файл**.
  5. Пользователь снова отправляет тот же файл. Цикл в строках 55–61 обнаруживает существующий файл и создает `video (1).mp4`.
  6. На диске остается 4 ГБ мусора. При повторных попытках свободное место на накопителе стремительно исчерпывается.
  7. Недокачанный файл имеет валидное расширение (`.mp4`, `.zip`), но поврежденную структуру (отсутствует MP4 `moov` atom, битый заголовок архива). Попытка открыть его через Finder или сгенерировать миниатюру вызывает зависание демона `quicklookd`.
* **Сигнал ошибки ОС:** `POSIXErrorCode(rawValue: 28)` (`ENOSPC` — "No space left on device"), повреждение целостности файлов.
* **Механизм защиты:**
  - Паттерн двухраундного коммита (Atomic Two-Phase Commit):
    1. Запись ведется исключительно во временный скрытый файл `destinationURL.deletingLastPathComponent().appendingPathComponent(".~" + filename + ".tmp")`.
    2. При любом сбое или отмене вызывается откат: `try? FileManager.default.removeItem(at: tempURL)`.
    3. Только при получении 100% ожидаемых байт и успешном закрытии сокета вызывается атомарное перемещение: `try FileManager.default.moveItem(at: tempURL, to: destinationURL)`.

---

### Сценарий 4: Потеря прав App Sandbox Security-Scoped Bookmark при смене директории
* **Уязвимый код:** [`SettingsView.swift:L102-L116`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/SettingsView.swift#L102-L116), [`BookmarkManager.swift:L12-L27`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/BookmarkManager.swift#L12-L27), [`FileTransferManager.swift:L28-L43`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift#L28-L43).
* **Proof-of-Flaw (Сценарий воспроизведения):**
  1. Пользователь в настройках через `NSOpenPanel` выбирает папку на внешнем SSD `/Volumes/ExtremeSSD/AirPaste`.
  2. `BookmarkManager.shared.saveBookmark(for: url)` сохраняет закладку и активирует ресурс через `startAccessingSecurityScopedResource()`.
  3. В текущей реализации `BookmarkManager.swift:L30` флаг `hasRestored` кэширует URL в памяти.
  4. Если внешний диск был отключен, или если в новом UI пользователь перевыбирает папку через обычное текстовое поле (без диалога `NSOpenPanel`), security-scoped расширение ядра аннулируется.
  5. В `FileTransferManager.swift:L28-L43` свойство `saveDirectory` пытается создать директорию:
     `try? FileManager.default.createDirectory(at: dirUrl, withIntermediateDirectories: true)`.
  6. Песочница macOS (App Sandbox) блокирует операцию ввода-вывода.
  7. В строке 64 `FileHandle(forWritingTo: destinationURL)` возвращает `nil`. Передача мгновенно сбрасывается (`connection.cancel()`), а пользователь не получает никакой обратной связи.
* **Сигнал ошибки ОС:** `NSFileReadNoPermissionError` / `EPERM (errno 1)` / `EACCES (errno 13)`, системный лог Sandbox Violation от демона `sandboxd`.
* **Механизм защиты:**
  - Запретить ручной ввод пути через `TextField` — выбор папки допустим исключительно через `NSOpenPanel` с генерацией Security-Scoped Bookmark.
  - В `BookmarkManager` обрабатывать состояние `isStale` с автоматическим обновлением закладки.
  - При ошибке `EACCES` автоматически откатываться на стандартную папку внутри контейнера песочницы (`~/Downloads/AirPaste`) и показывать пользователю информативный баннер с кнопкой «Выбрать папку заново».

---

### Сценарий 5: Гонка потоков между обновлением прогресса на 100% и закрытием сокета EOF
* **Уязвимый код:** [`FileTransferManager.swift:L119-L141`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift#L119-L141).
* **Proof-of-Flaw (Сценарий воспроизведения):**
  1. Последний чанк данных приходит в `handleReceivedData`. Вычисляется условие `newReceivedSize >= expectedSize`.
  2. В строке 121 ставится задача в `DispatchQueue.main.async` на обновление прогресса:
     `self.activeTransfers[index].receivedSize = newReceivedSize`.
  3. Сразу за этим в строке 130 вызывается `self.finishTransfer(...)`.
  4. В `finishTransfer` в очередь `DispatchQueue.main.async` ставится задача на удаление:
     `self.activeTransfers.remove(at: index)`.
  5. Одновременно сокет закрывается со стороны клиента, генерируя сетевой флаг `isComplete == true`, который инициирует повторный вызов `finishTransfer`.
  6. На главном потоке задача удаления может опередить задачу обновления или выполниться дважды:
     - `self.activeTransfers.remove(at: index)` вызывается по некорректному индексу.
     - SwiftUI внутри `ActiveTransfersView` выполняет анимацию `ProgressView` по `id` элемента, который уже удален из коллекции.
  7. В MenuBar срабатывает `AppDelegate.rebuildHistorySection()`, пересоздавая `NSHostingView` прямо в фазе анимации SwiftUI, приводя к глитчам интерфейса или крэшу diff-движка.
* **Сигнал ошибки ОС:** `EXC_BAD_INSTRUCTION` (Swift runtime array index out of range), мерцание выпадающего меню строки состояния.
* **Механизм защиты:**
  - Введение детерминированного конечного автомата `TransferState`: `.receiving -> .verifying -> .completed -> .cleanedUp`.
  - Повторные вызовы `finishTransfer` блокируются атомарным флагом `guard !session.isFinished.exchange(true) else { return }`.
  - Задержка завершения (Graceful Completion Delay 0.5с): перед удалением из `activeTransfers` показывать пользователю состояние 100% с зеленой галочкой.

---

### Сценарий 6: Сброс симметричного ключа шифрования `SecurityManager` при рендеринге UI
* **Уязвимый код:** [`SecurityManager.swift:L109-L131`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/SecurityManager.swift#L109-L131), [`SettingsView.swift:L119-L171`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/SettingsView.swift#L119-L171).
* **Proof-of-Flaw (Сценарий воспроизведения):**
  1. В `SecurityManager.swift` метод `generatePairingCode()` генерирует новый ключ и сразу перезаписывает постоянное хранилище:
     ```swift
     sharedKey = key
     UserDefaults.standard.set(base64Key, forKey: "AirPasteSharedKey")
     ```
  2. Если при проектировании нового экрана настроек разработчик свяжет генерацию QR-кода с вызовом `generatePairingCode()` вместо `getCurrentOrGeneratePairingCode()` (например, внутри `.onAppear` или в теле SwiftUI View):
  3. Каждое открытие окна настроек или переключение вкладки будет незаметно перезаписывать симметричный ключ AES-256 в `UserDefaults`.
  4. Телефон Android, сохраняющий прежний ключ, отправляет зашифрованный пакет (`PacketType.fileEncrypted = 0x14` или `0x11`).
  5. В `NetworkService.swift:L233` функция `SecurityManager.shared.decrypt(data: payload)` завершается сбоем:
     `CryptoKitError.authenticationFailure` (GCM Tag Mismatch).
  6. Все входящие сообщения и файлы с сопряженного смартфона молча отбрасываются. Пользователь считает, что приложение «сломалось».
* **Сигнал ошибки ОС:** `CryptoKit.CryptoKitError.authenticationFailure`, дроп пакетов в строке `NetworkService.swift:L238`.
* **Механизм защиты:**
  - Строгое разделение: UI не имеет прямого доступа к мутирующим методам `SecurityManager`.
  - Генерация нового ключа разрешается только через явное действие пользователя с диалогом подтверждения: «Сгенерировать новый ключ? Связь со всеми устройствами будет разорвана».
  - Покрытие юнит-тестами: открытие и рендеринг любого View настроек не должны изменять значение `UserDefaults.standard.string(forKey: "AirPasteSharedKey")`.

---

### Сценарий 7: Шторм перезапусков `NWListener` и коллизия портов (`EADDRINUSE`) при вводе имени устройства
* **Уязвимый код:** [`SettingsView.swift:L39`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/SettingsView.swift#L39), [`NetworkService.swift:L41-L81`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/NetworkService.swift#L41-L81), [`NetworkService.swift:L269-L275`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/NetworkService.swift#L269-L275).
* **Proof-of-Flaw (Сценарий воспроизведения):**
  1. В `SettingsView` текстовое поле `TextField("", text: $deviceName)` связано напрямую со свойством `@AppStorage("device_name")`.
  2. Если в новой архитектуре связать изменение имени с обновлением mDNS-сервиса через `networkService.restart()`:
  3. Пользователь быстро вводит название устройства, например: "MacBook Studio" (14 символов).
  4. На каждый символ в очереди планируется вызов `restart()`.
  5. Метод `restart()` выполняет `stop()` (`listener?.cancel()`) и через 1 секунду вызывает `start()`.
  6. В сетевом стеке Darwin сокет TCP не освобождается мгновенно, задерживаясь в состоянии `TIME_WAIT`.
  7. Конкурирующие экземпляры `NWListener` пытаются занять порт до полного закрытия предыдущего слушателя.
  8. Возникает ошибка `POSIXErrorCode.EADDRINUSE` (код 48: Address already in use) или коллизия mDNS `kDNSServiceErr_NameConflict (-65548)`.
  9. Слушатель переходит в фатальное состояние `.failed`, прием данных по локальной сети полностью прекращается до ручного перезапуска AirPaste.
* **Сигнал ошибки ОС:** `NWError.posix(POSIXErrorCode.EADDRINUSE)` (код 48), `kDNSServiceErr_NameConflict (-65548)`.
* **Механизм защиты:**
  - Изоляция UI-ввода: изменения `deviceName` не должны вызывать перезапуск сетевого сервиса.
  - Применение оператора `.debounce(for: .milliseconds(600), scheduler: RunLoop.main)` в `SettingsViewModel`.
  - Динамическое обновление mDNS TXT-записи через `listener.serviceRegistrationUpdateHandler` без пересоздания сокета TCP.

---

### Сценарий 8: Нарушение эвристик Нильсона #1 и #9 — «Черный ящик» состояния сети и зависаний
* **Нарушаемые эвристики:** 
  - **Эвристика #1: Visibility of system status (Видимость состояния системы).**
  - **Эвристика #9: Help users recognize, diagnose, and recover from errors (Помощь в распознавании и исправлении ошибок).**
* **Proof-of-Flaw (Анализ интерфейса):**
  1. В текущем [`StatusMenuItemView.swift:L535-L540`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/AirPasteApp.swift#L535-L540) состояние сети отображается единственной текстовой строкой с модификатором `lineLimit(1)`.
  2. При возникновении ошибки сети (брандмауэр заблокировал порт, нет связи с mDNS, разные подсети Wi-Fi) пользователь видит лишь усеченную строку `"Ошибка: ..."` без технических подробностей.
  3. В интерфейсе отсутствует информация:
     - Локальный IP-адрес и порт слушателя.
     - Состояние mDNS-анонса (`_airpaste._tcp`).
     - Активно ли P2P-соединение через WebRTC Relay.
  4. При зависании загрузки прогресс-бар в [`ActiveTransfersView.swift:L29-L33`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/ActiveTransfersView.swift#L29-L33) замирает на случайном значении (например, 64%).
  5. В интерфейсе нет скорости передачи (КБ/с, МБ/с), расчетного времени завершения (ETA), статуса таймаута сокета ("Ожидание пакета...").
  6. Пользователь не может отличить медленную передачу крупного файла от окончательно зависшего сокета.
* **Механизм защиты:**
  - Компонент `NetworkStatusCard` с четкими индикаторами:
    - Зеленый: Слушатель активен, IP:порт отображаются, mDNS готов.
    - Оранжевый: Ожидание подключения / P2P Relay.
    - Красный: Ошибка привязки порта / брандмауэр.
  - В карточке передачи: мгновенная скорость (расчет за 1 сек), индикатор активности сокета и таймер неактивности (Idle Watchdog: "Нет ответа 4с..."), а также кнопка «Повторить».

---

### Сценарий 9: Нарушение эвристик Нильсона #3 и #5 — Необратимое удаление без Undo и блокировка MenuBar
* **Нарушаемые эвристики:**
  - **Эвристика #3: User control and freedom (Свобода и контроль пользователя).**
  - **Эвристика #5: Error prevention (Предотвращение ошибок).**
* **Proof-of-Flaw (Анализ интерфейса):**
  1. В [`SettingsView.swift:L149-L157`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/SettingsView.swift#L149-L157) кнопка удаления сопряженного устройства выполнена в виде красной иконки корзины без защиты:
     ```swift
     Button(action: {
         deviceManager.removeDevice(id: device.id)
     }) {
         Image(systemName: "trash")
             .foregroundColor(.red)
     }
     ```
  2. Одиночный случайный клик мыши мгновенно и безвозвратно удаляет устройство из `UserDefaults`. Отсутствует диалог подтверждения (`confirmationDialog`) и функция отмены (`Undo` / Cmd+Z).
  3. Для восстановления связи пользователю приходится заново сканировать QR-код на мобильном устройстве.
  4. Показ модальных окон поверх MenuBar (`NSMenu tracking runloop`) блокирует системную строку состояния macOS, делая невозможным клик по другим иконкам MenuBar.
* **Механизм защиты:**
  - Реализация диалога подтверждения для всех деструктивных действий: «Удалить устройство «Pixel 8»? Связь будет разорвана».
  - Всплывающее уведомление (Toast) с кнопкой «Отменить (Undo)» в течение 5 секунд после удаления.
  - Вынос окна настроек в полноценное независимое окно `NSWindow` с корректным управлением фокусом.

---

### Сценарий 10: Переполнение памяти при передаче несжатых медиаданных и гонка дедупликации
* **Нарушение и соответствие NotebookLM:** Цитаты [1], [5], [6] о переполнении памяти потоковыми данными и дефектах дедупликации запросов.
* **Proof-of-Flaw (Сценарий воспроизведения):**
  1. В `NetworkService.swift:L148` установлен максимальный размер пакета: `50 * 1024 * 1024` (50 МБ).
  2. В `receivePayload` входящие чанки накапливаются в оперативной памяти:
     `var buffer = accumulated; buffer.append(chunk)`.
  3. При передаче скриншотов с высоким разрешением, буфера изображений или параллельной передаче нескольких файлов память процесса вырастает до сотен мегабайт, нарушая норматив циклических буферов `< 2 MB` (NotebookLM цитата [1]).
  4. Если пользователь на смартфоне нажимает «Отправить» дважды, запускаются две параллельные передачи одного и того же файла.
  5. В текущем `FileTransferManager` отсутствует дедупликация активных сессий. Обе передачи начинают писать параллельно, создавая файлы-дубликаты `file (1).ext`, а при отмене одного сокета второй зависает из-за конкуренции за имя (NotebookLM цитата [5, 6]).
* **Сигнал ошибки ОС:** `EXC_RESOURCE RESOURCE_TYPE_MEMORY` (Jetsam kill при системном дефиците памяти), деградация отзывчивости MenuBar.
* **Механизм защиты:**
  - Потоковая запись напрямую на диск фиксированными блоками по 64–256 КБ без промежуточного накопления полного буфера в RAM.
  - Дедупликация сессий передачи по связке `(senderDeviceId, filename, fileSize)`.
  - Жесткое ограничение памяти O(1) для сетевого конвейера.

---

## 4. Комплексный аудит текущего UI по 10 эвристикам Якоба Нильсона

| № | Эвристика Нильсона | Текущее состояние в AirPaste | Выявленные дефекты и риски | Требование к редизайну (Architect / UI) |
|---|---------------------|-----------------------------|----------------------------|------------------------------------------|
| 1 | **Видимость состояния системы** | Строка текста с `lineLimit(1)` в MenuBar. Прогресс без скорости и времени. | Пользователь не знает IP/порт, состояние mDNS, зависла ли загрузка или медленно идет. | Бейдж статуса сети (IP, порт, mDNS, Relay), скорость МБ/с, таймер таймаута, ETA. |
| 2 | **Соответствие реальному миру** | Отображение полного POSIX-пути `/Users/.../AirPaste`. | Длинные пути обрезаются в середине, нет контекста файловой системы macOS. | Кнопка «Показать в Finder», иконка стандартной папки macOS, понятные человеку размеры (МБ, ГБ). |
| 3 | **Свобода и контроль пользователя** | Необратимое удаление устройств по клику на корзину. Нет сброса настроек. | Случайный клик приводит к потере сопряжения. Нельзя вернуть настройки по умолчанию. | Кнопка «Сбросить настройки», подтверждение опасных действий, временный Toast «Отменить» (Undo). |
| 4 | **Единообразие и стандарты** | Устаревший `TabView` 450x380 пикселей, нетипичный для современных macOS приложений. | Нарушение Human Interface Guidelines (macOS Sequoia / Sonoma). | Переход на `NavigationSplitView` с боковой панелью, стиль Liquid Glass (`.ultraThinMaterial`). |
| 5 | **Предотвращение ошибок** | Текстовые поля без валидации длины и спецсимволов. Нет проверки прав на папку. | Пустое имя устройства ломает mDNS TXT; выбор папки без прав Sandbox сбрасывает запись. | Запрет ввода пустых имен, валидация Sandbox Bookmarks с индикатором доступности записи. |
| 6 | **Узнавание вместо вспоминания** | Карточки устройств содержат только системную иконку телефона и имя. | Пользователь не помнит, какое устройство подключено, когда была синхронизация. | Иконки платформ (Android / macOS), статус последнего подключения (Last Seen), алиасы. |
| 7 | **Гибкость и эффективность** | Отсутствуют горячие клавиши в окне настроек и быстрые действия. | Опытный пользователь вынужден совершать лишние клики для частых операций. | Горячие клавиши (Cmd+, Cmd+W, Cmd+Z), быстрый переход к папке загрузок, очистка кэша. |
| 8 | **Эстетичный и лаконичный дизайн** | Примитивные разделители `Divider()`, серый фон, неравномерные отступы. | Визуальный шум, отсутствие визуальной иерархии, несовременный внешний вид. | Стандарт `swiftui-modern-ui`: плавные градиенты, акцентные цвета, тонкие границы, отступы 16/24pt. |
| 9 | **Помощь в исправлении ошибок** | Сообщения об ошибках отображаются в виде «Ошибка: Network timed out». | Пользователь не понимает, что делать (проверить Wi-Fi, перезапустить роутер или открыть порт). | Информативные алерты с конкретными кнопками действий: «Проверить Wi-Fi», «Выбрать другую папку». |
| 10 | **Справка и документация** | Полное отсутствие раздела «О программе», номеров версий и ссылок на логи. | Невозможно узнать версию сборки, скопировать логи для отладки или прочесть инструкцию. | Вкладка «О программе» с версией, кнопкой «Экспорт логов для поддержки» и ссылкой на GitHub. |

---

## 5. Сводная таблица технических уязвимостей бэкенда

| № | Уязвимость / Сценарий | Сигнал / Исключение ОС | Затронутые файлы | Контрмера (Решение) |
|---|------------------------|------------------------|-------------------|---------------------|
| 1 | Дедлок `main.sync` в `isTransferCancelled` | `SIGKILL (0x8badf00d)`, `dispatch_sync_wait` | [`FileTransferManager.swift:L188`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift#L188) | Swift Concurrency `actor`, асинхронный пайплайн без `.sync` |
| 2 | Утечка дескрипторов файлов и сокетов | `EMFILE (errno 24)` "Too many open files" | [`FileTransferManager.swift:L64`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift#L64), [`ActiveTransfersView.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/ActiveTransfersView.swift) | Реестр сессий `[UUID: TransferSession]`, атомарный `.cancel()` |
| 3 | Засорение диска битыми файлами | `ENOSPC (errno 28)`, QuickLook crash | [`FileTransferManager.swift:L63`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift#L63) | Двухфазный коммит: запись в `.~file.tmp`, откат при ошибке |
| 4 | Потеря прав App Sandbox Bookmark | `EACCES (errno 13)`, `Cocoa error 257` | [`BookmarkManager.swift:L37`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/BookmarkManager.swift#L37), [`SettingsView.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/SettingsView.swift) | Проверка `isStale`, fallback на папку контейнера по умолчанию |
| 5 | Гонка потоков 100% прогресса и EOF | `EXC_BAD_INSTRUCTION`, out of bounds | [`FileTransferManager.swift:L121-L130`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift#L121-L130) | Конечный автомат состояний `TransferState`, задержка завершения 0.5с |
| 6 | Случайный сброс симметричного ключа | `CryptoKitError.authenticationFailure` | [`SecurityManager.swift:L114`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/SecurityManager.swift#L114), [`SettingsView.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/SettingsView.swift) | Изоляция мутаций ключа, диалог подтверждения, `ViewModel`-барьер |
| 7 | Шторм рестартов `NWListener` | `EADDRINUSE (errno 48)`, mDNS conflict | [`NetworkService.swift:L270`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/NetworkService.swift#L270), [`SettingsView.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/SettingsView.swift) | Debounce 600мс ввода, динамическое обновление TXT без рестарта сокета |
| 8 | Нильсон #1, #9: Скрытые сетевые сбои | Зависание пользователей, force-quit | [`StatusMenuItemView.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/AirPasteApp.swift#L529), [`ActiveTransfersView.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/ActiveTransfersView.swift) | Карточка `NetworkStatusCard`, скорость МБ/с, Idle Watchdog таймер |
| 9 | Нильсон #3, #5: Удаление без Undo | Случайная потеря сопряжения | [`SettingsView.swift:L150`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/SettingsView.swift#L150), [`DeviceManager.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/DeviceManager.swift) | `confirmationDialog`, временный снекбар с кнопкой Undo на 5 сек |
| 10 | Переполнение RAM и гонка дедупликации | `EXC_RESOURCE (MEMORY)`, Jetsam kill | [`NetworkService.swift:L195`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/NetworkService.swift#L195), [`FileTransferManager.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift) | Потоковая запись чанками 64КБ (O(1) RAM), дедупликация сессий |

---

## 6. Жесткие директивы для следующих этапов мозгового штурма

1. **Директивы Архитектору (Этап 4):**
   - **Строгая слоистая изоляция:** Ни одно представление SwiftUI не имеет права вызывать методы `SecurityManager.shared.generatePairingCode()`, `networkService.restart()` или `BookmarkManager.shared.saveBookmark()`. Все взаимодействия обязаны проходить через реактивную `SettingsViewModelProtocol`.
   - **Протокол передачи данных:** Описать `FileTransferServiceProtocol` с явным владением сессиями `TransferSession`, поддержкой отмены `cancelSession(id:)` с немедленным закрытием `NWConnection` и очисткой диска.
   - **Архитектура UI по HIG:** Спроектировать настройки на базе `NavigationSplitView` с 4 секциями: «Основные», «Сеть и сопряжение», «История», «О программе» с поддержкой Liquid Glass по спецификации `swiftui-modern-ui`.

2. **Директивы Разработчику (Этап 5):**
   - Немедленно ликвидировать вызов `DispatchQueue.main.sync` в `FileTransferManager.swift`.
   - Добавить сторожевой таймер неактивности (Idle Watchdog) на 10 секунд: если за 10 секунд не получено ни одного чанка, сессия закрывается с явным кодом ошибки `TransferError.timeout`.
   - Обеспечить запись входящих данных во временный файл `.~filename.tmp` с атомарным переименованием (`atomic rename`) только после успешной проверки 100% полученных данных.

---

## Self-Reflection Log: что конкретизировано

- **Устранены абстрактные формулировки:** Каждое утверждение подкреплено прямыми ссылками на исходный код с указанием строк (`FileTransferManager.swift:L188`, `NetworkService.swift:L97`, `SettingsView.swift:L150`).
- **Интегрированы точные системные сигналы и коды возврата ОС:** Добавлены `0x8badf00d` (Watchdog Termination), `EMFILE` (POSIX 24), `ENOSPC` (POSIX 28), `EADDRINUSE` (POSIX 48), `EACCES` (POSIX 13), `Cocoa error 257`, `CryptoKitError.authenticationFailure`, `kDNSServiceErr_NameConflict (-65548)`.
- **Интегрированы фактологические выдержки NotebookLM:** Цитаты [1], [4], [5], [6], [7], [8] увязаны с конкретными участками кода AirPaste (проблема зависания ожидающих сокетов при отмене, переполнение памяти без кольцевых буферов O(1), блокировка главного потока).
- **Развернут детальный аудит по 10 эвристикам Нильсона:** Составлена подробная матрица «Эвристика — Текущий дефект — Требование к редизайну», закрывающая проблемы отсутствия обратной связи, деструктивных действий без подтверждения и нарушения стандартов macOS HIG.
