# Задача TASK-019: Редизайн окна сопряжения (QR-код) на Liquid Glass

## 1. Ссылки на контекст Memory Bank
* Синтез мозгового штурма Сессии 05: [consensus_synthesis.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/brainstorms/session_05_finder_thumbnails_pairing_and_ui_polish/consensus_synthesis.md)
* Реестр задач: [_index.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/tasks/_index.md)

---

## 2. Что конкретно реализуется
* **Файлы:** `macOS/AirPaste/PairingView.swift`, `macOS/AirPaste/AirPasteApp.swift`.
* **Текущее поведение:** Устаревший мост `VisualEffectView(material: .popover)`, примитивная белая квадратная плашка, утечка `CIContext` на каждом кадре, отсутствие информации об устройстве и кнопках управления.
* **Новое поведение:**
  1. Удаление структуры `VisualEffectView` -> нативный SwiftUI `.background(.ultraThinMaterial)`.
  2. Статический синглтон `CIContext` (ликвидация утечек Metal GPU буферов).
  3. Кодирование QR-строки строго в `utf8` (корректная поддержка кириллических имен Mac).
  4. Карточка устройства: иконка `laptopcomputer`, имя устройства, сетевой статус и локальный `IP:Port`.
  5. Скругленный контрастный контейнер для QR-кода (`cornerRadius: 16`).
  6. Моноширинная плашка ключа сопряжения с кнопкой быстрого копирования и тактильным откликом `NSHapticFeedbackManager`.
  7. Кнопка безопасной регенерации ключа с диалогом подтверждения `confirmationDialog` и уведомлением сетевых служб (`SecurityManager`, `CloudRelay`, `WebRTCManager`).
  8. Синглтон `pairingWindow`: повторное нажатие ⌘P активирует открытое окно, не создавая дубликатов.

---

## 3. Критерии приемки QA
- [x] 1. Окно сопряжения выглядит современно в стиле Apple HIG и Liquid Glass.
- [x] 2. Сканирование QR-кода телефоном проходит без ошибок даже с русским именем Mac.
- [x] 3. Кнопка копирования ключа работает с тактильным откликом и визуальным подтверждением.
- [x] 4. Проект собирается начисто через `xcodebuild` без ошибок.
- [x] 5. Синглтон окна исключает появление дубликатов при повторном клике.

---

## 4. Статус выполнения
* **Статус:** ВЫПОЛНЕНО И ВЕРИФИЦИРОВАНО В РАБОЧЕМ ПРИЛОЖЕНИИ (`AirPaste Beta.app`).
* **Коммит:** готовится атомарный коммит Интегратора.

