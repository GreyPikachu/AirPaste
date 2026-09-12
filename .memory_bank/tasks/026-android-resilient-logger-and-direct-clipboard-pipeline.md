# TASK-026: Android Resilient Logger (AppLogger), Ring Buffer & Direct Clipboard Pipeline

## 1. Метаданные задачи
- **ID задачи:** `TASK-026`
- **Заголовок:** Внедрение отказоустойчивого структурированного логгера (AppLogger) с кольцевым буфером, ротацией файлов и нативным перехватом буфера обмена для Android
- **Статус:** `COMPLETED` (Проверено на физическом устройстве Xiaomi Redmi Note 10S)
- **Приоритет:** `P0` (Блокирует передачу текста на Android 13/14)
- **Зависимости:** `TASK-000`, `TASK-021` (Аналогичный логгер на macOS)
- **Затрагиваемые компоненты:**
  - [`AppLogger.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/AppLogger.kt) (Новый)
  - [`ClipboardSentinel.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ClipboardSentinel.kt)
  - [`ClipboardReaderActivity.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ClipboardReaderActivity.kt)
  - [`SentinelService.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/SentinelService.kt)
  - [`LogcatWatcher.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/LogcatWatcher.kt) (Удаление)
  - [`MainActivity.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/MainActivity.kt)

---

## 2. Контекст и проблема
1. **Сбой передачи текста:**
   - Предыдущая реализация перехвата буфера обмена использовала `LogcatWatcher.kt`, запускавший дочерний процесс `logcat -b system` и искавший строку `Denying clipboard access`.
   - На Android 13/14 (MIUI 14 / HyperOS) SELinux запрещает непривилегированным процессам приложений читать логи `system_server`. Строка отказа доступа не попадает в `logcat`, триггер не срабатывает, и чтение текста не происходит.
2. **Отсутствие отладочной информации:**
   - На прошивках Xiaomi отладочные логи `Log.d` отключены в ядре.
   - При сбоях сетевого подключения или синхронизации у пользователя нет возможности посмотреть или передать историю событий без подключения телефона к компьютеру через ADB.

---

## 3. Архитектурное решение

### 3.1. Прямой триггер буфера обмена (Direct Trigger Pipeline)
- Удалить устаревший класс `LogcatWatcher.kt`.
- В `ClipboardSentinel.kt` зарегистрировать `ClipboardManager.OnPrimaryClipChangedListener`.
- При вызове `onPrimaryClipChanged()`:
  - Применить дебаунс (300 мс), отсекающий повторные дребезги.
  - Проверить, не является ли текст только что принятым с Mac (защита от зацикливания).
  - Напрямую вызвать `launchReader()`, открывающий невидимую `ClipboardReaderActivity`.
- `ClipboardReaderActivity` получает фокус окна за 40 мс, законно считывает `primaryClip`, рассылает broadcast в `SentinelService` и вызывает `finish()`.

### 3.2. Отказоустойчивый логгер `AppLogger.kt`
- **Многоуровневый Dual-Sink:**
  1. `android.util.Log` — зеркалирование в системный вывод для разработки.
  2. In-Memory Ring Buffer — потокобезопасная очередь `ArrayDeque<LogEntry>` на 500 элементов для быстрого рендеринга в UI.
  3. File Rolling Sink — асинхронная запись в `context.filesDir/logs/airpaste.log` через выделенный поток `Executors.newSingleThreadExecutor`. Ротация при достижении 2 МБ (один бэкап `airpaste.log.old`, суммарно не более 4 МБ).
- **Уровни и фильтрация:**
  - `LogLevel`: `VERBOSE`, `DEBUG`, `INFO`, `WARN`, `ERROR`, `OFF`.
  - По умолчанию: `INFO`.
  - Режим расширенной отладки: `DEBUG` (переключается в настройках).
- **Защита от спама и утечки данных:**
  - Прогресс файлов логируется с троттлингом (не чаще 1 раза в 500 мс или по контрольным точкам 25%).
  - Буфер обмена маскируется (длина и первые 10 символов, никогда не логируются пароли целиком или криптографические ключи).

### 3.3. Пользовательский интерфейс в `MainActivity.kt`
- Карточка «Диагностика и Логи»:
  - Переключатель «Режим отладки (Debug Mode)».
  - Кнопка «Просмотр логов» (модальный просмотрщик с фильтром по уровням и поиском).
  - Кнопка «Поделиться логами» (`Intent.ACTION_SEND` с файлом лога).
  - Кнопка «Очистить логи».
  - Отображение размера файла логов.

---

## 4. План пошаговой реализации (DoD)
- [x] **Шаг 1:** Реализовать [`AppLogger.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/AppLogger.kt) с кольцевым буфером, ротацией файлов и санитизацией.
- [x] **Шаг 2:** Переработать [`ClipboardSentinel.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ClipboardSentinel.kt) на прямой запуск `launchReader()` по событию `onPrimaryClipChanged()`.
- [x] **Шаг 3:** Удалить [`LogcatWatcher.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/LogcatWatcher.kt) и очистить вызовы в [`SentinelService.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/SentinelService.kt).
- [x] **Шаг 4:** Добавить карточку диагностики и просмотрщик логов в [`MainActivity.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/MainActivity.kt).
- [x] **Шаг 5:** Собрать APK `./gradlew assembleDebug` и провести QA-тестирование на физическом устройстве Xiaomi Redmi Note 10S.
