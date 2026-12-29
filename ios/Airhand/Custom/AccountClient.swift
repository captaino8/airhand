// Isolated Phase 2 iOS client for the standalone `account-server` Docker sidecar.
// Supports login/register, cloud device list with live online/locked status, cross-subnet WoL,
// and one-time guest assist codes. Never uploads host OS unlock passwords.

import CryptoKit
import Foundation

public struct CloudVirtualDisplayPref: Codable, Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let scale: Int
    public let follow: Bool

    public init(width: Int, height: Int, scale: Int = 0, follow: Bool = false) {
        self.width = width
        self.height = height
        self.scale = scale
        self.follow = follow
    }
}

public struct CloudQualityPref: Codable, Equatable, Sendable {
    public let fps: Int
    public let bitrateKbps: Int
    public let maxShort: Int
    public let adaptive: Bool
    public let codec: String
    /// 旧版本没有这一项，等同于 false。
    public let autoResolution: Bool?

    public init(fps: Int, bitrateKbps: Int, maxShort: Int, adaptive: Bool, codec: String, autoResolution: Bool? = nil) {
        self.fps = fps
        self.bitrateKbps = bitrateKbps
        self.maxShort = maxShort
        self.adaptive = adaptive
        self.codec = codec
        self.autoResolution = autoResolution
    }
}

public struct CloudDeviceSlotPref: Codable, Equatable, Sendable {
    public var quality: CloudQualityPref?
    public var virtualDisplay: CloudVirtualDisplayPref?
    public var audio: Bool?
    public var hostMute: Bool?
    public var privacy: Bool?

    public init(
        quality: CloudQualityPref? = nil,
        virtualDisplay: CloudVirtualDisplayPref? = nil,
        audio: Bool? = nil,
        hostMute: Bool? = nil,
        privacy: Bool? = nil
    ) {
        self.quality = quality
        self.virtualDisplay = virtualDisplay
        self.audio = audio
        self.hostMute = hostMute
        self.privacy = privacy
    }
}

public struct CloudDeviceConfig: Codable, Equatable, Sendable {
    public var mobile: CloudDeviceSlotPref?
    public var desktop: CloudDeviceSlotPref?
}

public struct CloudAccountDevice: Codable, Identifiable, Sendable {
    public let id: String
    public let hostKey: String
    public let relayServer: String
    public let controlCode: String
    public let name: String
    public let alias: String?
    public let groupName: String?
    public let os: String
    public let platform: String
    public let macAddrs: [String]
    public let lanAddrs: [String]
    public let config: CloudDeviceConfig?
    public let locked: Bool
    public let online: Bool
    public let lastSeenMs: Int64
    public let updatedAt: Int64

    public var displayName: String {
        if let alias, !alias.isEmpty { return alias }
        return name
    }
}

public struct CloudRelayConfig: Codable, Identifiable, Sendable {
    public let id: Int64
    public let name: String
    public let server: String
    public let fingerprint: String
    public let isPrimary: Bool
    public let updatedAt: Int64
}

public struct GuestAssistInfo: Codable, Sendable {
    public let code: String
    public let relayServer: String
    public let controlCode: String
    public let hostKey: String?
    public let pairingCode: String?
    public let label: String?
    public let expiresAt: Int64
}

public struct AccountAuthResponse: Codable, Sendable {
    public struct User: Codable, Sendable {
        public let id: Int64
        public let username: String
    }
    public let token: String
    public let user: User
    public let expiresAt: Int64
}

public enum AccountClientError: LocalizedError {
    case invalidURL
    case httpError(Int, String)
    case unauthorized

    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid account server URL"
        case .unauthorized: return "Account session expired; please sign in again"
        case .httpError(let code, let msg): return "HTTP \(code): \(msg)"
        }
    }
}

public actor AccountSidecarClient {
    private let session: URLSession
    private var serverURL: String
    private var token: String?

    public init(serverURL: String, token: String? = nil) {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 10
        self.session = URLSession(configuration: cfg)
        self.serverURL = Self.normalize(serverURL)
        self.token = token
    }

    public func configure(serverURL: String, token: String?) {
        self.serverURL = Self.normalize(serverURL)
        self.token = token
    }

    public static func deriveX25519PublicKeyHex(fromPrivateHex raw: String?) -> String? {
        guard let raw else { return nil }
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count == 64 else { return nil }
        var bytes = Data(capacity: 32)
        var idx = clean.startIndex
        for _ in 0..<32 {
            let next = clean.index(idx, offsetBy: 2)
            guard let byte = UInt8(clean[idx..<next], radix: 16) else { return nil }
            bytes.append(byte)
            idx = next
        }
        guard let priv = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: bytes) else {
            return nil
        }
        return priv.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
    }

    public func login(username: String, password: String, deviceLabel: String = "iOS", controllerKey: String? = nil) async throws -> AccountAuthResponse {
        var body: [String: Any] = [
            "username": username,
            "password": password,
            "deviceLabel": deviceLabel,
            "platform": "ios",
        ]
        if let controllerKey, !controllerKey.isEmpty { body["controllerKey"] = controllerKey }
        let reply: AccountAuthResponse = try await request(method: "POST", path: "/api/v1/auth/login", body: body, auth: false)
        self.token = reply.token
        return reply
    }

    public func register(username: String, password: String, inviteCode: String, deviceLabel: String = "iOS", controllerKey: String? = nil) async throws -> AccountAuthResponse {
        var body: [String: Any] = [
            "username": username,
            "password": password,
            "inviteCode": inviteCode,
            "deviceLabel": deviceLabel,
            "platform": "ios",
        ]
        if let controllerKey, !controllerKey.isEmpty { body["controllerKey"] = controllerKey }
        let reply: AccountAuthResponse = try await request(method: "POST", path: "/api/v1/auth/register", body: body, auth: false)
        self.token = reply.token
        return reply
    }

    public func registerControllerKey(_ controllerKey: String, deviceLabel: String = "iOS") async throws {
        let body: [String: Any] = [
            "controllerKey": controllerKey,
            "deviceLabel": deviceLabel,
            "platform": "ios",
        ]
        _ = try await requestRaw(method: "POST", path: "/api/v1/controllers/register", body: body, auth: true)
    }

    public func logout() async {
        _ = try? await requestRaw(method: "POST", path: "/api/v1/auth/logout", body: nil, auth: true)
        self.token = nil
    }

    public func listDevices() async throws -> [CloudAccountDevice] {
        struct Wrapper: Codable { let devices: [CloudAccountDevice] }
        let res: Wrapper = try await request(method: "GET", path: "/api/v1/devices", body: nil, auth: true)
        return res.devices
    }

    public func fetchRelays() async throws -> [CloudRelayConfig] {
        struct Wrapper: Codable { let relays: [CloudRelayConfig] }
        let res: Wrapper = try await request(method: "GET", path: "/api/v1/config/relays", body: nil, auth: true)
        return res.relays
    }

    public func wakeDevice(deviceId: String, mac: String? = nil) async throws {
        var body: [String: Any] = [:]
        if let mac, !mac.isEmpty { body["mac"] = mac }
        _ = try await requestRaw(method: "POST", path: "/api/v1/devices/\(deviceId)/wol", body: body, auth: true)
    }

    public func kickDevice(deviceId: String) async throws {
        _ = try await requestRaw(method: "POST", path: "/api/v1/devices/\(deviceId)/kick", body: nil, auth: true)
    }

    public func fetchPreferencesData() async throws -> Data {
        try await requestRaw(method: "GET", path: "/api/v1/preferences", body: nil, auth: true)
    }

    public func savePreferencesData(_ jsonData: Data) async throws {
        _ = try await requestRawData(method: "PUT", path: "/api/v1/preferences", bodyData: jsonData, auth: true)
    }

    public func patchDeviceConfigData(deviceId: String, jsonData: Data) async throws {
        _ = try await requestRawData(method: "PATCH", path: "/api/v1/devices/\(deviceId)", bodyData: jsonData, auth: true)
    }

    public func redeemGuestCode(_ code: String) async throws -> GuestAssistInfo {
        let body: [String: Any] = ["code": code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()]
        return try await request(method: "POST", path: "/api/v1/guest-codes/redeem", body: body, auth: false)
    }

    private func request<T: Decodable>(method: String, path: String, body: [String: Any]?, auth: Bool) async throws -> T {
        let data = try await requestRaw(method: method, path: path, body: body, auth: auth)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func requestRaw(method: String, path: String, body: [String: Any]?, auth: Bool) async throws -> Data {
        let bodyData = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        return try await requestRawData(method: method, path: path, bodyData: bodyData, auth: auth)
    }

    private func requestRawData(method: String, path: String, bodyData: Data?, auth: Bool) async throws -> Data {
        guard let url = URL(string: "\(serverURL)\(path)") else {
            throw AccountClientError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if auth {
            guard let token else { throw AccountClientError.unauthorized }
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let bodyData {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = bodyData
        }
        let (data, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 500
        if status == 401 { throw AccountClientError.unauthorized }
        guard (200..<300).contains(status) else {
            let errObj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw AccountClientError.httpError(status, errObj ?? "Request failed")
        }
        return data
    }

    private static func normalize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return trimmed
        }
        return "http://\(trimmed)"
    }
}
