# Red-Team Audit (Proof-of-Flaw): Отказоустойчивость Android AppLogger и прямого перехвата буфера обмена
## Brainstorm Critic / Red-Teamer (Сессия 07, Раунд 1)

---

### Введение и парадигма Proof-of-Flaw

Главный принцип данного аудита: **«Всё, что может пойти не так в полевых условиях, обязательно пойдет не так»**. Мы категорически отвергаем предположения о «тепличных условиях» (чистая память, стабильный Wi-Fi, отзывчивый Main Thread, отсутствие сторонних агрессивных оптимизаторов памяти вроде Xiaomi MIUI Security Center).

Каждый сценарий ниже базируется на правиле **Proof-of-Flaw**: выявление конкретной системной уязвимости, моделирование наихудшего сценария краха (Worst-Case), описание защитного механизма с точным указанием сигналов ОС Linux / Android, пороговых значений и классов, а также воспроизводимый верификационный тест.

---

## NotebookLM Fact-Check & Citations

На основе верифицированных инженерных руководств и документации из базы знаний (NotebookLM ID `490913a1-7b80-4751-b92d-48920838537f`), зафиксированы следующие критические архитектурные требования:

1. **Кольцевые буферы и потребление памяти $O(1)$:**
   > *"Streaming buffers: Using small circular ring buffers (<2MB) keeps memory footprint O(1)."* [Source: bdcfd55b-65fa-4700-96f8-4d19df7ed2fb, Citations: 6]
   > *"Retaining full memory caches increases system memory pressure, leading the OS to kill background processes earlier. Setting background memory limits automatically trims cached objects while preserving weak references."* [Source: 54e49226-de92-4d99-a229-88ef785b6a6a, Citations: 8]
   *Применение к AirPaste:* Кольцевой буфер `AppLogger` в оперативной памяти должен иметь строгую верхнюю границу (500 записей, < 200 КБ), очищаться при системном сигнале `onTrimMemory()` и не хранить сильных ссылок на объекты контекста или `View`.

2. **Блокировки UI потока и дедлайны VSYNC (~16 мс):**
   > *"Running heavy operations, file I/O, or logging on the main thread delays frame rendering beyond the ~16ms VSYNC deadline, causing visible dropped frames and UI jank. Choreographer#doFrame shows when the UI thread calls Choreographer... BufferQueue overload results in extra input latency."* [Source: 94d793bb-807e-46b2-b392-6392a97453ec, Citations: 11, 12]
   *Применение к AirPaste:* Никакие дисковые операции логгера (`write()`, `flush()`, ротация) не имеют права выполняться в главном потоке или блокировать мониторы, с которыми конкурирует `MainActivity.kt`.

3. **Фоновые ограничения Doze Mode и вендорные убийцы процессов:**
   > *"Background workers executed via Jetpack WorkManager and CoroutineWorker will be restricted or killed on Android 12–15 unless explicitly elevated using setForegroundAsync() with an explicit foreground service type (e.g., FOREGROUND_SERVICE_TYPE_DATA_SYNC). Operating background sync or logging tasks during Doze Mode without holding a PARTIAL_WAKE_LOCK causes the CPU to go to sleep, freezing background execution. OEM battery killers (such as Xiaomi MIUI/HyperOS, Samsung OneUI, or PowerGenie) forcefully terminate background services regardless of standard Android constraints unless the app requests ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS."* [Source: bdcfd55b-65fa-4700-96f8-4d19df7ed2fb, Citations: 9]
   *Применение к AirPaste:* Логгер и сервис буфера обмена обязаны учитывать состояние глубокого сна Doze Mode, не накапливать взрывные очереди I/O и адаптироваться к вендорным блокировкам запуска Activity в MIUI/HyperOS.

4. **Атомарные двухфазные коммиты файлов и сохранение стектрейсов:**
   > *"AtomicFile: Final commit using android.util.AtomicFile with two-phase commit (temp file + atomic rename) prevents file corruption on unexpected power loss."* [Source: bdcfd55b-65fa-4700-96f8-4d19df7ed2fb, Citations: 10]
   > *"Pass throwable to Logger when logging errors. Omitting Throwable parameters when logging background exceptions strips the underlying stack trace, leaving error logs unactionable."* [Source: 54e49226-de92-4d99-a229-88ef785b6a6a, Citations: 16]
   *Применение к AirPaste:* Ротация логов и экспорт через `FileProvider` должны использовать атомарные снимки без гонок, а обработка `Throwable` должна извлекать стектрейс без удержания ссылок на упавшие объекты.

---

## 10 критических сценариев отказов и механизмов защиты (Proof-of-Flaw)

---

### Сценарий 1: Зависание `ClipboardReaderActivity` при прямом запуске из `OnPrimaryClipChangedListener` (Activity Storm & ANR Freeze)

* **Название риска:** Каскадный шторм прозрачных Activity и падение по системному таймауту ANR при задержке или блокировке `finish()`.
* **Сценарий катастрофы (Worst-Case):**
  В классе [`ClipboardSentinel.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ClipboardSentinel.kt) слушатель `OnPrimaryClipChangedListener` при каждом изменении буфера обмена вызывает `launchReader()`. Пользователь копирует текст, когда на переднем плане находится тяжелое приложение (например, игра на Unity или камера) либо защищенное системное окно ввода биометрии/PIN. Вызывается `startActivity(Intent(this, ClipboardReaderActivity::class.java).addFlags(FLAG_ACTIVITY_NEW_TASK))`.
  Окно `ClipboardReaderActivity` запускается в фоновом стеке задач, однако системный диспетчер `WindowManagerService` не передает ему фокус ввода (`onWindowFocusChanged(hasFocus = true)` не наступает из-за блокировки оконного стека). Если стороннее приложение или фоновый сервис повторно дергает буфер обмена 5–10 раз подряд, `ClipboardSentinel` порождает пачку не закрывшихся инстансов `ClipboardReaderActivity`. Если в этот момент `finish()` блокируется или задерживается в `ActivityManagerService` свыше 5000 мс, системный watchdog Android генерирует сигнал `Input dispatching timed out (Waiting because no window has focus)` с немедленным крахом процесса через `SIGQUIT`, сбросом стека в `/data/anr/traces.txt` и системным диалогом «AirPaste не отвечает».
* **Защитный механизм и системные сигналы/исключения:**
  1. **Атомарный Guard-флаг:** Внедрение статического `AtomicBoolean(false)` (`isReaderLaunching`). Повторные вызовы `launchReader()` мгновенно сбрасываются через `if (!isReaderLaunching.compareAndSet(false, true)) return`.
  2. **Временной Debounce:** Запрет повторного вызова `launchReader()` чаще одного раза в 500 мс (`lastLaunchTimestamp`).
  3. **Агрессивный системный Watchdog внутри Activity:** В [`ClipboardReaderActivity.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ClipboardReaderActivity.kt) сократить предохранительный таймаут с 500 мс до 250 мс: `Handler(Looper.getMainLooper()).postDelayed({ if (!isFinishing) finishAndRemoveTask() }, 250)`.
  4. **Гарантированный сброс флага:** В блоке `onDestroy()` обязательный сброс `isReaderLaunching.set(false)`.
  5. **Перехват исключений ОС:** Обработка `android.content.ActivityNotFoundException`, `android.os.TransactionTooLargeException` и `android.view.WindowManager.BadTokenException`.
* **Классы и пороговые значения:**
  - Классы: [`ClipboardSentinel`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ClipboardSentinel.kt), [`ClipboardReaderActivity`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ClipboardReaderActivity.kt), `java.util.concurrent.atomic.AtomicBoolean`, `android.os.Handler`.
  - Пороги: максимальное время удержания окна до принудительного `finishAndRemoveTask()` = 250 мс; лимит одновременных экземпляров Activity = строго 1; порог дебаунса = 500 мс.
* **Контр-сценарий проверки (Proof-of-Flaw):**
  На реальном устройстве сымитировать отказ фокусировки окна: свернуть приложение, открыть экран ввода пароля блокировки (`KeyguardManager.isKeyguardLocked = true`). Через `adb shell` вызвать пакетную генерацию 20 событий буфера обмена с интервалом 50 мс. Проверить через `adb shell dumpsys activity activities | grep ClipboardReaderActivity`, что в стеке создается ровно 1 экземпляр, процесс не получает ANR (`dumpsys dropbox --print | grep anr` чист), а окно самоуничтожается за 250 мс.

---

### Сценарий 2: Утечка памяти (Memory Leak) и деградация GC в кольцевом буфере `In-Memory Ring Buffer`

* **Название риска:** Удержание ссылок на `Context`, `View` или `Throwable.backtrace` в статическом кольцевом буфере с последующим исчерпанием Java Heap и аварийным завершением по `OutOfMemoryError` / `SIGKILL` от демона `lmkd`.
* **Сценарий катастрофы (Worst-Case):**
  При разработке `AppLogger` создается кольцевой буфер `ArrayDeque<LogEntry>` на 500 элементов. В погоне за деталями разработчики логируют ошибки через `AppLogger.e(TAG, "Binding failed", throwable)` или передают в лямбду контекстные объекты: `AppLogger.d(TAG) { "State: $binding, view: $rootView" }`.
  В Kotlin лямбды неявно захватывают внешнюю область видимости (ссылки на экземпляр `MainActivity`, Compose `CoroutineScope`, `AndroidComposeView`). Кроме того, `java.lang.Throwable` содержит нативный массив `backtrace`, удерживающий ссылки на все стековые фреймы и их аргументы.
  При 500 записях в буфере удерживаются десятки уничтоженных инстансов `MainActivity` после поворотов экрана или сворачивания. Размер занятой памяти Java Heap раздувается со штатных 35 МБ до предела процесса (256–512 МБ). Garbage Collector среды ART переходит в непрерывный режим Stop-The-World (паузы `CC GC` по 80–200 мс, вызывающие катастрофический UI Jank и пропуск кадров). Когда система испытывает дефицит памяти, демон ядра `lmkd` вычисляет высокий `oom_score_adj` и убивает фоновый сервис жестким сигналом `SIGKILL` (код 9).
* **Защитный механизм и системные сигналы/исключения:**
  1. **Принцип строгой изоляции данных (Data Immutability):** Структура `LogEntry` не имеет обобщенных полей `Any?` или ссылок на объекты Android. Поля строго примитивные: `val timestamp: Long`, `val level: LogLevel`, `val tag: String`, `val message: String`.
  2. **Немедленная дегенерация Throwable:** Если в метод логгера передается `Throwable`, он прямо в точке вызова форматируется в плоский усеченный `String` через `throwable.stackTraceToString().take(1500)`, после чего ссылка на `Throwable` немедленно обнуляется для сборщика мусора.
  3. **Лимит длины строки:** Защита от переполнения буфера огромными строками — обрезка любого сообщения: `message.take(1024)`.
  4. **Интеграция с `ComponentCallbacks2.onTrimMemory`:** При получении системных сигналов `TRIM_MEMORY_RUNNING_CRITICAL` или `TRIM_MEMORY_UI_HIDDEN` кольцевой буфер принудительно сжимается с 500 до 100 записей, освобождая до 80% аллоцированных массивов.
* **Классы и пороговые значения:**
  - Классы: `LogEntry`, `AppLogger`, `ComponentCallbacks2`, `android.app.ActivityManager`.
  - Пороги: размер буфера = 500 записей (в памяти < 250 КБ RAM); усечение стектрейса = 1500 символов; усечение строки сообщения = 1024 символа; лимит сжатия при `TRIM_MEMORY` = 100 записей.
* **Контр-сценарий проверки (Proof-of-Flaw):**
  Инструментальный тест: запустить `MainActivity`, выполнить 30 циклов конфигурационных изменений (поворот экрана через `adb shell setprop surface_flinger.force_refresh_rate 60` и смену ориентации), вызывая на каждом шаге `AppLogger.e("LeakTest", "Error with context", RuntimeException("Boom"))`. Снять Heap Dump через `adb shell am dumpheap com.example.airpaste /data/local/tmp/heap.hprof`. Открыть в Android Studio Memory Profiler: подтвердить отсутствие retained references на `MainActivity` со стороны `AppLogger`.

---

### Сценарий 3: Гонка потоков (Race Condition) и `ConcurrentModificationException` между сетевым клиентом и Compose UI

* **Название риска:** Нарушение целостности структур данных кольцевого буфера и немедленный краш UI-потока при одновременной записи логов из фонового сетевого пула (`Dispatchers.IO`) и отрисовке в Compose `LazyColumn`.
* **Сценарий катастрофы (Worst-Case):**
  Сетевые клиенты ([`NetworkClient.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/NetworkClient.kt), [`WebRTCSignalingClient.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/WebRTCSignalingClient.kt)) и слушатели сокетов бомбардируют `AppLogger` событиями рукопожатий и чанков со скоростью до 200 вызовов/сек в пуле потоков `Dispatchers.IO`. В этот же момент пользователь в [`MainActivity.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/MainActivity.kt) нажимает «Просмотр логов».
  Компонент Compose `LazyColumn` итерируется по коллекции логов в главном потоке (`Dispatchers.Main`). Если буфер использует несинхронизированный `ArrayDeque` или разделяемый `ArrayList`, в UI потоке немедленно выбрасывается `java.util.ConcurrentModificationException` либо `java.lang.IndexOutOfBoundsException` (если `head` и `tail` циклического массива смещаются во время итерации). Приложение мгновенно падает с Uncaught Exception. Если же разработчики пытаются повесить грубый `synchronized(this)` на весь логгер, поток Compose блокируется на время ожидания фоновой синхронизации, вызывая пропуск VSYNC-кадров (более 16 мс) и фриз экрана.
* **Защитный механизм и системные сигналы/исключения:**
  1. **Гранулярная блокировка Read/Write:** Использование `java.util.concurrent.locks.ReentrantReadWriteLock`. Запись нового элемента (`writeLock`) удерживает лок только на время операции вставки в массив (< 2 микросекунд): `writeLock.withLock { buffer.add(entry) }`.
  2. **Snapshot-изоляция для UI:** Метод чтения `AppLogger.getSnapshot(): List<LogEntry>` выполняется под `readLock.withLock` и возвращает **неизменяемую копию** (`List.copyOf(buffer)` или `buffer.toList()`).
  3. **Дебаунс обновления UI в Compose:** UI подписывается не на каждое единичное событие, а на `StateFlow<List<LogEntry>>` с троттлингом через `flow.sample(250.milliseconds)` в корутине `LaunchedEffect`, что гарантирует не более 4 перерисовок в секунду и исключает recomposition storm.
  4. **Полная изоляция дискового ввода-вывода:** Поток дисковой записи вынесен в отдельный `LinkedBlockingQueue`, благодаря чему локи кольцевого буфера никогда не пересекаются с системными вызовами ядра `write()` / `fsync()`.
* **Классы и пороговые значения:**
  - Классы: `java.util.concurrent.locks.ReentrantReadWriteLock`, `kotlinx.coroutines.flow.StateFlow`, `kotlinx.coroutines.flow.sample`.
  - Пороги: время удержания `writeLock` < 5 микросекунд; период обновления snapshot UI = 250 мс; лимит элементов снимка = 500.
* **Контр-сценарий проверки (Proof-of-Flaw):**
  Многопоточный стресс-тест в среде Robolectric / JUnit: 16 параллельных корутин на `Dispatchers.IO` в течение 10 секунд записывают по 10 000 сообщений каждая (суммарно 160 000 вызовов `AppLogger.d()`). Одновременно 4 потока непрерывно дергают `AppLogger.getSnapshot()` и итерируются по результату. Критерий успеха: 0 исключений `ConcurrentModificationException`, 0 deadlock, среднее время отклика `getSnapshot()` < 1.5 мс.

---

### Сценарий 4: Переполнение дискового пространства (Disk Full / `Errno 28 ENOSPC`) и циклическая рекурсия логгера

* **Название риска:** Бесконечная рекурсия `IOException`, зацикливание потока логирования и 100% загрузка ядер CPU при нулевом свободном месте на диске устройства.
* **Сценарий катастрофы (Worst-Case):**
  На пользовательском смартфоне заканчивается свободная флеш-память (0 байт свободного места в разделе `/data`). Фоновый исполнитель дискового синка `FileRollingSink` пытается выполнить `FileOutputStream.write()` или ротацию файла через `file.renameTo(oldFile)`.
  Ядро Linux блокирует системный вызов и возвращает ошибку `java.io.IOException: write failed: ENOSPC (No space left on device)`.
  Если логгер перехватывает этот `IOException` и в блоке `catch` наивно пытается залогировать сам себя: `catch (e: IOException) { AppLogger.e("FileSink", "Failed to write log", e) }`, возникает **катастрофическая рекурсивная петля**: попытка записать лог об ошибке диска вызывает новую ошибку диска, которая снова вызывает логгер. Поток дискового писателя моментально утилизирует процессорное ядро на 100%, очередь задач `LinkedBlockingQueue` переполняется сотнями тысяч сообщений, потребляя всю доступную память, и процесс аварийно завершается либо по `OutOfMemoryError`, либо прибивается системой по перегреву/Watchdog батареи.
* **Защитный механизм и системные сигналы/исключения:**
  1. **Strict Internal Logging Barrier:** Внутренние компоненты файлового синка логгера **ни при каких обстоятельствах не вызывают методы `AppLogger`**. Любые внутренние ошибки синка направляются напрямую и исключительно в нативный `android.util.Log.e(TAG, "...", e)`.
  2. **Дисковый Circuit Breaker (Автоматический предохранитель):** При возникновении первого же исключения `IOException` с сообщением `ENOSPC` (или проверке `context.filesDir.usableSpace < 10 * 1024 * 1024L` — 10 МБ), дисковый синк переходит в статус `CIRCUIT_OPEN` (отключен).
  3. **Очистка очереди при аварии:** При переходе в `CIRCUIT_OPEN` очередь сообщений на запись сбрасывается (`queue.clear()`), чтобы предотвратить утечку RAM.
  4. **Backoff-таймер восстановления:** Запись на диск приостанавливается на 60 секунд. По истечении таймера проверяется свободное место: если `usableSpace >= 10 МБ`, синк возобновляет работу, иначе период ожидания удваивается (экспоненциальный backoff).
* **Классы и пороговые значения:**
  - Классы: `java.io.FileOutputStream`, `java.io.File`, `android.system.OsConstants.ENOSPC`, `android.util.Log`.
  - Пороги: минимальный порог доступного места для записи = 10 МБ (`10 * 1024 * 1024L`); задержка повторной попытки = 60 секунд; лимит внутренней очереди сброса = 1000 элементов с отбрасыванием старых (`DiscardOldestPolicy`).
* **Контр-сценарий проверки (Proof-of-Flaw):**
  Тест с мокированием файловой системы или созданием фиктивного заполненного файла: направить путь вывода логгера в файл, в котором искусственно возбуждается `IOException("write failed: ENOSPC (No space left on device)")`. Подать в логгер пачку из 5 000 сообщений. Убедиться, что: 1) Рекурсия не возникает; 2) Очередь не растет; 3) Логи продолжают успешно попадать в `In-Memory Ring Buffer` и `android.util.Log`; 4) Процесс сохраняет стабильное потребление CPU < 1%.

---

### Сценарий 5: Исчерпание файловых дескрипторов (`EMFILE: Too many open files`) и OOM при интенсивной передаче файлов (Chunk Flood)

* **Название риска:** Утечка нативных файловых дескрипторов ядра Linux (FD Exhaustion) и блокировка сетевых сокетов при пакетной отправке медиа-файлов и спаме в логгер.
* **Сценарий катастрофы (Worst-Case):**
  Пользователь выбирает в галерее 50 фотографий/видео и делится ими через AirPaste (`ShareActivity`). В сервисе [`SentinelService.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/SentinelService.kt) цикл `for (u in uris)` запускает параллельную отправку файлов. Для каждого URI вызываются `copyUriToCache` и `networkClient.sendFileStream`.
  Если при этом:
  1) Файл-логгер на каждую операцию или чанк открывает и закрывает поток `FileOutputStream(logFile, true)` вместо удержания единого канала;
  2) В `copyUriToCache` или `contentResolver.openInputStream` при возникновении сетевого сбоя дескриптор не освобождается немедленно;
  3) Логгер фиксирует каждый 32 КБ чанк, генерируя десятки тысяч дисковых событий;
  Процесс Android быстро исчерпывает системный лимит файловых дескрипторов (в Linux Android лимит `ulimit -n` для процесса приложения составляет **1024 FD**). Как только лимит достигнут, любой системный вызов `socket()`, `open()` или чтение `SharedPreferences` выбрасывает критическую ошибку `java.io.IOException: open failed: EMFILE (Too many open files)`. Все открытые сокеты WebRTC и TCP падают, передача файлов полностью разрушается, а приложение аварийно падает.
* **Защитный механизм и системные сигналы/исключения:**
  1. **Синглтон открытого дескриптора логгера:** Файловый синк логгера открывает `FileOutputStream` ровно один раз при инициализации и держит постоянный буферизованный писатель `BufferedWriter(FileWriter(..., true), 16384)`. Дескриптор закрывается только при ротации или уничтожении процесса.
  2. **Строгий троттлинг чанков (Anti-Flood Rule):** В [`SentinelService.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/SentinelService.kt) и `NetworkClient.kt` категорически запрещено логировать прогресс по чанкам. Логирование прогресса передачи файла разрешено строго с троттлингом: не чаще 1 раза в 1000 мс или по квантам 25% / 50% / 75% / 100%.
  3. **Последовательная очередь отправки (Sequential Queue):** Пакетная отправка списка URI должна выполняться строго последовательно через корутинный `Mutex` или `Channel(capacity = 1)`, запрещая одновременное открытие более 1 файлового стрима.
  4. **Гарантированное закрытие дескрипторов:** Применение идиомы Kotlin `.use { ... }` для всех экземпляров `ParcelFileDescriptor`, `InputStream`, `OutputStream`.
* **Классы и пороговые значения:**
  - Классы: `java.io.BufferedWriter`, `android.os.ParcelFileDescriptor`, `kotlinx.coroutines.sync.Mutex`, `android.system.OsConstants.EMFILE`.
  - Пороги: максимальное число удерживаемых файловых дескрипторов логгером = строго 1; размер буфера записи = 16 КБ; троттлинг логов прогресса = 1000 мс; лимит параллельных файлов на передачу = 1.
* **Контр-сценарий проверки (Proof-of-Flaw):**
  Инструментальный тест передачи: отправить пакет из 100 файлов через `ShareActivity`. В цикле передачи каждые 100 мс опрашивать количество открытых FD процесса через чтение псевдофайловой системы: `File("/proc/self/fd").listFiles()?.size ?: 0`. Подтвердить, что суммарное количество FD процесса стабильно держится в диапазоне 45–65 штук и не нарастает в процессе передачи 100 файлов.

---

### Сценарий 6: Утечка паролей и чувствительных данных через буфер обмена (`ClipDescription.EXTRA_IS_SENSITIVE`)

* **Название риска:** Компрометация мастер-паролей, одноразовых кодов авторизации (OTP) и конфиденциальных токенов через системный логгер и незащищенный сетевой канал.
* **Сценарий катастрофы (Worst-Case):**
  Пользователь копирует мастер-пароль из менеджера паролей (1Password, Bitwarden, KeePassDX) или SMS-код подтверждения банка. Начиная с Android 13 (API 33), менеджеры паролей помечают такие клипы системным флагом `ClipDescription.EXTRA_IS_SENSITIVE = true`.
  Если в `ClipboardSentinel` или [`ClipboardReaderActivity.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ClipboardReaderActivity.kt) проверка этого флага отсутствует или обойдена, и текст буфера напрямую передается в `AppLogger.i("Clipboard", "Captured: $text")`, пароль сохраняется в открытом виде:
  1) В файле `context.filesDir/logs/airpaste.log` на накопителе устройства;
  2) В `In-Memory Ring Buffer`, отображаемом на экране диагностики в `MainActivity`;
  3) В системном логкате через `android.util.Log`.
  При экспорте логов через «Поделиться логами» или доступе вредоносных приложений с правом бэкапа происходит утечка критических секретов пользователя (уязвимость класса CWE-532: Insertion of Sensitive Information into Log File).
* **Защитный механизм и системные сигналы/исключения:**
  1. **Strict Sensitive Metadata Filter:** В [`ClipboardReaderActivity.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ClipboardReaderActivity.kt) перед чтением данных выполняется тройная проверка:
     ```kotlin
     val desc = clipData.description
     val isSensitive = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
         desc.extras?.getBoolean(ClipDescription.EXTRA_IS_SENSITIVE) == true ||
         desc.extras?.getBoolean("android.content.extra.IS_SENSITIVE") == true
     } else false
     val isDoNotCopy = if (Build.VERSION.SDK_INT >= 34) {
         desc.extras?.getBoolean("android.content.extra.DO_NOT_COPY") == true
     } else false
     ```
  2. **Немедленное прерывание:** Если `isSensitive || isDoNotCopy == true`, чтение текста и сетевая передача **немедленно блокируются**.
  3. **Zero-Trace Sanitization в AppLogger:** Категорический запрет логирования полного текста буфера обмена в любых ситуациях! В лог разрешено писать исключительно метаданные:
     `AppLogger.i(TAG) { "Clipboard text read: length=${text.length}, hash=${sha256(text).take(8)}" }`.
  4. При обнаружении чувствительного клипа пишется только предупреждение: `AppLogger.w(TAG) { "Sensitive clipboard content detected (flag set), synchronization suppressed" }`.
* **Классы и пороговые значения:**
  - Классы: `android.content.ClipDescription`, `android.content.ClipData`, `com.example.airpaste.ClipboardReaderActivity`, `com.example.airpaste.AppLogger`.
  - Пороги: допустимая длина открытого текста в логе = строго 0 символов; уровень логирования события пропуска = `WARN`.
* **Контр-сценарий проверки (Proof-of-Flaw):**
  Unit/UI-тест: программно создать `ClipData` со строкой `"SecretMasterPassword123!"`, выставить в `extras` Bundle ключ `ClipDescription.EXTRA_IS_SENSITIVE = true`. Передать в пайплайн `ClipboardReaderActivity`. Проверить: 1) Broadcast `ACTION_CLIPBOARD_DATA` не отправлен; 2) Поиск подстроки `"SecretMasterPassword"` по кольцевому буферу и файлу `airpaste.log` возвращает 0 совпадений.

---

### Сценарий 7: Блокировка фонового запуска Activity в Xiaomi MIUI / HyperOS (`OP_BACKGROUND_START_ACTIVITY`)

* **Название риска:** Тихий отказ синхронизации буфера обмена на смартфонах Xiaomi/Redmi/POCO из-за специфичного вендорного ограничения `AppOps` без выброса исключений.
* **Сценарий катастрофы (Worst-Case):**
  В оболочках MIUI 12, 13, 14 и Xiaomi HyperOS внедрена проприетарная подсистема безопасности Security Center (`com.miui.securitycenter`). Помимо стандартных разрешений Android, она контролирует скрытый параметр: **«Отображать всплывающие окна в фоновом режиме»** (внутренний код операции `AppOpsManager.OP_BACKGROUND_START_ACTIVITY` / MIUI custom op `10021`).
  Для любых сторонних приложений, установленных через APK или не из Mi Store, это разрешение по умолчанию находится в состоянии `MODE_IGNORED` или `MODE_ERRORED`.
  Когда `ClipboardSentinel` пытается запустить `startActivity(Intent(this, ClipboardReaderActivity::class.java))`, системный сервис Xiaomi `MiuiSecurityManagerService` молча перехватывает намерение. **Никакого `SecurityException` в коде не возникает**, метод `startActivity()` успешно отрабатывает, но Activity физически не создается на дисплее (`onCreate` не вызывается).
  В результате передача текста полностью умирает, а пользователь и разработчик не получают никаких системных ошибок в логах.
* **Защитный механизм и системные сигналы/исключения:**
  1. **Ранняя диагностика вендорного AppOp:** В [`MainActivity.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/MainActivity.kt) при запуске на устройствах Xiaomi (проверка `Build.MANUFACTURER.contains("Xiaomi")`) через Reflection проверяется статус операции 10021 в `AppOpsManager`.
  2. **Интерактивный мастер решения (Xiaomi Setup Wizard):** Если операция заблокирована, пользователю отображается высокоприоритетная карточка с прямой навигацией в окно разрешений Xiaomi:
     `Intent("miui.intent.action.APP_PERM_EDITOR").apply { setClassName("com.miui.securitycenter", "com.miui.permcenter.permissions.PermissionsEditorActivity"); putExtra("extra_pkgname", packageName) }`.
  3. **Архитектурный Fallback на `TYPE_APPLICATION_OVERLAY`:** Если у приложения есть разрешение «Поверх других окон» (`Settings.canDrawOverlays(context) == true`), а Activity заблокирована вендором, чтение буфера осуществляется через микроскопический (1x1 пиксель), полностью прозрачный оверлей `WindowManager.addView()` напрямую из `ClipboardSentinel`. Оверлей запрашивает фокус ввода на 50 мс, выполняет `clipboardManager.getPrimaryClip()` и немедленно удаляется через `removeView()`, обходя ограничение на запуск Activity!
* **Классы и пороговые значения:**
  - Классы: `android.app.AppOpsManager`, `android.view.WindowManager`, `com.example.airpaste.MainActivity`, `com.example.airpaste.ClipboardSentinel`.
  - Коды операций: Xiaomi AppOp = 10021 (`OP_BACKGROUND_START_ACTIVITY`), время жизни оверлея-ловушки = 100 мс.
* **Контр-сценарий проверки (Proof-of-Flaw):**
  На реальном устройстве Xiaomi принудительно заблокировать всплывающие окна через ADB:
  `adb shell cmd appops set com.example.airpaste 10021 deny`.
  Скопировать текст в Telegram. Зафиксировать в логгере срабатывание фоллбэка оверлея: `AppLogger.w("Sentinel", "Activity launch suppressed by MIUI, using overlay focus fallback")` и подтвердить успешную отправку текста на Mac.

---

### Сценарий 8: Зацикливание буфера обмена (Infinite Ping-Pong Echo Loop) между Mac и Android

* **Название риска:** Бесконечная взаимная ретрансляция скопированного текста между устройствами с лавинообразным сетевым трафиком, перегревом CPU и разрядом батареи.
* **Сценарий катастрофы (Worst-Case):**
  Пользователь на Mac копирует текст `"Hello World"`. Приложение AirPaste на Mac пересылает его на Android по локальной сети.
  Сервис [`SentinelService.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/SentinelService.kt) на Android принимает данные и записывает их в локальный системный буфер: `clipboardManager.setPrimaryClip(...)`.
  В ту же миллисекунду система Android возбуждает системный сигнал `OnPrimaryClipChangedListener`.
  Служба `ClipboardSentinel` перехватывает изменение, полагая, что пользователь только что скопировал текст на телефоне, запускает `ClipboardReaderActivity`, считывает `"Hello World"` и через `NetworkClient` отсылает его обратно на Mac!
  Сервер на Mac получает текст, записывает его в свой NSPasteboard, генерирует событие изменения и отсылает обратно на Android.
  Возникает самоподдерживающаяся замкнутая сетевая петля (до 50 циклов пересылки в секунду). За 15 минут работы процессор разогревается до троттлинга, аккумулятор теряет 20% заряда, а лог-файл забивается гигабайтами сообщений и ротируется сотни раз, выжигая ресурс флеш-памяти.
* **Защитный механизм и системные сигналы/исключения:**
  1. **Двухфазное эхо-подавление (Dual-Phase Echo Suppression):**
     - *Фаза А (Атомарный флаг локальной записи):* Перед записью полученного с Mac текста в буфер выставляется флаг: `isWritingFromRemote.set(true)`. В слушателе `ClipboardSentinel.onPrimaryClipChanged`:
       ```kotlin
       if (isWritingFromRemote.compareAndSet(true, false)) {
           AppLogger.d(TAG) { "Suppressing primary clip change triggered by remote sync" }
           return
       }
       ```
     - *Фаза Б (Кольцевой фильтр хэшей недавних входящих сообщений):* Создается LRU/Ring-буфер на 16 последних хэшей `RecentIncomingHashes` со временем жизни (TTL) 5000 мс. При получении текста от Mac его SHA-256 хэш помещается в буфер.
  2. **Проверка в `ClipboardReaderActivity`:** Перед отправкой прочитанного текста вычисляется `currentHash = sha256(text)`. Если `RecentIncomingHashes.contains(currentHash)`, отправка немедленно глушится:
     `AppLogger.i(TAG) { "Echo loop detected for payload hash: ${currentHash.take(8)}, aborting transmission" }`.
* **Классы и пороговые значения:**
  - Классы: `java.security.MessageDigest`, `java.util.concurrent.atomic.AtomicBoolean`, `com.example.airpaste.SentinelService`, `com.example.airpaste.ClipboardSentinel`.
  - Пороги: емкость буфера хэшей = 16 элементов; TTL жизни хэша = 5000 мс; лимит частоты передачи одного и того же хэша = 1 раз в 10 секунд.
* **Контр-сценарий проверки (Proof-of-Flaw):**
  Интеграционный тест: отправить через mock-сокет Mac на Android строку `"EchoTestPayload"`. Android принимает ее и выполняет `setPrimaryClip()`. Проверить по сетевому дампу (tcpdump/Wireshark) и логам `NetworkClient`, что в обратном направлении (Android -> Mac) не ушло ни одного TCP/UDP пакета с этим текстом, а в `AppLogger` зафиксирована запись о подавлении эха.

---

### Сценарий 9: Сбой ротации файлов логов (`AccessDeniedException` / `FileLock`) при конкурентном чтении через `FileProvider`

* **Название риска:** Повреждение лог-файла, падение фонового потока записи или сбой экспорта в Share Sheet из-за файловой блокировки во время ротации.
* **Сценарий катастрофы (Worst-Case):**
  Пользователь нажимает «Поделиться логами» в UI [`MainActivity.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/MainActivity.kt). Система через `FileProvider.getUriForFile` предоставляет доступ к файлу `context.filesDir/logs/airpaste.log` внешнему приложению (например, Gmail или Telegram).
  Приложение-получатель открывает системный поток на чтение через `ContentResolver.openInputStream(uri)`.
  В этот же момент фоновый сервис AirPaste активно передает данные и генерирует новые логи. Размер файла `airpaste.log` перешагивает порог 2 МБ, и фоновый поток `AppLogger` пытается выполнить ротацию:
  `val success = logFile.renameTo(oldLogFile)`.
  В операционной системе Android/Linux вызов `renameTo()` для файла, удерживаемого открытым дескриптором другого процесса (или стороннего приложения), либо возвращает `false`, либо переводит дескриптор стороннего приложения в состояние отсечения (`EBUSY` / `Stale file handle`).
  В результате:
  1) Ротация проваливается, `airpaste.log` продолжает бесконтрольно расти до десятков мегабайт;
  2) Приложение-получатель логов зависает или отправляет поврежденный пустой файл размером 0 байт;
  3) Фоновый поток логгера падает с `java.nio.file.AccessDeniedException`.
* **Защитный механизм и системные сигналы/исключения:**
  1. **Изоляция экспорта через снапшот (Atomic Snapshot Copy):** Прямой доступ к рабочему файлу `airpaste.log` через `FileProvider` **категорически запрещен**.
  2. **Метод создания снимка:** При нажатии кнопки «Поделиться логами» вызывается `AppLogger.prepareExportSnapshot(context): Uri`:
     - Во временном каталоге кэша `context.cacheDir/log_exports` создается файл `airpaste_log_snapshot_${System.currentTimeMillis()}.log`.
     - Под защитой внутреннего мьютекса ротатора содержимое `airpaste.log.old` (если есть) и текущего `airpaste.log` последовательно копируются в снапшот за 10–20 мс через `FileChannel.transferTo()`.
     - Внешнему приложению через `FileProvider` отдается URI **только временного неизменяемого снапшота**.
  3. **Автоматическая ротация с использованием `android.util.AtomicFile`:** Внутренняя ротация выполняется через двухфазный коммит: временный файл создается и атомарно переименовывается без риска потери данных.
  4. **Очистка старых снапшотов:** Все файлы в `context.cacheDir/log_exports` старше 24 часов удаляются при каждом старте приложения.
* **Классы и пороговые значения:**
  - Классы: `androidx.core.content.FileProvider`, `android.util.AtomicFile`, `java.nio.channels.FileChannel`, `com.example.airpaste.AppLogger`.
  - Пороги: лимит размера рабочего лога = 2 МБ (суммарно с архивом 4 МБ); время жизни временных снапшотов экспорта = 24 часа; время блокировки при копировании в снапшот < 25 мс.
* **Контр-сценарий проверки (Proof-of-Flaw):**
  Тест конкурентного доступа: программно открыть `FileInputStream` к файлу `airpaste.log` и удерживать его открытым без закрытия. В фоновом потоке запустить запись 3 МБ логов, форсируя ротацию. Убедиться, что: 1) Ротация не завершается исключением; 2) Вызов `prepareExportSnapshot` формирует целостный валидный файл с корректными заголовками и полным текстом логов.

---

### Сценарий 10: Блокировка Doze Mode и взрывной шторм ввода-вывода (Burst I/O Spike) фоновой очереди логгера

* **Название риска:** Лавинообразный сброс накопившихся за время глубокого сна логов с фризом UI (`Choreographer: Skipped frames`) и пробоем лимита батареи при выходе из Doze Mode.
* **Сценарий катастрофы (Worst-Case):**
  Смартфон находится на столе с выключенным экраном ночью (глубокий сон Doze Mode: `PowerManager.isDeviceIdleMode == true`). Центральный процессор периодически усыпляется ядром. Сетевой стек замораживается.
  В это время фоновые компоненты (mDNS watcher, попытки переподключения сокетов) продолжают периодически генерировать события. Если фоновый логгер складывает их в неограниченную очередь в памяти (`ConcurrentLinkedQueue`), за 6–8 часов глубокого сна накапливается 15 000–30 000 событий.
  В момент, когда пользователь берет смартфон в руки и включает экран, ОС Android выходит из Doze Mode. Поток логгера просыпается и единовременно обрушивает на контроллер flash-памяти накопившуюся лавину дисковых операций записи (`fsync`), вызывая непрерывную дисковую активность на протяжении 3–5 секунд.
  Системный диспетчер `SurfaceFlinger` и `Choreographer` не могут получить доступ к ресурсам, вызывая пропуск свыше 100 кадров анимации разблокировки (`Choreographer: Skipped 142 frames! The application may be doing too much work on its main thread`). Пользователь видит зависший черный экран разблокировки, а системный сервер фиксирует чрезмерное энергопотребление в фоне.
* **Защитный механизм и системные сигналы/исключения:**
  1. **Адаптивный фильтр уровня в Doze Mode:** Регистрация системного приемника `BroadcastReceiver` на сигнал `PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED`.
     - При переходе устройства в Doze Mode (`isDeviceIdleMode == true`): логгер **принудительно повышает порог фильтрации до `LogLevel.WARN`**. Все события уровней `DEBUG` и `INFO` мгновенно отбрасываются в точке вызова без аллокации строк и без постановки в очередь!
     - При выходе из Doze Mode восстанавливается пользовательский порог логирования (`INFO` или `DEBUG`).
  2. **Ограниченная очередь с политикой вытеснения (Bounded Queue):** Буфер входящих сообщений на диск строится на базе `java.util.concurrent.ArrayBlockingQueue` строго фиксированного размера (не более 250 записей) с обработчиком `ThreadPoolExecutor.DiscardOldestPolicy`.
  3. **Пакетный сброс (Batched Flush):** Запись на диск выполняется пакетами не чаще одного раза в 3 секунды порциями по 8–16 КБ, что предотвращает импульсную перегрузку дискового контроллера.
* **Классы и пороговые значения:**
  - Классы: `android.os.PowerManager`, `java.util.concurrent.ArrayBlockingQueue`, `java.util.concurrent.ThreadPoolExecutor.DiscardOldestPolicy`.
  - Пороги: емкость фоновой очереди = строго 250 элементов; интервал дискового батчинга = 3000 мс; фильтр в режиме Doze = только `WARN` и `ERROR`.
* **Контр-сценарий проверки (Proof-of-Flaw):**
  Эмуляция Doze Mode через ADB на реальном устройстве:
  `adb shell dumpsys battery unplug`
  `adb shell dumpsys deviceidle force-idle`
  В течение 5 минут сгенерировать 50 000 вызовов `AppLogger.d("DozeTest") { "Payload" }`.
  Затем выполнить пробуждение: `adb shell dumpsys deviceidle unforce`.
  Проверить через `adb logcat -s Choreographer`: количество пропущенных кадров при пробуждении должно быть равным 0, а размер очереди логгера не должен превышать 250 записей.

---

## Сводная матрица отказоустойчивости (Failure Mode & Defense Matrix)

| № | Сценарий сбоя | Корневая уязвимость | Системный сигнал / Исключение | Защитный механизм (Fail-Safe) | Пороговый лимит |
|---|---|---|---|---|---|
| 1 | **Activity Storm & ANR** | Зависание `finish()` при запуске Reader Activity | `ANR (SIGQUIT)`, `Input dispatching timed out` | `AtomicBoolean` Guard, таймаут 250 мс, дебаунс 500 мс | Макс. 1 Activity, таймаут 250 мс |
| 2 | **Memory Leak в буфере** | Захват `Context`/`View`/`backtrace` в `ArrayDeque` | `OutOfMemoryError`, `SIGKILL (lmkd)` | Строгие плоские `LogEntry`, обрезка стектрейса, `onTrimMemory` | Буфер 500 записей (<250 КБ RAM) |
| 3 | **Race Condition в UI** | Конкуренция фонового сетевого ввода и Compose UI | `ConcurrentModificationException` | `ReentrantReadWriteLock`, snapshot для UI, sample 250ms | Удержание лока < 5 мкс, UI sample 250 мс |
| 4 | **Disk Full (0 байт)** | Рекурсивный вызов логгера при отказе диска | `IOException: ENOSPC (Errno 28)` | Circuit Breaker, запрет самологирования, сброс очереди | Отключение при < 10 МБ свободного места |
| 5 | **FD Exhaustion** | Утечка дескрипторов при чанк-спаме файлов | `IOException: EMFILE (Errno 24)` | Синглтон дескриптора логгера, последовательная очередь файлов | 1 открытый FD логгера, троттлинг 1000 мс |
| 6 | **Утечка паролей** | Логирование клипов из Bitwarden/1Password | CWE-532, компрометация учетных данных | Фильтр `EXTRA_IS_SENSITIVE`, Zero-Trace санитизация | 0 символов чувствительного текста в логе |
| 7 | **Блокировка MIUI** | Ограничение фонового старта Activity в MIUI | `AppOps OP_BACKGROUND_START_ACTIVITY` | Reflection проверка AppOp 10021, fallback на Overlay | 100 мс время жизни overlay-ловушки |
| 8 | **Ping-Pong Loop** | Взаимное эхо буфера между Mac и Android | Шторм сети, перегрев CPU, разряд батареи | Флаг локальной записи, SHA-256 LRU кольцо недавних хэшей | Кэш 16 хэшей, TTL 5000 мс |
| 9 | **Сбой ротации лога** | Конкуренция ротации и Share через FileProvider | `AccessDeniedException`, повреждение экспорта | Экспорт строго через временный Snapshot-файл в кэше | Лимит лога 2 МБ, TTL снимка 24 часа |
| 10 | **Doze Burst Spike** | Накопление очереди логов за время глубокого сна | I/O Storm при выходе из Doze, пропуск кадров | Переключение в `WARN` в Doze, `ArrayBlockingQueue(250)` | Очередь макс. 250 шт., батч 3000 мс |

---

## Архитектурные требования к реализации `AppLogger.kt` и пайплайна

1. **Многоуровневый синглтон с тремя приёмниками (Multi-Sink Architecture):**
   - `LogcatSink`: прямое зеркалирование в `android.util.Log` с ленивой конкатенацией строк.
   - `RingBufferSink`: потокобезопасный `ArrayDeque<LogEntry>` под `ReentrantReadWriteLock` фиксированной емкости 500 записей.
   - `FileRollingSink`: выделенный фоновый поток-писатель с `ArrayBlockingQueue(250)`, дисковым лимитом 2 МБ (плюс `airpaste.log.old`, суммарно не более 4 МБ) и защитой Circuit Breaker при `ENOSPC`.
2. **Ликвидация `LogcatWatcher.kt` и нативный триггер:**
   - Полное удаление класса [`LogcatWatcher.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/LogcatWatcher.kt), убирающее дочерние процессы `logcat`, shell-парсинг и зависимость от привилегии `READ_LOGS`.
   - Прямой вызов `launchReader()` из `ClipboardSentinel.onPrimaryClipChanged()` с защитным флагом `AtomicBoolean` и дебаунсом 500 мс.
3. **Санитизация и Privacy-First:**
   - Никаких секретных ключей сопряжения AES-256 и полных текстов буфера обмена в логах.
   - Полное игнорирование клипов с `ClipDescription.EXTRA_IS_SENSITIVE == true`.

---

## Self-Reflection Log: что конкретизировано

В процессе самопроверки и доработки черновика аудита были устранены общие формулировки и внесены следующие строгие технические конкретизации:
1. **Замена абстрактного описания ошибок на точные сигналы ОС и исключения:**
   - Вместо «приложение зависнет» указан системный сбой `Input dispatching timed out` с сигналом ядра `SIGQUIT`, созданием дампа `/data/anr/traces.txt` и порогом ANR 5000 мс.
   - Вместо «закончится память на диске» указан системный код ошибки ядра Linux `Errno 28 ENOSPC` и исключение `java.io.IOException: write failed: ENOSPC`.
   - Вместо «утечка дескрипторов» указан системный лимит `1024 FD` (`ulimit -n`) и исключение `java.io.IOException: open failed: EMFILE (Too many open files)`.
   - Вместо «убийство системой» указан системный сигнал `SIGKILL` (код 9) от демона `lmkd` на основе значения `oom_score_adj`.
2. **Указание конкретных системных флагов и вендорных AppOps:**
   - Добавлен точный вендорный код операции Xiaomi MIUI `AppOpsManager.OP_BACKGROUND_START_ACTIVITY` (AppOp 10021 / 10020) и альтернативный обход через оконный флаг `WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY`.
   - Зафиксированы точные системные флаги Android 13/14 для чувствительных данных: `ClipDescription.EXTRA_IS_SENSITIVE` и `android.content.extra.DO_NOT_COPY`.
3. **Устранение «воды» в контр-сценариях проверки:**
   - Каждый контр-сценарий снабжен конкретной последовательностью шагов с командами ADB (`dumpsys activity`, `cmd appops`, `dumpsys deviceidle force-idle`, `dumpheap`) и измеримыми критериями успешности (0 пропущенных кадров, 0 retained references, < 1.5 мс время отклика читателя логов).
4. **Сверка с существующей кодовой базой проекта:**
   - Проверены и связаны существующие классы [`ClipboardSentinel.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ClipboardSentinel.kt), [`ClipboardReaderActivity.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ClipboardReaderActivity.kt), [`SentinelService.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/SentinelService.kt), [`MainActivity.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/MainActivity.kt) и подтверждена готовность к удалению устаревшего класса [`LogcatWatcher.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/LogcatWatcher.kt).
