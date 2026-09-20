import Foundation
import Combine

class CloudRelayManager: ObservableObject {
    static let shared = CloudRelayManager()
    
    private let enabledKey = "cloud_relay_enabled"
    private let projectIdKey = "cloud_relay_project_id"
    private let apiKeyKey = "cloud_relay_api_key"
    
    @Published var isEnabled: Bool = false
    @Published var projectId: String = ""
    @Published var apiKey: String = ""
    
    private init() {
        loadConfig()
    }
    
    func loadConfig() {
        let savedEnabled = UserDefaults.standard.bool(forKey: enabledKey)
        let savedProjectId = UserDefaults.standard.string(forKey: projectIdKey) ?? ""
        let savedApiKey = UserDefaults.standard.string(forKey: apiKeyKey) ?? ""
        
        if !savedProjectId.isEmpty && !savedApiKey.isEmpty {
            self.isEnabled = savedEnabled
            self.projectId = savedProjectId
            self.apiKey = savedApiKey
            return
        }
        
        // Попытка локального сида из local_secrets.json (только локально для разработчика)
        seedFromLocalSecretsIfAvailable()
    }
    
    private func seedFromLocalSecretsIfAvailable() {
        let possiblePaths = [
            Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("local_secrets.json").path,
            "/Users/test/LittleProjects/AirPaste/local_secrets.json",
            FileManager.default.currentDirectoryPath + "/local_secrets.json"
        ]
        
        for path in possiblePaths {
            if FileManager.default.fileExists(atPath: path),
               let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let pId = json["cloud_relay_project_id"] as? String ?? ""
                let aKey = json["cloud_relay_api_key"] as? String ?? ""
                let enabled = json["cloud_relay_enabled"] as? Bool ?? true
                
                if !pId.isEmpty && !aKey.isEmpty {
                    self.projectId = pId
                    self.apiKey = aKey
                    self.isEnabled = enabled
                    
                    UserDefaults.standard.set(enabled, forKey: enabledKey)
                    UserDefaults.standard.set(pId, forKey: projectIdKey)
                    UserDefaults.standard.set(aKey, forKey: apiKeyKey)
                    return
                }
            }
        }
    }
    
    func testConnection(projectId: String, apiKey: String) async -> (success: Bool, message: String) {
        let trimmedProj = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        
        if trimmedProj.isEmpty {
            return (false, "Укажите идентификатор проекта (Project ID)")
        }
        if trimmedKey.isEmpty {
            return (false, "Укажите API-ключ Firebase")
        }
        
        guard let url = URL(string: "https://firestore.googleapis.com/v1/projects/\(trimmedProj)/databases/(default)/documents/airpaste?pageSize=1&key=\(trimmedKey)") else {
            return (false, "Некорректный формат URL проекта")
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10.0
        
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                return (false, "Не удалось получить ответ от сервера")
            }
            
            if httpResponse.statusCode == 200 {
                return (true, "Подключение успешно! База доступна.")
            } else if httpResponse.statusCode == 403 {
                return (false, "Ошибка 403: Доступ запрещен. Проверьте API-ключ и правила Firestore Rules.")
            } else if httpResponse.statusCode == 404 {
                return (false, "Ошибка 404: Проект или база данных Firestore не найдены.")
            } else {
                return (false, "Сервер вернул код ошибки: \(httpResponse.statusCode)")
            }
        } catch {
            return (false, "Сетевая ошибка: \(error.localizedDescription)")
        }
    }
    
    func save(projectId: String, apiKey: String, isEnabled: Bool) {
        let trimmedProj = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        
        self.projectId = trimmedProj
        self.apiKey = trimmedKey
        self.isEnabled = isEnabled
        
        UserDefaults.standard.set(isEnabled, forKey: enabledKey)
        UserDefaults.standard.set(trimmedProj, forKey: projectIdKey)
        UserDefaults.standard.set(trimmedKey, forKey: apiKeyKey)
        
        NotificationCenter.default.post(name: Notification.Name("CloudRelayConfigChanged"), object: nil)
    }
}
