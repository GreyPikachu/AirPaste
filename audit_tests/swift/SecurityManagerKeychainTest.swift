import CryptoKit
import Foundation
import Security

struct AppLogger {
    let category: String

    init(category: String) {
        self.category = category
    }

    func debug(_ message: @autoclosure () -> String) {}
    func info(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
    func error(_ message: @autoclosure () -> String) {}
}

private struct AuditFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

private struct KeychainContext {
    static let legacyUserDefaultsKey = "AirPasteSharedKey"

    let service: String
    let account: String
    let suiteName: String
    let userDefaults: UserDefaults

    init() throws {
        let id = UUID().uuidString
        service = "com.gp.AirPaste.tests.\(id)"
        account = "AirPasteSharedKey"
        suiteName = "com.gp.AirPaste.tests.\(id)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw AuditFailure(message: "Could not create isolated UserDefaults suite")
        }
        userDefaults = defaults
        deleteKeychainItem()
        defaults.removePersistentDomain(forName: suiteName)
    }

    func cleanup() {
        deleteKeychainItem()
        userDefaults.removePersistentDomain(forName: suiteName)
    }

    func deleteKeychainItem() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    func readKeychainData() throws -> Data {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else {
            throw AuditFailure(message: "Keychain read failed with status \(status)")
        }
        guard let data = result as? Data else {
            throw AuditFailure(message: "Keychain returned a non-Data value")
        }
        return data
    }

    func requireKeychainMissing() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        guard status == errSecItemNotFound else {
            throw AuditFailure(message: "Expected missing Keychain item, got status \(status)")
        }
    }

    func makeManager() -> SecurityManager {
        SecurityManager(
            keychainService: service,
            keychainAccount: account,
            userDefaults: userDefaults
        )
    }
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

private func requireKey(_ key: SymmetricKey?, equals expected: Data) throws {
    guard let key else {
        throw AuditFailure(message: "Expected a shared key, got nil")
    }
    let actual = key.withUnsafeBytes { Data($0) }
    try requireEqual(actual, expected, "Shared key bytes")
}

private func records(_ name: String, _ body: () throws -> Void) -> Bool {
    do {
        try body()
        print("PASS  \(name)")
        return true
    } catch {
        print("FAIL  \(name)\n      \(error)")
        return false
    }
}

private func testLegacyMigrationAndRelaunch() throws {
    let context = try KeychainContext()
    defer { context.cleanup() }

    let expected = Data((0..<32).map(UInt8.init))
    context.userDefaults.set(
        expected.base64EncodedString(),
        forKey: KeychainContext.legacyUserDefaultsKey
    )

    let manager = context.makeManager()
    try requireKey(manager.currentKey, equals: expected)
    try require(
        context.userDefaults.string(forKey: KeychainContext.legacyUserDefaultsKey) == nil,
        "Legacy UserDefaults key must be deleted after migration"
    )
    try requireEqual(try context.readKeychainData(), expected, "Migrated Keychain data")

    let relaunched = context.makeManager()
    try requireKey(relaunched.currentKey, equals: expected)
}

private func testSetupRoundTripAndClear() throws {
    let context = try KeychainContext()
    defer { context.cleanup() }

    let expected = Data((32..<64).map(UInt8.init))
    let manager = context.makeManager()
    manager.setupSharedKey(fromBase64: expected.base64EncodedString())

    try requireKey(manager.currentKey, equals: expected)
    try require(
        context.userDefaults.string(forKey: KeychainContext.legacyUserDefaultsKey) == nil,
        "setupSharedKey must not write the key to UserDefaults"
    )
    try requireEqual(try context.readKeychainData(), expected, "Stored Keychain data")

    let relaunched = context.makeManager()
    try requireKey(relaunched.currentKey, equals: expected)

    relaunched.clearKey()
    try require(relaunched.currentKey == nil, "clearKey must clear the in-memory key")
    try context.requireKeychainMissing()

    let afterClear = context.makeManager()
    try require(afterClear.currentKey == nil, "Cleared Keychain key must not survive relaunch")
}

private func testInvalidLegacyKeyIsDiscarded() throws {
    let context = try KeychainContext()
    defer { context.cleanup() }

    context.userDefaults.set("not-a-32-byte-base64-key", forKey: KeychainContext.legacyUserDefaultsKey)
    let manager = context.makeManager()

    try require(manager.currentKey == nil, "Invalid legacy key must not be loaded")
    try require(
        context.userDefaults.string(forKey: KeychainContext.legacyUserDefaultsKey) == nil,
        "Invalid legacy key must be removed from UserDefaults"
    )
    try context.requireKeychainMissing()
}

private func testKeyRotationUpdatesKeychain() throws {
    let context = try KeychainContext()
    defer { context.cleanup() }

    let firstKey = Data((64..<96).map(UInt8.init))
    let rotatedKey = Data((96..<128).map(UInt8.init))
    let manager = context.makeManager()

    manager.setupSharedKey(fromBase64: firstKey.base64EncodedString())
    manager.setupSharedKey(fromBase64: rotatedKey.base64EncodedString())

    try requireKey(manager.currentKey, equals: rotatedKey)
    try requireEqual(try context.readKeychainData(), rotatedKey, "Rotated Keychain data")

    let relaunched = context.makeManager()
    try requireKey(relaunched.currentKey, equals: rotatedKey)
}

@main
struct SecurityManagerKeychainTest {
    static func main() {
        var passed = 0
        var failed = 0

        let tests: [(String, () throws -> Void)] = [
            ("legacy UserDefaults key migrates to Keychain and survives relaunch", testLegacyMigrationAndRelaunch),
            ("Keychain key round-trips and clearKey removes it", testSetupRoundTripAndClear),
            ("invalid legacy UserDefaults key is discarded safely", testInvalidLegacyKeyIsDiscarded),
            ("rotating an existing key updates the Keychain item", testKeyRotationUpdatesKeychain)
        ]

        for (name, test) in tests {
            if records(name, test) {
                passed += 1
            } else {
                failed += 1
            }
        }

        print("\nSecurityManager Keychain summary: \(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
