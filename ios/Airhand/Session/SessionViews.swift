import SwiftUI
import UIKit
import Observation

/// 画面还没来、断线重连、对方离线、会话结束时盖在画面上的那一层
struct SessionOverlay: View {
    let session: RemoteSession
    let ui: SessionUIState
    let close: () -> Void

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
                case .reconnecting:
                    spinner(L.t("session_reconnecting"))
                    button(L.t("disconnect"), close)
                case .waitingHost:
                    DeviceIcon(os: session.os, size: 64).opacity(0.7)
                    Text(L.t("session_waiting_host", session.hostName)).font(.title3.weight(.semibold)).foregroundStyle(.white)
                    Text(L.t("session_waiting_host_detail")).font(.subheadline).foregroundStyle(Theme.sub)
                    HStack(spacing: 12) {
                        button(L.t("retry")) { session.retryNow() }
                        button(L.t("disconnect"), close)
                    }
                case .ended(let p), .failed(let p):
                    Image(systemName: "bolt.horizontal.circle").font(.system(size: 48)).foregroundStyle(Theme.sub)
                    Text(L.t("session_ended")).font(.title3.weight(.semibold)).foregroundStyle(.white)
                    Text(Messages.problem(p)).font(.subheadline).foregroundStyle(Theme.sub).multilineTextAlignment(.center)
                    button(L.t("close"), close)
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
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 横屏模式下的可折叠迷你悬浮快捷胶囊（拇指热区一键唤出键盘 / 快捷键 / 虚拟鼠标 / 触控切换 / 菜单）
struct LandscapeQuickBar: View {
    let session: RemoteSession
    let ui: SessionUIState
    let virtualMouseOn: Bool
    let scrollBarOn: Bool
    let onKeyboard: () -> Void
    let onShortcuts: () -> Void
    let onToggleMode: () -> Void
    let onToggleScrollBar: () -> Void
    let onToggleMouse: () -> Void
    let onMenu: () -> Void
    var onLayoutChange: (() -> Void)? = nil

    @State private var expanded = true
    @State private var dimmed = false
    @State private var idleTick = 0

    var body: some View {
        HStack(spacing: 4) {
            if expanded {
                if !session.viewOnly {
                    pillBtn("keyboard", "键盘", tint: .white) { ping(); onKeyboard() }
                    pillBtn("command", "组合键", tint: .white) { ping(); onShortcuts() }
                    pillBtn("arrow.up.arrow.down", "滚轮", active: scrollBarOn) { ping(); onToggleScrollBar() }
                    pillBtn(
                        ui.effectiveMode == "touch" ? "hand.point.up.left.fill" : "rectangle.and.hand.point.up.left.fill",
                        ui.effectiveMode == "touch" ? "直触" : "触控",
                        active: ui.effectiveMode == "touch"
                    ) { ping(); onToggleMode() }
                    pillBtn("computermouse.fill", "鼠标", active: virtualMouseOn) { ping(); onToggleMouse() }
                }
                pillBtn("slider.horizontal.3", "更多") { ping(); onMenu() }
            }

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                ping()
                withAnimation(.spring(duration: 0.24)) { expanded.toggle() }
            } label: {
                if expanded {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Color.white.opacity(0.16), in: Circle())
                } else {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(session.stats?.direct == true ? Theme.good : Theme.c3)
                            .frame(width: 7, height: 7)
                        Image(systemName: "keyboard.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 11)
                    .frame(height: 34)
                    .background(Theme.c2.opacity(0.92), in: Capsule())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(expanded ? "收起快捷栏" : "展开快捷栏")
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 7)
        .padding(.vertical, 6)
        .background(Color(hex: 0x0F1320).opacity(0.92), in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.24), lineWidth: 1))
        .shadow(color: .black.opacity(0.55), radius: 14, y: 4)
        .opacity(dimmed ? 0.86 : 1.0)
        .animation(.easeOut(duration: 0.25), value: dimmed)
        .task(id: idleTick) {
            dimmed = false
            try? await Task.sleep(for: .seconds(3.5))
            if !Task.isCancelled { dimmed = true }
        }
        .onChange(of: expanded) { _, _ in onLayoutChange?() }
        .preferredColorScheme(.dark)
    }

    private func ping() { idleTick += 1 }

    private func pillBtn(_ icon: String, _ label: String, active: Bool = false, tint: Color = .white, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                Text(label)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(active ? .white : tint)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(active ? Theme.c2.opacity(0.88) : Color.white.opacity(0.14), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// 捏合缩放时的实时倍率胶囊，点一下即可 1:1 复原画面
struct ZoomBadgePill: View {
    let ui: SessionUIState
    let onReset: () -> Void
    @State private var visible = false

    var body: some View {
        Group {
            if ui.zoomScale > 1.05 && visible {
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
        .animation(.easeOut(duration: 0.2), value: visible)
        .task(id: ui.zoomPulse) {
            guard ui.zoomScale > 1.05 else {
                visible = false
                return
            }
            visible = true
            try? await Task.sleep(for: .seconds(2.4))
            if !Task.isCancelled { visible = false }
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

/// UU 远程风格双标签「组合快捷键 & 自由组合键盘」抽屉：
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
        VStack(spacing: 6) {
            // 修饰键栏（明确显示 Ctrl / ⌘Cmd / ⌥Opt / Shift）+ 实时状态
            HStack(spacing: 5) {
                comboModKey("ControlLeft")
                comboModKey("MetaLeft")
                comboModKey("AltLeft")
                comboModKey("ShiftLeft")
                comboKey("Esc", "Escape", width: 42)
                comboKey("Tab", "Tab", width: 40)
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    showFnLayer.toggle()
                } label: {
                    Text(showFnLayer ? "ABC" : "F1-12")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(showFnLayer ? .white : Theme.c3)
                        .frame(minWidth: 46, minHeight: 34)
                        .background(showFnLayer ? Theme.c2 : Theme.c2.opacity(0.2),
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 8)
            .padding(.top, 6)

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
                VStack(spacing: 6) {
                    keyRow((1...6).map { ("F\($0)", "F\($0)") })
                    keyRow((7...12).map { ("F\($0)", "F\($0)") })
                    keyRow([("Home", "Home"), ("End", "End"), ("PgUp", "PageUp"), ("PgDn", "PageDown"), ("Del", "Delete"), ("PrtSc", "PrintScreen")])
                    keyRow([("-", "Minus"), ("=", "Equal"), ("[", "BracketLeft"), ("]", "BracketRight"), ("\\", "Backslash"), (";", "Semicolon"), ("'", "Quote"), (",", "Comma"), (".", "Period"), ("/", "Slash")])
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            } else {
                VStack(spacing: 5) {
                    keyRow(["1","2","3","4","5","6","7","8","9","0"].map { ($0, "Digit\($0)") } + [("⌫", "Backspace")])
                    keyRow(["Q","W","E","R","T","Y","U","I","O","P"].map { ($0, "Key\($0)") })
                    keyRow(["A","S","D","F","G","H","J","K","L"].map { ($0, "Key\($0)") } + [("Enter", "Enter")])
                    keyRow(["Z","X","C","V","B","N","M"].map { ($0, "Key\($0)") } + [("↑", "ArrowUp"), ("Del", "Delete")])
                    HStack(spacing: 5) {
                        comboKey("空格 Space", "Space", flex: true)
                        comboKey("←", "ArrowLeft", width: 42)
                        comboKey("↓", "ArrowDown", width: 42)
                        comboKey("→", "ArrowRight", width: 42)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
            Spacer(minLength: 0)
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
                .frame(maxWidth: .infinity, minHeight: 34)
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
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: flex ? .infinity : width, minHeight: 34)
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
}
