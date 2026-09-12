import Foundation
import CryptoKit
import os

/// Утилита для безопасной санитизации конфиденциальных данных перед логированием
public enum LogPrivacySanitizer {
    public static func sanitize(clipboardText text: String) -> String {
        let count = text.count
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        let preview = clean.prefix(6)
        let hash = Insecure.MD5.hash(data: text.data(using: .utf8) ?? Data())
        let shortHash = hash.map { String(format: "%02hhx", $0) }.joined().prefix(6)
        return "length=\(count) chars, preview='\(preview)...', hash=\(shortHash)"
    }

    public static func maskKey(_ key: String) -> String {
        guard key.count > 8 else { return "[REDACTED KEY]" }
        let prefix = key.prefix(4)
        let suffix = key.suffix(4)
        return "\(prefix)...\(suffix) [REDACTED KEY]"
    }
}

/// Фасад логирования с Dual Sink (`os.Logger` + `FileLogger`) и In-Memory ранней фильтрацией
public struct AppLogger: Sendable {
    public let category: String
    private let osLogger: Logger

    public init(category: String) {
        self.category = category
        self.osLogger = Logger(subsystem: "com.gp.AirPaste", category: category)
    }

    @inline(__always)
    public func debug(_ message: @autoclosure () -> String) {
        guard FileLogger.shared.isDebugEnabled else { return }
        let text = message()
        osLogger.debug("\(text, privacy: .public)")
        FileLogger.shared.write(level: .debug, category: category, message: text)
    }

    @inline(__always)
    public func info(_ message: @autoclosure () -> String) {
        let text = message()
        osLogger.info("\(text, privacy: .public)")
        FileLogger.shared.write(level: .info, category: category, message: text)
    }

    @inline(__always)
    public func warning(_ message: @autoclosure () -> String) {
        let text = message()
        osLogger.warning("\(text, privacy: .public)")
        FileLogger.shared.write(level: .warn, category: category, message: text)
    }

    @inline(__always)
    public func error(_ message: @autoclosure () -> String) {
        let text = message()
        osLogger.error("\(text, privacy: .public)")
        FileLogger.shared.write(level: .error, category: category, message: text)
    }
}
