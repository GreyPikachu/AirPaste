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
1. **TASK-013 (macOS UI/UX и Отказоустойчивость передачи):**
   * **Статус:** ЗАВЕРШЕНО И ЗАКОММИЧЕНО (коммит `b559d46` в ветке `feature/transfer-resilience-and-settings-redesign`). Сборка `xcodebuild` проверена QA Tester (**BUILD SUCCEEDED**). Установлены `AirPaste Stable.app` и `AirPaste Beta.app`.
2. **TASK-016 (Swarm 2.0 Сессия 04: Редизайн Menu Bar и окна «Вся история» по 10 эвристикам Нильсона):**
   * **Статус:** ЗАВЕРШЕНО И ЗАКОММИЧЕНО (коммит `008bca5` в ветке `feature/transfer-resilience-and-settings-redesign`). Установлена и подписана `AirPaste Beta.app`.
3. **Эпик 7 (Swarm 2.0 Сессия 05: Finder Reveal, Превью фото, Окно QR и Полировка Настроек):**
   * **TASK-017: Reveal in Finder при клике по фото/файлу в строке состояния** — ВЫПОЛНЕНО И ЗАКОММИЧЕНО (коммит `2feebfd`).
   * **TASK-018: Транскодирование входящих WebP в валидный Baseline JPEG и атомарная запись для мгновенных миниатюр в Finder** — ВЫПОЛНЕНО И ЗАКОММИЧЕНО (коммит `c68a0c1`).

4. **Эпик 8 (Swarm 2.0 Сессия 06: Отказоустойчивое логирование и диагностика):**
   * **Правило:** Задачи выполняются строго по одной с обязательной QA-проверкой и отдельным коммитом после каждой.
   * **Текущая активная задача:** **TASK-021: Отказоустойчивый файл-логгер и система диагностики для macOS** (`FileLogger.swift`, `AppLogger.swift`, `SettingsView.swift`, `NetworkService.swift`).
   * **Статус QA (QA Tester):** ВЫПОЛНЕНО И ПРИНЯТО НА 100%. Лог пишется без `<private>`, тумблер Debug Mode работает, Finder открывает файл с выделением, сокет не зависает.
   * **Следующий шаг:** Переход в роль **Интегратор (Integrator)** для атомарного коммита TASK-021 в git.





