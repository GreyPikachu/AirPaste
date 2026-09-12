# Задача TASK-025: Автономная локальная активация разрешений на Android (On-Device Wireless ADB / Self-Pairing без ПК и Shizuku)

## 1. Ссылки на контекст Memory Bank
* Системные паттерны: [systemPatterns.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/systemPatterns.md)
* Текущий прогресс: [progress.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/progress.md)
* Реестр задач: [_index.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/tasks/_index.md)
* Активный контекст: [activeContext.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/activeContext.md)

---

## 2. Концепция и цели (Vision & Problem Statement)

### Проблема:
В настоящее время для полной 24/7 живучести приложения и перехвата буфера обмена через `READ_LOGS` требуются повышенные привилегии уровня `shell` (UID 2000):
* `pm grant com.example.airpaste android.permission.READ_LOGS`
* `cmd appops set com.example.airpaste AUTO_REVOKE_PERMISSIONS_IF_UNUSED ignore`
* Фирменные AppOps Xiaomi (`10020 allow`, `10008 allow`, `10017 allow`).

Обычный пользователь вынужден либо подключать телефон кабелем к компьютеру (Mac/ПК) для выполнения ADB-команд, либо устанавливать стороннюю утилиту (Shizuku).

### Решение:
Внедрить в AirPaste **встроенный микро-клиент ADB (On-Device Self-Pairing)** на базе протокола Android 11+ Wireless Debugging (TLS Pairing).
Приложение само подключается к собственному локальному порту (`127.0.0.1`), запрашивает сопряжение у пользователя один раз, выполняет системные команды от имени `shell` (UID 2000) и отключается.

---

## 3. Ключевые архитектурные преимущества

1. **Полная автономность (Zero-PC & Zero-Third-Party):**
   * Пользователю не нужен компьютер.
   * Не требуется устанавливать Shizuku или любые другие сторонние приложения.
2. **Минимальный вес (Footprint < 300 КБ):**
   * Протокол ADB поверх TLS не требует тяжелых нативных библиотек C++ или демонов.
   * Используется легковесная реализация на чистом Kotlin (например, на базе архитектуры `dadb` или микро-клиента LADB).
3. **Однократность выполнения (One-Shot Execution):**
   * В отличие от Shizuku, которой требуется постоянный запущенный серверный процесс, выданные команды `pm grant` и `cmd appops set` **персистентны** — они сохраняются в базе данных системы Android навсегда и переживают перезагрузку устройства.
   * AirPaste подключается к локальному ADB ровно на 2 секунды, применяет команды и немедленно выгружает сокет из памяти.

---

## 4. Технический пайплайн сопряжения (TLS Pairing Workflow)

```mermaid
sequenceDiagram
    autonumber
    actor User as Пользователь
    participant App as AirPaste (Android)
    participant OS as Android OS (Беспроводная отладка)

    User->>OS: Включает «Беспроводная отладка» в меню разработчика
    OS-->>User: Показывает 6-значный код (напр. 748291) и порт (напр. 38491)
    User->>App: Вводит код и порт (или вставляет из шторки)
    App->>App: Генерирует локальную пару RSA-2048 ключей
    App->>OS: TLS Handshake к 127.0.0.1:38491 (SPAKE2 + auth)
    OS-->>App: Добавляет публичный ключ AirPaste в /data/misc/adb/adb_keys
    App->>OS: Подключение к ADB Connect порту (UID 2000 shell)
    App->>OS: pm grant com.example.airpaste android.permission.READ_LOGS
    App->>OS: cmd appops set com.example.airpaste AUTO_REVOKE_PERMISSIONS_IF_UNUSED ignore
    App->>OS: cmd appops set com.example.airpaste 10020 allow (Xiaomi)
    App->>OS: cmd appops set com.example.airpaste 10008 allow (Xiaomi)
    App->>OS: cmd appops set com.example.airpaste 10017 allow (Xiaomi)
    App->>OS: cmd deviceidle whitelist +com.example.airpaste
    App->>App: Закрывает сокет и завершает клиент
    App-->>User: «Супер-права успешно активированы навсегда!»
```

---

## 5. План будущего исследования (Research Agenda для Swarm 2.0)

Перед тем как писать код данной задачи, необходимо провести специализированную сессию исследования:
1. **Анализ библиотек:**
   * Сравнить чистые Kotlin-реализации ADB-клиента (`dadb`, `adblib` от JetBrains, форки LADB).
   * Выбрать решение с минимальным размером (цель: прирост APK не более 200–300 КБ).
2. **Совместимость с вендорными прошивками:**
   * Проверить особенности работы Беспроводной отладки на Xiaomi (MIUI / HyperOS: пункт «Отладка по USB (Настройки безопасности)»).
   * Проверить поведение на Samsung OneUI, Google Pixel и ColorOS/OxygenOS.
3. **UX и автоматизация сопряжения:**
   * Исследовать возможность автоматического перехвата порта и кода сопряжения через `NotificationListenerService` из шторки уведомлений Android, чтобы пользователю даже не приходилось перепечатывать цифры вручную.
4. **Безопасность:**
   * Гарантировать, что сгенерированный RSA-ключ хранится исключительно во внутреннем приватном хранилище приложения (`filesDir`) и сокет привязан строго к `127.0.0.1`.

---

## 6. Текущий статус
* **Статус:** ЗАПЛАНИРОВАНО (В бэклоге для будущего исследования).
* **Приоритет:** P2 (Advanced UX & Auto-Activation).
