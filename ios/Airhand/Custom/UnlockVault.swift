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

public struct UnlockVaultMeta: Codable, Equatable, Sendable {
    public var autoUnlock: Bool
    public var requireBiometric: Bool
    public var updatedAt: Int64

    public init(autoUnlock: Bool = true, requireBiometric: Bool = false, updatedAt: Int64 = Int64(Date().timeIntervalSince1970)) {
        self.autoUnlock = autoUnlock
        self.requireBiometric = requireBiometric
        self.updatedAt = updatedAt
    }
}

public enum UnlockVault {
    private static let service = "app.airhand.client.unlock"
    private static let metaPrefix = "airhand.unlock.meta."

    public static func save(
        hostKey: String,
        password: String,
        autoUnlock: Bool = true,
        requireBiometric: Bool = false
    ) throws {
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
        saveMeta(UnlockVaultMeta(autoUnlock: autoUnlock, requireBiometric: requireBiometric), for: key)
    }

    public static func meta(hostKey: String) -> UnlockVaultMeta? {
        guard let key = try? validateHostKey(hostKey), hasPassword(hostKey: key) else { return nil }
        if let data = UserDefaults.standard.data(forKey: metaPrefix + key),
           let decoded = try? JSONDecoder().decode(UnlockVaultMeta.self, from: data) {
            return decoded
        }
        return UnlockVaultMeta(autoUnlock: true, requireBiometric: false)
    }

    public static func updateFlags(hostKey: String, autoUnlock: Bool, requireBiometric: Bool) throws -> UnlockVaultMeta {
        let key = try validateHostKey(hostKey)
        guard hasPassword(hostKey: key) else { throw UnlockVaultError.notFound }
        let updated = UnlockVaultMeta(autoUnlock: autoUnlock, requireBiometric: requireBiometric)
        saveMeta(updated, for: key)
        return updated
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
        UserDefaults.standard.removeObject(forKey: metaPrefix + key)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw UnlockVaultError.keychainError(status)
        }
    }

    /// Reads the saved password; prompts Face ID / Touch ID / passcode only when `requireBiometric` is enabled.
    public static func readForUnlock(hostKey: String, reason: String) async throws -> String {
        let key = try validateHostKey(hostKey)
        let m = meta(hostKey: key) ?? UnlockVaultMeta()
        if m.requireBiometric {
            return try await readWithBiometrics(hostKey: key, reason: reason)
        }
        return try readRaw(key: key)
    }

    /// Reads the saved password after verifying Face ID / Touch ID / device passcode.
    public static func readWithBiometrics(hostKey: String, reason: String) async throws -> String {
        let key = try validateHostKey(hostKey)
        let context = LAContext()
        var authError: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError) {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            guard ok else {
                throw UnlockVaultError.biometricFailed("已取消生物识别验证")
            }
        } else {
            #if !targetEnvironment(simulator)
            throw UnlockVaultError.biometricFailed(authError?.localizedDescription ?? "本机身份验证不可用")
            #endif
        }
        return try readRaw(key: key)
    }

    private static func readRaw(key: String) throws -> String {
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

    private static func saveMeta(_ meta: UnlockVaultMeta, for key: String) {
        if let data = try? JSONEncoder().encode(meta) {
            UserDefaults.standard.set(data, forKey: metaPrefix + key)
        }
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
