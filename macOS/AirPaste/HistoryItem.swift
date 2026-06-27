import Foundation

struct HistoryItem: Codable, Equatable, Hashable, Identifiable {
    let id: UUID
    let text: String
    let fileURLString: String?   // хранится как String, т.к. URL не всегда Codable-совместим с UserDefaults
    let timestamp: Date
    let isImage: Bool?
    let cachedImagePath: String?

    var fileURL: URL? {
        guard let s = fileURLString else { return nil }
        return URL(string: s)
    }

    init(text: String, fileURL: URL? = nil, timestamp: Date = Date(), isImage: Bool? = false, cachedImagePath: String? = nil) {
        self.id = UUID()
        self.text = text
        self.fileURLString = fileURL?.absoluteString
        self.timestamp = timestamp
        self.isImage = isImage
        self.cachedImagePath = cachedImagePath
    }
    
    var typeIsImage: Bool { return isImage ?? false }

    static func == (lhs: HistoryItem, rhs: HistoryItem) -> Bool {
        lhs.id == rhs.id
    }
}
