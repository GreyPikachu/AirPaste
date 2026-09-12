# Задача TASK-000: Ликвидация 6-часового таймаута Android 14/15, 24/7 фоновая живучесть и устранение сброса разрешений буфера обмена

## 1. Ссылки на контекст Memory Bank
* Консенсус мозгового штурма: [consensus_synthesis.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/brainstorms/session_02_android_background_fgs_bypass/consensus_synthesis.md)
* Системные паттерны: [systemPatterns.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/systemPatterns.md)
* Текущий прогресс: [progress.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/progress.md)
* Активный контекст: [activeContext.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/activeContext.md)

---

## 2. Глубокий аудит первопричин (Root Cause Analysis)

По результатам системного исследования, данных NotebookLM (`490913a1-7b80-4751-b92d-48920838537f`) и прямой аппаратной инспекции подключенного тестового устройства Xiaomi Redmi Note 10S (Android 13 / MIUI 14, `8L79S4INLZXWLNPB`), выявлены следующие первопричины:

1. **6-часовой лимит Foreground Service на Android 14/15:**
   * В [`AndroidManifest.xml`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/AndroidManifest.xml) и [`SentinelService.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/SentinelService.kt) служба объявлялась с типом `dataSync`.
   * Начиная с Android 14 (API 34), Google жестко ограничил непрерывную работу `dataSync` 6 часами в сутки.
   * При срабатывании `onTimeout()` сервис пытался повторно запустить `startForeground(..., DATA_SYNC)`, что гарантированно вызывало краш `android.app.ForegroundServiceDidNotStopInTimeException` или немедленное уничтожение процесса системой.
   * **Решение:** Перевод на тип `connectedDevice` (`FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE`). В спецификации Android 14/15 данный тип **освобожден от 6-часового лимита** и легитимно предназначен для постоянной связи с внешним устройством (Mac) по локальной сети.

2. **Сброс и блокировка разрешений буфера обмена на Xiaomi (MIUI / HyperOS):**
   * **MIUIOP 10020 (Запуск в фоновом режиме / Всплывающие окна в фоне):** По умолчанию для сторонних приложений MIUI блокирует запуск Activity из фона (`ignore`). Когда `ClipboardSentinel` получает сигнал о копировании, вызов `startActivity(ClipboardReaderActivity)` отсекается системой, невидимое окно не получает фокус, и буфер не читается.
   * **MIUIOP 10017 / READ_CLIPBOARD (Чтение буфера обмена):** В MIUI есть отдельная настройка «Чтение буфера обмена» (Спрашивать / Запретить). При обновлении или после простоя MIUI сбрасывает доступ в режим «Спрашивать» или блокирует фоновое чтение.
   * **MIUIOP 10008 (Автозапуск / Autostart):** Если автозапуск выключен, оптимизатор `com.miui.powerkeeper` при блокировке экрана выгружает процесс из памяти, что приводит к системному отключению `ClipboardSentinel` (Службы специальных возможностей).
   * **Android 11+ Permission Auto-Reset (`AUTO_REVOKE_PERMISSIONS_IF_UNUSED`):** Система автоматически отзывает права у приложений, которые долго не открывались в интерактивном режиме.
   * **Решение:**
     1. Добавить автоматический запрос исключения из оптимизации батареи (`ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`).
     2. Добавить карточку/мастер настройки для Xiaomi с прямыми диплинками в MIUI Security Manager (`AutoStartManagementActivity`, `PermissionsEditorActivity`, `HiddenAppsConfigActivity`).
     3. Вывести в интерфейсе точные ADB-команды для моментальной установки постоянных разрешений (`appops set com.example.airpaste AUTO_REVOKE_PERMISSIONS_IF_UNUSED ignore`, `10020 allow`, `10008 allow`, `10017 allow`).

3. **Обрыв потока чтения логов (`LogcatWatcher.kt`):**
   * В текущей реализации, если процесс `logcat` завершался (например, при переполнении кольцевого буфера или перезапуске демона `logd`), поток `LogcatWatcher` завершался навсегда (`finally { stop() }`).
   * **Решение:** Добавить цикл авто-переподключения с задержкой (auto-reconnect watchdog).

4. **Супервизор службы доступности (`ClipboardSentinel.kt`):**
   * `ClipboardSentinel` работает как `AccessibilityService` с наивысшим приоритетом процесса.
   * Добавить логику надзора: при событиях доступности проверять статус `SentinelService` и автоматически перезапускать его, если он был выгружен ОС.

---

## 3. Детальный план реализации

### Шаг 1: `Android/app/src/main/AndroidManifest.xml`
* Заменить разрешение:
  ```xml
  <uses-permission android:name="android.permission.FOREGROUND_SERVICE_CONNECTED_DEVICE" />
  ```
* Обновить объявление службы:
  ```xml
  <service
      android:name=".SentinelService"
      android:enabled="true"
      android:exported="false"
      android:foregroundServiceType="connectedDevice" />
  ```

### Шаг 2: `Android/app/src/main/java/com/example/airpaste/SentinelService.kt`
* В `onStartCommand`: передавать `ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE` в вызов `startForeground`.
* Переписать `onTimeout(startId: Int, fgsType: Int)`: безопасная остановка через `stopForeground(STOP_FOREGROUND_REMOVE)` и `stopSelf(startId)`, без запрещенного повторного вызова `startForeground`.
* Добавить безопасную фиксацию прав на URI (`takePersistableUriPermission`) с перехватом `SecurityException`.

### Шаг 3: `Android/app/src/main/java/com/example/airpaste/LogcatWatcher.kt`
* Обернуть чтение `logcat` в цикл устойчивости с перезапуском при неожиданном завершении процесса.

### Шаг 4: `Android/app/src/main/java/com/example/airpaste/ClipboardSentinel.kt`
* В `onAccessibilityEvent` добавить супервизор: периодическая проверка активности `SentinelService` и его мягкий перезапуск при необходимости.

### Шаг 5: `Android/app/src/main/java/com/example/airpaste/MainActivity.kt`
* Добавить автоматический запрос `Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` при первом запуске в `onCreate()`.
* Добавить карточку настройки для MIUI/HyperOS (если обнаружен производитель Xiaomi) с диплинками на экраны автозапуска, всплывающих окон и управления фоновой активностью.
* Добавить блок с ADB-командами для закрепления постоянных прав.

---

## 4. Критерии приемки (Verification Plan)
1. Компиляция проекта `./gradlew assembleDebug` без ошибок и предупреждений.
2. Установка на физическое устройство Xiaomi Redmi Note 10S (`adb install -r`).
3. Проверка через `dumpsys`:
   * Служба запущена с типом `connectedDevice`.
   * Приложение присутствует в белом списке `deviceidle whitelist`.
   * Права `AUTO_REVOKE_PERMISSIONS_IF_UNUSED` и MIUI AppOps зафиксированы.
4. Проверка работы буфера: копирование текста на Android передается на Mac мгновенно.
