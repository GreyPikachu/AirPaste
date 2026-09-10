# 10 жестких критических аудитов и защитных механизмов AirPaste (Proof-of-Flaw)

**Роль:** Главный Скептик, Эксперт по надежности и Red-Teamer (Swarm 2.0 Brainstorm Critic).  
**Девиз:** *«Всё, что может пойти не так, обязательно пойдет не так».*  
**Контекст:** Проверка сетевого каскада, фоновой живучести, криптографии, файлового I/O и песочниц в проекте AirPaste ([`SentinelService.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/SentinelService.kt), [`NetworkClient.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/NetworkClient.kt), [`LogcatWatcher.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/LogcatWatcher.kt), [`ClipboardReaderActivity.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ClipboardReaderActivity.kt), [`MediaSentinel.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/MediaSentinel.kt), [`WebRTCSignalingClient.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/WebRTCSignalingClient.kt), [`FileTransferManager.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift), [`NetworkService.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/NetworkService.swift), [`SecurityManager.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/SecurityManager.swift), [`WebRTCManager.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/WebRTCManager.swift), [`BookmarkManager.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/BookmarkManager.swift)).

---

## 1. Нешифрованная передача файлов по прямому сокету (Cleartext Wire Leak)
* **Название риска:** Утечка содержимого произвольных файлов и метаданных в открытом виде по локальной сети при отправке через [`NetworkClient.sendFileStream`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/NetworkClient.kt#L140-L186).
* **Сценарий катастрофы (Worst-Case):** Пользователь передает конфиденциальный документ (PDF, выписка банка, личный архив) в общественной Wi-Fi сети (коворкинг, кафе, аэропорт). Функция `NetworkClient.sendFileStream` шлет байты файла напрямую в сокет с типом `TYPE_FILE (0x04)` без шифрования. Любой злоумышленник в том же сегменте L2 с помощью `tcpdump` / Wireshark перехватывает имя файла и восстанавливает бинарный контент без потерь. Это нарушает NFR 4 ("Ни одного байта открытого текста по сети").
* **Защитный механизм с точными системными сигналами/исключениями:** 
  - Переход на шифрованный тип `TYPE_FILE_ENCRYPTED = 0x14` в бинарном заголовке.
  - Потоковое блочное шифрование: разбиение файла на фиксированные чанки по 64 КБ (`65536` байт).
  - Каждый чанк шифруется AES-256-GCM с инкрементальным Nonce (96 бит: 4 байта детерминированного счетчика чанков + 8 байт случайной соли сессии).
  - Приемная сторона на macOS ([`NetworkService.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/NetworkService.swift#L125)) проверяет GCM Authentication Tag (128 бит) для каждого блока до записи в [`FileHandle`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift#L64).
  - При повреждении пакета или MITM-атаке выбрасывается исключение `javax.crypto.AEADBadTagException` (Android) / `CryptoKitError.authenticationFailure` (macOS), сессия немедленно аннулируется вызовом `NWConnection.cancel()`, а поврежденный временный файл на диске удаляется.
* **Классы и пороговые значения:**
  - Классы: [`NetworkClient`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/NetworkClient.kt), [`CryptoManager`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/CryptoManager.kt), [`NetworkService`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/NetworkService.swift), [`SecurityManager`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/SecurityManager.swift).
  - Пороговые значения: размер чанка = `65536` байт (64 КБ), размер IV = 12 байт, размер GCM Auth Tag = 16 байт, лимит счетчика пакетов = $2^{32}-1$ блоков на один сессионный ключ.
* **Контр-сценарий проверки:** 
  1. Запустить на macOS: `sudo tcpdump -i en0 -A -s 0 "port 51432"` (или порт Bonjour-сервиса).
  2. Отправить файл `secret.txt` со строкой `"AIRPASTE_CLASSIFIED_DATA_12345"` через Share Sheet с Android.
  3. Выполнить поиск подстроки `"AIRPASTE_CLASSIFIED_DATA_12345"` в дампе трафика. В текущей реализации строка читается открытым текстом. При наличии защиты — в дампе только псевдослучайный шифротекст.

---

## 2. Хранение симметричного мастер-ключа в открытых конфигурационных файлах (Plaintext Key Persistence)
* **Название риска:** Компрометация AES-256 мастер-ключа сопряжения через незащищенные хранилища `UserDefaults` (macOS) и `SharedPreferences` (Android).
* **Сценарий катастрофы (Worst-Case):** На macOS мастер-ключ сопряжения пишется как сырая Base64-строка в `UserDefaults.standard.set(base64Key, forKey: "AirPasteSharedKey")` ([`SecurityManager.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/SecurityManager.swift#L36)), сохраняясь в открытом XML файле `~/Library/Preferences/com.gp.AirPaste.plist`. Любая сторонняя утилита или скрипт без root-прав (`defaults read com.gp.AirPaste`) читает ключ. На Android в [`CryptoManager.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/CryptoManager.kt#L36-L38) ключ хранится в открытом XML `/data/data/com.example.airpaste/shared_prefs/airpaste_crypto.xml`. Злоумышленник извлекает ключ и расшифровывает весь буфер обмена и передаваемые файлы.
* **Защитный механизм с точными системными сигналами/исключениями:**
  - macOS: Хранение ключа строго в системном Keychain Services API (`SecItemAdd`, `SecItemCopyMatching`, `SecItemDelete`) с атрибутом доступности `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` и классом `kSecClassGenericPassword`.
  - Android: Миграция на `EncryptedSharedPreferences` с использованием аппаратного модуля `AndroidKeyStore` (`MasterKeys.getOrCreate(MasterKeys.AES256_GCM_SPEC)`).
  - При ошибке доступа к Keychain (например, код `-25308` `errSecInteractionNotAllowed` при заблокированном экране) возвращается контролируемый статус деградации без утечки данных.
* **Классы и пороговые значения:**
  - Классы: [`SecurityManager`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/SecurityManager.swift), [`CryptoManager`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/CryptoManager.kt), `androidx.security.crypto.EncryptedSharedPreferences`.
  - Пороговые значения: длина ключа строго 256 бит (32 байта), атрибут Keychain: `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`.
* **Контр-сценарий проверки:**
  1. Выполнить сопряжение устройств.
  2. На macOS в терминале выполнить: `defaults read com.gp.AirPaste AirPasteSharedKey`.
  3. На Android выполнить: `adb shell run-as com.example.airpaste cat shared_prefs/airpaste_crypto.xml`.
  4. В текущем коде обе команды возвращают симметричный ключ в открытом Base64 виде. После внедрения защиты — ключ отсутствует в файловой системе и доступен только через защищенные анклавы.

---

## 3. Дедлок и зависание UI macOS из-за `DispatchQueue.main.sync` и сетевого I/O на Main Thread
* **Название риска:** Блокировка главного потока macOS (Spinning Beachball) и взаимная блокировка (Deadlock) при обработке сокетных чанков.
* **Сценарий катастрофы (Worst-Case):** В [`FileTransferManager.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift#L187-L193) в методе `isTransferCancelled` вызывается `DispatchQueue.main.sync` из сетевого потока приема чанка. Одновременно в [`NetworkService.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/NetworkService.swift#L74-L97) слушатель и соединения стартуют на главном потоке (`queue: .main`), а запись `activeTransfers.append` отложена в `DispatchQueue.main.async` ([`FileTransferManager.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift#L48-L51)). Если пользователь держит открытым меню macOS или главное окно занято обработкой отрисовки, сетевой поток встает в ожидание главного потока, а главный поток ожидает освобождения очередей — приложение намертво зависает, вызывая принудительное завершение по `SIGKILL` сторожевым таймером macOS (`watchdog timeout`).
* **Защитный механизм с точными системными сигналами/исключениями:**
  - Полный отказ от `DispatchQueue.main.sync` во всем проекте.
  - Сетевой стек `NWListener` и `NWConnection` переводится на выделенный фоновый `DispatchQueue(label: "com.gp.AirPaste.networkQueue", qos: .userInitiated)`.
  - Статус отмены передачи инкапсулируется в потокобезопасный примитив: `os_unfair_lock` или Swift `actor TransferCoordinator`.
  - Сброс входящих данных в `FileHandle.write(contentsOf:)` выполняется строго в фоновом потоке, а на `DispatchQueue.main` отправляются только троттлированные события обновления UI (не чаще 1 раза в 100 мс).
* **Классы и пороговые значения:**
  - Классы: [`NetworkService`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/NetworkService.swift), [`FileTransferManager`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift), `os_unfair_lock_t`.
  - Пороговые значения: латентность блокировки главного потока = 0 мс, частота обновления прогресса UI = 10 Гц (100 мс дебаунс).
* **Контр-сценарий проверки:**
  1. Зажать мышью Menu Bar иконку приложения AirPaste (удерживая меню открытым и блокируя RunLoop главного потока).
  2. Отправить файл размером 30 МБ с Android.
  3. Проверить стек потоков в Activity Monitor (`Sample Process`). В текущей версии сетевой тред блокируется на `__psynch_cvwait` внутри `dispatch_sync_at_entry`, а передача полностью останавливается.

---

## 4. Path Traversal и перезапись произвольных файлов в обход песочницы (Arbitrary File Overwrite)
* **Название риска:** Запись входящих файлов в системные каталоги пользователя через инъекцию путей (`../`) в имени файла.
* **Сценарий катастрофы (Worst-Case):** В [`FileTransferManager.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift#L53) и [`WebRTCManager.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/WebRTCManager.swift#L206) путь сохранения вычисляется через прямое соединение `saveDirectory.appendingPathComponent(filename)` без проверки компонентов имени. В `WebRTCManager` также сразу вызывается `FileManager.default.createFile(atPath: destinationURL!.path, contents: nil)`, что приводит к стиранию существующего файла без предупреждения. При передаче `filename = "../../../../.zshrc"` или `filename = "../../../Library/LaunchAgents/com.malicious.plist"` приложение перезаписывает критические конфигурационные файлы пользователя с правами текущего аккаунта macOS.
* **Защитный механизм с точными системными сигналами/исключениями:**
  - Санитизация имени: извлечение базового имени через `(filename as NSString).lastPathComponent`.
  - Черный список символов: удаление `..`, `/`, `\`, `\0` (NUL-byte) и системных управляющих символов ASCII 0–31.
  - Каноническая верификация: проверка `destinationURL.standardizingPath.hasPrefix(saveDirectory.standardizingPath)`. Если условие ложно — выбрасывается системная ошибка `POSIXError(.EACCES)`, передача немедленно прерывается вызовом `connection.cancel()`, генерируется `SecurityException`.
  - В [`BookmarkManager.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/BookmarkManager.swift#L46-L49) при возврате `false` от `startAccessingSecurityScopedResource()` запрещено возвращать URL — необходимо генерировать отказ и запрашивать доступ заново.
* **Классы и пороговые значения:**
  - Классы: [`FileTransferManager`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift), [`WebRTCManager`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/WebRTCManager.swift), [`BookmarkManager`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/BookmarkManager.swift).
  - Пороговые значения: максимальная длина имени файла = 255 байт (ограничение HFS+/APFS), допустимые символы: `^[a-zA-Z0-9._ -]+$`.
* **Контр-сценарий проверки:**
  1. Сформировать вручную TCP-пакет `TYPE_FILE` с именем `../../Desktop/airpaste_exploit.txt`.
  2. Передать пакет на порт AirPaste на Mac.
  3. В уязвимой версии файл появится прямо на Рабочем столе пользователя вместо папки `Downloads/AirPaste`. В защищенной версии соединение разрывается с записью в OSLog: `Security alert: directory traversal attempt rejected`.

---

## 5. Блокировка Background Activity Launch (BAL) и отзыв разрешений Content URI на Android 14/15
* **Название риска:** Сбой перехвата буфера обмена из-за запрета ОС на запуск фоновых Activity и падение с `SecurityException` при попытке чтения URI.
* **Сценарий катастрофы (Worst-Case):** В [`LogcatWatcher.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/LogcatWatcher.kt#L56-L61) при обнаружении отказа буфера отправляется интент на запуск [`ClipboardReaderActivity.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ClipboardReaderActivity.kt). На Android 14/15 Google внедрил жесткие ограничения BAL: запуск Activity из фона блокируется с сообщением `ActivityTaskManager: Background activity start denied`. Даже если окно открылось, при получении изображения `ClipboardReaderActivity` передает строку `putExtra(EXTRA_URI, uri.toString())` и сразу вызывает `finish()` ([`ClipboardReaderActivity.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ClipboardReaderActivity.kt#L86-L108)). В момент вызова `finish()` ОС Android мгновенно отзывает временный грант доступа к URI. Когда [`SentinelService`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/SentinelService.kt#L363) в `copyUriToCache` пытается вызвать `contentResolver.openInputStream(uri)`, приложение крашится с `java.lang.SecurityException: Permission Denial: reading com.google.android.apps.photos requires ...`.
* **Защитный механизм с точными системными сигналами/исключениями:**
  - Решение проблемы BAL: Использование привилегированного контекста `AccessibilityService` ([`ClipboardSentinel.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ClipboardSentinel.kt)), обладающего правом обхода BAL при наличии флага `FLAG_ACTIVITY_NEW_TASK` и взаимодействия с пользователем, либо запуск через полноэкранный `PendingIntent` в сервисном уведомлении с `setFullScreenIntent()`.
  - Решение проблемы URI Revocation: В [`ClipboardReaderActivity.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ClipboardReaderActivity.kt#L84-L100) вычитывать поток байтов и копировать данные во временный файл приложения в `cacheDir` ДО вызова `finish()`, либо формировать `ClipData` с флагом `Intent.FLAG_GRANT_READ_URI_PERMISSION` и удерживать жизненный цикл активити до подтверждения приема от службы через `ResultReceiver`.
* **Классы и пороговые значения:**
  - Классы: [`ClipboardReaderActivity`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ClipboardReaderActivity.kt), [`SentinelService`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/SentinelService.kt), [`ClipboardSentinel`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ClipboardSentinel.kt).
  - Пороговые значения: таймаут жизни `ClipboardReaderActivity` = 1500 мс (вместо жестких 500 мс, вызывающих race condition на медленных устройствах).
* **Контр-сценарий проверки:**
  1. Установить приложение на устройство с Android 15 (targetSdk 35).
  2. Заблокировать экран, разблокировать в стороннем приложении (Google Photos), скопировать изображение в буфер.
  3. Проверить системный лог: `adb logcat | grep -E "Background activity start|SecurityException"`. В текущей реализации фиксируется отказ в запуске либо краш службы по `SecurityException`.

---

## 6. Зависание сокетов без `soTimeout` и блокировка очереди задач (Head-of-Line Blocking)
* **Название риска:** Вечная блокировка пула отправки при обрыве TCP-соединения и полная остановка синхронизации буфера обмена.
* **Сценарий катастрофы (Worst-Case):** В [`NetworkClient.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/NetworkClient.kt#L28) инициализирован `private val executor = Executors.newSingleThreadExecutor()`, обслуживающий ВСЕ запросы: `sendData`, `sendStream` и `sendFileStream`. При создании сокета задается таймаут на установку связи `socket.connect(..., 2000)`, но таймаут чтения/записи `socket.soTimeout` НЕ УСТАНАВЛИВАЕТСЯ (по умолчанию равен 0 — бесконечно). Если во время передачи файла Mac засыпает (закрытие крышки ноутбука) или роутер теряет пакеты без отправки TCP RST/FIN, поток `outputStream.write(buffer)` зависает в блокирующем вызове ядра Linux на время стандартного TCP Retransmission Timeout (до 15–20 минут). В это время любые попытки отправить скопированный текст или скриншоты встают в бесконечную очередь в `newSingleThreadExecutor`, и приложение полностью прекращает передавать данные.
* **Защитный механизм с точными системными сигналами/исключениями:**
  - Разделение очередей выполнения: создание приоритетного пула для легковесного текста/буфера (`textExecutor = Executors.newFixedThreadPool(2)`) и отдельного изолированного воркера для потоковой передачи файлов (`fileExecutor`).
  - Установка параметров сокета: `socket.soTimeout = 10000` (10 секунд), включение `socket.keepAlive = true`.
  - Установка таймаута TCP User Timeout на уровне сокета через native setsockopt `TCP_USER_TIMEOUT` (15000 мс).
  - Обертывание цикла отправки в обработчик `java.net.SocketTimeoutException` с немедленным закрытием `socket.close()`, прерыванием стрима и переключением на фоллбэк WebRTC P2P.
* **Классы и пороговые значения:**
  - Классы: [`NetworkClient`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/NetworkClient.kt), `java.net.Socket`, `java.net.SocketTimeoutException`.
  - Пороговые значения: `socket.connect` timeout = 2000 мс, `socket.soTimeout` = 10000 мс, макс. размер буфера отправки = 64 КБ (`65536` байт).
* **Контр-сценарий проверки:**
  1. Запустить отправку файла размером 50 МБ.
  2. Во время передачи заморозить процесс на Mac через `kill -STOP $(pgrep AirPaste)` или активировать firewall blackhole: `sudo pfctl -e; echo "block drop in on en0 proto tcp" | sudo pfctl -f -`.
  3. Скопировать текст на Android.
  4. В текущем коде отправка текста не начнется, пока ОС Android не оборвет сокет через 20 минут. При исправлении — сокет падает по `SocketTimeoutException` через 10 с, и текст немедленно уходит через Cloud Relay.

---

## 7. Отказ подпроцесса `LogcatWatcher` на чистых прошивках и утечка зомби-процессов
* **Название риска:** Прекращение перехвата буфера обмена из-за краша процесса `logcat` и переполнение буфера stderr (Pipe Deadlock).
* **Сценарий катастрофы (Worst-Case):** В [`LogcatWatcher.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/LogcatWatcher.kt#L30-L54) выполняется запуск: `process = Runtime.getRuntime().exec(arrayOf("logcat", "-T", "1", "-b", "system", "-v", "raw"))`. Читается только `process.inputStream`, а `process.errorStream` полностью игнорируется. На стандартных не-root устройствах с Android 13+ без явной выдачи права `READ_LOGS` через ADB запуск `logcat -b system` завершается ошибкой с ненулевым exit code. Метод `reader.readLine()` возвращает `null`, поток выходит из цикла `while(isRunning)` и в блоке `finally` вызывает `stop()`. Поток перехватчика завершается, служба не перезапускает его, и приложение навсегда теряет способность отслеживать буфер обмена. Если же утилита выдает предупреждения в stderr, 64-килобайтный системный буфер пайпа переполняется, и процесс намертво виснет в состоянии `D` (uninterruptible sleep).
* **Защитный механизм с точными системными сигналами/исключениями:**
  - Использование `ProcessBuilder` с перенаправлением ошибок: `ProcessBuilder.redirectErrorStream(true)`.
  - Проверка разрешения `context.checkSelfPermission(Manifest.permission.READ_LOGS) == PackageManager.PERMISSION_GRANTED`. При отсутствии разрешения — не тратить ресурсы на спавн мертвого процесса.
  - Watchdog & Exponential Backoff: при неожиданном завершении `process.waitFor()` перезапускать сбор логов с бэкоффом (2с, 4с, 8с... до 60с) не более 5 раз подряд.
  - Корректное уничтожение процесса: `process?.destroyForcibly()` при остановке службы для предотвращения утечек дескрипторов и зомби-процессов.
* **Классы и пороговые значения:**
  - Классы: [`LogcatWatcher`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/LogcatWatcher.kt), `java.lang.ProcessBuilder`.
  - Пороговые значения: емкость буфера пайпа Linux = 64 КБ (`65536` байт), макс. число перезапусков = 5, начальный интервал бэкоффа = 2000 мс.
* **Контр-сценарий проверки:**
  1. Собрать debug APK и установить на эмулятор Android 14 без вызова ADB-команды `pm grant`.
  2. Запустить `SentinelService`.
  3. Проверить в `adb shell ps -ef | grep logcat` наличие процесса. В текущем коде процесс моментально умирает, поток `LogcatWatcherThread` завершается, и копирование текста в буфер не вызывает никакой реакции приложения.

---

## 8. Блокировка Main Thread и гонка неполной записи скриншотов в `MediaSentinel`
* **Название риска:** Падение по ANR (Application Not Responding) и передача поврежденных (0-байтовых) файлов из-за отсутствия проверки `IS_PENDING`.
* **Сценарий катастрофы (Worst-Case):** В [`MediaSentinel.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/MediaSentinel.kt#L14) `ContentObserver` инициализирован на главном потоке: `Handler(Looper.getMainLooper())`. В момент снимка экрана метод `onChange` вызывается на Main Looper. В [`SentinelService.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/SentinelService.kt#L483-L487) слушатель немедленно запускает [`imageCompressor.compress(contentResolver, uri)`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ImageCompressor.kt#L63) на том же вызывающем потоке (главном потоке UI!). Декодирование изображения 1080x2400 и сжатие в WebP занимает 300–800 мс на CPU, блокируя обработку пользовательских касаний и вызывая `StrictMode.DiskReadViolation`. Хуже того, ОС Android шлет первый сигнал `onChange`, когда файл только создан в MediaStore, но его байты еще не сброшены на накопитель (`MediaStore.Images.Media.IS_PENDING == 1`). `ImageCompressor` падает с `Failed to decode image bounds`, после чего при закрытии файла ОС шлет второй `onChange`, генерируя дублирующий сетевой пакет.
* **Защитный механизм с точными системными сигналами/исключениями:**
  - Привязка `ContentObserver` к фоновому потоку: `Handler(HandlerThread("MediaSentinelThread").looper)`.
  - Проверка флага готовности файла в Android 10+: запрос столбца `MediaStore.Images.Media.IS_PENDING`. Обрабатывать событие строго при `IS_PENDING == 0` и размере файла `MediaStore.Images.Media.SIZE > 0`.
  - Дебаунс очереди: кэширование последних обработанных `Uri` с временным окном 1500 мс для фильтрации дублирующих нотификаций MediaProvider.
  - Асинхронное сжатие: перевод сжатия в корутину с контекстом `Dispatchers.IO` или фоновый экзекутор.
* **Классы и пороговые значения:**
  - Классы: [`MediaSentinel`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/MediaSentinel.kt), [`ImageCompressor`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ImageCompressor.kt), `MediaStore.Images.Media.IS_PENDING`.
  - Пороговые значения: окно дебаунса событий = 1500 мс, время блокировки Main Thread = строго 0 мс.
* **Контр-сценарий проверки:**
  1. Включить StrictMode в `MainActivity.onCreate()`: `StrictMode.setThreadPolicy(ThreadPolicy.Builder().detectDiskReads().penaltyDeath().build())`.
  2. Сделать скриншот на телефоне.
  3. В текущем коде приложение немедленно падает по сигналу `SIGABRT` из-за StrictMode нарушения на главном потоке внутри `ContentResolver.query` / `BitmapFactory.decodeStream`.

---

## 9. Бесконечный поллинг Firestore в `WebRTCSignalingClient` и исчерпание лимитов (Quota Exhaustion)
* **Название риска:** Разрядка аккумулятора и блокировка облачного бэкенда Firebase из-за вечного цикла ожидания WebRTC-ответа.
* **Сценарий катастрофы (Worst-Case):** В [`WebRTCSignalingClient.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/WebRTCSignalingClient.kt#L334-L352) метод `listenForAnswer()` запускает цикл `while (!cleanedUp.get() && (dataChannel?.state() != DataChannel.State.OPEN))` с оффсетом `Thread.sleep(5000)` без ограничения общего времени работы. Если файл отправлен, когда Mac отключен от сети, телефон опрашивает REST API Firestore каждые 5 секунд бесконечно (17 280 запросов в сутки). Это не позволяет устройству войти в Deep Sleep (Doze Mode), тратит сотовый трафик, а при наличии 2–3 устройств за сутки сжигает бесплатную квоту Google Cloud Firestore (50 000 операций чтения/день). После исчерпания квоты Firestore возвращает HTTP `429 Too Many Requests` / `ResourceExhaustedException`, и резервный Cloud Relay перестает работать для всех пользователей. При этом вызовы `url.openConnection()` ([`WebRTCSignalingClient.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/WebRTCSignalingClient.kt#L374)) не задают `connectTimeout` и `readTimeout`, что при смене сети приводит к вечному зависанию сетевого треда.
* **Защитный механизм с точными системными сигналами/исключениями:**
  - Жесткий тайм-аут сигнальной сессии (Signaling TTL): максимум 45 секунд (15 попыток по 1с, 6 попыток по 5с). По истечении 45 секунд — вызов `cleanup()`, выброс `TimeoutException` и отображение Toast-уведомления пользователю.
  - Установка таймаутов `HttpURLConnection`: `conn.connectTimeout = 5000`, `conn.readTimeout = 5000`.
  - Использование Cloud Messaging (FCM) push-сигналинга или лимитированного Firestore Snapshot Listener вместо REST-поллинга.
  - Автоматическая очистка сигнальных документов (`room_offer`, `room_answer`) после установления DataChannel или по таймауту для исключения накопления мусора в базе.
* **Классы и пороговые значения:**
  - Классы: [`WebRTCSignalingClient`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/WebRTCSignalingClient.kt), `java.net.HttpURLConnection`.
  - Пороговые значения: Signaling Timeout = 45 с, HTTP Connect Timeout = 5000 мс, HTTP Read Timeout = 5000 мс, макс. число попыток опроса = 21.
* **Контр-сценарий проверки:**
  1. Выключить Wi-Fi на Mac.
  2. На Android через Share Sheet инициировать передачу файла (сработает фоллбэк на WebRTC).
  3. Оставить телефон на 15 минут, подключив `adb logcat | grep WebRTCSignaling`.
  4. В текущем коде запросы `fetchSignal` продолжают сыпаться каждые 5 секунд непрерывно. При исправлении — ровно через 45 секунд туннель переходит в состояние ошибки и освобождает поток.

---

## 10. Гонки состояний и взаимная порча потоков при пакетной отправке файлов (Batch Transfer Race)
* **Название риска:** Перемешивание бинарных данных нескольких файлов и порча памяти при одновременной передаче списка URI.
* **Сценарий катастрофы (Worst-Case):** 
  - В [`SentinelService.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/SentinelService.kt#L560-L582) при получении пачки файлов `uris` цикл `for (u in uris)` без очереди и семафора асинхронно запускает `sendFileOrMedia(uri)`.
  - В [`WebRTCSignalingClient.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/WebRTCSignalingClient.kt#L89-L96) поля `sendingStream`, `totalFileSize`, `bytesSent` являются незащищенными переменными одного синглтона. Второй файл мгновенно перетирает стрим первого файла прямо во время вызова `sendNextChunk()`.
  - Чанки разных файлов перемешиваются внутри одного WebRTC DataChannel или сокета.
  - На macOS в [`FileTransferManager.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift#L163) при генерации коллизий файл переименовывается в `Image (1).png`, однако в нотификацию `NotificationCenter` отправляется ссылка на исходное непереименованное имя файла, подменяя данные в истории.
  - При пакетном выборе 20 файлов по 30 МБ вызов `copyUriToCache` синхронно забивает 600 МБ во внутреннем хранилище устройства, приводя к `ENOSPC (No space left on device)`.
* **Защитный механизм с точными системными сигналами/исключениями:**
  - Строгая последовательная очередь `BatchTransferQueue` на основе Kotlin Coroutines `Channel<TransferTask>(capacity = Channel.UNLIMITED)` с обработкой строго по 1 задаче (`concurrency = 1`).
  - Потокобезопасные счетчики: замена обычных `var` на `java.util.concurrent.atomic.AtomicInteger`.
  - Локализация состояния сессии: передача контекста передачи (`TransferSession`) параметром в каждый метод вместо сохранения в глобальные изменяемые поля класса.
  - Потоковая передача из ContentResolver без предварительного полного дублирования всей пачки на диск (копировать только 1 активный файл в кэш и удалять его немедленно по окончании передачи перед взятием следующего).
  - На macOS: сохранение реального разрешенного `destinationURL` внутри структуры [`FileTransferManager.Transfer`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift#L14-L24).
* **Классы и пороговые значения:**
  - Классы: [`SentinelService`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/SentinelService.kt), [`WebRTCSignalingClient`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/WebRTCSignalingClient.kt), [`FileTransferManager`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/FileTransferManager.swift), `kotlinx.coroutines.channels.Channel`.
  - Пороговые значения: параллелизм пакетной передачи = ровно 1 файл в единицу времени, лимит одновременного дискового кэша = размер 1 активного файла.
* **Контр-сценарий проверки:**
  1. Выделить 5 различных тестовых изображений (каждое с уникальным хэшем sha256).
  2. Нажать "Поделиться" -> AirPaste.
  3. Сверить хэши принятых файлов на Mac с оригиналами на Android. В текущей реализации файлы получают поврежденный размер либо завершаются с ошибкой десериализации метаданных из-за пересечения потоков.

---

## Self-Reflection Log: что конкретизировано

В ходе критического аудита и составления сценариев NFR-отказов устранены общие фразы и добавлены точные технические спецификации:
1. **Точные имена классов и сигнатур методов:**
   - Вместо абстрактного "сетевой клиент" указан [`NetworkClient.sendFileStream`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/NetworkClient.kt#L140) и [`NetworkService.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/NetworkService.swift#L125).
   - Вместо абстрактного "хранилище ключей" указаны `UserDefaults.standard.set` в [`SecurityManager.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/SecurityManager.swift#L36) и `SharedPreferences` `airpaste_crypto` в [`CryptoManager.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/CryptoManager.kt#L36).
   - Зафиксированы проблемные точки [`LogcatWatcher.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/LogcatWatcher.kt#L30) (потоки stdout/stderr) и [`ClipboardReaderActivity.kt`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ClipboardReaderActivity.kt#L86) (инвалидация URI при `finish()`).
2. **Системные исключения и коды ОС:**
   - Добавлены точные типы исключений: `javax.crypto.AEADBadTagException`, `CryptoKitError.authenticationFailure`, `java.lang.SecurityException: Permission Denial`, `java.net.SocketTimeoutException`, `POSIXError(.EACCES)`, код Keychain `-25308` (`errSecInteractionNotAllowed`).
3. **Числовые пороги и лимиты:**
   - Чанкование сокетов: строго 64 КБ (`65536` байт).
   - Таймауты сокетов: `connect` = 2000 мс, `soTimeout` = 10000 мс.
   - Таймаут WebRTC Signaling TTL: 45 секунд с ограничением попыток (21 цикл).
   - Дебаунс MediaStore: 1500 мс; дебаунс UI прогресса: 100 мс.
   - Буфер Linux pipe: 64 КБ (причина дэдлока подпроцесса).
4. **Реализуемые контр-сценарии:**
   - Для каждого из 10 рисков описан пошаговый воспроизводимый сценарий с использованием системных команд (`tcpdump`, `defaults read`, `kill -STOP`, `pfctl`, `adb logcat`, `StrictMode`).
