# AirPaste: полный аудит транспортного контура

Дата аудита: 2026-12-12.  
Ветка: `feature/transfer-resilience-and-settings-redesign` (`6eaf610` + незакоммиченный diff).  
Исходный код приложения не изменялся на этапе первичного аудита.  

> **Post-remediation status (2026-12-12):** все 20 дефектов `AUD-01..AUD-20`
> исправлены в рабочем дереве. `./audit_tests/run_all.sh` завершается с кодом `0`;
> Android Debug/Release, macOS Debug/Release и Go `-race` проходят. Firebase
> API keys ротированы, старые ключи отозваны, безопасные Firestore rules
> опубликованы. Live-проверка anonymous Auth + membership + room read/write
> прошла; неаутентифицированный доступ возвращает HTTP 403. Остаются только
> физические проверки, требующие реального Android/macOS и подписанного
> `NWListener` host (помечены NOT TESTED).

## 1. Карта проекта: как потоки устроены фактически

### Android → macOS, текст

`ClipboardSentinel` (AccessibilityService) → `ClipboardReaderActivity` → broadcast →
`SentinelService.sendText()` → `AirWireCodec.encodeFrame(TYPE_CLIPBOARD_TEXT)` →
`ResumableOutboxEngine` P0 → `PersistentLanSession` (TCP 57697) → при 120-мс задержке/ошибке
`CustomServerRelay` → резерв `FirebaseCloudRelay`.

`LogcatWatcher`/`READ_LOGS` удалены (TASK-075); активен только Accessibility-контур.

### Android → macOS, файл

`ShareActivity` → URI через `ClipData` + `FLAG_GRANT_READ_URI_PERMISSION` →
`SentinelService.sendFile()` → `ResumableOutboxEngine` P1 (строго одна очередь) →
`TYPE_FILE_META` → 64-КиБ `TYPE_FILE_CHUNK` → `TYPE_FILE_EOF` с SHA-256 →
LAN `PersistentLanSession` или WebSocket-relay. Для `RETRYABLE_NO_TRANSPORT`
допускается один encrypted legacy/WebRTC fallback; после ACK_FINAL повторов нет.

META содержит канонический JSON (`v`, `name`, `size`, `sha256:null`), EOF содержит
итоговый размер и потоковый SHA-256.

### macOS, приём

`NWListener` (`_airpaste._tcp`) → первый `NWConnection.receive` →
`StreamFrameParser` → `AirWireReceiverActor` → `ClipboardManager` / `ImageCompressor` /
`FileTransferResumeTracker` → ACK/NACK обратно тем же каналом.

`CustomServerRelay.swift` принимает один WebSocket binary message как один AirWire-кадр, а
`FirebaseCloudRelay` / `AppDelegate` — тоже как готовый кадр.

### Go Relay

`/ws?room=...&role=android|macos&token=...` → `Hub.register` → presence →
blind binary forwarding между двумя ролями в комнате.

### Расхождения с документацией

| Документ | Реальность |
|---|---|
| `TRANSPORT_ARCHITECTURE_V2.md`: Iroh QUIC P2P | Iroh отсутствует, TASK-042 в статусе To Do; фактический fallback — legacy WebRTC/Firebase |
| `01_CODEC_AND_STREAM_FRAMING_FSM.md`: `FILE_META`/`FILE_EOF` | `0x07` реализован; SHA-256 проверяется по EOF до atomic commit |
| `.memory_bank/tasks/041`: окно 512 КБ | В коде 1 МБ (изменено в TASK-048 без обновления спецификации) |
| TASK-046: `LogcatWatcher` удалён | Реализовано: watcher/READ_LOGS удалены |
| server README: токен обязателен | Реализовано: relay fail-closed, systemd использует token-file |

## 2. Реестр подтверждённых дефектов

| ID | Критичность | Компонент | Тип | Суть | Proof-of-Flaw | Тест | Рекомендуемый фикс |
|---|---|---|---|---|---|---|---|
| AUD-01 | **P0** | `macOS/AirPaste/AirWireReceiverActor.swift:118`; `ResumableOutboxEngine.kt:328-336`; `SentinelService.kt:500-501` | BUG | `ACK_FINAL` подтверждает **начало** последнего чанка, а не конец файла. Android ждёт `confirmed >= totalSize` 15 с, затем считает успешную передачу неудачной и запускает повторную legacy-отправку. | Файл 70 000 Б: два чанка 65 536 + 4 464. Финальный ACK содержит `65536`, ожидается `70000`. | `audit_tests/swift/AuditHarness.swift::testFinalAckCoversWholeFile` — FAIL: `expected 70000, got 65536`. | Передавать `contiguousBytesWritten`/`totalSize`; на Android обрабатывать `ACK_FINAL` по status-byte и завершать transfer, не запуская legacy fallback. |
| AUD-02 | **P1** | `macOS/AirPaste/FileTransferResumeTracker.swift:188-191` | REGRESSION | AirWire v3 снова перезаписывает существующий файл с тем же именем. Исправление `4eca3fa` работает только в старом `FileTransferManager` и обходится новым трекером. | Есть `collision.txt=OLD-DATA`; приходит новый `collision.txt=NEW-DATA`; на диске остаётся `NEW-DATA`. | `testExistingFileIsNotOverwritten` — FAIL: `expected OLD-DATA, got NEW-DATA`. | Перенести collision-safe генерацию `name (1).ext` в `registerTransfer`/`finalizeTransfer`; никогда не удалять чужой destination. |
| AUD-03 | **P1** | `FileTransferResumeTracker.swift:67,93,188-191` | SECURITY | Санитизация `lastPathComponent` не отвергает имя `/`. Для `/` Swift возвращает `/`, `saveDirectory.appendingPathComponent("/")` равен самой папке, а `finalizeTransfer` вызывает `removeItem` на всей директории. | Метаданные `{"name":"/"}` + финальный чанк удаляют `~/Downloads/AirPaste` вместе с другими файлами. | `testRootFilenameCannotDeleteSaveDirectory` — FAIL: sentinel и вся save-директория удалены. | Запретить `/`, `.`, `..`, пустые имена и NUL; проверять, что `destinationURL.deletingLastPathComponent() == saveDirectory`. |
| AUD-04 | **P1** | `FileTransferResumeTracker.swift:164-166` | BUG | `FLAG_FINAL_CHUNK` считается финалом даже при `contiguousBytesWritten < totalSize`; усечённый файл коммитится и получает success ACK. | Метаданные `size=1000`, финальный чанк 10 Б → на диске 10 Б, ACK_FINAL status `1`. | `testTruncatedFinalChunkIsRejected` — FAIL: status `1` вместо `0`. | Финализировать только при точном совпадении размера; иначе NACK/ошибка. |
| AUD-05 | **P1** | `FileTransferResumeTracker.swift:173-182` | BUG | При несовпадении SHA-256 handle закрывается, но `activeStates` и staging остаются. Повторный чанк бьётся в закрытый handle и получает бесконечный NACK на уже записанном offset. | Метаданные с неверным SHA → финал; retry → NACK с offset `10`, а не `0`. | `testHashMismatchResetsReceiverSession` — FAIL: `expected 0, got 10`. | Удалять state/staging, закрывать handle и возвращать NACK с offset `0` либо отдельный terminal error. |
| AUD-06 | **P1** | `ResumableOutboxEngine.kt:241-250`; `FileTransferResumeTracker.swift:59-75` | BUG | Заявленная проверка SHA-256 не работает: отправитель не кладёт `sha256` в `FILE_META`, `FILE_EOF 0x07` отсутствует; получатель принимает файл без проверки. | Любая корректная по размеру, но повреждённая передача будет сохранена как успешная; `expectedHash == nil`. | `contract_tests.py::FILE_META carries and escapes SHA-256` — FAIL. | Добавить `0x07 FILE_EOF` с итоговым SHA-256, вычисленным потоково, или передавать SHA-256 в META; обязательно валидировать. |
| AUD-07 | **P2** | `ResumableOutboxEngine.kt:242` | BUG | JSON собирается интерполяцией без escaping. Имя `a"b.m4a` ломает JSON; имя с `","size":...` может подменить поля. | `{"name":"a"b.m4a","size":1}` не парсится. | `contract_tests.py` — FAIL с конкретным примером. | Использовать `JSONObject`/`kotlinx.serialization`; экранировать имя и ограничить длину. |
| AUD-08 | **P1** | `macOS/AirPaste/NetworkService.swift:111-143` | BUG | Протокол определяется по первому `receive(minimumIncompleteLength: 1)`. TCP может доставить 1–29 байт заголовка; такой AirWire-кадр уйдёт в legacy-ветку и соединение будет закрыто как «unknown packet type». | Первый TCP-сегмент 20 Б от AirWire-кадра → `data.count >= 30 == false` → `handleLegacyPacket`. | `contract_tests.py::AirWire detection buffers at least a full 30-byte header` — FAIL. | Накапливать минимум 30 Б (или до первого байта с version=3) до выбора протокола; завести `ProtocolDetector`. |
| AUD-09 | **P1** | `PersistentLanSession.kt:98-100,123-137` | BUG | `Socket.soTimeout=30_000` убивает фоновый ACK-reader после 30 с простоя; сокет и `outputStream` остаются «живыми», но ACK больше никто не читает. Следующая передача зависает до 15-секундного timeout. | Сервер принимает TCP и молчит 31,5 с; `readerJob.isCompleted == true`. | `audit.PersistentLanSessionIdleReadTimeoutTest` — FAIL. | На `SocketTimeoutException` переподключать reader или закрывать сокет; использовать application keepalive/heartbeat. |
| AUD-10 | **P1** | `server/relay.go:160-164` | BUG | `register` синхронно вызывает `oldClient.conn.Close()` до отправки `init` новому сокету. Close-handshake занимает до ~5 с; новое соединение всё это время не получает `init`/presence. | Reconnect macOS: новый `init` пришёл через `5.002 s`. | `TestReplacementMacInitIsNotBlockedByOldSocket` — FAIL: `5.00231075s`. | Закрывать старый сокет в отдельной goroutine; новый `init` отправлять сразу. |
| AUD-11 | **P2** | `server/relay.go:169-187` | BUG | `unregister` не проверяет, заменён ли клиент. Старый сокет после supersede публикует `offline`, хотя новый уже online. | Android получает `macos offline`, затем `macos online`; при ином планировании останется offline. | `TestSupersededMacSocketDoesNotEmitFalseOffline` — FAIL. | Публиковать `offline` только если `room.peers[role]` всё ещё равен уходящему клиенту; либо не публиковать при supersede. |
| AUD-12 | **P1** | `server/airpaste-relay.service:9`; `relay.go:202-204,270`; `CustomServerRelay.kt:37`; `CustomServerRelay.swift:43`; `AndroidManifest.xml:30`; `Info.plist:5-8` | SECURITY / DESIGN | Публичный relay по умолчанию без токена, принимает `Origin: *`, клиенты по умолчанию ходят по `ws://45.91.248.78:8765`; Android разрешает cleartext глобально, macOS — arbitrary ATS. | `Hub("")` принимает запрос без токена и с `Origin: https://evil.example`. | `TestUnauthenticatedRelayRejectsCrossOriginClient` — FAIL; contract checks для service/Origin/ws — FAIL. | Сделать токен обязательным и генерируемым при установке; WSS + pin/TOFU; allowlist Origin; `allowCleartextTraffic` только для debug/local; убрать публичный IP из дефолта. |
| AUD-13 | **P1** | `macOS/AirPaste/SettingsView.swift:845-850`; Git history `79f1f05`, `6f2b02b` | SECURITY / DESIGN | На момент аудита рекомендуемые Firestore rules были `allow read, write: if true`, а Firebase API keys оставались в истории Git. Rules уже исправлены и добавлены в `firestore.rules`; история очищена. Firebase keys ротированы и ограничены четырьмя нужными API; старые ключи отозваны и возвращают `API key expired`. | Исторически `git show 79f1f05:...` содержал Firebase key; теперь `git grep` по всем refs возвращает 0. | `contract_tests.py` — PASS для rules и Git history; live Auth+Firestore probe — PASS. | Выполнено: `firestore.rules` задеплоены, ключи ротированы/ограничены, клиенты пересобраны. |
| AUD-14 | **P1** | `CryptoManager.kt:36-37,191-194`; `SecurityManager.swift:19,36,116`; `AndroidManifest.xml:23`; backup XML | SECURITY | Мастер-ключ AES хранится открытым Base64 в `SharedPreferences`/`UserDefaults`, Android backup включён и не исключает sharedpref. Комментарий «EncryptedSharedPreferences in production» не соответствует коду. | Прямое чтение `airpaste_crypto.xml`/`defaults` даёт ключ; backup может вынести его с устройства. | Contract checks для EncryptedSharedPreferences/Keychain/backup — FAIL. | Android Keystore + EncryptedSharedPreferences; Keychain `kSecClassGenericPassword`; `allowBackup=false` или явное исключение ключей. |
| AUD-15 | **P2** | `PersistentLanSession.kt:62-65`; `PersistentLanSessionTest.kt:29-32` | REGRESSION | Новый сброс breaker при любом отличии host/port срабатывает на первом же вызове (`activeHost == null`) и нейтрализует `tripCircuitBreakerForTesting`/реальный breaker. | `./gradlew :app:testDebugUnitTest --tests ...PersistentLanSessionTest` — 1 тест FAIL. | Существующий тест проекта, строка 32. | Сбрасывать breaker только при подтверждённом новом mDNS endpoint, а не на любом новом host/port; проверять изменения под `writeMutex`; обновить тест без ослабления семантики. |
| AUD-16 | **P3** | `SentinelService.kt:199,798-801`; `MainActivity.kt:228-251` | REGRESSION / DEAD | `LogcatWatcher` считается удалённым в TASK-046, но запускается; приложение требует `READ_LOGS`, который на обычных устройствах не выдаётся. | Код содержит `setupLogcatWatcher()` и `LogcatWatcher(this)`. | Contract check «Logcat clipboard fallback is not active» — FAIL. | Удалить watcher и шаг READ_LOGS из UI либо вернуть документированный контракт и обосновать. |
| AUD-17 | **P3** | `CloudRelayManager.swift:42-47` | HYGIENE / SECURITY | В production-коде зашит `/Users/test/LittleProjects/AirPaste/local_secrets.json`; fallback ищет локальный секрет по абсолютному пути разработчика. | Путь присутствует в бинарнике. | Contract check «No machine-specific absolute source path» — FAIL. | Убрать абсолютный путь; dev-seed только через переменную окружения/debug-конфиг. |
| AUD-18 | **P1** | `MediaSentinel.kt:27,165`; `SentinelService.kt:629-670`; `ImageCompressor.kt:63-95` | BUG / ANR | `MediaSentinel` работает на `Looper.getMainLooper()`, а его колбэк вызывает `sendMedia()`, который на UI-потоке делает `readBytes()` до 50 МБ или синхронный decode/resize/WebP-compress. | Новый скриншот/фото большого разрешения → главный поток занят секунды, возможен ANR. | `contract_tests.py::Media read/compression runs off the main looper` — FAIL. | Передавать URI в `CoroutineScope(Dispatchers.IO)`/`withContext`, а UI обновлять через main. |
| AUD-19 | **P1** | `SentinelService.kt:510-541`; `NetworkClient.kt:140-202` | SECURITY | Legacy fallback файла пишет `TYPE_FILE` и сырые байты без AES-GCM. Из-за AUD-01 этот путь запускается даже после успешной AirWire-передачи; файл уходит по Wi-Fi открытым текстом. | AirWire `onComplete(false)` → `sendLegacyFile` → `NetworkClient.sendFileStream`, без `CryptoManager`. | `contract_tests.py::Legacy file fallback is encrypted` — FAIL. | Зашифровать legacy file потоково AES-GCM либо удалить plaintext-ветку; fallback не должен нарушать E2EE. |
| AUD-20 | **P1** | `FileTransferManager.swift:61-80`; `WebRTCManager.swift:197-213` | SECURITY | Legacy TCP и WebRTC-приёмники не применяют `lastPathComponent` к имени из сети; `../../.zshrc` может выйти за `Downloads/AirPaste`. | Имя `../../evil` в legacy metadata или WebRTC metadata → запись за пределы save-директории. | `contract_tests.py::Legacy and WebRTC receivers sanitize filenames` — FAIL. | Использовать общий `SafeFilename` helper с проверкой basename и containment. |

## 3. Проверено — это не ошибка / так задумано

| Решение | Почему не дефект |
|---|---|
| AES-256-GCM, 30-байтный header как AAD, HKDF-SHA256 на transfer UUID | Кросс-язычный golden vector Swift ↔ Kotlin совпал; AAD tampering отклоняется. |
| Санитизация `../../evil.txt` через `lastPathComponent` | Опасный путь превращается в `evil.txt` внутри save-директории. Тест PASS. |
| Последовательная отправка файлов (`Channel`, concurrency=1) | Явно выбрано в архитектуре для защиты памяти/сокета; одновременность не обещана. |
| Потоковый SHA-256 на Android | Сама реализация `StreamingFileReader` корректна; проблема в том, что хэш не доходит до META/EOF. |
| Legacy TCP/WebRTC/Firebase оставлены в коде | TASK-042 (Iroh) не внедрён; обратная совместимость намеренна, но документация называет v3 единственным путём. |
| `FirebaseCloudRelay` хранит последний документ | Это ring-buffer-подобный дизайн; потеря промежуточных сообщений — риск дизайна, но не отдельный доказанный баг. |
| Фильтрация `utun*`, `awdl*`, `llw*` в `NWPathMonitor` | Устраняет ложные рестарты на VPN/AirDrop; полезное изменение. |
| Порт 57697 по умолчанию | Намеренная стабилизация; fallback не удалось проверить в CLI-окружении (см. ограничения). |

## 4. Анализ незакоммиченного diff

### Что сделано правильно

1. `SentinelService`: `setupNsd()` больше не перезапускается при каждом `onStartCommand`, если
   `discoveredHost` уже есть.
2. `SentinelService`: при mDNS-resolve сбрасывается Circuit Breaker.
3. `NetworkService`: фильтрация `utun/awdl/llw` уменьшает ложные рестарты.
4. `NetworkService`: стабильный порт 57697 — правильное направление.
5. `ResumableOutboxEngine`: повтор META через 350 мс частично закрывает race после пробуждения.

### Историческая оценка (закрыто remediation)

Эти пункты были подтверждены до исправлений и теперь закрыты:
NSD target ownership, single target wait, ACK-reader reconnect, FILE_EOF/SHA-256,
`NWPathMonitor` IP snapshot, asynchronous `.waiting/.failed` port fallback.

### Что внесено как новый регресс

Регресс Circuit Breaker из первого diff исправлен: сброс выполняется только
через явный `onEndpointChanged()` после валидированного mDNS-перехода.

## 5. Результаты запуска

### `./audit_tests/run_all.sh`

Код возврата: `0`.

| Блок | Результат |
|---|---|
| Static contract/security | **21 passed, 0 failed** |
| Swift transport harness | **30 passed, 0 failed** |
| Swift protocol detector | **7 passed, 0 failed** |
| Swift legacy/WebRTC receiver safety | **5 passed, 0 failed** |
| Swift SecurityManager Keychain | **4 passed, 0 failed** |
| NWListener fallback | **12 passed, 2 NOT TESTED** (unsigned CLI host: `NWError 22 - Invalid argument`) |
| Android `audit.*` (5 классов) | **28 passed, 0 failed**, `BUILD SUCCESSFUL` |
| Go relay tests | **25 passed, 0 failed** |

Итого: **132 passed, 0 failed, 2 NOT TESTED**. Firebase keys удалены из всей
Git-истории; старые ключи отозваны, новые ограничены необходимыми API.

### Live Firebase probe (2026-12-12)

Проверено на проекте `airpaste-relay-1e99b` с новыми Android/iOS ключами:

- anonymous sign-in — PASS;
- запись membership-документа `users/{uid}/rooms/{roomId}` — HTTP 200;
- запись и чтение `airpaste/{roomId}` с ID token — HTTP 200;
- чтение без авторизации — HTTP 403;
- оба старых ключа — `API key expired. Please renew the API key.`

Android audit: `AuditProtocolTest` — 5, `PersistentLanSessionIdleReadTimeoutTest` — 3,
`Task053AckFinalTerminalTest` — 6, `Task055SenderMetaEofTest` — 8,
`Task080SafeCascadeFallbackTest` — 6.

### Другие команды

```text
AIRPASTE_AUDIT_ANDROID_SRC="$PWD/audit_tests/android" \
  ./Android/gradlew -p Android \
  -I "$PWD/audit_tests/android/audit-init.gradle" \
  --no-daemon \
  :app:testDebugUnitTest --tests 'audit.*' --rerun-tasks
28 audit tests completed, 0 failed

./Android/gradlew -p Android :app:testDebugUnitTest :app:assembleDebug :app:assembleRelease
63 app tests, 0 failed; Debug + Release BUILD SUCCESSFUL

./audit_tests/run_go_audit.sh -v
25 tests passed

xcodebuild -project AirPaste.xcodeproj -scheme AirPaste -configuration Debug build
xcodebuild -project AirPaste.xcodeproj -scheme AirPaste -configuration Release build
** BUILD SUCCEEDED ** (both)

xcodebuild ... test -only-testing:AirPasteTests
Scheme AirPaste is not currently configured for the test action.
```

### Ограничения среды

- Нет физического Android и второго macOS-хоста: mDNS, Wi-Fi↔LTE, Doze, MIUI,
  `NWPathMonitor`, реальные 126 МБ и 200+ МБ передачи не проверены end-to-end.
- `NWListener` не запускается из неподписанного CLI-хоста, поэтому fallback порта
  оставлен как **непроверенный**, а не как подтверждённый баг.
- Xcode-схема не содержит test action; macOS XCTest-таргет не запускался. Вместо него
  реальные transport-файлы скомпилированы в отдельный audit harness.
- Runtime-проверки protocol detector, Keychain, media dispatch, legacy encryption,
  filename sanitization и relay проходят в JVM/CLI harness. Реальные Keystore/
  Keychain на device, mDNS и signed NWListener требуют device/emulator и signed host.

## 6. Исходный приоритетный план (выполнен)

### Немедленно (P0, до любой передачи файлов)

1. Исправить `ACK_FINAL.byteOffset` на конец файла и завершать Android transfer по
   `ACK_FINAL` + status byte.
2. Запретить path traversal-крайние случаи (`/`, `.`, `..`, NUL) и сделать
   collision-safe destination.
3. Ввести реальную проверку целостности: `FILE_EOF 0x07` с SHA-256 либо `sha256` в META.
4. Не коммитить файл, пока `contiguousBytesWritten != totalSize`; при SHA mismatch
   полностью сбрасывать сессию.

### Затем (P1)

5. Переписать определение протокола в `NetworkService` на buffered detector (≥30 Б).
6. Исправить idle ACK-reader: reconnect/close на `SocketTimeoutException`.
7. В Go relay: асинхронно закрывать superseded socket и не публиковать ложный `offline`.
8. Сделать auth token обязательным, перейти на WSS, ограничить Origin.
9. Перевести мастер-ключи в Keystore/Keychain, отключить backup ключей.
10. Исправить/обновить Firestore rules; ротировать ключи и очистить Git-историю.
11. Перенести media read/compress на `Dispatchers.IO`; запретить plaintext legacy-file.
12. Санитизировать имена во всех трёх приёмниках (AirWire, legacy TCP, WebRTC).

### После стабилизации (P2-P3)

13. Исправить регресс Circuit Breaker и добавить тест на смену endpoint.
14. Удалить `LogcatWatcher`/`READ_LOGS` либо вернуть его в документированный контракт.
15. Убрать dev-путь и публичный cleartext IP из production defaults.
16. Синхронизировать 512 КБ / 1 МБ и статус Iroh в документации.

## 7. Артефакты

- `audit_tests/swift/AuditHarness.swift` — реальные transport-файлы macOS: ACK_FINAL/EOF,
  точный размер, безопасные имена, collision-suffix, hash-mismatch cleanup.
- `audit_tests/android/AuditProtocolTest.kt` — реальный Android-кодек и golden vector.
- `audit_tests/android/PersistentLanSessionIdleReadTimeoutTest.kt` — реальный idle-таймаут.
- `audit_tests/go/relay_audit_test.go` — реальный Go relay: supersede/presence,
  fail-closed без токена, Origin allowlist.
- `audit_tests/python/contract_tests.py` — контрактные проверки безопасности/исходников:
  META/EOF, protocol detector, secrets/backup, media, legacy/WebRTC.
- `audit_tests/run_all.sh` — единая команда.
