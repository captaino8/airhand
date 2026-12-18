// Unified Observable store for Cloud Account auth, same-account device sync,
// automatic X25519 controller-key registration, WoL wake, and relay config sync.

import Foundation
import Observation
import UIKit

@Observable
final class AccountStore {
    var serverURL: String
    var token: String
    var username: String
    var devices: [CloudAccountDevice] = []
    var busy: Bool = false
    var statusMessage: String?
    var errorMessage: String?

    var isSignedIn: Bool { !token.isEmpty }

    private static let jwtKey = "airhand.custom.jwt"
    private static let usernameKey = "airhand.custom.username"
    private static let accountUrlKey = "airhand.custom.accountUrl"

    init() {
        let savedUrl = UserDefaults.standard.string(forKey: Self.accountUrlKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.serverURL = savedUrl.isEmpty ? Self.defaultBakedURL : savedUrl
        self.token = UserDefaults.standard.string(forKey: Self.jwtKey) ?? ""
        self.username = UserDefaults.standard.string(forKey: Self.usernameKey) ?? ""
    }

    static var defaultBakedURL: String {
        if let baked = Bundle.main.object(forInfoDictionaryKey: "AirhandAccountUrl") as? String {
            let trimmed = baked.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !trimmed.hasPrefix("$(") {
                return trimmed
            }
        }
        let host = BuildDefaults.server.split(separator: ":").first.map(String.init) ?? "127.0.0.1"
        return "https://\(host)"
    }

    var effectiveServerURL: String {
        let trimmed = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultBakedURL : trimmed
    }

    private func makeClient() -> AccountSidecarClient {
        AccountSidecarClient(serverURL: effectiveServerURL, token: token.isEmpty ? nil : token)
    }

    func updateServerURL(_ url: String) {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        serverURL = trimmed.isEmpty ? Self.defaultBakedURL : trimmed
        UserDefaults.standard.set(serverURL, forKey: Self.accountUrlKey)
    }

    /// Ensures this device's persistent X25519 public key is registered under the signed-in account.
    @MainActor
    func ensureControllerKeyRegistered() async {
        guard isSignedIn, let pub = IdentityStore.publicKeyHex() else { return }
        try? await makeClient().registerControllerKey(pub, deviceLabel: UIDevice.current.name)
    }

    @MainActor
    func authenticate(username inputUser: String, password: String, inviteCode: String = "", register: Bool,
                      onSyncRelay: @escaping (String, String) -> Void) async -> Bool {
        let cleanUser = inputUser.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty, !password.isEmpty else {
            errorMessage = "请输入账号和密码"
            return false
        }
        busy = true
        errorMessage = nil
        statusMessage = nil
        defer { busy = false }

        let client = makeClient()
        let ck = IdentityStore.publicKeyHex()
        do {
            let reply = register
                ? try await client.register(username: cleanUser, password: password, inviteCode: inviteCode,
                                            deviceLabel: UIDevice.current.name, controllerKey: ck)
                : try await client.login(username: cleanUser, password: password,
                                         deviceLabel: UIDevice.current.name, controllerKey: ck)
            token = reply.token
            username = reply.user.username
            UserDefaults.standard.set(token, forKey: Self.jwtKey)
            UserDefaults.standard.set(username, forKey: Self.usernameKey)
            UserDefaults.standard.set(effectiveServerURL, forKey: Self.accountUrlKey)
            statusMessage = "已登录，同账号设备免协助码直连"
            await syncRelays(onSyncRelay: onSyncRelay)
            await refreshDevices()
            return true
        } catch {
            errorMessage = Self.friendlyError(error)
            return false
        }
    }

    @MainActor
    func signOut() async {
        let client = makeClient()
        token = ""
        devices = []
        statusMessage = nil
        errorMessage = nil
        UserDefaults.standard.removeObject(forKey: Self.jwtKey)
        await client.logout()
    }

    @MainActor
    func refreshDevices(silent: Bool = false) async {
        guard isSignedIn else { return }
        if !silent { busy = true }
        defer { if !silent { busy = false } }
        let client = makeClient()
        if let ck = IdentityStore.publicKeyHex() {
            try? await client.registerControllerKey(ck, deviceLabel: UIDevice.current.name)
        }
        do {
            let list = try await client.listDevices()
            devices = list.sorted { a, b in
                if a.online != b.online { return a.online && !b.online }
                return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
            }
            errorMessage = nil
        } catch AccountClientError.unauthorized {
            token = ""
            devices = []
            UserDefaults.standard.removeObject(forKey: Self.jwtKey)
            errorMessage = "登录已过期，请重新登录"
        } catch {
            if !silent { errorMessage = Self.friendlyError(error) }
        }
    }

    @MainActor
    func syncRelays(onSyncRelay: @escaping (String, String) -> Void) async {
        guard isSignedIn else { return }
        do {
            let list = try await makeClient().fetchRelays()
            if let primary = list.first(where: { $0.isPrimary }) ?? list.first {
                onSyncRelay(primary.server, primary.fingerprint)
            }
        } catch {
            // Keep initial baked-in relay if sidecar has no relays configured.
        }
    }

    @MainActor
    func wake(_ device: CloudAccountDevice) async -> String {
        busy = true
        defer { busy = false }
        do {
            try await makeClient().wakeDevice(deviceId: device.id, mac: device.macAddrs.first)
            return "已向 \(device.displayName) 发送远程唤醒指令"
        } catch {
            return "唤醒失败：\(Self.friendlyError(error))"
        }
    }

    @MainActor
    func kick(_ device: CloudAccountDevice) async -> String {
        busy = true
        defer { busy = false }
        do {
            try await makeClient().kickDevice(deviceId: device.id)
            return "已断开 \(device.displayName) 的远程连接"
        } catch {
            return "操作失败：\(Self.friendlyError(error))"
        }
    }

    func matchesCloudDevice(code: String) -> CloudAccountDevice? {
        devices.first { $0.controlCode == code }
    }

    private static func friendlyError(_ error: Error) -> String {
        if let e = error as? AccountClientError {
            return e.errorDescription ?? error.localizedDescription
        }
        return error.localizedDescription
    }
}
