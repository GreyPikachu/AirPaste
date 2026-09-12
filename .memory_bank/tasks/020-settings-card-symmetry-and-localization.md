# Задача TASK-020: Симметрия карточек и сквозная локализация Настроек

## 1. Ссылки на контекст Memory Bank
* Синтез мозгового штурма Сессии 05: [consensus_synthesis.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/brainstorms/session_05_finder_thumbnails_pairing_and_ui_polish/consensus_synthesis.md)
* Реестр задач: [_index.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/tasks/_index.md)

---

## 2. Что конкретно реализуется
* **Файлы:** `macOS/AirPaste/SettingsView.swift`, `en.lproj/Localizable.strings`, `ru.lproj/Localizable.strings`.
* **Текущее поведение:** На скриншоте `SCR-20260912-typz.png` карточка «Синхронизация буфера обмена» имеет меньшую ширину, чем верхние карточки. В сайдбаре вкладки "General" и "Devices" отображаются на английском, а остальные на русском. Заголовок окна "AirPaste Settings" не локализован.
* **Новое поведение:**
  1. В компоненте `SettingsCard` задается явный модификатор `.frame(maxWidth: .infinity, alignment: .leading)`. Все карточки настроек становятся строго одинаковой ширины.
  2. В `SettingsTab` все вкладки переводятся на локализованные ключи (`settings_tab_general`, `settings_tab_devices`, `settings_tab_history`, `settings_tab_network`, `settings_tab_about`).
  3. Заголовок окна `SettingsView` связывается с ключом `settings_window_title`.
  4. Минимальная ширина сайдбара фиксируется на `min: 200` для предотвращения схлопывания текста.

---

## 3. Критерии приемки QA
1. Все карточки в окне Настроек имеют строго одинаковую ширину и идеальную симметрию (`SCR-20260912-typz.png` исправлен).
2. В сайдбаре при русской локали все пункты строго на русском языке, при английской — строго на английском.
3. Окно компилируется и открывается без артефактов.
