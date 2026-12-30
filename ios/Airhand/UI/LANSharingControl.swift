import SwiftUI

/// “共享本机”页的局域网共享：开关、端口，直播时还有本机地址、二维码、单独的协助码和查看者。
/// 监听在广播扩展里，这里只改设置、发命令。每次改动都要确认：直播时会立即生效。
struct LANSharingSection: View {
    let app: AppModel
    let live: HostLive?
    @State private var port: String
    @State private var pending: Change?
    @State private var action: Action?
    @State private var paired = 0
    @State private var qr: String?
    @FocusState private var focused: Bool

    init(app: AppModel, live: HostLive?) {
        self.app = app
        self.live = live
        _port = State(initialValue: String(app.settings.lanPort))
    }

    private var enabled: Bool { app.settings.lanEnabled }
    private var parsed: Int? { LANEndpoint.parsePort(port) }
    private var changed: Bool { port != String(app.settings.lanPort) }
    /// 扩展已经换到了现在的设置
    private var share: LANShare? {
        guard enabled, let lan = live?.lan, lan.generation == app.settings.lanRevision else { return nil }
        return lan
    }

    /// 等用户确认的改动，连同当时看到的状态
    private struct Change {
        let seen: LANStore.Snapshot
        let enabled: Bool
        let port: Int

        var title: String {
            if seen.enabled == enabled { return L.t("lan_change_port") }
            return L.t(enabled ? "lan_enable" : "lan_disable")
        }

        var message: String {
            let live = seen.broadcast != nil
            if !enabled { return L.t(!live ? "lan_disable_next" : seen.relay ? "lan_disable_live" : "lan_disable_last") }
            if seen.enabled { return L.t("lan_port_live", port) }
            return L.t(live ? "lan_enable_live" : "lan_enable_next", port)
        }
    }

    private enum Action: String {
        case kickAll, newPairingCode, forgetPaired

        var title: String {
            switch self {
            case .kickAll: return L.t("lan_kick")
            case .newPairingCode: return L.t("share_pairing_new")
            case .forgetPaired: return L.t("share_forget_paired_title")
            }
        }

        var button: String { self == .forgetPaired ? L.t("forget") : title }

        var message: String {
            switch self {
            case .kickAll: return L.t("lan_kick_text")
            case .newPairingCode: return L.t("lan_pairing_new_text")
            case .forgetPaired: return L.t("lan_forget_text")
            }
        }
    }

    private func change(_ on: Bool, _ port: Int) -> Change {
        Change(seen: LANStore.snapshot(app.settings, live: app.hostLive), enabled: on, port: port)
    }

    private func apply(_ c: Change) {
        app.setLANSharing(c.enabled, port: c.port, seen: c.seen)
        port = String(app.settings.lanPort)
    }

    private func savePort() {
        guard changed, let parsed else { return }
        focused = false
        guard parsed != app.settings.lanPort else { port = String(parsed); return }
        let c = change(enabled, parsed)
        // 正在局域网共享时换端口会断开查看者，先问
        if enabled && c.seen.broadcast != nil { pending = c } else { apply(c) }
    }

    private func refreshPaired() { paired = LANStore.shared.pairing()?.paired.count ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Card(padding: 20) {
                VStack(alignment: .leading, spacing: 14) {
                    settings
                    if live != nil && enabled {
                        Divider().overlay(Theme.stroke)
                        status
                    }
                    let count = share?.pairedCount ?? paired
                    if count > 0 {
                        Button(L.t("share_forget_paired", count)) { action = .forgetPaired }.font(.caption.weight(.semibold))
                    }
                }
            }
            if let share, !share.viewers.isEmpty { viewers(share) }
        }
        .onAppear(perform: refreshPaired)
        .onChange(of: live?.lan?.pairedCount) { refreshPaired() }
        .onChange(of: app.settings.lanPort) { port = String(app.settings.lanPort) }
        .alert(pending?.title ?? "", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { c in
            Button(c.title, role: c.seen.enabled ? .destructive : nil) { apply(c) }
            Button(L.t("cancel"), role: .cancel) {}
        } message: { Text($0.message) }
        .confirmationDialog(action?.title ?? "", isPresented: Binding(get: { action != nil }, set: { if !$0 { action = nil } }),
                            titleVisibility: .visible, presenting: action) { a in
            Button(a.button, role: .destructive) {
                app.lanCommand(a.rawValue)
                refreshPaired()
            }
        } message: { Text($0.message) }
    }

    @ViewBuilder private var settings: some View {
        Toggle(isOn: Binding(get: { enabled }, set: { on in
            guard on != enabled else { return }
            focused = false
            // 填着不对的端口时不能打开；关总是可以
            guard let port = on ? parsed : app.settings.lanPort else { return }
            pending = change(on, port)
        })) {
            Label(L.t("lan_sharing"), systemImage: "network").font(.headline).foregroundStyle(Theme.text)
        }
        Text(L.t("lan_share_hint")).font(.footnote).foregroundStyle(Theme.sub).fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 10) {
            Text(L.t("lan_port")).font(.subheadline).foregroundStyle(Theme.text)
            Spacer(minLength: 4)
            TextField(L.t("lan_port"), text: $port)
                .keyboardType(.numberPad).textFieldStyle(.roundedBorder)
                .font(.body.monospacedDigit()).multilineTextAlignment(.trailing).frame(maxWidth: 104)
                .focused($focused).onSubmit { savePort() }
            if changed { Button(L.t("save")) { savePort() }.disabled(parsed == nil) }
        }
        if parsed == nil { Text(L.t("lan_port_invalid")).font(.footnote).foregroundStyle(Theme.bad) }
        if enabled && app.lanAccess.denied { LANPermissionNote() }
    }

    // ── 直播中 ──

    @ViewBuilder private var status: some View {
        if let share {
            switch share.server {
            case "connected": StatusPill(color: Theme.good, text: L.t("lan_ready"))
            case "disconnected":
                StatusPill(color: Theme.bad, text: L.t("lan_unavailable"))
                Text(L.t("lan_network_hint")).font(.footnote).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                if let problem = share.problem { Text(problem).font(.caption).foregroundStyle(Theme.sub) }
            default: StatusPill(color: Theme.warn, text: L.t("lan_starting"), spinning: true)
            }
            pairing(share)
            let endpoints = (share.addresses ?? []).compactMap { LANEndpoint($0) }
            if !endpoints.isEmpty {
                ForEach(endpoints) { address($0) }
                Text(L.t("lan_qr_hint")).font(.caption).foregroundStyle(Theme.sub).fixedSize(horizontal: false, vertical: true)
            }
        } else {
            StatusPill(color: Theme.warn, text: L.t("lan_starting"), spinning: true)
        }
    }

    private func pairing(_ share: LANShare) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L.t("lan_pairing")).font(.subheadline).foregroundStyle(Theme.sub)
                Spacer()
                Button(L.t("share_pairing_new")) { action = .newPairingCode }.font(.caption.weight(.semibold))
            }
            Text(share.pairingCode.map { Code.format($0) } ?? "— — —")
                .font(.system(size: 30, weight: .bold, design: .rounded)).monospacedDigit()
                .foregroundStyle(share.pairingLocked ? Theme.faint : Theme.text)
            if share.pairingLocked { Text(L.t("share_pairing_locked")).font(.caption).foregroundStyle(Theme.warn) }
        }
    }

    private func address(_ endpoint: LANEndpoint) -> some View {
        let shown = qr == endpoint.address
        return VStack(spacing: 8) {
            HStack {
                Button {
                    UIPasteboard.general.string = endpoint.address
                    app.show(L.t("copied"))
                } label: {
                    Label(endpoint.address, systemImage: "doc.on.doc").font(.callout.monospaced()).lineLimit(1).minimumScaleFactor(0.6)
                        .frame(minHeight: 44)
                }
                .accessibilityHint(L.t("lan_copy"))
                Spacer()
                Button { qr = shown ? nil : endpoint.address } label: { Image(systemName: "qrcode").frame(width: 44, height: 44) }
                    .accessibilityLabel(L.t(shown ? "lan_qr_hide" : "lan_qr_show"))
            }
            .foregroundStyle(Theme.c3)
            if shown { LANQRCode(endpoint: endpoint).frame(maxWidth: .infinity) }
        }
    }

    @ViewBuilder private func viewers(_ share: LANShare) -> some View {
        HStack {
            SectionTitle(text: L.t("lan_viewers"))
            Spacer()
            Button(L.t("lan_kick")) { action = .kickAll }.font(.footnote.weight(.semibold)).foregroundStyle(Theme.bad)
        }
        ForEach(share.viewers) { ViewerCard(viewer: $0) }
    }
}
