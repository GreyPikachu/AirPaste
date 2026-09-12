# Round 2 Cross-Review: Red-Team аудит решений Архитектора и Прагматика
## Brainstorm Critic / Red-Teamer (Сессия 07, Этап 4)

---

### Введение и цель перекрестного аудита

Цель данного этапа — провести бескомпромиссный аудит кодовых листингов и архитектурных предложений Архитектора (`round_1_architect.md`) и Прагматика (`round_1_pragmatist.md`) по правилу **Proof-of-Flaw**.

Мы проверяем каждый предложенный фрагмент кода на скрытые race conditions, дедлоки, утечки памяти в RingBuffer, поведение при нулевом свободном месте на диске (`ENOSPC`), исчерпание файловых дескрипторов (`EMFILE`), поведение в глубоком сне Doze Mode и паразитные блокировки главного потока UI (дедлайн VSYNC 16 мс).

---

## 1. Детальный аудит предложений Архитектора (`round_1_architect.md`)

Архитектор предложил модульную архитектуру с паттерном Facade, `Multi-Sink`, строгими интерфейсами, санитизацией и реактивным UI на Jetpack Compose. Однако в предложенных листингах выявлено 5 скрытых инженерных дефектов:

### Дефект А.1: Утечка ссылок и деградация GC через сохранение живого `Throwable` в `LogEntry`
* **Где в коде:**
  ```kotlin
  data class LogEntry(
      val id: Long,
      val timestamp: Long,
      val level: LogLevel,
      val tag: String,
      val message: String,
      val threadName: String,
      val throwable: Throwable? = null // ОШИБКА: удержание ссылки на живой объект
  )
  ```
* **Механизм сбоя (Proof-of-Flaw):**
  Каждый объект `java.lang.Throwable` содержит скрытый массив `backtrace` (ссылки на все стековые фреймы потока в момент исключения). В этих фреймах удерживаются ссылки на локальные переменные: экземпляры `MainActivity`, `View`, `CoroutineScope`, `Context`.
  `RingBufferSink` сохраняет 500 записей `LogEntry` в куче JVM. Если в приложении происходят сетевые ошибки или сбои биндинга UI, 500 записей буфера могут удерживать десятки уничтоженных `Activity`. Это прямой путь к утечке десятков мегабайт памяти, учащению пауз сборщика мусора ART (`CC GC` по 50–150 мс) и падению процесса по `OutOfMemoryError` при нехватке RAM.
* **Вердикт и исправление:**
  В структуре `LogEntry` категорически запрещено хранить `Throwable?`. Стектрейс обязан немедленно дегенерировать в плоскую усеченную строку прямо в фасаде `AppLogger`:
  `val trString = throwable?.stackTraceToString()?.take(1500)`.

---

### Дефект А.2: Отсутствие Circuit Breaker при переполнении диска (`ENOSPC`) в `FileRollingSink`
* **Где в коде:**
  ```kotlin
  override fun log(entry: LogEntry) {
      executor.execute {
          try {
              if (writer == null) initWriter()
              ...
              writer?.write(line)
          } catch (e: Exception) {
              android.util.Log.e("FileRollingSink", "Write failed", e)
          }
      }
  }
  ```
* **Механизм сбоя (Proof-of-Flaw):**
  Если на устройстве пользователя осталось 0 байт свободного места (`Errno 28 ENOSPC`), блок `catch` ловит `IOException`, но исполнитель `executor` (`Executors.newSingleThreadExecutor()`) построен на базе **неограниченной очереди** `LinkedBlockingQueue`. При активной работе приложения новые задачи записи продолжают поступать в очередь со скоростью 50–200 задач/сек. Память приложения забивается миллионами объектов `Runnable`, приводя к OOM.
* **Вердикт и исправление:**
  Внедрить дисковый Circuit Breaker: при первом `ENOSPC` или если `usableSpace < 10 MB`, дисковый синк переходит в статус `SUSPENDED` на 60 секунд, очищает внутреннюю очередь и отбрасывает новые запросы записи на диск, сохраняя логи только в памяти.

---

### Дефект А.3: Риск потери файла логов при конкурентной ротации в `FileRollingSink`
* **Где в коде:**
  ```kotlin
  private fun rotateFiles() {
      runCatching { writer?.close(); fos?.close() }
      if (oldLogFile.exists()) oldLogFile.delete()
      if (currentLogFile.exists()) {
          currentLogFile.renameTo(oldLogFile) // Возврат boolean игнорируется!
      }
      currentLength = 0L
      fos = FileOutputStream(currentLogFile, false) // Перезапись текущего файла
      writer = BufferedWriter(OutputStreamWriter(fos!!, StandardCharsets.UTF_8), 8192)
  }
  ```
* **Механизм сбоя (Proof-of-Flaw):**
  Метод `File.renameTo()` возвращает `Boolean`. Если файл удерживается открытым дескриптором (например, системным индексатором или антивирусом), `renameTo()` возвращает `false` (переименование не состоялось). Код Архитектора игнорирует результат и сразу вызывает `FileOutputStream(currentLogFile, false)` (truncate до 0 байт). В результате текущий лог **безвозвратно уничтожается**, так и не став `oldLogFile`.
* **Вердикт и исправление:**
  Проверять результат `renameTo()`. Если переименование не удалось, использовать fallback через копирование потоков или `android.util.AtomicFile`.

---

### Дефект А.4: Синхронная блокировка Main Thread при экспорте логов (`LogExporter`)
* **Где в коде:**
  ```kotlin
  fun exportLogs(context: Context, fileRollingSink: FileRollingSink) {
      AppLogger.flushAll() // Внутри вызывает executor.submit { fos?.fd?.sync() }.get()!
      ...
  }
  ```
* **Механизм сбоя (Proof-of-Flaw):**
  Вызов `exportLogs()` привязан к клику кнопки в Compose UI (`DiagnosticsCard`). Вызов `AppLogger.flushAll()` синхронно блокирует вызывающий поток вызовом `.get()` до завершения `fd.sync()` на диске. Если в этот момент флеш-память занята сохранением фото или видео, главный поток интерфейса зависает на 100–400 мс, провоцируя видимый UI Jank и предупреждение `Choreographer: Skipped frames`.
* **Вердикт и исправление:**
  Сделать `exportLogs()` корутиной `suspend fun exportLogs()` или выполнять подготовку файла строго на `Dispatchers.IO`, отображая пользователю `CircularProgressIndicator` в UI.

---

### Дефект А.5: Чудовищный GC-шторм в `LogViewerViewModel` при обновлении Compose UI
* **Где в коде:**
  ```kotlin
  ringBufferSink.entryFlow.collect { newEntry ->
      _rawLogs.update { current ->
          val updated = ArrayList<LogEntry>(current.size + 1)
          updated.addAll(current)
          updated.add(newEntry)
          if (updated.size > ringBufferSink.capacity) {
              updated.removeAt(0) // Сдвиг 500 элементов в памяти!
          }
          updated
      }
  }
  ```
* **Механизм сбоя (Proof-of-Flaw):**
  На КАЖДОЕ входящее сообщение лога создается новый `ArrayList` на 500 элементов, туда копируются 500 ссылок, а затем `removeAt(0)` сдвигает весь массив на 1 позицию влево (системный вызов `System.arraycopy`). Если в фоне передается файл или сыплются сетевые пакеты со скоростью 100 логов/сек, в куче аллоцируется 50 000 объектов в секунду! Это гарантированно вызовет просадку FPS до 15–20 кадров при открытом экране логов.
* **Вердикт и исправление:**
  Применить троттлинг к потоку UI: `ringBufferSink.entryFlow.sample(250.milliseconds)` и не перекопировать массив вручную, а брать периодический срез через `ringBufferSink.getSnapshot()`.

---

## 2. Детальный аудит предложений Прагматика (`round_1_pragmatist.md`)

Прагматик предложил минималистичный, легковесный вариант без лишних абстракций. Однако в погоне за сокращением строк кода были допущены критические архитектурные компромиссы:

### Дефект П.1: Катастрофический оверхед I/O — открытие и закрытие дескриптора на каждую строчку лога
* **Где в коде:**
  ```kotlin
  diskExecutor.execute {
      try {
          val logDir = File(ctx.filesDir, "logs").apply { if (!exists()) mkdirs() }
          val currentFile = File(logDir, "airpaste.log")
          ...
          BufferedWriter(FileWriter(currentFile, true), 8192).use { writer ->
              writer.write(formatted)
              writer.newLine()
          }
      } catch (e: Exception) {
          Log.e("AppLogger", "File write failed", e)
      }
  }
  ```
* **Механизм сбоя (Proof-of-Flaw):**
  Прагматик на **каждое отдельное сообщение** вызывает `FileWriter(currentFile, true)`. 
  - На каждое сообщение происходят системные вызовы ядра Linux: `open(O_APPEND)`, `write()`, `close()`.
  - Буфер `BufferedWriter` на 8192 байта абсолютно бесполезен, так как он создается и уничтожается в рамках одной строчки (100 байт).
  - При 100 событиях в секунду поток логгера делает 300 системных вызовов к ядру и контроллеру флеш-памяти в секунду! Это разогревает процессор, выжигает ресурс перезаписи NAND-памяти смартфона и создает узкое горлышко производительности (дисковый I/O bottleneck).
* **Вердикт и исправление:**
  Файловый писатель обязан держать открытый `FileOutputStream` / `BufferedWriter` на протяжении работы приложения и закрывать его только при ротации (как сделано у Архитектора в Решении 3).

---

### Дефект П.2: Гонка данных (Data Race) и отсутствие истории в `EchoGuard`
* **Где в коде:**
  ```kotlin
  object EchoGuard {
      private var lastTextHash = 0
      private var lastTextLength = 0
      private var lastTextSample: String? = null

      fun isEcho(text: String): Boolean {
          val hash = text.hashCode()
          val length = text.length
          if (hash == lastTextHash && length == lastTextLength) {
              val sample = if (length > 200) text.substring(0, 100) + text.substring(length - 100) else text
              if (sample == lastTextSample) return true
          }
          lastTextHash = hash
          lastTextLength = length
          lastTextSample = if (length > 200) text.substring(0, 100) + text.substring(length - 100) else text
          return false
      }
  }
  ```
* **Механизм сбоя (Proof-of-Flaw):**
  1. **Race Condition:** Поля `lastTextHash`, `lastTextLength`, `lastTextSample` не помечены `@Volatile` и не защищены никакими блокировками. Метод `isEcho()` вызывается одновременно из главного потока (`ClipboardReaderActivity`) и сетевых потоков корутин (`SentinelService`). Происходит гонка за разделяемую мутабельную память без барьеров памяти (memory barrier).
  2. **Потеря истории (Depth = 1):** Фильтр помнит ровно **одно** последнее сообщение. Если Mac передал два коротких фрагмента подряд (или между получением с Mac и проверкой клипборда пользователь скопировал что-то еще), эхо-петля мгновенно замкнется, и начнется бесконечный пинг-понг сообщений.
  3. **Отсутствие TTL:** В `EchoGuard` нет времени жизни (TTL). Если Mac прислал строку утром, а вечером пользователь осознанно скопировал эту же строку на телефоне — телефон откажется отсылать ее на Mac!
* **Вердикт и исправление:**
  Использовать решение Архитектора (`EchoSuppressor`) с кольцевым кэшем на 16 хэшей, потокобезопасной `ConcurrentHashMap` и обязательным TTL (5–6 секунд).

---

### Дефект П.3: Утечка слушателя буфера обмена в `ClipboardSentinel`
* **Где в коде:**
  ```kotlin
  override fun onServiceConnected() {
      super.onServiceConnected()
      clipboardManager = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
      clipboardManager?.addPrimaryClipChangedListener {
          ...
          launchReader()
      }
  }
  ```
* **Механизм сбоя (Proof-of-Flaw):**
  Слушатель передан анонимной лямбдой. В методах `onDestroy()` или `onInterrupt()` слушатель **не дерегистрируется** (нет вызова `removePrimaryClipChangedListener`). Так как `ClipboardManager` является системным сервисом уровня процесса/ОС, ссылка на коллбек службы спецвозможностей утекает при переподключении службы, вызывая накопление зомби-слушателей и фантомные вызовы `launchReader()`.
* **Вердикт и исправление:**
  Слушатель должен сохраняться в именованную переменную класса и гарантированно сниматься в `onDestroy()` (как сделано у Архитектора).

---

### Дефект П.4: Хрупкий парсинг логов в `LogsViewerDialog` через подстроки
* **Где в коде:**
  ```kotlin
  val matchesLevel = selectedLevel == null || line.contains("[${selectedLevel!!.shortName}/")
  ```
* **Механизм сбоя (Proof-of-Flaw):**
  Прагматик сохраняет в кольцевой буфер готовые отформатированные строки вместо структурированных объектов. Фильтрация по уровню ищет подстроку `[E/` или `[I/`. Если скопированный пользователем текст или URL содержал подстроку `[E/` (например, `https://example.com/[E/test]`), этот лог уровня INFO будет ошибочно показан при выборе фильтра `ERROR`.
* **Вердикт и исправление:**
  Кольцевой буфер обязан хранить типизированный дата-класс (с enum-полем `level`), а форматирование в строку должно происходить исключительно при рендеринге ячейки `LazyColumn`.

---

## 3. Сравнительный вердикт по ключевым классам системы

| Класс | Решение Архитектора | Решение Прагматика | Оценка Red-Team и Финальный вердикт |
| :--- | :--- | :--- | :--- |
| **`AppLogger`** | Модульный Facade, Multi-Sink, чистые inline-лямбды, ротатор с удержанием открытого файла и аварийным `sync()` при ERROR. *(Минусы: Throwable в LogEntry, нет Circuit Breaker при ENOSPC)*. | Синглтон в 1 файле, но открывает/закрывает файл на каждую строчку, нет crash-safe sync, нет структурированных записей. | **Победа Архитектора** (с обязательным удалением `Throwable` из `LogEntry` и добавлением Circuit Breaker при `ENOSPC`). |
| **`ClipboardSentinel`** | Нативный вызов `launchReader()`, именованный слушатель, корректная дерегистрация в `onDestroy()`. *(Минус: нет Guard AtomicBoolean против спама Activity)*. | Нативный вызов, но анонимный слушатель (утечка в `onDestroy`), нет очистки в манифесте, нет Guard-флага. | **Победа Архитектора** (с добавлением `AtomicBoolean(false)` Guard-флага на время жизни `ClipboardReaderActivity`). |
| **`ClipboardReaderActivity` & Echo** | `EchoSuppressor` на 64-битном FNV-1a хэшировании с TTL 6000 мс и `ConcurrentHashMap`. | `EchoGuard` на базе 1 хэша без потокобезопасности, без TTL и с риском вечной блокировки повторного копирования. | **Безоговорочная победа Архитектора (`EchoSuppressor`)**. Решение Прагматика небезопасно и ломает бизнес-логику. |
| **`LogsViewerDialog` / Sheet** | `LogViewerViewModel` на `StateFlow`, чистая типизация, поиск с debounce, экспорт через FileProvider. *(Минус: GC-шторм при поштучном обновлении)*. | Поллинг через `delay(1500)` в UI, строковый парсинг уровней, баг с двойным реверсом списка `reversed()`. | **Победа Архитектора** (при условии замены поштучного `entryFlow.collect` на `sample(250ms)` или взятие периодического snapshot). |

---

## 4. «Золотой стандарт» реализации (Gold Standard Blueprint)

Для обеспечения максимальной отказоустойчивости, скорости и надежности мы объединяем сильные стороны обоих предложений, устраняя все выявленные дефекты:

### 1. Эталонная структура `LogEntry` (Zero-Leak Data Immutability)
```kotlin
data class LogEntry(
    val id: Long,
    val timestamp: Long,
    val level: LogLevel,
    val tag: String,
    val message: String,
    val threadName: String,
    val errorSnippet: String? = null // Строка вместо Throwable! Утечки памяти исключены
)
```

### 2. Эталонный `FileRollingSink` (Circuit Breaker + Persistent Writer + Crash Safe)
1. Держит постоянно открытый `BufferedWriter(OutputStreamWriter(fos, UTF_8), 16384)` в выделенном демоне `SingleThreadExecutor`.
2. При получении `LogLevel.ERROR` выполняет принудительный `writer.flush()` и `fos.fd.sync()`.
3. При попытке записи проверяет `context.filesDir.usableSpace >= 10 * 1024 * 1024L`. Если места меньше 10 МБ или перехвачен `ENOSPC`, синк переходит в статус `CIRCUIT_OPEN` на 60 секунд, очищает входящую очередь и пишет предупреждение строго в `android.util.Log`.
4. Ротация при 2 МБ: проверка результата `renameTo(oldLogFile)`.

### 3. Эталонный `ClipboardSentinel` (Leak-Free & Spam-Proof)
```kotlin
class ClipboardSentinel : AccessibilityService() {
    companion object {
        private const val DEBOUNCE_MS = 300L
        val isReaderActive = java.util.concurrent.atomic.AtomicBoolean(false)
    }

    private var lastClipTime = 0L
    private val clipListener = ClipboardManager.OnPrimaryClipChangedListener {
        val now = SystemClock.elapsedRealtime()
        if (now - lastClipTime < DEBOUNCE_MS) return@OnPrimaryClipChangedListener
        lastClipTime = now

        // Guard: исключаем каскадный запуск нескольких ClipboardReaderActivity
        if (isReaderActive.compareAndSet(false, true)) {
            launchReader()
        }
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        cm.addPrimaryClipChangedListener(clipListener)
    }

    override fun onDestroy() {
        super.onDestroy()
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
        cm?.removePrimaryClipChangedListener(clipListener)
        isReaderActive.set(false)
    }
}
```

### 4. Эталонный `ClipboardReaderActivity`
1. В `onCreate()`: таймаут безопасности сокращен до 250 мс:
   `Handler(Looper.getMainLooper()).postDelayed({ finishAndRemoveTask() }, 250)`.
2. В `onDestroy()`: обязательный сброс `ClipboardSentinel.isReaderActive.set(false)`.
3. Проверка флагов чувствительности:
   `ClipDescription.EXTRA_IS_SENSITIVE` и `android.content.extra.DO_NOT_COPY`.
4. Фильтрация эха через `EchoSuppressor.isEcho(text)` (решение Архитектора).

### 5. Эталонный UI логов
1. Использование `RingBufferSink.getSnapshot()` для первичной отрисовки.
2. Обновление через реактивный поток строго с оператором `.sample(250.milliseconds)`.
3. Виртуализированный `LazyColumn` с фильтрацией по типизированному `entry.level` (а не по строковым подстрокам).
4. Экспорт логов через `FileProvider` на фоновом потоке `Dispatchers.IO`.

---

## 5. Заключение и вердикт

- Архитектурная база, предложенная **Архитектором**, берется за основу как профессиональная, модульная и отвечающая промышленным стандартам Android.
- Все 5 критических дефектов Архитектора (утечка `Throwable`, отсутствие Circuit Breaker, блокировка UI при экспорте, GC-шторм в ViewModel) **полностью устранены** представленным выше «Золотым стандартом».
- Решение Прагматика по открытию файлов на каждую строчку лога и потоконебезопасный `EchoGuard` **категорически отклоняются** как создающие прямые риски деградации flash-памяти и возникновения вечных эхо-петель.

Команда готова к переходу на Этап 5 — финализация и реализация кода.
