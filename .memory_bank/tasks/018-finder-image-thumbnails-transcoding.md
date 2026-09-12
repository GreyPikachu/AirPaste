# Задача TASK-018: Транскодирование изображений и атомарная запись для миниатюр Finder

## 1. Ссылки на контекст Memory Bank
* Синтез мозгового штурма Сессии 05: [consensus_synthesis.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/brainstorms/session_05_finder_thumbnails_pairing_and_ui_polish/consensus_synthesis.md)
* Реестр задач: [_index.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/tasks/_index.md)

---

## 2. Что конкретно реализуется
* **Файл:** `macOS/AirPaste/ClipboardManager.swift`.
* **Текущее поведение:** Android присылает WebP-байты, Mac записывает их на диск с расширением `.jpg` без конвертации контейнера (`data.write(to: fileURL)`). QuickLook не может декодировать WebP под видом JPEG и оставляет пустую белую иконку (`SCR-20260912-tygc.png`).
* **Новое поведение:**
  1. В методе `saveImageLocally`:
     - Считываем Magic Bytes (`data[0...3] == "RIFF" && data[8...11] == "WEBP"`).
     - Если это WebP и не скриншот: через аппаратно ускоренный `ImageIO` (`CGImageDestination`) транскодируем `image` в валидный Baseline JPEG (`0xFFD8`) с качеством `0.88` и сохранением цветового пространства внутри `@autoreleasepool`.
     - Если это скриншот или чистый PNG: сохраняем как PNG без потери прозрачности.
     - Если это нативный JPEG: пишем напрямую.
  2. Запись на диск выполняется строго с флагом `options: .atomic`. Ядро macOS Darwin VFS автоматически оповещает `fseventsd` и `quicklookd` для генерации красивой миниатюры в Finder.
  3. В нотификацию `didUpdateClipboardHistory` передается `isImage: true`.

---

## 3. Критерии приемки QA
1. Все принятые от Android фотографии отображаются в Finder с полноценной миниатюрой (превью содержимого снимка).
2. Проверка через терминал `file <file>` показывает `JPEG image data` для `.jpg` файлов, а не `Web/P image`.
3. Скриншоты сохраняют прозрачность в формате PNG.
4. Проект компилируется без ошибок (`BUILD SUCCEEDED`).

---

## 4. Статус выполнения
* **Статус:** ВЫПОЛНЕНО (Завершено, протестировано QA, развернуто в `/Applications/AirPaste Beta.app`).
* **Коммит:** Готов к фиксации.
