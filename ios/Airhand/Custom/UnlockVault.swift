// Isolated Phase 2 iOS zero-knowledge unlock password vault.
// Stores per-host-key passwords strictly in iOS Keychain (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`)
// gated by Face ID / Touch ID (`LAContext`) before release.

import Foundation
import LocalAuthentication
import Security

public enum UnlockVaultError: LocalizedError {
    case invalidHostKey
    case biometricFailed(String)
    case keychainError(OSStatus)
    case notFound

    public var errorDescription: String? {
        switch self {
        case .invalidHostKey: return "Host Noise public key is invalid"
        case .biometricFailed(let reason): return reason
        case .keychainError(let status): return "iOS Keychain error (\(status))"
        case .notFound: return "No saved unlock password for this host"
        }
    }
}

public enum UnlockVault {
    private static let service = "app.airhand.client.unlock"

    public static func save(hostKey: String, password: String) throws {
        let key = try validateHostKey(hostKey)
        guard let data = password.data(using: .utf8), !data.isEmpty else { return }

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(baseQuery as CFDictionary)

        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw UnlockVaultError.keychainError(status)
        }
    }

    public static func hasPassword(hostKey: String) -> Bool {
        guard let key = try? validateHostKey(hostKey) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    public static func delete(hostKey: String) throws {
        let key = try validateHostKey(hostKey)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw UnlockVaultError.keychainError(status)
        }
    }

    /// Reads the saved password after verifying Face ID / Touch ID / device passcode.
    public static func readWithBiometrics(hostKey: String, reason: String) async throws -> String {
        let key = try validateHostKey(hostKey)
        let context = LAContext()
        var authError: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError) {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            guard ok else {
                throw UnlockVaultError.biometricFailed("Authentication cancelled")
            }
        } else {
            #if !targetEnvironment(simulator)
            throw UnlockVaultError.biometricFailed(authError?.localizedDescription ?? "Device authentication unavailable")
            #endif
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { throw UnlockVaultError.notFound }
        guard status == errSecSuccess, let data = item as? Data, let pw = String(data: data, encoding: .utf8) else {
            throw UnlockVaultError.keychainError(status)
        }
        return pw
    }

    private static func validateHostKey(_ raw: String) throws -> String {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isHex = key.count == 64 && key.unicodeScalars.allSatisfy {
            ("0"..."9").contains($0) || ("a"..."f").contains($0)
        }
        guard isHex else { throw UnlockVaultError.invalidHostKey }
        return key
    }
}
