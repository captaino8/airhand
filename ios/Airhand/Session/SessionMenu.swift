import SwiftUI
import UIKit

struct SessionMenuActions {
    var closeMenu: () -> Void
    var keyboard: () -> Void
    var unlock: (() -> Void)? = nil
    var toggleVirtualMouse: (() -> Void)? = nil
    var toggleScrollBar: (() -> Void)? = nil
    var togglePiP: (() -> Void)? = nil
    var toggleLoupe: (() -> Void)? = nil
    var setZoom: ((CGFloat) -> Void)? = nil
    var fit: () -> Void
    var rotate: (() -> Void)?
    var files: () -> Void
    var photos: (() -> Void)? = nil
    var browseFiles: (() -> Void)? = nil
    var refreshFrame: (() -> Void)? = nil
    var lockRemote: (() -> Void)? = nil
    var mode: (String) -> Void
    var editGame: (GameLayout) -> Void
    var tips: () -> Void
    var disconnect: () -> Void
    var minimize: () -> Void
}

/// 远程画面的菜单（从画面边上的圆钮打开）：顶部是对方和连接信息，下面是常用操作和几个子页面
struct SessionMenu: View {
    let app: AppModel
    @Bindable var session: RemoteSession
    let ui: SessionUIState
    let actions: SessionMenuActions

    private var computer: Bool { !session.os.isPhone }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    if let locked = session.viewOnlyLocked {
                        Toggle(isOn: Binding(get: { session.viewOnly }, set: session.setViewOnly)) {
                            VStack(alignment: .leading, spacing: 4) {
                                Label(L.t("view_only"), systemImage: "eye")
                                Text(locked ? session.viewOnlyLabel : L.t("view_only_hint"))
                                    .font(.footnote).foregroundStyle(Theme.sub)
                            }
                        }
                        .disabled(locked || session.viewOnlyPending || session.phase != .live)
                    }
                    tiles
                    if let setZoom = actions.setZoom {
                        HStack(spacing: 8) {
                            Text("快速缩放")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.sub)
                            Spacer(minLength: 4)
                            ForEach([(CGFloat(1.0), "适应"), (CGFloat(1.5), "150%"), (CGFloat(2.2), "220%")], id: \.1) { scale, title in
                                let active = abs(ui.zoomScale - scale) < 0.15
                                Button {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    setZoom(scale)
                                } label: {
                                    Text(title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(active ? .white : Theme.text)
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 6)
                                        .background(active ? Theme.c2 : Theme.card, in: Capsule())
                                        .overlay(Capsule().stroke(active ? Theme.c3.opacity(0.6) : Theme.stroke, lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.stroke, lineWidth: 1))
                    }
                    if computer && !session.viewOnly {
                        scrollQuickCard
                    }
                    if let size = session.extensionSize, session.extensionState == .on {
                        VStack(alignment: .leading, spacing: 8) {
                            if session.extensionPositionSupported {
                                ExtensionPositionPicker(selection: Binding(
                                    get: { size.position }, set: session.setExtensionPosition
                                ))
                                .disabled(session.extensionShared || session.phase != .live)
                            }
                            if session.extensionRotatable {
                                Text("\(L.t("extension_orientation")) · \(size.width) × \(size.height) px").font(.subheadline)
                                ExtensionOrientationPicker(selection: Binding(
                                    get: { size.orientation }, set: session.setExtensionOrientation
                                ))
                            }
                            if session.extensionShared || !session.extensionPositionSupported {
                                Text(L.t(session.extensionShared ? "extension_shared" : "extension_update"))
                                    .font(.footnote).foregroundStyle(Theme.sub)
                            }
                        }
                    }
                    pages
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle(session.hostName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: actions.closeMenu) {
                        Label(L.t("menu_return"), systemImage: "xmark")
                    }
                    .labelStyle(.iconOnly)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    // ── 顶部 ──

    @State private var showRouteHelp = false

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                DeviceIcon(os: session.os, size: 46)
                VStack(alignment: .leading, spacing: 6) {
                    if let s = session.stats {
                        HStack(spacing: 6) {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(s.direct ? Theme.good : Theme.c3)
                                    .frame(width: 7, height: 7)
                                Text(session.server == LANEndpoint.server ? L.t("lan_title") : s.direct ? "P2P 直连" : "中继 Relay")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background((s.direct ? Theme.good : Theme.c2).opacity(0.22), in: Capsule())

                            if let r = s.rttMs {
                                Text("\(Int(r.rounded())) ms")
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(r < 35 ? Theme.good : (r < 85 ? Theme.c3 : Theme.warn))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.white.opacity(0.08), in: Capsule())
                            }
                            if let e = session.encoder {
                                Text(e.codec.short)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Theme.sub)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.white.opacity(0.08), in: Capsule())
                            }
                        }
                    }
                    Text(statsLine).font(.caption).foregroundStyle(Theme.sub).lineLimit(2)
                    if let stats = session.stats, let details = routeDetails(stats) {
                        HStack(spacing: 6) {
                            Text(details).font(.caption).foregroundStyle(Theme.sub)
                            if ["punchFailed", "handshakeFailed", "noAnswer"].contains(stats.routeState) {
                                Button {
                                    withAnimation(.easeInOut(duration: 0.2)) { showRouteHelp.toggle() }
                                } label: {
                                    Label(showRouteHelp ? "收起排查" : "排查原因", systemImage: "questionmark.circle")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Theme.c3)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    if session.phase == .live, let code = session.safety {
                        SafetyCodeButton(code: code, remote: session.os).id(code)
                    }
                }
                Spacer(minLength: 0)
            }

            if showRouteHelp, let stats = session.stats, ["punchFailed", "handshakeFailed", "noAnswer"].contains(stats.routeState) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("为何未能建立 P2P 直连？")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                    Text("1. 请确认 iOS「设置 → 隐私与安全性 → 本地网络 → Airhand」已开启（同局域网直连必需）。\n2. 开启代理 VPN 或 WireGuard 隧道时，UDP 探测包会被重定向，关闭后即可恢复局域网直连。\n3. 4G/5G 蜂窝网络对称 NAT 会阻断 IPv4 打洞，当前已自动无缝走低延迟中继。")
                        .font(.caption2)
                        .foregroundStyle(Theme.sub)
                        .fixedSize(horizontal: false, vertical: true)
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        Button {
                            UIApplication.shared.open(url)
                        } label: {
                            Label("打开 iOS 系统设置检查本地网络权限", systemImage: "gear")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Theme.c3)
                                .padding(.top, 2)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.1), lineWidth: 1))
            }
        }
    }

    private func routeDetails(_ s: Stats) -> String? {
        var parts: [String] = []
        switch s.routeState {
        case "waiting", "punching": parts.append(L.t("route_trying"))
        case "punchFailed": parts.append(L.t("route_punch_failed"))
        case "handshakeFailed": parts.append(L.t("route_handshake_failed"))
        case "relayFaster": parts.append(L.t("route_relay_faster"))
        case "measuring", "standby": parts.append(L.t("route_standby"))
        case "lost": parts.append(L.t("route_lost"))
        case "relayOnly": parts.append(L.t("route_relayOnly"))
        case "noAnswer", "unavailable": parts.append(L.t("route_unavailable"))
        default: break
        }
        if let family = s.family { parts.append("IPv\(family)") }
        if let ms = s.directMs { parts.append(L.t("path_direct") + String(format: " %.1f ms", ms)) }
        if let ms = s.relayMs { parts.append(L.t("path_relayed") + String(format: " %.1f ms", ms)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var statsLine: String {
        var parts: [String] = []
        if session.viewOnly { parts.append(L.t("view_only")) }
        if session.extensionSize != nil { parts.append(L.t("extension_mode")) }
        if let e = session.encoder { parts.append(e.codec.short) }
        if let s = session.stats {
            parts.append("\(Int(s.fps.rounded())) fps")
            if let r = s.rttMs { parts.append(L.t("latency_ms", Int(r.rounded()))) }
            parts.append(s.kbps >= 1000 ? String(format: "%.1f Mbps", s.kbps / 1000) : "\(Int(s.kbps)) kbps")
            if s.width > 0 { parts.append("\(s.width)×\(s.height)") }
            parts.append(s.direct ? L.t("path_direct") : L.t("path_relayed"))
        }
        return parts.isEmpty ? (session.hostOs.isEmpty ? Code.format(session.code) : session.hostOs) : parts.joined(separator: " · ")
    }

    // ── 常用操作 ──

    private var tiles: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 10)], spacing: 10) {
            if !session.viewOnly {
                tile("keyboard", L.t("menu_keyboard")) { actions.keyboard() }
            }
            if let unlock = actions.unlock {
                tile("lock.open.fill", "锁屏解锁", tint: Theme.warn) { unlock() }
            }
            if let toggleMouse = actions.toggleVirtualMouse {
                tile("computermouse.fill", "悬浮鼠标", on: ui.virtualMouseOn) { toggleMouse() }
            }
            if let toggleScroll = actions.toggleScrollBar {
                tile("arrow.up.arrow.down.circle.fill", "单指滚轮条", on: ui.edgeScrollBarOn) { toggleScroll() }
            }
            if let togglePiP = actions.togglePiP {
                tile("pip.enter", session.pipActive ? "退出小窗" : "小窗监看", on: session.pipActive) { togglePiP() }
            }
            if let toggleLoupe = actions.toggleLoupe {
                tile("scope", "精准放大镜", on: app.settings.precisionLoupe) { toggleLoupe() }
            }
            tile(session.audioOn ? "speaker.wave.2.fill" : "speaker.slash", L.t("menu_sound"), on: session.audioOn) {
                session.setAudio(!session.audioOn)
            }
            if let st = session.micState, !session.viewOnly {
                tile(session.micOn ? "mic.fill" : "mic.slash", L.t("menu_mic"), on: session.micOn, dim: st != "ready" && !session.micOn) {
                    session.setMic(!session.micOn)
                }
            }
            if computer && !session.viewOnly {
                tile(ui.effectiveMode == "touch" ? "hand.point.up.left" : "rectangle.and.hand.point.up.left",
                     ui.effectiveMode == "touch" ? L.t("mode_touch") : L.t("mode_trackpad")) {
                    actions.mode(ui.effectiveMode == "touch" ? "trackpad" : "touch")
                }
                tile(session.mouseLock ? "lock.fill" : "lock.open", L.t("menu_mouse_lock"), on: session.mouseLock) {
                    session.mouseLock.toggle()
                }
            }
            tile("arrow.down.right.and.arrow.up.left", L.t("menu_fit")) { actions.fit() }
            if let r = actions.rotate { tile("rotate.right", L.t("menu_rotate"), action: r) }
            if let browse = actions.browseFiles {
                tile("folder.fill", "远程文件") { browse() }
            }
            if !session.viewOnly {
                tile("doc.badge.arrow.up", L.t("menu_files")) { actions.files() }
            }
            if let photos = actions.photos {
                tile("photo.on.rectangle.angled", "发照片") { photos() }
            }
            if let refresh = actions.refreshFrame {
                tile("arrow.clockwise.circle", "刷新画面") { refresh() }
            }
            if let lock = actions.lockRemote {
                tile("lock.shield", "锁定电脑") { lock() }
            }
            if !session.viewOnly { tile("hand.raised", L.t("menu_help")) { actions.tips() } }
            tile("rectangle.portrait.and.arrow.forward", L.t("menu_minimize")) { actions.minimize() }
            tile("xmark.circle.fill", L.t("disconnect"), tint: Theme.bad) { actions.disconnect() }
        }
    }

    private func tile(_ icon: String, _ title: String, on: Bool = false, dim: Bool = false, tint: Color = Theme.text,
                      action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            VStack(spacing: 8) {
                Image(systemName: icon).font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(on ? .white : tint)
                Text(title).font(.caption.weight(.medium)).foregroundStyle(on ? .white : Theme.sub).lineLimit(1).minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity, minHeight: 74)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(on ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Theme.card))
            }
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.stroke))
            .opacity(dim ? 0.5 : 1)
        }
        .buttonStyle(.plain)
    }

    private var scrollQuickCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("滚轮方向与手感", systemImage: "arrow.up.arrow.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.sub)
                Spacer()
                Text(app.settings.naturalScroll ? "Mac 自然滚动" : "Windows 传统滚轮")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Theme.c3)
            }
            Picker("滚动方向", selection: Binding(
                get: { app.settings.naturalScroll },
                set: { app.settings.naturalScroll = $0 }
            )) {
                Text("Mac 自然滚动").tag(true)
                Text("Windows 传统滚轮").tag(false)
            }
            .pickerStyle(.segmented)

            HStack(spacing: 6) {
                Text("灵敏度").font(.caption).foregroundStyle(Theme.sub)
                Spacer()
                ForEach([(0.7, "细腻"), (1.0, "标准"), (1.6, "快速")], id: \.0) { val, label in
                    let on = abs(app.settings.scrollSpeed - val) < 0.05
                    Button(label) {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        app.settings.scrollSpeed = val
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(on ? .white : Theme.sub)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(on ? Theme.c2 : Color.white.opacity(0.08), in: Capsule())
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.stroke))
    }

    // ── 子页面 ──

    private var pages: some View {
        VStack(spacing: 0) {
            if !session.viewOnly {
                NavigationLink { ShortcutsPage(session: session) } label: { row("command", L.t("menu_shortcuts")) }
                Divider().overlay(Theme.stroke).padding(.leading, 50)
            }
            NavigationLink { QualityPage(app: app, session: session) } label: {
                row("sparkles.tv", session.virtualDisplay != nil ? "画质与分辨率" : L.t("menu_quality"), value: qualitySummary)
            }
            if !session.viewOnly {
                Divider().overlay(Theme.stroke).padding(.leading, 50)
                NavigationLink { ClipboardPage(app: app, session: session, ui: ui) } label: { row("doc.on.clipboard", L.t("menu_clipboard")) }
            }
            if session.displays.count > 1 && session.extensionSize == nil {
                Divider().overlay(Theme.stroke).padding(.leading, 50)
                NavigationLink { DisplaysPage(session: session) } label: {
                    row("display.2", L.t("menu_displays"))
                }
            }
            if session.hostMute != nil, !session.viewOnly {
                Divider().overlay(Theme.stroke).padding(.leading, 50)
                Toggle(isOn: Binding(get: { session.hostMute == true }, set: { session.setHostMute($0) })) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L.t("host_mute")).foregroundStyle(Theme.text)
                        Text(L.t(session.hostMuteFailed ? "host_mute_failed" : "host_mute_desc"))
                            .font(.footnote).foregroundStyle(Theme.sub)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
            }
            // 防窥模式：对方（Windows、Mac）说了它的状态才有；点开是开关和说明（开不了时写着为什么）
            if let p = session.privacyState, !session.viewOnly {
                Divider().overlay(Theme.stroke).padding(.leading, 50)
                NavigationLink { PrivacyPage(session: session) } label: {
                    row(p.active ? "lock.shield.fill" : "lock.shield", L.t("privacy_toggle"), value: L.t(p.active ? "on" : "off"))
                }
            }
            // 手柄：对方说了它能不能接才有；点开是开关、现在怎么样、这里用过的手柄
            if let g = session.gamepadState, !session.viewOnly {
                Divider().overlay(Theme.stroke).padding(.leading, 50)
                NavigationLink { GamepadPage(session: session) } label: {
                    row("gamecontroller.fill", L.t("gamepads"), value: L.t(session.gamepadEnabled && g == .ready ? "on" : "off"))
                }
            }
            if computer && !session.viewOnly {
                Divider().overlay(Theme.stroke).padding(.leading, 50)
                NavigationLink { GamePage(app: app, session: session, edit: actions.editGame) } label: {
                    row("gamecontroller", L.t("menu_game"), value: app.games.pref(session.deviceId).enabled ? L.t("on") : L.t("off"))
                }
            }
        }
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Theme.stroke))
    }

    private var qualitySummary: String {
        let ignoreMax = session.virtualDisplay != nil
        let presetLabel = Preset.match(session.quality, ignoreMaxShort: ignoreMax).map { L.t("preset_\($0.rawValue)") }
            ?? "\(session.quality.fps)fps · \(max(1, session.quality.kbps / 1000))M"
        if let vd = session.virtualDisplay, vd.width > 0, vd.height > 0 {
            return "\(presetLabel) · \(vd.width)×\(vd.height)"
        }
        return presetLabel
    }

    private func row(_ icon: String, _ title: String, value: String? = nil) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.c3).frame(width: 24)
            Text(title).foregroundStyle(Theme.text)
            Spacer()
            if let value { Text(value).foregroundStyle(Theme.sub).font(.subheadline) }
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.faint)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 52)
        .contentShape(Rectangle())
    }
}

/// 只显示本端算出的数字，不能把本机的安全码再画到对方一侧，让人误以为已经核对过。
private struct SafetyCodeButton: View {
    let code: String
    let remote: OsKind
    @State private var showingHelp = false

    var body: some View {
        Button { showingHelp = true } label: {
            HStack(spacing: 6) {
                Label(L.t("session_safety", code), systemImage: "shield")
                Image(systemName: "info.circle").accessibilityHidden(true)
            }
            .font(.footnote.weight(.medium)).monospacedDigit()
            .foregroundStyle(Theme.c3)
            .frame(minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityHint(L.t("safety_title"))
        .sheet(isPresented: $showingHelp) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        Text(L.t("safety_intro"))
                        Card {
                            VStack(spacing: 14) {
                                diagram
                                Text(L.t("safety_relay")).font(.footnote).foregroundStyle(Theme.sub)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        Text(L.t("safety_check"))
                        Label(L.t("safety_match"), systemImage: "checkmark.circle.fill").foregroundStyle(Theme.good)
                        Label(L.t("safety_mismatch"), systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.warn)
                    }
                    .padding(20)
                    .frame(maxWidth: 560)
                }
                .background(Theme.bg.ignoresSafeArea())
                .navigationTitle(L.t("safety_title"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L.t("done")) { showingHelp = false }
                    }
                }
            }
            .preferredColorScheme(.dark)
        }
    }

    private var diagram: some View {
        let local = device(UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone", "settings_this_device", code)
        let peer = device(remote.symbol, "safety_peer", L.t("safety_read_peer"))
        let lock = Label(L.t("safety_encrypted"), systemImage: "lock.fill").font(.caption).foregroundStyle(Theme.good)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) { local; lock; peer }.fixedSize(horizontal: true, vertical: false)
            VStack(spacing: 16) { local; lock; peer }
        }
    }

    private func device(_ icon: String, _ title: String, _ detail: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon).font(.title).foregroundStyle(Theme.c3).accessibilityHidden(true)
            Text(L.t(title)).font(.caption).foregroundStyle(Theme.sub)
            Text(detail).font(.headline).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }
}

// ───────────────────────────── 快捷键 ─────────────────────────────

/// 快捷键页：控制手机时是对方支持的系统操作；控制电脑时是按对方系统的快捷键，可以添加、改（铅笔）、
/// 点“编辑”后拖动排序、删自己加的。和键盘的快捷键面板是同一份列表（`ShortcutStore`）
struct ShortcutsPage: View {
    let session: RemoteSession
    @Environment(\.dismiss) private var dismiss
    @State private var editor: SavedShortcut?

    var body: some View {
        let os = session.os
        let store = ShortcutStore.shared
        let shortcuts = store.list(for: os)
        let editable = ShortcutProfiles.supports(os)
        List {
            if let actions = session.hello?.actions, !actions.isEmpty {
                Section {
                    ForEach(actions, id: \.self) { a in
                        Button(L.t("action_\(a.rawValue)")) {
                            session.system(a)
                            dismiss()
                        }
                    }
                }
            }
            if editable {
                Section {
                    ForEach(shortcuts) { item in
                        HStack {
                            Button(item.label()) {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                session.input(Input.chord(item.codes))
                            }
                            Spacer()
                            Button { editor = item } label: { Image(systemName: "pencil") }
                                .buttonStyle(.borderless)
                                .accessibilityLabel(L.t("shortcut_edit"))
                        }
                        .deleteDisabled(!item.isCustom)
                    }
                    .onMove { source, destination in
                        var items = shortcuts
                        items.move(fromOffsets: source, toOffset: destination)
                        store.save(items, for: os)
                    }
                    .onDelete { offsets in
                        var items = shortcuts
                        items.remove(atOffsets: IndexSet(offsets.filter { shortcuts[$0].isCustom }))
                        store.save(items, for: os)
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
        .navigationTitle(L.t("menu_shortcuts"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if editable {
                    EditButton()
                    Button { editor = SavedShortcut.custom() } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel(L.t("shortcut_add"))
                }
            }
        }
        .sheet(item: $editor) { item in
            ShortcutEditor(shortcut: item, os: os) { changed in store.upsert(changed, for: os) }
        }
    }
}

// ───────────────────────────── 画质与分辨率（统一控制面板） ─────────────────────────────

private struct CuratedResolution: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let width: Int
    let height: Int
    let follow: Bool

    static let presets: [CuratedResolution] = [
        .init(id: "1080p", title: "1080p", subtitle: "1920×1080", width: 1920, height: 1080, follow: false),
        .init(id: "2k", title: "2K 高清", subtitle: "2560×1440", width: 2560, height: 1440, follow: false),
        .init(id: "retina1610", title: "16:10", subtitle: "2560×1600", width: 2560, height: 1600, follow: false),
        .init(id: "mbp", title: "MacBook", subtitle: "2880×1800", width: 2880, height: 1800, follow: false),
        .init(id: "4k", title: "4K 超清", subtitle: "3840×2160", width: 3840, height: 2160, follow: false),
        .init(id: "5k", title: "5K Retina", subtitle: "5120×2880", width: 5120, height: 2880, follow: false),
    ]
}

struct QualityPage: View {
    let app: AppModel
    let session: RemoteSession
    @State private var screen = ExtensionResolution.localScreen()
    @State private var winScale: Int = 0
    @State private var showAdvanced = false
    @State private var draftBitrateMbps: Double = 14
    @State private var draggingBitrate = false

    private let fpsOptions = [30, 60, 90, 120, 144]
    private let quickBitrates = [8000, 14000, 30000, 50000]
    private var hasHostResolution: Bool { session.virtualDisplay != nil && session.extensionSize == nil && !session.viewOnly }

    private var liveSummary: String {
        var parts: [String] = []
        if let e = session.encoder {
            parts.append("\(e.width)×\(e.height)")
        } else if let vs = session.videoSize, vs.width > 0, vs.height > 0 {
            parts.append("\(Int(vs.width))×\(Int(vs.height))")
        } else if let vd = session.virtualDisplay, vd.width > 0 {
            parts.append("\(vd.width)×\(vd.height)")
        }
        if let s = session.stats {
            parts.append("\(Int(s.fps.rounded()))fps")
            parts.append(s.kbps >= 1000 ? String(format: "%.1fM", s.kbps / 1000) : "\(Int(s.kbps))k")
            if let rtt = s.rttMs { parts.append("\(Int(rtt.rounded()))ms") }
        } else {
            parts.append("\(session.quality.fps)fps")
            parts.append("\(max(1, session.quality.kbps / 1000))M")
        }
        if let e = session.encoder { parts.append(e.codec.short) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                liveStatusPill
                clarityStrip
                fpsStrip
                if session.extensionSize == nil { streamStrip }
                if let vd = session.virtualDisplay, session.extensionSize == nil, !session.viewOnly {
                    resolutionSection(vd)
                }
                advancedDisclosure
            }
            .padding(16)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(hasHostResolution ? "画质与分辨率" : L.t("menu_quality"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .onAppear {
            if let vd = session.virtualDisplay { winScale = vd.scale }
            draftBitrateMbps = Double(max(1000, min(100_000, session.quality.kbps))) / 1000.0
        }
        .onChange(of: session.quality.kbps) { _, newKbps in
            if !draggingBitrate {
                draftBitrateMbps = Double(max(1000, min(100_000, newKbps))) / 1000.0
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in screen = .localScreen() }
    }

    private var liveStatusPill: some View {
        HStack(spacing: 8) {
            Circle().fill(Theme.good).frame(width: 7, height: 7)
            Text(liveSummary)
                .font(.caption.weight(.medium)).monospacedDigit()
                .foregroundStyle(Theme.text)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(app.account.isSignedIn ? "已同步账号" : "已记住本机")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Theme.c3)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Theme.c2.opacity(0.22), in: Capsule())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.stroke))
    }

    /// 首屏 1 行紧凑清晰度分段胶囊（省流 / 流畅 / 高清 / 超清 / 原画）
    private var clarityStrip: some View {
        let activePreset = Preset.match(session.quality, ignoreMaxShort: hasHostResolution)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionTitle(text: "清晰度模式")
                Spacer()
                Text(activePreset.map { L.t("preset_\($0.rawValue)_desc") } ?? "自定义参数")
                    .font(.caption2)
                    .foregroundStyle(Theme.sub)
                    .lineLimit(1)
            }
            HStack(spacing: 6) {
                ForEach(Preset.allCases) { p in
                    let active = activePreset == p
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        var q = p.quality(session.quality.codec, preserveNativeResolution: hasHostResolution)
                        // 主机分辨率可调时，画质预设只改帧率和码率，不改传输尺寸的选择。
                        if hasHostResolution { q.autoResolution = session.quality.autoResolution }
                        session.setQuality(q)
                        app.settings.preset = p.rawValue
                    } label: {
                        Text(L.t("preset_\(p.rawValue)"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(active ? .white : Theme.text)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .background(
                                active ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Theme.card),
                                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .stroke(active ? Color.clear : Theme.stroke)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// 传输尺寸，和远端显示器的分辨率无关。扩展屏总是按自己的尺寸传。
    private var streamStrip: some View {
        let shorts = [720, 1080, 1440, 2160]
        let q = session.quality
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                SectionTitle(text: L.t("stream_resolution"))
                Spacer()
                Picker(L.t("stream_resolution"), selection: Binding(
                    get: { q.autoResolution ? -1 : q.maxShort },
                    set: { n in session.setQuality(n < 0 ? q.automatic(hostResolution: hasHostResolution) : q.fixed(n)) }
                )) {
                    Text(L.t("stream_auto")).tag(-1)
                    ForEach(shorts, id: \.self) { n in Text(verbatim: "\(n)p").tag(n) }
                    if !q.autoResolution, q.maxShort != 0, !shorts.contains(q.maxShort) {
                        Text(verbatim: "\(q.maxShort)p").tag(q.maxShort)
                    }
                    Text(L.t("stream_native")).tag(0)
                }
                .pickerStyle(.menu)
            }
            Text(L.t("stream_auto_hint")).font(.caption2).foregroundStyle(Theme.sub)
        }
    }

    private var fpsStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionTitle(text: "帧率上限")
                Spacer()
                Text("\(session.quality.fps) FPS")
                    .font(.caption.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(Theme.c3)
            }
            HStack(spacing: 6) {
                ForEach(fpsOptions, id: \.self) { fps in
                    let active = session.quality.fps == fps
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        var q = session.quality
                        q.fps = fps
                        session.setQuality(q)
                    } label: {
                        Text("\(fps)")
                            .font(.caption.weight(.semibold)).monospacedDigit()
                            .foregroundStyle(active ? .white : Theme.text)
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .background(
                                active ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Theme.card),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(active ? Color.clear : Theme.stroke)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func resolutionSection(_ vd: VirtualDisplayStatus) -> some View {
        let followActive = vd.size.follow
        let defaultActive = !vd.size.follow && !vd.size.valid
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionTitle(text: "远端分辨率")
                Spacer()
                if vd.state == "applying" {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini).tint(Theme.c3)
                        Text("切换中…").font(.caption2).foregroundStyle(Theme.c3)
                    }
                } else if vd.width > 0, vd.height > 0 {
                    Text("\(vd.width)×\(vd.height)" + (vd.actualScale > 0 ? " · \(vd.actualScale)%" : ""))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(vd.state == "failed" ? Theme.bad : Theme.good)
                }
            }

            HStack(spacing: 8) {
                resolutionModeButton(
                    title: "适配手机屏幕",
                    subtitle: "\(screen.width)×\(screen.height)",
                    active: followActive,
                    disabled: !vd.editable
                ) {
                    applyResolution(CuratedResolution(id: "follow", title: "", subtitle: "", width: 0, height: 0, follow: true), vd: vd)
                }
                resolutionModeButton(
                    title: "主机原始分辨率",
                    subtitle: "恢复主机默认",
                    active: defaultActive,
                    disabled: !vd.editable
                ) {
                    applyResolution(CuratedResolution(id: "default", title: "", subtitle: "", width: 0, height: 0, follow: false), vd: vd)
                }
            }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                ForEach(CuratedResolution.presets) { item in
                    let active = isResolutionActive(item, vd: vd)
                    Button {
                        applyResolution(item, vd: vd)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(active ? .white : Theme.text)
                                Text(item.subtitle)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(active ? .white.opacity(0.82) : Theme.sub)
                            }
                            Spacer()
                            if active {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.white)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(
                            active ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Theme.card),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(active ? Color.clear : Theme.stroke)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!vd.editable)
                    .opacity(vd.editable ? 1 : 0.55)
                }
            }

            if session.os == .windows {
                Card(padding: 10) {
                    HStack {
                        Text(L.t("virtual_scale")).font(.caption.weight(.medium)).foregroundStyle(Theme.text)
                        Spacer()
                        Picker(L.t("virtual_scale"), selection: $winScale) {
                            Text(L.t("virtual_primary")).tag(0)
                            Text(L.t("virtual_recommended")).tag(1)
                            ForEach([100, 125, 150, 175, 200], id: \.self) { n in Text("\(n)%").tag(n) }
                        }
                        .pickerStyle(.menu)
                        .onChange(of: winScale) { _, newVal in
                            if vd.editable {
                                session.configureVirtualDisplay(vd.size, scale: newVal)
                            }
                        }
                    }
                }
            }

            if vd.state == "failed" {
                Text(L.t("virtual_failed")).font(.caption).foregroundStyle(Theme.bad)
            } else if vd.state == "shared" {
                Text(L.t("virtual_shared")).font(.caption).foregroundStyle(Theme.warn)
            }
        }
    }

    private func resolutionModeButton(title: String, subtitle: String, active: Bool, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(active ? .white : Theme.text)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(active ? .white.opacity(0.82) : Theme.sub)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                active ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Theme.card),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(active ? Color.clear : Theme.stroke)
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.55 : 1)
    }

    private func isResolutionActive(_ item: CuratedResolution, vd: VirtualDisplayStatus) -> Bool {
        if item.follow { return vd.size.follow }
        if item.width == 0 && item.height == 0 { return !vd.size.follow && !vd.size.valid }
        return !vd.size.follow && vd.size.width == item.width && vd.size.height == item.height
    }

    private func applyResolution(_ item: CuratedResolution, vd: VirtualDisplayStatus) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let target: ExtensionResolution
        if item.follow {
            target = screen.selecting(.follow, screen: screen)
        } else if item.width == 0 {
            target = ExtensionResolution(width: 0, height: 0)
        } else {
            target = ExtensionResolution(width: item.width, height: item.height)
        }
        if session.quality.maxShort != 0 {
            var q = session.quality
            q.maxShort = 0
            session.setQuality(q)
        }
        session.configureVirtualDisplay(target, scale: session.os == .windows ? winScale : 0)
    }

    /// 默认折叠的高级参数抽屉：码率上限、自适应码率、编码格式、音画同步
    private var advancedDisclosure: some View {
        VStack(spacing: 10) {
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                withAnimation(.spring(duration: 0.24)) { showAdvanced.toggle() }
            } label: {
                HStack {
                    Label("高级参数", systemImage: "slider.horizontal.3")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.text)
                    Spacer()
                    Text("\(max(1, session.quality.kbps / 1000))M · \(session.encoder?.codec.short ?? session.quality.codec.short)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Theme.sub)
                    Image(systemName: showAdvanced ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.faint)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.stroke))
            }
            .buttonStyle(.plain)

            if showAdvanced {
                Card(padding: 14) {
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("码率上限").font(.caption).foregroundStyle(Theme.sub)
                                Spacer()
                                Text("\(Int(draftBitrateMbps.rounded())) Mbps")
                                    .font(.subheadline.weight(.semibold)).monospacedDigit()
                                    .foregroundStyle(Theme.c3)
                            }
                            Slider(
                                value: $draftBitrateMbps,
                                in: 1...100,
                                step: 1,
                                onEditingChanged: { editing in
                                    draggingBitrate = editing
                                    if !editing {
                                        let targetKbps = Int(draftBitrateMbps.rounded()) * 1000
                                        if targetKbps != session.quality.kbps {
                                            var q = session.quality
                                            q.kbps = targetKbps
                                            session.setQuality(q)
                                        }
                                    }
                                }
                            )
                            .tint(Theme.c2)

                            HStack(spacing: 8) {
                                ForEach(quickBitrates, id: \.self) { kbps in
                                    let active = session.quality.kbps == kbps
                                    Button {
                                        draftBitrateMbps = Double(kbps) / 1000.0
                                        var q = session.quality
                                        q.kbps = kbps
                                        session.setQuality(q)
                                    } label: {
                                        Text("\(kbps / 1000)M")
                                            .font(.caption.weight(.semibold)).monospacedDigit()
                                            .foregroundStyle(active ? .white : Theme.sub)
                                            .frame(maxWidth: .infinity, minHeight: 30)
                                            .background(active ? AnyShapeStyle(Theme.c2) : AnyShapeStyle(Theme.cardHi),
                                                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        Divider().overlay(Theme.stroke)

                        Toggle(isOn: Binding(
                            get: { session.quality.adaptive },
                            set: { on in
                                var q = session.quality
                                q.adaptive = on
                                session.setQuality(q)
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("自适应码率").font(.subheadline).foregroundStyle(Theme.text)
                                Text("弱网降码率保流畅，静止画面自动省流").font(.caption).foregroundStyle(Theme.sub)
                            }
                        }
                        .tint(Theme.c2)

                        Divider().overlay(Theme.stroke)

                        let usable = session.usableCodecs
                        let auto = app.settings.codec.isEmpty || !usable.contains(where: { $0.wire == app.settings.codec })
                        VStack(alignment: .leading, spacing: 8) {
                            Text(L.t("codec")).font(.caption).foregroundStyle(Theme.sub)
                            HStack(spacing: 6) {
                                codecChip(title: "自动", selected: auto) { session.setCodec(nil) }
                                ForEach(usable) { c in
                                    codecChip(title: c.short, selected: !auto && session.quality.codec == c) {
                                        session.setCodec(c)
                                    }
                                }
                            }
                            if let e = session.encoder {
                                Text(L.t("encoder_info", e.codec.label, e.width, e.height, e.name, e.hardware ? L.t("hardware") : L.t("software")))
                                    .font(.caption2).foregroundStyle(Theme.faint)
                            }
                        }

                        Divider().overlay(Theme.stroke)

                        Toggle(isOn: Binding(get: { session.avSyncOn }, set: { session.setAvSync($0) })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L.t("av_sync")).font(.subheadline).foregroundStyle(Theme.text)
                                Text(L.t("av_sync_desc")).font(.caption).foregroundStyle(Theme.sub)
                            }
                        }
                        .tint(Theme.c2)
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private func codecChip(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(selected ? .white : Theme.text)
                .frame(maxWidth: .infinity, minHeight: 32)
                .background(selected ? AnyShapeStyle(Theme.c2) : AnyShapeStyle(Theme.cardHi),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// ───────────────────────────── 剪贴板、显示器 ─────────────────────────────

struct ClipboardPage: View {
    let app: AppModel
    let session: RemoteSession
    let ui: SessionUIState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                Toggle(isOn: Binding(
                    get: { !ui.clipboardPaused },
                    set: { ui.clipboardPaused = !$0 }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("自动同步剪贴板").foregroundStyle(Theme.text)
                        Text("切回 Airhand 时自动把本机新复制的文本发给远端").font(.caption).foregroundStyle(Theme.sub)
                    }
                }
                .tint(Theme.c2)
            }
            Section {
                Button { send(type: false) } label: { item("doc.on.clipboard", "clipboard_send", "clipboard_send_desc") }
                Button { send(type: true) } label: { item("keyboard.badge.ellipsis", "clipboard_type", "clipboard_type_desc") }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
        .navigationTitle(L.t("menu_clipboard"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }

    private func item(_ icon: String, _ t: String, _ d: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).foregroundStyle(Theme.c3).frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(L.t(t)).foregroundStyle(Theme.text)
                Text(L.t(d)).font(.caption).foregroundStyle(Theme.sub)
            }
        }
    }

    private func send(type: Bool) {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            app.show(L.t("clipboard_empty"))
            return
        }
        if type {
            session.typeText(text)
        } else {
            session.sendClipboard(text)
            app.show(L.t("clipboard_sent"))
        }
        dismiss()
    }
}

struct DisplaysPage: View {
    let session: RemoteSession

    var body: some View {
        List {
            ForEach(session.displays) { d in
                Button { session.selectDisplay(d.index) } label: {
                    HStack {
                        Image(systemName: "display").foregroundStyle(Theme.c3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(d.name.isEmpty ? L.t("display_n", d.index + 1) : d.name).foregroundStyle(Theme.text)
                            Text("\(d.width)×\(d.height)\(d.primary ? " · " + L.t("display_primary") : "")").font(.caption).foregroundStyle(Theme.sub)
                        }
                        Spacer()
                        if d.index == session.currentDisplay { Image(systemName: "checkmark").foregroundStyle(Theme.c3) }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
        .navigationTitle(L.t("menu_displays"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }

}

// ───────────────────────────── 防窥模式 ─────────────────────────────

/// 防窥模式：显示对方实际的屏幕和键鼠保护状态（和桌面版工具栏的盾牌菜单一样）。
/// 开关下面写着现在怎么样：正在打开、开着、没能打开的原因、开不了的原因
struct PrivacyPage: View {
    let session: RemoteSession

    var body: some View {
        List {
            if let s = session.privacyState {
                Section {
                    Toggle(isOn: Binding(get: { session.privacyState?.active ?? false }, set: { session.setPrivacy($0) })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L.t("privacy_toggle"))
                            Text(hint(s)).font(.caption).foregroundStyle(s == .failed ? Theme.bad : Theme.sub)
                        }
                    }
                    .disabled(!s.usable)
                } footer: {
                    if s.usable { Text(L.t("privacy_note")) }
                }
            } else {
                // 会话断了：对方还没重新说（重连上了接着显示，要不要开着已经在握手里告诉它了）
                Text(L.t("session_reconnecting")).foregroundStyle(Theme.sub)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
        .navigationTitle(L.t("privacy_toggle"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }

    private func hint(_ s: PrivacyState) -> String {
        let mac = session.os == .mac
        switch s {
        case .unavailable: return L.t(mac ? "privacy_unavailable_mac" : "privacy_unavailable")
        case .notAllowed: return L.t("privacy_not_allowed")
        case .starting: return L.t(mac ? "privacy_starting_mac" : "privacy_starting")
        case .on: return L.t("privacy_on")
        case .screenOnly: return L.t("privacy_screen_only")
        case .failed: return L.t("privacy_failed", session.privacyDetail ?? "—")
        case .off: return L.t(mac ? "privacy_off_mac" : "privacy_off")
        }
    }
}

// ───────────────────────────── 手柄 ─────────────────────────────

/// 把这里接着的手柄插到对方电脑上（和桌面版工具栏的手柄菜单一样）：开关、现在怎么样（接不了的话为什么）、用过的手柄
struct GamepadPage: View {
    let session: RemoteSession

    var body: some View {
        List {
            if let s = session.gamepadState {
                Section {
                    Toggle(isOn: Binding(get: { session.gamepadEnabled }, set: { session.setGamepadEnabled($0) })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L.t("gamepad_toggle"))
                            Text(Self.hint(s, os: session.os, detail: session.gamepadDetail))
                                .font(.caption).foregroundStyle(s == .ready ? Theme.sub : Theme.bad)
                        }
                    }
                }
                Section(L.t("gamepads")) {
                    let pads = session.gamepads?.pads ?? []
                    if pads.isEmpty {
                        Text(L.t("gamepad_none")).foregroundStyle(Theme.sub)
                    }
                    ForEach(pads) { p in
                        HStack {
                            Text("\(p.pad + 1). \(p.name)")
                            Spacer()
                            if !p.rumble { Text(L.t("gamepad_no_rumble")).font(.caption).foregroundStyle(Theme.sub) }
                        }
                    }
                }
            } else {
                Text(L.t("session_reconnecting")).foregroundStyle(Theme.sub)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
        .navigationTitle(L.t("gamepads"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }

    /// 对方能不能接手柄、为什么不能（和控制台的 gamepadHint 一样）
    static func hint(_ s: GamepadSupport, os: OsKind, detail: String?) -> String {
        switch s {
        case .ready: return L.t("gamepad_ready")
        case .noDriver: return L.t(os == .linux ? "gamepad_no_driver_linux" : "gamepad_no_driver_windows")
        case .noPermission: return L.t("gamepad_no_permission")
        case .failed: return L.t("gamepad_failed", detail ?? "—")
        case .unsupported: return L.t(os == .mac ? "gamepad_unsupported_mac" : "gamepad_unsupported")
        }
    }
}

// ───────────────────────────── 游戏按键 ─────────────────────────────

struct GamePage: View {
    let app: AppModel
    let session: RemoteSession
    let edit: (GameLayout) -> Void
    @State private var newSheet = false
    @State private var renaming: GameLayout?
    @State private var name = ""
    @State private var deleting: GameLayout?

    private var store: GameStore { app.games }

    var body: some View {
        List {
            Section {
                Toggle(isOn: Binding(get: { store.pref(session.deviceId).enabled }, set: { store.setEnabled(session.deviceId, $0) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L.t("game_show"))
                        Text(L.t("game_show_desc")).font(.caption).foregroundStyle(Theme.sub)
                    }
                }
            } footer: {
                Text(L.t("game_tip"))
            }
            Section(L.t("game_layouts")) {
                if store.layouts.isEmpty {
                    Text(L.t("game_no_layouts")).foregroundStyle(Theme.sub)
                }
                ForEach(store.layouts) { l in
                    let selected = (store.active(session.deviceId)?.id ?? store.pref(session.deviceId).layout) == l.id
                    Button { store.select(session.deviceId, l.id) } label: {
                        HStack {
                            Image(systemName: selected ? "largecircle.fill.circle" : "circle").foregroundStyle(selected ? Theme.c3 : Theme.faint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(l.name).foregroundStyle(Theme.text)
                                Text("\(l.items.count)").font(.caption).foregroundStyle(Theme.sub)
                            }
                            Spacer()
                            Menu {
                                Button { edit(l) } label: { Label(L.t("game_edit"), systemImage: "slider.horizontal.3") }
                                Button { name = l.name; renaming = l } label: { Label(L.t("rename"), systemImage: "pencil") }
                                Button { _ = store.duplicate(l) } label: { Label(L.t("game_duplicate"), systemImage: "plus.square.on.square") }
                                Button(role: .destructive) { deleting = l } label: { Label(L.t("delete"), systemImage: "trash") }
                            } label: {
                                Image(systemName: "ellipsis.circle").font(.title3).foregroundStyle(Theme.sub).frame(width: 40, height: 36)
                            }
                        }
                    }
                }
                Button { newSheet = true } label: { Label(L.t("game_new"), systemImage: "plus") }
            }
            if let active = store.active(session.deviceId) {
                Section {
                    Button { edit(active) } label: { Label(L.t("game_edit"), systemImage: "slider.horizontal.3") }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
        .navigationTitle(L.t("menu_game"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .confirmationDialog(L.t("game_new_title"), isPresented: $newSheet, titleVisibility: .visible) {
            Button(L.t("game_tpl_shooter")) { create(GameTemplates.shooter()) }
            Button(L.t("game_tpl_skills")) { create(GameTemplates.skills()) }
            Button(L.t("game_tpl_arrows")) { create(GameTemplates.arrows()) }
            Button(L.t("game_tpl_gamepad")) { create(GameTemplates.gamepad()) }
            Button(L.t("game_tpl_blank")) { create(GameTemplates.blank()) }
        }
        .alert(L.t("rename"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField(L.t("game_layout_name"), text: $name)
            Button(L.t("save")) {
                if var l = renaming, !name.trimmingCharacters(in: .whitespaces).isEmpty {
                    l.name = name.trimmingCharacters(in: .whitespaces)
                    store.update(l)
                }
                renaming = nil
            }
            Button(L.t("cancel"), role: .cancel) { renaming = nil }
        }
        .confirmationDialog(deleting.map { L.t("game_delete_title", $0.name) } ?? "", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button(L.t("delete"), role: .destructive) {
                if let d = deleting { store.delete(d.id) }
                deleting = nil
            }
        }
    }

    private func create(_ l: GameLayout) {
        let added = store.add(l)
        store.select(session.deviceId, added.id)
        if !store.pref(session.deviceId).enabled { store.setEnabled(session.deviceId, true) }
        if l.items.isEmpty { edit(added) }
    }
}
