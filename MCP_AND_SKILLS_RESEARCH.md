# Каталог MCP-серверов, Agent Skills и архитектурных паттернов для задач AirPaste (TASK-031 — TASK-036 + UI Material 3)

Этот документ содержит проверенные открытые репозитории со скиллами (`SKILL.md`), MCP-серверами (Model Context Protocol), профильными библиотеками и низкоуровневыми инженерными паттернами для реализации кастомного WebSocket-ретранслятора, клиентских модулей macOS/Android без утечек памяти (OOM) и редизайна интерфейса под **Material Design 3 Expressive (Material You)**.

---

## 1. Сводная матрица инструментов по задачам

| Задача | Рекомендуемые Agent Skills (`SKILL.md`) | Рекомендуемые MCP-серверы | Ключевые библиотеки и системные API | Главный паттерн защиты памяти и сети |
| :--- | :--- | :--- | :--- | :--- |
| **TASK-031**: Серверный демон AirPaste Relay (Go) | [samber/cc-skills-golang](https://github.com/samber/cc-skills-golang) (`golang-performance`, `golang-concurrency`, `golang-safety`, `golang-security`) | `gopls` MCP (встроен в `cc-skills-golang`), [labeveryday/network-mcp](https://github.com/labeveryday/network-mcp) | [coder/websocket](https://github.com/coder/websocket) (0 внешних зависимостей, 0-alloc чтение/запись) или [gobwas/ws](https://github.com/gobwas/ws) (zero-copy upgrade) | Потоковый `io.CopyBuffer` через `sync.Pool` буферов по 32–64 КБ (`c.Reader` -> `peer.Writer`) без выгрузки всего файла в RAM; `GOMEMLIMIT=15MiB` |
| **TASK-032**: macOS WebSocket-клиент, Presence и Menu Bar | [twostraws/Swift-Agent-Skills](https://github.com/twostraws/swift-agent-skills) (`Swift Concurrency Pro`, `SwiftUI Performance Audit`), [hmohamed01/swift-development](https://github.com/hmohamed01/swift-development) | [kimsungwhee/apple-docs-mcp](https://github.com/kimsungwhee/apple-docs-mcp), [getsentry/MobileBuildMCP](https://github.com/getsentry/MobileBuildMCP), [r-huijts/xcode-mcp-server](https://github.com/r-huijts/xcode-mcp-server) | Нативный [URLSessionWebSocketTask](https://developer.apple.com/documentation/foundation/urlsessionwebsockettask), `NWPathMonitor`, `FileHandle` | `autoreleasepool` внутри цикла чтения чанков, запись напрямую в `.part`-файл через `FileHandle`, `finishTasksAndInvalidate()` при закрытии во избежание утечки `URLSession` |
| **TASK-033**: macOS Настройки Custom Relay и качество | [twostraws/Swift-Agent-Skills](https://github.com/twostraws/swift-agent-skills) (`SwiftUI Pro`, `Swift Security Expert`) | [mediar-ai/mcp-server-macos-use](https://github.com/mediar-ai/mcp-server-macos-use) (Accessibility-проверка UI macOS) | SwiftUI (`@Observable` / `ObservableObject`), `ContinuousClock` для замера RTT пинга | Замер RTT через нативный `webSocketTask.sendPing` с таймаутом 3 с; хранение токена в Keychain |
| **TASK-034**: Android WebSocket-клиент, живучесть и каскад | [android/skills](https://github.com/android/skills), [dpconde/claude-android-skill](https://github.com/dpconde/claude-android-skill), [rcosteira79/android-skills](https://github.com/rcosteira79/android-skills) | [mobile-next/mobile-mcp](https://github.com/mobile-next/mobile-mcp), [TiagoDanin/Android-Debug-Bridge-MCP](https://github.com/TiagoDanin/Android-Debug-Bridge-MCP) | [OkHttp WebSocket](https://javadoc.io/doc/com.squareup.okhttp3/okhttp/3.12.5/okhttp3/WebSocket.html), `ConnectivityManager.NetworkCallback` | Реакция на смену сети через `NetworkCallback` (вместо слепого поллинга), Full Jitter Exponential Backoff, `pingInterval(20, SECONDS)` |
| **TASK-035**: Android Стриминг оригинала фото и настройки | [skydoves/compose-performance-skills](https://github.com/skydoves/compose-performance-skills), [drjacky/claude-android-ninja](https://github.com/drjacky/claude-android-ninja) | [mobile-next/mobile-mcp](https://github.com/mobile-next/mobile-mcp), [landicefu/android-adb-mcp-server](https://github.com/landicefu/android-adb-mcp-server) | `ContentResolver.openInputStream`, `Okio` `ByteString`, `javax.crypto.Cipher` | Чтение из `ContentResolver` фиксированным буфером 64 КБ (`ByteArray(65536)`) с контролем `webSocket.queueSize() < 4MB` (Backpressure), чтобы не превысить лимит OkHttp в 16 МБ и не вызвать OOM |
| **TASK-036**: Сквозной QA-тест-план и проверка фоллбэков | `golang-testing` и `golang-benchmark` из [samber/cc-skills-golang](https://github.com/samber/cc-skills-golang) | [mobile-next/mobile-mcp](https://github.com/mobile-next/mobile-mcp) + [mediar-ai/mcp-server-macos-use](https://github.com/mediar-ai/mcp-server-macos-use) | `adb shell svc wifi/data`, `dumpsys meminfo`, `go test -race` | Автоматизированное переключение интерфейсов и снятие дампов памяти до/после передачи 30 МБ фото |
| **Бонус (TASK-023)**: Android UI — Material Design 3 Expressive | [hamen/material-3-skill](https://github.com/hamen/material-3-skill/blob/master/skills/material-3/SKILL.md), [skydoves/compose-performance-skills](https://github.com/skydoves/compose-performance-skills), [Meet-Miyani/compose-skill](https://github.com/Meet-Miyani/compose-skill) | [mobile-next/mobile-mcp](https://github.com/mobile-next/mobile-mcp) (`mobile_list_elements_on_screen` + скриншоты) | `androidx.compose.material3` (M3 Expressive), `Coil 3` | Чтение прогресса передачи строго в Draw-фазе (`Modifier.drawWithContent`), даунсэмплинг превью до `256x256`, тональная элевация вместо теней |

---

## 2. Подробный разбор по каждой задаче: Скиллы, MCP и как писать код без нагрузки на память и сеть

### [TASK-031] Серверный демон AirPaste Relay на Go (`relay-server`)

#### Какие скиллы и MCP скачать и подключить
1. **[samber/cc-skills-golang](https://github.com/samber/cc-skills-golang)** — коллекция из 30+ модульных скиллов для промышленной разработки на Go.
   * **Команда установки:**
     ```bash
     npx skills add https://github.com/samber/cc-skills-golang --all
     # Или точечно только нужные для демона:
     npx skills add https://github.com/samber/cc-skills-golang --skill golang-performance
     npx skills add https://github.com/samber/cc-skills-golang --skill golang-concurrency
     npx skills add https://github.com/samber/cc-skills-golang --skill golang-safety
     npx skills add https://github.com/samber/cc-skills-golang --skill golang-security
     ```
   * **Что дают эти скиллы:** `golang-performance` обучает агента работе с `sync.Pool`, избеганию escape-аллокаций в кучу и профилированию `pprof`; `golang-concurrency` предотвращает утечки горутин и дедлоки на мьютексах комнат (`roomId`); `golang-safety` защищает от паник при работе со слайсами и закрытыми каналами.
2. **Библиотека WebSocket для Go:**
   * **[coder/websocket](https://github.com/coder/websocket)** (бывший `nhooyr/websocket`) — **0 внешних зависимостей**, нативная поддержка `context.Context`, потоковые `c.Reader(ctx)` и `c.Writer(ctx, websocket.MessageBinary)` с **Zero-Allocation** чтением/записью и безопасными конкурентными записями. В отличие от архивированного [gorilla/websocket](https://pkg.go.dev/github.com/gorilla/websocket), не требует ручного управления дедлайнами и не течет по памяти при обрывах.
   * Альтернатива для ультра-низкого потребления при тысячах соединений: **[gobwas/ws](https://github.com/gobwas/ws)** (поддерживает zero-copy upgrade без промежуточных буферов на этапе HTTP Handshake).

#### Как писать код Go-релея, чтобы уложиться в ~10 МБ RAM при передаче файлов по 30–50 МБ
Главная ошибка при написании WebSocket-релеев — вызов `c.Read(ctx)` (или `ReadMessage` в Gorilla), который вычитывает **весь** WebSocket-фрейм или сообщение целиком в память (`[]byte` на 30 МБ), а затем пересылает его второму пиру. При передаче двух фото сервер сразу выйдет за 60–100 МБ RAM.

* **Решение 1: Потоковый проброс (`io.CopyBuffer`) без буферизации сообщения целиком:**
  Используйте потоковый интерфейс `c.Reader(ctx)` и `peer.Writer(ctx, msgType)` в [coder/websocket](https://github.com/coder/websocket) вместе с глобальным `sync.Pool` буферов по 32 КБ:
  ```go
  var bufPool = sync.Pool{
      New: func() any {
          b := make([]byte, 32*1024) // 32 KB фиксированный чанк
          return &b
      },
  }

  func relayFrame(ctx context.Context, src, dst *websocket.Conn) error {
      msgType, reader, err := src.Reader(ctx)
      if err != nil {
          return err
      }
      writer, err := dst.Writer(ctx, msgType)
      if err != nil {
          return err
      }
      bufPtr := bufPool.Get().(*[]byte)
      defer bufPool.Put(bufPtr)

      // Байты перетекают из сокета отправителя в сокет получателя кусками по 32 КБ!
      // Даже если летит 100 МБ файл, потребление памяти релея = ровно 32 КБ.
      if _, err := io.CopyBuffer(writer, reader, *bufPtr); err != nil {
          return err
      }
      return writer.Close()
  }
  ```
* **Решение 2: Отключение `permessage-deflate` сжатия на сервере:**
  В спецификации [gorilla/websocket#203](https://github.com/gorilla/websocket/issues/203) и [coder/websocket](https://github.com/coder/websocket) окна сжатия Deflate выделяют по 300–500 КБ на каждое соединение, а поскольку полезная нагрузка AirPaste **уже зашифрована AES-256-GCM** (высокая энтропия) и сжата (WebP/JPEG), сжатие WebSocket дает 0% экономии трафика и только сжигает CPU и RAM. Обязательно устанавливайте `CompressionMode: websocket.CompressionDisabled`.
* **Решение 3: Сравнение токена за константное время и лимит памяти рантайма:**
  * Проверяйте заголовок `Authorization: Bearer <token>` через `subtle.ConstantTimeCompare`, чтобы исключить timing-атаки.
  * В `airpaste-relay.service` (systemd) задайте `Environment="GOMEMLIMIT=15MiB"` и `MemoryMax=25M` — сборщик мусора Go 1.26 будет удерживать кучу строго в пределах 10–12 МБ.

---

### [TASK-032] и [TASK-033] Контур macOS: `CustomServerRelay.swift`, Presence, Menu Bar и Настройки

#### Какие скиллы и MCP скачать и подключить
1. **[twostraws/Swift-Agent-Skills](https://github.com/twostraws/Swift-Agent-Skills)** — курируемый каталог скиллов для Swift и macOS от автора Hacking with Swift (Paul Hudson), включающий `Swift Concurrency Pro`, `SwiftUI Pro`, `SwiftUI Performance Audit` и `Swift Security Expert`.
2. **[hmohamed01/swift-development](https://github.com/hmohamed01/swift-development)** — скилл `SKILL.md` с паттернами SwiftUI, `@Observable` и современного `async/await` для macOS/iOS:
   ```bash
   git clone https://github.com/hmohamed01/swift-development.git ~/.claude/skills/swift-development
   ```
3. **[kimsungwhee/apple-docs-mcp](https://github.com/kimsungwhee/apple-docs-mcp)** — MCP-сервер для прямого поиска по официальной документации Apple (`URLSessionWebSocketTask`, `NWPathMonitor`, `AppKit`, `SwiftUI`) и расшифровкам сессий WWDC:
   ```bash
   npx -y @kimsungwhee/apple-docs-mcp@latest
   ```
4. **[getsentry/MobileBuildMCP](https://github.com/getsentry/MobileBuildMCP)** или **[r-huijts/xcode-mcp-server](https://github.com/r-huijts/xcode-mcp-server)** — MCP-серверы для сборки `.xcodeproj`, чтения диагностических ошибок компилятора Swift и запуска тестов напрямую агентом.
5. **[mediar-ai/mcp-server-macos-use](https://github.com/mediar-ai/mcp-server-macos-use)** — MCP-сервер, позволяющий агенту инспектировать дерево Accessibility нативных macOS-приложений, проверять отображение Menu Bar и тестировать клики в `SettingsView`.

#### Как писать код `URLSessionWebSocketTask` на macOS без утечек памяти и зависаний
В [URLSessionWebSocketTask](https://developer.apple.com/documentation/foundation/urlsessionwebsockettask) есть две известные ловушки управления памятью на macOS (зафиксированные в частности в [StackOverflow #77405994](https://stackoverflow.com/questions/77405994/internal-instances-of-urlsession-of-urlsessionwebsockettask-are-not-being-re)):
1. **Утечка `URLSession` и делегата (Retain Cycle):**
   `URLSession(configuration:delegate:delegateQueue:)` держит **сильную (strong) ссылку** на свой `delegate`. При каждом реконнекте нельзя создавать новый `URLSession`, не вызвав у старого `session.invalidateAndCancel()`. Лучше использовать один `URLSession` и пересоздавать только `URLSessionWebSocketTask`, либо вызывать `invalidateAndCancel()` в `onDisappear` / при смене URL сервера.
2. **Прием больших файлов (15–30 МБ) чанками без пиков в RAM:**
   * Установите `webSocketTask.maximumMessageSize = 2 * 1024 * 1024` (2 МБ), а файлы и оригиналы фото передавайте **последовательностью бинарных чанков по 64 КБ** с заголовком протокола AirPaste (`[ChunkType][TransferID][Offset/Length][EncryptedPayload]`).
   * Внутри цикла `while isConnected { let message = try await task.receive() }` оборачивайте обработку каждого бинарного фрейма в `autoreleasepool { ... }` и сразу дописывайте расшифрованные 64 КБ в открытый `FileHandle` временного `.part`-файла на диске. Так в памяти Mac в любой момент времени будет находиться только один чанк в 64 КБ, даже если передается 50 МБ RAW-фото.
3. **Точный замер пинга в `SettingsView` (TASK-033):**
   Используйте `ContinuousClock` и нативный управляющий фрейм Ping (RFC 6455 Opcode `0x9`):
   ```swift
   let clock = ContinuousClock()
   let start = clock.now
   webSocketTask.sendPing { error in
       let elapsedMs = start.duration(to: clock.now).components.attoseconds / 1_000_000_000_000_000
       // Обновить UI статуса в SettingsViewModel
   }
   ```

---

### [TASK-034] и [TASK-035] Контур Android: `CustomServerRelay.kt`, живучесть сети и стриминг оригинала фото

#### Какие скиллы и MCP скачать и подключить
1. **[android/skills](https://github.com/android/skills)** — официальный репозиторий скиллов от команды Android Developer Relations (Google).
   * **Установка:**
     ```bash
     android skills add --all
     # Или через плагин агента:
     # /plugin marketplace add android/skills
     ```
2. **[dpconde/claude-android-skill](https://github.com/dpconde/claude-android-skill)** и **[rcosteira79/android-skills](https://github.com/rcosteira79/android-skills)** — скиллы по чистой архитектуре Android, корутинам, `StateFlow`, фоновым сервисам и сетевому слою:
   ```bash
   git clone https://github.com/dpconde/claude-android-skill.git ~/.claude/skills/claude-android-skill
   git clone https://github.com/rcosteira79/android-skills.git ~/.claude/skills/android-skills
   ```
3. **[drjacky/claude-android-ninja](https://github.com/drjacky/claude-android-ninja)** — комплексный скилл (`SKILL.md` + `references/`) для современного стека Kotlin, Coroutines, OkHttp и Material 3.

#### Как писать код `OkHttp WebSocket` и стриминга фото (`TASK-034`, `TASK-035`) без OOM и жора батареи
1. **Защита от переполнения буфера OkHttp (16 MB Hard Limit) и `OutOfMemoryError` при отправке 30 МБ фото:**
   * В [OkHttp WebSocket](https://javadoc.io/doc/com.squareup.okhttp3/okhttp/3.12.5/okhttp3/WebSocket.html) метод `webSocket.send(ByteString)` помещает данные во внутреннюю очередь в оперативной памяти. Если размер очереди (`webSocket.queueSize()`) превышает **16 МБ** (константа `MAX_QUEUE_SIZE` внутри `RealWebSocket`), OkHttp **принудительно разрывает соединение с кодом 1009** или вызывает OOM на слабых устройствах, если прочитать 30 МБ файл целиком через `readBytes()`.
   * **Правильный паттерн потоковой отправки (Zero-OOM Chunked Streaming):**
     1. Никогда не вызывайте `BitmapFactory.decodeStream` или `InputStream.readBytes()` в режиме «Оригинальное качество» (`TASK-035`). Это сохраняет все метаданные **EXIF** (GPS, настройки камеры, цветовой профиль) и затрачивает 0 МБ на декодирование Bitmap.
     2. Открывайте поток напрямую: `contentResolver.openInputStream(uri)?.use { input -> ... }`.
     3. Читайте поток одним переиспользуемым буфером `val buffer = ByteArray(64 * 1024)` (64 КБ).
     4. Шифруйте каждый чанк 64 КБ (`CryptoManager.encryptChunk`) и отправляйте через `webSocket.send(ByteString.of(encryptedChunk, 0, encryptedChunk.size))`.
     5. **Backpressure (контроль очереди):** перед чтением следующего чанка проверяйте размер очереди сокета:
        ```kotlin
        while (webSocket.queueSize() > 2 * 1024 * 1024L) { // Держим в памяти не более 2 МБ!
            delay(15) // Ждем, пока сокет выгрузит чанки в сеть
        }
        ```
     Благодаря этому паттерну отправка фотографии размером 30 МБ или видео в 500 МБ потребует не более **2–3 МБ оперативной памяти** и никогда не уронит `SentinelService`.
2. **Энергоэффективное переподключение Wi-Fi ↔ 4G LTE без опроса сети:**
   * Не используйте бесконечный таймер реконнекта при отсутствии интернета (это будит радиомодуль и сажает батарею).
   * Подпишитесь на `ConnectivityManager.registerDefaultNetworkCallback(...)`.
   * Когда срабатывает `onAvailable(network)` или `onCapabilitiesChanged` (смена транспорта `TRANSPORT_WIFI` ↔ `TRANSPORT_CELLULAR`), немедленно сбрасывайте счётчик бэкоффа и вызывайте переподключение WebSocket.
   * При ошибках сервера используйте **Exponential Backoff + Full Jitter**:
     `delayMs = Random.nextLong(500L, minOf(60_000L, 1000L * (1 shl attempt)))`.
   * В `OkHttpClient.Builder` задайте `.pingInterval(25, TimeUnit.SECONDS)` — это удерживает NAT-таблицу мобильного оператора открытой и позволяет за 25 секунд обнаружить «полуоткрытый» (half-open) сокет при пропаже связи.

---

### [Бонус / TASK-023 & TASK-035] Скиллы для красивого оформления Android UI (Material Design 3 Expressive / Material You)

Для того чтобы экран настроек `TASK-035` и общий интерфейс Android выглядели современно, плавно и не тормозили при отрисовке прогресса передачи файлов, используйте следующие три специализированных репозитория скиллов:

1. **[hamen/material-3-skill](https://github.com/hamen/material-3-skill/blob/master/skills/material-3/SKILL.md)** — специализированный скилл по **Material Design 3 и обновлению Google I/O 2026 (M3 Expressive)**.
   * **Как установить:**
     ```bash
     git clone https://github.com/hamen/material-3-skill.git ~/.claude/skills/material-3-skill
     ```
   * **Что внутри:**
     - Полная система токенов цвета (`surfaceContainerLowest` ... `surfaceContainerHighest`, `primaryContainer`, `outlineVariant`), запрещающая хардкод `Color(0x...)` и использование теней вместо тональной элевации.
     - Токены скруглений M3 Expressive (`small = 8.dp` для полей ввода, `medium = 12.dp` для карточек, `large-increased = 20.dp`, `full` для кнопок и индикаторов статуса).
     - Пружинная физика анимаций (`MotionScheme` / spring-based physics вместо линейных кривых).
     - Встроенная процедура **MD3 Compliance Audit** (`/material-3 audit`), оценивающая интерфейс по 10 категориям (цвет, типографика, формы, отступы 8dp, контраст WCAG 4.5:1, размеры зон нажатия $\ge 48\text{dp}$).
2. **[skydoves/compose-performance-skills](https://github.com/skydoves/compose-performance-skills)** — библиотека из 26 узкоспециализированных скиллов по производительности **Jetpack Compose** от автора книги *Jetpack Compose Mechanisms* (Jaewoong Eum / skydoves).
   * **Как установить в проект:**
     ```bash
     git clone https://github.com/skydoves/compose-performance-skills.git ~/.claude/skills-sources/compose-performance-skills
     ~/.claude/skills-sources/compose-performance-skills/scripts/install-skills.sh
     ```
   * **Критически важные скиллы из этого набора для AirPaste:**
     - `recomposition/` — как передавать прогресс загрузки файла (0..100%) через лямбду `progress: () -> Float` и читать его только в фазе отрисовки (`Modifier.drawWithContent` / `graphicsLayer`), чтобы **0 раз перекомпоновывать экран** во время стриминга чанков по WebSocket.
     - `stability/` — диагностика и маркировка `@Immutable` / `@Stable` моделей состояния (`ServerStatusUiState`), чтобы карточки настроек не перерисовывались при мигании индикатора пинга.
     - `side-effects/` — правильный сбор потоков статуса WebSocket через `collectAsStateWithLifecycle()`.
3. **[Meet-Miyani/compose-skill](https://github.com/Meet-Miyani/compose-skill)** и **[haidrrrry/compose-kotlin-agent-skills](https://github.com/haidrrrry/compose-kotlin-agent-skills)** — готовые шаблоны архитектуры MVI/MVVM, адаптивных `Scaffold` и `NavigationBar` для Compose:
   ```bash
   git clone https://github.com/Meet-Miyani/compose-skill.git ~/.claude/skills/compose-skill
   git clone https://github.com/haidrrrry/compose-kotlin-agent-skills.git ~/.claude/skills/compose-kotlin-agent-skills
   ```

---

### [TASK-036] MCP-серверы для комплексного сквозного QA-тестирования (Android + macOS + Сеть)

Для автоматического прогона всех 4 сценариев `TASK-036` (задержка < 250 мс, передача 30 МБ фото без OOM, мгновенный Presence при отключении Wi-Fi, фоллбэк при остановке `airpaste-relay`) рекомендуется связка из трех MCP-серверов:

1. **[mobile-next/mobile-mcp](https://github.com/mobile-next/mobile-mcp)** (10.3k+ звёзд) — главный MCP-сервер для управления реальным Android-устройством и эмулятором без нагрузки на RAM телефона.
   * **Быстрая установка:**
     ```bash
     npx @mobilenext/mobile-mcp@latest install
     ```
   * **Чем полезен для TASK-036:**
     - Работает через нативное дерево Accessibility (`mobile_list_elements_on_screen`) — не тратит токены на постоянное распознавание картинок и отвечает за ~100–150 мс.
     - Имеет встроенный инструмент **`mobile_clipboard`** (чтение и запись буфера обмена устройства для замера задержки синхронизации), **`mobile_get_device_logs`** (чтение `logcat` для проверки каскада `TCP -> Custom WS -> Firebase`) и **`mobile_take_screenshot`**.
2. **[TiagoDanin/Android-Debug-Bridge-MCP](https://github.com/TiagoDanin/Android-Debug-Bridge-MCP)** или **[MrNewDelhi/adb-mcp](https://github.com/MrNewDelhi/adb-mcp)** — низкоуровневый ADB MCP для системных стресс-тестов:
   * Позволяет агенту программно переключать Wi-Fi и мобильные данные (`adb shell svc wifi disable` / `adb shell svc wifi enable`) для сценария 3 (Presence) и снимать точный профиль памяти `adb shell dumpsys meminfo com.example.airpaste` до, во время и после передачи 30 МБ фотографии (сценарий 2 — проверка отсутствия утечек Dalvik/Native Heap).
3. **[mediar-ai/mcp-server-macos-use](https://github.com/mediar-ai/mcp-server-macos-use)** — позволяет агенту параллельно проверять на стороне Mac, что статус в Menu Bar сменился на `Android: не в сети` в течение < 1 секунды после выключения Wi-Fi на смартфоне.
