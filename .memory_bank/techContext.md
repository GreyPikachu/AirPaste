# Tech Context: AirPaste

## 1. Стек технологий и окружение разработки

### Платформа Android
| Компонент | Версия / Стек | Назначение |
|---|---|---|
| **Язык** | Kotlin 1.9.22 | Основной язык разработки |
| **Build System** | Gradle 8.x + AGP 8.3.1 | Сборка и управление зависимостями |
| **SDK Levels** | minSdk: 26 (Android 8.0), targetSdk: 35 (Android 15), compileSdk: 35 | Поддержка актуальных требований Google Play и Android 15 |
| **UI Framework** | Jetpack Compose (BOM 2024.04.01), Material3 | Экран первичной настройки (Setup Wizard) и QR-сканирования |
| **Асинхронность** | Kotlin Coroutines, Java ExecutorServices | Фоновая обработка сокетов и сетевого ввода/вывода |
| **Криптография** | `javax.crypto` (`Cipher`, `GCMParameterSpec`, `SecretKeySpec`) | Нативная реализация AES-256-GCM |
| **Сетевые библиотеки** | `java.net.Socket`, `android.net.nsd.NsdManager` | mDNS обнаружение и прямое TCP-взаимодействие |
| **WebRTC** | `com.github.webrtc-sdk:android:125.6422.06.1` | P2P туннелирование между сетями |
| **Тестирование** | JUnit 5 (Jupiter), MockK 1.13.8, Robolectric 4.11.1, `kotlinx-coroutines-test` | Изолированные unit-тесты компонентов |
| **Java Runtime** | OpenJDK 17 (Android Studio JBR: `/Applications/Android Studio.app/Contents/jbr/Contents/Home`) | Требуется для Gradle Daemon |

### Платформа macOS
| Компонент | Версия / Стек | Назначение |
|---|---|---|
| **Язык** | Swift 5.9+ | Основной язык разработки |
| **IDE / Toolchain** | Xcode 15+ / 16+, Swift Package Manager | Сборка десктопного приложения |
| **OS Target** | macOS 13.0+ (Ventura, Sonoma, Sequoia) | Поддержка современных системных API |
| **UI Framework** | SwiftUI + AppKit (`NSStatusItem`, `NSMenu`, `NSPasteboard`, `NSWindow`) | Меню-бар интерфейс и окно истории |
| **Сетевой стек** | Apple `Network.framework` (`NWListener`, `NWConnection`, `NWParameters.tcp`) | Обнаружение Bonjour и обработка входящих TCP-сессий |
| **Криптография** | Apple `CryptoKit` (`AES.GCM`, `SymmetricKey`, `SHA256`) | Сквозное шифрование, совместимое с Android CryptoManager |
| **WebRTC** | `LiveKitWebRTC.xcframework` | WebRTC P2P стек, оптимизированный под macOS |
| **Облачный бэкенд** | Firebase iOS SDK (`FirebaseCore`, `FirebaseFirestore`, `FirebaseAuth`) | Сигналинг WebRTC и резервный Cloud Relay |
| **Песочница** | App Sandbox + Security-Scoped Bookmarks (`BookmarkManager.swift`) | Безопасный доступ к папке `Downloads/AirPaste` |
| **Изолированные тесты** | `macOS/TestsEnv/` (автономный SPM-пакет `AirPasteLib`) | Быстрый прогон XCTest без запуска графического Xcode Simulator |

---

## 2. Скрипты сборки и запуска

### Сборка Android
```bash
cd Android
./build_android.sh
# Внутри скрипта:
# export JAVA_HOME='/Applications/Android Studio.app/Contents/jbr/Contents/Home'
# ./gradlew assembleDebug
```
*Артефакт сборки:* `Android/app/build/outputs/apk/debug/app-debug.apk`

### Сборка macOS
```bash
cd macOS
xcodebuild -project AirPaste.xcodeproj -scheme AirPaste -configuration Debug build
```
*Артефакт сборки:* `~/Library/Developer/Xcode/DerivedData/AirPaste-*/Build/Products/Debug/AirPaste.app`

### Запуск тестов
* **Android:** `cd Android && ./gradlew testDebugUnitTest`
* **macOS:** `cd macOS/TestsEnv && swift test`

---

## 3. Конфигурации и права доступа

### Разрешения Android (`AndroidManifest.xml`)
* `FOREGROUND_SERVICE` и `FOREGROUND_SERVICE_DATA_SYNC` — фоновая синхронизация данных.
* `POST_NOTIFICATIONS` — отображение статуса и прогресса передачи файлов.
* `READ_MEDIA_IMAGES` / `READ_EXTERNAL_STORAGE` — чтение новых скриншотов.
* `READ_LOGS` — мониторинг сигналов отказа буфера обмена (через ADB).
* `CHANGE_WIFI_MULTICAST_STATE` / `ACCESS_WIFI_STATE` — мультикаст для mDNS (Bonjour).
* `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` — защита от засыпания на агрессивных прошивках.

### Разрешения macOS (`AirPaste.entitlements`)
* `com.apple.security.app-sandbox` — работа в системной песочнице macOS.
* `com.apple.security.network.client` — исходящие соединения.
* `com.apple.security.network.server` — входящие локальные TCP-соединения (`NWListener`).
* `com.apple.security.files.user-selected.read-write` — доступ к выбранным пользователем папкам.
* `com.apple.security.files.bookmarks.app-scope` — сохранение постоянных закладок доступа к папкам.
