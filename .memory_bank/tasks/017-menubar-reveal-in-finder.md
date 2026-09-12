# Задача TASK-017: Reveal in Finder при клике по фото/файлу в строке состояния (Menu Bar)

## 1. Ссылки на контекст Memory Bank
* Синтез мозгового штурма Сессии 05: [consensus_synthesis.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/brainstorms/session_05_finder_thumbnails_pairing_and_ui_polish/consensus_synthesis.md)
* Реестр задач: [_index.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/tasks/_index.md)

---

## 2. Что конкретно реализуется
* **Файлы:** `macOS/AirPaste/AirPasteApp.swift`, `macOS/AirPaste/HistoryMenuItemView.swift`.
* **Текущее поведение:** Клик по любому элементу в меню копирует его в буфер обмена (`ClipboardManager.shared.copy...`).
* **Новое поведение:**
  1. Если элемент истории является файлом или изображением (`histItem.fileURL != nil || histItem.typeIsImage`):
     - Проверяем физическое наличие файла через `FileManager.default.fileExists(atPath: url.path)`. Если файл удален пользователем — звуковой сигнал `NSSound.beep()`.
     - Закрываем статусное меню через `statusMenu.cancelTracking()` для разблокировки RunLoop.
     - Асинхронно на `@MainActor` вызываем `NSWorkspace.shared.activateFileViewerSelecting([url])`.
     - Системный буфер обмена (`NSPasteboard.general`) **не изменяется**.
  2. Если элемент истории — обычный скопированный текст:
     - Сохраняется копирование текста в буфер обмена через `ClipboardManager.shared.copyTextWithoutHistory(histItem.text)`.

---

## 3. Критерии приемки QA
1. Клик по полученному файлу или фото в строке состояния открывает папку в Finder с выделением именно этого файла.
2. Буфер обмена при этом сохраняет предыдущий скопированный пользователем текст (не перезаписывается).
3. При клике на текстовый элемент буфер обмена по-прежнему наполняется текстом.
4. При отсутствии файла на диске приложение не падает, а подает системный звуковой сигнал `beep`.
5. Проект собирается начисто через `xcodebuild` без ошибок (Exit Code 0).

---

## 4. Статус выполнения
* **Статус:** ВЫПОЛНЕНО (Завершено, протестировано QA, развернуто в `/Applications/AirPaste Beta.app`).
* **Коммит:** Готов к фиксации.
