# Задача TASK-028: Настраиваемый Cloud Relay (BYOK), безопасная изоляция секретов и интерактивное руководство

## 1. Ссылки на контекст Memory Bank
* Реестр задач: [_index.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/tasks/_index.md)
* Технический контекст: [techContext.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/techContext.md)
* Системные паттерны: [systemPatterns.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/systemPatterns.md)

---

## 2. Проблема и цели задачи
1. **Проблема жесткого зашивания ключей:**
   * В коде `macOS/AirPaste/GoogleService-Info.plist` и `Android/app/google-services.json` зашиты реальные ключи проекта Firebase (`airpaste-relay-1e99b`).
   * При публикации репозитория на GitHub или стороннем аудите эти ключи становятся публичными, что создает риски спама в базу и выжигания бесплатных квот Google Cloud.
2. **Отсутствие возможности указать свой сервер (BYOK — Bring Your Own Key):**
   * Пользователи не могут подключить собственный бесплатный проект Firebase для полной изоляции своих данных.
3. **Цели решения:**
   * Сделать Cloud Relay опциональным и настраиваемым через интерфейс Настроек.
   * Добавить кнопку «Протестировать», которая проверяет работоспособность введенного ключа перед сохранением.
   * Обеспечить локальное сохранение конфигурации в изолированном от Git месте (`UserDefaults` на macOS и `EncryptedSharedPreferences` на Android).
   * Автоматически предзаполнить текущий рабочий ключ для локального окружения разработчика через файл `local_secrets.json` (внесенный в `.gitignore`), чтобы не требовался повторный ввод.
   * Добавить кнопку «Инструкция по настройке» с пошаговым руководством и готовыми правилами безопасности Firestore.
   * Передавать параметры Cloud Relay через QR-код сопряжения, исключая ручной ввод на телефоне.
   * Очистить кодовую базу от жестко зашитых ключей и добавить файлы конфигураций в `.gitignore`.

---

## 3. Архитектурная спецификация реализации

### 3.1. Изоляция секретов и локальный seed
1. В корне репозитория создается файл `local_secrets.json`, который строго прописывается в `.gitignore`:
   ```json
   {
     "cloud_relay_project_id": "airpaste-relay-1e99b",
     "cloud_relay_api_key": "REDACTED_FIREBASE_API_KEY",
     "cloud_relay_enabled": true
   }
   ```
2. При запуске на машине разработчика приложение считывает этот файл (если он существует) и однократно записывает параметры в `UserDefaults`.
3. В кодовой базе, отправляемой в Git, хардкод ключей отсутствует. В репозитории создаются файлы-примеры:
   * `macOS/AirPaste/GoogleService-Info.plist.example`
   * `Android/app/google-services.json.example`

### 3.2. Логика валидации (Кнопка «Протестировать»)
* Метод проверки отправляет асинхронный HTTP GET-запрос:
  `https://firestore.googleapis.com/v1/projects/{projectId}/databases/(default)/documents?key={apiKey}`
* **Успех (HTTP 200):**
  * Статус: «Проверка пройдена. Настройки сохранены.»
  * Значения фиксируются в `UserDefaults` (ключи `cloud_relay_project_id`, `cloud_relay_api_key`, `cloud_relay_enabled`).
  * `FirebaseCloudRelay.swift` перезапускается с новыми параметрами.
* **Ошибка (HTTP 400, 403, 404, таймаут):**
  * Статус: «Ошибка подключения: проверьте идентификатор проекта, API-ключ и правила доступа.»
  * Некорректные параметры не активируются.

### 3.3. Пользовательский интерфейс (macOS SettingsView.swift)
* Строгий системный дизайн Apple HIG без использования эмодзи и смайликов.
* В секцию «Сеть» добавляется карточка `SettingsCard` («Облачный ретранслятор (Cloud Relay)»):
  * Тумблер активации: «Использовать Cloud Relay».
  * Текстовое поле: «Идентификатор проекта (Project ID)».
  * Поле ввода ключа: «API-ключ Firebase (Web API Key)» с возможностью показать/скрыть символы.
  * Кнопка «Протестировать и сохранить».
  * Текстовый индикатор статуса проверки.
  * Кнопка «Инструкция по настройке».

### 3.4. Модальное окно «Инструкция по настройке»
* Модальное окно (Sheet) содержит 4 шага:
  1. Регистрация бесплатного проекта на Firebase Console (`console.firebase.google.com`).
  2. Создание базы данных Cloud Firestore в выбранном регионе.
  3. Настройка правил безопасности Firestore Rules:
     ```javascript
     rules_version = '2';
     service cloud.firestore {
       match /databases/{database}/documents {
         match /airpaste/{roomId} {
           allow read, write: if true;
         }
       }
     }
     ```
     С кнопкой «Скопировать правила в буфер обмена».
  4. Получение `Project ID` и `Web API Key` в разделе Project Settings -> General.

### 3.5. Передача параметров на Android через QR-код
* В URL схемы `airpaste://pair` добавляются опциональные query-параметры:
  `&relayProj={projectId}&relayKey={apiKey}&relayEnabled={0|1}`
* При сканировании QR-кода приложение Android сохраняет эти значения в `EncryptedSharedPreferences` и автоматически активирует релей без ручного ввода.

---

## 4. Затронутые компоненты и файлы

| Компонент | Файлы | Характер изменений |
|---|---|---|
| Конфигурация Git | `.gitignore` | Добавление `local_secrets.json`, `.plist` и `.json` |
| macOS Хранилище и UI | `macOS/AirPaste/SettingsView.swift`<br>`macOS/AirPaste/SettingsViewModel.swift` | Карточка Cloud Relay, валидатор REST, модальное окно инструкции |
| macOS Облачный релей | `macOS/AirPaste/FirebaseCloudRelay.swift`<br>`macOS/AirPaste/WebRTCManager.swift` | Динамическая инициализация из сохраненных параметров вместо хардкода |
| Схема сопряжения | `macOS/AirPaste/PairingView.swift` | Добавление параметров релея в URL генерации QR-кода |
| Android Облачный релей | `Android/app/src/main/java/com/example/airpaste/FirebaseCloudRelay.kt`<br>`WebRTCSignalingClient.kt` | Использование динамических параметров `projectId` и `apiKey` |
| Android Сканер | `Android/app/src/main/java/com/example/airpaste/MainActivity.kt` | Парсинг параметров релея из QR-кода и запись в SharedPreferences |

---

## 5. Критерии приемки QA (Acceptance Criteria)
- [x] 1. В исходных файлах проекта в Git отсутствуют жестко зашитые ключи Firebase.
- [x] 2. Файлы `local_secrets.json`, `GoogleService-Info.plist` и `google-services.json` внесены в `.gitignore` и не отслеживаются Git.
- [x] 3. На текущей рабочей машине разработчика при запуске параметры релея подтягиваются автоматически (ручной ввод не требуется).
- [x] 4. В окне Настроек macOS присутствует карточка Cloud Relay с полями ввода, кнопкой тестирования и кнопкой инструкции.
- [x] 5. Кнопка «Протестировать и сохранить» выполняет реальный сетевой запрос и сохраняет параметры только при успешном ответе (HTTP 200).
- [x] 6. Модальное окно инструкции содержит полное пошаговое руководство и кнопку копирования правил Firestore.
- [x] 7. В интерфейсе и сообщениях полностью отсутствуют эмодзи и смайлики.
- [x] 8. При сканировании QR-кода на телефоне параметры релея автоматически синхронизируются с Mac.
- [x] 9. macOS и Android проекты успешно собираются без ошибок компиляции.

---

## 6. Статус выполнения
* **Статус:** ВЫПОЛНЕНО И ВЕРИФИЦИРОВАНО В РАБОЧИХ ПРИЛОЖЕНИЯХ (macOS Debug App & Android Device 8L79S4INLZXWLNPB).
* **Готовность к интеграции:** Ожидает решения пользователя по коммиту.
