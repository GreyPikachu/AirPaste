import SwiftUI
import AppKit

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettingsView()
                .tabItem {
                    Label("settings_general".localized, systemImage: "gearshape")
                }
            
            HistorySettingsView()
                .tabItem {
                    Label("История", systemImage: "clock")
                }
            
            DevicesSettingsView()
                .tabItem {
                    Label("settings_devices".localized, systemImage: "macbook.and.iphone")
                }
        }
        .frame(width: 450, height: 380)
        .padding()
    }
}

struct GeneralSettingsView: View {
    @AppStorage("device_name") private var deviceName: String = Host.current().localizedName ?? "My Mac"
    @AppStorage("allow_history") private var allowHistory: Bool = true
    @AppStorage("save_directory") private var saveDirectory: String = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!.appendingPathComponent("AirPaste").path
    
    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            // Device Name Group
            VStack(alignment: .leading, spacing: 8) {
                Text("settings_mac_name".localized)
                    .font(.headline)
                
                TextField("", text: $deviceName)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .controlSize(.large)
                    .frame(maxWidth: .infinity)
                
                Text("settings_mac_name_desc".localized)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            
            Divider()
            
            // History Group
            VStack(alignment: .leading, spacing: 8) {
                Toggle(isOn: $allowHistory) {
                    Text("settings_allow_clipboard".localized)
                        .font(.headline)
                }
                .toggleStyle(SwitchToggleStyle())
                
                Text("settings_allow_clipboard_desc".localized)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            
            Divider()
            
            // Directory Group
            VStack(alignment: .leading, spacing: 8) {
                Text("settings_save_directory".localized)
                    .font(.headline)
                
                HStack {
                    Text(saveDirectory)
                        .truncationMode(.middle)
                        .lineLimit(1)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(NSColor.controlBackgroundColor))
                        .cornerRadius(6)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color(NSColor.separatorColor), lineWidth: 1)
                        )
                    
                    Button("Выбрать...") {
                        selectDirectory()
                    }
                }
                
                Text("settings_save_directory_desc".localized)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            
            Spacer()
        }
        .padding(20)
    }
    
    private func selectDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Выбрать"
        
        if panel.runModal() == .OK {
            if let url = panel.url {
                saveDirectory = url.path
                BookmarkManager.shared.saveBookmark(for: url)
            }
        }
    }
}

struct DevicesSettingsView: View {
    @StateObject private var deviceManager = DeviceManager.shared
    
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("settings_devices_desc".localized)
                .font(.caption)
                .foregroundColor(.secondary)
            
            List {
                ForEach($deviceManager.devices) { $device in
                    HStack {
                        Image(systemName: "candybarphone")
                            .foregroundColor(.accentColor)
                            .font(.title3)
                        
                        VStack(alignment: .leading) {
                            TextField("settings_device_alias".localized, text: $device.alias)
                                .textFieldStyle(PlainTextFieldStyle())
                                .font(.headline)
                                .onChange(of: device.alias) { newValue in
                                    deviceManager.updateAlias(id: device.id, newAlias: newValue)
                                }
                            Text(device.originalName)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        
                        Spacer()
                        
                        Button(action: {
                            deviceManager.removeDevice(id: device.id)
                        }) {
                            Image(systemName: "trash")
                                .foregroundColor(.red)
                        }
                        .buttonStyle(PlainButtonStyle())
                        .help("settings_remove_device".localized)
                    }
                    .padding(.vertical, 4)
                }
            }
            .listStyle(InsetListStyle())
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(8)
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.gray.opacity(0.2), lineWidth: 1)
            )
        }
        .padding(20)
    }
}

// MARK: - History Settings

struct HistorySettingsView: View {
    @StateObject private var historyManager = HistoryManager.shared
    @State private var limitInput: Int = HistoryManager.shared.limit
    @State private var showClearConfirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {

            // Лимит
            VStack(alignment: .leading, spacing: 8) {
                Text("Максимум записей в истории")
                    .font(.headline)

                HStack {
                    Stepper(value: $limitInput, in: 5...200, step: 5) {
                        Text("\(limitInput) записей")
                            .frame(minWidth: 80, alignment: .leading)
                    }
                    .onChange(of: limitInput) { newVal in
                        historyManager.limit = newVal
                    }
                }

                Text("История сохраняется между запусками приложения. При достижении лимита старые записи удаляются автоматически.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()
            


            // Статистика + очистка
            VStack(alignment: .leading, spacing: 8) {
                Text("Текущая история")
                    .font(.headline)

                HStack {
                    Text("Записей сохранено: \(historyManager.items.count)")
                        .foregroundColor(.secondary)

                    Spacer()

                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        Label("Очистить историю", systemImage: "trash")
                    }
                    .confirmationDialog(
                        "Очистить всю историю?",
                        isPresented: $showClearConfirm,
                        titleVisibility: .visible
                    ) {
                        Button("Очистить", role: .destructive) {
                            historyManager.clear()
                            // Обновляем меню в AppDelegate
                            if let delegate = NSApplication.shared.delegate as? AppDelegate {
                                delegate.setupMenu()
                            }
                        }
                        Button("Отмена", role: .cancel) {}
                    }
                }
            }

            Spacer()
        }
        .padding(20)
        .onAppear {
            limitInput = historyManager.limit
        }
    }
}
