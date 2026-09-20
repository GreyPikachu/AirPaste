import SwiftUI
import AppKit
import Combine

@MainActor
class SettingsViewModel: ObservableObject {
    // MARK: - Published State
    
    @Published var deviceName: String {
        didSet {
            let trimmed = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                UserDefaults.standard.set(trimmed, forKey: "device_name")
            }
        }
    }
    
    @Published var allowHistory: Bool {
        didSet {
            UserDefaults.standard.set(allowHistory, forKey: "allow_history")
        }
    }
    
    @Published var saveDirectory: String {
        didSet {
            UserDefaults.standard.set(saveDirectory, forKey: "save_directory")
        }
    }
    
    @Published var historyLimit: Int {
        didSet {
            HistoryManager.shared.limit = historyLimit
        }
    }
    
    @Published var isSaveDirectoryWritable: Bool = true
    @Published var saveDirectoryStatusMessage: String = ""
    
    // Status indicators
    @Published var localIP: String = "127.0.0.1"
    @Published var localPort: Int = 52525
    @Published var isServiceRunning: Bool = true
    @Published var pairedDevicesCount: Int = 0
    @Published var historyItemsCount: Int = 0
    
    // Logging and Diagnostics (TASK-021)
    @Published var isDebugLogging: Bool {
        didSet {
            FileLogger.shared.isDebugEnabled = isDebugLogging
        }
    }
    @Published var logFileSizeDescription: String = "0 КБ"
    
    // Cloud Relay (TASK-028)
    @Published var isCloudRelayEnabled: Bool
    @Published var cloudRelayProjectId: String
    @Published var cloudRelayApiKey: String
    @Published var isTestingCloudRelay: Bool = false
    @Published var cloudRelayTestStatusText: String = ""
    @Published var cloudRelayTestSuccess: Bool? = nil
    @Published var showCloudRelayGuide: Bool = false
    
    // Alert flags
    @Published var showResetConfirm: Bool = false
    @Published var showClearHistoryConfirm: Bool = false
    @Published var showClearLogsConfirm: Bool = false
    @Published var showFolderErrorAlert: Bool = false
    
    private var cancellables = Set<AnyCancellable>()
    
    // MARK: - Initialization
    
    init() {
        let defaultName = Host.current().localizedName ?? "My Mac"
        self.deviceName = UserDefaults.standard.string(forKey: "device_name") ?? defaultName
        self.allowHistory = UserDefaults.standard.object(forKey: "allow_history") as? Bool ?? true
        
        let defaultDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.appendingPathComponent("AirPaste").path ?? "/tmp"
        self.saveDirectory = UserDefaults.standard.string(forKey: "save_directory") ?? defaultDir
        self.historyLimit = HistoryManager.shared.limit
        self.isDebugLogging = FileLogger.shared.isDebugEnabled
        
        let relay = CloudRelayManager.shared
        self.isCloudRelayEnabled = relay.isEnabled
        self.cloudRelayProjectId = relay.projectId
        self.cloudRelayApiKey = relay.apiKey
        
        refreshNetworkInfo()
        validateDirectoryAccess()
        refreshLogStatus()
        
        // Observe HistoryManager and DeviceManager changes
        HistoryManager.shared.$items
            .receive(on: DispatchQueue.main)
            .sink { [weak self] items in
                self?.historyItemsCount = items.count
            }
            .store(in: &cancellables)
            
        DeviceManager.shared.$devices
            .receive(on: DispatchQueue.main)
            .sink { [weak self] devices in
                self?.pairedDevicesCount = devices.count
            }
            .store(in: &cancellables)
    }
    
    // MARK: - Actions (Heuristics 2, 3, 5, 7)
    
    func refreshNetworkInfo() {
        self.localIP = getLocalIPAddress() ?? "Не подключено"
        self.localPort = 52525
        self.isServiceRunning = true
    }
    
    func validateDirectoryAccess() {
        let path = saveDirectory
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: path, isDirectory: &isDir) {
            do {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
                isSaveDirectoryWritable = true
                saveDirectoryStatusMessage = "Директория создана и доступна"
            } catch {
                isSaveDirectoryWritable = false
                saveDirectoryStatusMessage = "Ошибка доступа: \(error.localizedDescription)"
            }
        } else {
            isSaveDirectoryWritable = FileManager.default.isWritableFile(atPath: path)
            saveDirectoryStatusMessage = isSaveDirectoryWritable ? "Директория доступна для записи" : "Только чтение: нет прав записи"
        }
    }
    
    func selectSaveDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Выбрать папку"
        panel.title = "Выбор папки сохранения AirPaste"
        
        if panel.runModal() == .OK, let url = panel.url {
            self.saveDirectory = url.path
            BookmarkManager.shared.saveBookmark(for: url)
            validateDirectoryAccess()
        }
    }
    
    func showInFinder() {
        let url = URL(fileURLWithPath: saveDirectory)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            showFolderErrorAlert = true
        }
    }
    
    func resetToDefaults() {
        let defaultName = Host.current().localizedName ?? "My Mac"
        let defaultDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.appendingPathComponent("AirPaste").path ?? "/tmp"
        
        self.deviceName = defaultName
        self.allowHistory = true
        self.saveDirectory = defaultDir
        self.historyLimit = 50
        
        UserDefaults.standard.set(defaultName, forKey: "device_name")
        UserDefaults.standard.set(true, forKey: "allow_history")
        UserDefaults.standard.set(defaultDir, forKey: "save_directory")
        HistoryManager.shared.limit = 50
        self.isDebugLogging = false
        
        validateDirectoryAccess()
        refreshLogStatus()
    }
    
    // MARK: - Diagnostics & Logging (TASK-021)
    
    func refreshLogStatus() {
        self.logFileSizeDescription = FileLogger.shared.getLogFileSizeDescription()
    }
    
    func revealLogsInFinder() {
        FileLogger.shared.revealInFinder()
    }
    
    func clearLogs() {
        FileLogger.shared.clearLogs { [weak self] in
            self?.refreshLogStatus()
        }
    }
    
    func clearHistory() {
        HistoryManager.shared.clear()
        if let delegate = NSApplication.shared.delegate as? AppDelegate {
            delegate.setupMenu()
        }
    }
    
    func removeDevice(id: UUID) {
        DeviceManager.shared.removeDevice(id: id)
    }
    
    func updateDeviceAlias(id: UUID, newAlias: String) {
        DeviceManager.shared.updateAlias(id: id, newAlias: newAlias)
    }
    
    // MARK: - Cloud Relay (TASK-028)
    
    func saveCloudRelayToggle(enabled: Bool) {
        self.isCloudRelayEnabled = enabled
        CloudRelayManager.shared.save(
            projectId: self.cloudRelayProjectId,
            apiKey: self.cloudRelayApiKey,
            isEnabled: enabled
        )
    }
    
    func testAndSaveCloudRelay() {
        guard !isTestingCloudRelay else { return }
        
        isTestingCloudRelay = true
        cloudRelayTestStatusText = "Выполняется проверка соединения..."
        cloudRelayTestSuccess = nil
        
        Task {
            let result = await CloudRelayManager.shared.testConnection(
                projectId: self.cloudRelayProjectId,
                apiKey: self.cloudRelayApiKey
            )
            
            await MainActor.run {
                self.isTestingCloudRelay = false
                self.cloudRelayTestSuccess = result.success
                self.cloudRelayTestStatusText = result.message
                
                if result.success {
                    // Сохраняем проверенные настройки
                    CloudRelayManager.shared.save(
                        projectId: self.cloudRelayProjectId,
                        apiKey: self.cloudRelayApiKey,
                        isEnabled: self.isCloudRelayEnabled
                    )
                }
            }
        }
    }
}
