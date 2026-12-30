import SwiftUI
import UIKit

enum ConnectMode: String, CaseIterable {
    case control, viewOnly = "view_only", extend = "extension_mode", terminal

    var symbol: String {
        switch self {
        case .control: return "display"
        case .viewOnly: return "eye"
        case .extend: return "rectangle.on.rectangle"
        case .terminal: return "terminal"
        }
    }
}

extension AppSettings {
    /// 首页选的连接方式，只用于手动输入、粘贴的控制码和地址。保留旧版的三个字段。
    var codeMode: ConnectMode {
        get {
            if preferTerminal { return .terminal }
            if preferViewOnly { return .viewOnly }
            return preferExtension ? .extend : .control
        }
        set {
            preferTerminal = newValue == .terminal
            preferViewOnly = newValue == .viewOnly
            preferExtension = newValue == .extend
        }
    }
}

extension SavedDevice {
    /// 点设备行始终打开画面。iPhone / iPad 作为被控端时只能观看。
    var defaultMode: ConnectMode { os == .ios ? .viewOnly : .control }
}

extension ExtensionResolution {
    /// nativeBounds 始终按竖屏报告，按当前屏幕方向排列宽高。
    @MainActor static func localScreen(_ display: UIScreen? = nil) -> Self {
        let screen = display ?? UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow?.screen }.first ?? UIScreen.main
        let px = screen.nativeBounds.size
        return Self(width: Int(px.width), height: Int(px.height)).oriented(screen.bounds.width > screen.bounds.height)
    }
}

struct ExtensionOrientationPicker: View {
    @Binding var selection: ExtensionOrientation

    var body: some View {
        Picker(L.t("extension_orientation"), selection: $selection) {
            ForEach(ExtensionOrientation.allCases, id: \.self) { mode in
                Text(L.t("extension_\(mode.rawValue)")).tag(mode)
            }
        }
        .pickerStyle(.segmented)
    }
}

struct ExtensionPositionPicker: View {
    @Binding var selection: ExtensionPosition

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L.t("extension_position")).font(.subheadline.weight(.medium))
            Picker(L.t("extension_position"), selection: $selection) {
                ForEach(ExtensionPosition.allCases, id: \.self) { side in
                    Text(L.t("extension_\(side.rawValue)")).tag(side)
                }
            }
            .pickerStyle(.segmented)
        }
    }
}

/// 首页：账号与我的设备优先，同账号免协助码一键直连；远程协助码收进顶部切换页。
struct ConnectView: View {
    enum HomeSection: String, CaseIterable {
        case devices = "我的设备"
        case assist = "远程协助"
        case lan = "局域网"

        var title: String { self == .lan ? L.t("lan_tab") : rawValue }
        var symbol: String { self == .devices ? "desktopcomputer" : self == .assist ? "number.square" : "network" }
    }

    @Bindable var app: AppModel
    @State private var section: HomeSection = AppModel.shared.settings.useLAN ? .lan : .devices
    @State private var scanning = false
    @FocusState private var addressFocused: Bool
    @State private var cloudOnlineOnly = false
    @State private var showingProfile = false
    @State private var digits = ""
    @FocusState private var focused: Bool
    @State private var renaming: SavedDevice?
    @State private var newName = ""
    @State private var deleting: SavedDevice?
    @State private var closingTerminal: TerminalSession?
    @State private var matchScreen = true
    @State private var localOrientation = ExtensionOrientation.follow
    @State private var position = ExtensionPosition.right
    @State private var measuredScreen: ExtensionResolution?
    @State private var followCustom = false
    @State private var width = ""
    @State private var height = ""
    @State private var sizeError = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    if section != .lan, app.settings.server.trimmingCharacters(in: .whitespaces).isEmpty {
                        setupCard
                    }
                    if let s = app.session, s.phase == .live, !app.showingSession {
                        liveCard(s)
                    }
                    ForEach(app.terminals, id: \.deviceId) { t in
                        if Self.showsCard(t), !app.showingTerminal { terminalCard(t) }
                    }
                    sectionPicker
                    if section != .lan, !app.settings.relays.isEmpty { serverPicker }
                    switch section {
                    case .devices: devicesHomeContent
                    case .assist: assistHomeContent
                    case .lan: lanHomeContent
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 32)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
            .refreshable {
                if app.account.isSignedIn {
                    await app.account.refreshDevices()
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .background(background)
            .toolbar(.hidden, for: .navigationBar)
        }
        .onAppear {
            if app.account.isSignedIn {
                Task { await app.account.refreshDevices(silent: true) }
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in measuredScreen = screenResolution }
        .sheet(isPresented: $showingProfile) {
            AccountProfileSheet(app: app)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $scanning) {
            LANScanner { app.prepareLAN($0) }
        }
        // 链接、扫码切到局域网，或者点了账号里的设备、控制码链接切回服务器：页面跟着换
        .onChange(of: app.settings.useLAN) { _, lan in
            if lan { section = .lan } else if section == .lan { section = .devices }
        }
        .onChange(of: app.controller.address) { digits = ""; focused = false; sizeError = false }
        .alert(L.t("rename"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField(L.t("device_name_placeholder"), text: $newName)
            Button(L.t("save")) {
                if let d = renaming { app.devices.rename(d.id, to: newName) }
                renaming = nil
            }
            Button(L.t("cancel"), role: .cancel) { renaming = nil }
        }
        .confirmationDialog(L.t("device_delete_title"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { d in
            Button(L.t("delete"), role: .destructive) { delete(d) }
        } message: { d in
            Text(L.t(d.server == LANEndpoint.server ? "lan_delete_text" : "device_delete_text", d.title))
        }
        .confirmationDialog(L.t("disconnect_title"),
                            isPresented: Binding(get: { closingTerminal != nil }, set: { if !$0 { closingTerminal = nil } }),
                            titleVisibility: .visible, presenting: closingTerminal) { t in
            Button(L.t("disconnect")) { app.closeTerminal(t) }
        } message: { t in
            Text(L.t("terminal_close_all_text", t.hostName, t.tabs.count))
        }
    }

    private static func showsCard(_ t: TerminalSession) -> Bool {
        switch t.phase {
        case .live, .reconnecting, .ended: return true
        case .waitingHost: return t.presented
        default: return false
        }
    }

    private var background: some View {
        ZStack(alignment: .top) {
            Theme.bg.ignoresSafeArea()
            RadialGradient(colors: [Theme.c1.opacity(0.32), .clear], center: .topLeading, startRadius: 0, endRadius: 420)
                .ignoresSafeArea()
            RadialGradient(colors: [Theme.c3.opacity(0.14), .clear], center: .topTrailing, startRadius: 0, endRadius: 340)
                .ignoresSafeArea()
        }
    }

    // ── 顶部栏：品牌 + 账号入口 + 中继状态 ──

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            HStack(spacing: 8) {
                Image("Logo").resizable().frame(width: 30, height: 30)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text("Airhand")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            Spacer(minLength: 4)
            if app.account.isSignedIn {
                Button { showingProfile = true } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "person.crop.circle.fill")
                            .font(.caption)
                            .foregroundStyle(Theme.c3)
                        Text(maskedAccountLabel(app.account.username))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Theme.card, in: Capsule())
                    .overlay(Capsule().stroke(Theme.c3.opacity(0.35)))
                }
                .buttonStyle(.plain)
            }
            ServerPill(app: app, compact: true)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.top, 10)
    }

    private func maskedAccountLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count == 11, trimmed.allSatisfy(\.isNumber) {
            return "\(trimmed.prefix(3))****\(trimmed.suffix(4))"
        }
        if trimmed.count > 12 {
            return String(trimmed.prefix(10)) + "…"
        }
        return trimmed
    }

    private var sectionPicker: some View {
        HStack(spacing: 6) {
            ForEach(HomeSection.allCases, id: \.self) { tab in
                let active = section == tab
                Button {
                    withAnimation(.spring(duration: 0.25)) { section = tab }
                    if tab != .assist { focused = false }
                    if tab != .lan { addressFocused = false }
                    // 每一页用各自的连接：局域网，或者选中的服务器
                    if app.settings.useLAN != (tab == .lan) {
                        app.connectError = nil
                        app.selectServer(tab == .lan ? LANEndpoint.server : app.settings.selectedRelay.server)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: tab.symbol)
                            .font(.subheadline.weight(.semibold))
                        Text(tab.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1).minimumScaleFactor(0.8)
                    }
                    .foregroundStyle(active ? .white : Theme.sub)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .background {
                        if active {
                            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.gradient)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).stroke(Theme.stroke))
    }

    private var serverPicker: some View {
        Menu {
            Picker(L.t("settings_server"), selection: $app.settings.selectedServer) {
                ForEach(app.settings.servers) { relay in
                    let primary = relay.server == app.settings.server
                    let label = primary ? L.t("server_primary") : relay.name
                    Text(label.isEmpty ? relay.server : "\(label) · \(relay.server)").tag(primary ? "" : relay.server)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack {
                Label(app.settings.selectedRelay.label, systemImage: "server.rack").lineLimit(1)
                Spacer()
                Image(systemName: "chevron.up.chevron.down").font(.caption)
            }
            .frame(minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("\(L.t("settings_server")) · \(app.settings.selectedRelay.label)")
    }

    // ── 我的设备（默认首页） ──

    @ViewBuilder
    private var devicesHomeContent: some View {
        if let e = app.connectError, section == .devices {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.bad)
                Text(e).font(.footnote).foregroundStyle(Theme.text)
                Spacer()
                Button { app.connectError = nil } label: {
                    Image(systemName: "xmark").font(.caption).foregroundStyle(Theme.sub)
                }
            }
            .padding(12)
            .background(Theme.bad.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.bad.opacity(0.35)))
        }

        if !app.account.isSignedIn {
            AccountAuthCard(app: app)
        } else {
            cloudDevicesSection
        }

        let extraLocal = deduplicatedLocalDevices
        if !extraLocal.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(text: app.account.isSignedIn ? "其他最近连接" : L.t("my_devices"))
                ForEach(extraLocal) { d in
                    DeviceRow(app: app, device: d, connect: { connect(d.code, mode: $0) })
                        .contextMenu {
                            connectActions(d)
                            Button { newName = d.title; renaming = d } label: { Label(L.t("rename"), systemImage: "pencil") }
                            Button {
                                UIPasteboard.general.string = Code.format(d.code)
                                app.show(L.t("copied"))
                            } label: { Label(L.t("copy_code"), systemImage: "doc.on.doc") }
                            Button(role: .destructive) { deleting = d } label: { Label(L.t("delete"), systemImage: "trash") }
                        }
                }
            }
        }
    }

    private var visibleCloudDevices: [CloudAccountDevice] {
        cloudOnlineOnly ? app.account.devices.filter(\.online) : app.account.devices
    }

    private var cloudDevicesSection: some View {
        let onlineCount = app.account.devices.filter(\.online).count
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                HStack(spacing: 8) {
                    SectionTitle(text: "账号下设备（\(onlineCount)/\(app.account.devices.count)）")
                    Text("同账号免密")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.c3)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Theme.c3.opacity(0.14), in: Capsule())
                }
                Spacer()
                if !app.account.devices.isEmpty {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) { cloudOnlineOnly.toggle() }
                    } label: {
                        Text(cloudOnlineOnly ? "仅在线" : "全部")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(cloudOnlineOnly ? .white : Theme.sub)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(cloudOnlineOnly ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Theme.card), in: Capsule())
                            .overlay(Capsule().stroke(cloudOnlineOnly ? Color.clear : Theme.stroke))
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    Task { await app.account.refreshDevices() }
                } label: {
                    HStack(spacing: 4) {
                        if app.account.busy {
                            ProgressView().controlSize(.mini).tint(Theme.c3)
                        } else {
                            Image(systemName: "arrow.clockwise").font(.caption.weight(.semibold))
                        }
                        Text("刷新").font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(Theme.c3)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Theme.card, in: Capsule())
                    .overlay(Capsule().stroke(Theme.stroke))
                }
                .disabled(app.account.busy)
            }

            if let err = app.account.errorMessage, !err.isEmpty {
                Label(err, systemImage: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(Theme.warn)
            }

            if app.account.devices.isEmpty {
                Card(padding: 20) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("暂无在线设备", systemImage: "laptopcomputer")
                            .font(.headline)
                            .foregroundStyle(Theme.text)
                        Text("在你的 Mac 或 Windows 电脑上打开 Airhand 并登录同一账号，设备会自动出现在这里，点一下即可免协助码直连。")
                            .font(.subheadline)
                            .foregroundStyle(Theme.sub)
                    }
                }
            } else if visibleCloudDevices.isEmpty {
                Card(padding: 18) {
                    HStack {
                        Label("当前没有在线设备", systemImage: "moon.zzz")
                            .font(.subheadline)
                            .foregroundStyle(Theme.sub)
                        Spacer()
                        Button("查看全部") { cloudOnlineOnly = false }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.c3)
                    }
                }
            } else {
                VStack(spacing: 12) {
                    ForEach(visibleCloudDevices) { device in
                        CloudDeviceCardRow(
                            app: app,
                            device: device,
                            onConnect: { viewOnly in
                                app.selectServer(app.settings.server)
                                app.connect(code: device.controlCode, viewOnly: viewOnly,
                                            hostKey: device.hostKey, sameAccount: true)
                            },
                            onTerminal: {
                                app.selectServer(app.settings.server)
                                app.openTerminal(code: device.controlCode, hostKey: device.hostKey)
                            },
                            onWake: {
                                Task {
                                    let msg = await app.account.wake(device)
                                    app.show(msg)
                                }
                            },
                            onKick: {
                                Task {
                                    let msg = await app.account.kick(device)
                                    app.show(msg)
                                }
                            }
                        )
                    }
                }
            }
        }
    }

    private var deduplicatedLocalDevices: [SavedDevice] {
        let list = app.devices.devices(on: app.controller.address)
        // 云端设备走主服务器；选了别的服务器时，保存在那里的设备照常列出来
        guard app.account.isSignedIn, app.controller.address == app.settings.server else { return list }
        let cloudCodes = Set(app.account.devices.map(\.controlCode))
        let cloudKeys = Set(app.account.devices.map { $0.hostKey.lowercased() })
        return list.filter { local in
            if cloudCodes.contains(local.code) { return false }
            if let hk = local.hostKey?.lowercased(), !hk.isEmpty, cloudKeys.contains(hk) { return false }
            return true
        }
    }

    // ── 远程协助（控制码连接） ──

    private var assistHomeContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            codeCard
            Card(padding: 16) {
                HStack(spacing: 12) {
                    Image(systemName: "shield.lefthalf.filled")
                        .font(.title3)
                        .foregroundStyle(Theme.c3)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("协助他人设备")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.text)
                        Text("连接非本账号设备时，输入对方 6 位控制码，首次连接需核对对方页面显示的 6 位协助码。")
                            .font(.caption)
                            .foregroundStyle(Theme.sub)
                    }
                }
            }
        }
    }

    private var setupCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                Label(L.t("setup_server_title"), systemImage: "server.rack").font(.headline).foregroundStyle(Theme.text)
                Text(L.t("setup_server_body")).font(.subheadline).foregroundStyle(Theme.sub)
                Button(L.t("go_settings")) { app.tab = .settings }.buttonStyle(SecondaryButtonStyle(tint: Theme.c3))
            }
        }
    }

    private func cardName(_ name: String, server: String) -> String {
        if server == LANEndpoint.server { return "\(name) · \(L.t("lan_title"))" }
        return app.settings.relays.isEmpty ? name : "\(name) · \(app.settings.relay(server)?.label ?? server)"
    }

    private func liveCard(_ s: RemoteSession) -> some View {
        Button { app.showingSession = true } label: {
            HStack(spacing: 12) {
                DeviceIcon(os: s.os, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(cardName(s.hostName, server: s.server)).font(.headline).foregroundStyle(.white)
                    Text(L.t(s.viewOnly ? "view_only" : s.extensionSize != nil ? "extension_mode" : "session_live_card"))
                        .font(.caption).foregroundStyle(.white.opacity(0.85))
                }
                Spacer()
                Text("返回画面").font(.caption.weight(.bold)).foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Color.white.opacity(0.2), in: Capsule())
            }
            .padding(14)
            .background(Theme.gradient, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func terminalCard(_ t: TerminalSession) -> some View {
        Button { app.showTerminal(t) } label: {
            HStack(spacing: 12) {
                Image(systemName: "terminal").font(.title2).foregroundStyle(.white).frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(cardName(t.hostName, server: t.server)).font(.headline).foregroundStyle(.white)
                    Text(terminalStatus(t)).font(.caption).foregroundStyle(.white.opacity(0.8))
                }
                Spacer()
                Button { closingTerminal = t } label: {
                    Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.white.opacity(0.85))
                        .frame(width: 40, height: 40).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L.t("terminal_disconnect"))
            }
            .padding(14)
            .background(Theme.gradient, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func terminalStatus(_ t: TerminalSession) -> String {
        switch t.phase {
        case .ended: return L.t("session_ended")
        case .waitingHost, .reconnecting: return L.t("session_reconnecting")
        default: return L.t("terminal_live_card", t.tabs.count)
        }
    }

    // ── 控制码卡片 ──

    private var connecting: Bool { app.connectingCode != nil && app.connectingCode == Code.parse(digits) }
    private var connectingTerminal: Bool { Code.parse(digits).map { app.connectingTerminal($0) } ?? false }

    private var screenResolution: ExtensionResolution { .localScreen() }

    private func chosenSize(_ screen: ExtensionResolution) -> ExtensionResolution {
        if matchScreen { return screen.selecting(localOrientation, screen: screen) }
        let size = ExtensionResolution(width: Int(width) ?? 0, height: Int(height) ?? 0, follow: followCustom)
        return followCustom ? size.oriented(screen.landscape) : size
    }

    private func setCustom(_ size: ExtensionResolution) {
        width = String(size.width)
        height = String(size.height)
        followCustom = size.follow
        sizeError = false
    }

    private func presetTitle(_ size: ExtensionResolution, screen: ExtensionResolution) -> String {
        var text = "\(size.width) × \(size.height)"
        if size.width != size.height { text += " · " + L.t(size.landscape ? "extension_landscape" : "extension_portrait") }
        if size == screen.oriented(size.landscape) { text += " · " + L.t("extension_native") }
        return text
    }

    private var resolutionFields: some View {
        let screen = measuredScreen ?? screenResolution
        let size = chosenSize(screen)
        return VStack(alignment: .leading, spacing: 8) {
            Text(L.t("extension_resolution")).font(.subheadline.weight(.medium))
            Picker(L.t("extension_resolution"), selection: $matchScreen) {
                Text(L.t("extension_local")).tag(true)
                Text(L.t("extension_custom")).tag(false)
            }
            .pickerStyle(.segmented)
            .onChange(of: matchScreen) {
                if !matchScreen && width.isEmpty && height.isEmpty {
                    let local = screen.selecting(localOrientation, screen: screen)
                    setCustom(local.valid ? ExtensionResolution(width: local.width, height: local.height) : screen.presets.first ?? screen)
                }
                sizeError = false
            }
            if matchScreen {
                Text(verbatim: "\(size.width) × \(size.height) px").monospacedDigit().font(.footnote)
            } else {
                if !screen.presets.isEmpty {
                    Menu(L.t("extension_presets")) {
                        ForEach(screen.presets, id: \.self) { preset in
                            Button(presetTitle(preset, screen: screen)) { setCustom(preset) }
                        }
                    }
                }
                HStack(spacing: 12) {
                    dimension("extension_width", value: $width, shown: size.width, size: size)
                    dimension("extension_height", value: $height, shown: size.height, size: size)
                }
            }
            if size.valid && size.width != size.height {
                ExtensionOrientationPicker(selection: Binding(get: { size.orientation }, set: { mode in
                    if matchScreen { localOrientation = mode }
                    else { setCustom(size.selecting(mode, screen: screen)) }
                }))
            }
            ExtensionPositionPicker(selection: $position)
            Text(L.t(sizeError ? "extension_invalid" : "extension_off"))
                .font(.footnote).foregroundStyle(sizeError ? Theme.bad : Theme.sub)
        }
    }

    private func dimension(_ label: String, value: Binding<String>, shown: Int, size: ExtensionResolution) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L.t(label)).font(.caption)
            TextField(L.t(label), text: Binding(get: { followCustom ? String(shown) : value.wrappedValue }, set: { text in
                if followCustom { setCustom(ExtensionResolution(width: size.width, height: size.height)) }
                value.wrappedValue = text
                sizeError = false
            })).keyboardType(.numberPad).textFieldStyle(.roundedBorder)
        }
    }

    /// 连接方式（远程控制 / 仅观看 / 扩展屏 / 终端）和它要填的
    @ViewBuilder private var modeFields: some View {
        HStack(spacing: 8) {
            ForEach(ConnectMode.allCases, id: \.self) { compactModeChip($0) }
        }
        let mode = app.settings.codeMode
        if mode == .extend {
            resolutionFields
        } else if mode != .control {
            Text(L.t(mode == .viewOnly ? "view_only_hint" : "terminal_connect_hint"))
                .font(.footnote).foregroundStyle(Theme.sub).fixedSize(horizontal: false, vertical: true)
        }
    }

    // ── 局域网直连 ──

    private var lanTarget: String? { LANEndpoint.pasted(app.lanInput)?.address }

    @ViewBuilder private var lanHomeContent: some View {
        lanCard
        let saved = app.devices.devices(on: LANEndpoint.server)
        if !saved.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(text: L.t("my_devices"))
                ForEach(saved) { d in
                    DeviceRow(app: app, device: d, connect: { connect(d.code, mode: $0) })
                        .contextMenu {
                            connectActions(d)
                            Button { newName = d.title; renaming = d } label: { Label(L.t("rename"), systemImage: "pencil") }
                            Button {
                                UIPasteboard.general.string = d.code
                                app.show(L.t("copied"))
                            } label: { Label(L.t("lan_copy"), systemImage: "doc.on.doc") }
                            Button(role: .destructive) { deleting = d } label: { Label(L.t("delete"), systemImage: "trash") }
                        }
                }
            }
        }
    }

    private var lanCard: some View {
        let target = lanTarget
        let desktop = target != nil && app.connectingCode == target
        let terminal = target.map { app.connectingTerminal($0) } ?? false
        return Card(padding: 20) {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L.t("lan_title")).font(.title3.weight(.bold)).foregroundStyle(Theme.text)
                    Text(L.t("lan_hint")).font(.subheadline).foregroundStyle(Theme.sub).fixedSize(horizontal: false, vertical: true)
                }
                TextField(L.t("lan_address"), text: $app.lanInput, prompt: Text(verbatim: "192.168.1.2:4434"))
                    .keyboardType(.numbersAndPunctuation).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .font(.body.monospaced()).padding(12)
                    .background(Theme.cardHi, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .focused($addressFocused).submitLabel(.go)
                    .onSubmit { submitLAN() }
                    .onChange(of: app.lanInput) { app.connectError = nil }
                modeFields
                if let e = app.connectError {
                    Label(e, systemImage: "exclamationmark.circle.fill")
                        .font(.footnote).foregroundStyle(Theme.bad)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if app.lanAccess.denied { LANPermissionNote() }
                HStack(spacing: 10) {
                    PasteButton(payloadType: String.self) { strings in
                        let pasted = strings.lazy.compactMap { LANEndpoint.pasted($0) }.first
                        DispatchQueue.main.async {
                            if let pasted { app.prepareLAN(pasted) } else { app.connectError = L.t("lan_invalid") }
                        }
                    }
                    .labelStyle(.iconOnly)
                    .buttonBorderShape(.roundedRectangle(radius: 12))
                    .tint(Theme.cardHi)
                    Button {
                        addressFocused = false
                        scanning = true
                    } label: { Label(L.t("lan_scan"), systemImage: "qrcode.viewfinder").lineLimit(1).minimumScaleFactor(0.8) }
                        .buttonStyle(SecondaryButtonStyle())
                    Spacer(minLength: 0)
                    Button {
                        if terminal, let target, let t = app.terminal(onSelectedServer: target) {
                            app.closeTerminal(t)
                        } else if desktop {
                            app.closeSession()
                        } else {
                            submitLAN()
                        }
                    } label: {
                        if desktop || terminal {
                            ProgressView().tint(.white)
                        } else {
                            Text(L.t("connect")).font(.subheadline.weight(.semibold))
                        }
                    }
                    .accessibilityLabel(L.t(desktop || terminal ? "cancel" : "connect"))
                    .padding(.horizontal, 20)
                    .frame(height: 38)
                    .background(Theme.gradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .foregroundStyle(.white)
                    .opacity(app.lanInput.isEmpty ? 0.5 : 1)
                    .disabled(app.lanInput.isEmpty)
                }
            }
        }
    }

    private func submitLAN() {
        guard let target = lanTarget else {
            app.connectError = L.t("lan_invalid")
            return
        }
        addressFocused = false
        app.lanInput = target
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        connect(target, mode: app.settings.codeMode)
    }

    private var codeCard: some View {
        Card(padding: 20) {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L.t("connect_title")).font(.title3.weight(.bold)).foregroundStyle(Theme.text)
                    Text(L.t("connect_hint")).font(.subheadline).foregroundStyle(Theme.sub)
                }
                CodeBoxes(digits: digits, focused: focused, error: app.connectError != nil)
                    .contentShape(Rectangle())
                    .onTapGesture { focused = true }
                    .overlay {
                        TextField("", text: $digits)
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                            .focused($focused)
                            .opacity(0.01)
                            .onChange(of: digits) { _, v in onDigits(v) }
                    }
                modeFields
                if let e = app.connectError {
                    Label(e, systemImage: "exclamationmark.circle.fill")
                        .font(.footnote).foregroundStyle(Theme.bad)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                }
                HStack(spacing: 10) {
                    PasteButton(payloadType: String.self) { strings in
                        // 局域网地址只切过去填好，不从里面挑数字当控制码
                        if let endpoint = strings.lazy.compactMap({ LANEndpoint.pasted($0) }).first {
                            DispatchQueue.main.async { app.prepareLAN(endpoint) }
                            return
                        }
                        guard !strings.contains(where: LANEndpoint.resembles),
                               let code = strings.lazy.compactMap({ Code.find($0) }).first else {
                            DispatchQueue.main.async { app.show(L.t("connect_no_code_in_clipboard")) }
                            return
                        }
                        DispatchQueue.main.async { digits = code }
                    }
                    .labelStyle(.titleAndIcon)
                    .buttonBorderShape(.roundedRectangle(radius: 12))
                    .tint(Theme.cardHi)
                    Spacer()
                    if let code = Code.parse(digits) {
                        Button {
                            if connectingTerminal {
                                if let t = app.terminal(onSelectedServer: code) {
                                    app.closeTerminal(t)
                                } else {
                                    app.cancelTerminalRetry()
                                }
                            } else if connecting {
                                app.closeSession()
                            } else {
                                submit()
                            }
                        } label: {
                            if connecting || connectingTerminal {
                                ProgressView().tint(.white)
                            } else {
                                Text(L.t("connect")).font(.subheadline.weight(.semibold))
                            }
                        }
                        .padding(.horizontal, 20)
                        .frame(height: 38)
                        .background(Theme.gradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .foregroundStyle(.white)
                    }
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: app.connectError)
    }

    private func compactModeChip(_ mode: ConnectMode) -> some View {
        let primary = app.settings.codeMode == mode
        return Button {
            app.settings.codeMode = mode
        } label: {
            Text(L.t(mode.rawValue))
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .foregroundStyle(primary ? .white : Theme.sub)
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .background(primary ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Theme.cardHi),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(primary ? Color.clear : Theme.stroke))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(primary ? .isSelected : [])
    }

    private func onDigits(_ v: String) {
        if LANEndpoint.resembles(v) {
            digits = ""
            if let endpoint = LANEndpoint.pasted(v) { app.prepareLAN(endpoint) } else { app.connectError = L.t("lan_invalid") }
            return
        }
        let clean = String(v.filter { $0.isASCII && $0.isNumber }.prefix(6))
        if clean != v { digits = clean; return }
        // 上面清空输入框时留着刚给出的原因
        if !clean.isEmpty, app.connectError != nil { app.connectError = nil }
        if clean.count == 6 && app.settings.codeMode != .extend { submit() }
    }

    private func submit() {
        guard let code = Code.parse(digits) else {
            if digits.count == 6 { app.connectError = L.t("problem_invalid_code") }
            return
        }
        focused = false
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        connect(code, mode: app.settings.codeMode)
    }

    private func connect(_ code: String, mode: ConnectMode) {
        switch mode {
        case .control, .viewOnly:
            app.connect(code: code, viewOnly: mode == .viewOnly)
        case .terminal:
            app.openTerminal(code: code)
        case .extend:
            let screen = screenResolution
            // 从设备菜单打开、首页没选扩展屏时，不用表单里看不见的自定义尺寸
            var size = screen.selecting(.follow, screen: screen)
            if app.settings.codeMode == .extend {
                size = chosenSize(screen)
                size.position = position
            }
            guard size.valid else {
                sizeError = true
                app.show(L.t("extension_invalid"))
                return
            }
            app.connect(code: code, viewOnly: false, extensionSize: size)
        }
    }

    /// 已保存设备的长按菜单：只用这一次，不改首页的选择
    @ViewBuilder private func connectActions(_ d: SavedDevice) -> some View {
        if d.os != .ios {
            Button { connect(d.code, mode: .control) } label: { Label(L.t("control"), systemImage: ConnectMode.control.symbol) }
        }
        Button { connect(d.code, mode: .viewOnly) } label: { Label(L.t("view_only"), systemImage: ConnectMode.viewOnly.symbol) }
        if !d.os.isPhone {
            Button { connect(d.code, mode: .terminal) } label: { Label(L.t("terminal_open"), systemImage: ConnectMode.terminal.symbol) }
        }
        if d.os == .windows || d.os == .mac {
            Button { connect(d.code, mode: .extend) } label: { Label(L.t("extension_mode"), systemImage: ConnectMode.extend.symbol) }
        }
    }

    private func delete(_ d: SavedDevice) {
        if app.session?.deviceId == d.id { app.closeSession() }
        if let t = app.terminals.first(where: { $0.deviceId == d.id }) { app.closeTerminal(t) }
        app.devices.remove(d.id)
        app.show(L.t("device_deleted", d.title), action: L.t("undo")) { app.devices.restore(d) }
    }
}

/// 云端设备卡片（同账号免协助码一键直连）
private struct CloudDeviceCardRow: View {
    @Bindable var app: AppModel
    let device: CloudAccountDevice
    let onConnect: (Bool) -> Void
    let onTerminal: () -> Void
    let onWake: () -> Void
    let onKick: () -> Void

    private var osKind: OsKind { OsKind.of(device.os.isEmpty ? device.platform : device.os) }
    private var canConnect: Bool { device.online && device.controlCode.count == 6 }
    /// 云端设备都在主服务器上
    private var primary: Bool { app.controller.address == app.settings.server }
    private var connectingDesktop: Bool { primary && app.connectingCode == device.controlCode }
    private var connectingTerminal: Bool { primary && app.connectingTerminal(device.controlCode) }
    private var connecting: Bool { connectingDesktop || connectingTerminal }
    private var waitingDesktop: Bool {
        if let s = app.session, s.server == app.settings.server, s.code == device.controlCode, case .waitingHost = s.phase { return true }
        return false
    }
    private var waitingTerminal: TerminalSession? {
        app.terminals.first { t in
            guard t.server == app.settings.server, t.code == device.controlCode, !t.presented else { return false }
            if case .waitingHost = t.phase { return true }
            return false
        }
    }
    private var waiting: Bool { waitingDesktop || waitingTerminal != nil }

    private func cancelPending() {
        if let t = waitingTerminal ?? (connectingTerminal ? app.terminal(onSelectedServer: device.controlCode) : nil) {
            app.closeTerminal(t)
        } else if connectingTerminal {
            app.cancelTerminalRetry()
        } else {
            app.closeSession()
        }
    }

    var body: some View {
        HStack(spacing: 14) {
            Button {
                guard canConnect else { return }
                if connecting || waiting {
                    cancelPending()
                } else {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onConnect(false)
                }
            } label: {
                HStack(spacing: 14) {
                    ZStack(alignment: .bottomTrailing) {
                        DeviceIcon(os: osKind, size: 48)
                            .opacity(device.online ? 1 : 0.55)
                        Circle()
                            .fill(device.online ? Theme.good : Theme.faint)
                            .frame(width: 12, height: 12)
                            .overlay(Circle().stroke(Theme.card, lineWidth: 2))
                            .offset(x: 2, y: 2)
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text(device.displayName)
                                .font(.headline)
                                .foregroundStyle(device.online ? Theme.text : Theme.sub)
                                .lineLimit(1)
                            if device.locked && device.online {
                                Text("已锁屏")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Theme.warn)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Theme.warn.opacity(0.16), in: Capsule())
                            }
                        }

                        if waiting {
                            Text(L.t("device_waiting"))
                                .font(.caption)
                                .foregroundStyle(Theme.warn)
                        } else {
                            HStack(spacing: 6) {
                                Text(device.online ? (device.os.isEmpty ? device.platform : device.os) : "离线")
                                    .font(.caption)
                                    .foregroundStyle(device.online ? Theme.sub : Theme.faint)
                                    .lineLimit(1)
                                if device.online && device.controlCode.count == 6 {
                                    Text("·")
                                        .font(.caption)
                                        .foregroundStyle(Theme.faint)
                                    Text(Code.format(device.controlCode))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(Theme.faint)
                                }
                            }
                        }
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if connecting || waiting {
                Button {
                    cancelPending()
                } label: {
                    HStack(spacing: 6) {
                        if connecting { ProgressView().controlSize(.mini).tint(Theme.c3) }
                        Text(L.t("cancel"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.sub)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                    .background(Theme.cardHi, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Theme.stroke))
                }
                .buttonStyle(.plain)
            } else if canConnect {
                HStack(spacing: 8) {
                    if !osKind.isPhone {
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            onTerminal()
                        } label: {
                            Image(systemName: "terminal")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.c3)
                                .frame(width: 34, height: 34)
                                .background(Theme.cardHi, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Theme.stroke))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L.t("terminal_open"))
                    }

                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        onConnect(true)
                    } label: {
                        Image(systemName: "eye")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.sub)
                            .frame(width: 34, height: 34)
                            .background(Theme.cardHi, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Theme.stroke))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("仅观看")

                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        onConnect(false)
                    } label: {
                        Text("连接")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .frame(height: 34)
                            .background(Theme.gradient, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            } else if !device.macAddrs.isEmpty {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onWake()
                } label: {
                    Label("唤醒", systemImage: "power")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.c3)
                        .padding(.horizontal, 12)
                        .frame(height: 34)
                        .background(Theme.cardHi, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Theme.c3.opacity(0.35)))
                }
                .buttonStyle(.plain)
            } else {
                Text("离线")
                    .font(.caption)
                    .foregroundStyle(Theme.faint)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Theme.cardHi, in: Capsule())
            }
        }
        .padding(14)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .stroke(waiting ? Theme.warn.opacity(0.45) : (device.online ? Theme.c2.opacity(0.22) : Theme.stroke)))
        .contextMenu {
            if canConnect {
                Button { onConnect(false) } label: { Label("远程控制", systemImage: "display") }
                Button { onConnect(true) } label: { Label("仅观看模式", systemImage: "eye") }
                if !osKind.isPhone {
                    Button { onTerminal() } label: { Label("远程终端", systemImage: "terminal") }
                }
                Button {
                    UIPasteboard.general.string = Code.format(device.controlCode)
                    app.show(L.t("copied"))
                } label: { Label("复制控制码", systemImage: "doc.on.doc") }
                Divider()
                Button(role: .destructive) { onKick() } label: { Label("断开该设备的远程连接", systemImage: "bolt.slash") }
            }
            if !device.macAddrs.isEmpty {
                Button { onWake() } label: { Label("跨网段远程唤醒 (WoL)", systemImage: "power") }
            }
        }
    }
}

/// 6 个数字格子
struct CodeBoxes: View {
    let digits: String
    let focused: Bool
    let error: Bool

    var body: some View {
        HStack(spacing: 8) {
            ForEach(0..<6, id: \.self) { i in
                let ch = i < digits.count ? String(digits[digits.index(digits.startIndex, offsetBy: i)]) : ""
                let active = focused && i == min(digits.count, 5)
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Theme.cardHi)
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(error ? Theme.bad.opacity(0.8) : (active ? Theme.c2 : Theme.stroke), lineWidth: active || error ? 2 : 1)
                    Text(ch).font(.system(size: 26, weight: .semibold, design: .rounded)).monospacedDigit().foregroundStyle(Theme.text)
                    if active && ch.isEmpty {
                        RoundedRectangle(cornerRadius: 1).fill(Theme.c3).frame(width: 2, height: 24)
                            .modifier(Blink())
                    }
                }
                .frame(height: 58)
                if i == 2 { Spacer().frame(width: 6) }
            }
        }
    }
}

private struct Blink: ViewModifier {
    @State private var on = true
    func body(content: Content) -> some View {
        content.opacity(on ? 1 : 0).onAppear {
            withAnimation(.easeInOut(duration: 0.55).repeatForever()) { on = false }
        }
    }
}

/// 与服务器的连接状态
struct ServerPill: View {
    let app: AppModel
    var compact: Bool = false

    var body: some View {
        if app.controller.lan {
            StatusPill(color: Theme.c3, text: L.t("lan_tab"))
        } else {
            server
        }
    }

    @ViewBuilder private var server: some View {
        switch app.controller.server {
        case .connected: StatusPill(color: Theme.good, text: compact ? "在线" : L.t("server_online"))
        case .connecting: StatusPill(color: Theme.warn, text: compact ? "连接中" : L.t("server_connecting"), spinning: true)
        case .disconnected: StatusPill(color: Theme.bad, text: compact ? "离线" : L.t("server_offline"))
        }
    }
}

/// “其他最近连接”里的一行
struct DeviceRow: View {
    let app: AppModel
    let device: SavedDevice
    let connect: (ConnectMode) -> Void

    private var session: RemoteSession? { app.session?.deviceId == device.id ? app.session : nil }
    private var terminal: TerminalSession? { app.terminals.first(where: { $0.deviceId == device.id }) }

    private var terminalWaiting: Bool {
        if let terminal, !terminal.presented, case .waitingHost = terminal.phase { return true }
        return false
    }

    private var waiting: Bool {
        if case .waitingHost = session?.phase { return true }
        return terminalWaiting
    }

    private var connecting: Bool { app.connectingCode == device.code || app.connectingTerminal(device.code) }

    private var online: Bool? {
        guard !connecting, !waiting else { return nil }
        if case .reconnecting = session?.phase { return nil }
        if case .reconnecting = terminal?.phase { return nil }
        if case .waitingHost = terminal?.phase { return nil }
        return app.controller.deviceWatch.presence[device.id]
    }

    var body: some View {
        Button {
            if waiting { return }
            connect(device.defaultMode)
        } label: {
            HStack(spacing: 14) {
                DeviceIcon(os: device.os)
                    .overlay(alignment: .bottomTrailing) {
                        if let online {
                            Circle()
                                .fill(online ? Theme.good : Color.gray)
                                .frame(width: 13, height: 13)
                                .overlay(Circle().strokeBorder(Theme.card, lineWidth: 2))
                                .accessibilityHidden(true)
                                .allowsHitTesting(false)
                        }
                    }
                VStack(alignment: .leading, spacing: 3) {
                    Text(device.title).font(.headline).foregroundStyle(Theme.text).lineLimit(1)
                    if waiting {
                        Text(L.t("device_waiting")).font(.caption).foregroundStyle(Theme.warn)
                    } else {
                        Text([L.t(device.defaultMode.rawValue), Code.format(device.code), device.hostOs, relativeTime(device.lastConnected)]
                            .filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(Theme.sub).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if connecting {
                    ProgressView().tint(Theme.c3)
                } else if waiting {
                    Button(L.t("cancel")) {
                        if terminalWaiting, let terminal { app.closeTerminal(terminal) } else { app.closeSession() }
                    }
                    .buttonStyle(SecondaryButtonStyle(tint: Theme.sub))
                } else {
                    if !device.os.isPhone {
                        Button { connect(.terminal) } label: {
                            Image(systemName: "terminal").font(.body.weight(.semibold)).foregroundStyle(Theme.c3)
                                .frame(width: 40, height: 40).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L.t("terminal_open"))
                    }
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.faint)
                }
            }
            .padding(14)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(waiting ? Theme.warn.opacity(0.4) : Theme.stroke))
        }
        .buttonStyle(.plain)
        .accessibilityValue(Text(verbatim: online.map { L.t($0 ? "device_online" : "device_offline") } ?? ""))
    }
}

/// 输入协助码（连接非同账号设备、或对方身份变化时弹出）
struct PairingSheet: View {
    let app: AppModel
    let request: AppModel.PairingRequest
    @State private var code = ""
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text(L.t("pairing_title")).font(.title2.weight(.bold)).foregroundStyle(Theme.text)
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark.circle.fill").font(.title2).foregroundStyle(Theme.faint) }
            }
            Label(Messages.problem(request.problem, lan: request.server == LANEndpoint.server), systemImage: request.problem.kind == "hostKeyChanged" ? "exclamationmark.shield.fill" : "lock.shield.fill")
                .font(.subheadline)
                .foregroundStyle(request.problem.kind == "pairingRequired" ? Theme.sub : Theme.warn)
                .fixedSize(horizontal: false, vertical: true)
            CodeBoxes(digits: code, focused: focused, error: false)
                .contentShape(Rectangle())
                .onTapGesture { focused = true }
                .overlay {
                    TextField("", text: $code).keyboardType(.numberPad).textContentType(.oneTimeCode).focused($focused).opacity(0.01)
                        .onChange(of: code) { _, v in
                            let c = String(v.filter { $0.isASCII && $0.isNumber }.prefix(6))
                            if c != v { code = c } else if c.count == 6 { submit() }
                        }
                }
            Text(L.t(request.server == LANEndpoint.server ? "lan_pairing_hint" : "pairing_hint")).font(.footnote).foregroundStyle(Theme.sub)
            Button(L.t("connect")) { submit() }
                .buttonStyle(PrimaryButtonStyle(enabled: code.count == 6))
                .disabled(code.count != 6)
            Spacer()
        }
        .padding(24)
        .background(Theme.bg.ignoresSafeArea())
        .onAppear { focused = true }
    }

    private func submit() {
        guard code.count == 6, request.server == app.controller.address else { return }
        dismiss()
        if request.terminal {
            app.openTerminal(code: request.code, pairing: code, hostKey: request.hostKey)
        } else {
            app.connect(code: request.code, pairing: code, viewOnly: request.viewOnly,
                        extensionSize: request.extensionSize, hostKey: request.hostKey)
        }
    }
}
