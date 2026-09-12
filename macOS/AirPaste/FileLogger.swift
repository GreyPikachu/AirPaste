import Foundation
import AppKit
import os

public enum LogLevel: Int, Comparable, Sendable {
    case verbose = 0
    case debug   = 1
    case info    = 2
    case warn    = 3
    case error   = 4

    public static func < (lhs: LogLevel, rhs: LogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var displayTag: String {
        switch self {
        case .verbose: return "VERBOSE"
        case .debug:   return "DEBUG"
        case .info:    return "INFO"
        case .warn:    return "WARN"
        case .error:   return "ERROR"
        }
    }
}

/// Высокопроизводительный потокобезопасный файл-логгер для AirPaste
/// Пишет логи в ~/Library/Logs/AirPaste/airpaste.log с атомарной ротацией (2 МБ)
public final class FileLogger: @unchecked Sendable {
    public static let shared = FileLogger()

    private let maxFileSize: UInt64 = 2 * 1024 * 1024 // 2 MB
    private let queue = DispatchQueue(label: "com.gp.AirPaste.fileLogger", qos: .utility)
    private var fileHandle: FileHandle?
    private var currentFileSize: UInt64 = 0
    private var isDiskFullCooldown = false

    // Атомарный In-Memory кэш Debug-режима (защита от CFPreferences lock contention)
    private let userDefaultsKey = "debug_logging_enabled"
    private var isDebugLoggingCached: Bool

    public var isDebugEnabled: Bool {
        get {
            let current = UserDefaults.standard.bool(forKey: userDefaultsKey)
            if current != isDebugLoggingCached {
                isDebugLoggingCached = current
            }
            return isDebugLoggingCached
        }
        set {
            isDebugLoggingCached = newValue
            UserDefaults.standard.set(newValue, forKey: userDefaultsKey)
        }
    }

    public let logFileURL: URL
    public let backupLogURL: URL

    private let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        df.locale = Locale(identifier: "en_US_POSIX")
        return df
    }()

    private init() {
        self.isDebugLoggingCached = UserDefaults.standard.bool(forKey: userDefaultsKey)

        let logsDir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Logs/AirPaste", isDirectory: true)

        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)

        self.logFileURL = logsDir.appendingPathComponent("airpaste.log")
        self.backupLogURL = logsDir.appendingPathComponent("airpaste.log.old")

        queue.async { [weak self] in
            self?.openLogFile()
        }
    }

    private func openLogFile() {
        if !FileManager.default.fileExists(atPath: logFileURL.path) {
            FileManager.default.createFile(atPath: logFileURL.path, contents: nil)
        }
        fileHandle = try? FileHandle(forWritingTo: logFileURL)
        currentFileSize = (try? fileHandle?.seekToEnd()) ?? 0
    }

    public func write(level: LogLevel, category: String, message: String) {
        // Ранняя фильтрация в вызывающем потоке без выделения очередей
        if level < (isDebugLoggingCached ? .debug : .info) { return }

        let now = Date()
        queue.async { [weak self] in
            guard let self = self, !self.isDiskFullCooldown else { return }

            let timestamp = self.dateFormatter.string(from: now)
            let line = "[\(timestamp)] [\(level.displayTag)] [\(category)] \(message)\n"
            guard let data = line.data(using: .utf8) else { return }

            // Ротация при превышении порога 2 МБ
            if self.currentFileSize + UInt64(data.count) >= self.maxFileSize {
                self.rotate()
            }

            do {
                if self.fileHandle == nil { self.openLogFile() }
                try self.fileHandle?.write(contentsOf: data)
                self.currentFileSize += UInt64(data.count)

                // Crash-Safety: немедленный сброс буферов на диск для ошибок уровня error
                if level == .error {
                    try? self.fileHandle?.synchronize()
                }
            } catch {
                let nsError = error as NSError
                // Защита от переполнения накопителя (ENOSPC = 28)
                if nsError.domain == NSPOSIXErrorDomain && nsError.code == 28 {
                    self.handleDiskFull()
                }
            }
        }
    }

    private func rotate() {
        try? fileHandle?.synchronize()
        try? fileHandle?.close()
        fileHandle = nil

        try? FileManager.default.removeItem(at: backupLogURL)
        try? FileManager.default.moveItem(at: logFileURL, to: backupLogURL)

        openLogFile()
    }

    private func handleDiskFull() {
        isDiskFullCooldown = true
        // Освобождаем место удалением старого архива
        try? FileManager.default.removeItem(at: backupLogURL)
        // Cooldown 60 секунд перед следующей попыткой записи
        queue.asyncAfter(deadline: .now() + 60.0) { [weak self] in
            self?.isDiskFullCooldown = false
            self?.openLogFile()
        }
    }

    public func clearLogs(completion: (@Sendable () -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self = self else { return }
            try? self.fileHandle?.close()
            self.fileHandle = nil
            try? FileManager.default.removeItem(at: self.logFileURL)
            try? FileManager.default.removeItem(at: self.backupLogURL)
            self.currentFileSize = 0
            self.openLogFile()
            if let completion = completion {
                DispatchQueue.main.async {
                    completion()
                }
            }
        }
    }

    public func getLogFileSizeDescription() -> String {
        var totalBytes: UInt64 = 0
        if let attrs = try? FileManager.default.attributesOfItem(atPath: logFileURL.path),
           let size = attrs[.size] as? UInt64 {
            totalBytes += size
        }
        if let oldAttrs = try? FileManager.default.attributesOfItem(atPath: backupLogURL.path),
           let oldSize = oldAttrs[.size] as? UInt64 {
            totalBytes += oldSize
        }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(totalBytes))
    }

    @MainActor
    public func revealInFinder() {
        let dir = logFileURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: logFileURL.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: logFileURL.path, contents: nil)
        }
        NSWorkspace.shared.activateFileViewerSelecting([logFileURL])
    }
}
