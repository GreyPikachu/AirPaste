# Swarm 2.0 Brainstorm Session 04: Architecture Report
## Тема: Архитектурная ревизия Menu Bar и окна «Вся история» (HistoryWindowView)
**Роль:** Brainstorm Architect & Strategist  
**Дата:** 2026-09-10  
**Статус:** Draft for Round 1 Review

---

## 1. Executive Summary & Design System Rationale

Интерфейс утилиты буфера обмена на macOS обязан следовать двум фундаментальным принципам:
1. **Apple Human Interface Guidelines (macOS Sequoia / Sonoma):** строгое использование нативной иерархии окон (`NavigationSplitView`), системных материалов (`containerBackground`, `.thinMaterial`), нативного тулбара и выравнивания в меню-баре (SF Symbols, монолитные метрики строковых отступов).
2. **10 Эвристик юзабилити Якоба Нильсена (Jakob Nielsen):**
   - *Visibility of system status (#1)*: понятная индикация P2P-соединения и информативный Empty State.
   - *Match between system and real world (#2)*: полная локализация без языкового смешения.
   - *User control and freedom (#3)*: быстрый отзыв действий, отмена, выборочное удаление.
   - *Consistency and standards (#4)*: симметричная сетка иконок в меню, стандартный поиск macOS (`searchable`).
   - *Error prevention (#5)*: безопасная очистка истории, проверка существования файлов.
   - *Recognition rather than recall (#6)*: визуальные превью (текст, код, изображения, файлы).
   - *Flexibility and efficiency (#7)*: глобальные хоткеи и контекстные действия.
   - *Aesthetic and minimalist design (#8)*: устранение паразитного слоистого блюра, чистота поверхностей.
   - *Help recognize and recover from errors (#9)*: детальные подсказки при сбоях синхронизации.
   - *Help and documentation (#10)*: контекстные обучающие подсказки в пустых состояниях.

---

## 2. NotebookLM Fact-Check & Citations

В рамках этапа верификации был выполнен запрос к корпоративной базе знаний AirPaste через MCP-сервер NotebookLM (`notebook_query`):
- **Notebook ID:** `490913a1-7b80-4751-b92d-48920838537f`
- **Query:** *"What are the key Apple Human Interface Guidelines and Jakob Nielsen usability heuristics for menu bar utilities, empty states, and desktop split views?"*
- **Response ID:** `e71ee78a-9603-4d50-864a-195c55dca32e`
- **Анализ результатов NotebookLM:**
  NotebookLM подтвердил, что локальный корпус сосредоточен на инженерных компонентах (`macOS-MCP` с нативным Accessibility API `AXUIElement`, SourceKit-LSP `SwiftLens`, `swift-patterns-mcp` и Android Jetpack Compose).
  В связи с этим архитектурные спецификации выводятся из официальных спецификаций Apple Developer HIG (Menu Bar Extras, Windows & Split Views, Materials) и золотого стандарта Нильсена с учетом рекомендаций локального плагина modern-ui (`.containerBackground(.thinMaterial, for: .window)`, отказ от устаревших `NSVisualEffectView(blendingMode: .behindWindow)` в дочерних вьюхах).

---

## 3. Топология архитектурных дефектов текущей реализации

На основе анализа исходных файлов [AirPasteApp.swift](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/AirPasteApp.swift), [DynamicMenuContentView.swift](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/DynamicMenuContentView.swift), [HistoryMenuItemView.swift](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/HistoryMenuItemView.swift) и [HistoryWindowView.swift](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/HistoryWindowView.swift) выявлены критические проблемы:

1. **Диспропорция и рассинхрон отступов в статус-меню:**
   - Заголовок `menu_recent_syncs`: `padding(.leading, 16).padding(.trailing, 10)`.
   - Пустой статус `menu_no_history`: `padding(.horizontal, 12)` — сиротливый текст, сдвинутый на 4pt относительно заголовка.
   - `StatusMenuItemView`: `padding(.horizontal, 12)`.
   - `HistoryMenuItemView`: внутренний `stackView` имеет отступ `constant: 16` с системным highlight-инсетом 5pt.
   - Стандартные `NSMenuItem` (`Pair New Device...`, `Settings...`, `Quit`) не имеют иконок, поэтому их текст выравнивается по левому краю чекмарка (~12pt), в то время как пункт `Открыть папку файлов` снабжен SF Symbol `folder`, создавая ломаную "лесенку" отступов.
2. **Смешение языков (Language Pollution):**
   - Строка `Открыть папку файлов` захардкожена на русском в строке 378 [AirPasteApp.swift](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/AirPasteApp.swift#L378).
   - Строка `Вся история...` захардкожена на русском в строке 339 [AirPasteApp.swift](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/AirPasteApp.swift#L339).
   - Все заголовки и диалоги в [HistoryWindowView.swift](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/HistoryWindowView.swift) не локализованы.
3. **Многослойный паразитный блюр (Blur Pollution / Visual Mud):**
   - В [HistoryWindowView.swift](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/HistoryWindowView.swift) компонент `VisualEffectBlur(material: .sidebar, blendingMode: .behindWindow)` вызывается 5 раз: подложка окна, поиск, список, нижний бар левой панели и сама левая панель.
   - В правой панели поверх этого накладывается `.ultraThinMaterial`.
   - В темной теме macOS наложение нескольких слоев полупрозрачности с `blendingMode: .behindWindow` приводит к накоплению темного шума, серо-коричневой мути и полной потере контрастности текста.
4. **Устаревший AppKit-layout окна вместо NavigationSplitView:**
   - Использование `HSplitView` с самодельным разделителем и ручным отступом `padding(.top, 24)` для обхода кнопок окна ("светофоров").
   - Отсутствие системного тулбара, горячих клавиш `⌘F`, нативных фильтров по категориям.

---

## 4. Десять глубоких архитектурных решений

### Решение 1: Унифицированная система метрик и Layout Grid статус-меню (Unified Menu Grid System)
**Цель:** Исключить визуальный разнобой между AppKit-пунктами и NSHostingView, создав единую вертикальную направляющую (alignment guide).

```swift
import AppKit

/// Единая дизайн-система метрик для всплывающего меню AirPaste
enum AirPasteMenuMetrics {
    static let menuWidth: CGFloat = 340
    static let horizontalPadding: CGFloat = 14
    static let iconColumnWidth: CGFloat = 18
    static let iconToTextSpacing: CGFloat = 8
    
    // Стандартные высоты строк
    static let statusRowHeight: CGFloat = 28
    static let sectionHeaderHeight: CGFloat = 22
    static let historyRowHeight: CGFloat = 26
    static let actionRowHeight: CGFloat = 24
    static let emptyStateHeight: CGFloat = 58
}
```
**Архитектурный принцип:**
Все элементы меню (как нативные `NSMenuItem`, так и кастомные `NSView` / `NSHostingView`) привязываются к левому базовому отступу `AirPasteMenuMetrics.horizontalPadding` (14pt). Иконка каждого элемента занимает фиксированную колонку шириной 18pt с выравниванием по центру, благодаря чему первые буквы текста во всех строках меню находятся на абсолютно одинаковом расстоянии `14 + 18 + 8 = 40pt` от левого края.

---

### Решение 2: Симметричная сетка действий со строгими SF Symbols и шорткатами
**Эвристика Нильсона:** #4 Consistency and standards, #7 Flexibility and efficiency.

Создается строго типизированный фабричный метод для генерации стандартных действий меню. Каждое действие обязано обладать семантическим SF Symbol и зарегистрированным эквивалентом клавиши.

```swift
extension NSMenuItem {
    static func createStandardItem(
        titleKey: String,
        symbolName: String,
        action: Selector?,
        target: AnyObject?,
        keyEquivalent: String,
        keyModifier: NSEvent.ModifierFlags = .command
    ) -> NSMenuItem {
        let item = NSMenuItem(
            title: titleKey.localized,
            action: action,
            keyEquivalent: keyEquivalent
        )
        item.target = target
        item.keyEquivalentModifierMask = keyModifier
        
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: item.title)?
            .withSymbolConfiguration(config) {
            img.isTemplate = true
            item.image = img
        }
        return item
    }
}
```
**Назначение иконок и шорткатов для нижнего блока:**
- Привязка: `"menu_pair_device"`, SF Symbol: `"qrcode"`, шорткат: `⌘P`
- Папка файлов: `"menu_open_folder"`, SF Symbol: `"folder"`, шорткат: `⌘O`
- Настройки: `"menu_settings"`, SF Symbol: `"gearshape"`, шорткат: `⌘,`
- Завершение: `"menu_quit"`, SF Symbol: `"power"`, шорткат: `⌘Q`
- Вся история: `"menu_all_history"`, SF Symbol: `"clock.arrow.circlepath"`, шорткат: `⌘H`

---

### Решение 3: Архитектура эстетичного Empty State («История пуста») в строке состояния
**Эвристика Нильсона:** #1 Visibility of system status, #8 Aesthetic and minimalist design, #10 Help and documentation.

Вместо унылого текстового блока проектируется компонент `MenuEmptyStateView`, гармонично интегрированный в статусное меню:

```swift
import SwiftUI

struct MenuEmptyStateView: View {
    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color(nsColor: .quaternaryLabelColor))
                    .frame(width: 32, height: 32)
                
                Image(systemName: "tray")
                    .font(.system(size: 15, weight: .regular))
                    .foregroundColor(.secondary)
            }
            
            VStack(alignment: .leading, spacing: 2) {
                Text("menu_no_history_title".localized)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.primary)
                
                Text("menu_no_history_subtitle".localized)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            
            Spacer(minLength: 0)
        }
        .padding(.horizontal, AirPasteMenuMetrics.horizontalPadding)
        .padding(.vertical, 8)
        .frame(width: AirPasteMenuMetrics.menuWidth, height: AirPasteMenuMetrics.emptyStateHeight)
    }
}
```
Локализация Empty State:
- `en`: `"No Items Synced"`, `"Copy text or image on any device"`
- `ru`: `"История пуста"`, `"Скопируйте текст или фото на устройстве"`

---

### Решение 4: Стабильный реактивный хостинг динамической части меню
**Проблема:** Пересоздание элементов через `rebuildHistorySection()` с ручным вызовом `menu.removeItem` приводит к микрофризам и десинхронизации выделения мыши при поступлении новых элементов буфера обмена. Наличие забытого `DynamicMenuContentView.swift` свидетельствует о незавершенном рефакторинге.  
**Решение:** Разделение меню на **статичный каркас** (AppKit NSMenu) и **реактивный контент истории** (единый NSHostingView с реактивным обновлением через `DynamicMenuContentView`):

```swift
struct DynamicMenuContentView: View {
    @ObservedObject var historyManager = HistoryManager.shared
    @ObservedObject var transferManager = FileTransferManager.shared
    var onHeightChanged: ((CGFloat) -> Void)?
    var onSelectAllHistory: () -> Void
    var onSelectItem: (HistoryItem) -> Void
    
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 1. Активные передачи
            if !transferManager.activeTransfers.isEmpty {
                ActiveTransfersView()
                    .padding(.horizontal, AirPasteMenuMetrics.horizontalPadding)
                    .padding(.vertical, 4)
                Divider()
            }
            
            // 2. Секция недавней истории
            Text("menu_recent_syncs".localized)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.secondary)
                .padding(.horizontal, AirPasteMenuMetrics.horizontalPadding)
                .padding(.top, 6)
                .padding(.bottom, 4)
            
            if historyManager.items.isEmpty {
                MenuEmptyStateView()
            } else {
                ForEach(historyManager.items.prefix(5)) { item in
                    MenuHistoryRowView(item: item) {
                        onSelectItem(item)
                    }
                }
                
                Divider()
                    .padding(.vertical, 4)
                
                MenuAllHistoryButton(action: onSelectAllHistory)
            }
        }
        .frame(width: AirPasteMenuMetrics.menuWidth)
        .background(GeometryReader { geo in
            Color.clear.preference(key: MenuHeightPreferenceKey.self, value: geo.size.height)
        })
        .onPreferenceChange(MenuHeightPreferenceKey.self) { newHeight in
            onHeightChanged?(newHeight)
        }
    }
}
```

---

### Решение 5: Сквозная типизированная система локализации (Zero-Hardcode L10n)
**Эвристика Нильсона:** #2 Match between system and real world.

Устраняется весь хардкод строк в `AirPasteApp.swift`, `HistoryWindowView.swift` и создается типизированная таблица локализации:

#### Новые ключи для `en.lproj/Localizable.strings`:
```strings
/* Menu Bar */
"menu_open_folder" = "Open Saved Files Folder";
"menu_all_history" = "All History...";
"menu_no_history_title" = "No Items Synced";
"menu_no_history_subtitle" = "Copy text or image on any device";

/* History Window */
"history_window_title" = "Clipboard History";
"history_search_placeholder" = "Search history...";
"history_clear_all" = "Clear All";
"history_clear_confirmation_title" = "Clear all history?";
"history_clear_confirmation_message" = "This action cannot be undone. All clipboard history entries will be permanently removed.";
"history_clear_confirm_button" = "Clear History";
"history_cancel_button" = "Cancel";
"history_empty_state_title" = "No Items Found";
"history_empty_state_search_subtitle" = "Try adjusting your search criteria";
"history_empty_state_idle_subtitle" = "Sync items between your Mac and Android devices";
"history_select_item_prompt" = "Select an item to preview";
"history_items_count_format" = "%d items";
"history_action_copy" = "Copy";
"history_action_reveal_finder" = "Show in Finder";
"history_action_save_as" = "Save to Disk";
"history_action_delete" = "Delete";
"history_filter_all" = "All";
"history_filter_text" = "Text";
"history_filter_images" = "Images";
"history_filter_files" = "Files";
```

#### Новые ключи для `ru.lproj/Localizable.strings`:
```strings
/* Menu Bar */
"menu_open_folder" = "Открыть папку файлов";
"menu_all_history" = "Вся история...";
"menu_no_history_title" = "История пуста";
"menu_no_history_subtitle" = "Скопируйте текст или фото на устройстве";

/* History Window */
"history_window_title" = "История буфера обмена";
"history_search_placeholder" = "Поиск по истории...";
"history_clear_all" = "Очистить всё";
"history_clear_confirmation_title" = "Очистить всю историю?";
"history_clear_confirmation_message" = "Это действие нельзя отменить. Все записи истории будут удалены безвозвратно.";
"history_clear_confirm_button" = "Очистить историю";
"history_cancel_button" = "Отмена";
"history_empty_state_title" = "Ничего не найдено";
"history_empty_state_search_subtitle" = "Попробуйте изменить поисковый запрос";
"history_empty_state_idle_subtitle" = "Синхронизируйте данные между Mac и Android";
"history_select_item_prompt" = "Выберите запись для просмотра";
"history_items_count_format" = "%d объектов";
"history_action_copy" = "Скопировать";
"history_action_reveal_finder" = "Показать в Finder";
"history_action_save_as" = "Сохранить на диск";
"history_action_delete" = "Удалить";
"history_filter_all" = "Все";
"history_filter_text" = "Текст";
"history_filter_images" = "Изображения";
"history_filter_files" = "Файлы";
```

---

### Решение 6: Искоренение паразитного блюра: Архитектура нативных материалов macOS
**Эвристика Нильсона:** #8 Aesthetic and minimalist design.  
**Apple HIG:** Materials & Vibrancy guidelines.

#### Анализ сбоя текущей реализации:
В текущем [HistoryWindowView.swift](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/HistoryWindowView.swift#L42):
```swift
// ТЕКУЩИЙ АНТИПАТТЕРН:
ZStack {
    VisualEffectBlur(material: .sidebar, blendingMode: .behindWindow) // 1-й слой
    HSplitView {
        leftPanel.background(VisualEffectBlur(...)) // 2-й слой
        // внутри leftPanel:
        // search.background(VisualEffectBlur(...)) // 3-й слой
        // list.background(VisualEffectBlur(...))   // 4-й слой
        // bottom.background(VisualEffectBlur(...)) // 5-й слой
    }
}
```
Каждый `NSVisualEffectView` с `blendingMode: .behindWindow` заставляет оконный композитор macOS (WindowServer) создавать отдельный оффскрин-буфер захвата содержимого рабочего стола с повторной фильтрацией Гаусса. Наложение 5 слоев приводит к перемножению альфа-канала темной подложки, создавая эффект «грязного пластика» и потерю читаемости шрифтов.

#### Архитектурное решение:
1. **Один глобальный материал на все окно**:
   На уровне окна в SwiftUI используется декларативный системный модификатор macOS Sonoma/Sequoia:
   ```swift
   .containerBackground(.thinMaterial, for: .window)
   ```
   Или в `AirPasteApp.swift` при инициализации `NSWindow`:
   ```swift
   window.isOpaque = false
   window.backgroundColor = .clear
   let visualEffect = NSVisualEffectView()
   visualEffect.material = .sidebar
   visualEffect.blendingMode = .behindWindow
   visualEffect.state = .active
   window.contentView = NSHostingView(rootView: HistoryWindowView())
   ```
2. **Прозрачность внутренних контейнеров**:
   Все списки, сплиттеры и скролл-панели получают модификаторы `.scrollContentBackground(.hidden)` и `.background(Color.clear)`.
3. **Карточки контента используют системные цвета материалов**:
   Вместо тяжелых blur-view карточки и плашки используют `.background(Color(nsColor: .controlBackgroundColor).opacity(0.6))` в сочетании с тонкой окантовкой `.stroke(Color.primary.opacity(0.06), lineWidth: 1)`.

---

### Решение 7: Архитектура окна на базе NavigationSplitView, системного Toolbar и Searchable
**Эвристика Нильсона:** #4 Consistency and standards, #7 Flexibility and efficiency.

Окно переводится со старого `HSplitView` на нативный `NavigationSplitView` с автоматическим поведением macOS:

```swift
import SwiftUI

enum HistoryCategoryFilter: String, CaseIterable, Identifiable {
    case all
    case text
    case images
    case files
    
    var id: String { rawValue }
    var localizedTitle: String {
        switch self {
        case .all: return "history_filter_all".localized
        case .text: return "history_filter_text".localized
        case .images: return "history_filter_images".localized
        case .files: return "history_filter_files".localized
        }
    }
}

struct ModernHistoryWindowView: View {
    @StateObject private var viewModel = HistoryWindowViewModel()
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    
    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            HistorySidebarListView(viewModel: viewModel)
                .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 400)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Picker("Filter", selection: $viewModel.selectedCategory) {
                            ForEach(HistoryCategoryFilter.allCases) { category in
                                Text(category.localizedTitle).tag(category)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                }
        } detail: {
            HistoryDetailContainerView(item: viewModel.selectedItem, viewModel: viewModel)
        }
        .navigationTitle("history_window_title".localized)
        .searchable(
            text: $viewModel.searchText,
            placement: .sidebar,
            prompt: Text("history_search_placeholder".localized)
        )
        .toolbar {
            ToolbarItemGroup(placement: .destructiveAction) {
                Button(role: .destructive) {
                    viewModel.requestClearHistoryConfirmation()
                } label: {
                    Label("history_clear_all".localized, systemImage: "trash")
                }
                .disabled(viewModel.isHistoryEmpty)
            }
        }
        .containerBackground(.thinMaterial, for: .window)
        .alert(
            "history_clear_confirmation_title".localized,
            isPresented: $viewModel.showClearConfirmation
        ) {
            Button("history_clear_confirm_button".localized, role: .destructive) {
                viewModel.confirmClearHistory()
            }
            Button("history_cancel_button".localized, role: .cancel) {}
        } message: {
            Text("history_clear_confirmation_message".localized)
        }
    }
}
```

---

### Решение 8: Модульный Detail View с полиморфными карточками контента
**Эвристика Нильсона:** #6 Recognition rather than recall.

Создается компонент детального просмотра с адаптацией под тип содержимого:

```swift
struct HistoryDetailContainerView: View {
    let item: HistoryItem?
    @ObservedObject var viewModel: HistoryWindowViewModel
    
    var body: some View {
        Group {
            if let item = item {
                VStack(spacing: 0) {
                    // Верхний Action Bar с системным стилем
                    HistoryDetailHeaderBar(item: item, viewModel: viewModel)
                    
                    Divider()
                    
                    // Контентная область с карточкой
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            switch item.contentType {
                            case .text:
                                TextContentCard(item: item)
                            case .code:
                                CodeContentCard(item: item)
                            case .image:
                                ImageContentCard(item: item)
                            case .file:
                                FileContentCard(item: item)
                            }
                        }
                        .padding(24)
                    }
                }
            } else {
                EmptySelectionPlaceholderView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.3))
    }
}
```
**Преимущества:**
- Текст и код получают адаптивные шрифты (`.monospaced()` при детекции синтаксиса), счетчик символов и слов, кнопку мгновенного копирования без выхода из окна.
- Изображения отображаются с соотношением сторон, размерами в пикселях и объемом файла, с поддержкой QuickLook (`spacebar`).
- Файлы отображаются с нативной системной иконкой расширения и прямой кнопкой «Показать в Finder».

---

### Решение 9: Предотвращение ошибок и UX деструктивных действий
**Эвристика Нильсона:** #5 Error prevention, #3 User control and freedom, #9 Help users recognize, diagnose, and recover from errors.

1. **Защита от случайной потери данных**:
   - Кнопка «Очистить всё» не просто вызывает `HistoryManager.shared.clear()`, а запрашивает подтверждение через системный `.alert` с явным перечислением количества записей: `Вы действительно хотите удалить 14 записей истории?`.
2. **Точечное удаление записей**:
   - Поддержка нажатия клавиши `Backspace` / `Delete` в списке сайдбара для удаления конкретной выделенной записи без лишних модальных окон.
   - Поддержка свайпа или контекстного меню на строке: `Скопировать`, `Показать в Finder`, `Удалить из истории`.
3. **Обратная связь при копировании (Feedback Loop)**:
   - Всплывающий микро-бейдж (Toast/HUD) «Скопировано в буфер» при клике на элемент списка или кнопку действия, подтверждающий успешность действия.

---

### Решение 10: Архитектурный контракт DTO, Reactive ViewModel и чистая абстракция данных
**Приоритет Архитектора:** Чистота архитектуры, Loose Coupling, High Cohesion, тестируемость.

Для устранения прямой зависимости интерфейса от низкоуровневых синглтонов AppKit и сокетов, проектируется интерфейсный слой:

```swift
import Foundation
import Combine

/// Тип содержимого истории для полиморфного отображения
enum HistoryContentType {
    case text
    case code
    case image
    case file
}

/// DTO-представление элемента истории для UI
struct HistoryItemDTO: Identifiable, Hashable {
    let id: UUID
    let title: String
    let subtitle: String
    let text: String
    let timestamp: Date
    let contentType: HistoryContentType
    let fileURL: URL?
    let cachedImagePath: String?
    let fileSizeFormatted: String?
}

/// Протокол взаимодействия с хранилищем истории
protocol HistoryRepositoryProtocol: AnyObject {
    var itemsPublisher: AnyPublisher<[HistoryItemDTO], Never> { get }
    func copyToClipboard(item: HistoryItemDTO)
    func delete(item: HistoryItemDTO)
    func clearAll()
    func revealInFinder(item: HistoryItemDTO)
}

/// ViewModel окна истории, изолирующая бизнес-логику от представления
final class HistoryWindowViewModel: ObservableObject {
    @Published var items: [HistoryItemDTO] = []
    @Published var filteredItems: [HistoryItemDTO] = []
    @Published var selectedItem: HistoryItemDTO? = nil
    @Published var searchText: String = ""
    @Published var selectedCategory: HistoryCategoryFilter = .all
    @Published var showClearConfirmation: Bool = false
    
    private let repository: HistoryRepositoryProtocol
    private var cancellables = Set<AnyCancellable>()
    
    init(repository: HistoryRepositoryProtocol = HistoryRepositoryAdapter.shared) {
        self.repository = repository
        bindPipeline()
    }
    
    private func bindPipeline() {
        Publishers.CombineLatest3(
            repository.itemsPublisher,
            $searchText,
            $selectedCategory
        )
        .map { items, search, category in
            items.filter { item in
                let matchesCategory: Bool
                switch category {
                case .all: matchesCategory = true
                case .text: matchesCategory = (item.contentType == .text || item.contentType == .code)
                case .images: matchesCategory = (item.contentType == .image)
                case .files: matchesCategory = (item.contentType == .file)
                }
                
                guard matchesCategory else { return false }
                guard !search.isEmpty else { return true }
                return item.title.localizedCaseInsensitiveContains(search) ||
                       item.text.localizedCaseInsensitiveContains(search)
            }
        }
        .receive(on: DispatchQueue.main)
        .assign(to: \.filteredItems, on: self)
        .store(in: &cancellables)
    }
    
    var isHistoryEmpty: Bool { items.isEmpty }
    
    func requestClearHistoryConfirmation() {
        showClearConfirmation = true
    }
    
    func confirmClearHistory() {
        repository.clearAll()
        selectedItem = nil
    }
    
    func copyItem(_ item: HistoryItemDTO) {
        repository.copyToClipboard(item: item)
    }
    
    func deleteItem(_ item: HistoryItemDTO) {
        repository.delete(item: item)
        if selectedItem?.id == item.id {
            selectedItem = nil
        }
    }
}
```

---

## 5. Сводная матрица маппинга 10 решений на эвристики Нильсона и HIG

| № | Архитектурное решение | Эвристика Нильсона | Принцип Apple HIG |
|---|---|---|---|
| **1** | Единый Layout Grid статус-меню (14pt inset, фиксированная колонка иконки 18pt) | #4 Consistency and standards | Alignment and Margins in Menus |
| **2** | Симметричная сетка действий (SF Symbols для всех пунктов, единые шорткаты) | #4 Consistency, #7 Efficiency | SF Symbols System Weight & Proportions |
| **3** | Архитектура эстетичного Empty State со статусным кругом и подсказкой | #1 Visibility, #8 Minimalist, #10 Help | Empty States with Secondary Guidance |
| **4** | Стабильный реактивный хостинг динамической части меню | #1 Visibility, #4 Consistency | Dynamic Content in Menu Bar Extras |
| **5** | Сквозная типизированная система локализации (Zero-Hardcode L10n) | #2 Match system & real world | macOS Internationalization Guidelines |
| **6** | Устранение слоистого блюра, переход на `.containerBackground(.thinMaterial)` | #8 Aesthetic & minimalist | Visual Materials and Dark Mode Vibrancy |
| **7** | Переход на `NavigationSplitView`, системный `searchable` и нативный `toolbar` | #4 Standards, #7 Efficiency | Desktop Navigation & macOS Toolbar Guidelines |
| **8** | Модульный Detail View с полиморфными карточками контента | #6 Recognition rather than recall | Content Inspection & Detailed Metadata |
| **9** | Предотвращение ошибок, подтверждение очистки и удаление по Delete | #3 Control & freedom, #5 Error prevention | Safe Destructive Actions & Reversible State |
| **10** | DTO-контракты, Reactive ViewModel и чистая архитектура данных | #4 Standards, High Cohesion / Loose Coupling | Separation of Concerns (Presentation vs Domain) |

---

## 6. Self-Reflection Log: что конкретизировано

В ходе проведения Self-Refine ревизии черновика были сделаны следующие критические уточнения:
1. **Устранение абстрактных описаний отступов**: вместо размытого «сделать ровные отступы» в Решении 1 введена конкретная структура `AirPasteMenuMetrics` с математически выверенным расчетом: базовый отступ 14pt + колонка иконки 18pt + интервал 8pt = точная координата X = 40pt для текста во всех строках меню.
2. **Ликвидация противоречия между AppKit и SwiftUI**: выявлено, почему пункт «Открыть папку файлов» выбивался из визуальной оси — в текущем коде `NSMenuItem.image` был только у него. В Решении 2 добавлена фабрика `NSMenuItem.createStandardItem` с гарантированным назначением SF Symbols (`qrcode`, `folder`, `gearshape`, `power`, `clock.arrow.circlepath`) в конфигурации `.regular` 13pt для всех пунктов меню без исключения.
3. **Точный разбор физики деградации блюра**: в Решении 6 описан механизм сбоя WindowServer при наложении пяти слоев `NSVisualEffectBlur(blendingMode: .behindWindow)` и сформулирован бескомпромиссный отказ от них в пользу нативного `.containerBackground(.thinMaterial, for: .window)`.
4. **Конкретизация DTO и ViewModel**: в Решении 10 представлена законченная архитектура `HistoryItemDTO`, `HistoryContentType`, `HistoryRepositoryProtocol` и реактивного пайплайна фильтрации через `Publishers.CombineLatest3`.
