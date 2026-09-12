# Round 1 Critic: Red-Team аудит (Proof-of-Flaw)
## Сессия 05: Finder Thumbnails, Reveal in Menu Bar, Pairing QR & Settings UI Polish

**Роль:** Главный Скептик, Эксперт по надежности и Red-Teamer (Swarm 2.0)  
**Дата:** 2026-09-12  
**Статус:** ВЫПОЛНЕНО (Round 1 Red-Team Audit)  
**Девиз:** *«Всё, что может пойти не так, обязательно пойдет не так»*

---

## 1. Executive Summary & Мандат Скептика

Команда приступает к устранению четырех видимых дефектов:
1. Клик по фото/файлу в меню Menu Bar должен открывать Finder (`activateFileViewerSelecting`) вместо копирования в буфер.
2. Белые иконки вместо миниатюр фото в Finder из-за сохранения WebP-контейнера в файл с расширением `.jpg`.
3. Устаревший дизайн окна сопряжения (PairingView) с CoreImage QR-кодом.
4. Асимметрия карточек `SettingsCard` и рассинхронизация локализации в `SettingsView`.

**Предупреждение Red-Team:**  
Наивная реализация этих требований приведет к заморозкам UI через AppleEvent IPC в Finder, скрытым утечкам GPU/Metal-памяти в CoreImage, взрывам памяти (OOM 700+ МБ) при распаковке растров через `NSBitmapImageRep`, тихой потере пользовательских данных при сбоях песочницы и дедлокам модального цикла `NSEventTrackingRunLoopMode`.

Ниже представлен детальный разбор рисков с воспроизводимыми контр-сценариями по правилу **Proof-of-Flaw**.

---

## 2. NotebookLM Fact-Check & Citations

Исследование проведено через подключенный блокнот NotebookLM (ID: `490913a1-7b80-4751-b92d-48920838537f`) по теме системных сбоев, безопасности песочницы и утечек памяти в macOS AppKit/CoreImage.

### Подтвержденные факты и цитаты из источника:

1. **Опасность `NSWorkspace.activateFileViewerSelecting` для главного потока:**
   > *«Данный метод отправляет асинхронный/синхронный AppleEvent в процесс `com.apple.finder`. Если Finder завис, не отвечает или остановлен под отладчиком, вызов этого метода из Main Thread приводит к бессрочной заморозке UI вашего приложения... Передача серии вызовов `activateFileViewerSelecting` в коротком интервале переполняет очередь AppleEvents в Finder, вызывая мерцание окон, потерю фокуса ввода или таймаут-сбои IPC-соединения (-1712 `errAETimeout`).»*
   
2. **Недопустимость наивного транскодирования через `NSBitmapImageRep`:**
   > *«Вызов `image.tiffRepresentation` с последующим декодированием через `NSBitmapImageRep(data:)` создает двойную нагрузку на CPU и RAM, так как сначала генерируется несжатый TIFF-буфер в памяти, а затем передекодируется в JPEG... Экземпляры `NSBitmapImageRep` не являются потокобезопасными. Параллельное чтение, рисование или конвертация из разных фоновых GCD-очередей приводит к повреждению памяти (`EXC_BAD_ACCESS`) и сбоям аллокатора кучи. На Retina-экранах несоответствие точек (points) и пикселей (pixels) может вызывать раздувание растра в памяти в 4 раза (например, 8000x8000 pt превращается в 16000x16000 px и требует ~1 ГБ RAM).»*

3. **Низкоуровневая альтернатива (ImageIO C-API):**
   > *«Для максимальной производительности с нулевыми промежуточными обертками AppKit используйте низкоуровневый C-API ImageIO (`CGImageDestination`): `CGImageDestinationCreateWithData`, `CGImageDestinationAddImage`, `CGImageDestinationFinalize`.»*

4. **Zero-CPU инвалидация кэша Finder:**
   > *«При атомной записи файла на диск (`data.write(to: fileURL, options: .atomic)`) ядро Virtual File System (VFS) автоматически рассылает системное событие `FSEvent`. Служба Finder самостоятельно отслеживает изменения в директориях через `kqueue`/`FSEventStream`. Никаких ручных вызовов `NSWorkspace.shared.noteFileSystemChanged` (который является устаревшим) делать не требуется.»*

5. **Утечки `CIContext` и Metal-памяти в CoreImage:**
   > *«Создание нового объекта `CIContext()` при каждом кадре генерации QR-кода приводит к постоянному созданию и утечке тяжелых объектов графического конвейера Metal/OpenCL. Используйте один переиспользуемый экземпляр `CIContext`... `CIQRCodeGenerator` выдает векторную пиксельную матрицу малого размера (например, 27x27 px). Если отрендерить её напрямую без отключения интерполяции, QR-код станет размытым и нечитаемым... В интенсивных асинхронных циклах обработка требует обязательного обертывания кода в `@autoreleasepool`.»*

---

## 3. Топ-10 критических сценариев отказов и механизмов защиты (Proof-of-Flaw)

### Сценарий 1: «Phantom File Deletion Race» (Гонка удаления файла перед вызовом Finder)
* **Название риска:** Передача мертвого пути (`stale URL`) в `activateFileViewerSelecting` после внешнего удаления файла.
* **Сценарий катастрофы (Worst-Case):** Пользователь получил фотографию `Image_2026-09-12_23-00-00.jpg`. Спустя минуту пользователь удалил её через терминал или переместил в другую папку. Элемент остается в кэше `statusMenu` (так как пересборка происходит только при открытии меню). Пользователь кликает по пункту истории. `AirPasteApp` дергает `NSWorkspace.shared.activateFileViewerSelecting([fileURL])`. Finder пытается разрешить путь, получает ошибку файловой системы, перехватывает системный фокус ввода, издает системный звуковой сигнал ошибки (`NSBeep` / funk alert) и открывает пустую родительскую директорию `~/Downloads/AirPaste` без выделения. При этом буфер обмена не скопирован, меню закрылось, пользователь дезориентирован.
* **Защитный механизм:**
  1. Перед вызовом Finder проверять физическое наличие и доступность файла через `(fileURL as NSURL).checkResourceIsReachableAndReturnError(nil)` и `FileManager.default.fileExists(atPath: fileURL.path)`.
  2. Если файл отсутствует, немедленно исключить его из кэша через `HistoryManager.shared.cleanupMissingFiles()`.
  3. Не передавать битый URL в Finder; выдать пользователю тактильный отклик `NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)` и показать уведомление через `showNotification(title: "Файл не найден", body: "Файл был перемещен или удален")`.
* **Системные сигналы и исключения:**
  - POSIX `ENOENT` (Error 2: No such file or directory)
  - Cocoa Error `NSFileReadNoSuchFileError` (Code 260)
  - AppleEvent error `-43` (`fnfErr`: File not found) от `com.apple.finder`
* **Контр-сценарий проверки:**
  1. Принять изображение с Android устройства в `~/Downloads/AirPaste/Image_test.jpg`.
  2. Выполнить в терминале: `rm -f ~/Downloads/AirPaste/Image_test.jpg`.
  3. Открыть меню AirPaste в Menu Bar и нажать на строчку с этим изображением.
  4. **Ожидаемый результат:** Finder не открывается, звукового сигнала ошибки нет, приложение выводит уведомление о пропаже файла и удаляет запись из меню.

---

### Сценарий 2: «Finder AppleEvent IPC Freeze» (Зависание главного потока при мертвом Finder)
* **Название риска:** Синхронная блокировка Main Thread UI через AppleEvent IPC при зависшем или отлаживаемом процессе `Finder.app`.
* **Сценарий катастрофы (Worst-Case):** Пользователь кликает на файл в Menu Bar. Метод `activateFileViewerSelecting` отправляет межпроцессное AppleEvent событие целевому процессу `com.apple.finder`. Если Finder в этот момент заблокирован (например, ожидает таймаута отключенного сетевого диска SMB/NFS, находится в состоянии пляжного мяча или остановлен сигналом `SIGSTOP`/`lldb`), синхронный вызов на главном потоке блокирует очередь событий RunLoop AirPaste. Статус-бар меню застывает, клики по иконке приложения не обрабатываются, macOS вешает пляжный мяч («AirPaste не отвечает»), срабатывает системный watchdog и генерируется SpinDump.
* **Защитный механизм:**
  1. Вызов `activateFileViewerSelecting` выполнять строго асинхронно в низкоприоритетной очереди:  
     `DispatchQueue.global(qos: .userInitiated).async { NSWorkspace.shared.activateFileViewerSelecting([url]) }`.
  2. Перед вызовом проверять состояние процесса Finder через `NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.isTerminated == false`.
  3. Меню закрывать немедленно (`menu.cancelTracking()`) до отправки IPC-запроса.
* **Системные сигналы и исключения:**
  - AppleEvent Timeout `-1712` (`errAETimeout`)
  - AppleEvent Connection Failure `-600` (`procNotFound`)
  - Mach exception `EXC_RESOURCE` (WAKEUPS / HANG)
* **Контр-сценарий проверки:**
  1. Заморозить процесс Finder: `killall -STOP Finder`.
  2. Открыть меню AirPaste и нажать на любой переданный файл.
  3. **Ожидаемый результат:** Меню AirPaste мгновенно закрывается, главное меню и клики по статус-бару остаются полностью отзывчивыми (0% зависания), приложение не уходит в Not Responding.
  4. Разморозить процесс: `killall -CONT Finder`.

---

### Сценарий 3: «Retina & 100MP Bitmap Memory Explosion (OOM)» (Превышение NFR-лимита памяти при транскодировании)
* **Название риска:** Превышение жесткого лимита памяти NFR (<10 МБ RAM) и Jetsam/OOM авария при наивной конвертации WebP -> JPEG через `NSBitmapImageRep`.
* **Сценарий катастрофы (Worst-Case):** С Android смартфона передается фото разрешением 108 МП (12000x9000 пикселей), упакованное в WebP размером 5 МБ. На Mac `ClipboardManager` пытается конвертировать его через `image.tiffRepresentation` -> `NSBitmapImageRep(data:)` -> `rep.representation(using: .jpeg)`. Несжатый RGBA-буфер 12000x9000x4 байт занимает **432 МБ оперативной памяти**. Промежуточный буфер `tiffRepresentation` требует еще **430 МБ**. Пиковый скачок аллокаций превышает **860 МБ RAM**! Процесс фонового меню либо убивается демоном `launchd` по лимиту памяти (Jetsam memory pressure kill), либо вызывает тяжелый своппинг диска и микрофриз всей системы.
* **Защитный механизм:**
  1. Полный отказ от `NSImage.tiffRepresentation` и `NSBitmapImageRep(data:)`.
  2. Использование потокового C-API **ImageIO**: чтение через `CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)`.
  3. Если размер изображения превышает максимальный лимит предварительного просмотра (например, >4096px по длинной стороне), создавать даунскейленный растр через `CGImageSourceCreateThumbnailAtIndex` с опцией `kCGImageSourceCreateThumbnailFromImageAlways: true`.
  4. Запись напрямую в поток JPEG через `CGImageDestinationCreateWithData` без промежуточных буферов AppKit.
  5. Обязательный блок `@autoreleasepool { ... }` для немедленного освобождения CoreGraphics контекстов.
* **Системные сигналы и исключения:**
  - Mach exception `EXC_RESOURCE` (RESOURCE_TYPE_MEMORY)
  - POSIX `ENOMEM` (Error 12: Cannot allocate memory)
  - Сигнал `SIGKILL` (Code 9) от подсистемы `jetsam`
* **Контр-сценарий проверки:**
  1. Сгенерировать синтетический WebP файл размером 12000x9000 px.
  2. Передать его в `ClipboardManager.shared.copyImageFromData`.
  3. Запустить мониторинг через `leaks` или `xctrace record --template 'Allocations'`.
  4. **Ожидаемый результат:** Пиковое потребление памяти (Resident Memory Footprint) процесса не превышает **10 МБ**, процессорное время транскодирования не превышает 300 мс на Apple Silicon.

---

### Сценарий 4: «Color Gamut Shifting & Profile Stripping» (Искажение цветопередачи и выцветание фото)
* **Название риска:** Потеря профиля Display P3 / sRGB и метаданных гаммы при перекодировании WebP в JPEG.
* **Сценарий катастрофы (Worst-Case):** Смартфон передает снимок с расширенным цветовым охватом Display P3 и кастомной гамма-кривой. При создании `NSImage` и конвертации через базовые функции AppKit цветовой профиль отбрасывается, а пиксели трактуются как нетегированный DeviceRGB. На экранах MacBook Pro (Liquid Retina XDR) цвета фотографии становятся блеклыми, лица людей приобретают серовато-зеленый оттенок, а темные участки теряют градации полутонов. QuickLook и Finder кэшируют искаженную миниатюру.
* **Защитный механизм:**
  1. Извлекать исходный цветовой профиль через `CGImageGetColorSpace(cgImage)` или словарь свойств `CGImageSourceCopyPropertiesAtIndex`.
  2. При формировании `CGImageDestination` явно передавать метаданные цветового пространства:  
     `kCGImageDestinationPreserveColorSpace: true` и свойства метаданных `kCGImagePropertyExifDictionary`.
  3. Если исходный профиль не определен, принудительно задавать стандартное пространство `CGColorSpace(name: CGColorSpace.sRGB)!`.
* **Системные сигналы и исключения:**
  - ColorSync runtime warning `CS_INVALID_PROFILE`
  - Артефакты гаммы (сдвиг с гаммы 2.2 на 1.8 в окне QuickLook)
* **Контр-сценарий проверки:**
  1. Подготовить тестовый WebP с профилем Display P3 и экстремально насыщенными красными цветами (RGB 255, 0, 0 в P3).
  2. Принять изображение через AirPaste и сохранить на диск.
  3. Проверить полученный `.jpg` через утилиту `sips -g profile /path/to/Image.jpg` и сравнить замеры в Digital Color Meter.
  4. **Ожидаемый результат:** Поле `profile` содержит `Display P3` (или конвертировано в `sRGB` без отсечения), визуальные цвета совпадают с оригиналом.

---

### Сценарий 5: «App Sandbox Security-Scoped Bookmark Silent Drop» (Тихая потеря файлов при сбое доступа)
* **Название риска:** Подавление ошибок записи через `try? data.write(to: fileURL)` при недействительном Bookmark или внешнем накопителе.
* **Сценарий катастрофы (Worst-Case):** Пользователь настроил сохранение файлов на внешний диск `Volumes/ExternalSSD/AirPaste`. Диск был отключен, либо системная песочница аннулировала security-scoped bookmark (`BookmarkManager.shared.restoreBookmark() == nil`). В `ClipboardManager.swift` выполняется код:
  ```swift
  try? data.write(to: fileURL)
  ```
  Ошибка `CocoaError.fileWriteNoPermission` молча подавляется `try?`. Файл **не создается** на диске. Но метод продолжает выполнение: логирует успех, копирует картинку в буфер и рассылает `didUpdateClipboardHistory` с ссылкой на несуществующий путь. Пользователь видит фото в истории, нажимает на него — вызывается `activateFileViewerSelecting`, который падает в ошибку, а сохраненного файла нигде нет. Данные пользователя безвозвратно утеряны.
* **Защитный механизм:**
  1. Исключить использование `try?` при операциях записи данных. Использовать строгий блок `do { try data.write(to: fileURL, options: .atomic) } catch`.
  2. Перед записью валидировать доступ через `savedDirURL.startAccessingSecurityScopedResource()` с гарантированным освобождением в `defer { savedDirURL.stopAccessingSecurityScopedResource() }`.
  3. При возникновении ошибки доступа реализовать механизм безопасной деградации (Fallback): автоматически сохранить файл во внутренний песочный контейнер `FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)` и уведомить пользователя системным алертом.
* **Системные сигналы и исключения:**
  - POSIX `EACCES` (Error 13: Permission denied)
  - POSIX `EPERM` (Error 1: Operation not permitted)
  - Cocoa Error `NSFileWriteNoPermissionError` (Code 513)
  - Запись в системном логе `sandboxd: deny(1) file-write-create`
* **Контр-сценарий проверки:**
  1. Отозвать права на запись в папку сохранения: `chmod 555 ~/Downloads/AirPaste`.
  2. Отправить фото со смартфона.
  3. **Ожидаемый результат:** Приложение фиксирует ошибку, перенаправляет сохранение в аварийную папку контейнера, уведомляет пользователя через Notification Center, не допуская появления битых ссылок в истории.

---

### Сценарий 6: «CIContext GPU Pipeline Choke & Leak in PairingView» (Утечка Metal-памяти в окне сопряжения)
* **Название риска:** Создание нового `CIContext()` при каждом цикле отрисовки SwiftUI `var body: some View`.
* **Сценарий катастрофы (Worst-Case):** В `PairingView.swift` метод `generateQRCode(from: qrCodeData)` вызывается напрямую внутри тела `var body: some View`:
  ```swift
  if let qrImage = generateQRCode(from: qrCodeData) { Image(nsImage: qrImage)... }
  ```
  Внутри `generateQRCode` каждой итерацией создается `let context = CIContext()`. При наведении курсора, изменении размера окна или перерисовке системы SwiftUI может вызывать `body` до 60 раз в секунду. Каждый `CIContext` инициализирует Metal пайплайн, кэши шейдеров и структуры IOKit. За минуту открытого окна создаются тысячи контекстов, память процесса возрастает на 400+ МБ, исчерпываются файловые дескрипторы Metal драйвера, вызывая жесткие микрофризы и падение FPS с 60 до 5.
* **Защитный механизм:**
  1. Вынести генерацию QR-кода из SwiftUI `body`. Генерация должна происходить один раз при инициализации или изменении входных параметров (через `.task(id: qrCodeData)` или в `PairingViewModel`).
  2. Использовать **единый статический потокобезопасный экземпляр** `CIContext`:  
     `private static let sharedContext = CIContext(options: [.useSoftwareRenderer: false, .priorityRequestLow: true])`.
  3. Генерацию растра `context.createCGImage` оборачивать в `@autoreleasepool`.
  4. Кэшировать полученный `NSImage` в `@State` переменной.
* **Системные сигналы и исключения:**
  - Системный лог Metal: `[MTLResourceAllocationFilter] Memory footprint warning`
  - CoreImage warning: `CIContext was deallocated while GPU commands were in-flight`
  - Mach exception `EXC_RESOURCE` (GPU Driver Allocation Limit)
* **Контр-сценарий проверки:**
  1. Открыть окно сопряжения (`PairingView`).
  2. В течение 60 секунд непрерывно изменять размер окна мышью и переключать фокус.
  3. Замерить количество инстансов `CIContext` и `MTLDevice` через Xcode Memory Graph Debugger.
  4. **Ожидаемый результат:** Количество активных экземпляров `CIContext` строго равно **1**, память процесса стабильна (дельта < 1 МБ).

---

### Сценарий 7: «Mid-Session QR Regeneration Race Condition» (Гонка ключей при сопряжении)
* **Название риска:** Нажатие пользователем «Сгенерировать новый ключ» в момент, когда смартфон уже распознал старый QR-код и начал рукопожатие.
* **Сценарий катастрофы (Worst-Case):** Пользователь открыл окно сопряжения с ключом $K_1$. Мобильное устройство наводит камеру на QR-код и отправляет первый криптографический пакет через WebRTC или Cloud Relay. В эту же секунду пользователь нажимает в UI кнопку «Обновить ключ». На Mac генерируется новый ключ $K_2$, старый $K_1$ перезаписывается в памяти. Входящий пакет от Android с проверкой подписи AES-GCM (auth tag) на ключе $K_1$ расшифровывается на Mac ключом $K_2$. Происходит криптографический сбой, сессия аварийно обрывается, Android показывает ошибку «Сбой сопряжения: неверный ключ», а пользователь не понимает, почему камера только что видела код, но связь не установилась.
* **Защитный механизм:**
  1. Реализовать механизм безопасной смены ключей (Grace Period / Key Rollover): при генерации нового ключа старый ключ переходит в статус `previousKey` с тайм-аутом жизни 20 секунд.
  2. Если входящий handshake не верифицируется текущим ключом, проверять его по `previousKey`.
  3. При успешном подключении на `previousKey` передавать клиенту защищенное сообщение о ротации ключа.
  4. Визуально блокировать (disable) кнопку регенерации ключа во время активного входящего рукопожатия (`isHandshaking == true`).
* **Системные сигналы и исключения:**
  - CryptoKit `CryptoKitError.authenticationFailure` (Authentication tag mismatch)
  - Сетевая ошибка `ECONNRESET` (Connection reset by peer, Code 54)
* **Контр-сценарий проверки:**
  1. Отправить пакет сопряжения с клиента на Mac с задержкой в 500 мс.
  2. На 200 мс нажать кнопку «Регенерировать QR» на Mac.
  3. **Ожидаемый результат:** Рукопожатие успешно завершается благодаря резервному окну валидации старого ключа, устройство появляется в списке сопряженных без ошибок.

---

### Сценарий 8: «Duplicate Window Spawning & Observer Leak» (Утечка окон и зомби-объектов)
* **Название риска:** Множественное открытие окон сопряжения и настроек при повторных кликах в меню или шорткатах (Cmd+P, Cmd+,).
* **Сценарий катастрофы (Worst-Case):** В `AirPasteApp.swift` метод `showPairingCode()` при каждом вызове создает новый `let window = NSWindow(...)` и присваивает `self.pairingWindow = window`. Если пользователь нажимает Cmd+P несколько раз, предыдущее окно теряет сильную ссылку контроллера, но остается в иерархии окон AppKit как окно-зомби (orphan window). В методе `openSettings()` регистрируется анонимный наблюдатель `NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification...)`. При каждом переоткрытии окна плодятся дубликаты наблюдателей, которые захватывают `self` и вызывают утечку контроллеров и памяти.
* **Защитный механизм:**
  1. Использовать строгий шаблон управления одиночными окнами (Singleton Window Controller):
     ```swift
     if let existingWindow = pairingWindow {
         existingWindow.makeKeyAndOrderFront(nil)
         NSApp.activate(ignoringOtherApps: true)
         return
     }
     ```
  2. Назначить окну делегат `NSWindowDelegate` с реализацией `windowWillClose(_:)`, где ссылки зануляются напрямую без создания анонимных замыканий в `NotificationCenter`.
  3. Установить флаг `window.isReleasedWhenClosed = false`.
* **Системные сигналы и исключения:**
  - AppKit warning: `_NSWindowOrderingRequestWithWindowNumber`
  - Рост числа `NSWindow` и `NSHostingController` в Xcode Instruments Allocations при каждом нажатии горячих клавиш.
* **Контр-сценарий проверки:**
  1. Нажать сочетание клавиш Cmd+P десять раз подряд с интервалом 100 мс.
  2. Проверить в Mission Control количество открытых окон сопряжения.
  3. **Ожидаемый результат:** На экране отображается ровно **одно** окно сопряжения, память не увеличивается, при закрытии окно корректно уничтожается.

---

### Сценарий 9: «SettingsCard Dynamic Type Collapse & Sidebar Trap» (Схлопывание верстки Настроек и ловушка сайдбара)
* **Название риска:** Схлопывание сайдбара в `NavigationSplitView`, поломка симметрии карточек и обрезка текстов при длинных локализациях и увеличенном шрифте.
* **Сценарий катастрофы (Worst-Case):** Карточка `SettingsCard` не имеет фиксатора `.frame(maxWidth: .infinity, alignment: .leading)`. Карточка с одиночным `Toggle` сжимается до размера переключателя (скриншот `SCR-20260912-typz.png`). В русской локализации заголовок «Синхронизация буфера обмена» длиннее английского «Clipboard Sync». При включении крупного шрифта Accessibility сайдбар `NavigationSplitView` с шириной `min: 170` сжимается, переключатели обрезаются за границей окна. Если пользователь случайно сдвинет разделитель влево, сайдбар схлопывается полностью. Так как в статус-бар приложении нет стандартной панели инструментов с кнопкой Sidebar Toggle, пользователь оказывается в **ловушке (Sidebar Trap)**: окно настроек навсегда остается без меню навигации, и вернуть его невозможно даже перезапуском.
* **Защитный механизм:**
  1. Для `SettingsCard` в базовом представлении жестко прописать:
     ```swift
     .frame(maxWidth: .infinity, alignment: .leading)
     ```
  2. В `NavigationSplitView` зафиксировать параметры колонок и полностью запретить интерактивное схлопывание сайдбара:
     `.navigationSplitViewStyle(.balanced)` и `.navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 240)`.
  3. Добавить скрытую кнопку или обработчик `Toggle Sidebar` в меню окна.
  4. Задать минимальные размеры окна: `.frame(minWidth: 620, minHeight: 480)`.
* **Системные сигналы и исключения:**
  - AutoLayout / LayoutEngine constraint conflicts в `os_log`
  - SwiftUI warning: `NavigationSplitView failed to restore column state`
* **Контр-сценарий проверки:**
  1. Запустить приложение с параметром языка `-AppleLanguages (ru)` и системным размером шрифта Dynamic Type = Extra Large.
  2. Открыть окно настроек.
  3. Попытаться перетащить границу сайдбара влево до полного скрытия.
  4. **Ожидаемый результат:** Сайдбар не схлопывается ниже 200 pt, все карточки имеют строго одинаковую ширину, текст не обрезается и переносится корректно.

---

### Сценарий 10: «Menu Tracking Event Loop Lock vs Finder Activation» (Залипание меню AppKit при вызове Finder)
* **Название риска:** Конфликт модального цикла отслеживания мыши `NSEventTrackingRunLoopMode` статус-меню с активацией внешнего окна Finder.
* **Сценарий катастрофы (Worst-Case):** Меню в macOS работает в закрытом модальном цикле `NSEventTrackingRunLoopMode`. Пользователь нажимает на пункт истории. Обработчик `HistoryMenuItemView` вызывает `NSWorkspace.shared.activateFileViewerSelecting([url])` **до** или одновременно с закрытием меню. Finder мгновенно перехватывает системный фокус ввода у `statusItem`. В результате событие отпускания кнопки мыши (`leftMouseUp`) доставляется уже в окно Finder, а не в `NSMenu`. Статус-меню AirPaste остается висеть поверх всех окон в полупрозрачном «залипшем» состоянии. Пользователь не может кликнуть ни по одной иконке в Menu Bar, пока принудительно не перезапустит Dock или процесс AirPaste.
* **Защитный механизм:**
  1. Строго соблюдать фазовый порядок завершения событий AppKit:
     - Шаг 1: Немедленно прервать отслеживание меню: `enclosingMenuItem?.menu?.cancelTracking()`.
     - Шаг 2: Отложить вызов Finder до возврата RunLoop в стандартный режим через `DispatchQueue.main.async`.
     - Шаг 3: Внутри асинхронного блока запускать фоновый запрос к Finder:
       ```swift
       enclosingMenuItem?.menu?.cancelTracking()
       DispatchQueue.main.async {
           DispatchQueue.global(qos: .userInitiated).async {
               NSWorkspace.shared.activateFileViewerSelecting([targetURL])
           }
       }
       ```
* **Системные сигналы и исключения:**
  - AppKit runloop stall log
  - WindowServer event tap drop warning: `Event tap timed out, disabled`
* **Контр-сценарий проверки:**
  1. Открыть меню AirPaste в Menu Bar.
  2. Быстрым двойным кликом нажать на файл в списке истории.
  3. **Ожидаемый результат:** Меню закрывается мгновенно (в течение 1 кадра, <16 мс), фокус плавно передается в Finder с выделением нужного файла, никаких артефактов полупрозрачных окон на экране не остается.

---

## 4. Сводная матрица отказов и превентивных мер

| # | Риск / Отказ | Первичный триггер | Системный сигнал | Защитный барьер |
|---|---|---|---|---|
| **1** | Dead File Path | Внешнее удаление файла до клика в меню | POSIX `ENOENT` (2), AppleEvent `-43` | Предварительный `checkResourceIsReachable`, отсев из истории, тактильный отклик |
| **2** | Finder IPC Hang | Зависший Finder (SMB/NFS hang) | AppleEvent `-1712` (`errAETimeout`) | Асинхронный вызов в `global(qos: .userInitiated)`, проверка `NSRunningApplication` |
| **3** | Bitmap OOM Spill | 100MP WebP через `NSBitmapImageRep` | Mach `EXC_RESOURCE`, `SIGKILL` | ImageIO C-API (`CGImageSourceCreateThumbnailAtIndex`), лимит RAM <= 10 МБ |
| **4** | Color Gamut Loss | Наивная конвертация в DeviceRGB | ColorSync `CS_INVALID_PROFILE` | Сохранение ICC-профиля / принудительный тегированный `sRGB` через ImageIO |
| **5** | Sandbox Drop | Сбой Bookmark при скрытом `try?` | POSIX `EACCES` (13), Cocoa `513` | Строгий `do-catch`, graceful fallback в локальный кэш контейнера |
| **6** | CoreImage Leak | `CIContext()` в `body` SwiftUI | `[MTLResourceAllocationFilter] warning` | Статический shared `CIContext`, генерация во ViewModel / `.task`, `@autoreleasepool` |
| **7** | Key Rotation Race | Клик «Обновить ключ» во время handshake | CryptoKit `authenticationFailure` | Grace-период (Key Rollover на 20 сек) для `previousKey`, блокировка кнопки |
| **8** | Window Spawning Leak | Повторные Cmd+P / Cmd+, клики | `_NSWindowOrderingRequest` leak | Singleton Window Controller, зануление ссылок в `windowWillClose` |
| **9** | SplitView Trap | Длинный текст, сужение сайдбара | SwiftUI Layout ambiguity warning | `.frame(maxWidth: .infinity)`, фиксированный сайдбар без схлопывания (min: 200) |
| **10** | RunLoop Event Lock | Клик по меню до вызова Finder | WindowServer event tap drop | `cancelTracking()` -> `main.async` -> фоновый `activateFileViewerSelecting` |

---

## 5. Выводы и рекомендации для Архитектора и Инженеров

1. **Для `ClipboardManager.swift`:**
   - Немедленно прекратить сохранять WebP-байты под именем `.jpg`.
   - Если входящий поток от Android — WebP, использовать быстрый ImageIO транскодер `CGImageSource` -> `CGImageDestination` в валидный JPEG (с маркером `0xFFD8` и sRGB профилем).
   - Заменить `try? data.write` на надежный `do-catch` с записью через временный staging файл и `.atomic`.

2. **Для `AirPasteApp.swift` и `HistoryMenuItemView.swift`:**
   - Разделить поведение клика: для текста — копирование в Pasteboard; для файлов и фото — проверка доступности пути и вызов `NSWorkspace.shared.activateFileViewerSelecting` строго после выхода из цикла отслеживания меню.
   - Обернуть открытие окон сопряжения и настроек в паттерн проверки существующего экземпляра (`makeKeyAndOrderFront`).

3. **Для `PairingView.swift`:**
   - Вынести `CIContext` в синглтон/статическую константу.
   - Генерировать QR-код асинхронно или мемоизировать в `@State`/ViewModel, убрав создание тяжелых объектов из `var body`.

4. **Для `SettingsView.swift`:**
   - Унифицировать ширину карточек через `.frame(maxWidth: .infinity, alignment: .leading)` в `SettingsCard`.
   - Заблокировать схлопывание сайдбара и завершить 100% локализацию ключей в `en.lproj` и `ru.lproj`.

---

## Self-Reflection Log: что конкретизировано

В ходе проведения Red-Team анализа и выполнения правила **Self-Refine**:
1. **Исключена «вода» и абстрактные формулировки:** Вместо общих фраз «Finder может заглючить» указаны конкретные AppleEvent коды ошибок (`-1712 errAETimeout`, `-600 procNotFound`, `-43 fnfErr`) и описан конфликт `NSEventTrackingRunLoopMode` с `WindowServer`.
2. **Точные расчеты потребления памяти (Proof-of-Flaw):** Для сценария OOM просчитан физический объем несжатого растра (12000x9000x4 байта = 432 МБ) и доказана неизбежность `SIGKILL` от Jetsam при использовании naive-подхода `image.tiffRepresentation`.
3. **Прямая интеграция исследований NotebookLM:** Подтверждена неэффективность устаревшего вызова `NSWorkspace.noteFileSystemChanged`, так как ядро VFS macOS автоматически генерирует `FSEvents` при атомарной записи на диск.
4. **Конкретизированы защитные API:** Вместо «сделать аккуратно» прописаны вызовы `CGImageSourceCreateThumbnailAtIndex`, `kCGImageSourceShouldCache: false`, `NSHapticFeedbackManager`, `startAccessingSecurityScopedResource` с блоком `defer`.
5. **Проверены требования к окнам:** Вскрыта скрытая архитектурная ошибка дублирования `NSWindow` при кликах на меню сопряжения и предложено решение через Singleton Window Controller.
