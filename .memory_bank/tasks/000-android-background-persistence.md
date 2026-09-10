# Задача TASK-000: Ликвидация 6-часового таймаута Android 14/15 и обеспечение фоновой живучести 24/7

## 1. Ссылки на контекст Memory Bank
* Консенсус мозгового штурма: [consensus_synthesis.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/brainstorms/session_02_android_background_fgs_bypass/consensus_synthesis.md)
* Системные паттерны: [systemPatterns.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/systemPatterns.md)
* Текущий прогресс: [progress.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/progress.md)
* Активный контекст: [activeContext.md](file:///Users/test/LittleProjects/AirPaste/.memory_bank/activeContext.md)

---

## 2. Что конкретно нужно реализовать

Необходимо устранить 6-часовой таймаут Android 14/15, предотвратить аварийное падение сервиса в `onTimeout()`, защитить процесс от выгрузки оптимизатором батареи и обеспечить сохранение разрешений на передаваемые URI.

### Шаги реализации:

1. **`Android/app/src/main/AndroidManifest.xml`:**
   * Заменить разрешение:
     ```xml
     <!-- Было: <uses-permission android:name="android.permission.FOREGROUND_SERVICE_DATA_SYNC" /> -->
     <uses-permission android:name="android.permission.FOREGROUND_SERVICE_CONNECTED_DEVICE" />
     ```
   * Обновить декларацию сервиса `SentinelService`:
     ```xml
     <service
         android:name=".SentinelService"
         android:enabled="true"
         android:exported="false"
         android:foregroundServiceType="connectedDevice" />
     ```

2. **`Android/app/src/main/java/com/example/airpaste/SentinelService.kt`:**
   * В методе `onStartCommand` (строки ~595-602) заменить тип службы при вызове `startForeground`:
     ```kotlin
     if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
         startForeground(
             NOTIFICATION_ID, 
             notification, 
             ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
         )
     } else {
         startForeground(NOTIFICATION_ID, notification)
     }
     ```
   * Переписать метод `onTimeout(startId: Int, fgsType: Int)` (строки ~658-678):
     Удалить опасную попытку повторного вызова `startForeground(..., DATA_SYNC)`.
     Вместо этого реализовать безопасный graceful shutdown:
     ```kotlin
     override fun onTimeout(startId: Int, fgsType: Int) {
         super.onTimeout(startId, fgsType)
         Log.w(TAG, "Foreground service timeout reached for fgsType: $fgsType. Performing graceful stop.")
         try {
             stopForeground(STOP_FOREGROUND_REMOVE)
             stopSelf(startId)
         } catch (e: Exception) {
             Log.e(TAG, "Error stopping service on timeout", e)
             stopSelf()
         }
     }
     ```
   * Защитить обработку URI в `clipboardReceiver` / отправке файлов:
     При получении `uri`:
     ```kotlin
     try {
         contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
     } catch (e: SecurityException) {
         Log.w(TAG, "Persistable URI permission not grantable for $uri: ${e.message}")
     }
     ```

3. **`Android/app/src/main/java/com/example/airpaste/MainActivity.kt`:**
   * Добавить проверку и запрос на добавление в белый список оптимизации батареи:
     ```kotlin
     private fun requestBatteryOptimizationExemption() {
         if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
             val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
             if (!powerManager.isIgnoringBatteryOptimizations(packageName)) {
                 try {
                     val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                         data = Uri.parse("package:$packageName")
                     }
                     startActivity(intent)
                 } catch (e: Exception) {
                     Log.e("MainActivity", "Failed to launch battery optimization dialog", e)
                 }
             }
         }
     }
     ```
     Вызывать метод при старте `MainActivity.onCreate()`.

---

## 3. Строгие требования к Агенту-Разработчику (Coder)
* **Писать код небольшими блоками** с точечным использованием `replace_file_content`.
* **Обязательно внедрять перехват ошибок (`try-catch`)** вокруг системных вызовов `takePersistableUriPermission` и `startForeground`.
* **Подробное логирование:** логировать каждый шаг через `Log.i(TAG, ...)`.
* **СТРОГИЙ ЗАПРЕТ НА САМОСТОЯТЕЛЬНОЕ ТЕСТИРОВАНИЕ:** Разработчик НЕ запускает тесты и не переключается в роль Тестировщика. Разработчик только пишет и компилирует код (`./gradlew assembleDebug`).
* После успешной компиляции Разработчик обязан обновить `progress.md` и вернуть управление Планировщику с рапортом о готовности к передаче Тестировщику (QA Tester).
