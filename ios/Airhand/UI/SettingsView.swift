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
        app.controller.restart()
        app.show(L.t("saved"))
    }
}

/// 高级子页：中继服务器地址、证书指纹、账号 Sidecar 地址与直连路由策略
private struct AdvancedServerSettingsView: View {
    @Bindable var app: AppModel
    @State private var server = ""
    @State private var fingerprint = ""
    @State private var accountURL = ""

    private var serverError: String? {
        let s = server.trimmingCharacters(in: .whitespaces)
        if s.isEmpty { return nil }
        guard let i = s.lastIndex(of: ":"), let port = Int(s[s.index(after: i)...]), port > 0, port < 65536, i != s.startIndex else {
            return L.t("server_address_invalid")
        }
        return nil
    }

    private var fpError: String? {
        let f = fingerprint.trimmingCharacters(in: .whitespaces)
        return f.isEmpty ? nil : (Native.checkFingerprint(f) == nil ? nil : L.t("fingerprint_invalid"))
    }

    private var dirty: Bool {
        server.trimmingCharacters(in: .whitespaces) != app.settings.server
            || fingerprint.trimmingCharacters(in: .whitespaces) != app.settings.fingerprint
            || accountURL.trimmingCharacters(in: .whitespaces) != app.account.effectiveServerURL
    }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    TextField(L.t("server_address"), text: $server, prompt: Text("relay.example.com:443"))
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    if let e = serverError { Text(e).font(.caption).foregroundStyle(Theme.bad) }
                }
                VStack(alignment: .leading, spacing: 4) {
                    TextField(L.t("server_fingerprint"), text: $fingerprint, prompt: Text(L.t("server_fingerprint")), axis: .vertical)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().font(.callout.monospaced())
                    if let e = fpError {
                        Text(e).font(.caption).foregroundStyle(Theme.bad)
                    } else if fingerprint.isEmpty {
                        Text(app.settings.trustFp.map { L.t("fingerprint_learned", String($0.prefix(12))) } ?? L.t("fingerprint_none"))
                            .font(.caption).foregroundStyle(Theme.sub)
                    }
                }
            } header: {
                Text("中继服务器")
            } footer: {
                Text(L.t("fingerprint_hint"))
            }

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
                Text(L.t("route_\(app.settings.route.rawValue)_hint"))
            }

            if dirty {
                Section {
                    Button(L.t("save")) { save() }
                        .disabled(serverError != nil || fpError != nil)
                        .frame(maxWidth: .infinity)
                        .font(.headline)
                } footer: {
                    Text(L.t("server_restart_note"))
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle("服务器与网络配置")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            server = app.settings.server
            fingerprint = app.settings.fingerprint
            accountURL = app.account.effectiveServerURL
        }
    }

    private func save() {
        var s = app.settings
        let newServer = server.trimmingCharacters(in: .whitespaces)
        let newFp = fingerprint.trimmingCharacters(in: .whitespaces)
        if newServer != s.server || newFp != s.fingerprint {
            s.trustServer = nil
            s.trustFp = nil
        }
        s.server = newServer
        s.fingerprint = newFp
        app.settings = s
        app.account.updateServerURL(accountURL)
        app.controller.restart()
        app.show(L.t("saved"))
    }
}
