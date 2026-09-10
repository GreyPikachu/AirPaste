# 01_context_card.md: Контекстная карточка аудита AirPaste

## 1. Цель сессии мозгового штурма
Провести глубокий многоаспектный аудит репозитория AirPaste (macOS + Android), выявить скрытые узкие места, пробелы в документации и архитектурные точки отказа, сформировать предложения для расширения и актуализации файлов в `.memory_bank/` (`systemPatterns.md`, `productContext.md`, `techContext.md`, `progress.md`, `activeContext.md`, `tasks/_index.md`).

## 2. Ключевые вводные проекта
* **Платформы:** Android (Kotlin, minSdk 26, targetSdk 35) + macOS (Swift 5.9, macOS 13+, AppKit/SwiftUI).
* **Сетевой каскад:** Локальный сокет (mDNS `_airpaste._tcp`) -> WebRTC DataChannel (Firestore Signaling) -> Firebase Cloud Relay (`airpaste/{roomId}`).
* **Безопасность:** E2EE AES-256-GCM с локальным QR-сопряжением.
* **Перехват буфера:** Android `AccessibilityService` + `LogcatWatcher` + невидимый `ClipboardReaderActivity` для получения фокуса.

## 3. Пять жестких NFR-ограничений (Non-Functional Requirements)
1. **Латентность:** Текст < 200 мс, Скриншоты 1–1.5 с, Файлы до 50 МБ за 2–5 с.
2. **Память и I/O:** Нулевой риск OOM на Android (макс. чанк сокета <= 64 КБ, ресайз картинок <= 1600px в RAM без промежуточной записи на диск).
3. **Фоновая живучесть:** Android 14/15 `foregroundServiceType="dataSync"` с обработкой 6-часового `onTimeout()`, обход Doze Mode и OEM-киллеров.
4. **Безопасность:** Ни одного байта открытого текста по сети; уникальный Nonce/IV на каждый пакет; тег аутентичности GCM (128 бит).
5. **Отказоустойчивость:** Любой обрыв сокета обязан вызывать плавный фоллбэк без потери пакетов и без падения приложения.

## 4. Definition of Done
Каждый субагент генерирует 10 предметных решений/дополнений со строгой детализацией (классы, интерфейсы, пороги, контракты) для расширения файлов `.memory_bank/`.
