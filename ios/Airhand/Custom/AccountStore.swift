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

    @ObservationIgnored private var prefSyncTask: Task<Void, Never>?
    @ObservationIgnored private var deviceSyncTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var suppressPrefPush = false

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
            await pullPreferencesAndHydrate(app: AppModel.shared)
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
            ingestCloudDeviceConfigs(devices)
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

    func matchesCloudDevice(hostKey: String?, code: String) -> CloudAccountDevice? {
        if let hk = hostKey?.lowercased(), !hk.isEmpty,
           let byKey = devices.first(where: { $0.hostKey.lowercased() == hk }) {
            return byKey
        }
        return devices.first { $0.controlCode == code }
    }

    private func ingestCloudDeviceConfigs(_ list: [CloudAccountDevice]) {
        for dev in list {
            guard let slot = dev.config?.mobile else { continue }
            DeviceSessionPrefStore.merge(slot, code: dev.controlCode, hostKey: dev.hostKey)
            if let q = slot.quality, let codec = Codec.fromWire(q.codec) {
                let quality = Quality(fps: q.fps, kbps: q.bitrateKbps, maxShort: q.maxShort, adaptive: q.adaptive, codec: codec,
                                      autoResolution: q.autoResolution ?? false)
                DeviceQualityStore.save(quality, code: dev.controlCode, hostKey: dev.hostKey)
            }
        }
    }

    /// 拉取账号级偏好（移动端设置、共享默认画质/路线、自定义快捷键），合并到本机设置
    @MainActor
    func pullPreferencesAndHydrate(app: AppModel) async {
        // 若本地有尚未提交完的偏好修改，跳过本次回拉避免覆盖用户刚改的设置。
        guard isSignedIn, prefSyncTask == nil else { return }
        do {
            let data = try await makeClient().fetchPreferencesData()
            guard prefSyncTask == nil,
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let prefs = root["preferences"] as? [String: Any] else { return }
            let mobile = prefs["mobile"] as? [String: Any]
            let shared = prefs["shared"] as? [String: Any]

            suppressPrefPush = true
            defer { suppressPrefPush = false }

            var s = app.settings
            if let tm = mobile?["touchMode"] as? String, ["auto", "trackpad", "touch"].contains(tm) {
                s.touchMode = tm
            }
            if let fpo = mobile?["followPhoneOrientation"] as? Bool {
                s.followPhoneOrientation = fpo
            }
            if let ns = mobile?["naturalScroll"] as? Bool {
                s.naturalScroll = ns
            }
            if let ss = mobile?["scrollSpeed"] as? Double, (0.4...2.5).contains(ss) {
                s.scrollSpeed = ss
            }
            if let esb = mobile?["edgeScrollBar"] as? Bool {
                s.edgeScrollBar = esb
            }
            if let dtd = mobile?["doubleTapDrag"] as? Bool {
                s.doubleTapDrag = dtd
            }
            if let tfz = mobile?["twoFingerDoubleTapZoom"] as? Bool {
                s.twoFingerDoubleTapZoom = tfz
            }
            if let tfs = mobile?["threeFingerSwipeDesktop"] as? Bool {
                s.threeFingerSwipeDesktop = tfs
            }
            if let aud = (mobile?["audio"] as? Bool) ?? (shared?["audio"] as? Bool) {
                s.audio = aud
            }
            if let av = mobile?["avSync"] as? Bool {
                s.avSync = av
            }
            if let lc = mobile?["localCursor"] as? Bool {
                s.localCursor = lc
            }
            if let codec = mobile?["codec"] as? String {
                s.codec = codec
            }
            if let preset = (mobile?["preset"] as? String) ?? (shared?["preset"] as? String),
               Preset(rawValue: preset) != nil {
                s.preset = preset
            }
            if let routeRaw = (mobile?["route"] as? String) ?? (shared?["route"] as? String),
               let route = RoutePolicy(rawValue: routeRaw) {
                s.route = route
            }
            if s != app.settings {
                app.settings = s
            }
            if let shortcutsRaw = mobile?["shortcuts"],
               let sData = try? JSONSerialization.data(withJSONObject: shortcutsRaw),
               let decoded = try? JSONDecoder().decode([String: [SavedShortcut]].self, from: sData) {
                ShortcutStore.shared.hydrateFromCloud(decoded)
            }
        } catch {
            // Older server or offline: keep local preferences smoothly.
        }
    }

    /// 节流上传移动端账号偏好到 `PUT /api/v1/preferences`
    @MainActor
    func schedulePushMobilePreferences(settings: AppSettings, shortcuts: [String: [SavedShortcut]]? = nil) {
        guard isSignedIn, !suppressPrefPush else { return }
        prefSyncTask?.cancel()
        let client = makeClient()
        prefSyncTask = Task {
            defer { self.prefSyncTask = nil }
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled else { return }
            var mobileDict: [String: Any] = [
                "touchMode": settings.touchMode,
                "followPhoneOrientation": settings.followPhoneOrientation,
                "naturalScroll": settings.naturalScroll,
                "scrollSpeed": settings.scrollSpeed,
                "edgeScrollBar": settings.edgeScrollBar,
                "doubleTapDrag": settings.doubleTapDrag,
                "twoFingerDoubleTapZoom": settings.twoFingerDoubleTapZoom,
                "threeFingerSwipeDesktop": settings.threeFingerSwipeDesktop,
                "audio": settings.audio,
                "avSync": settings.avSync,
                "localCursor": settings.localCursor,
                "codec": settings.codec,
                "preset": settings.preset,
                "route": settings.route.rawValue,
            ]
            if let shortcuts,
               let sData = try? JSONEncoder().encode(shortcuts),
               let sObj = try? JSONSerialization.jsonObject(with: sData) {
                mobileDict["shortcuts"] = sObj
            }
            let payload: [String: Any] = [
                "preferences": [
                    "mobile": mobileDict,
                    "shared": [
                        "preset": settings.preset,
                        "audio": settings.audio,
                        "route": settings.route.rawValue,
                    ],
                ],
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload) {
                try? await client.savePreferencesData(data)
            }
        }
    }

    /// 节流上传单台设备的移动端专属配置到 `PATCH /api/v1/devices/:id` (`config.mobile`)
    @MainActor
    func schedulePushDeviceMobilePref(hostKey: String?, code: String, patch: CloudDeviceSlotPref) {
        DeviceSessionPrefStore.merge(patch, code: code, hostKey: hostKey)
        // 局域网设备的只留在本机
        guard !LANEndpoint.ownsKey(code), isSignedIn, let dev = matchesCloudDevice(hostKey: hostKey, code: code) else { return }
        let devId = dev.id
        deviceSyncTasks[devId]?.cancel()
        let client = makeClient()
        deviceSyncTasks[devId] = Task {
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled else { return }
            struct PatchPayload: Encodable {
                struct Cfg: Encodable { let mobile: CloudDeviceSlotPref }
                let config: Cfg
            }
            if let data = try? JSONEncoder().encode(PatchPayload(config: .init(mobile: patch))) {
                try? await client.patchDeviceConfigData(deviceId: devId, jsonData: data)
            }
        }
    }

    private static func friendlyError(_ error: Error) -> String {
        if let e = error as? AccountClientError {
            return e.errorDescription ?? error.localizedDescription
        }
        return error.localizedDescription
    }
}
