# AirPaste audit tests

Изолированный набор проверок аудита. Он **не изменяет** `Android/`, `macOS/` или `server/`.

## Одна команда

```bash
./audit_tests/run_all.sh
```

Код возврата `1` означает подтверждённый дефект, провал контрактной проверки или
сбой сборки/запуска harness. Остальные проверки при этом всё равно выполняются.
Подробный разбор — в [`AUDIT_REPORT.md`](AUDIT_REPORT.md).

## Состав

| Папка | Что проверяет |
|---|---|
| `swift/AuditHarness.swift` | Реальные `StreamFrameParser.swift`, `FileTransferResumeTracker.swift`, `AirWireReceiverActor.swift`: HKDF, границы фреймов, ACK_FINAL, FILE_EOF/SHA-256, перезапись файлов, path traversal, усечённый файл. |
| `swift/ProtocolDetectorAudit.swift` | Реальный `ProtocolDetector.swift`: неполный 30-байтный заголовок, маркеры `0x22`/`0x23`, склеенные кадры, legacy EOF и немедленная маршрутизация файловых маркеров. |
| `swift/LegacyReceiverSafetyAudit.swift` | Реальные `FileTransferManager.swift` и `FileTransferResumeTracker.swift`: общий `SafeFilename`-конвейер, collision-safe commit, containment и 255-байтный лимит имени. |
| `swift/SecurityManagerKeychainTest.swift` | Реальный `SecurityManager.swift`: миграция legacy-ключа в Keychain, повторный запуск, `clearKey`, отбрасывание невалидного ключа и ротация. |
| `swift/NetworkListenerFallbackTest.swift` | Реальное поведение `NWListener` при занятом порту и применимость fallback из `NetworkService`. |
| `android/` | Все JVM-тесты пакета `audit.*`: golden vector, idle ACK-reader, терминальный ACK_FINAL и sender-side FILE_META/FILE_EOF. |
| `go/` | Реальный Go relay, собранный во временной копии: reconnect race, presence и закрытый unauthenticated/cross-origin доступ. |
| `python/` | Контрактные проверки по исходникам и Git-истории: SHA-256 в `FILE_META`, хранение ключей, Firestore rules, cleartext, утёкшие Firebase keys. |

`run_all.sh` собирает каждый Swift-harness ровно один раз и запускает все Android
`audit.*`-тесты одним вызовом Gradle с `--rerun-tasks`. Сбой компиляции или ненулевой
код возврата любого harness переводит итоговый код в `1`, но не останавливает
остальные проверки.

## Требования

- macOS + Xcode Command Line Tools (`swiftc`, `Network.framework`);
- Go 1.22+;
- Python 3.10+.

Android JVM-тесты также включены в `run_all.sh`. Отдельный запуск:

```bash
AIRPASTE_AUDIT_ANDROID_SRC="$PWD/audit_tests/android" \
  ./Android/gradlew -p Android \
  -I "$PWD/audit_tests/android/audit-init.gradle" \
  --no-daemon \
  :app:testDebugUnitTest --tests 'audit.*' --rerun-tasks
```

`audit.*` включает `AuditProtocolTest`, `PersistentLanSessionIdleReadTimeoutTest`,
`Task053AckFinalTerminalTest`, `Task055SenderMetaEofTest` и
`Task080SafeCascadeFallbackTest`. Тест
`PersistentLanSessionIdleReadTimeoutTest` намеренно занимает около 31 секунды:
он воспроизводит потерю фонового ACK-ридера после 30-секундного простоя.

`--rerun-tasks` обязателен: init-скрипт добавляет внешний `srcDir`, и AGP может
оставить задачу `compileDebugUnitTestKotlin` в состоянии `UP-TO-DATE` или собрать
только часть внешних файлов. `--no-daemon` гарантирует, что init-скрипт увидит
`AIRPASTE_AUDIT_ANDROID_SRC`, а не окружение ранее запущенного Gradle daemon.
