import Foundation
import Combine

struct PairedDevice: Codable, Identifiable, Hashable {
    var id = UUID()
    var originalName: String
    var alias: String
}

class DeviceManager: ObservableObject {
    static let shared = DeviceManager()
    
    @Published var devices: [PairedDevice] = [] {
        didSet {
            save()
        }
    }
    
    private let key = "AirPastePairedDevices"
    
    private init() {
        load()
    }
    
    func addDevice(name: String) {
        if !devices.contains(where: { $0.originalName == name }) {
            DispatchQueue.main.async {
                self.devices.append(PairedDevice(originalName: name, alias: name))
            }
        }
    }
    
    func updateAlias(id: UUID, newAlias: String) {
        DispatchQueue.main.async {
            if let index = self.devices.firstIndex(where: { $0.id == id }) {
                self.devices[index].alias = newAlias.isEmpty ? self.devices[index].originalName : newAlias
            }
        }
    }
    
    func removeDevice(id: UUID) {
        DispatchQueue.main.async {
            self.devices.removeAll(where: { $0.id == id })
        }
    }
    
    func getAlias(for name: String) -> String {
        return devices.first(where: { $0.originalName == name })?.alias ?? name
    }
    
    private func load() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([PairedDevice].self, from: data) {
            devices = decoded
        }
    }
    
    private func save() {
        if let encoded = try? JSONEncoder().encode(devices) {
            UserDefaults.standard.set(encoded, forKey: key)
        }
    }
}
