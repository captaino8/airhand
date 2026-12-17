// Isolated SwiftUI card rendered in ConnectView for Cloud Account login, live device list,
// cross-subnet WoL wake, and dynamic relay sync from `account-server`.

import CryptoKit
import SwiftUI

struct CloudDevicesCard: View {
    let serverFallback: String
    let onConnect: (String, String?) -> Void
    let onSyncRelay: (String, String) -> Void

    @State private var serverURL: String = ""
    @State private var token: String = UserDefaults.standard.string(forKey: "airhand.custom.jwt") ?? ""
    @State private var username: String = UserDefaults.standard.string(forKey: "airhand.custom.username") ?? ""
    @State private var password: String = ""
    @State private var inviteCode: String = ""
    @State private var registerMode: Bool = false
    @State private var devices: [CloudAccountDevice] = []
    @State private var statusText: String?
    @State private var busy: Bool = false

    private var defaultAccountURL: String {
        if let saved = UserDefaults.standard.string(forKey: "airhand.custom.accountUrl"), !saved.isEmpty {
            return saved
        }
        if let baked = Bundle.main.object(forInfoDictionaryKey: "AirhandAccountUrl") as? String,
           !baked.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return baked
        }
        let host = serverFallback.split(separator: ":").first.map(String.init) ?? "127.0.0.1"
        return "http://\(host):4434"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("云设备与账号同步")
                    .font(.headline)
                if !token.isEmpty, !username.isEmpty {
                    Text("@\(username)")
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.18), in: Capsule())
                }
                Spacer()
                if !token.isEmpty {
                    Button("同步中继") { Task { await syncRelays() } }
                        .font(.caption)
                        .disabled(busy)
                    Button("刷新") { Task { await loadDevices() } }
                        .font(.caption)
                        .disabled(busy)
                    Button("退出") { Task { await signOut() } }
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            if let statusText {
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if token.isEmpty {
                VStack(spacing: 8) {
                    TextField("账号 Sidecar 地址", text: $serverURL)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("邮箱或手机号", text: $username)
                        .textFieldStyle(.roundedBorder)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("密码", text: $password)
                        .textFieldStyle(.roundedBorder)
                    if registerMode {
                        TextField("邀请码（可选）", text: $inviteCode)
                            .textFieldStyle(.roundedBorder)
                            .textInputAutocapitalization(.never)
                    }
                    HStack {
                        Button(registerMode ? "注册并登录" : "登录账号") {
                            Task { await authenticate() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy || username.isEmpty || password.isEmpty)
                        Spacer()
                        Button(registerMode ? "去登录" : "首次注册") {
                            registerMode.toggle()
                        }
                        .font(.caption)
                    }
                }
            } else if devices.isEmpty {
                Text("当前账号下暂无设备记录，电脑端登录同账号后会自动上报。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 8) {
                    ForEach(devices) { d in
                        HStack(spacing: 10) {
                            Circle()
                                .fill(d.online ? Color.green : Color.gray.opacity(0.5))
                                .frame(width: 8, height: 8)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(d.displayName).font(.subheadline.weight(.semibold))
                                    if d.locked {
                                        Text("已锁屏")
                                            .font(.caption2)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(Color.orange.opacity(0.2), in: Capsule())
                                    }
                                }
                                Text("\(d.controlCode.isEmpty ? "离线" : d.controlCode) · \(d.os.isEmpty ? d.platform : d.os)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if d.online && d.controlCode.count == 6 {
                                Button("连接") { onConnect(d.controlCode, d.hostKey) }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                            } else if !d.macAddrs.isEmpty {
                                Button("唤醒") { Task { await wake(d) } }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                        }
                        .padding(10)
                        .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
        }
        .padding(16)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
        .onAppear {
            if serverURL.isEmpty { serverURL = defaultAccountURL }
            if !token.isEmpty { Task { await loadDevices() } }
        }
    }

    private func makeClient() -> AccountSidecarClient {
        AccountSidecarClient(serverURL: serverURL.isEmpty ? defaultAccountURL : serverURL, token: token.isEmpty ? nil : token)
    }

    private func ensureControllerPublicKeyHex() -> String? {
        if let pub = AccountSidecarClient.deriveX25519PublicKeyHex(fromPrivateHex: IdentityStore.load()) {
            return pub
        }
        let priv = Curve25519.KeyAgreement.PrivateKey()
        let privHex = priv.rawRepresentation.map { String(format: "%02x", $0) }.joined()
        IdentityStore.save(privHex)
        return AccountSidecarClient.deriveX25519PublicKeyHex(fromPrivateHex: IdentityStore.load() ?? privHex)
    }

    private func authenticate() async {
        busy = true
        statusText = nil
        defer { busy = false }
        let client = makeClient()
        let ck = ensureControllerPublicKeyHex()
        do {
            let reply = registerMode
                ? try await client.register(username: username, password: password, inviteCode: inviteCode, deviceLabel: UIDevice.current.name, controllerKey: ck)
                : try await client.login(username: username, password: password, deviceLabel: UIDevice.current.name, controllerKey: ck)
            token = reply.token
            username = reply.user.username
            password = ""
            UserDefaults.standard.set(token, forKey: "airhand.custom.jwt")
            UserDefaults.standard.set(username, forKey: "airhand.custom.username")
            UserDefaults.standard.set(serverURL, forKey: "airhand.custom.accountUrl")
            statusText = "已登录 @\(username)（同账号免协助码直连已启用）"
            await syncRelays()
            await loadDevices()
        } catch {
            statusText = error.localizedDescription
        }
    }

    private func signOut() async {
        await makeClient().logout()
        token = ""
        devices = []
        UserDefaults.standard.removeObject(forKey: "airhand.custom.jwt")
        statusText = "已退出账号"
    }

    private func loadDevices() async {
        busy = true
        defer { busy = false }
        let client = makeClient()
        if let ck = ensureControllerPublicKeyHex() {
            try? await client.registerControllerKey(ck, deviceLabel: UIDevice.current.name)
        }
        do {
            devices = try await client.listDevices()
        } catch {
            statusText = error.localizedDescription
        }
    }

    private func syncRelays() async {
        do {
            let list = try await makeClient().fetchRelays()
            if let primary = list.first(where: { $0.isPrimary }) ?? list.first {
                onSyncRelay(primary.server, primary.fingerprint)
                statusText = "已同步云端中继：\(primary.server)"
            }
        } catch {
            // Keep initial baked-in relay if sidecar has no relays configured.
        }
    }

    private func wake(_ d: CloudAccountDevice) async {
        busy = true
        defer { busy = false }
        do {
            try await makeClient().wakeDevice(deviceId: d.id, mac: d.macAddrs.first)
            statusText = "已发送跨网段 WoL 唤醒指令给 \(d.displayName)"
        } catch {
            statusText = "唤醒失败：\(error.localizedDescription)"
        }
    }
}
