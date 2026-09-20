# Задача TASK-027: Бесшовная передача контекста активности (AirPaste Handoff: YouTube, Web-браузеры, активные вкладки) без ручного шеринга

## 1. Ссылки на контекст Memory Bank
* Системные паттерны: [systemPatterns.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/systemPatterns.md)
* Текущий прогресс: [progress.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/progress.md)
* Реестр задач: [_index.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/tasks/_index.md)
* Активный контекст: [activeContext.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/activeContext.md)

---

## 2. Концепция и цель (Vision & User Story)

### Проблема:
В настоящее время для того, чтобы передать на Mac просматриваемое видео с YouTube или открытую в браузере статью, пользователю Android необходимо совершить цепочку ручных действий:
1. Нажать кнопку «Поделиться» (Share) внутри YouTube или браузера.
2. Пролистать системную шторку шеринга Android, отыскать иконку AirPaste.
3. Нажать на неё и дождаться подтверждения отправки.

### Идея (Zero-Friction Continuity / AirPaste Handoff):
Пользователь смотрит видео на YouTube или читает статью в Chrome/Firefox на Android-смартфоне.
Он открывает крышку MacBook, кликает на иконку AirPaste в строке меню (Menu Bar) и **в самом верху меню** видит активную карточку:
* `▶️ [YouTube] Название видео` (или `🌐 [Chrome] Название статьи`).
* Клик по карточке — и видео/страница **мгновенно открывается в браузере по умолчанию на Mac** (Safari / Chrome / Arc) ровно на той же ссылке, без единого лишнего нажатия на телефоне!

---

## 3. Техническая архитектура и источники данных на Android

Так как в AirPaste уже развернута и активна собственная служба специальных возможностей ([`ClipboardSentinel`](file:///Users/test/LittleProjects/AirPaste/Android/app/src/main/java/com/example/airpaste/ClipboardSentinel.kt)), приложение имеет легитимный системный доступ к структуре окон без необходимости root-прав или сторонних утилит.

```mermaid
flowchart TD
    subgraph Android["Android (Фоновый перехват контекста)"]
        A1["Пользователь открыл YouTube / Chrome"] --> A2["AccessibilityService: onAccessibilityEvent"]
        A2 -->|Проверка whitelist пакетов| A3{"Пакет в списке?"}
        A3 -->|com.google.android.youtube| A4["Извлечение Title + Video ID / MediaSession"]
        A3 -->|com.android.chrome / Браузеры| A5["Чтение URL из адресной строки (url_bar)"]
        A3 -->|Иное приложение| A6["Игнорировать"]
        A4 --> A7["Debounce (задержка 2 сек, дедупликация)"]
        A5 --> A7
        A7 --> A8["Формирование ActiveContextPayload (JSON)"]
        A8 --> A9["Отправка по TCP в SentinelService -> Mac"]
    end

    subgraph macOS["macOS (AirPaste Menu Bar)"]
        M1["NetworkService: прием TYPE_ACTIVE_CONTEXT"] --> M2["Обновление @Published activeHandoffItem"]
        M2 --> M3["Liquid Glass Handoff Card вверху Menu Bar"]
        M3 -->|Клик пользователя| M4["NSWorkspace.shared.open(url)"]
    end

    A9 -.->|Прямой зашифрованный TCP| M1
```

### Источники извлечения данных (Data Extraction Pipelines):

1. **YouTube (`com.google.android.youtube`):**
   * *Способ 1 (MediaSession / MediaController):* YouTube публикует системную сессию медиа (`MediaMetadata.METADATA_KEY_TITLE`). При наличии `NotificationListener` или `MediaSessionManager` можно извлекать метаданные текущего воспроизведения.
   * *Способ 2 (AccessibilityNodeInfo Tree):* Поиск узла с ID `com.google.android.youtube:id/player_view` или извлечение заголовка текущего экрана. Для формирования ссылки используется парсинг идентификатора видео или share-ссылки вида `https://youtu.be/<id>`.
2. **Веб-браузеры (`com.android.chrome`, `org.mozilla.firefox`, `com.sec.android.app.sbrowser`, `com.yandex.browser`):**
   * В дереве доступности браузеров адресная строка имеет стандартный Accessibility ID (например, в Chrome: `com.android.chrome:id/url_bar`).
   * Извлечение чистого URL (http/https) при стабилизации страницы.
   * **Защита приватности (Incognito Detection):** Если окно помечено как защищенное/инкогнито (`AccessibilityNodeInfo.isPassword()` или специфичные флаги приватных вкладок Chrome), сбор контекста **строго блокируется**.

---

## 4. Сетевой протокол и DTO

Добавляется новый тип пакета в протокол AirPaste:
* `TYPE_ACTIVE_CONTEXT = 0x15`

### Структура DTO (`ActiveContextPayload`):
```kotlin
data class ActiveContextPayload(
    val sourceApp: ContextAppType,     // YOUTUBE, CHROME, FIREFOX, OTHER_WEB
    val title: String,                // "Название видео или страницы"
    val url: String,                  // "https://www.youtube.com/watch?v=..."
    val packageName: String,          // "com.google.android.youtube"
    val timestamp: Long,              // Системное время генерации
    val faviconOrIconName: String?    // Иконка источника
)

enum class ContextAppType {
    YOUTUBE,
    WEB_BROWSER,
    TELEGRAM_LINK,
    GENERIC_URL
}
```

---

## 5. Архитектура и интерфейс на macOS

1. **Место в Menu Bar:**
   * Карточка Handoff размещается **на самой верхней позиции** выпадающего меню AirPaste (над секцией буфера обмена и истории).
   * Если на телефоне ничего не открыто в течение последних 15 минут — карточка мягко скрывается (не загромождает меню).
2. **Визуальный стиль карточки (Apple HIG & Liquid Glass):**
   * Левая иконка: брендовый бейдж источника (красный значок YouTube `play.rectangle.fill` или синий компас браузера `safari.fill`).
   * Текст: 
     * Жирный заголовок в 1 строку (с троеточием при обрезке).
     * Подзаголовок вторичным серым цветом: `youtube.com • Открыто на телефоне` или домен сайта.
   * Интерактивность: легкая подсветка при наведении, плавная анимация появления/исчезновения.
   * Клик: мгновенный вызов `NSWorkspace.shared.open(url)`.

---

## 6. Защитные механизмы и энергоэффективность (Safeguards)

1. **Защита от спама и разряда батареи (Debounce & Throttling):**
   * Передача контекста происходит только тогда, когда пользователь задержался на видео или странице **дольше 2 секунд** (исключает сработку при быстром скролле ленты).
   * **Дедупликация:** Повторная отправка идентичного URL блокируется до изменения ссылки.
2. **Конфиденциальность (Privacy-First):**
   * В настройках Android-приложения добавляется отдельный тумблер: `Синхронизация активных вкладок и видео (Handoff)`.
   * Пользователь может выборочно отключить отслеживание браузеров или YouTube.
   * Черный список доменов / приватный режим браузера игнорируется на аппаратном уровне.
3. **Легковесность:**
   * Payload контекста занимает менее 1 КБ и передается мгновенно по существующему TCP-каналу.

---

## 7. Чек-лист реализации (Критерии приемки)

- [ ] Расширение `accessibility_service_config.xml` флагом `canRetrieveWindowContent="true"`.
- [ ] Модуль `ContextWatcher.kt` на Android: перехват активных URL в Chrome и видео в YouTube.
- [ ] DTO `ActiveContextPayload` и тип пакета `0x15` в `NetworkClient.kt` и `NetworkService.swift`.
- [ ] Обработка события на Mac: хранение последнего активного контекста в `AirPasteApp.swift`.
- [ ] Компонент `HandoffHeaderCardView.swift` в Menu Bar macOS со стилем Liquid Glass.
- [ ] Настройки включения/выключения Handoff на Android и Mac.
- [ ] End-to-End тестирование: открытие видео на телефоне -> мгновенное появление кнопки на Mac -> открытие в один клик.
