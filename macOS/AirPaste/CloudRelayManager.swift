import Foundation
import Combine

/// Firestore size accounting for the Base64-encoded relay field.
///
/// Firestore limits a document to 1 MiB. The relay stores the payload in a
/// Base64 string, so the raw byte limit must be calculated after the ~4/3
/// expansion, with room reserved for the field envelope.
enum FirestorePayloadLimits {
    static let documentLimitBytes = 1_048_576
    static let envelopeReserveBytes = 1_024
    static let maxBase64FieldBytes = documentLimitBytes - envelopeReserveBytes
    static let maxRawPayloadBytes = (maxBase64FieldBytes / 4) * 3

    /// `ceil(raw * 4 / 3)` without floating-point rounding.
    static func base64ExpandedLength(forRawBytes rawBytes: Int) -> Int {
        guard rawBytes > 0 else { return 0 }
        let expanded = (Int64(rawBytes) * 4 + 2) / 3
        return expanded > Int64(Int.max) ? Int.max : Int(expanded)
    }

    /// Actual Base64 output length, including the `=` padding characters.
    static func paddedBase64Length(forRawBytes rawBytes: Int) -> Int {
        guard rawBytes > 0 else { return 0 }
        let padded = ((Int64(rawBytes) + 2) / 3) * 4
        return padded > Int64(Int.max) ? Int.max : Int(padded)
    }

    static func acceptsRawPayload(_ rawBytes: Int) -> Bool {
        guard rawBytes >= 0, rawBytes <= maxRawPayloadBytes else { return false }
        let expanded = max(
            base64ExpandedLength(forRawBytes: rawBytes),
            paddedBase64Length(forRawBytes: rawBytes)
        )
        return expanded <= maxBase64FieldBytes
    }
}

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
        // Local credential seeding is a developer convenience only. Release
        // builds never read secrets from disk implicitly; configure Cloud Relay
        // explicitly in Settings instead.
        #if DEBUG
        var possiblePaths: [String] = []
        if let override = ProcessInfo.processInfo.environment["AIRPASTE_LOCAL_SECRETS_PATH"],
           !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            possiblePaths.append(override)
        }
        if let bundled = Bundle.main.url(forResource: "local_secrets", withExtension: "json") {
            possiblePaths.append(bundled.path)
        }
        possiblePaths.append(
            Bundle.main.bundleURL.deletingLastPathComponent()
                .appendingPathComponent("local_secrets.json").path
        )
        possiblePaths.append(FileManager.default.currentDirectoryPath + "/local_secrets.json")
        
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
        #endif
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

        let authResult = await signInAnonymously(apiKey: trimmedKey)
        let auth: AnonymousFirebaseAuth
        switch authResult {
        case .success(let session):
            auth = session
        case .failure(let message):
            return (false, message)
        }

        return await probeMembership(
            projectId: trimmedProj,
            apiKey: trimmedKey,
            uid: auth.uid,
            idToken: auth.idToken
        )
    }

    // MARK: - Secure connection probe

    private struct AnonymousFirebaseAuth {
        let uid: String
        let idToken: String
    }

    private enum AnonymousAuthResult {
        case success(AnonymousFirebaseAuth)
        case failure(String)
    }

    private func signInAnonymously(apiKey: String) async -> AnonymousAuthResult {
        guard let url = URL(string: "https://identitytoolkit.googleapis.com/v1/accounts:signUp?key=\(apiKey)") else {
            return .failure("Некорректный API-ключ Firebase")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10.0
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["returnSecureToken": true])

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                return .failure("Не удалось получить ответ от Firebase Authentication")
            }

            if httpResponse.statusCode == 200,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let uid = json["localId"] as? String,
               let idToken = json["idToken"] as? String {
                return .success(AnonymousFirebaseAuth(uid: uid, idToken: idToken))
            }

            switch httpResponse.statusCode {
            case 400:
                return .failure("Анонимный вход выключен. Включите Authentication → Sign-in method → Anonymous в Firebase Console.")
            case 401, 403:
                return .failure("Ключ API не разрешает Firebase Authentication (HTTP \(httpResponse.statusCode)).")
            default:
                let detail = firebaseErrorMessage(from: data)
                return .failure("Ошибка Firebase Authentication: HTTP \(httpResponse.statusCode)\(detail.isEmpty ? "" : " — \(detail)")")
            }
        } catch {
            return .failure("Сетевая ошибка Firebase Authentication: \(error.localizedDescription)")
        }
    }

    private func probeMembership(
        projectId: String,
        apiKey: String,
        uid: String,
        idToken: String
    ) async -> (success: Bool, message: String) {
        let roomId = "__airpaste_connection_probe"
        guard let url = URL(string: "https://firestore.googleapis.com/v1/projects/\(projectId)/databases/(default)/documents/users/\(uid)/rooms/\(roomId)?key=\(apiKey)") else {
            return (false, "Некорректный формат URL проекта")
        }

        let body: [String: Any] = [
            "fields": [
                "roomId": ["stringValue": roomId],
                "ownerUid": ["stringValue": uid],
                "updatedAt": ["integerValue": String(Int64(Date().timeIntervalSince1970 * 1000))]
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "PATCH"
        request.timeoutInterval = 10.0
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(idToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                return (false, "Не удалось получить ответ от Firestore")
            }

            guard (200...299).contains(httpResponse.statusCode) else {
                switch httpResponse.statusCode {
                case 401, 403:
                    return (false, "Firestore отклонил доступ (HTTP \(httpResponse.statusCode)). Опубликуйте безопасные правила и включите анонимный вход.")
                case 404:
                    return (false, "База Firestore не найдена (HTTP 404). Создайте базу и опубликуйте безопасные правила.")
                default:
                    let detail = firebaseErrorMessage(from: data)
                    return (false, "Ошибка Firestore: HTTP \(httpResponse.statusCode)\(detail.isEmpty ? "" : " — \(detail)")")
                }
            }

            // Best-effort cleanup of the probe membership document.
            var cleanupRequest = URLRequest(url: url)
            cleanupRequest.httpMethod = "DELETE"
            cleanupRequest.timeoutInterval = 5.0
            cleanupRequest.setValue("Bearer \(idToken)", forHTTPHeaderField: "Authorization")
            _ = try? await URLSession.shared.data(for: cleanupRequest)

            return (true, "Подключение успешно: Firebase Auth и Firestore доступны.")
        } catch {
            return (false, "Сетевая ошибка Firestore: \(error.localizedDescription)")
        }
    }

    private func firebaseErrorMessage(from data: Data) -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = json["error"] as? [String: Any],
              let message = error["message"] as? String else {
            return ""
        }
        return message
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
