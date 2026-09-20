# Active Context: AirPaste

## 1. Текущее состояние репозитория
* **Активная ветка:** `main`
* **Текущий коммит:** `7810b3c` (*Fix image overwrite on Mac for batch transfer*, 4 августа 2026).
* **Состояние рабочей директории:** Чистая (`working tree clean`).
* **Статус компиляции:** 
  * Android: `BUILD SUCCESSFUL in 33s` (скрипт `./build_android.sh`).
  * macOS: `** BUILD SUCCEEDED **` (`xcodebuild`).
* **Резервная ветка с новым гибридным движком:** `feature/hybrid-network-engine` (содержит реализацию Ktor Sockets и чанкового шифрования).

---

## 2. Контекст последних решений пользователя
* Пользователь выразил усталость от поломок и нестабильности, возникших в процессе экспериментов с принудительным WebRTC и попытками переписывания сети.
* Было принято решение: **надёжно зафиксировать и сохранить всё новое в отдельную ветку**, вернуть `main` в проверенный рабочий коммит, в котором уже исправлены баги шаринга, но ещё нет нестабильных сетевых мутаций, и составить исчерпывающую документацию проекта в `Memory Bank`.

---

## 3. Итоги мозгового штурма Swarm 2.0 и Активный фокус
Сессия глубокого аудита завершена тремя субагентами:
* 🏛 [`round_1_architect.md`](file:///Users/test/LittleProjects/AirPaste/.memory_bank/brainstorms/session_01_repo_audit/round_1_architect.md) (Архитектура AirWire v2, DTO, двунаправленный обмен, EchoGuard).
* 🛡 [`round_1_critic.md`](file:///Users/test/LittleProjects/AirPaste/.memory_bank/brainstorms/session_01_repo_audit/round_1_critic.md) (Вскрыто 10 критических уязвимостей, включая передачу файлов открытым текстом и хранение ключей в открытом виде).
* ⚡️ [`round_1_pragmatist.md`](file:///Users/test/LittleProjects/AirPaste/.memory_bank/brainstorms/session_01_repo_audit/round_1_pragmatist.md) (KISS-решения: `TCP_NODELAY`, 64 КБ буферы, устранение 1-КБ аномалии, отказ от WebRTC).

### Текущий активный фокус (Active Focus):
1. **TASK-000 (Ликвидация 6-часового таймаута Android 14/15, 24/7 фоновая живучесть и защита буфера обмена):**
   * **Статус:** ЗАВЕРШЕНО И ПРОТЕСТИРОВАНО НА ФИЗИЧЕСКОМ УСТРОЙСТВЕ (Xiaomi Redmi Note 10S).
   * **Спецификация:** [000-android-background-persistence.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/tasks/000-android-background-persistence.md).
   * **Результаты тестов:**
     - Сборка Gradle: **BUILD SUCCESSFUL in 13s**.
     - Установка: Streamed install на `8L79S4INLZXWLNPB`.
     - `dumpsys`: служба запущена с `FOREGROUND_SERVICE_CONNECTED_DEVICE`, процесс в `deviceidle whitelist`.
     - Буфер обмена: мгновенная передача текста на Mac (`pbpaste` подтвержден).
     - Xiaomi MIUI/HyperOS: применены `AUTO_REVOKE_PERMISSIONS_IF_UNUSED: ignore`, `10020 allow`, `10008 allow`, `10017 allow`.
     - Бэкап APK сохранен в `Android/backups/base_backup_stable.apk`.

2. **Выполненные задачи бэклога:**
   * **TASK-013 – TASK-022:** Полностью завершены и закоммичены.
   * **TASK-028 (Настраиваемый Cloud Relay BYOK, изоляция секретов и интерактивное руководство):** Полностью завершено, протестировано и закоммичено. Секреты исключены из репозитория, добавлена валидация Firestore REST HTTP 200, нативный UI без эмодзи, динамический рестарт FirebaseApp на macOS, защита сокетов на Android, проведена визуальная полировка симметрии тумблеров и кнопок.

3. **Зафиксированные правила и уроки взаимодействия:**
   * **Железное правило обработки багов:** При сообщении пользователем о любом дефекте или баге агент **КАТЕГОРИЧЕСКИ НЕ ИМЕЕТ ПРАВА** сразу приступать к правкам кода. Агент обязан немедленно переключиться в роль **Планировщика (Planner)**, прочитать `.agents/agents/planner.md`, провести аудит, составить пошаговый план и получить разрешение пользователя на переход к роли Разработчика.

4. **Зафиксированные инициативы для будущих этапов:**
   * **Локализация:** Отдельное глубокое исследование для бесшовной сквозной локализации macOS/Android без поломок интерфейса.
   * **Эпик 9 (TASK-023):** Полная переработка интерфейса Android: исследование UI/UX MCP, современный дизайн (Jetpack Compose), анимации, чаты устройств, меню настроек и встроенный просмотрщик логов ([`023-android-modern-ui-redesign-and-mcp-research.md`](file:///Users/test/LittleProjects/AirPaste/.memory_bank/tasks/023-android-modern-ui-redesign-and-mcp-research.md)).
   * **Эпик 3 (TASK-024):** Двунаправленная передача Mac -> Android с умным плавающим Hover Drop Window в Menu Bar, очередью отправки Outbox, устойчивостью к закрытию крышки/разрывам и сервером приема на Android ([`024-bidirectional-transfer-and-menubar-drop-target.md`](file:///Users/test/LittleProjects/AirPaste/.memory_bank/tasks/024-bidirectional-transfer-and-menubar-drop-target.md)).
   * **Эпик 10 (TASK-025):** Автономная локальная активация прав на Android (On-Device Wireless ADB / Self-Pairing без ПК и Shizuku) с однократной персистентной фиксацией прав ([`025-on-device-wireless-adb-self-activation.md`](file:///Users/test/LittleProjects/AirPaste/.memory_bank/tasks/025-on-device-wireless-adb-self-activation.md)).
   * **Эпик 11 (TASK-027):** Бесшовная непрерывность контекста (AirPaste Handoff: YouTube, Web-браузеры, активные вкладки) без ручного шеринга с отображением карточки продолжения в строке меню macOS ([`027-airpaste-handoff-active-context-continuity.md`](file:///Users/test/LittleProjects/AirPaste/.memory_bank/tasks/027-airpaste-handoff-active-context-continuity.md)).
