//
//  AirPasteApp.swift
//  AirPaste
//
//  Created by Fox on 14.05.2026.
//

import SwiftUI
import Combine
import CoreImage
import UserNotifications
import CryptoKit

@main
struct AirPasteApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    var body: some Scene {
        // No WindowGroup here to prevent a window from opening on launch
        Settings {
            SettingsView()
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem?
    var pairingWindow: NSWindow?
    let networkService = NetworkService()
    let cloudRelay = FirebaseCloudRelay()
    
    var statusHostingView: NSHostingView<StatusMenuItemView>?
    let statusMenu = NSMenu()
    var statusMenuItem: NSMenuItem?
    var currentStatus: String = "Waiting for connection..."
    var cancellables = Set<AnyCancellable>()
    var previousTransferCount: Int = 0
    // Маркер первого NSMenuItem истории в меню (для перестройки)
    private var historyStartIndex: Int = 0
    // SwiftUI-хостинг для активных передач
    private var transfersHostingView: NSHostingView<ActiveTransfersView>?
    private let logger = AppLogger(category: "AppDelegate")
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        logger.info("AirPaste macOS started (Debug logging: \(FileLogger.shared.isDebugEnabled))")
        setupStatusItem()
        networkService.start()
        
        // Restore sandbox bookmark on startup so history previews can be read immediately
        _ = BookmarkManager.shared.restoreBookmark()
        
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        
        // Start Cloud Relay and Custom Server Relay if we have a key
        if let key = SecurityManager.shared.currentKey {
            cloudRelay.start(sharedSecret: key) { [weak self] type, data in
                self?.handleRelayedData(type: type, data: data)
            }
            CustomServerRelay.shared.start(sharedSecret: key) { [weak self] type, data in
                self?.handleRelayedData(type: type, data: data)
            }
            // Запускаем WebRTC-менеджер для P2P туннеля через интернет
            WebRTCManager.shared.start(sharedKey: key)
        }
        
        // Наблюдение за статусом сети
        networkService.$status.sink { [weak self] newStatus in
            // self?.statusMenuItem?.title = "Статус: \(newStatus)"
            // Obsolete: UI is driven by currentStatus and updateStatusText()
        }.store(in: &cancellables)
        
        // Подписка на входящие данные буфера обмена (typed notifications from NetworkService)
        NotificationCenter.default.addObserver(self, selector: #selector(handleIncomingText(_:)), name: .didReceiveTextData, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleIncomingImage(_:)), name: .didReceiveImageData, object: nil)
        // Legacy fallback (for backward compatibility)
        NotificationCenter.default.addObserver(self, selector: #selector(handleIncomingData(_:)), name: .didReceiveClipboardData, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(updateHistoryUI(_:)), name: .didUpdateClipboardHistory, object: nil)
        
        FileTransferManager.shared.$activeTransfers
            .map { $0.isEmpty }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.rebuildHistorySection()
            }
            .store(in: &cancellables)
            
        WebRTCManager.shared.$isConnected
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isConnected in
                self?.updateP2PStatusText(isConnected: isConnected)
            }
            .store(in: &cancellables)
            
        CustomServerRelay.shared.$isConnected
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateStatusText()
            }
            .store(in: &cancellables)
            
        CustomServerRelay.shared.$isPeerOnline
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateStatusText()
            }
            .store(in: &cancellables)
            
        HistoryManager.shared.$items
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.rebuildHistorySection()
            }
            .store(in: &cancellables)
            
        NotificationCenter.default.addObserver(forName: NSNotification.Name("DismissMenu"), object: nil, queue: .main) { [weak self] _ in
            self?.statusItem?.menu?.cancelTracking()
        }
    }
    
    private func handleRelayedData(type: UInt8, data: Data) {
        // 1. AirWire v3 frame detection and parsing
        let byte0 = data.first ?? 0
        let isAirWireV3 = (data.count >= StreamFrameParser.headerSize) &&
            (((byte0 >> 4) == 3) || (byte0 == 0x22) || (byte0 == 0x23))

        if isAirWireV3, let masterKey = SecurityManager.shared.currentKey {
            do {
                let header = try StreamFrameParser.parseHeader(data)
                let sessionKey = AirWireHkdf.deriveSessionKey(masterKey: masterKey, transferId: header.transferId)
                let (_, decryptedPayload) = try StreamFrameParser.decodeSingleFrame(data, using: sessionKey)

                logger.info("Decoded AirWire v3 frame from Cloud Relay: type=\(header.frameType), transferId=\(header.transferId), size=\(decryptedPayload.count)B")

                Task {
                    let saveDir = BookmarkManager.shared.restoreBookmark() ??
                        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first ??
                        URL(fileURLWithPath: NSTemporaryDirectory())

                    _ = await AirWireReceiverActor.shared.processIncomingFrame(
                        header: header,
                        payload: decryptedPayload,
                        saveDirectory: saveDir,
                        masterKey: masterKey,
                        onTextDecoded: { text in
                            NotificationCenter.default.post(
                                name: .didReceiveTextData,
                                object: text,
                                userInfo: ["source": "status_cloud_relay".localized]
                            )
                        },
                        onImageDecoded: { imgData, isScreenshot in
                            NotificationCenter.default.post(
                                name: .didReceiveImageData,
                                object: imgData,
                                userInfo: ["source": "status_cloud_relay".localized, "isScreenshot": isScreenshot]
                            )
                        }
                    )
                }
                return
            } catch {
                logger.error("Failed to decode AirWire v3 frame from Cloud Relay: \(error.localizedDescription)")
            }
        }

        guard let packetType = NetworkService.PacketType(rawValue: type) else { return }
        
        let payload: Data
        if packetType.isEncrypted {
            // Data from Cloud Relay needs to be decrypted if it's marked as encrypted.
            // If already decrypted or plain, fall back to data directly.
            if let decrypted = SecurityManager.shared.decrypt(data: data) {
                payload = decrypted
            } else {
                payload = data
            }
        } else {
            // If packet type is marked unencrypted, inspect if it was encrypted by sender anyway
            if let decrypted = SecurityManager.shared.decrypt(data: data) {
                payload = decrypted
            } else {
                payload = data
            }
        }
        
        DispatchQueue.main.async {
            if !packetType.isImage {
                if let text = String(data: payload, encoding: .utf8) {
                    NotificationCenter.default.post(name: .didReceiveTextData, object: text, userInfo: ["source": "status_cloud_relay".localized])
                }
            } else {
                NotificationCenter.default.post(name: .didReceiveImageData, object: payload, userInfo: ["source": "status_cloud_relay".localized, "isScreenshot": packetType.isScreenshot])
            }
        }
    }
    
    @objc func handleIncomingText(_ notification: Notification) {
        if let source = notification.userInfo?["source"] as? String {
            currentStatus = source
            updateStatusText()
        }
        
        if let text = notification.object as? String {
            if text.hasPrefix("__PAIR_SUCCESS__") {
                let parts = text.split(separator: ":", maxSplits: 1).map(String.init)
                let deviceName = parts.count > 1 ? parts[1] : "Unknown Device"
                
                // Закрываем QR-окно (если оно открыто)
                if let window = self.pairingWindow {
                    window.orderOut(nil)
                    window.close()
                    self.pairingWindow = nil
                }
                
                // Всегда регистрируем устройство и показываем уведомление
                DeviceManager.shared.addDevice(name: deviceName)
                
                // Перезапуск WebRTC P2P с текущим ключом (на случай нового сопряжения)
                if let key = SecurityManager.shared.currentKey {
                    WebRTCManager.shared.start(sharedKey: key)
                }
                
                let content = UNMutableNotificationContent()
                content.title = "notif_pair_title".localized
                content.body = "notif_pair_body".localized(with: deviceName)
                content.sound = .default
                let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
                UNUserNotificationCenter.current().add(request)
                
                return
            }
            
            ClipboardManager.shared.copyText(text)
            showNotification(title: "notif_copied_title".localized, body: "notif_copied_body".localized)
            animateIcon()
        }
    }
    
    @objc func handleIncomingImage(_ notification: Notification) {
        if let source = notification.userInfo?["source"] as? String {
            currentStatus = source
            updateStatusText()
        }
        let isScreenshot = notification.userInfo?["isScreenshot"] as? Bool ?? false
        
        if let data = notification.object as? Data {
            ClipboardManager.shared.copyImageFromData(data, isScreenshot: isScreenshot)
            showNotification(title: "notif_image_title".localized, body: "notif_image_body".localized)
            animateIcon()
        }
    }
    
    @objc func handleIncomingData(_ notification: Notification) {
        if let data = notification.object as? Data {
            ClipboardManager.shared.copyToClipboard(data: data)
            animateIcon()
        }
    }
    
    func showNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
    
    func animateIcon() {
        guard let button = statusItem?.button else { return }
        
        // Быстрая анимация: меняем иконку на "заполненную" или другую на короткое время
        let originalImage = NSImage(systemSymbolName: "paperplane.fill", accessibilityDescription: "AirPaste")
        let activeImage = NSImage(systemSymbolName: "paperplane.circle.fill", accessibilityDescription: "Receiving...")
        
        button.image = activeImage
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            button.image = originalImage
        }
    }
    
    @objc func updateHistoryUI(_ notification: Notification) {
        if let entry = notification.object as? HistoryItem {
            HistoryManager.shared.add(entry)
            if entry.fileURL != nil {
                animateIcon()
            }
        }
    }
    
    func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        
        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "paperplane.fill", accessibilityDescription: "AirPaste")
        }
        
        statusMenu.delegate = self
        statusItem?.menu = statusMenu
        setupMenu()
    }
    
    // MARK: - NSMenuDelegate

    func menuDidClose(_ menu: NSMenu) {}

    func menuNeedsUpdate(_ menu: NSMenu) {
        HistoryManager.shared.cleanupMissingFiles()
        rebuildHistorySection()
    }

    // MARK: - History section rebuild

    /// Пересобирает только блок истории внутри уже существующего меню.
    /// Не трогает «Статус», «Привязать», «Настройки», «Выйти».
    private func rebuildHistorySection() {
        let menu = statusMenu

        // Удаляем всё от historyStartIndex до первого сепаратора после него
        // (это блок: [transfers?] [separator?] [заголовок] [items...] [separator])
        while menu.items.count > historyStartIndex {
            let item = menu.items[historyStartIndex]
            // Стоп: дошли до статического нижнего сепаратора
            // Он идёт перед "Привязать новое устройство"
            if item.isSeparatorItem,
               let next = menu.items[safe: historyStartIndex + 1],
               !next.isSeparatorItem,
               next.action == #selector(showPairingCode) {
                break
            }
            menu.removeItem(at: historyStartIndex)
        }

        var insertAt = historyStartIndex

        func insert(_ item: NSMenuItem) {
            menu.insertItem(item, at: insertAt)
            insertAt += 1
        }

        // ── Активные передачи ────────────────────────────────────────────
        let transfers = FileTransferManager.shared.activeTransfers
        if !transfers.isEmpty {
            let transferItem = NSMenuItem()
            let transferView = NSHostingView(rootView: ActiveTransfersView())
            transferView.frame = NSRect(x: 0, y: 0, width: 360, height: 1)
            transferView.autoresizingMask = [.width]
            transferView.setFrameSize(transferView.fittingSize)
            transferItem.view = transferView
            transfersHostingView = transferView
            insert(transferItem)
            insert(NSMenuItem.separator())
        }

        // ── Заголовок «Недавние синхронизации» ──────────────────────────
        let headerItem = NSMenuItem()
        let headerView = NSHostingView(rootView:
            HStack {
                Text("menu_recent_syncs".localized.uppercased())
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.secondary)
                    .tracking(0.5)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .padding(.bottom, 2)
        )
        headerView.autoresizingMask = [.width]
        headerView.frame = NSRect(x: 0, y: 0, width: 340, height: 20)
        headerItem.view = headerView
        insert(headerItem)

        // ── Элементы истории ─────────────────────────────────────────────
        let items = HistoryManager.shared.items
        if items.isEmpty {
            let emptyItem = NSMenuItem()
            let emptyView = NSHostingView(rootView: MenuEmptyStateView())
            emptyView.autoresizingMask = [.width]
            emptyView.frame = NSRect(x: 0, y: 0, width: 340, height: 48)
            emptyItem.view = emptyView
            insert(emptyItem)
        } else {
            // Показываем только последние 5 элементов в меню
            let recentItems = Array(items.prefix(5))
            for histItem in recentItems {
                let menuItem = NSMenuItem()
                menuItem.target = self
                let itemView = HistoryMenuItemView(item: histItem) { [weak self] in
                    if histItem.isFileOrImage, let url = histItem.resolvedFileURL {
                        guard FileManager.default.fileExists(atPath: url.path) else {
                            NSSound.beep()
                            return
                        }
                        self?.statusMenu.cancelTracking()
                        DispatchQueue.main.async {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                        return
                    }
                    ClipboardManager.shared.copyTextWithoutHistory(histItem.text)
                }
                menuItem.view = itemView
                insert(menuItem)
            }
        }
        
        // Кнопка «Вся история...» — доступна всегда для прямого перехода
        let allHistoryItem = NSMenuItem(
            title: "menu_all_history".localized,
            action: #selector(openHistoryWindow),
            keyEquivalent: "h"
        )
        allHistoryItem.target = self
        allHistoryItem.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil)
        insert(allHistoryItem)
    }
    
    func setupMenu() {
        let menu = statusMenu
        menu.minimumWidth = 340
        menu.removeAllItems()

        // Статус подключения
        let statusItem = NSMenuItem()
        let statusView = StatusMenuItemView(
            currentStatus: currentStatus,
            isP2PConnected: WebRTCManager.shared.isConnected,
            isRelayConnected: CustomServerRelay.shared.isConnected,
            isPeerOnline: CustomServerRelay.shared.isPeerOnline
        )
        let hostingView = NSHostingView(rootView: statusView)
        hostingView.autoresizingMask = [.width]
        hostingView.frame = NSRect(x: 0, y: 0, width: 340, height: 32)
        statusItem.view = hostingView
        
        menu.addItem(statusItem)
        self.statusMenuItem = statusItem
        self.statusHostingView = hostingView
        
        menu.addItem(NSMenuItem.separator())

        // Запоминаем индекс, с которого начинается динамическая часть (история)
        historyStartIndex = menu.items.count

        // Динамическая часть строится через rebuildHistorySection()
        // Сепаратор-маркер границы истории и статичных пунктов меню
        menu.addItem(NSMenuItem.separator())

        // Кнопка подключения устройств
        let pairItem = NSMenuItem(title: "menu_pair_device".localized, action: #selector(showPairingCode), keyEquivalent: "p")
        pairItem.image = NSImage(systemSymbolName: "qrcode", accessibilityDescription: nil)
        menu.addItem(pairItem)

        menu.addItem(NSMenuItem.separator())

        let openFolderItem = NSMenuItem(title: "menu_open_folder".localized, action: #selector(openSavedFilesFolder), keyEquivalent: "o")
        openFolderItem.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        menu.addItem(openFolderItem)

        let settingsItem = NSMenuItem(title: "menu_settings".localized, action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        menu.addItem(settingsItem)

        let quitItem = NSMenuItem(title: "menu_quit".localized, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quitItem.image = NSImage(systemSymbolName: "power", accessibilityDescription: nil)
        menu.addItem(quitItem)

        // Сразу строим историю
        rebuildHistorySection()
    }

    /// Обновляет только строку статуса — без перестройки меню
    func updateStatusText() {
        statusHostingView?.rootView = StatusMenuItemView(
            currentStatus: currentStatus,
            isP2PConnected: WebRTCManager.shared.isConnected,
            isRelayConnected: CustomServerRelay.shared.isConnected,
            isPeerOnline: CustomServerRelay.shared.isPeerOnline
        )
    }
    
    func updateP2PStatusText(isConnected: Bool) {
        statusHostingView?.rootView = StatusMenuItemView(
            currentStatus: currentStatus,
            isP2PConnected: isConnected,
            isRelayConnected: CustomServerRelay.shared.isConnected,
            isPeerOnline: CustomServerRelay.shared.isPeerOnline
        )
    }
    
    private func updateStatusItemAppearance() {
        // Obsolete
    }
    
    @objc func copyFromHistory(_ sender: NSMenuItem) {
        // Obsolete
    }
    
    @objc func showPairingCode() {
        if let existing = pairingWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        
        let hasExistingKey = SecurityManager.shared.currentKey != nil
        let base64Key = SecurityManager.shared.getCurrentOrGeneratePairingCode()
        
        // Start Cloud Relay / WebRTC only if we didn't have a key before
        // (if we already had a key, they are already running)
        if !hasExistingKey, let key = SecurityManager.shared.currentKey {
            cloudRelay.start(sharedSecret: key) { [weak self] type, data in
                self?.handleRelayedData(type: type, data: data)
            }
            CustomServerRelay.shared.start(sharedSecret: key) { [weak self] type, data in
                self?.handleRelayedData(type: type, data: data)
            }
            WebRTCManager.shared.start(sharedKey: key)
        }
        
        let ip = getLocalIPAddress() ?? "0.0.0.0"
        let port = networkService.currentPort ?? 0
        let defaultName = Host.current().localizedName ?? "My Mac"
        let savedName = UserDefaults.standard.string(forKey: "device_name") ?? defaultName
        
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 530),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "pair_window_title".localized
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.center()
        
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            self?.pairingWindow = nil
        }
        
        let pairingView = PairingView(
            base64Key: base64Key,
            ipAddress: ip,
            port: port,
            deviceName: savedName,
            closeAction: { [weak self] in
                self?.pairingWindow?.close()
                self?.pairingWindow = nil
            }
        )
        
        window.contentView = NSHostingView(rootView: pairingView)
        
        self.pairingWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    
    var settingsWindow: NSWindow?
    
    @objc func openSettings() {
        if settingsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 400, height: 250),
                styleMask: [.titled, .closable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.title = "settings_title".localized
            window.titlebarAppearsTransparent = true
            window.isReleasedWhenClosed = false
            window.center()
            
            window.contentView = NSHostingView(rootView: SettingsView())
            self.settingsWindow = window
            
            // To ensure the window sets itself to nil when closed
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                self?.settingsWindow = nil
            }
        }
        
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    
    @objc func openSavedFilesFolder() {
        let url: URL
        if let bookmarkedUrl = BookmarkManager.shared.restoreBookmark() {
            url = bookmarkedUrl
        } else {
            let defaultDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!.appendingPathComponent("AirPaste")
            let dirPath = UserDefaults.standard.string(forKey: "save_directory") ?? defaultDir.path
            url = URL(fileURLWithPath: dirPath)
        }
        
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        
        NSWorkspace.shared.open(url)
    }
    
    var historyWindow: NSWindow?
    
    @objc func openHistoryWindow() {
        if historyWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.title = "История"
            window.titlebarAppearsTransparent = true
            window.isReleasedWhenClosed = false
            // Включаем прозрачность окна для Liquid Glass blur
            window.isOpaque = false
            window.backgroundColor = .clear
            window.center()
            
            let hostingView = NSHostingView(rootView: HistoryWindowView())
            window.contentView = hostingView
            self.historyWindow = window
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                self?.historyWindow = nil
            }
        }
        historyWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct StatusMenuItemView: View {
    let currentStatus: String
    let isP2PConnected: Bool
    var isRelayConnected: Bool = false
    var isPeerOnline: Bool = false
    
    // Determine active badge label and state
    private var transportBadge: (text: String, dotColor: Color) {
        if isRelayConnected {
            return ("RELAY", isPeerOnline ? .green : .orange)
        } else if isP2PConnected {
            return ("P2P", .green)
        } else if currentStatus != "Waiting for connection..." && !currentStatus.isEmpty {
            return ("LAN", .green)
        } else {
            return ("LAN", .secondary)
        }
    }
    
    private var statusIconName: String {
        if isPeerOnline || isP2PConnected || (currentStatus != "Waiting for connection..." && !currentStatus.isEmpty) {
            return "antenna.radiowaves.left.and.right"
        } else if isRelayConnected {
            return "bolt.horizontal.circle"
        } else {
            return "antenna.radiowaves.left.and.right.slash"
        }
    }
    
    private var statusIconColor: Color {
        if isPeerOnline || isP2PConnected || (currentStatus != "Waiting for connection..." && !currentStatus.isEmpty) {
            return .green
        } else if isRelayConnected {
            return .orange
        } else {
            return .secondary
        }
    }
    
    private var displayText: String {
        if isRelayConnected {
            if isPeerOnline {
                return "status_peer_online".localized
            } else {
                return "status_relay_waiting".localized
            }
        } else if currentStatus == "Waiting for connection..." || currentStatus.isEmpty {
            return "menu_status_waiting".localized
        } else {
            return "menu_status_connected".localized(with: currentStatus)
        }
    }
    
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: statusIconName)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(statusIconColor)
                .frame(width: 14, alignment: .center)

            Text(displayText)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
            
            Spacer(minLength: 4)
            
            HStack(spacing: 4) {
                Circle()
                    .fill(transportBadge.dotColor)
                    .frame(width: 6, height: 6)
                Text(transportBadge.text)
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(
                Capsule()
                    .fill(Color.secondary.opacity(0.12))
            )
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
