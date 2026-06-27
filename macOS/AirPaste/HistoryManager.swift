import Foundation
import Combine

class HistoryManager: ObservableObject {
    static let shared = HistoryManager()

    private let storageKey = "airpaste_history_v1"
    private let limitKey   = "history_limit"

    @Published private(set) var items: [HistoryItem] = []

    var limit: Int {
        get { UserDefaults.standard.integer(forKey: limitKey).nonZero ?? 50 }
        set {
            UserDefaults.standard.set(newValue, forKey: limitKey)
            // Обрезаем если новый лимит меньше
            if items.count > newValue {
                items = Array(items.prefix(newValue))
                persist()
            }
        }
    }

    private init() {
        load()
    }

    // MARK: - Public API

    func add(_ item: HistoryItem) {
        // Не дублируем подряд одинаковый текст
        if items.first?.text == item.text { return }
        items.insert(item, at: 0)
        if items.count > limit {
            items.removeLast()
        }
        persist()
    }

    func clear() {
        items.removeAll()
        persist()
    }
    
    func remove(_ item: HistoryItem) {
        items.removeAll { $0.id == item.id }
        persist()
    }
    
    func cleanupMissingFiles() {
        let initialCount = items.count
        items.removeAll { item in
            if item.typeIsImage {
                if let cachedPath = item.cachedImagePath, !FileManager.default.fileExists(atPath: cachedPath) {
                    return true
                }
                if let url = item.fileURL, url.isFileURL, !FileManager.default.fileExists(atPath: url.path) {
                    return true
                }
            }
            // For files (non-images) that also have a fileURL
            if !item.typeIsImage, let url = item.fileURL, url.isFileURL, !FileManager.default.fileExists(atPath: url.path) {
                return true
            }
            return false
        }
        if items.count != initialCount {
            persist()
        }
    }

    // MARK: - Persistence

    private func persist() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    private func load() {
        guard
            let data = UserDefaults.standard.data(forKey: storageKey),
            let decoded = try? JSONDecoder().decode([HistoryItem].self, from: data)
        else { return }
        items = decoded
    }
}

private extension Int {
    var nonZero: Int? { self == 0 ? nil : self }
}
