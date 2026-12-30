import SwiftUI
import UIKit
import Observation

/// 画面还没来、断线重连、对方离线、会话结束时盖在画面上的那一层
struct SessionOverlay: View {
    let session: RemoteSession
    let ui: SessionUIState
    let close: () -> Void
    var reconnect: (() -> Void)? = nil

    var body: some View {
        ZStack {
            Color.black.opacity(session.phase == .live ? 0.35 : 0.8).ignoresSafeArea()
            VStack(spacing: 18) {
                switch session.phase {
                case .connecting:
                    spinner(L.t("session_connecting", session.hostName))
                    button(L.t("cancel"), close)
                case .live:
                    if session.extensionSize != nil, session.extensionState != .on {
                        switch session.extensionState {
                        case nil, .starting: spinner(L.t("extension_starting"))
                        case .privacy: Text(L.t("extension_privacy"))
                        case .unavailable: Text(L.t("problem_extension_unavailable"))
                        default: Text(L.t("extension_failed"))
                        }
                        button(L.t("disconnect"), close)
                    } else {
                        spinner(L.t("session_waiting_video"))
                    }
                case .reconnecting(let p):
                    spinner(L.t("session_reconnecting"))
                    Text(Messages.problem(p, lan: session.server == LANEndpoint.server)).font(.footnote).foregroundStyle(Theme.sub).multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        button("立即重试") { session.retryNow() }
                        button(L.t("disconnect"), close)
                    }
                case .waitingHost:
                    DeviceIcon(os: session.os, size: 64).opacity(0.7)
                    Text(L.t("session_waiting_host", session.hostName)).font(.title3.weight(.semibold)).foregroundStyle(.white)
                    Text(L.t("session_waiting_host_detail")).font(.subheadline).foregroundStyle(Theme.sub)
                    HStack(spacing: 12) {
                        button(L.t("retry")) { session.retryNow() }
                        button(L.t("disconnect"), close)
                    }
                case .ended(let p), .failed(let p):
                    Image(systemName: session.takenOverBy != nil ? "person.2.slash.fill" : "bolt.horizontal.circle")
                        .font(.system(size: 48))
                        .foregroundStyle(session.takenOverBy != nil ? Theme.warn : Theme.sub)
                    Text(session.takenOverBy != nil ? "控制权已被接管" : L.t("session_ended"))
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(session.takenOverBy.map { "当前设备的控制权已被「\($0)」接管" } ?? Messages.problem(p, lan: session.server == LANEndpoint.server))
                        .font(.subheadline)
                        .foregroundStyle(Theme.sub)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        if let reconnect {
                            Button(session.takenOverBy != nil ? "重新接管" : "重新连接", action: reconnect)
                                .buttonStyle(PrimaryButtonStyle(enabled: true))
                        }
                        button(L.t("close"), close)
                    }
                case .closed:
                    EmptyView()
                }
            }
            .padding(32)
            .frame(maxWidth: 460)
        }
        .preferredColorScheme(.dark)
    }

    private func spinner(_ text: String) -> some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.large).tint(.white)
            Text(text).font(.headline).foregroundStyle(.white).multilineTextAlignment(.center)
        }
    }

    private func button(_ t: String, _ f: @escaping () -> Void) -> some View {
        Button(t, action: f).buttonStyle(SecondaryButtonStyle())
    }
}

/// 单控模式：目标设备正被另一台设备控制时弹出的接管提示遮罩
struct ControlConflictOverlay: View {
    let session: RemoteSession
    let onTakeover: () -> Void
    let onStayViewOnly: () -> Void
    let onDisconnect: () -> Void

    var body: some View {
        if let conflict = session.controlConflict, conflict.canTakeover {
            ZStack {
                Color.black.opacity(0.65).ignoresSafeArea()
                VStack(spacing: 16) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 38))
                        .foregroundStyle(Theme.warn)
                    Text("当前已有设备正在控制")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                    Text("「\(conflict.holderName)」正在控制此设备。同一时间仅允许一台设备操控，是否立即接管控制权？")
                        .font(.subheadline)
                        .foregroundStyle(Theme.sub)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 10) {
                        Button(session.takeoverPending ? "正在接管…" : "接管控制", action: onTakeover)
                            .buttonStyle(PrimaryButtonStyle(enabled: !session.takeoverPending))
                            .disabled(session.takeoverPending)
                        Button("仅观看", action: onStayViewOnly)
                            .buttonStyle(SecondaryButtonStyle())
                            .disabled(session.takeoverPending)
                        Button("断开", action: onDisconnect)
                            .buttonStyle(SecondaryButtonStyle())
                    }
                }
                .padding(24)
                .frame(maxWidth: 420)
                .background(Color(hex: 0x111524).opacity(0.95), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.white.opacity(0.18), lineWidth: 1))
                .shadow(color: .black.opacity(0.5), radius: 24, y: 8)
                .padding(.horizontal, 20)
            }
            .preferredColorScheme(.dark)
        }
    }
}

/// 画面顶上的提示：被控端的问题（缺权限、采集失败）、只能看、剪贴板来了这类短提示
struct SessionBanner: View {
    let session: RemoteSession
    let app: AppModel
    var onLayoutChange: (() -> Void)? = nil
    @State private var hidden: Set<String> = []

    private var lines: [(String, String, Color)] {
        var out: [(String, String, Color)] = []
        if session.viewOnly, session.phase == .live {
            let label = session.viewOnlyLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !label.isEmpty { out.append(("viewOnly", label, Theme.sub)) }
        }
        for (k, n) in session.notices.sorted(by: { $0.key < $1.key }) {
            if session.viewOnly && n.kind == "missingPermissions" && !n.screen { continue }
            if let text = Messages.notice(n, host: session.os)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                out.append((k, text, Theme.warn))
            }
        }
        if let e = session.audioError {
            let text = L.t("audio_playback_failed", e).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { out.append(("audio", text, Theme.warn)) }
        }
        return out.filter { !hidden.contains($0.0) }
    }

    var body: some View {
        VStack(spacing: 8) {
            if let t = app.toast, !t.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                HStack(spacing: 10) {
                    Text(t.text)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white)
                        .fixedSize(horizontal: false, vertical: true)
                    if let a = t.action {
                        Button(a) {
                            app.toastAction?()
                            app.toast = nil
                        }.font(.footnote.weight(.bold)).foregroundStyle(Theme.c3)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(Color(hex: 0x101422).opacity(0.92), in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                .shadow(color: .black.opacity(0.45), radius: 12, y: 4)
                .transition(.move(edge: .top).combined(with: .opacity))
                .task(id: t.id) {
                    try? await Task.sleep(for: .seconds(t.action == nil ? 2.4 : 6))
                    if app.toast?.id == t.id { withAnimation { app.toast = nil } }
                }
            }
            ForEach(lines, id: \.0) { k, text, color in
                Button {
                    withAnimation { _ = hidden.insert(k) }
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: color == Theme.warn ? "exclamationmark.triangle.fill" : "eye")
                            .foregroundStyle(color)
                            .padding(.top, 1)
                        Text(text)
                            .font(.footnote)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundStyle(Theme.faint)
                            .padding(.top, 2)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Color(hex: 0x101422).opacity(0.92), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.18), lineWidth: 1))
                    .shadow(color: .black.opacity(0.45), radius: 12, y: 4)
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: 560)
        .animation(.spring(duration: 0.3), value: app.toast)
        .onChange(of: lines.map(\.0)) { _, _ in onLayoutChange?() }
        .onChange(of: app.toast?.id) { _, _ in onLayoutChange?() }
        .preferredColorScheme(.dark)
    }
}

/// 控制手机时画面下方的返回 / 主页 / 最近任务
struct NavKeysBar: View {
    let action: (SystemAction) -> Void

    var body: some View {
        HStack {
            Spacer()
            key("arrowtriangle.backward.fill", .back)
            Spacer()
            key("circle", .home)
            Spacer()
            key("square", .recents)
            Spacer()
        }
        .frame(height: 52)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.black)
    }

    private func key(_ icon: String, _ a: SystemAction) -> some View {
        Button { action(a) } label: {
            Image(systemName: icon).font(.system(size: 18, weight: .semibold)).foregroundStyle(.white.opacity(0.85))
                .frame(width: 64, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(L.t("action_\(a.rawValue)"))
    }
}

/// 竖屏模式下底部人体工学快捷控制栏：触控/直触、键盘、快捷键、虚拟鼠标、横屏、更多。
struct PortraitControlDock: View {
    let session: RemoteSession
    let ui: SessionUIState
    let virtualMouseOn: Bool
    let scrollBarOn: Bool
    let onToggleMode: () -> Void
    let onKeyboard: () -> Void
    let onShortcuts: () -> Void
    let onToggleScrollBar: () -> Void
    let onToggleMouse: () -> Void
    let onRotate: () -> Void
    let onMenu: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Divider().overlay(Color.white.opacity(0.1))
            HStack(spacing: 2) {
                if !session.viewOnly {
                    dockButton(
                        icon: ui.effectiveMode == "touch" ? "hand.point.up.left.fill" : "rectangle.and.hand.point.up.left.fill",
                        label: ui.effectiveMode == "touch" ? "直触" : "触控板",
                        active: ui.effectiveMode == "touch",
                        action: onToggleMode
                    )
                    dockButton(icon: "keyboard", label: "键盘", action: onKeyboard)
                    dockButton(icon: "command", label: "组合键", action: onShortcuts)
                    dockButton(icon: "arrow.up.arrow.down.circle.fill", label: "滚轮条", active: scrollBarOn, action: onToggleScrollBar)
                    dockButton(icon: "computermouse.fill", label: "虚拟鼠", active: virtualMouseOn, action: onToggleMouse)
                }
                dockButton(icon: "rectangle.landscape.rotate", label: "横屏", tint: Theme.c3, action: onRotate)
                dockButton(icon: "ellipsis.circle.fill", label: "更多", action: onMenu)
            }
            .padding(.horizontal, 6)
            .frame(height: 60)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(hex: 0x10131D).opacity(0.96))
        .preferredColorScheme(.dark)
    }

    private func dockButton(icon: String, label: String, active: Bool = false, tint: Color = Theme.text, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(active ? Theme.c3 : tint)
                Text(label)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(active ? Theme.c3 : Theme.sub)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 横屏左翼极窄边栏（放置在左侧黑边中，左手拇指自然落点）：键盘 / 组合键 / 触控切换 / 左键按住拖拽 / 右键。
/// 闲置 3 秒后降为低存在感，收起后贴边仅剩极细把手（点一下或向右轻扫展开；开启双击设置时双击可直呼键盘）。
struct LandscapeLeftWing: View {
    let session: RemoteSession
    let ui: SessionUIState
    let doubleTapKeyboard: Bool
    let onKeyboard: () -> Void
    let onShortcuts: () -> Void
    let onToggleMode: () -> Void
    let onLeftHold: (Bool) -> Void
    let onRightClick: () -> Void
    var onLayoutChange: (() -> Void)? = nil

    @State private var dimmed = false
    @State private var leftPressed = false
    @State private var pendingExpand: Task<Void, Never>?

    var body: some View {
        Group {
            if ui.wingsCollapsed {
                // 贴边极简微光把手（34×84 热区保证稳定点中），点一下或向右滑展开左右双翼；开启双击时双击开关键盘
                HStack(spacing: 0) {
                    Capsule()
                        .fill(Color(hex: 0x0F1320).opacity(0.84))
                        .overlay(Capsule().stroke(Color.white.opacity(0.32), lineWidth: 1))
                        .overlay(
                            Capsule()
                                .fill(Color.white.opacity(0.75))
                                .frame(width: 3, height: 28)
                        )
                        .frame(width: 12, height: 68)
                        .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
                    Spacer(minLength: 0)
                }
                .frame(width: 34, height: 84)
                .contentShape(Rectangle())
                .onTapGesture { handleCollapsedTap() }
                .gesture(
                    DragGesture(minimumDistance: 12)
                        .onEnded { v in if v.translation.width > 14 { cancelPendingExpand(); expand() } }
                )
            } else {
                VStack(spacing: 4) {
                    if !session.viewOnly {
                        wingBtn("keyboard", "键盘") { ping(); onKeyboard() }
                        wingBtn("command", "组合") { ping(); onShortcuts() }
                        wingBtn(
                            ui.effectiveMode == "touch" ? "hand.point.up.left.fill" : "rectangle.and.hand.point.up.left.fill",
                            ui.effectiveMode == "touch" ? "直触" : "触控",
                            active: ui.effectiveMode == "touch"
                        ) { ping(); onToggleMode() }

                        Rectangle()
                            .fill(Color.white.opacity(0.16))
                            .frame(width: 22, height: 1)
                            .padding(.vertical, 2)

                        // 左手按住「左键」+ 右手滑画面 = 零延迟框选代码 / 拖拽窗口
                        VStack(spacing: 2) {
                            Image(systemName: "computermouse.fill")
                                .font(.system(size: 12.5, weight: .semibold))
                            Text("左键")
                                .font(.system(size: 9, weight: .bold))
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 36)
                        .background(leftPressed ? Theme.c2 : Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(leftPressed ? Theme.c3 : Color.clear, lineWidth: 1.2)
                        )
                        .scaleEffect(leftPressed ? 0.94 : 1)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { _ in
                                    if !leftPressed {
                                        leftPressed = true
                                        ping()
                                        UIImpactFeedbackGenerator(style: .medium).impactOccurred(intensity: 0.75)
                                        onLeftHold(true)
                                    }
                                }
                                .onEnded { _ in
                                    if leftPressed {
                                        leftPressed = false
                                        onLeftHold(false)
                                    }
                                }
                        )

                        wingBtn("contextualmenu.and.cursorarrow", "右键") { ping(); onRightClick() }

                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation(.spring(duration: 0.24)) { ui.wingsCollapsed = true }
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundStyle(.white.opacity(0.85))
                                .frame(width: 34, height: 22)
                                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("收起侧边栏")
                    }
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 3)
                .background(Color(hex: 0x0F1320).opacity(0.90), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.22), lineWidth: 1))
                .shadow(color: .black.opacity(0.5), radius: 10, y: 3)
                .opacity(leftPressed ? 1.0 : (dimmed ? 0.48 : 1.0))
                .animation(.easeOut(duration: 0.25), value: dimmed)
            }
        }
        .task(id: ui.wingsIdleTick) {
            dimmed = false
            try? await Task.sleep(for: .seconds(3.0))
            if !Task.isCancelled && !leftPressed { dimmed = true }
        }
        .onChange(of: ui.wingsCollapsed) { _, _ in
            cancelPendingExpand()
            if ui.wingsCollapsed && leftPressed {
                leftPressed = false
                onLeftHold(false)
            }
            onLayoutChange?()
        }
        .onDisappear { cancelPendingExpand() }
        .preferredColorScheme(.dark)
    }

    private func ping() { ui.wingsIdleTick += 1 }

    private func cancelPendingExpand() {
        pendingExpand?.cancel()
        pendingExpand = nil
    }

    private func handleCollapsedTap() {
        guard doubleTapKeyboard else {
            expand()
            return
        }
        if pendingExpand != nil {
            cancelPendingExpand()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onKeyboard()
            return
        }
        pendingExpand = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(260))
            guard !Task.isCancelled else { return }
            pendingExpand = nil
            expand()
        }
    }

    private func expand() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.spring(duration: 0.24)) { ui.wingsCollapsed = false }
        ping()
    }

    private func wingBtn(_ icon: String, _ label: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            VStack(spacing: 2) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                Text(label)
                    .font(.system(size: 9, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(.white)
            .frame(width: 34, height: 36)
            .background(active ? Theme.c2.opacity(0.92) : Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

/// 横屏右翼极窄边栏（放置在右侧黑边中，右手拇指自然落点）：更多菜单(含P2P状态点) / 内置单指滚轮滑轨 / 竖屏切换 / 一键收起双翼。
struct LandscapeRightWing: View {
    let session: RemoteSession
    let app: AppModel
    let ui: SessionUIState
    let showRotate: Bool
    let doubleTapKeyboard: Bool
    let onKeyboard: () -> Void
    let onMenu: () -> Void
    let onCycleZoom: () -> Void
    let onRotate: () -> Void
    let onWheel: (Int, Int) -> Void
    var onLayoutChange: (() -> Void)? = nil

    @State private var dimmed = false
    @State private var scrolling = false
    @State private var pendingExpand: Task<Void, Never>?

    var body: some View {
        Group {
            if ui.wingsCollapsed {
                // 贴边微光把手（34×84 热区保证稳定点中，带实时 P2P 绿点 / 中继青点），点一下或向左轻扫展开；开启双击时双击开关键盘
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    VStack(spacing: 6) {
                        Circle()
                            .fill(session.stats?.direct == true ? Theme.good : Theme.c3)
                            .frame(width: 5.5, height: 5.5)
                        Capsule()
                            .fill(Color.white.opacity(0.75))
                            .frame(width: 3, height: 28)
                    }
                    .frame(width: 12, height: 68)
                    .background(Color(hex: 0x0F1320).opacity(0.84), in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.32), lineWidth: 1))
                    .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
                }
                .frame(width: 34, height: 84)
                .contentShape(Rectangle())
                .onTapGesture { handleCollapsedTap() }
                .gesture(
                    DragGesture(minimumDistance: 12)
                        .onEnded { v in if v.translation.width < -14 { cancelPendingExpand(); expand() } }
                )
            } else {
                VStack(spacing: 4) {
                    // 更多菜单（集成 P2P/中继实时状态圆点，取代画面内漂浮圆球）
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        ping()
                        onMenu()
                    } label: {
                        ZStack(alignment: .topTrailing) {
                            VStack(spacing: 2) {
                                Image(systemName: "slider.horizontal.3")
                                    .font(.system(size: 13, weight: .semibold))
                                Text("更多")
                                    .font(.system(size: 9, weight: .semibold))
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 36)
                            .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                            Circle()
                                .fill(session.stats?.direct == true ? Theme.good : Theme.c3)
                                .frame(width: 6.5, height: 6.5)
                                .overlay(Circle().stroke(Color(hex: 0x0F1320), lineWidth: 1.2))
                                .offset(x: -2.5, y: 2.5)
                        }
                    }
                    .buttonStyle(.plain)

                    if !session.viewOnly {
                        Rectangle()
                            .fill(Color.white.opacity(0.16))
                            .frame(width: 22, height: 1)
                            .padding(.vertical, 1)

                        // 内置单指滚轮滑轨（大拇指上下滑 + 惯性 + ▲▼微调，遵循自然/传统方向与灵敏度）
                        WingScrollTrack(
                            naturalScroll: app.settings.naturalScroll,
                            scrollSpeed: CGFloat(app.settings.scrollSpeed),
                            onWheel: onWheel,
                            onActiveChange: { active in
                                scrolling = active
                                if active { ping() }
                            }
                        )
                        .frame(width: 34, height: 118)
                    }

                    Rectangle()
                        .fill(Color.white.opacity(0.16))
                        .frame(width: 22, height: 1)
                        .padding(.vertical, 1)

                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        ping()
                        onCycleZoom()
                    } label: {
                        VStack(spacing: 1) {
                            Image(systemName: ui.zoomScale > 1.05 ? "minus.magnifyingglass" : "plus.magnifyingglass")
                                .font(.system(size: 12, weight: .semibold))
                            Text(ui.zoomScale > 1.05 ? String(format: "%.1f×", ui.zoomScale) : "缩放")
                                .font(.system(size: 8.5, weight: .bold))
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(ui.zoomScale > 1.05 ? .white : Theme.text)
                        .frame(width: 34, height: 32)
                        .background(ui.zoomScale > 1.05 ? Theme.c2.opacity(0.92) : Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    if showRotate {
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            ping()
                            onRotate()
                        } label: {
                            VStack(spacing: 2) {
                                Image(systemName: "rectangle.portrait.rotate")
                                    .font(.system(size: 12.5, weight: .semibold))
                                Text("竖屏")
                                    .font(.system(size: 9, weight: .semibold))
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .foregroundStyle(Theme.c3)
                            .frame(width: 34, height: 34)
                            .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }

                    // 一键收起左右双翼成贴边极细把手
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.spring(duration: 0.24)) { ui.wingsCollapsed = true }
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 34, height: 24)
                            .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("收起侧边栏")
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 3)
                .background(Color(hex: 0x0F1320).opacity(0.90), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.22), lineWidth: 1))
                .shadow(color: .black.opacity(0.5), radius: 10, y: 3)
                .opacity(scrolling ? 1.0 : (dimmed ? 0.48 : 1.0))
                .animation(.easeOut(duration: 0.25), value: dimmed)
            }
        }
        .task(id: ui.wingsIdleTick) {
            dimmed = false
            try? await Task.sleep(for: .seconds(3.0))
            if !Task.isCancelled && !scrolling { dimmed = true }
        }
        .onChange(of: ui.wingsCollapsed) { _, _ in
            cancelPendingExpand()
            onLayoutChange?()
        }
        .onDisappear { cancelPendingExpand() }
        .preferredColorScheme(.dark)
    }

    private func ping() { ui.wingsIdleTick += 1 }

    private func cancelPendingExpand() {
        pendingExpand?.cancel()
        pendingExpand = nil
    }

    private func handleCollapsedTap() {
        guard doubleTapKeyboard else {
            expand()
            return
        }
        if pendingExpand != nil {
            cancelPendingExpand()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onKeyboard()
            return
        }
        pendingExpand = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(260))
            guard !Task.isCancelled else { return }
            pendingExpand = nil
            expand()
        }
    }

    private func expand() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.spring(duration: 0.24)) { ui.wingsCollapsed = false }
        ping()
    }
}

/// 嵌入右翼边栏中的 UIKit 高精度单指滚轮滑轨（自带惯性滑行与顶部/底部步进微调）
private struct WingScrollTrack: UIViewRepresentable {
    let naturalScroll: Bool
    let scrollSpeed: CGFloat
    let onWheel: (Int, Int) -> Void
    let onActiveChange: (Bool) -> Void

    func makeUIView(context: Context) -> EdgeScrollStripView {
        let v = EdgeScrollStripView()
        v.isHidden = false
        v.embeddedStyle = true
        v.onWheel = onWheel
        v.onActiveChange = onActiveChange
        v.naturalScroll = naturalScroll
        v.scrollSpeed = scrollSpeed
        return v
    }

    func updateUIView(_ uiView: EdgeScrollStripView, context: Context) {
        uiView.naturalScroll = naturalScroll
        uiView.scrollSpeed = scrollSpeed
        uiView.onWheel = onWheel
        uiView.onActiveChange = onActiveChange
    }
}

/// 捏合缩放时的实时倍率胶囊，点一下即可 1:1 复原画面
struct ZoomBadgePill: View {
    let ui: SessionUIState
    let onReset: () -> Void
    var onLayoutChange: (() -> Void)? = nil

    var body: some View {
        Group {
            if ui.zoomScale > 1.05 && ui.zoomBadgeVisible {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onReset()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.c3)
                        Text(String(format: "%.1f×", ui.zoomScale))
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                        Text("点此复原")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.78))
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color(hex: 0x0F1320).opacity(0.92), in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 1))
                    .shadow(color: .black.opacity(0.45), radius: 10, y: 3)
                }
                .buttonStyle(.plain)
                .transition(.scale(scale: 0.92).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: ui.zoomBadgeVisible)
        .task(id: ui.zoomPulse) {
            guard ui.zoomScale > 1.05 else {
                ui.zoomBadgeVisible = false
                onLayoutChange?()
                return
            }
            ui.zoomBadgeVisible = true
            onLayoutChange?()
            try? await Task.sleep(for: .seconds(2.4))
            if !Task.isCancelled {
                ui.zoomBadgeVisible = false
                onLayoutChange?()
            }
        }
        .preferredColorScheme(.dark)
    }
}

/// 键盘那里现在是系统键盘（0）还是快捷键面板（1）
@Observable final class InputPageState { var selected = 0 }

/// 升级版软键盘工具栏：高频修饰键与一键物理编辑快捷键（复制/粘贴/撤销，不受中文输入法影响）常驻免滑，
/// 其余方向键与功能键可横向滑动；右侧一键切换快捷键抽屉或收起键盘。
struct KeyBar: View {
    let state: KeyboardState
    let os: OsKind
    let page: InputPageState
    let switchPage: (Int) -> Void
    let hide: () -> Void

    private var primaryMod: String { os == .mac ? "MetaLeft" : "ControlLeft" }

    private let extraKeys: [String] = [
        "ArrowLeft", "ArrowUp", "ArrowDown", "ArrowRight",
        "Delete", "Home", "End", "PageUp", "PageDown",
    ] + (1...12).map { "F\($0)" }

    var body: some View {
        VStack(spacing: 0) {
            if !state.activeModifiers.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "command.square.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.c3)
                    Text("组合待命：" + state.activeModifiers.map { KeyMap.label($0, os: os) }.joined(separator: " + ") + " + 任意键/点击")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("取消") {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        state.clearModifiers()
                    }
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.warn)
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Color(hex: 0x151B2E).opacity(0.96))
            } else if !state.composing.isEmpty {
                Text(state.composing).font(.callout).foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 4)
                    .background(Theme.c2.opacity(0.55), in: Capsule())
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.bottom, 4)
            }
            HStack(spacing: 4) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        modButton("ControlLeft")
                        modButton("MetaLeft")
                        modButton("AltLeft")
                        modButton("ShiftLeft")

                        Rectangle().fill(Color.white.opacity(0.18)).frame(width: 1, height: 22).padding(.horizontal, 2)

                        keyButton("Esc", highlight: .off) { press("Escape") }
                        keyButton("Tab", highlight: .off) { press("Tab") }

                        // 一键高频物理组合键：中文输入法下也能直接发送 ⌘/Ctrl+C/V/Z/A，无需切换面板
                        comboChip("复制") { state.chord([primaryMod, "KeyC"]) }
                        comboChip("粘贴") { state.chord([primaryMod, "KeyV"]) }
                        comboChip("撤销") { state.chord([primaryMod, "KeyZ"]) }
                        comboChip("全选") { state.chord([primaryMod, "KeyA"]) }

                        Rectangle().fill(Color.white.opacity(0.18)).frame(width: 1, height: 22).padding(.horizontal, 2)

                        ForEach(extraKeys, id: \.self) { k in
                            keyButton(KeyMap.label(k, os: os), highlight: .off) { press(k) }
                        }
                    }
                    .padding(.horizontal, 8)
                }

                if ShortcutProfiles.supports(os) {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        switchPage(page.selected == 1 ? 0 : 1)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: page.selected == 1 ? "keyboard" : "command")
                                .font(.system(size: 13, weight: .semibold))
                            Text(page.selected == 1 ? "输入法" : "组合键")
                                .font(.system(size: 12, weight: .semibold))
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .frame(height: 36)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(page.selected == 1 ? Theme.c2 : Color.white.opacity(0.18))
                        )
                    }
                    .buttonStyle(.plain)
                }

                Button(action: hide) {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 38)
                }
                .accessibilityLabel(L.t("hide_keyboard"))
            }
            .frame(height: 50)
            .background(Color(hex: 0x0F1320).opacity(0.96))
        }
        .preferredColorScheme(.dark)
    }

    private func press(_ code: String) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.65)
        state.press(code)
    }

    private func modButton(_ m: String) -> some View {
        let st = state.state(m)
        return keyButton(KeyMap.label(m, os: os), highlight: st) {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            state.toggle(m)
        }
    }

    private func comboChip(_ label: String, _ f: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred(intensity: 0.75)
            f()
        } label: {
            Text(label)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.c3)
                .frame(minWidth: 42, minHeight: 34)
                .padding(.horizontal, 7)
                .background(Theme.c2.opacity(0.2), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(Theme.c2.opacity(0.4), lineWidth: 0.8))
        }
        .buttonStyle(.plain)
    }

    private func keyButton(_ label: String, highlight: KeyboardState.Sticky, _ f: @escaping () -> Void) -> some View {
        Button(action: f) {
            Text(label).font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                .frame(minWidth: 38, minHeight: 34).padding(.horizontal, 6)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(highlight == .off ? Color.white.opacity(0.12) : (highlight == .locked ? Theme.c2 : Theme.c2.opacity(0.55)))
                )
                .overlay(alignment: .bottom) {
                    if highlight == .locked { Capsule().fill(.white).frame(width: 14, height: 2).padding(.bottom, 3) }
                }
        }
        .buttonStyle(.plain)
    }
}

/// 双标签「组合快捷键 & 自由组合键盘」抽屉：
/// - Tab 0「常用组合键」：置顶「+ 新建组合快捷键」按钮 + 高对比度 2 列快捷网格 + 管理/排序；
/// - Tab 1「自由组合键盘」：独立内置实体键布局（Ctrl / ⌘Cmd / ⌥Opt / Shift + QWERTY + F1-F12），彻底绕开中文输入法，任意多键组合随点随发。
struct ShortcutInputPanel: View {
    let state: KeyboardState
    let os: OsKind
    let page: InputPageState
    let switchPage: (Int) -> Void
    let hide: () -> Void
    let edit: (SavedShortcut) -> Void
    @State private var tab = 0 // 0 = 常用组合键, 1 = 自由组合键盘
    @State private var editing = false
    @State private var showFnLayer = false
    @State private var flashedShortcut: String?
    @State private var flashGeneration = 0

    var body: some View {
        let store = ShortcutStore.shared
        let items = store.list(for: os)
        VStack(spacing: 0) {
            // 顶部切换栏：常用组合键 / 自由组合键盘 + 切回系统输入法 / 收起
            HStack(spacing: 8) {
                HStack(spacing: 3) {
                    tabPill("常用组合键", selected: tab == 0) { tab = 0 }
                    tabPill("自由组合键盘", selected: tab == 1) { tab = 1 }
                }
                .padding(3)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                Spacer(minLength: 4)

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    switchPage(0)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "keyboard").font(.system(size: 12, weight: .semibold))
                        Text("输入法").font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)

                Button(action: hide) {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 32)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(hex: 0x0F1320))

            if tab == 0 {
                presetsView(store: store, items: items)
            } else {
                freeComboKeyboardView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Theme.bg)
        .ignoresSafeArea(.container, edges: .top)
        .preferredColorScheme(.dark)
    }

    private func tabPill(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(selected ? .white : Theme.sub)
                .padding(.horizontal, 11)
                .frame(height: 28)
                .background(selected ? Theme.c2 : Color.clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func presetsView(store: ShortcutStore, items: [SavedShortcut]) -> some View {
        VStack(spacing: 0) {
            // 置顶操作栏：醒目的「+ 新建组合快捷键」+ 方向导航 + 管理排序
            HStack(spacing: 6) {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    edit(SavedShortcut.custom())
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus.circle.fill").font(.system(size: 13, weight: .bold))
                        Text("新建组合键").font(.caption.weight(.bold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .frame(height: 30)
                    .background(Theme.c2, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)

                Button(editing ? "完成" : "管理") {
                    editing.toggle()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(editing ? Theme.c3 : Theme.sub)
                .padding(.horizontal, 9)
                .frame(height: 30)
                .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                navKey("←", "ArrowLeft")
                navKey("↑", "ArrowUp")
                navKey("↓", "ArrowDown")
                navKey("→", "ArrowRight")
                navKey("Del", "Delete")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)

            ScrollView {
                Group {
                    if editing {
                        LazyVStack(spacing: 6) {
                            ForEach(Array(items.indices), id: \.self) { index in
                                let item = items[index]
                                HStack(spacing: 4) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(item.label()).font(.subheadline.weight(.medium)).lineLimit(1)
                                        Text(chordBadge(item.codes)).font(.caption2).foregroundStyle(Theme.c3).lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    action("pencil", L.t("shortcut_edit")) { edit(item) }
                                    action("arrow.up", L.t("shortcut_move_up"), disabled: index == 0) {
                                        store.move(index, by: -1, for: os)
                                    }
                                    action("arrow.down", L.t("shortcut_move_down"), disabled: index == items.count - 1) {
                                        store.move(index, by: 1, for: os)
                                    }
                                    if item.isCustom {
                                        action("trash", L.t("delete")) { store.delete(item, for: os) }
                                    } else {
                                        Color.clear.frame(width: 36, height: 40)
                                    }
                                }
                                .foregroundStyle(.white)
                                .padding(.leading, 12)
                                .padding(.trailing, 4)
                                .frame(height: 44)
                                .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                            }
                        }
                    } else {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                            ForEach(items) { item in
                                Button {
                                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                    state.chord(item.codes)
                                    flashGeneration += 1
                                    let generation = flashGeneration
                                    flashedShortcut = item.id
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                                        if flashGeneration == generation { flashedShortcut = nil }
                                    }
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.label())
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                        Text(chordBadge(item.codes))
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(Theme.c3)
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                }
                                .buttonStyle(ShortcutTileStyle(highlighted: flashedShortcut == item.id))
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
        }
    }

    /// 内置实体键组合键盘：点修饰键（点 1 下单发，点 2 下锁定）+ 点任意字母/数字/功能键，彻底绕开中文输入法！
    private var freeComboKeyboardView: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 4) {
                // 修饰键栏（明确显示 Ctrl / ⌘Cmd / ⌥Opt / Shift）+ 实时状态
                HStack(spacing: 4) {
                    comboModKey("ControlLeft")
                    comboModKey("MetaLeft")
                    comboModKey("AltLeft")
                    comboModKey("ShiftLeft")
                    comboKey("Esc", "Escape", width: 40)
                    comboKey("Tab", "Tab", width: 38)
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        showFnLayer.toggle()
                    } label: {
                        Text(showFnLayer ? "ABC" : "F1-12")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(showFnLayer ? .white : Theme.c3)
                            .frame(minWidth: 44, minHeight: 30)
                            .background(showFnLayer ? Theme.c2 : Theme.c2.opacity(0.2),
                                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 8)
                .padding(.top, 4)

                if !state.activeModifiers.isEmpty {
                    HStack(spacing: 6) {
                        Text("已按住：" + state.activeModifiers.map { KeyMap.label($0, os: os) }.joined(separator: " + "))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.c3)
                        Text("（再点一下任意键即发送组合）")
                            .font(.caption2)
                            .foregroundStyle(Theme.sub)
                        Spacer()
                        Button("清空") { state.clearModifiers() }
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Theme.warn)
                            .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 10)
                }

                if showFnLayer {
                    VStack(spacing: 4) {
                        keyRow((1...6).map { ("F\($0)", "F\($0)") })
                        keyRow((7...12).map { ("F\($0)", "F\($0)") })
                        keyRow([("Home", "Home"), ("End", "End"), ("PgUp", "PageUp"), ("PgDn", "PageDown"), ("Del", "Delete"), ("PrtSc", "PrintScreen")])
                        keyRow([("-", "Minus"), ("=", "Equal"), ("[", "BracketLeft"), ("]", "BracketRight"), ("\\", "Backslash"), (";", "Semicolon"), ("'", "Quote"), (",", "Comma"), (".", "Period"), ("/", "Slash")])
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                } else {
                    VStack(spacing: 4) {
                        keyRow(["1","2","3","4","5","6","7","8","9","0"].map { ($0, "Digit\($0)") } + [("⌫", "Backspace")])
                        keyRow(["Q","W","E","R","T","Y","U","I","O","P"].map { ($0, "Key\($0)") })
                        keyRow(["A","S","D","F","G","H","J","K","L"].map { ($0, "Key\($0)") } + [("Enter", "Enter")])
                        keyRow(["Z","X","C","V","B","N","M"].map { ($0, "Key\($0)") } + [("↑", "ArrowUp"), ("Del", "Delete")])
                        HStack(spacing: 4) {
                            comboKey("空格 Space", "Space", flex: true)
                            comboKey("←", "ArrowLeft", width: 42)
                            comboKey("↓", "ArrowDown", width: 42)
                            comboKey("→", "ArrowRight", width: 42)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
            }
        }
    }

    private func keyRow(_ keys: [(String, String)]) -> some View {
        HStack(spacing: 4) {
            ForEach(Array(keys.enumerated()), id: \.offset) { _, pair in
                comboKey(pair.0, pair.1, flex: true)
            }
        }
    }

    private func comboModKey(_ code: String) -> some View {
        let st = state.state(code)
        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            state.toggle(code)
        } label: {
            Text(KeyMap.label(code, os: os))
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, minHeight: 30)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(st == .off ? Color.white.opacity(0.14) : (st == .locked ? Theme.c2 : Theme.c2.opacity(0.6)))
                )
                .overlay(alignment: .bottom) {
                    if st == .locked {
                        Capsule().fill(.white).frame(width: 14, height: 2).padding(.bottom, 3)
                    }
                }
        }
        .buttonStyle(.plain)
    }

    private func comboKey(_ label: String, _ code: String, width: CGFloat? = nil, flex: Bool = false) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.7)
            state.press(code)
        } label: {
            Text(label)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: flex ? .infinity : width, minHeight: 29)
                .background(Color.white.opacity(0.13), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func navKey(_ title: String, _ code: String) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.6)
            state.press(code)
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .frame(minWidth: 32, minHeight: 30)
                .padding(.horizontal, 4)
                .background(Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }

    private func chordBadge(_ codes: [String]) -> String {
        codes.map { KeyMap.label($0, os: os) }.joined(separator: " + ")
    }

    private func action(_ icon: String, _ label: String, disabled: Bool = false,
                        _ perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: icon).font(.system(size: 15, weight: .medium))
                .frame(width: 36, height: 40).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .disabled(disabled)
    }
}

private struct ShortcutTileStyle: ButtonStyle {
    let highlighted: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                Color.white.opacity(configuration.isPressed ? 0.29 : (highlighted ? 0.23 : 0.12)),
                in: RoundedRectangle(cornerRadius: 9)
            )
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// 手势说明（第一次进入远程画面时，菜单里也能打开）
struct GestureTips: View {
    let mode: Gestures.Mode
    let os: OsKind
    @Environment(\.dismiss) private var dismiss

    private var rows: [(String, String, String)] {
        switch mode {
        case .trackpad:
            return [("hand.point.up.left", "g_slide", "g_move_pointer"), ("hand.tap", "g_tap", "g_left_click"),
                    ("hand.point.up.braille", "g_hold_release", "g_right_click"), ("hand.draw", "g_hold_slide", "g_drag"),
                    ("hand.tap.fill", "g_two_tap", "g_right_click"), ("arrow.up.and.down", "g_two_slide", "g_scroll"),
                    ("arrow.up.left.and.arrow.down.right", "g_pinch", "g_zoom"), ("keyboard", "g_three_tap", "g_keyboard"),
                    ("computermouse", "g_mouse", "g_mouse_desc")]
        case .touch:
            return [("hand.tap", "g_tap", "g_click_there"), ("hand.point.up.braille", "g_long_press", "g_right_click_there"),
                    ("hand.draw", "g_slide", "g_drag"), ("hand.tap.fill", "g_two_tap", "g_right_click"),
                    ("arrow.up.and.down", "g_two_slide", "g_scroll"), ("arrow.up.left.and.arrow.down.right", "g_pinch", "g_zoom_pan"),
                    ("keyboard", "g_three_tap", "g_keyboard"), ("computermouse", "g_mouse", "g_mouse_desc")]
        default:
            return [("hand.tap", "g_tap", "g_same_as_phone"), ("hand.draw", "g_slide", "g_same_as_phone"),
                    ("arrow.up.left.and.arrow.down.right", "g_pinch", "g_same_as_phone"), ("keyboard", "g_three_tap", "g_keyboard")]
        }
    }

    private var title: String {
        switch mode {
        case .trackpad: return L.t("tips_trackpad")
        case .touch: return L.t("tips_touch")
        default: return L.t("tips_phone")
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(rows, id: \.1) { icon, g, what in
                        HStack(spacing: 14) {
                            Image(systemName: icon).font(.title3).foregroundStyle(Theme.c3).frame(width: 34)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L.t(g)).font(.headline)
                                Text(L.t(what)).font(.subheadline).foregroundStyle(Theme.sub)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    if mode == .trackpad || mode == .touch {
                        tipExtra("hand.tap.fill", "双击不松手拖动", "触控板模式零等待直接按住左键拖拽窗口或选文字")
                        tipExtra("plus.magnifyingglass", "双指双击", "在 1:1 适配与 2.0× 局部放大之间快速切换")
                        tipExtra("rectangle.split.2x1", "三指左右滑动", "切换远端桌面空间（Mac 空间 / Win 虚拟桌面）")
                        tipExtra("sidebar.squares.left", "横屏左右双翼", "左翼按住「左键」+ 右手滑画面可框选；右翼内嵌单指滚轮条")
                    }
                } footer: {
                    Text(L.t("tips_menu"))
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L.t("done")) { dismiss() } } }
        }
        .preferredColorScheme(.dark)
    }

    private func tipExtra(_ icon: String, _ title: String, _ desc: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.title3).foregroundStyle(Theme.c3).frame(width: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(desc).font(.subheadline).foregroundStyle(Theme.sub)
            }
        }
        .padding(.vertical, 4)
    }
}
