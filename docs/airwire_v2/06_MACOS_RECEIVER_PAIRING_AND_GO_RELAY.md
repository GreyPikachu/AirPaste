# Модуль 06: `AirWireReceiverActor.swift` на macOS, текущее QR-сопряжение, Go Relay и матрица MCP / Skills

> **Статус на 2026-12-12.**
> * `AirWireReceiverActor` маршрутизирует `0x05`/`0x06` и отправляет `ACK`/`NACK`,
>   обрабатывает `0x07 FILE_EOF` и отправляет `ACK_FINAL.byteOffset` = итоговому
>   размеру файла (TASK-052/056).
> * SHA-256 проверяется по `FILE_EOF` до atomic commit (TASK-055/056).
> * Iroh/QUIC **не реализован (TASK-042 backlog)**. Актор принимает LAN TCP,
>   Custom Go relay и Firebase; Iroh-ветки в этом документе — backlog reference.
> * Текущий `PairingView.swift` формирует QR
>   `airpaste3://pair?k=...&s=...&ip=...&port=...&name=...&relay=...`.
>   Отдельный 2-tier Firestore rendezvous с Iroh-билетами **не реализован**.
> * Relay: fail-closed token, token-file и allowlist Origin реализованы
>   (TASK-065..067). TLS не завершается самим сервером — WSS через reverse proxy;
>   публичного default у клиентов больше нет, Release требует `wss://`.

> **Инструкция для Планировщика и Разработчика:**
> * **Когда обращаться к этому файлу:** при реализации приёмника кадров на macOS (`AirWireReceiverActor.swift`), интеграции в [`AirPasteApp.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/AirPasteApp.swift), [`NetworkService.swift`](file:///Users/test/LittleProjects/AirPaste/macOS/AirPaste/NetworkService.swift), `PairingView.swift`, а также при обновлении [`server/relay.go`](file:///Users/test/LittleProjects/AirPaste/server/relay.go).
> * **Какие уязвимости Red-Team аудита здесь закрыты:**
>   * **Атака 02 Критика и Вектор 1 Архитектора (Чёрная дыра для файлов из-за `if header.totalChunks == 1` и ложный `ACK`):** условие `if header.totalChunks == 1` ликвидировано. Сейчас `AirWireReceiverActor` маршрутизирует типы `0x01..0x06`:
>     * Для `0x05 (TYPE_FILE_META)` вызывает `try await FileTransferResumeTracker.shared.registerTransfer(...)` и возвращает `ACK (0xFE)` только при успешном создании `.airpaste_staging` файла.
>     * Для `0x06 (TYPE_FILE_CHUNK)` вызывает `await FileTransferResumeTracker.shared.writeChunkAndCheckProgress(...)`:
>       * Если чанк записан на диск и ожидаются следующие — возвращает `ACK (0xFE)` с `byteOffset = ackByteOffset`.
>       * Если обнаружен пропуск байтов (обрыв сети) — возвращает `NACK_RESUME (0xFF)` с `expectedByteOffset`.
>       * Если записан последний чанк (по `FLAG_FINAL_CHUNK` или достигнутому размеру), возвращает **`TYPE_ACK_FINAL (0xFD)`**. SHA-256 при этом проверяется только при наличии `sha256` в META; `0x07` пока не обрабатывается.
>   * **Вектор 3 Критика (Перегруженный QR-код на 300+ символов не читается камерой под углом):** 2-уровневое сопряжение **не реализовано**. Текущий QR содержит `k/s/ip/port/name/relay`; тяжёлые Iroh-билеты не передаются, потому что Iroh — backlog.
>   * **Вектор 4 Прагматика (Зависание окна QR-кода `pairingWindow` после успешного сопряжения):** добавлено гарантированное закрытие окна на главном потоке (`@MainActor`) при получении фрейма `__PAIR_SUCCESS__`.
> * **Какие MCP-серверы и Skills использовать:**
>   * MCP: `xcodebuild` ([getsentry/MobileBuildMCP](https://github.com/getsentry/MobileBuildMCP)), `swiftlens` ([swiftlens/swiftlens](https://github.com/swiftlens/swiftlens)), `macos-mcp`.
>   * Skills: `swift-concurrency-pro` ([twostraws/Swift-Concurrency-Agent-Skill](https://github.com/twostraws/Swift-Concurrency-Agent-Skill)), `swiftui-pro` ([twostraws/SwiftUI-Agent-Skill](https://github.com/twostraws/swiftui-agent-skill)), `golang-concurrency`.

---

## 1. Текущий единый приёмник на macOS (`AirWireReceiverActor.swift`, pre-fix)

Этот актор обрабатывает кадры из **Persistent LAN TCP, Custom Go Relay и Firebase
Signal Relay**. Iroh QUIC P2P в текущих транспортах отсутствует (backlog TASK-042).
`ACK` отправляется после записи чанка на диск; `ACK_FINAL` соответствует
контракту по end offset, а `FILE_EOF 0x07` проверяется до commit.

```swift
import Cocoa
import CryptoKit
import UserNotifications

/// Единый потокобезопасный актор приёма и маршрутизации всех кадров AirWire v3 на macOS.
/// Полностью устраняет Атаку 02 (Silent Black-Hole File Drop): ACK отправляется ТОЛЬКО после записи чанка на диск!
actor AirWireReceiverActor {
    static let shared = AirWireReceiverActor()

    private var seenSingleFrameTransfers = Set<UUID>()
    private var seenOrder = [UUID]()
    private let maxCacheSize = 1024

    func processIncomingFrame(
        rawFrame: Data,
        symmetricKey: SymmetricKey,
        saveDirectory: URL,
        onTextDecoded: @MainActor @Sendable (String) -> Void,
        onImageDecoded: @MainActor @Sendable (Data, Bool) -> Void
    ) async -> Data? {
        // 1. Декодируем и проверяем подлинность 30-байтного заголовка (AAD) через StreamFrameParser
        guard let decoded = try? StreamFrameParser.decodeSingleFrame(rawFrame, using: symmetricKey) else {
            return nil
        }

        let header = decoded.header
        let transferId = header.transferId

        // 2. Маршрутизация по типу фрейма (БЕЗ ошибочного фильтра totalChunks == 1!)
        switch header.frameType {
        case 0x01, 0x02: // TYPE_PAIR_HANDSHAKE (0x01) или TYPE_CLIPBOARD_TEXT (0x02)
            if !seenSingleFrameTransfers.contains(transferId) {
                recordSeen(transferId)
                if let text = String(data: decoded.payload, encoding: .utf8) {
                    Task { @MainActor in
                        onTextDecoded(text)
                    }
                }
            }
            return StreamFrameParser.buildControlFrame(
                frameType: 0xFE, // TYPE_ACK
                transferId: transferId,
                byteOffset: header.byteOffset,
                using: symmetricKey
            )

        case 0x03, 0x04: // TYPE_MEDIA_IMAGE (0x03) или TYPE_MEDIA_SCREENSHOT (0x04)
            if !seenSingleFrameTransfers.contains(transferId) {
                recordSeen(transferId)
                let isScreenshot = (header.frameType == 0x04)
                let imgData = decoded.payload
                Task { @MainActor in
                    onImageDecoded(imgData, isScreenshot)
                }
            }
            return StreamFrameParser.buildControlFrame(
                frameType: 0xFE, // TYPE_ACK
                transferId: transferId,
                byteOffset: header.byteOffset,
                using: symmetricKey
            )

        case 0x05: // TYPE_FILE_META — инициализация .airpaste_staging файла в FileTransferResumeTracker!
            do {
                try await FileTransferResumeTracker.shared.registerTransfer(
                    header: header,
                    metaPayload: decoded.payload,
                    saveDirectory: saveDirectory
                )
                return StreamFrameParser.buildControlFrame(
                    frameType: 0xFE, // TYPE_ACK (подтверждаем готовность принимать чанки файла)
                    transferId: transferId,
                    byteOffset: 0,
                    using: symmetricKey
                )
            } catch {
                return nil
            }

        case 0x06: // TYPE_FILE_CHUNK — запись 64 КБ чанка на диск по точному header.byteOffset!
            let writeResult = await FileTransferResumeTracker.shared.writeChunkAndCheckProgress(
                header: header,
                decryptedChunk: decoded.payload
            )

            switch writeResult {
            case .writtenNeedMore(let ackByteOffset):
                // Чанк физически записан на диск -> возвращаем ACK с подтверждённым смещением
                return StreamFrameParser.buildControlFrame(
                    frameType: 0xFE, // TYPE_ACK
                    transferId: transferId,
                    byteOffset: ackByteOffset,
                    using: symmetricKey
                )

            case .missingSessionOrGap(let expectedByteOffset):
                // Обнаружен разрыв потока при переключении сети -> просим Android перемотать на expectedByteOffset!
                return await FileTransferResumeTracker.shared.buildNackResumeFrame(
                    for: transferId,
                    expectedByteOffset: expectedByteOffset,
                    using: symmetricKey
                )

            case .completed(let success, let finalURL, let fileName):
                if success, let url = finalURL {
                    Task { @MainActor in
                        FileTransferManager.shared.activeTransfers.removeAll { $0.filename == fileName }
                        NotificationCenter.default.post(
                            name: .didUpdateClipboardHistory,
                            object: HistoryItem(text: "Файл: \(fileName)", fileURL: url)
                        )
                    }
                }
                // ТЕКУЩИЙ БАГ: контракт требует byteOffset = итоговый размер файла,
                // а не header.byteOffset (начало последнего чанка). Исправление: TASK-052.
                let statusByte = Data([success ? 0x01 : 0x00])
                return StreamFrameParser.buildControlFrame(
                    frameType: 0xFD, // TYPE_ACK_FINAL
                    transferId: transferId,
                    byteOffset: header.byteOffset, // current code; contract target = total file size
                    payload: statusByte,
                    using: symmetricKey
                )
            }

        default:
            return nil
        }
    }

    private func recordSeen(_ id: UUID) {
        seenSingleFrameTransfers.insert(id)
        seenOrder.append(id)
        if seenOrder.count > maxCacheSize {
            let oldest = seenOrder.removeFirst()
            seenSingleFrameTransfers.remove(oldest)
        }
    }
}
```

---

## 2. Текущее QR-сопряжение и закрытие `pairingWindow` (`PairingView.swift`)

**Фактическое состояние:** текущий `PairingView.swift` собирает QR-строку
`airpaste3://pair?k=<Key>&s=<UUID>&ip=<LAN IP>&port=<port>&name=<Device>&relay=<URL>`
(`relay` добавляется, только если custom relay включён). QR рендерится с уровнем
коррекции H. Отдельного зашифрованного Firestore-документа
`pairing_rendezvous/{SessionUUID}` с тяжёлыми Iroh-билетами в текущем коде нет.

Код ниже — **backlog reference для 2-tier Rendezvous**, а не текущая
реализация. Не считать Iroh-билеты существующей функцией.

```swift
import SwiftUI
import CoreImage.CIFilterBuiltins

struct PairingView: View {
    @State private var qrImage: NSImage?
    @State private var sessionUUID = UUID()
    @State private var countdown = 120
    @State private var timer: Timer?

    var body: some View {
        VStack(spacing: 20) {
            Text("pair_window_title".localized)
                .font(.headline)

            if let img = qrImage {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.none)
                    .scaledToFit()
                    .frame(width: 220, height: 220)
                    .padding(8)
                    .background(Color.white)
                    .cornerRadius(12)
            } else {
                ProgressView()
                    .frame(width: 220, height: 220)
            }

            Text("QR-код обновится через \(countdown) с")
                .font(.caption)
                .foregroundColor(.secondary)

            Button("close".localized) {
                NSApp.keyWindow?.close()
            }
        }
        .padding(24)
        .onAppear {
            setupRendezvousPairing()
        }
        .onDisappear {
            timer?.invalidate()
        }
    }

    private func setupRendezvousPairing() {
        guard let key = SecurityManager.shared.currentKey else { return }
        let keyBase64Url = key.withUnsafeBytes { Data($0) }.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")

        let rendezvousUri = "airpaste3://pair?k=\(keyBase64Url)&s=\(sessionUUID.uuidString)"
        self.qrImage = generateCompactQRCode(from: rendezvousUri)

        // Публикуем тяжелые сетевые билеты во временный зашифрованный Rendezvous-документ Firestore
        Task {
            let irohTicket = await IrohNodeManager.shared.getOrCreateEndpointTicket()
            let localIPs = NetworkService.shared.getLocalIPAddresses()
            await FirebaseRendezvousService.shared.publishRendezvousDoc(
                sessionId: sessionUUID.uuidString,
                symmetricKey: key,
                lanIPs: localIPs,
                lanPort: 50000,
                irohTicket: irohTicket
            )
        }

        countdown = 120
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            if countdown > 1 {
                countdown -= 1
            } else {
                sessionUUID = UUID()
                setupRendezvousPairing()
            }
        }
    }

    private func generateCompactQRCode(from string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.setValue(Data(string.utf8), forKey: "inputMessage")
        filter.setValue("H", forKey: "inputCorrectionLevel") // Level H = 30% устойчивость к бликам

        guard let outputImage = filter.outputImage else { return nil }
        let rep = NSCIImageRep(ciImage: outputImage.transformed(by: CGAffineTransform(scaleX: 10, y: 10)))
        let nsImage = NSImage(size: rep.size)
        nsImage.addRepresentation(rep)
        return nsImage
    }
}
```

### Обработка `__PAIR_SUCCESS__` и закрытие окна в `AirPasteApp.swift`:

```swift
extension AppDelegate {
    func handleIncomingAirWireFrame(
        _ rawFrame: Data,
        sourceLabel: String,
        replySender: @escaping @Sendable (Data) -> Void
    ) {
        guard let key = SecurityManager.shared.currentKey else { return }
        let saveDir = URL(
            fileURLWithPath: UserDefaults.standard.string(forKey: "save_directory")
                ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("AirPaste").path
        )

        Task {
            if let replyFrame = await AirWireReceiverActor.shared.processIncomingFrame(
                rawFrame: rawFrame,
                symmetricKey: key,
                saveDirectory: saveDir,
                onTextDecoded: { [weak self] decodedText in
                    self?.processDecodedTextOnMain(decodedText, sourceLabel: sourceLabel)
                },
                onImageDecoded: { [weak self] imageData, isScreenshot in
                    self?.currentStatus = sourceLabel
                    self?.updateStatusText()
                    ClipboardManager.shared.copyImageFromData(imageData, isScreenshot: isScreenshot)
                    self?.showNotification(title: "notif_image_title".localized, body: "notif_image_body".localized)
                    self?.animateIcon()
                }
            ) {
                replySender(replyFrame)
            }
        }
    }

    @MainActor
    private func processDecodedTextOnMain(_ text: String, sourceLabel: String) {
        self.currentStatus = sourceLabel
        self.updateStatusText()

        // Формат сигнала сопряжения: __PAIR_SUCCESS__:<Имя_Телефона>
        if text.hasPrefix("__PAIR_SUCCESS__") {
            let parts = text.split(separator: ":", maxSplits: 2).map(String.init)
            let deviceName = parts.count > 1 ? parts[1] : "Android"

            // 1. Мгновенно закрываем окно QR-кода на главном потоке
            if let window = self.pairingWindow {
                window.orderOut(nil)
                window.close()
                self.pairingWindow = nil
            }

            // 2. Регистрируем устройство и перезапускаем WebRTC P2P.
            // Iroh/QUIC — backlog (TASK-042) и здесь не запускается.
            DeviceManager.shared.addDevice(name: deviceName)
            if let key = SecurityManager.shared.currentKey {
                WebRTCManager.shared.start(sharedKey: key)
            }

            showNotification(
                title: "notif_pair_title".localized,
                body: "notif_pair_body".localized(with: deviceName)
            )
            animateIcon()
            return
        }

        ClipboardManager.shared.copyText(text)
        showNotification(title: "notif_copied_title".localized, body: "notif_copied_body".localized)
        animateIcon()
    }
}
```

---

## 3. Сервер ретрансляции Go (`server/relay.go`)

Используемая библиотека: **[`coder/websocket` (`github.com/coder/websocket`)](https://github.com/coder/websocket)**.
Этот код используется как опциональный быстрый релей для пользователей со своим VPS.

**Требования контракта (обязательны):**
* сервер **не стартует** без auth token (fail closed); token читается из env/file
  и никогда не коммитится;
* production использует **WSS**; cleartext WS допустим только для явного
  debug/local запуска;
* `OriginPatterns` — allowlist, не `*`;
* superseded sockets закрываются асинхронно; `offline` публикуется только если
  уходящий клиент всё ещё текущий peer роли;
* нужны per-peer write deadline и bounded frame size.

**Текущее состояние:** `server/main.go` fail-closed без token, поддерживает
`-token-file` и `-allowed-origins`; `Hub.validateAuth` отклоняет пустой token;
`OriginPatterns` — allowlist. `airpaste-relay.service` передаёт
`-token-file`/`-allowed-origins`. TLS терминируется внешним прокси; сам сервер
слушает HTTP/WS. Superseded-сокет закрывается асинхронно (`CloseNow` в
goroutine), а `offline` не публикуется для заменённого клиента (TASK-065/066).

Фрагмент ниже близок к текущей реализации; актуальная сигнатура
`register(...) (*Client, *Client, error)`, а специальной ветки `__probe__` в
текущем `relay.go` нет.

```go
func (h *Hub) register(roomID, role string, conn *websocket.Conn) (*Client, *Client) {
	if roomID == "__probe__" {
		return &Client{role: role, conn: conn}, nil
	}

	h.mu.Lock()
	room, exists := h.rooms[roomID]
	if !exists {
		room = &Room{id: roomID, peers: make(map[string]*Client)}
		h.rooms[roomID] = room
	}
	h.mu.Unlock()

	room.mu.Lock()
	oldClient := room.peers[role]
	client := &Client{role: role, room: room, conn: conn}
	room.peers[role] = client
	otherPeer := room.getOtherPeerLocked(role)
	room.mu.Unlock()

	if oldClient != nil {
		_ = oldClient.conn.CloseNow()
	}

	return client, otherPeer
}

func (h *Hub) unregister(client *Client) {
	if client.room == nil {
		return
	}
	room := client.room

	room.mu.Lock()
	if current, ok := room.peers[client.role]; !ok || current != client {
		room.mu.Unlock()
		return
	}
	delete(room.peers, client.role)
	remainingPeer := room.getOtherPeerLocked(client.role)
	isEmpty := len(room.peers) == 0
	room.mu.Unlock()

	if remainingPeer != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = remainingPeer.sendJSON(ctx, PresenceMessage{
			Type:   "presence",
			Peer:   client.role,
			Status: "offline",
		})
	}

	if isEmpty {
		h.mu.Lock()
		if r, ok := h.rooms[room.id]; ok && len(r.peers) == 0 {
			delete(h.rooms, room.id)
		}
		h.mu.Unlock()
	}
}
```

---

## 4. Интеграционная матрица MCP-серверов и Agent Skills для Планировщика и Разработчика

При планировании и написании кода по спецификации AirWire v3 используйте следующие инструменты из [`.agents/mcp_catalog.json`](file:///Users/test/LittleProjects/AirPaste/.agents/mcp_catalog.json), [`.agents/skills/`](file:///Users/test/LittleProjects/AirPaste/.agents/skills) и официальных репозиториев GitHub:

### 4.1. MCP-серверы (Model Context Protocol)

| Этап разработки | Имя в `mcp_catalog.json` | GitHub-репозиторий | Назначение при внедрении AirWire v3 |
| :--- | :--- | :--- | :--- |
| **Сборка и тесты macOS** | `xcodebuild` | [getsentry/MobileBuildMCP](https://github.com/getsentry/MobileBuildMCP) | Сборка `AirPaste.xcodeproj` и прогон unit-тестов `StreamFrameParser`. `IrohLib` появится только в backlog TASK-042. |
| **Семантический анализ Swift** | `swiftlens` | [swiftlens/swiftlens](https://github.com/swiftlens/swiftlens) | Проверка акторной изоляции `AirWireReceiverActor` и `FileTransferResumeTracker` через `SourceKit-LSP`. |
| **Справка по API Apple** | `apple-docs` | [kimsungwhee/apple-docs-mcp](https://github.com/kimsungwhee/apple-docs-mcp) | Документация по [NWConnection](https://developer.apple.com/documentation/network/nwconnection), `FileHandle` и `CryptoKit`. |
| **Отладка Android и тесты обрыва Wi-Fi** | `android-adb` | [landicefu/android-adb-mcp-server](https://github.com/landicefu/android-adb-mcp-server) | Симуляция переключения Wi-Fi ↔ LTE (`svc wifi disable/enable`) для проверки докачки по `ByteOffset`. |
| **Кроссплатформенная UI-автоматизация** | `mobile-mcp` / `macos-mcp` | [mobile-next/mobile-mcp](https://github.com/mobile-next/mobile-mcp) / [MetaMask/device-mcp](https://github.com/MetaMask/device-mcp) | Сквозная проверка закрытия окна QR-кода и передачи файлов через Share Sheet. |

### 4.2. Профильные Agent Skills (Навыки ИИ-агента)

| Локальный навык / Каталог | Внешний источник на GitHub | В каких модулях применять |
| :--- | :--- | :--- |
| **Iroh P2P QUIC Skill** | [plurigrid-iroh-p2p](https://www.skillsdirectory.com/skills/plurigrid-iroh-p2p) + [n0-computer/iroh-ffi](https://github.com/n0-computer/iroh-ffi) | **Модуль 04 (backlog):** будущее подключение `computer.iroh:iroh`/`IrohLib`; в текущем коде не используется. |
| `.agents/skills/swift-concurrency-pro` | [twostraws/Swift-Concurrency-Agent-Skill](https://github.com/twostraws/Swift-Concurrency-Agent-Skill) | **Модули 01, 02, 06:** неблокирующая работа с `actor` и `@MainActor`; `IrohNodeManager` — backlog. |
| `.agents/skills/swiftui-pro` | [twostraws/SwiftUI-Agent-Skill](https://github.com/twostraws/swiftui-agent-skill) / [AvdLee/SwiftUI-Agent-Skill](https://github.com/AvdLee/SwiftUI-Agent-Skill) | **Модуль 06:** индикация прогресса в `ActiveTransfersView` и статуса соединения в Menu Bar. |
| `.agents/skills/claude-android-ninja` | [VoltAgent/awesome-agent-skills](https://github.com/VoltAgent/awesome-agent-skills) | **Модули 01, 02, 04, 05:** корутины [Kotlinx Coroutines](https://github.com/kotlin/kotlinx.coroutines), `PersistentLanSession` и Zero-Copy `ContentResolver`. |
| `.agents/skills/golang-concurrency` | Стандарт [agentskills/agentskills](https://github.com/agentskills/agentskills) | **Модуль 06:** потокобезопасная маршрутизация фреймов в `server/relay.go`. |
