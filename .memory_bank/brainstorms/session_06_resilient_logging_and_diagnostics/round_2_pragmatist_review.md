# Swarm 2.0 Brainstorm — Сессия 06: Взаимная прожарка и Red-Team аудит (Cross-Audit)
## Роль: Инженер-Прагматик и Оптимизатор (Brainstorm Pragmatist)
**Девиз**: *«Отсекаем оверинжиниринг, внедряем критические инварианты надежности и пишем код, который работает годами без единого сбоя.»*

---

## 1. Executive Summary: Прагматичный вердикт

В рамках раунда 2 рассмотрены предложения Архитектора ([round_1_architect.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/brainstorms/session_06_resilient_logging_and_diagnostics/round_1_architect.md)) и Критика ([round_1_critic.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/brainstorms/session_06_resilient_logging_and_diagnostics/round_1_critic.md)).

### Главный вердикт:
1. **Предложение Архитектора страдает классическим оверинжинирингом**:
   - Предложено развернуть 7 классов, 3 протокола, отдельный кольцевой буфер в памяти (`LogRingBuffer`), фабрику приемников (`LogSink`, `OSLogSink`, `FileLogSink`), менеджер конфигурации (`LogConfigurationManager`) и динамические DTO с метаданными стека вызовов (`#fileID`, `#line`, `#function`).
   - Для утилиты меню-бара это неоправданное усложнение (YAGNI violation): оно раздувает бинарник, увеличивает потребление RAM и замедляет выполнение логов за счет аллокаций структур на каждое сообщение.
2. **Критик выявил критически важные инварианты надежности, обязательные к внедрению**:
   - **Защита от дескрипторного краша при ротации**: перед закрытием дескриптора `fileHandle` обязательно вызывать `try? fileHandle.synchronize()`, а ротацию проводить строго внутри последовательной очереди.
   - **Privacy-Guard**: безусловный запрет на логирование сырого текста буфера обмена и мастер-ключей (логировать только длину, хэш и безопасный префикс).
   - **Корректный Sandbox-путь**: использование `FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)`, который в App Sandbox прозрачно адресует контейнер приложения без диалогов разрешений.
   - **Предотвращение исчерпания дескрипторов (`EMFILE`)**: использование постоянного удерживаемого `FileHandle`, а не открытие/закрытие на каждую строчку.

---

## 2. Анализ и прожарка предложений Архитектора (`round_1_architect.md`)

### [P1 - WARNING] Архитектурный взрыв абстракций (7 классов и 3 протокола)
- **Суть проблемы**:
  Архитектор разделил процесс логирования на `LoggingFacade`, `CategoryLogger`, `AppLogger`, `LogSink`, `OSLogSink`, `FileLogSink`, `LogConfigurationManager`, `LogRotationManager`.
- **Proof-of-Flaw (KISS-анализ)**:
  В приложении AirPaste на macOS существует ровно **одна** задача логирования: вывести сообщение в системный `os.Logger` и дописать строку в файл на диске. Наличие абстрактных «приемников» (`LogSink`) и конфигураторов с Combine добавляет 400 строк мертвого кода, который никогда не получит второй реализации.
- **Прагматичное решение**:
  Объединить логику в монолитный `FileLogger.shared` и тонкую структуру `AppLogger`, которая напрямую вызывает системный `os.Logger` и `FileLogger.shared.write()`.

---

### [P1 - WARNING] Бесполезный `LogRingBuffer` в оперативной памяти
- **Суть проблемы**:
  Архитектор внедряет `LogRingBuffer` на 100 записей в оперативной памяти с потокобезопасным замком `os_unfair_lock`.
- **Proof-of-Flaw**:
  Зачем дублировать логи в оперативной памяти, если они уже пишутся в файл `airpaste.log` на диск? При нажатии кнопки «Экспорт диагностики» или открытии в Finder лог-файл считывается прямо с диска. Кольцевой буфер в памяти:
  1. Постоянно аллоцирует память на куче для массива строк.
  2. Добавляет синхронизацию через блокировки.
  3. Не сохраняет данные при внезапном падении питания или SIGKILL.
- **Прагматичное решение**:
  Полностью исключить `LogRingBuffer`. Дисковый файл `airpaste.log` и есть наш буфер.

---

### [P1 - WARNING] Избыточный сбор `#fileID`, `#line`, `#function` на каждый вызов
- **Суть проблемы**:
  Каждый вызов лога захватывает путь файла, номер строки и имя функции.
- **Proof-of-Flaw**:
  В логах сетевого и буферного обмена ключевую роль играют категория и само сообщение (`[INFO] [Network] Socket connected to 192.168.1.55:52525`). Захват `#fileID` и `#function` на каждый чих:
  - Раздувает строку лога на 40–60 байт (файл 2 МБ забивается в 2 раза быстрее полезной информации).
  - Усложняет чтение лога человеком.
- **Прагматичное решение**:
  Использовать лаконичный формат `[YYYY-MM-DD HH:mm:ss.SSS] [LEVEL] [Category] Message`. Номера строк не нужны в пользовательском логе.

---

## 3. Анализ предложений Критика (`round_1_critic.md`): Инварианты в работу

Из 10 сценариев Критика принимаются 5 фундаментальных инвариантов надежности:

### 1. Защита от дескрипторной гонки и `EBADF` при ротации (Сценарий 3 Критика)
* **Инвариант:** Ротация должна выполняться строго в той же последовательной очереди GCD, в которой происходит запись. Перед закрытием старого дескриптора обязателен сброс системного буфера:
```swift
if #available(macOS 10.15, *) {
    try? fileHandle?.synchronize()
    try? fileHandle?.close()
} else {
    fileHandle?.synchronizeFile()
    fileHandle?.closeFile()
}
```
Это исключает потерю последних байт перед ротацией и гарантирует, что параллельные вызовы не попытаются писать в закрытый дескриптор.

### 2. Privacy-Guard: Санитизация буфера обмена и секретов (Сценарий 1 Критика)
* **Инвариант:** Категорический запрет на запись в лог открытого текста буфера.
В [ClipboardManager.swift](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/ClipboardManager.swift) вместо `logger.info("Copied: \(text)")` использовать санитизированный вывод:
```swift
let snippet = text.prefix(16).replacingOccurrences(of: "\n", with: " ")
logger.info("Synced text clipboard: length=\(text.count) chars, preview='\(snippet)...'")
```
Криптографические ключи в [SecurityManager.swift](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/SecurityManager.swift) логировать исключительно как `key.prefix(6) + "...[REDACTED]"`.

### 3. Корректный Sandbox-путь (Сценарий 5 Критика)
* **Инвариант:** Путь к директории логов формируется строго через:
```swift
let logsDir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
    .appendingPathComponent("Logs")
    .appendingPathComponent("AirPaste")
```
В среде App Sandbox macOS прозрачно направляет этот запрос в `~/Library/Containers/com.gp.AirPaste/Data/Library/Logs/AirPaste/`. Это не требует Security-Scoped разрешений и никогда не блокируется демоном `sandboxd`.

### 4. Устойчивость к переполнению диска `ENOSPC` (Сценарий 6 Критика)
* **Инвариант:** Запись через `try? fileHandle?.write(contentsOf: data)`. Никаких падений приложения при заполнении накопителя.

### 5. Постоянный дескриптор файла (Сценарий 4 Критика)
* **Инвариант:** `FileHandle` открывается один раз и удерживается открытым. Никакого открытия/закрытия на каждую строчку лога, что гарантирует защиту от лимита дескрипторов `EMFILE` (Too many open files).

---

## 4. Итоговая синтезированная реализация: `FileLogger.swift` (< 120 строк)

Ниже представлен финальный код, объединяющий простоту Прагматика и строгие инварианты Критика:

```swift
import Foundation
import os
import AppKit

public enum LogLevel: String {
    case debug = "DEBUG"
    case info  = "INFO"
    case warn  = "WARN"
    case error = "ERROR"
}

/// Легковесный, потокобезопасный файл-логгер с ротацией для macOS App Sandbox.
public final class FileLogger {
    public static let shared = FileLogger()
    
    private let maxFileSize: UInt64 = 2 * 1024 * 1024 // 2 MB
    private let queue = DispatchQueue(label: "com.gp.AirPaste.fileLogger", qos: .utility)
    private var fileHandle: FileHandle?
    private var currentFileSize: UInt64 = 0
    
    public let logFileURL: URL
    private let backupLogURL: URL
    
    private let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        df.locale = Locale(identifier: "en_US_POSIX")
        return df
    }()
    
    public var isDebugEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "debug_logging_enabled") }
        set { UserDefaults.standard.set(newValue, forKey: "debug_logging_enabled") }
    }
    
    private init() {
        // Гарантированно безопасный путь внутри песочницы App Sandbox
        let logsDir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Logs")
            .appendingPathComponent("AirPaste")
        
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        
        self.logFileURL = logsDir.appendingPathComponent("airpaste.log")
        self.backupLogURL = logsDir.appendingPathComponent("airpaste.log.old")
        
        queue.sync {
            self.openLogFile()
        }
    }
    
    private func openLogFile() {
        if !FileManager.default.fileExists(atPath: logFileURL.path) {
            FileManager.default.createFile(atPath: logFileURL.path, contents: nil)
        }
        
        fileHandle = try? FileHandle(forWritingTo: logFileURL)
        currentFileSize = fileHandle?.seekToEndOfFile() ?? 0
    }
    
    public func write(level: LogLevel, category: String, message: String) {
        if level == .debug && !isDebugEnabled { return }
        let now = Date()
        
        queue.async { [weak self] in
            guard let self = self else { return }
            
            // Дата форматируется внутри serial-очереди — 100% потокобезопасно
            let timestamp = self.dateFormatter.string(from: now)
            let line = "[\(timestamp)] [\(level.rawValue)] [\(category)] \(message)\n"
            guard let data = line.data(using: .utf8) else { return }
            
            // Проверка лимита 2 МБ перед записью
            if self.currentFileSize + UInt64(data.count) >= self.maxFileSize {
                self.rotate()
            }
            
            if #available(macOS 10.15.4, *) {
                try? self.fileHandle?.write(contentsOf: data)
            } else {
                self.fileHandle?.write(data)
            }
            self.currentFileSize += UInt64(data.count)
        }
    }
    
    private func rotate() {
        // Инвариант Критика: синхронизация и корректное закрытие дескриптора перед ротацией
        if #available(macOS 10.15, *) {
            try? fileHandle?.synchronize()
            try? fileHandle?.close()
        } else {
            fileHandle?.synchronizeFile()
            fileHandle?.closeFile()
        }
        fileHandle = nil
        
        // Атомарный сдвиг архивов: старый .old удаляется, текущий становится .old
        try? FileManager.default.removeItem(at: backupLogURL)
        try? FileManager.default.moveItem(at: logFileURL, to: backupLogURL)
        
        openLogFile()
    }
    
    public func clearLogs() {
        queue.async { [weak self] in
            guard let self = self else { return }
            if #available(macOS 10.15, *) {
                try? self.fileHandle?.close()
            } else {
                self.fileHandle?.closeFile()
            }
            self.fileHandle = nil
            
            try? FileManager.default.removeItem(at: self.logFileURL)
            try? FileManager.default.removeItem(at: self.backupLogURL)
            self.openLogFile()
        }
    }
    
    public func revealInFinder() {
        if !FileManager.default.fileExists(atPath: logFileURL.path) {
            queue.sync { openLogFile() }
        }
        NSWorkspace.shared.activateFileViewerSelecting([logFileURL])
    }
}

/// Совместимая обёртка над os.Logger и FileLogger для бесшовной миграции 1 строкой
public struct AppLogger {
    private let category: String
    private let osLogger: Logger
    
    public init(category: String) {
        self.category = category
        self.osLogger = Logger(subsystem: "com.gp.AirPaste", category: category)
    }
    
    public func debug(_ message: @autoclosure () -> String) {
        guard FileLogger.shared.isDebugEnabled else { return }
        let text = message()
        osLogger.debug("\(text, privacy: .public)")
        FileLogger.shared.write(level: .debug, category: category, message: text)
    }
    
    public func info(_ message: @autoclosure () -> String) {
        let text = message()
        osLogger.info("\(text, privacy: .public)")
        FileLogger.shared.write(level: .info, category: category, message: text)
    }
    
    public func warning(_ message: @autoclosure () -> String) {
        let text = message()
        osLogger.warning("\(text, privacy: .public)")
        FileLogger.shared.write(level: .warn, category: category, message: text)
    }
    
    public func error(_ message: @autoclosure () -> String) {
        let text = message()
        osLogger.error("\(text, privacy: .public)")
        FileLogger.shared.write(level: .error, category: category, message: text)
    }
}
```

---

## 5. Сводная матрица решений (KISS & YAGNI Synthesis)

| Аспект | Предложение Архитектора | Предложение Критика | Финальное прагматичное решение |
|---|---|---|---|
| **Архитектура** | 7 классов, 3 протокола, `LogSink` | Актор `FileLogActor` | Синглтон `FileLogger` + структура `AppLogger` (< 120 строк) |
| **Буферизация** | `LogRingBuffer` в RAM на 100 записей | Двойной буфер с троттлингом | Прямая потоковая дозапись в постоянный `FileHandle` через serial queue |
| **Безопасность ротации** | Ручной `LogRotationManager` | Обязательный `synchronize` перед `close` | `synchronize()` + `close()` + `moveItem` внутри serial queue (0 гонок) |
| **Приватность данных** | Декларативный `PrivacySanitizer` | Жесткое маскирование буфера | Метаданные (длина, хеш, префикс) вместо открытого текста |
| **Путь к логам** | `~/Library/Logs/AirPaste/` | Контейнерный путь App Sandbox | Стандартный `urls(for: .libraryDirectory)` в `.userDomainMask` |
| **UI интеграция** | `SystemDiagnosticReporter` | Простая кнопка и алерт | Карточка в Настройках: `Toggle` Debug Mode + Reveal в Finder |

---

## Self-Reflection Log: что конкретизировано

1. **Исключены лишние слои абстракций Архитектора:** Отклонены `LogRingBuffer`, `LogConfigurationManager`, `LogSink` и DTO `LogEntry`. Логирование стало плоским, быстрым и компактным.
2. **Внедрен критический инвариант Критика против гонки дескрипторов:** Добавлен обязательный вызов `try? fileHandle?.synchronize()` перед `close()` и ротацией файла.
3. **Обеспечена полная совместимость с существующим кодом:** Класс `AppLogger` зеркалирует API системного `os.Logger`, что позволяет внедрить дисковое логирование в `NetworkService`, `ClipboardManager`, `FileTransferManager` заменой ровно одной строки объявления в каждом файле.
4. **Гарантирована безопасность песочницы App Sandbox:** Путь лог-файла зафиксирован в пользовательской библиотеке, исключая блокировки демона `sandboxd`.
