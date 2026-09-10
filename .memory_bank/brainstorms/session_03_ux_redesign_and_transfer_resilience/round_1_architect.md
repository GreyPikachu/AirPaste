# Архитектурная концепция Swarm 2.0 (Сессия 03) — Round 1: Architect

**Роль:** Brainstorm Architect & System Strategist  
**Дата:** 10 сентября 2026  
**Тема:** Устранение бага зависшей загрузки в `FileTransferManager.swift`, редизайн окна настроек `SettingsView.swift` по 10 эвристикам Нильсона и стандарту Liquid Glass (`swiftui-modern-ui`), строгое разделение UI и бэкенда (MVVM + Protocol Isolation).

---

## 1. NotebookLM Fact-Check & Citations

В рамках сессии проведен фактчекинг через базу знаний исследовательского индекса NotebookLM (`notebook_id: 490913a1-7b80-4751-b92d-48920838537f`):

1. **Bridging Coroutine/Task Cancellation to Native OS Signals:**
   > *"When wrapping blocking or OS-level operations... attach an explicit cancellation listener to trigger underlying OS cancellation signals... ensuring that canceling an async task immediately halts background disk and CPU processing."* — Источник: *Android Offline STT Architecture & Constraints Reference (ForAgents)* [1, 5].  
   *Применение в AirPaste:* Вызов `cancelTransfer(id:)` не должен быть пассивной установкой булевого флага в ожидании следующего чанка. Он обязан синхронно инициировать нативный сигнал прерывания сокета `NWConnection.cancel()`, закрывать файловый дескриптор `FileHandle.close()` и очищать временные файлы со staging-области.

2. **Protocol-Level Cancellation Tokens & RequestContext:**
   > *"In client-server or RPC streaming architectures... issue explicit request contexts (`RequestContext`) containing unique request IDs. Clients can dispatch explicit cancellation frames (`cancelRequest(requestID, reason:)`) or signal cancellation handlers (`AbortSignal`) to abort long-running tasks gracefully."* — Источник: *Model Context Protocol Specification & Cancellation Overloads* [5, 6].  
   *Применение в AirPaste:* Каждая входящая передача файла инкапсулируется в выделенную сессию `TransferSession` с уникальным ключом `UUID`, регистрируемую в потокобезопасной таблице сессий `activeSessions: [UUID: TransferSession]`.

3. **Bounded Concurrency & O(1) Memory Footprint:**
   > *"Unbounded async processing during rapid events... can saturate CPU cores and exhaust memory. Restrict concurrent executions using limited dispatchers... small circular ring buffers (<2MB)... to maintain smooth performance."* — Источники: *Coil 3.4.0 Async Pipelines* [2, 3], *Silero Streaming Engine* [7, 8].  
   *Применение в AirPaste:* Чтение сетевых чанков строго ограничено диапазоном 64 КБ – 1 МБ. Троттлинг обновлений UI (150 мс через Combine) предотвращает шторм рендеринга SwiftUI и деградацию главного потока при передаче файлов по локальному гигабитному Wi-Fi.

4. **Strict Schema Contracts & Isolation Enforcement:**
   > *"Enforce explicit isolation boundaries between components... Tagging message origins and requiring explicit authorization prevents state poisoning... Force intermediate outputs through structured schemas rather than unstructured free-form text."* — Источник: *Multi-Agent Debate & ATTESTMCP Security Architecture* [11, 13, 14].  
   *Применение в AirPaste:* Полный запрет на прямой вызов сетевых сокетов (`NWConnection`), шифрования (`CryptoKit`) и дисковых операций из представлений SwiftUI. Слои связываются через протоколы (`SettingsViewModelProtocol`, `FileTransferManaging`) и иммутабельные DTO (`TransferSnapshot`, `PairedDeviceDTO`).

---

## 2. Архитектурный анализ корневых причин текущих дефектов

### Дефект А: Зависшие загрузки и неработающая отмена (`FileTransferManager.swift`)
1. **Отсутствие ссылки на сокет и дескриптор:** В текущей реализации `FileTransferManager` сокет `NWConnection` и дескриптор `FileHandle` передаются исключительно как параметры рекурсивной функции `receiveChunk(...)`. При нажатии пользователем кнопки отмены в `ActiveTransfersView` вызывается `cancelTransfer(id: UUID)`, который находит элемент в массиве `@Published var activeTransfers` и выставляет `transfer.isCancelled = true`.
2. **Вечное ожидание сокета при обрыве связи:** Проверка `isTransferCancelled` происходит только внутри коллбека `handleReceivedData(...)`. Если удаленное устройство отключилось, ушло в сон или сокет вошел в состояние полузакрытия (half-open TCP), `connection.receive(...)` **никогда не завершится**. Коллбек не вызывается, флаг не считывается, сокет продолжает удерживать сетевой порт, дескриптор файла остается открытым, а прогресс-бар навсегда замирает в интерфейсе.
3. **Отсутствие Watchdog-таймера (Idle Timeout):** В системе нет монитора неактивности. Если поток чанков прерывается без явного TCP RST/FIN, передача остается активной бессрочно.
4. **Засорение накопителя мусорными файлами:** Файл создается сразу по постоянному пути `destinationURL`. При отмене или сбое недокачанный поврежденный файл остается в папке пользователя.

### Дефект Б: Устаревший и перегруженный UI настроек (`SettingsView.swift`)
1. **Нарушение 10 эвристик Нильсона:**
   - *Heuristic 1 (Visibility of system status):* Пользователь не видит реального сетевого статуса (IP, порт, mDNS имя, состояние Cloud Relay/WebRTC).
   - *Heuristic 3 (User control and freedom):* Нет кнопки сброса настроек по умолчанию, нет возможности отменить очистку истории.
   - *Heuristic 5 (Error prevention):* Имя устройства не валидируется; смена папки сохранения не проверяет права на запись (Sandbox Bookmarks).
   - *Heuristic 6 (Recognition rather than recall):* Список устройств отображает только примитивный текстовый список с иконкой `candybarphone`, без информации о времени последней активности и типе ОС.
   - *Heuristic 8 (Aesthetic & minimalist):* Примитивный `TabView` фиксированного размера 450x380 px без визуальной иерархии, без современного оформления Liquid Glass (.ultraThinMaterial), с нарушением гайдлайнов macOS 14/15 Sonoma & Sequoia.
2. **Прямое связывание UI с синглтонами бэкенда:** `SettingsView` напрямую мутирует `@AppStorage`, вызывает синглтоны `BookmarkManager.shared`, `HistoryManager.shared`, `DeviceManager.shared`, нарушая принцип инверсии зависимостей (Dependency Inversion).

---

## 3. Десять глубоких архитектурных решений

### Решение 1: Потокобезопасный реестр сессий (`TransferSessionRegistry`) и мгновенный Cancel
*Концепт:* Инкапсуляция каждой активной передачи в атомарный объект `TransferSession` с хранением ссылок на `NWConnection`, `FileHandle`, временный URL и watchdog-таймер в потокобезопасном реестре с изоляцией через `DispatchQueue` (serial session queue).

```swift
import Foundation
import Network
import Combine

/// Состояние жизненного цикла передачи
enum TransferState: Equatable {
    case preparing
    case inProgress(progress: Double, bytesPerSecond: Double, etaSeconds: TimeInterval?)
    case completed(destinationURL: URL)
    case failed(reason: TransferFailureReason)
    case cancelled
}

enum TransferFailureReason: Equatable {
    case networkError(String)
    case idleTimeout
    case diskWriteFailed
    case fileCorrupted
}

/// Атомарная сессия активной передачи
final class TransferSession {
    let id: UUID
    let filename: String
    let expectedSize: Int64
    let temporaryURL: URL
    let destinationURL: URL
    let connection: NWConnection
    var fileHandle: FileHandle?
    var receivedSize: Int64 = 0
    var lastChunkTimestamp: Date = Date()
    var watchdogTimer: DispatchSourceTimer?
    var state: TransferState = .preparing
    
    // Метрики пропускной способности
    var bytesSinceLastSpeedCalc: Int64 = 0
    var lastSpeedCalcTimestamp: Date = Date()
    var currentBytesPerSecond: Double = 0
    
    init(
        id: UUID = UUID(),
        filename: String,
        expectedSize: Int64,
        temporaryURL: URL,
        destinationURL: URL,
        connection: NWConnection
    ) {
        self.id = id
        self.filename = filename
        self.expectedSize = expectedSize
        self.temporaryURL = temporaryURL
        self.destinationURL = destinationURL
        self.connection = connection
    }
}
```

*Механизм мгновенной отмены (`Immediate Hard Cancel`):*
При вызове `cancelTransfer(id:)`:
1. Сессия извлекается из `activeSessions` по ключу `UUID`.
2. Синхронно останавливается `watchdogTimer?.cancel()`.
3. Немедленно вызывается `connection.cancel()`.
4. Закрывается файловый дескриптор `fileHandle?.closeFile()`.
5. Немедленно удаляется временный файл со staging-директории: `try? FileManager.default.removeItem(at: temporaryURL)`.
6. Состояние переводится в `.cancelled`, уведомляя UI через `TransferSnapshot`.

---

### Решение 2: Watchdog-таймер неактивности (Idle Timeout)
*Концепт:* Защита от «мертвых» полуоткрытых TCP-соединений. Если между входящими чанками данных проходит более `idleTimeoutSeconds` (по умолчанию 12.0 с), передача автоматически прерывается.

```swift
final class TransferWatchdog {
    private let queue: DispatchQueue
    private let timeoutInterval: TimeInterval
    
    init(queue: DispatchQueue, timeoutInterval: TimeInterval = 12.0) {
        self.queue = queue
        self.timeoutInterval = timeoutInterval
    }
    
    func createTimer(for transferId: UUID, onTimeout: @escaping (UUID) -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + timeoutInterval, repeating: .never)
        timer.setEventHandler { [weak timer] in
            timer?.cancel()
            onTimeout(transferId)
        }
        timer.resume()
        return timer
    }
    
    func reset(timer: inout DispatchSourceTimer?, for transferId: UUID, onTimeout: @escaping (UUID) -> Void) {
        timer?.cancel()
        timer = createTimer(for: transferId, onTimeout: onTimeout)
    }
}
```
*Интеграция с сессией:*
При получении каждого валидного фрагмента данных вызывается `watchdog.reset(...)`. Если таймер срабатывает, сессия переводится в `TransferFailureReason.idleTimeout`, вызывается аварийная очистка и пользователь получает системное уведомление: *«Передача файла [имя] прервана из-за отсутствия ответа устройства»*.

---

### Решение 3: Двухфазный коммит файлов (Two-Phase Commit Staging & Cleanup Rollback)
*Концепт:* Исключение появления частично скачанных, испорченных файлов в пользовательской директории. Запись производится в изолированный staging-файл с расширением `.airpaste_staging`.

1. **Фаза 1 (Staging):**  
   Файл создается с префиксом `.` и суффиксом временного ID:  
   `let tempFilename = ".\(filename).\(transferId.uuidString.prefix(6)).airpaste_staging"`  
   `let temporaryURL = saveDirectory.appendingPathComponent(tempFilename)`
2. **Фаза 2 (Commit):**  
   После успешного получения 100% байт (`receivedSize >= expectedSize`), дескриптор `FileHandle` корректно закрывается и вызывается атомарное перемещение:
   ```swift
   func commitStagingFile(session: TransferSession) throws -> URL {
       try session.fileHandle?.close()
       session.fileHandle = nil
       
       let finalURL = resolveUniqueDestinationURL(baseDirectory: session.destinationURL.deletingLastPathComponent(), preferredFilename: session.filename)
       try FileManager.default.moveItem(at: session.temporaryURL, to: finalURL)
       return finalURL
   }
   ```
3. **Фаза Rollback (Откат при ошибке или отмене):**  
   При любом прерывании (`cancel`, `timeout`, ошибка записи, сбой сокета):
   ```swift
   func rollbackStagingFile(session: TransferSession) {
       try? session.fileHandle?.close()
       session.fileHandle = nil
       if FileManager.default.fileExists(atPath: session.temporaryURL.path) {
           try? FileManager.default.removeItem(at: session.temporaryURL)
       }
   }
   ```

---

### Решение 4: Иммутабельный DTO-контракт состояния (`TransferSnapshot`)
*Концепт:* UI-слой никогда не должен взаимодействовать с классом `TransferSession`, `NWConnection` или `FileHandle`. UI получает исключительно легковесные, потокобезопасные структуры `TransferSnapshot`.

```swift
struct TransferSnapshot: Identifiable, Equatable {
    let id: UUID
    let filename: String
    let expectedSize: Int64
    let receivedSize: Int64
    let progress: Double
    let speedFormatted: String
    let etaFormatted: String
    let state: TransferState
    
    var isTerminal: Bool {
        switch state {
        case .completed, .failed, .cancelled:
            return true
        default:
            return false
        }
    }
}
```

---

### Решение 5: Строгое протокольное разделение UI и Core (Dependency Inversion)
*Концепт:* `ActiveTransfersView` и `SettingsView` зависят исключительно от протоколов, что позволяет осуществлять 100% покрытие unit-тестами через Mock-реализации и исключает прямую привязку к синглтонам.

```swift
/// Протокол управления передачей файлов для слоя View
protocol FileTransferManaging: AnyObject {
    var activeTransfersPublisher: AnyPublisher<[TransferSnapshot], Never> { get }
    var currentTransfers: [TransferSnapshot] { get }
    
    func cancelTransfer(id: UUID)
    func retryTransfer(id: UUID)
}

/// Протокол настроек для слоя View
protocol SettingsViewModelProtocol: ObservableObject {
    // Вкладки
    var selectedTab: SettingsTab { get set }
    
    // Общие настройки
    var deviceName: String { get set }
    var allowHistory: Bool { get set }
    var saveDirectoryPath: String { get }
    var isDirectoryWritable: Bool { get }
    
    // Сетевой статус и диагностика
    var networkStatus: NetworkHealthStatus { get }
    var localIPAddress: String { get }
    var currentPort: UInt16? { get }
    var isP2PConnected: Bool { get }
    
    // Устройства
    var pairedDevices: [PairedDeviceDTO] { get }
    
    // История
    var historyLimit: Int { get set }
    var historyCount: Int { get }
    
    // Команды
    func selectSaveDirectory()
    func openSaveDirectoryInFinder()
    func updateDeviceAlias(id: UUID, newAlias: String)
    func removeDevice(id: UUID)
    func clearHistory()
    func resetToDefaults()
    func restartNetworkService()
}

enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "settings_tab_general"
    case network = "settings_tab_network"
    case devices = "settings_tab_devices"
    case history = "settings_tab_history"
    case about = "settings_tab_about"
    
    var id: String { rawValue }
    
    var iconName: String {
        switch self {
        case .general: return "gearshape"
        case .network: return "network"
        case .devices: return "macbook.and.iphone"
        case .history: return "clock.arrow.circlepath"
        case .about: return "info.circle"
        }
    }
}

enum NetworkHealthStatus: Equatable {
    case active(ip: String, port: UInt16)
    case waiting
    case degraded(reason: String)
    case offline
}

struct PairedDeviceDTO: Identifiable, Equatable {
    let id: UUID
    let originalName: String
    var alias: String
    let platform: DevicePlatform
    let lastActiveDate: Date?
}

enum DevicePlatform: String, Equatable {
    case android = "Android"
    case mac = "macOS"
    case unknown = "Устройство"
    
    var iconName: String {
        switch self {
        case .android: return "candybarphone"
        case .mac: return "laptopcomputer"
        case .unknown: return "display"
        }
    }
}
```

---

### Решение 6: Изоляция бэкенда и криптографии (Layer Architecture Boundary)
*Концепт:* Ни один сокет (`NWConnection`, `NWListener`), ни один криптографический ключ (`SymmetricKey`), ни один метод шифрования/дешифрования (`AES.GCM`) не импортируется и не вызывается из UI-файлов (`*View.swift`).

```
┌────────────────────────────────────────────────────────┐
│                      UI LAYER                          │
│  SettingsView, ActiveTransfersView, HistoryWindowView  │
│          (SwiftUI + Combine, Liquid Glass)             │
└──────────────────────────┬─────────────────────────────┘
                           │ Bound via Protocols & DTOs
                           ▼
┌────────────────────────────────────────────────────────┐
│                   VIEWMODEL LAYER                      │
│     SettingsViewModel, ActiveTransfersViewModel        │
│          (ObservableObject, State, Validation)         │
└──────────────────────────┬─────────────────────────────┘
                           │ Service Inversion
                           ▼
┌────────────────────────────────────────────────────────┐
│                   CORE ENGINE LAYER                    │
│   FileTransferManager   │   NetworkService             │
│   SecurityManager       │   DeviceManager              │
│   BookmarkManager       │   HistoryManager             │
│   (NWListener, FileIO)  │   (CryptoKit, AES-GCM-256)   │
└────────────────────────────────────────────────────────┘
```

- Любое изменение в настройках UI проходит через методы валидации в `SettingsViewModel`.
- `SettingsViewModel` обновляет постоянное хранилище и при необходимости шлет слабую нотификацию в `NetworkService` (например, `NotificationCenter.default.post(name: .deviceSettingsDidChange, ...)`), предотвращая циклические зависимости.

---

### Решение 7: Архитектура современного окна настроек (`NavigationSplitView`)
*Концепт:* Замена устаревшего модального `TabView` на нативную двухколоночную модель `NavigationSplitView` в стиле macOS 14/15 (Sonoma & Sequoia System Settings).

```swift
struct ModernSettingsView<ViewModel: SettingsViewModelProtocol>: View {
    @StateObject var viewModel: ViewModel
    
    var body: some View {
        NavigationSplitView {
            // Левая колонка — боковое меню (Sidebar)
            List(SettingsTab.allCases, selection: $viewModel.selectedTab) { tab in
                NavigationLink(value: tab) {
                    Label(tab.rawValue.localized, systemImage: tab.iconName)
                        .font(.system(size: 13, weight: .medium))
                }
            }
            .listStyle(SidebarListStyle())
            .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 240)
        } detail: {
            // Правая колонка — детальная панель с Liquid Glass подложкой
            ZStack {
                VisualEffectBlur(material: .contentBackground, blendingMode: .behindWindow)
                    .ignoresSafeArea()
                
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        tabHeaderView
                        
                        switch viewModel.selectedTab {
                        case .general:
                            GeneralSettingsPane(viewModel: viewModel)
                        case .network:
                            NetworkSettingsPane(viewModel: viewModel)
                        case .devices:
                            DevicesSettingsPane(viewModel: viewModel)
                        case .history:
                            HistorySettingsPane(viewModel: viewModel)
                        case .about:
                            AboutSettingsPane(viewModel: viewModel)
                        }
                    }
                    .padding(24)
                }
            }
            .frame(minWidth: 480, minHeight: 460)
        }
        .frame(minWidth: 700, minHeight: 480)
    }
    
    private var tabHeaderView: some View {
        HStack {
            Text(viewModel.selectedTab.rawValue.localized)
                .font(.system(size: 22, weight: .bold))
            Spacer()
        }
        .padding(.bottom, 8)
    }
}
```

---

### Решение 8: Стандарт оформления Liquid Glass (`swiftui-modern-ui`)
*Концепт:* Построение визуального языка нативных компонентов с эффектом Liquid Glass:
- **Базовый фон:** `VisualEffectBlur(material: .sidebar, blendingMode: .behindWindow)` для окна настроек.
- **Контейнеры настроек (Card Panels):** Фоновая заливка `.ultraThinMaterial` с легким скруглением `RoundedRectangle(cornerRadius: 12)`.
- **Границы и разделители:** Тонкие контурные линии `Color.primary.opacity(0.08)` с шириной 1 pt.
- **Типографика и акценты:** SF Symbols 6 с мультихромным или иерархическим рендерингом (`.symbolRenderingMode(.hierarchical)`), динамическая поддержка системного акцентного цвета.

```swift
/// Стилизованная карточка настроек Liquid Glass
struct SettingsCard<Content: View>: View {
    let title: String?
    let content: Content
    
    init(title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title = title {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.secondary)
                    .textCase(.uppercase)
                    .padding(.horizontal, 4)
            }
            
            VStack(alignment: .leading, spacing: 14) {
                content
            }
            .padding(16)
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
    }
}
```

---

### Решение 9: Полная реализация 10 эвристик Нильсона в UX настроек

| № | Эвристика Нильсона | Практическое архитектурное и UI-воплощение в AirPaste Settings |
|---|---|---|
| **1** | **Visibility of system status** (Видимость состояния системы) | Вкладка «Сеть и безопасность» показывает живой статус сервиса: зеленый/желтый/красный индикатор, локальный IP-адрес, активный TCP-порт, состояние mDNS-объявления и статус P2P/Cloud Relay соединения в реальном времени. |
| **2** | **Match between system and real world** (Соответствие системы реальному миру) | Простой и человечный язык: «Имя вашего Mac в сети», «Папка входящих файлов». Нативная кнопка «Показать в Finder» рядом с путем. Размеры отображаются через `ByteCountFormatter` (напр. «14.5 МБ»). |
| **3** | **User control and freedom** (Управление и свобода пользователя) | Кнопка «Сбросить настройки по умолчанию» (Reset to Defaults). Деструктивные операции (удаление сопряженного устройства, очистка истории) имеют диалог подтверждения с кнопкой «Отмена». |
| **4** | **Consistency and standards** (Единообразие и стандарты) | Применение стандартной боковой панели macOS `NavigationSplitView`, системных шрифтов San Francisco, стандартных шорткатов (`Cmd+,` открытие, `Cmd+W` закрытие, `Esc` отмена). |
| **5** | **Error prevention** (Предотвращение ошибок) | Автоматическая валидация имени устройства (запрет пустых строк, спецсимволов). Проверка прав на выбранную директорию через `FileManager.isWritableFile`: если папка недоступна или отключена (напр. внешний диск), выдается предупреждающий баннер до попытки записи. |
| **6** | **Recognition rather than recall** (Узнавание вместо вспоминания) | Карточки сопряженных устройств отображают наглядные иконки платформы (Android phone, Mac laptop), оригинальное системное имя и дату последней активности («Сегодня в 15:40», «Вчера»). |
| **7** | **Flexibility and efficiency of use** (Гибкость и эффективность) | Быстрое копирование сетевых параметров (IP:Port) в буфер кликом по иконке. Горячие клавиши для быстрой очистки истории. |
| **8** | **Aesthetic and minimalist design** (Эстетичный и минималистичный дизайн) | Концепция Card-based UI на базе Liquid Glass (`.ultraThinMaterial`), четкие визуальные акценты, отсутствие технического мусора, подсказки вынесены в `help(...)`. |
| **9** | **Help users recognize, diagnose, and recover from errors** (Помощь при ошибках) | Информативные статусы сетевых сбоев (например: «Порт 52525 занят другим приложением») с интерактивной кнопкой «Перезапустить сервис» (Retry/Restart). |
| **10** | **Help and documentation** (Справка и документация) | Вкладка «О программе» с описанием протокола шифрования (AES-GCM-256), номеров используемых портов (для настройки Firewall), ссылка на системный лог (`Console.app`) и инструкция по сопряжению с Android. |

---

### Решение 10: Троттлинг обновлений UI и расчет скорости/ETA передачи
*Концепт:* При передаче крупных файлов (видео, архивы) чанки TCP поступают непрерывно сотни раз в секунду. Прямой `DispatchQueue.main.async` на каждый чанк приводит к шторму перерисовок SwiftUI (UI freeze) и перестройке `NSMenu`.
- Внедрение Combine-пайплайна троттлинга (`.throttle(for: .milliseconds(150), scheduler: DispatchQueue.main, latest: true)`).
- Скользящее среднее (EWMA) для вычисления скорости:
  $$Speed_{current} = \alpha \cdot Speed_{instant} + (1 - \alpha) \cdot Speed_{prev}, \quad \text{где } \alpha = 0.3$$
- Расчет оставшегося времени ($ETA = \frac{Bytes_{remaining}}{Speed_{current}}$).
- В `ActiveTransfersView`: вывод процента, скорости (напр., `14.2 MB/s`), ETA (`осталось 8 сек`) и кнопка мгновенной отмены `xmark.circle.fill`.

---

## 4. Спецификация ключевых компонентов и сигнатур

### 4.1. FileTransferManager (Refactored Core Engine)

```swift
import Foundation
import Network
import Combine
import os

final class FileTransferManager: FileTransferManaging, ObservableObject {
    static let shared = FileTransferManager()
    
    private let logger = Logger(subsystem: "com.gp.AirPaste", category: "FileTransferManager")
    private let sessionQueue = DispatchQueue(label: "com.gp.airpaste.transfer.session_queue", qos: .userInitiated)
    private let watchdog = TransferWatchdog(queue: DispatchQueue(label: "com.gp.airpaste.transfer.watchdog", qos: .utility))
    
    // Потокобезопасный реестр сессий (доступ только через sessionQueue)
    private var sessions: [UUID: TransferSession] = [:]
    
    // Реактивный паблишер снапшотов для UI
    private let snapshotSubject = CurrentValueSubject<[TransferSnapshot], Never>([])
    var activeTransfersPublisher: AnyPublisher<[TransferSnapshot], Never> {
        snapshotSubject.eraseToAnyPublisher()
    }
    var currentTransfers: [TransferSnapshot] {
        snapshotSubject.value
    }
    
    private init() {}
    
    // MARK: - Публичный API
    
    func startTransfer(connection: NWConnection, filename: String, expectedSize: Int64, type: NetworkService.PacketType) {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            
            let transferId = UUID()
            let saveDir = self.resolveSaveDirectory()
            let tempFilename = ".\(filename).\(transferId.uuidString.prefix(6)).airpaste_staging"
            let tempURL = saveDir.appendingPathComponent(tempFilename)
            let destURL = saveDir.appendingPathComponent(filename)
            
            // Создаем staging файл
            FileManager.default.createFile(atPath: tempURL.path, contents: nil, attributes: nil)
            guard let fileHandle = try? FileHandle(forWritingTo: tempURL) else {
                self.logger.error("Failed to open staging file handle: \(tempURL.path)")
                connection.cancel()
                return
            }
            
            let session = TransferSession(
                id: transferId,
                filename: filename,
                expectedSize: expectedSize,
                temporaryURL: tempURL,
                destinationURL: destURL,
                connection: connection
            )
            session.fileHandle = fileHandle
            session.state = .inProgress(progress: 0, bytesPerSecond: 0, etaSeconds: nil)
            
            // Запуск Watchdog таймера неактивности
            session.watchdogTimer = self.watchdog.createTimer(for: transferId) { [weak self] timedOutId in
                self?.handleTransferTimeout(id: timedOutId)
            }
            
            self.sessions[transferId] = session
            self.broadcastSnapshots()
            
            // Запуск цикла чтения чанков
            self.receiveNextChunk(transferId: transferId)
        }
    }
    
    func cancelTransfer(id: UUID) {
        sessionQueue.async { [weak self] in
            guard let self = self, let session = self.sessions[id] else { return }
            self.logger.info("Immediate cancel requested for transfer: \(session.filename) [\(id)]")
            
            // 1. Остановка таймера
            session.watchdogTimer?.cancel()
            session.watchdogTimer = nil
            
            // 2. Отмена сетевого соединения
            session.connection.cancel()
            
            // 3. Закрытие и откат временного файла
            self.rollbackStaging(session: session)
            
            // 4. Обновление состояния и удаление
            session.state = .cancelled
            self.sessions.removeValue(forKey: id)
            self.broadcastSnapshots()
        }
    }
    
    func retryTransfer(id: UUID) {
        // Подготовка к механизму повтора при наличии кэшированных метаданных
    }
    
    // MARK: - Внутренний пайплайн приема данных
    
    private func receiveNextChunk(transferId: UUID) {
        sessionQueue.async { [weak self] in
            guard let self = self, let session = self.sessions[transferId] else { return }
            guard case .inProgress = session.state else { return }
            
            let remaining = session.expectedSize > 0 ? (session.expectedSize - session.receivedSize) : Int64(1024 * 1024)
            let chunkSize = min(remaining, 1024 * 1024)
            
            session.connection.receive(minimumIncompleteLength: 1, maximumLength: Int(chunkSize)) { [weak self] content, _, isComplete, error in
                self?.sessionQueue.async {
                    self?.handleReceivedChunk(transferId: transferId, content: content, isComplete: isComplete, error: error)
                }
            }
        }
    }
    
    private func handleReceivedChunk(transferId: UUID, content: Data?, isComplete: Bool, error: NWError?) {
        guard let session = sessions[transferId] else { return }
        
        // Сброс Watchdog
        watchdog.reset(timer: &session.watchdogTimer, for: transferId) { [weak self] timedOutId in
            self?.handleTransferTimeout(id: timedOutId)
        }
        
        if let error = error {
            logger.error("Transfer connection error: \(error.localizedDescription)")
            terminateTransfer(session: session, failureReason: .networkError(error.localizedDescription))
            return
        }
        
        if let data = content, !data.isEmpty {
            do {
                if #available(macOS 10.15.4, *) {
                    try session.fileHandle?.write(contentsOf: data)
                } else {
                    session.fileHandle?.write(data)
                }
                session.receivedSize += Int64(data.count)
                session.bytesSinceLastSpeedCalc += Int64(data.count)
                
                // Расчет скорости
                let now = Date()
                let timeDelta = now.timeIntervalSince(session.lastSpeedCalcTimestamp)
                if timeDelta >= 0.25 {
                    let instantSpeed = Double(session.bytesSinceLastSpeedCalc) / timeDelta
                    session.currentBytesPerSecond = (session.currentBytesPerSecond == 0) ? instantSpeed : (0.3 * instantSpeed + 0.7 * session.currentBytesPerSecond)
                    session.bytesSinceLastSpeedCalc = 0
                    session.lastSpeedCalcTimestamp = now
                }
                
                let progress = session.expectedSize > 0 ? Double(session.receivedSize) / Double(session.expectedSize) : 0
                let eta = session.currentBytesPerSecond > 0 ? Double(session.expectedSize - session.receivedSize) / session.currentBytesPerSecond : nil
                session.state = .inProgress(progress: progress, bytesPerSecond: session.currentBytesPerSecond, etaSeconds: eta)
                
            } catch {
                logger.error("Failed to write chunk to staging file: \(error.localizedDescription)")
                terminateTransfer(session: session, failureReason: .diskWriteFailed)
                return
            }
        }
        
        // Проверка завершения
        if (session.expectedSize > 0 && session.receivedSize >= session.expectedSize) || isComplete {
            completeTransfer(session: session)
        } else {
            receiveNextChunk(transferId: transferId)
        }
        
        broadcastSnapshots()
    }
    
    private func completeTransfer(session: TransferSession) {
        session.watchdogTimer?.cancel()
        session.watchdogTimer = nil
        session.connection.cancel()
        
        do {
            try session.fileHandle?.close()
            session.fileHandle = nil
            
            let finalURL = resolveUniqueDestinationURL(baseDirectory: session.destinationURL.deletingLastPathComponent(), preferredFilename: session.filename)
            try FileManager.default.moveItem(at: session.temporaryURL, to: finalURL)
            
            session.state = .completed(destinationURL: finalURL)
            sessions.removeValue(forKey: session.id)
            
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .didUpdateClipboardHistory, object: HistoryItem(text: "Файл: \(session.filename)", fileURL: finalURL))
            }
            logger.info("Transfer successfully committed: \(finalURL.path)")
        } catch {
            logger.error("Failed to commit staging file: \(error.localizedDescription)")
            rollbackStaging(session: session)
            session.state = .failed(reason: .fileCorrupted)
            sessions.removeValue(forKey: session.id)
        }
    }
    
    private func handleTransferTimeout(id: UUID) {
        sessionQueue.async { [weak self] in
            guard let self = self, let session = self.sessions[id] else { return }
            self.logger.warning("Transfer timed out (idle watchdog fired): \(session.filename)")
            self.terminateTransfer(session: session, failureReason: .idleTimeout)
        }
    }
    
    private func terminateTransfer(session: TransferSession, failureReason: TransferFailureReason) {
        session.watchdogTimer?.cancel()
        session.watchdogTimer = nil
        session.connection.cancel()
        rollbackStaging(session: session)
        session.state = .failed(reason: failureReason)
        sessions.removeValue(forKey: session.id)
        broadcastSnapshots()
    }
    
    private func rollbackStaging(session: TransferSession) {
        try? session.fileHandle?.close()
        session.fileHandle = nil
        if FileManager.default.fileExists(atPath: session.temporaryURL.path) {
            try? FileManager.default.removeItem(at: session.temporaryURL)
        }
    }
    
    private func broadcastSnapshots() {
        let snapshots = sessions.values.map { session -> TransferSnapshot in
            let progress: Double
            let speedStr: String
            let etaStr: String
            
            switch session.state {
            case .inProgress(let p, let speed, let eta):
                progress = p
                speedStr = ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file) + "/s"
                if let eta = eta, eta > 0 {
                    etaStr = "\(Int(eta))s"
                } else {
                    etaStr = "--"
                }
            default:
                progress = session.expectedSize > 0 ? Double(session.receivedSize) / Double(session.expectedSize) : 0
                speedStr = "--"
                etaStr = "--"
            }
            
            return TransferSnapshot(
                id: session.id,
                filename: session.filename,
                expectedSize: session.expectedSize,
                receivedSize: session.receivedSize,
                progress: progress,
                speedFormatted: speedStr,
                etaFormatted: etaStr,
                state: session.state
            )
        }
        
        DispatchQueue.main.async { [weak self] in
            self?.snapshotSubject.send(snapshots)
        }
    }
    
    private func resolveSaveDirectory() -> URL {
        if let bookmarked = BookmarkManager.shared.restoreBookmark() {
            return bookmarked
        }
        let defaultDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!.appendingPathComponent("AirPaste")
        if !FileManager.default.fileExists(atPath: defaultDir.path) {
            try? FileManager.default.createDirectory(at: defaultDir, withIntermediateDirectories: true)
        }
        return defaultDir
    }
    
    private func resolveUniqueDestinationURL(baseDirectory: URL, preferredFilename: String) -> URL {
        var destinationURL = baseDirectory.appendingPathComponent(preferredFilename)
        var counter = 1
        while FileManager.default.fileExists(atPath: destinationURL.path) {
            let nameExt = (preferredFilename as NSString).pathExtension
            let nameBase = (preferredFilename as NSString).deletingPathExtension
            let newName = nameExt.isEmpty ? "\(nameBase) (\(counter))" : "\(nameBase) (\(counter)).\(nameExt)"
            destinationURL = baseDirectory.appendingPathComponent(newName)
            counter += 1
        }
        return destinationURL
    }
}
```

---

### 4.2. SettingsViewModel (Reactive Clean Architecture)

```swift
import Foundation
import Combine
import SwiftUI

final class SettingsViewModel: SettingsViewModelProtocol {
    // Вкладка
    @Published var selectedTab: SettingsTab = .general
    
    // Общие
    @Published var deviceName: String = ""
    @Published var allowHistory: Bool = true
    @Published var saveDirectoryPath: String = ""
    @Published var isDirectoryWritable: Bool = true
    
    // Сеть
    @Published var networkStatus: NetworkHealthStatus = .waiting
    @Published var localIPAddress: String = "127.0.0.1"
    @Published var currentPort: UInt16? = nil
    @Published var isP2PConnected: Bool = false
    
    // Устройства
    @Published var pairedDevices: [PairedDeviceDTO] = []
    
    // История
    @Published var historyLimit: Int = 50
    @Published var historyCount: Int = 0
    
    private var cancellables = Set<AnyCancellable>()
    
    init() {
        loadInitialState()
        bindState()
    }
    
    private func loadInitialState() {
        self.deviceName = UserDefaults.standard.string(forKey: "device_name") ?? (Host.current().localizedName ?? "My Mac")
        self.allowHistory = UserDefaults.standard.bool(forKey: "allow_history")
        
        let defaultDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!.appendingPathComponent("AirPaste").path
        self.saveDirectoryPath = UserDefaults.standard.string(forKey: "save_directory") ?? defaultDir
        self.isDirectoryWritable = FileManager.default.isWritableFile(atPath: self.saveDirectoryPath)
        
        self.localIPAddress = getLocalIPAddress() ?? "0.0.0.0"
        self.historyLimit = HistoryManager.shared.limit
        self.historyCount = HistoryManager.shared.items.count
        
        self.pairedDevices = DeviceManager.shared.devices.map {
            PairedDeviceDTO(id: $0.id, originalName: $0.originalName, alias: $0.alias, platform: .android, lastActiveDate: nil)
        }
    }
    
    private func bindState() {
        $deviceName
            .dropFirst()
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { newName in
                let sanitized = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                UserDefaults.standard.set(sanitized.isEmpty ? (Host.current().localizedName ?? "Mac") : sanitized, forKey: "device_name")
            }
            .store(in: &cancellables)
            
        $allowHistory
            .dropFirst()
            .sink { allow in
                UserDefaults.standard.set(allow, forKey: "allow_history")
            }
            .store(in: &cancellables)
            
        $historyLimit
            .dropFirst()
            .sink { newLimit in
                HistoryManager.shared.limit = newLimit
            }
            .store(in: &cancellables)
            
        DeviceManager.shared.$devices
            .receive(on: DispatchQueue.main)
            .sink { [weak self] devs in
                self?.pairedDevices = devs.map {
                    PairedDeviceDTO(id: $0.id, originalName: $0.originalName, alias: $0.alias, platform: .android, lastActiveDate: nil)
                }
            }
            .store(in: &cancellables)
            
        HistoryManager.shared.$items
            .receive(on: DispatchQueue.main)
            .sink { [weak self] items in
                self?.historyCount = items.count
            }
            .store(in: &cancellables)
    }
    
    // MARK: - Действия
    
    func selectSaveDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Выбрать"
        
        if panel.runModal() == .OK, let url = panel.url {
            self.saveDirectoryPath = url.path
            self.isDirectoryWritable = FileManager.default.isWritableFile(atPath: url.path)
            UserDefaults.standard.set(url.path, forKey: "save_directory")
            BookmarkManager.shared.saveBookmark(for: url)
        }
    }
    
    func openSaveDirectoryInFinder() {
        let url = URL(fileURLWithPath: saveDirectoryPath)
        NSWorkspace.shared.open(url)
    }
    
    func updateDeviceAlias(id: UUID, newAlias: String) {
        DeviceManager.shared.updateAlias(id: id, newAlias: newAlias)
    }
    
    func removeDevice(id: UUID) {
        DeviceManager.shared.removeDevice(id: id)
    }
    
    func clearHistory() {
        HistoryManager.shared.clear()
        if let delegate = NSApplication.shared.delegate as? AppDelegate {
            delegate.setupMenu()
        }
    }
    
    func resetToDefaults() {
        let defaultName = Host.current().localizedName ?? "My Mac"
        let defaultDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!.appendingPathComponent("AirPaste").path
        
        self.deviceName = defaultName
        self.allowHistory = true
        self.saveDirectoryPath = defaultDir
        self.historyLimit = 50
        
        UserDefaults.standard.set(defaultName, forKey: "device_name")
        UserDefaults.standard.set(true, forKey: "allow_history")
        UserDefaults.standard.set(defaultDir, forKey: "save_directory")
    }
    
    func restartNetworkService() {
        if let delegate = NSApplication.shared.delegate as? AppDelegate {
            delegate.networkService.restart()
        }
    }
}
```

---

## 5. План миграции и безопасность внедрения

1. **Шаг 1: Изоляция и рефакторинг `FileTransferManager.swift`**
   - Внедрение `TransferSession`, `TransferWatchdog`, staging-директории и атомарного метода `commitStagingFile`.
   - Подключение `snapshotSubject` и обновление `ActiveTransfersView` для подписки на `TransferSnapshot`.
   - Сетевое ядро `NetworkService.swift` не меняет формат пакетов (полная совместимость с Android).

2. **Шаг 2: Реализация `SettingsViewModel` и разделение слоев**
   - Вынос бизнес-логики из `SettingsView.swift` в `SettingsViewModel`.
   - Покрытие `SettingsViewModel` юнит-тестами без создания окон.

3. **Шаг 3: Внедрение `ModernSettingsView` (NavigationSplitView + Liquid Glass)**
   - Создание вкладок: `GeneralSettingsPane`, `NetworkSettingsPane`, `DevicesSettingsPane`, `HistorySettingsPane`, `AboutSettingsPane`.
   - Обновление точки вызова в `AirPasteApp.swift` (`Settings { ModernSettingsView(viewModel: SettingsViewModel()) }`) и в `AppDelegate.openSettings()`.

---

## 6. Self-Reflection Log: что конкретизировано

1. **Устранены абстрактные формулировки:** Вместо общих рекомендаций «сделать отмену надежной» создана законченная архитектура `TransferSession` с хранением ссылок на `NWConnection`, `FileHandle`, `DispatchSourceTimer` и немедленным синхронным вызовом `connection.cancel()` + `rollbackStaging()`.
2. **Ликвидирована уязвимость зависания при обрыве TCP:** Спроектирован компонент `TransferWatchdog` со скользящим таймером 12.0 с, сбрасываемым при каждом входящем чанке. При отсутствии данных сокет гарантированно освобождается, а память очищается.
3. **Решена проблема недокачанных файлов-мусора:** Внедрен двухфазный коммит (`Two-Phase Commit Staging`) с записью во временные скрытые файлы `.\(filename).staging` и атомарным переименованием `moveItem` только при 100% успехе.
4. **Гарантирована строгая изоляция UI и бэкенда:** Спроектированы протоколы `FileTransferManaging` и `SettingsViewModelProtocol`. Представления SwiftUI лишены прямого доступа к сокетам, криптографии и файловой системе.
5. **Соблюдены все 10 эвристик Нильсона:** Составлена строгая матрица соответствия эвристик конкретным элементам интерфейса нового окна настроек (живой статус сети, валидация папки, подтверждение опасных операций, карточки устройств с платформами и временем).
6. **Обеспечена совместимость со стандартом Liquid Glass:** Разработан переиспользуемый компонент `SettingsCard` на базе `.ultraThinMaterial`, `VisualEffectBlur` и тонких контуров в стиле macOS Sonoma/Sequoia.
