import SwiftUI
import AppKit

enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "general"
    case devices = "devices"
    case history = "history"
    case network = "network"
    case about = "about"
    
    var id: String { rawValue }
    
    var title: String {
        switch self {
        case .general: return "settings_general".localized.isEmpty ? "Основные" : "settings_general".localized
        case .devices: return "settings_devices".localized.isEmpty ? "Устройства" : "settings_devices".localized
        case .history: return "История"
        case .network: return "Сеть и статус"
        case .about: return "О программе"
        }
    }
    
    var iconName: String {
        switch self {
        case .general: return "gearshape.fill"
        case .devices: return "laptopcomputer.and.iphone"
        case .history: return "clock.arrow.circlepath"
        case .network: return "network"
        case .about: return "info.circle.fill"
        }
    }
}

struct SettingsView: View {
    @StateObject private var viewModel = SettingsViewModel()
    @State private var selectedTab: SettingsTab? = .general
    
    var body: some View {
        NavigationSplitView {
            List(SettingsTab.allCases, selection: $selectedTab) { tab in
                NavigationLink(value: tab) {
                    Label(tab.title, systemImage: tab.iconName)
                        .font(.system(size: 13, weight: .medium))
                        .padding(.vertical, 3)
                }
            }
            .listStyle(SidebarListStyle())
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 230)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    Divider()
                    HStack(spacing: 6) {
                        Circle()
                            .fill(viewModel.isServiceRunning ? Color.green : Color.red)
                            .frame(width: 8, height: 8)
                        Text(viewModel.isServiceRunning ? "Служба активна" : "Остановлена")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                }
            }
        } detail: {
            ZStack {
                Color.clear
                    .background(.ultraThinMaterial)
                
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        switch selectedTab ?? .general {
                        case .general:
                            GeneralSettingsSection(viewModel: viewModel)
                        case .devices:
                            DevicesSettingsSection(viewModel: viewModel)
                        case .history:
                            HistorySettingsSection(viewModel: viewModel)
                        case .network:
                            NetworkSettingsSection(viewModel: viewModel)
                        case .about:
                            AboutSettingsSection()
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(width: 660, height: 490)
    }
}

// MARK: - 1. General Settings (Heuristics #1, #2, #3, #5)

struct GeneralSettingsSection: View {
    @ObservedObject var viewModel: SettingsViewModel
    
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Основные настройки")
                .font(.title2.bold())
            
            // Device Name Card
            SettingsCard(title: "Имя устройства", icon: "laptopcomputer", iconColor: .blue) {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Имя компьютера", text: $viewModel.deviceName)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                        .controlSize(.large)
                        .frame(maxWidth: .infinity)
                    
                    Text("Это имя будет отображаться на других устройствах при передаче файлов и буфера.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            
            // Save Directory Card (Heuristics #2, #5)
            SettingsCard(title: "Папка сохранения файлов", icon: "folder.fill", iconColor: .orange) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text(viewModel.saveDirectory)
                            .font(.system(.callout, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(NSColor.controlBackgroundColor))
                            .cornerRadius(6)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                            )
                        
                        Button("Выбрать...") {
                            viewModel.selectSaveDirectory()
                        }
                        
                        Button {
                            viewModel.showInFinder()
                        } label: {
                            Image(systemName: "arrow.up.forward.app")
                        }
                        .help("Показать папку в Finder")
                    }
                    
                    HStack(spacing: 6) {
                        Image(systemName: viewModel.isSaveDirectoryWritable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundColor(viewModel.isSaveDirectoryWritable ? .green : .yellow)
                            .font(.caption)
                        Text(viewModel.saveDirectoryStatusMessage)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
            
            // Clipboard Monitoring Card
            SettingsCard(title: "Синхронизация буфера обмена", icon: "doc.on.clipboard.fill", iconColor: .indigo) {
                Toggle(isOn: $viewModel.allowHistory) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Автоматически сохранять полученный текст")
                            .font(.body)
                        Text("При отключении текст будет копироваться в буфер без сохранения в историю.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(SwitchToggleStyle())
                .frame(maxWidth: .infinity)
            }
            
            // Lossless Media Card (TASK-033)
            SettingsCard(title: "Качество передаваемых фото", icon: "photo.stack.fill", iconColor: .teal) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Оригинальное качество (без сжатия)")
                                .font(.body)
                            Text("Отправка фото в исходном разрешении без предварительного WebP-сжатия (15–50 МБ).")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { viewModel.isLosslessMediaEnabled },
                            set: { viewModel.saveLosslessMediaToggle(enabled: $0) }
                        ))
                        .labelsHidden()
                        .toggleStyle(SwitchToggleStyle())
                    }
                    
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                        Text("Передача без сжатия доступна по локальной сети или через собственный сервер ретрансляции. Firestore ограничивает документ 1 МиБ; после Base64 исходные данные через Firebase Cloud Relay должны быть не больше примерно 767 КиБ.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .padding(.top, 2)
                }
            }
            
            // Reset to defaults (Heuristic #3)
            HStack {
                Spacer()
                Button("Сбросить по умолчанию") {
                    viewModel.showResetConfirm = true
                }
                .confirmationDialog(
                    "Сбросить настройки к стандартным?",
                    isPresented: $viewModel.showResetConfirm,
                    titleVisibility: .visible
                ) {
                    Button("Сбросить", role: .destructive) {
                        viewModel.resetToDefaults()
                    }
                    Button("Отмена", role: .cancel) {}
                } message: {
                    Text("Имя устройства, лимиты истории и папка сохранения вернутся к значениям по умолчанию.")
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 2. Devices Settings (Heuristics #5, #6)

struct DevicesSettingsSection: View {
    @ObservedObject var viewModel: SettingsViewModel
    @StateObject private var deviceManager = DeviceManager.shared
    @State private var deviceToDelete: UUID?
    @State private var showDeleteConfirm = false
    
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Сопряженные устройства")
                        .font(.title2.bold())
                    Text("Устройства, авторизованные для прямого защищенного обмена.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Text("Всего: \(deviceManager.devices.count)")
                    .font(.caption.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.06))
                    .cornerRadius(6)
            }
            
            if deviceManager.devices.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "iphone.slash")
                        .font(.system(size: 36))
                        .foregroundColor(.secondary)
                    Text("Нет сопряженных устройств")
                        .font(.headline)
                    Text("Отсканируйте QR-код в меню AirPaste с вашего телефона, чтобы добавить устройство.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 48)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor).opacity(0.55))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.25), Color.white.opacity(0.04)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1
                        )
                )
            } else {
                VStack(spacing: 8) {
                    ForEach($deviceManager.devices) { $device in
                        HStack(spacing: 12) {
                            Image(systemName: "candybarphone")
                                .font(.system(size: 20))
                                .foregroundColor(.accentColor)
                                .frame(width: 32, height: 32)
                                .background(Color.accentColor.opacity(0.1))
                                .clipShape(Circle())
                            
                            VStack(alignment: .leading, spacing: 2) {
                                TextField("Имя устройства", text: $device.alias)
                                    .textFieldStyle(PlainTextFieldStyle())
                                    .font(.headline)
                                    .onChange(of: device.alias) { newAlias in
                                        deviceManager.updateAlias(id: device.id, newAlias: newAlias)
                                    }
                                
                                Text(device.originalName)
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            
                            Spacer()
                            
                            Button(role: .destructive) {
                                deviceToDelete = device.id
                                showDeleteConfirm = true
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundColor(.red.opacity(0.8))
                            }
                            .buttonStyle(PlainButtonStyle())
                            .help("Удалить сопряжение")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.6))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(
                                    LinearGradient(
                                        colors: [Color.white.opacity(0.25), Color.white.opacity(0.04)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ),
                                    lineWidth: 1
                                )
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .confirmationDialog(
                    "Удалить устройство из сопряженных?",
                    isPresented: $showDeleteConfirm,
                    titleVisibility: .visible
                ) {
                    Button("Удалить", role: .destructive) {
                        if let id = deviceToDelete {
                            deviceManager.removeDevice(id: id)
                        }
                    }
                    Button("Отмена", role: .cancel) {}
                } message: {
                    Text("Для повторного подключения потребуется повторно отсканировать QR-код.")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 3. History Settings (Heuristics #1, #3)

struct HistorySettingsSection: View {
    @ObservedObject var viewModel: SettingsViewModel
    @StateObject private var historyManager = HistoryManager.shared
    
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("История буфера обмена")
                .font(.title2.bold())
            
            SettingsCard(title: "Максимальное число записей", icon: "slider.horizontal.3", iconColor: .purple) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("\(viewModel.historyLimit) записей")
                            .font(.headline)
                            .frame(minWidth: 90, alignment: .leading)
                        
                        Slider(value: Binding(
                            get: { Double(viewModel.historyLimit) },
                            set: { viewModel.historyLimit = Int($0) }
                        ), in: 10...200, step: 5)
                    }
                    
                    Text("Старые записи автоматически вытесняются при превышении выбранного лимита.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            
            SettingsCard(title: "Управление сохраненными записями", icon: "tray.full.fill", iconColor: .teal) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Сохранено в локальной истории: \(historyManager.items.count)")
                            .font(.body)
                        Text("История зашифрована и доступна в строке меню.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    
                    Spacer()
                    
                    Button(role: .destructive) {
                        viewModel.showClearHistoryConfirm = true
                    } label: {
                        Label("Очистить историю", systemImage: "trash")
                    }
                    .confirmationDialog(
                        "Очистить всю историю AirPaste?",
                        isPresented: $viewModel.showClearHistoryConfirm,
                        titleVisibility: .visible
                    ) {
                        Button("Очистить все", role: .destructive) {
                            viewModel.clearHistory()
                        }
                        Button("Отмена", role: .cancel) {}
                    } message: {
                        Text("Все сохраненные фрагменты текста будут удалены без возможности восстановления.")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 4. Network Status Section (Heuristic #1)

struct NetworkSettingsSection: View {
    @ObservedObject var viewModel: SettingsViewModel
    @State private var copiedAlert = false
    
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Сеть и диагностика")
                .font(.title2.bold())
            
            SettingsCard(title: "Параметры локального сервиса", icon: "antenna.radiowaves.left.and.right", iconColor: .green) {
                VStack(spacing: 12) {
                    NetworkRow(label: "Сетевой интерфейс", value: "Wi-Fi / LAN")
                    Divider()
                    NetworkRow(label: "Локальный IP-адрес", value: viewModel.localIP, canCopy: true)
                    Divider()
                    NetworkRow(label: "Порт передачи (TCP)", value: "\(viewModel.localPort)")
                    Divider()
                    NetworkRow(label: "Служба Bonjour (mDNS)", value: "_airpaste._tcp (Активна)")
                    Divider()
                    NetworkRow(label: "Шифрование канала", value: "AES-GCM-256 (E2EE)")
                }
            }
            
            // Custom Server Relay Card (TASK-033)
            SettingsCard(title: "Собственный сервер ретрансляции", icon: "server.rack", iconColor: .blue) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Использовать собственный сервер")
                                .font(.body)
                            Text("Маршрутизация трафика и передача оригиналов медиафайлов через частный сервер (обход лимита Firestore: 1 МиБ на документ после Base64).")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { viewModel.isCustomRelayEnabled },
                            set: { viewModel.saveCustomRelayToggle(enabled: $0) }
                        ))
                        .labelsHidden()
                        .toggleStyle(SwitchToggleStyle())
                    }
                    
                    if viewModel.isCustomRelayEnabled {
                        Divider()
                        
                        VStack(alignment: .leading, spacing: 10) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Адрес сервера (WebSocket URL)")
                                    .font(.caption.bold())
                                    .foregroundColor(.secondary)
                                TextField("wss://relay.example.com", text: $viewModel.customRelayUrl)
                                    .textFieldStyle(RoundedBorderTextFieldStyle())
                                    .font(.system(size: 12, design: .monospaced))
                                    .onSubmit {
                                        viewModel.saveCustomRelayFields()
                                    }
                            }
                            
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Токен авторизации (Secret Token)")
                                    .font(.caption.bold())
                                    .foregroundColor(.secondary)
                                SecureField("Секретный ключ сервера (опционально)", text: $viewModel.customRelayToken)
                                    .textFieldStyle(RoundedBorderTextFieldStyle())
                                    .font(.system(size: 12, design: .monospaced))
                                    .onSubmit {
                                        viewModel.saveCustomRelayFields()
                                    }
                            }
                            
                            HStack(spacing: 10) {
                                Button {
                                    viewModel.testAndSaveCustomRelay()
                                } label: {
                                    HStack(spacing: 6) {
                                        if viewModel.isTestingCustomRelay {
                                            ProgressView()
                                                .scaleEffect(0.7)
                                                .frame(width: 14, height: 14)
                                        } else {
                                            Image(systemName: "antenna.radiowaves.left.and.right")
                                        }
                                        Text("Проверить соединение")
                                    }
                                }
                                .disabled(viewModel.isTestingCustomRelay)
                                
                                Button("Сохранить") {
                                    viewModel.saveCustomRelayFields()
                                }
                                
                                Spacer()
                            }
                            .padding(.top, 2)
                            
                            if !viewModel.customRelayTestStatusText.isEmpty {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(viewModel.customRelayTestSuccess == true ? Color.green : (viewModel.customRelayTestSuccess == false ? Color.red : Color.secondary))
                                        .frame(width: 7, height: 7)
                                    Text(viewModel.customRelayTestStatusText)
                                        .font(.caption)
                                        .foregroundColor(viewModel.customRelayTestSuccess == true ? .green : (viewModel.customRelayTestSuccess == false ? .red : .secondary))
                                }
                                .padding(.top, 2)
                            }
                        }
                    }
                }
            }
            
            // Cloud Relay Card (TASK-028)
            SettingsCard(title: "Облачный ретранслятор (Cloud Relay)", icon: "cloud.fill", iconColor: .indigo) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Использовать Cloud Relay (Firebase)")
                                .font(.body)
                            Text("Резервная передача буфера обмена и служебных кадров, когда устройства находятся в разных сетях.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { viewModel.isCloudRelayEnabled },
                            set: { viewModel.saveCloudRelayToggle(enabled: $0) }
                        ))
                        .labelsHidden()
                        .toggleStyle(SwitchToggleStyle())
                    }
                    
                    if viewModel.isCloudRelayEnabled {
                        Divider()
                        
                        VStack(alignment: .leading, spacing: 10) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Идентификатор проекта (Project ID)")
                                    .font(.caption.bold())
                                    .foregroundColor(.secondary)
                                TextField("например, my-airpaste-project", text: $viewModel.cloudRelayProjectId)
                                    .textFieldStyle(RoundedBorderTextFieldStyle())
                                    .font(.system(size: 12, design: .monospaced))
                            }
                            
                            VStack(alignment: .leading, spacing: 4) {
                                Text("API-ключ Firebase (Web API Key)")
                                    .font(.caption.bold())
                                    .foregroundColor(.secondary)
                                SecureField("AIzaSy...", text: $viewModel.cloudRelayApiKey)
                                    .textFieldStyle(RoundedBorderTextFieldStyle())
                                    .font(.system(size: 12, design: .monospaced))
                            }
                            
                            HStack(spacing: 10) {
                                Button {
                                    viewModel.testAndSaveCloudRelay()
                                } label: {
                                    HStack(spacing: 6) {
                                        if viewModel.isTestingCloudRelay {
                                            ProgressView()
                                                .scaleEffect(0.7)
                                                .frame(width: 14, height: 14)
                                        } else {
                                            Image(systemName: "checkmark.circle")
                                        }
                                        Text("Протестировать")
                                    }
                                }
                                .disabled(viewModel.isTestingCloudRelay)
                                
                                Button {
                                    viewModel.showCloudRelayGuide = true
                                } label: {
                                    Label("Инструкция", systemImage: "questionmark.circle")
                                }
                                
                                Spacer()
                            }
                            .padding(.top, 2)
                            
                            if !viewModel.cloudRelayTestStatusText.isEmpty {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(viewModel.cloudRelayTestSuccess == true ? Color.green : (viewModel.cloudRelayTestSuccess == false ? Color.red : Color.secondary))
                                        .frame(width: 7, height: 7)
                                    Text(viewModel.cloudRelayTestStatusText)
                                        .font(.caption)
                                        .foregroundColor(viewModel.cloudRelayTestSuccess == true ? .green : (viewModel.cloudRelayTestSuccess == false ? .red : .secondary))
                                }
                                .padding(.top, 2)
                            }
                        }
                    }
                }
            }
            .sheet(isPresented: $viewModel.showCloudRelayGuide) {
                CloudRelayGuideSheet(isPresented: $viewModel.showCloudRelayGuide)
            }
            
            // Diagnostics & Logging Card (TASK-021)
            SettingsCard(title: "Диагностика и Логирование", icon: "doc.text.magnifyingglass", iconColor: .blue) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Режим подробной отладки (Debug Mode)")
                                .font(.body)
                            Text("Записывает детальную диагностику сокетов, заголовков и служебных пакетов.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: $viewModel.isDebugLogging)
                            .labelsHidden()
                            .toggleStyle(SwitchToggleStyle())
                    }
                    
                    Divider()
                    
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Лог-файл приложения")
                                .font(.subheadline.bold())
                            Text("Размер на диске: \(viewModel.logFileSizeDescription) (макс. 4 МБ с ротацией)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        
                        Spacer()
                        
                        Button {
                            viewModel.revealLogsInFinder()
                        } label: {
                            Label("Показать в Finder", systemImage: "arrow.up.forward.app")
                        }
                        .help("Открыть каталог ~/Library/Logs/AirPaste с выделением файла лога")
                        
                        Button(role: .destructive) {
                            viewModel.showClearLogsConfirm = true
                        } label: {
                            Label("Очистить", systemImage: "trash")
                        }
                        .confirmationDialog(
                            "Очистить журнал логов AirPaste?",
                            isPresented: $viewModel.showClearLogsConfirm,
                            titleVisibility: .visible
                        ) {
                            Button("Очистить логи", role: .destructive) {
                                viewModel.clearLogs()
                            }
                            Button("Отмена", role: .cancel) {}
                        } message: {
                            Text("Все текущие и архивные записи логов будут удалены.")
                        }
                    }
                }
            }
            .onAppear {
                viewModel.refreshLogStatus()
            }
            
            HStack {
                Button("Обновить сетевой статус") {
                    viewModel.refreshNetworkInfo()
                    viewModel.refreshLogStatus()
                }
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct NetworkRow: View {
    let label: String
    let value: String
    var canCopy: Bool = false
    @State private var isCopied = false
    
    var body: some View {
        HStack {
            Text(label)
                .font(.body)
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .font(.system(.body, design: .monospaced))
                .bold()
            
            if canCopy {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value, forType: .string)
                    isCopied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        isCopied = false
                    }
                } label: {
                    Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                        .foregroundColor(isCopied ? .green : .secondary)
                        .font(.caption)
                }
                .buttonStyle(PlainButtonStyle())
                .help("Скопировать в буфер")
            }
        }
    }
}

// MARK: - 5. About Section (Heuristic #10)

struct AboutSettingsSection: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("О программе AirPaste")
                .font(.title2.bold())
            
            SettingsCard(title: "AirPaste для macOS", icon: "paperplane.fill", iconColor: .blue) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 14) {
                        Image(nsImage: NSApplication.shared.applicationIconImage)
                            .resizable()
                            .frame(width: 48, height: 48)
                        
                        VStack(alignment: .leading, spacing: 2) {
                            Text("AirPaste macOS")
                                .font(.headline)
                            Text("Версия 1.1 (Liquid Glass Edition)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    
                    Divider()
                    
                    Text("Мгновенная сквозная синхронизация буфера обмена и файлов между Android и Mac по локальной сети с нулевой задержкой и защитой AES-256-GCM.")
                        .font(.callout)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            
            SettingsCard(title: "Безопасность и архитектура", icon: "lock.shield.fill", iconColor: .green) {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Сквозное шифрование AES-GCM-256", systemImage: "checkmark.shield.fill")
                        .foregroundColor(.primary)
                    Label("Прямая локальная передача (P2P без сторонних серверов)", systemImage: "arrow.triangle.swap")
                        .foregroundColor(.primary)
                    Label("Атомарная запись файлов (Staging Protection)", systemImage: "internaldrive.fill")
                        .foregroundColor(.primary)
                }
                .font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Reusable UI Card (Liquid Glass style)

struct SettingsCard<Content: View>: View {
    let title: String
    let icon: String
    let iconColor: Color
    let content: Content
    
    init(title: String, icon: String, iconColor: Color = .accentColor, @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.iconColor = iconColor
        self.content = content()
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .foregroundColor(iconColor)
                    .font(.headline)
                Text(title)
                    .font(.headline)
            }
            
            content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.55))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.25), Color.white.opacity(0.04)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        )
    }
}

// MARK: - Cloud Relay Guide Sheet (TASK-028)

struct CloudRelayGuideSheet: View {
    @Binding var isPresented: Bool
    @State private var copiedRules = false
    
    private let firestoreRules = """
rules_version = '2';
service cloud.firestore {
  match /databases/{database}/documents {
    function signedIn() {
      return request.auth != null;
    }
    function isRoomMember(roomId) {
      return signedIn()
        && exists(/databases/$(database)/documents/users/$(request.auth.uid)/rooms/$(roomId));
    }
    match /users/{uid}/rooms/{roomId} {
      allow read, delete: if signedIn()
        && request.auth.uid == uid
        && resource.data.ownerUid == uid;
      allow create, update: if signedIn()
        && request.auth.uid == uid
        && request.resource.data.ownerUid == uid
        && request.resource.data.roomId == roomId;
    }
    match /airpaste/{roomId} {
      allow read, write: if isRoomMember(roomId);
    }
  }
}
"""
    
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Label("Настройка собственного Cloud Relay (Firebase)", systemImage: "cloud.fill")
                    .font(.headline)
                Spacer()
                Button("Закрыть") {
                    isPresented = false
                }
                .keyboardShortcut(.cancelAction)
            }
            
            Divider()
            
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("AirPaste использует Google Cloud Firestore как резервный канал для текста и служебных кадров. Буфер обмена и управляющие данные шифруются на устройстве; медиафайлы через Firebase передаются только в сжатом резервном режиме.")
                        .font(.body)
                        .foregroundColor(.secondary)
                    
                    GuideStepView(number: "1", title: "Создайте проект в Firebase") {
                        Text("Перейдите на console.firebase.google.com и нажмите «Создать проект». Бесплатного тарифа Spark достаточно для неограниченного обмена буфером.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    
                    GuideStepView(number: "2", title: "Создайте базу данных Firestore") {
                        Text("В боковом меню выберите «Сборка» -> «Firestore Database» -> «Создать базу данных». Выберите удобный региональный сервер (например, europe-west).")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    
                    GuideStepView(number: "3", title: "Включите анонимную аутентификацию") {
                        Text("В разделе Authentication → Sign-in method включите провайдер Anonymous. Правила ниже требуют вход в Firebase Auth и не разрешают анонимный доступ без пользователя. App Check можно включить дополнительно после добавления App Check SDK в обе платформы; принудительное включение без SDK заблокирует клиентов.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }

                    GuideStepView(number: "4", title: "Настройте правила доступа (Rules)") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Во вкладке «Правила» (Rules) вставьте следующий блок и нажмите «Опубликовать». Он разрешает доступ только вошедшим пользователям, у которых есть собственный документ членства в комнате:")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            
                            Text(firestoreRules)
                                .font(.system(size: 11, design: .monospaced))
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(nsColor: .textBackgroundColor).opacity(0.6))
                                .cornerRadius(8)
                            
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(firestoreRules, forType: .string)
                                copiedRules = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                                    copiedRules = false
                                }
                            } label: {
                                Label(copiedRules ? "Правила скопированы в буфер" : "Скопировать правила в буфер", systemImage: copiedRules ? "checkmark" : "doc.on.doc")
                            }
                        }
                    }
                    
                    GuideStepView(number: "5", title: "Скопируйте Project ID и Web API Key") {
                        Text("Перейдите в Настройки проекта (иконка шестеренки рядом со «Сводка проекта» -> «Общие»). Скопируйте «Идентификатор проекта» и «Ключ веб-API», затем вставьте их в поля настроек AirPaste и нажмите «Протестировать и сохранить».")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }

                    GuideStepView(number: "6", title: "Ограничьте и ротируйте ключ") {
                        Text("API-ключ Firebase не является секретом, но его нужно ограничить по нужным API и приложениям. Если ключ уже публиковался, сначала выпустите новый ключ и обновите клиентов, затем отключите старый и только после этого очищайте историю Git по runbook `.memory_bank/runbooks/firebase-key-rotation-and-history-cleanup.md`.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }
            
            Divider()
            
            HStack {
                Spacer()
                Button("Понятно") {
                    isPresented = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560, height: 500)
    }
}

struct GuideStepView<Content: View>: View {
    let number: String
    let title: String
    let content: Content
    
    init(number: String, title: String, @ViewBuilder content: () -> Content) {
        self.number = number
        self.title = title
        self.content = content()
    }
    
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.15))
                    .frame(width: 24, height: 24)
                Text(number)
                    .font(.caption.bold())
                    .foregroundColor(.accentColor)
            }
            .padding(.top, 1)
            
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                content
            }
        }
    }
}
