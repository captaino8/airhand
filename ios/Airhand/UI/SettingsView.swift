import SwiftUI

/// 设置：账号同步、远程控制体验、本机安全，技术性的中继/证书项收进“网络与高级设置”子页。
struct SettingsView: View {
    @Bindable var app: AppModel
    @State private var name = ""
    @State private var showingProfile = false
    @State private var confirmNewCode = false
    @State private var confirmForget = false
    @State private var confirmClear = false
    @State private var showTips = false
    @State private var hostCode = SavedHostCode.load()
    @State private var paired = PairingFile.pairedCount

    private var nameDirty: Bool {
        name.trimmingCharacters(in: .whitespaces) != app.settings.deviceName
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("账号与云同步") {
                    if app.account.isSignedIn {
                        Button { showingProfile = true } label: {
                            HStack(spacing: 12) {
                                ZStack {
                                    Circle().fill(Theme.gradient).frame(width: 40, height: 40)
                                    Text(String(app.account.username.prefix(1)).uppercased())
                                        .font(.headline.weight(.bold)).foregroundStyle(.white)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(app.account.username).font(.headline).foregroundStyle(Theme.text)
                                    Text("已同步 \(app.account.devices.count) 台设备 · 同账号免协助码直连")
                                        .font(.caption).foregroundStyle(Theme.good)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.footnote).foregroundStyle(Theme.faint)
                            }
                        }
                    } else {
                        Button { app.tab = .connect } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "person.crop.circle.badge.plus")
                                    .font(.title2).foregroundStyle(Theme.c3)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("登录 Airhand 账号").foregroundStyle(Theme.text)
                                    Text("登录后同账号设备自动同步，免协助码一键直连").font(.caption).foregroundStyle(Theme.sub)
                                }
                            }
                        }
                    }
                }

                Section(L.t("settings_remote")) {
                    if UIDevice.current.userInterfaceIdiom == .phone {
                        Picker(L.t("session_orientation"), selection: $app.settings.followPhoneOrientation) {
                            Text(L.t("orientation_phone")).tag(true)
                            Text(L.t("orientation_remote")).tag(false)
                        }
                    }
                    Picker(L.t("default_quality"), selection: $app.settings.preset) {
                        ForEach(Preset.allCases) { p in
                            Text(L.t("preset_\(p.rawValue)")).tag(p.rawValue)
                        }
                    }
                    Picker(L.t("touch_mode"), selection: $app.settings.touchMode) {
                        Text(L.t("mode_auto")).tag("auto")
                        Text(L.t("mode_trackpad")).tag("trackpad")
                        Text(L.t("mode_touch")).tag("touch")
                    }
                    Picker("滚动方向", selection: $app.settings.naturalScroll) {
                        Text("Mac 自然滚动").tag(true)
                        Text("Windows 传统滚轮").tag(false)
                    }
                    Picker("滚动灵敏度", selection: $app.settings.scrollSpeed) {
                        Text("细腻 (0.7×)").tag(0.7)
                        Text("标准 (1.0×)").tag(1.0)
                        Text("快速 (1.6×)").tag(1.6)
                    }
                    Toggle(isOn: $app.settings.doubleTapKeyboard) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L.t("double_tap_keyboard"))
                            Text(L.t("double_tap_keyboard_desc")).font(.caption).foregroundStyle(Theme.sub)
                        }
                    }
                    Toggle(isOn: $app.settings.edgeScrollBar) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("右侧单指滚轮条（竖屏）")
                            Text("竖屏时在画面右侧显示半透明滚轮条，横屏已自动内嵌于右翼边栏")
                                .font(.caption).foregroundStyle(Theme.sub)
                        }
                    }
                    Toggle(isOn: $app.settings.doubleTapDrag) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("双击不松手拖动")
                            Text("触控板模式下双击后按住直接拖拽窗口或框选文字")
                                .font(.caption).foregroundStyle(Theme.sub)
                        }
                    }
                    Toggle(isOn: $app.settings.twoFingerDoubleTapZoom) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("双指双击快速缩放")
                            Text("双指连点在 1:1 适配与 2.0× 放大之间快速切换")
                                .font(.caption).foregroundStyle(Theme.sub)
                        }
                    }
                    Toggle(isOn: $app.settings.threeFingerSwipeDesktop) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("三指左右滑切换桌面")
                            Text("在远端 Mac 空间或 Windows 虚拟桌面间快速切换")
                                .font(.caption).foregroundStyle(Theme.sub)
                        }
                    }
                    Toggle(isOn: $app.settings.precisionLoupe) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("精准放大镜")
                            Text("按住左键拖拽或直触精点时在手指上方弹出 2.4× 局部放大镜")
                                .font(.caption).foregroundStyle(Theme.sub)
                        }
                    }
                    if SessionPiPController.isSupported {
                        Toggle(isOn: $app.settings.autoPiP) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("退后台自动画中画（PiP）")
                                Text("切回桌面或其他 App 时自动缩成悬浮小窗持续监看远端画面")
                                    .font(.caption).foregroundStyle(Theme.sub)
                            }
                        }
                    }
                    Picker(L.t("codec"), selection: $app.settings.codec) {
                        Text(L.t("codec_auto")).tag("")
                        ForEach(VideoDecoder.decodable) { c in Text(c.label).tag(c.wire) }
                    }
                    Toggle(isOn: $app.settings.audio) { labeled("play_audio", "play_audio_desc") }
                    Toggle(isOn: $app.settings.avSync) { labeled("av_sync", "av_sync_desc") }
                    Toggle(isOn: $app.settings.navKeys) { labeled("nav_keys", "nav_keys_desc") }
                    Toggle(isOn: $app.settings.localCursor) { labeled("local_cursor", "local_cursor_desc") }
                    Button(L.t("show_tips")) { showTips = true }
                }

                Section(L.t("settings_this_device")) {
                    VStack(alignment: .leading, spacing: 4) {
                        TextField(L.t("device_name"), text: $name, prompt: Text(AppModel.deviceName(AppSettings())))
                        Text(L.t("device_name_hint")).font(.caption).foregroundStyle(Theme.sub)
                    }
                    if nameDirty {
                        Button(L.t("save")) { saveDeviceName() }
                            .font(.headline)
                            .foregroundStyle(Theme.c3)
                    }
                    Button { confirmNewCode = true } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L.t("share_new_code")).foregroundStyle(Theme.text)
                            Text(currentCode).font(.caption).foregroundStyle(Theme.sub)
                        }
                    }
                    Button { if paired > 0 { confirmForget = true } } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L.t("settings_paired")).foregroundStyle(Theme.text)
                            Text(paired > 0 ? L.t("settings_paired_count", paired) : L.t("settings_paired_none"))
                                .font(.caption).foregroundStyle(Theme.sub)
                        }
                    }
                }

                Section("网络与高级设置") {
                    NavigationLink {
                        AdvancedServerSettingsView(app: app)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("服务器与网络配置").foregroundStyle(Theme.text)
                                Text(app.settings.server.isEmpty ? "未配置" : app.settings.server)
                                    .font(.caption).foregroundStyle(Theme.sub)
                            }
                        }
                    }
                    Button(role: .destructive) { confirmClear = true } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L.t("clear_devices"))
                            Text(L.t("clear_devices_desc", app.devices.list.count)).font(.caption).foregroundStyle(Theme.sub)
                        }
                    }
                    .disabled(app.devices.list.isEmpty)
                }

                Section {
                    LabeledContent(L.t("version"), value: L.t("version_value", AppModel.version, Native.protocolVersion))
                    if app.updater.enabled {
                        Button {
                            if app.updater.state.release != nil { app.updater.openPage() } else { app.updater.check() }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(updateTitle).foregroundStyle(Theme.text)
                                Text(updateStatus).font(.caption).foregroundStyle(updateFailed ? Theme.bad : Theme.sub)
                            }
                        }
                        .disabled(app.updater.state == .checking)
                        Picker(L.t("update_channel"), selection: $app.settings.updateChannel) {
                            ForEach(UpdateChannel.allCases) { c in Text(L.t("update_channel_\(c.rawValue)")).tag(c.rawValue) }
                        }
                        Toggle(isOn: $app.settings.checkUpdates) { labeled("update_auto", "update_auto_desc") }
                    }
                } header: {
                    Text(L.t("settings_about"))
                } footer: {
                    if app.updater.enabled {
                        Text(L.t("update_channel_\(app.settings.updateChannel)_desc") + " " + L.t("update_ios_note"))
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle(L.t("tab_settings"))
        }
        .onAppear(perform: load)
        .onChange(of: app.settings.server) { hostCode = SavedHostCode.load() }
        .onChange(of: app.settings.updateChannel) { _, _ in app.updater.channelChanged() }
        .onChange(of: app.settings.checkUpdates) { _, on in if on { app.updater.autoCheck() } }
        .sheet(isPresented: $showingProfile) {
            AccountProfileSheet(app: app).presentationDetents([.medium, .large])
        }
        .confirmationDialog(L.t("share_new_code_title"), isPresented: $confirmNewCode, titleVisibility: .visible) {
            Button(L.t("share_new_code"), role: .destructive) {
                app.newHostCode()
                hostCode = SavedHostCode.load()
                paired = PairingFile.pairedCount
            }
        } message: { Text(L.t("share_new_code_text")) }
        .confirmationDialog(L.t("share_forget_paired_title"), isPresented: $confirmForget, titleVisibility: .visible) {
            Button(L.t("forget"), role: .destructive) {
                app.forgetPaired()
                paired = 0
            }
        } message: { Text(L.t("share_forget_paired_text")) }
        .confirmationDialog(L.t("clear_devices"), isPresented: $confirmClear, titleVisibility: .visible) {
            Button(L.t("delete"), role: .destructive) {
                app.closeSession()
                app.closeTerminals()
                app.devices.clear()
            }
        } message: { Text(L.t("clear_devices_confirm")) }
        .sheet(isPresented: $showTips) { GestureTips(mode: .trackpad, os: .windows).presentationDetents([.large]) }
    }

    private var currentCode: String {
        if let c = app.hostLive?.code, app.sharing { return L.t("settings_current_code", Code.format(String(c))) }
        if let c = hostCode { return L.t("settings_current_code", Code.format(String(c.code))) }
        return L.t("settings_no_code")
    }

    private var updateTitle: String {
        if let r = app.updater.state.release { return L.t("update_download", r.version) }
        return L.t("update_check")
    }

    private var updateStatus: String {
        switch app.updater.state {
        case .idle: return L.t("update_idle")
        case .checking: return L.t("update_checking")
        case .upToDate: return L.t("update_up_to_date", AppModel.version)
        case .available(let r): return L.t(r.prerelease ? "update_available_pre" : "update_available", r.version)
        case .failed(let detail): return L.t("update_failed", detail)
        }
    }

    private var updateFailed: Bool {
        if case .failed = app.updater.state { return true }
        return false
    }

    private func labeled(_ t: String, _ d: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(L.t(t))
            Text(L.t(d)).font(.caption).foregroundStyle(Theme.sub)
        }
    }

    private func load() {
        name = app.settings.deviceName
        hostCode = SavedHostCode.load()
        paired = PairingFile.pairedCount
    }

    private func saveDeviceName() {
        app.settings.deviceName = name.trimmingCharacters(in: .whitespaces)
        app.show(L.t("saved"))
    }
}

/// 高级子页：中继服务器地址、证书指纹、账号 Sidecar 地址与直连路由策略
private struct AdvancedServerSettingsView: View {
    @Bindable var app: AppModel
    private struct ServerTarget: Identifiable {
        let original: String?
        var id: String { original ?? "new" }
    }
    @State private var editingServer: ServerTarget?
    @State private var accountURL = ""

    private var dirty: Bool { accountURL.trimmingCharacters(in: .whitespaces) != app.account.effectiveServerURL }

    private var servers: some View {
        Section {
            ForEach(app.settings.servers) { relay in
                Button { editingServer = ServerTarget(original: relay.server) } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            let primary = relay.server == app.settings.server
                            Text(primary ? L.t("server_primary") : relay.label).foregroundStyle(Theme.text)
                            if primary || !relay.name.isEmpty {
                                Text(relay.server.isEmpty ? L.t("server_not_set") : relay.server).font(.caption).foregroundStyle(Theme.sub)
                            }
                        }
                        Spacer()
                        if relay.server == app.controller.address && !relay.server.isEmpty { Image(systemName: "checkmark") }
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.sub)
                    }
                }
            }
            if !app.settings.server.isEmpty && app.settings.relays.count < Relay.maxExtra {
                Button { editingServer = ServerTarget(original: nil) } label: { Label(L.t("server_add"), systemImage: "plus") }
            }
        } header: {
            Text(L.t("settings_server"))
        } footer: {
            Text(L.t("server_multi_hint"))
        }
    }

    var body: some View {
        Form {
            servers

            Section("账号服务地址") {
                TextField("https://example.com", text: $accountURL)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
            }

            Section {
                Picker(L.t("route_preference"), selection: $app.settings.route) {
                    ForEach(RoutePolicy.allCases, id: \.self) { policy in
                        Text(L.t("route_\(policy.rawValue)")).tag(policy)
                    }
                }
            } footer: {
                Text(L.t("route_\(app.settings.route.rawValue)_hint") + "\n" + L.t("lan_route_hint"))
            }

            if dirty {
                Section {
                    Button(L.t("save")) { save() }
                        .frame(maxWidth: .infinity)
                        .font(.headline)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle("服务器与网络配置")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editingServer) { target in ServerEditor(app: app, original: target.original) }
        .onAppear {
            accountURL = app.account.effectiveServerURL
        }
    }

    private func save() {
        app.account.updateServerURL(accountURL)
        accountURL = app.account.effectiveServerURL
        app.show(L.t("saved"))
    }
}

private struct ServerEditor: View {
    let app: AppModel
    let original: String?
    @Environment(\.dismiss) private var dismiss
    @State private var address: String
    @State private var fingerprint: String
    @State private var name: String
    @State private var forget = false
    @State private var removing = false

    init(app: AppModel, original: String?) {
        self.app = app
        self.original = original
        let relay = original.flatMap { app.settings.relay($0) }
        _address = State(initialValue: original ?? "")
        _fingerprint = State(initialValue: relay?.fingerprint ?? "")
        _name = State(initialValue: relay?.name ?? "")
    }

    private var old: Relay? { original.flatMap { app.settings.relay($0) } }
    private var primary: Bool { original == app.settings.server }
    private var inUse: Bool { original.map { app.serverInUse($0) } ?? false }
    private var trimmed: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var addressError: String? {
        guard Relay.validAddress(trimmed) else { return L.t("server_address_invalid") }
        if app.settings.servers.contains(where: { $0.server != original && $0.server.lowercased() == trimmed.lowercased() }) {
            return L.t("server_duplicate")
        }
        return nil
    }
    private var badFp: Bool { Relay.normalizeFp(fingerprint) == nil }
    private var canSave: Bool {
        addressError == nil && !badFp && (!inUse || (address == original && fingerprint == old?.fingerprint && !forget && name != old?.name))
    }

    var body: some View {
        NavigationStack {
            Form {
                if inUse { Text(L.t("server_in_use")).font(.callout) }
                if !primary {
                    TextField(L.t("server_name"), text: $name)
                        .onChange(of: name) { name = String(name.prefix(Relay.maxName)) }
                }
                Section(L.t("server_address")) {
                    TextField(L.t("server_address"), text: $address, prompt: Text("relay.example.com:4433"))
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).disabled(inUse)
                    if let addressError, !address.isEmpty { Text(addressError).font(.caption).foregroundStyle(Theme.bad) }
                }
                Section {
                    TextField(L.t("server_fingerprint"), text: $fingerprint, axis: .vertical)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().font(.callout.monospaced()).disabled(inUse)
                    if badFp {
                        Text(L.t("fingerprint_invalid")).font(.caption).foregroundStyle(Theme.bad)
                    } else if let learned = old?.remembered, trimmed.lowercased() == original?.lowercased(), fingerprint.isEmpty {
                        Text(L.t("fingerprint_learned", learned)).font(.caption).textSelection(.enabled)
                        Toggle(L.t("server_forget"), isOn: $forget).disabled(inUse)
                    }
                } header: {
                    Text(L.t("server_fingerprint"))
                } footer: {
                    Text(L.t("fingerprint_hint"))
                }
                if let original, !primary {
                    Button(L.t("server_remove"), role: .destructive) { removing = true }
                        .disabled(inUse)
                        .confirmationDialog(L.t("server_remove"), isPresented: $removing, titleVisibility: .visible) {
                            Button(L.t("server_remove"), role: .destructive) {
                                guard !inUse else { return }
                                app.settings.removeRelay(original)
                                dismiss()
                            }
                        } message: { Text(L.t("server_remove_text", original)) }
                }
            }
            .navigationTitle(L.t(primary ? "server_primary" : original == nil ? "server_add" : "server_edit"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L.t("cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L.t("save")) {
                        app.settings.setRelay(original: original, address: address, fingerprint: fingerprint, name: name, forget: forget)
                        dismiss()
                    }.disabled(!canSave)
                }
            }
        }
    }
}
