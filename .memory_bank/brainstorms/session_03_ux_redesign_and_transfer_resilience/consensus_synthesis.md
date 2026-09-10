# Консенсус-синтез мозгового штурма (Session 03)
## Тема: Ликвидация бага зависшей загрузки, редизайн SettingsView по 10 эвристикам Нильсона и стандарту Liquid Glass, изоляция UI от бэкенда

---

### 1. Архитектурный вердикт: Почему зависали загрузки и не работала отмена
Кросс-аудит трех субагентов (Архитектора, Прагматика и Критика) вскрыл точный механизм бага в [`FileTransferManager.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift):
1. **Отсутствие связи с сокетом:** Метод `cancelTransfer(id:)` лишь выставлял флаг `isCancelled = true` в структуре `Transfer`, но **не имел ссылки на `NWConnection`**. Сокет не закрывался (`connection.cancel()` не вызывался).
2. **Вечное ожидание (Hanging Waiter):** Флаг отмены проверялся только внутри `handleReceivedData`. При зависании сети (обрыв Wi-Fi или пауза на Android) новые данные не приходили, коллбэк никогда не вызывался, и плашка загрузки оставалась в интерфейсе навсегда.
3. **Отсутствие Watchdog-таймаута:** В системе отсутствовал контроль простоя (Idle Timeout).
4. **Утечка дескрипторов и мусор на диске:** `FileHandle` оставался открытым (утечка дескрипторов `EMFILE`), а недокачанный поврежденный файл не удалялся с диска.
5. **Скрытый дедлок:** Метод `isTransferCancelled` вызывал `DispatchQueue.main.sync`, что вызывало дедлок при одновременной фоновой обработке пакетов и рендеринге SwiftUI.

---

### 2. Решение проблемы зависших загрузок (Transfer Resilience Engine)

* **Таблица активных ресурсов:**
  `FileTransferManager` получает словари сессий:
  - `activeConnections: [UUID: NWConnection]`
  - `activeFileHandles: [UUID: FileHandle]`
  - `activeStagingURLs: [UUID: URL]`
  - `activeWatchdogs: [UUID: DispatchWorkItem]`
* **Мгновенная отмена (Hard Cancel за 0 мс):**
  При клике на крестик в `ActiveTransfersView`:
  ```swift
  func cancelTransfer(id: UUID) {
      transferQueue.async {
          self.activeWatchdogs[id]?.cancel()
          self.activeConnections[id]?.cancel()
          try? self.activeFileHandles[id]?.close()
          if let tempURL = self.activeStagingURLs[id] {
              try? FileManager.default.removeItem(at: tempURL)
          }
          self.cleanup(id: id)
          DispatchQueue.main.async {
              self.activeTransfers.removeAll { $0.id == id }
          }
      }
  }
  ```
* **Watchdog неактивности (12–15 секунд):**
  При получении каждого чанка таймер сбрасывается. Если 15 секунд нет данных — автоматическая отмена, закрытие сокета, удаление временного файла и понятный алерт пользователю: *«Передача прервана: таймаут соединения»*.
* **Двухфазный коммит (Staging `.part`):**
  Файл пишется во временный `.\(filename).airpaste_staging`. В целевую папку перемещается **только** при 100% успехе (атомарный `moveItem`). При сбое мусор немедленно удаляется.

---

### 3. Редизайн окна настроек: 10 эвристик Нильсона и Liquid Glass

Новый `SettingsView.swift` строится на базе **`NavigationSplitView`** (современный нативный стандарт macOS 14/15) с боковым меню и полупрозрачным стилем Liquid Glass по спецификации `swiftui-modern-ui`:

| № | Эвристика Нильсона | Реализация в новом интерфейсе AirPaste |
|---|---|---|
| **1** | **Visibility of System Status** | Индикаторы статуса в реальном времени: статус локального сокета (порт, готовность), статус mDNS, подключение к Mac/Android, объем сохраненных данных. |
| **2** | **Match Between System & Real World** | Понятный язык без сетевого жаргона: «Папка для сохранения», кнопка «Показать в Finder», иконки устройств (Mac, телефон), форматирование байтов через `ByteCountFormatter`. |
| **3** | **User Control & Freedom** | Кнопка «Сбросить настройки по умолчанию», мгновенная отмена загрузок с очисткой, диалог подтверждения с возможностью отмены при очистке истории. |
| **4** | **Consistency & Standards** | Нативный сайдбар macOS (`NavigationSplitView`), системные шрифты, акцентные цвета macOS, хоткеи `Cmd+,` и `Cmd+W`. |
| **5** | **Error Prevention** | Проверка прав на запись в папку сохранения (`isWritableFile`), валидация пустого имени устройства (запрет сохранения пустой строки), защита от случайного удаления сопряженного устройства. |
| **6** | **Recognition Rather than Recall** | Карточки устройств с иконками платформы, именем и временем последней активности; отображение текущего лимита истории прямо на ползунке/степпере. |
| **7** | **Flexibility & Efficiency** | Копирование IP/порта в один клик, быстрый переход к логам, компактный режим отображения. |
| **8** | **Aesthetic & Minimalist Design** | Liquid Glass: подложка `.ultraThinMaterial`, тонкие контуры `stroke(Color.primary.opacity(0.08))`, иерархические SF Symbols, карточная верстка без визуального шума. |
| **9** | **Help Recognize & Recover from Errors** | Информативные подсказки при ошибках доступа к папке с кнопкой «Выбрать другую папку» или «Запросить доступ». |
| **10**| **Help & Documentation** | Раздел «О программе»: описание протокола безопасности (AES-GCM-256), используемые порты для фаервола, кнопка «Экспорт логов для поддержки». |

---

### 4. Гарантия неприкосновенности бэкенда (Clean MVVM Isolation)

Чтобы изменения в интерфейсе гарантированно не сломали бэкенд, внедряется строгое разделение ответственности:
```
[ SwiftUI View Layer ] (SettingsView, ActiveTransfersView, NavigationSplitView)
        │
        ▼ (только биндинги и методы ViewModel)
[ SettingsViewModel / TransferStateHolder ] (@MainActor, ObservableObject)
        │
        ▼ (обращение к существующим синглтонам БЕЗ изменения их публичных контрактов)
[ Core Backend Engines ]
  ├── BookmarkManager.shared (Sandbox Security-Scoped Bookmarks)
  ├── DeviceManager.shared   (Сопряженные устройства)
  ├── HistoryManager.shared  (Хранилище истории)
  ├── NetworkService.shared  (Слушатель сокетов, NWListener)
  └── SecurityManager.shared (Мастер-ключ AES-256, Keychain)
```

**Ключевой инвариант безопасности:**
* Ни один SwiftUI View не обращается к `NWListener`, сокетам или криптографии напрямую.
* Публичные интерфейсы `BookmarkManager`, `DeviceManager`, `HistoryManager` и `SecurityManager` остаются на 100% обратно-совместимыми.
* Вся модификация `FileTransferManager` направлена исключительно на устранение дедлоков и добавление функции мгновенной отмены сокета.

---

### 5. План внедрения задач
1. **TASK-013 (macOS Backend):** Обновление `FileTransferManager.swift` (таблица `activeConnections`, мгновенный `cancelTransfer`, 15-секундный Watchdog, Staging `.part` файлы, устранение `DispatchQueue.main.sync`).
2. **TASK-014 (macOS UI):** Создание `SettingsViewModel.swift` и редизайн `SettingsView.swift` по 10 эвристикам Нильсона и Liquid Glass на базе `NavigationSplitView`.
3. **TASK-015 (macOS UI Integration):** Обновление `ActiveTransfersView.swift` (анимация отмены, скорость, статус).
