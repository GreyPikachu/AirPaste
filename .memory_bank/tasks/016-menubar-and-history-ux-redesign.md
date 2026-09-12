# Задача TASK-016: Редизайн интерфейса Menu Bar и окна «Вся история» по 10 эвристикам Нильсона и Apple HIG

## 1. Ссылки на контекст Memory Bank
* Синтез мозгового штурма Сессии 04: [consensus_synthesis.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/brainstorms/session_04_menubar_and_history_ux/consensus_synthesis.md)
* Спецификация UI SwiftUI: [swiftui-modern-ui SKILL.md](file:///Users/test/.gemini/config/plugins/modern-web-guidance-plugin/skills/swiftui-modern-ui/SKILL.md)
* Реестр задач: [_index.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/tasks/_index.md)

---

## 2. Что конкретно нужно реализовать

### Часть 1: Локализация (`Localizable.strings`)
1. Добавить в `en.lproj/Localizable.strings` и `ru.lproj/Localizable.strings`:
   - `menu_open_folder` = "Open Saved Files" / "Открыть папку файлов"
   - `menu_all_history` = "All History..." / "Вся история..."
   - `menu_empty_title` = "No History Yet" / "История пуста"
   - `menu_empty_subtitle` = "Copied texts and files will appear here" / "Скопированные данные появятся здесь"
   - `history_title` = "Clipboard & File History" / "История буфера и файлов"
   - `history_filter_all` = "All" / "Все"
   - `history_filter_text` = "Text" / "Текст"
   - `history_filter_images` = "Images" / "Изображения"
   - `history_filter_files` = "Files" / "Файлы"

### Часть 2: Меню Строки Состояния (`AirPasteApp.swift`)
1. **Единая колонка SF Symbols:**
   - Каждому пункту `NSMenuItem` присваивается иконка через `NSImage(systemSymbolName:accessibilityDescription:)`:
     - «Привязать новое устройство...» -> `qrcode`
     - «Вся история...» -> `clock.arrow.circlepath`
     - «Открыть папку файлов» -> `folder`
     - «Настройки...» -> `gearshape`
     - «Выйти из AirPaste» -> `power`
2. **Эстетичный Empty State (`MenuEmptyStateView`):**
   - Вместо плоской строки — аккуратная компактная плашка:
     - Округлая иконка `tray.fill` или `clock.arrow.circlepath` в круге с фоном `.quaternary`.
     - Заголовок `menu_empty_title` (semibold, 12pt, primary).
     - Подсказка `menu_empty_subtitle` (regular, 10.5pt, secondary).
   - Горизонтальные отступы выровнены строго по левому краю текстовой колонки пунктов меню.
3. **Кнопка «Вся история...»:**
   - Отображается всегда (даже когда история пуста), предоставляя пользователю стабильный доступ к окну истории.
4. **Устранение хардкода:** Замена всех русских литералов на локализованные ключи.

### Часть 3: Полная переработка окна «Вся история» (`HistoryWindowView.swift`)
1. **Удаление слоеного блюра:**
   - Полностью вырезать структуру `VisualEffectBlur` и ее многократное вложение.
2. **Нативный `NavigationSplitView` (macOS Liquid Glass):**
   - Сайдбар со списком элементов истории: `.listStyle(.sidebar)`.
   - Сегментированный фильтр в `.toolbar`: Все / Текст / Фото / Файлы.
   - Встроенный системный поиск `.searchable(text: $searchText, placement: .sidebar)`.
   - Единый фоновый материал: `.containerBackground(.thinMaterial, for: .window)`.
3. **Кэш миниатюр (`ThumbnailCache`):**
   - `NSCache<NSString, NSImage>` для асинхронной подгрузки и сжатия картинок до 120x120px без фризов UI-потока.
4. **Презентабельный Detail View:**
   - Карточки с фоном `.ultraThinMaterial` и тонкими рамками (Liquid Glass).
   - Кнопка быстрого копирования с тактильным откликом (`NSHapticFeedbackManager`).
   - Кнопка «Показать в Finder» для полученных файлов.
   - Модальный диалог подтверждения очистки с указанием количества элементов.

---

## 3. Критерии приемки QA
1. Меню в статус-баре визуально сбалансировано, все пункты имеют выровненные SF Symbols и шорткаты.
2. Текст «История пуста» / «No history yet» оформлен красивой карточкой с иконкой и подсказкой.
3. Нет смешения языков: при переключении языка системы всё меню строго на одном языке.
4. Окно «Вся история» выглядит как родное приложение macOS Sonoma/Sequoia без артефактов и мутного блюра.
5. Проект собирается начисто через `xcodebuild clean build` без ошибок (Exit Code 0).
