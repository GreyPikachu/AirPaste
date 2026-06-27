import Foundation
import os

class BookmarkManager {
    static let shared = BookmarkManager()
    private let logger = Logger(subsystem: "com.gp.AirPaste", category: "BookmarkManager")
    private let bookmarkKey = "save_directory_bookmark"
    
    private var accessedURL: URL?
    private var hasRestored = false
    
    func saveBookmark(for url: URL) {
        do {
            let data = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(data, forKey: bookmarkKey)
            logger.info("Saved security-scoped bookmark for \(url.path)")
            
            accessedURL?.stopAccessingSecurityScopedResource()
            
            if url.startAccessingSecurityScopedResource() {
                accessedURL = url
            }
            hasRestored = true
        } catch {
            logger.error("Failed to save bookmark: \(error.localizedDescription)")
        }
    }
    
    func restoreBookmark() -> URL? {
        if hasRestored { return accessedURL }
        hasRestored = true
        
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey) else { return nil }
        
        var isStale = false
        do {
            let url = try URL(resolvingBookmarkData: data, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale)
            
            if isStale {
                saveBookmark(for: url)
            }
            
            if url.startAccessingSecurityScopedResource() {
                accessedURL = url
                return url
            } else {
                logger.error("Failed to start accessing security scoped resource")
                return url
            }
        } catch {
            logger.error("Failed to resolve bookmark: \(error.localizedDescription)")
            return nil
        }
    }
    
    deinit {
        accessedURL?.stopAccessingSecurityScopedResource()
    }
}
