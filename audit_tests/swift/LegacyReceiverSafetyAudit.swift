import Foundation

// MARK: - App stubs
//
// The dedicated audit compiles the real FileTransferManager.swift and
// FileTransferResumeTracker.swift. These stubs only satisfy unrelated app
// dependencies; the receiver safety pipeline itself is production code.

final class AppLogger {
    init(category: String) {}
    func info(_ message: String) {}
    func warning(_ message: String) {}
    func error(_ message: String) {}
}

final class BookmarkManager {
    static let shared = BookmarkManager()
    func restoreBookmark() -> URL? { nil }
}

enum NetworkService {
    enum PacketType {
        case file
        case text
    }
}

struct HistoryItem {
    init(text: String, fileURL: URL) {}
}

extension Notification.Name {
    static let didUpdateClipboardHistory = Notification.Name("didUpdateClipboardHistory")
}

// MARK: - Assertions

private struct AuditFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        throw AuditFailure(message: message)
    }
}

private func requireEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) throws {
    if actual != expected {
        throw AuditFailure(message: "\(message): expected \(expected), got \(actual)")
    }
}

private func tempDirectory(_ prefix: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private final class Report {
    var passed = 0
    var failed = 0

    func record(_ name: String, error: Error?) {
        if let error {
            failed += 1
            print("FAIL  \(name)\n      \(error)")
        } else {
            passed += 1
            print("PASS  \(name)")
        }
    }
}

// MARK: - Tests

private func verifyReceiverNameCase(
    rawName: String,
    expectedName: String,
    label: String,
    transferId: UUID,
    saveDirectory: URL
) throws {
    let prepared = try IncomingFileDestination.prepare(
        rawName: rawName,
        transferId: transferId,
        saveDirectory: saveDirectory
    )

    try requireEqual(prepared.filename, expectedName, "\(label): sanitized filename")
    try requireEqual(
        prepared.destinationURL.deletingLastPathComponent().standardizedFileURL,
        saveDirectory.standardizedFileURL,
        "\(label): destination must be directly inside saveDirectory"
    )
    try requireEqual(
        prepared.destinationURL.lastPathComponent,
        expectedName,
        "\(label): destination component"
    )
    try requireEqual(
        prepared.stagingURL.deletingLastPathComponent().standardizedFileURL,
        saveDirectory.standardizedFileURL,
        "\(label): staging must be directly inside saveDirectory"
    )
    try requireEqual(
        prepared.stagingURL.lastPathComponent,
        ".airpaste_staging_\(transferId.uuidString)",
        "\(label): staging name must be derived only from the transfer id"
    )

    let payload = Data("payload-\(label)".utf8)
    prepared.fileHandle.write(payload)
    try prepared.fileHandle.close()

    let committed = try IncomingFileDestination.commit(
        stagingURL: prepared.stagingURL,
        preferredName: prepared.filename,
        saveDirectory: saveDirectory
    )
    try requireEqual(committed.lastPathComponent, expectedName, "\(label): committed filename")
    try requireEqual(
        committed.deletingLastPathComponent().standardizedFileURL,
        saveDirectory.standardizedFileURL,
        "\(label): committed file must stay inside saveDirectory"
    )
    try requireEqual(try Data(contentsOf: committed), payload, "\(label): committed payload")
    try require(
        !FileManager.default.fileExists(atPath: prepared.stagingURL.path),
        "\(label): staging file must be consumed by commit"
    )

    let escaped = saveDirectory.deletingLastPathComponent().appendingPathComponent("evil.txt")
    try require(
        !FileManager.default.fileExists(atPath: escaped.path),
        "\(label): traversal must not create files outside saveDirectory"
    )
}

private func testReceiverFilenamePipeline() throws {
    let transferId = UUID(uuidString: "00112233-4455-6677-8899-aabbccddeeff")!
    let fallback = SafeFilename.fallback(for: transferId)

    let cases: [(input: String, expected: String, label: String)] = [
        ("../../evil.txt", "evil.txt", "relative traversal keeps basename"),
        ("..\\..\\evil.txt", "evil.txt", "backslash traversal keeps basename"),
        ("a/b/c.txt", "c.txt", "nested relative path keeps basename"),
        ("/", fallback, "root slash is rejected to stable fallback"),
        ("\\", fallback, "root backslash is rejected to stable fallback"),
        (".", fallback, "dot is rejected to stable fallback"),
        ("..", fallback, "dot-dot is rejected to stable fallback"),
        ("/etc/passwd", fallback, "absolute path is rejected to stable fallback"),
        ("C:\\Windows\\evil.txt", fallback, "Windows absolute path is rejected to stable fallback"),
        ("evil\u{0000}.txt", fallback, "NUL is rejected to stable fallback"),
        ("evil\u{0001}.txt", fallback, "ASCII control char is rejected to stable fallback"),
        ("evil\u{007F}.txt", fallback, "DEL is rejected to stable fallback"),
        ("CON", fallback, "CON device name is rejected"),
        ("NUL.txt", fallback, "device name with extension is rejected"),
        ("COM1", fallback, "COM1 device name is rejected"),
        ("LPT9", fallback, "LPT9 device name is rejected"),
        ("a\"b.m4a", "a\"b.m4a", "quoted name stays valid"),
        ("Кириллица — файл.m4a", "Кириллица — файл.m4a", "Cyrillic name stays valid"),
    ]

    for testCase in cases {
        let directory = try tempDirectory("legacy-receiver-name")
        do {
            try verifyReceiverNameCase(
                rawName: testCase.input,
                expectedName: testCase.expected,
                label: testCase.label,
                transferId: transferId,
                saveDirectory: directory
            )
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        try? FileManager.default.removeItem(at: directory)
    }
}

private func testCollisionSafeCommit() throws {
    let directory = try tempDirectory("legacy-receiver-collision")
    defer { try? FileManager.default.removeItem(at: directory) }

    let existing = directory.appendingPathComponent("same.txt")
    try Data("OLD-DATA".utf8).write(to: existing)

    let first = try IncomingFileDestination.prepare(
        rawName: "same.txt",
        transferId: UUID(),
        saveDirectory: directory
    )
    first.fileHandle.write(Data("NEW-DATA-1".utf8))
    try first.fileHandle.close()
    let firstURL = try IncomingFileDestination.commit(
        stagingURL: first.stagingURL,
        preferredName: first.filename,
        saveDirectory: directory
    )

    try requireEqual(firstURL.lastPathComponent, "same (1).txt", "first collision uses (1) suffix")
    try requireEqual(try String(contentsOf: existing, encoding: .utf8), "OLD-DATA", "existing file is not overwritten")
    try requireEqual(
        try String(contentsOf: firstURL, encoding: .utf8),
        "NEW-DATA-1",
        "first collision contains the new payload"
    )

    let second = try IncomingFileDestination.prepare(
        rawName: "same.txt",
        transferId: UUID(),
        saveDirectory: directory
    )
    second.fileHandle.write(Data("NEW-DATA-2".utf8))
    try second.fileHandle.close()
    let secondURL = try IncomingFileDestination.commit(
        stagingURL: second.stagingURL,
        preferredName: second.filename,
        saveDirectory: directory
    )

    try requireEqual(secondURL.lastPathComponent, "same (2).txt", "second collision uses (2) suffix")
    try requireEqual(try String(contentsOf: existing, encoding: .utf8), "OLD-DATA", "existing file stays untouched")
    try requireEqual(
        try String(contentsOf: firstURL, encoding: .utf8),
        "NEW-DATA-1",
        "first collision stays untouched"
    )
    try requireEqual(
        try String(contentsOf: secondURL, encoding: .utf8),
        "NEW-DATA-2",
        "second collision contains the new payload"
    )
}

private func testCommitRejectsContainmentEscape() throws {
    let directory = try tempDirectory("legacy-receiver-containment")
    defer { try? FileManager.default.removeItem(at: directory) }

    let staging = IncomingFileDestination.stagingURL(for: UUID(), in: directory)
    try Data("STAGED".utf8).write(to: staging)

    for unsafeName in ["../evil.txt", "..", ".", "/", "sub/file.txt", "\\evil.txt"] {
        var rejected = false
        do {
            _ = try IncomingFileDestination.commit(
                stagingURL: staging,
                preferredName: unsafeName,
                saveDirectory: directory
            )
        } catch {
            rejected = true
        }

        try require(rejected, "commit must reject unsafe destination component \(unsafeName.debugDescription)")
        try require(
            FileManager.default.fileExists(atPath: staging.path),
            "rejected destination \(unsafeName.debugDescription) must not consume staging"
        )
        try require(
            !FileManager.default.fileExists(
                atPath: directory.deletingLastPathComponent().appendingPathComponent("evil.txt").path
            ),
            "rejected destination \(unsafeName.debugDescription) must not escape saveDirectory"
        )
    }
}

private func testCappedNameCollisionStaysValid() throws {
    let directory = try tempDirectory("legacy-receiver-long-collision")
    defer { try? FileManager.default.removeItem(at: directory) }

    let longName = String(repeating: "a", count: 300) + ".m4a"

    let first = try IncomingFileDestination.prepare(
        rawName: longName,
        transferId: UUID(),
        saveDirectory: directory
    )
    try require(first.filename.utf8.count <= 255, "capped name must fit in 255 UTF-8 bytes")
    first.fileHandle.write(Data("LONG-1".utf8))
    try first.fileHandle.close()
    let firstURL = try IncomingFileDestination.commit(
        stagingURL: first.stagingURL,
        preferredName: first.filename,
        saveDirectory: directory
    )

    let second = try IncomingFileDestination.prepare(
        rawName: longName,
        transferId: UUID(),
        saveDirectory: directory
    )
    second.fileHandle.write(Data("LONG-2".utf8))
    try second.fileHandle.close()
    let secondURL = try IncomingFileDestination.commit(
        stagingURL: second.stagingURL,
        preferredName: second.filename,
        saveDirectory: directory
    )

    try require(secondURL.lastPathComponent != firstURL.lastPathComponent, "long-name collision must be unique")
    try require(secondURL.lastPathComponent.utf8.count <= 255, "collision name must fit in 255 UTF-8 bytes")
    try require(secondURL.lastPathComponent.contains(" (1)"), "collision name must keep the suffix")
    try requireEqual(
        URL(fileURLWithPath: secondURL.lastPathComponent).pathExtension,
        "m4a",
        "collision name must preserve the extension"
    )
    try requireEqual(try String(contentsOf: firstURL, encoding: .utf8), "LONG-1", "first long name is untouched")
    try requireEqual(try String(contentsOf: secondURL, encoding: .utf8), "LONG-2", "second long name keeps its payload")
}

private func testReceiversUseSharedSafePipeline() throws {
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    let legacy = try String(
        contentsOf: repoRoot.appendingPathComponent("macOS/AirPaste/FileTransferManager.swift"),
        encoding: .utf8
    )
    let webrtc = try String(
        contentsOf: repoRoot.appendingPathComponent("macOS/AirPaste/WebRTCManager.swift"),
        encoding: .utf8
    )

    try require(
        legacy.contains("IncomingFileDestination.prepare("),
        "legacy TCP receiver must use the shared SafeFilename preflight"
    )
    try require(
        legacy.contains("IncomingFileDestination.commit("),
        "legacy TCP receiver must use the shared collision-safe commit"
    )
    try require(
        webrtc.contains("IncomingFileDestination.prepare("),
        "WebRTC receiver must use the shared SafeFilename preflight"
    )
    try require(
        webrtc.contains("IncomingFileDestination.commit("),
        "WebRTC receiver must use the shared collision-safe commit"
    )
    try require(
        !legacy.contains("appendingPathComponent(filename)"),
        "legacy TCP receiver must not construct a path from the raw network name"
    )
    try require(
        !webrtc.contains("appendingPathComponent(name)"),
        "WebRTC receiver must not construct a path from the raw network name"
    )
    try require(
        !legacy.contains(".\\(filename).airpaste_staging_"),
        "legacy staging path must not embed the raw network name"
    )
}

@main
struct LegacyReceiverSafetyAudit {
    static func main() {
        let report = Report()

        func run(_ name: String, _ body: () throws -> Void) {
            do {
                try body()
                report.record(name, error: nil)
            } catch {
                report.record(name, error: error)
            }
        }

        run("Legacy/WebRTC safe filename pipeline") {
            try testReceiverFilenamePipeline()
        }
        run("Legacy/WebRTC collision-safe commit") {
            try testCollisionSafeCommit()
        }
        run("Legacy/WebRTC containment rejection") {
            try testCommitRejectsContainmentEscape()
        }
        run("Capped long-name collision stays valid") {
            try testCappedNameCollisionStaysValid()
        }
        run("Both receivers use the shared safe pipeline") {
            try testReceiversUseSharedSafePipeline()
        }

        print("\nLegacy/WebRTC receiver safety summary: \(report.passed) passed, \(report.failed) failed")
        if report.failed > 0 {
            exit(1)
        }
    }
}
