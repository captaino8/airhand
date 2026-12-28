// Frosted-glass Lock-Screen Unlock overlay & management sheet for iOS.
// * Listens to real host `LockState` over the verified Noise session.
// * Sends credentials via `Commands.unlock` (host LaunchDaemon / Windows secure desktop), NOT raw keystrokes.
// * Supports zero-popup silent auto-unlock (with optional Face ID double-verification).
// * Commits/updates the local Keychain entry ONLY after the remote host confirms `unlocked`.

import SwiftUI
import UIKit

private func hostPasswordPhrase(for session: RemoteSession) -> String {
    switch session.os {
    case .mac: return "macOS 登录密码"
    case .windows: return "Windows 开机密码"
    default: return "系统登录密码"
    }
}

private func unlockErrorText(_ result: String, phrase: String, wasAutoOutdated: Bool) -> String {
    switch result {
    case "failed":
        return wasAutoOutdated
            ? "已保存的密码无法解锁，如电脑已修改密码请重新输入\(phrase)（解锁成功后自动更新）"
            : "解锁未生效：请确认\(phrase)正确；若为 macOS 请确认已在被控端「设置 → 本机」启用锁屏解锁服务"
    case "circuitOpen":
        return "连续解锁失败，已触发 5 分钟防锁号保护"
    case "daemonRequired":
        return "请在被控端「设置 → 本机」一键启用「锁屏解锁服务」后重试"
    case "unsupported":
        return "当前被控端暂不支持远程自动解锁"
    case "unlocked":
        return "远端屏幕已解锁"
    case "notLocked":
        return "远端屏幕当前未锁定"
    default:
        return "解锁失败（\(result)）"
    }
}

/// 挂载在远程画面上的居中毛玻璃解锁浮层（未锁屏时不拦截任何触摸）。
struct SessionUnlockOverlay: View {
    let app: AppModel
    @Bindable var session: RemoteSession
    let onBlockingChange: (Bool) -> Void

    @State private var vaultMeta: UnlockVaultMeta?
    @State private var showManual = false
    @State private var outdatedPrompt = false
    @State private var minimized = false
    @State private var password = ""
    @State private var reveal = false
    @State private var remember = true
    @State private var busy = false
    @State private var busyWatchdog: Task<Void, Never>?
    @State private var localError: String?
    @State private var statusToast: String?
    @State private var autoTriedThisLock = false
    @State private var lastSource: AttemptSource?
    @State private var pendingSave: PendingSave?
    @State private var shakeOffset: CGFloat = 0

    private enum AttemptSource { case auto, manual }
    private struct PendingSave {
        let hostKey: String
        let password: String
        let remember: Bool
        let isUpdate: Bool
    }

    private var lockState: RemoteSession.LockState? { session.lockState }
    private var hostKey: String? { session.activeHostKey }
    private var canSaveToKeychain: Bool { hostKey?.count == 64 }
    private var phrase: String { hostPasswordPhrase(for: session) }
    private var isShowingCard: Bool { lockState?.locked == true && !minimized }

    var body: some View {
        ZStack {
            if lockState?.locked == true {
                if minimized {
                    VStack {
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation(.spring(duration: 0.28)) { minimized = false }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "lock.fill")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(Theme.warn)
                                Text("被控端已锁屏 · 点击快捷解锁")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.white)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(Color(hex: 0x101422).opacity(0.92), in: Capsule())
                            .overlay(Capsule().stroke(Theme.warn.opacity(0.55), lineWidth: 1))
                            .shadow(color: .black.opacity(0.45), radius: 12, y: 4)
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 14)
                        Spacer()
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                } else {
                    Color.black.opacity(0.42)
                        .ignoresSafeArea()
                        .transition(.opacity)

                    GeometryReader { geo in
                        ScrollView(.vertical, showsIndicators: false) {
                            VStack {
                                Spacer(minLength: 16)
                                unlockCard
                                    .offset(x: shakeOffset)
                                    .padding(.horizontal, 20)
                                Spacer(minLength: 16)
                            }
                            .frame(maxWidth: .infinity, minHeight: geo.size.height)
                        }
                        .scrollDismissesKeyboard(.interactively)
                    }
                    .transition(.scale(scale: 0.94).combined(with: .opacity))
                }
            } else if let statusToast {
                VStack {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Theme.good)
                        Text(statusToast)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color(hex: 0x101422).opacity(0.92), in: Capsule())
                    .overlay(Capsule().stroke(Theme.good.opacity(0.55), lineWidth: 1))
                    .shadow(color: .black.opacity(0.45), radius: 10, y: 4)
                    .padding(.top, 14)
                    .onTapGesture {
                        withAnimation { self.statusToast = nil }
                        session.clearLockResult()
                    }
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.28), value: lockState?.locked == true)
        .animation(.spring(duration: 0.25), value: minimized)
        .animation(.spring(duration: 0.25), value: statusToast)
        .preferredColorScheme(.dark)
        .onAppear {
            refreshVault()
            onBlockingChange(isShowingCard)
            maybeAutoUnlock()
        }
        .onChange(of: isShowingCard) { _, blocking in
            onBlockingChange(blocking)
        }
        .onChange(of: session.activeHostKey) { _, _ in
            refreshVault()
            maybeAutoUnlock()
        }
        .onChange(of: lockState) { _, next in
            handleLockStateChange(next)
        }
        .onDisappear {
            busyWatchdog?.cancel()
            busyWatchdog = nil
        }
    }

    private var useSavedView: Bool {
        vaultMeta != nil && !showManual && !outdatedPrompt
    }

    private var errorText: String? {
        if let localError, !localError.isEmpty { return localError }
        if let res = lockState?.result, res != "unlocked", res != "notLocked" {
            return unlockErrorText(res, phrase: phrase, wasAutoOutdated: outdatedPrompt)
        }
        return nil
    }

    private var unlockCard: some View {
        VStack(spacing: 16) {
            // 顶部栏：收起查看画面
            HStack {
                HStack(spacing: 6) {
                    Circle().fill(Theme.warn).frame(width: 7, height: 7)
                    Text("已锁定")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.warn)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Theme.warn.opacity(0.14), in: Capsule())

                Spacer()

                Button {
                    withAnimation(.spring(duration: 0.24)) { minimized = true }
                } label: {
                    HStack(spacing: 4) {
                        Text("收起")
                            .font(.caption.weight(.medium))
                        Image(systemName: "chevron.up")
                            .font(.caption2.weight(.bold))
                    }
                    .foregroundStyle(Theme.sub)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            // 居中主机图标与名称
            VStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [Theme.c1.opacity(0.28), Theme.c3.opacity(0.22)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 58, height: 58)
                        .overlay(Circle().stroke(Color.white.opacity(0.16), lineWidth: 1))
                    Image(systemName: busy ? "lock.open.rotation" : (useSavedView && vaultMeta?.requireBiometric == true ? "faceid" : "lock.fill"))
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.white)
                }

                Text(session.hostName)
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Text(outdatedPrompt
                     ? "电脑密码可能已变更，请输入新的\(phrase)"
                     : (useSavedView ? "已在本机加密记住密码" : "输入\(phrase)一键解锁桌面"))
                    .font(.caption)
                    .foregroundStyle(outdatedPrompt ? Theme.warn : Theme.sub)
                    .multilineTextAlignment(.center)
            }

            if useSavedView {
                VStack(spacing: 12) {
                    Button {
                        Task { await triggerSavedUnlock(source: .auto) }
                    } label: {
                        HStack(spacing: 8) {
                            if busy {
                                ProgressView().tint(.white)
                                Text("正在解锁电脑…")
                            } else {
                                Image(systemName: vaultMeta?.requireBiometric == true ? "faceid" : "lock.open.fill")
                                Text(vaultMeta?.requireBiometric == true ? "面容验证并解锁" : "一键解锁电脑")
                            }
                        }
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                    }
                    .buttonStyle(PrimaryButtonStyle(enabled: !busy))
                    .disabled(busy)

                    HStack(spacing: 16) {
                        Button("手动输入 / 更新密码") {
                            withAnimation {
                                showManual = true
                                password = ""
                                localError = nil
                            }
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.c3)

                        Button("清除密码") {
                            if let hk = hostKey { try? UnlockVault.delete(hostKey: hk) }
                            refreshVault()
                            showManual = true
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.bad.opacity(0.9))
                    }
                }
            } else {
                VStack(spacing: 12) {
                    HStack(spacing: 8) {
                        Group {
                            if reveal {
                                TextField("", text: $password, prompt: Text("输入\(phrase)").foregroundStyle(Theme.faint))
                            } else {
                                SecureField("", text: $password, prompt: Text("输入\(phrase)").foregroundStyle(Theme.faint))
                            }
                        }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit { submitManual() }
                        .foregroundStyle(.white)

                        Button { reveal.toggle() } label: {
                            Image(systemName: reveal ? "eye.slash" : "eye")
                                .font(.subheadline)
                                .foregroundStyle(Theme.sub)
                                .frame(width: 30, height: 30)
                        }
                        .buttonStyle(.plain)

                        Button(action: submitManual) {
                            ZStack {
                                Circle()
                                    .fill(!password.isEmpty && !busy ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Color.white.opacity(0.12)))
                                    .frame(width: 34, height: 34)
                                if busy {
                                    ProgressView().controlSize(.mini).tint(.white)
                                } else {
                                    Image(systemName: "arrow.right")
                                        .font(.system(size: 14, weight: .bold))
                                        .foregroundStyle(!password.isEmpty ? .white : Theme.faint)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(password.isEmpty || busy)
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, 7)
                    .frame(height: 48)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(Color.white.opacity(0.16), lineWidth: 1))

                    if canSaveToKeychain {
                        Toggle(isOn: $remember) {
                            Text(vaultMeta != nil ? "解锁成功后自动更新记住的密码" : "记住密码，下次连上自动解锁")
                                .font(.caption)
                                .foregroundStyle(Theme.sub)
                        }
                        .tint(Theme.c2)
                        .padding(.horizontal, 4)
                    }

                    if vaultMeta != nil && !outdatedPrompt {
                        Button("返回已存密码一键解锁") {
                            withAnimation {
                                showManual = false
                                password = ""
                                localError = nil
                            }
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.sub)
                    }
                }
            }

            if lockState?.canUnlock == false {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .font(.caption)
                        .foregroundStyle(Theme.warn)
                    Text("当前被控端尚未开启锁屏解锁服务，请在电脑端「设置 → 本机」启用后再试。")
                        .font(.caption)
                        .foregroundStyle(Theme.warn)
                        .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Theme.warn.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if let errorText {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(Theme.bad)
                    Text(errorText)
                        .font(.caption)
                        .foregroundStyle(Theme.bad)
                        .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Theme.bad.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            Text("开机密码仅加密保存在本机钥匙串中，绝不上传云端")
                .font(.caption2)
                .foregroundStyle(Theme.faint)
        }
        .padding(20)
        .frame(maxWidth: 360)
        .background(Color(hex: 0x111524).opacity(0.94), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(Color.white.opacity(0.16), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.55), radius: 28, y: 12)
    }

    private func refreshVault() {
        if let hk = hostKey {
            vaultMeta = UnlockVault.meta(hostKey: hk)
        } else {
            vaultMeta = nil
        }
        if vaultMeta == nil { showManual = true }
    }

    private func maybeAutoUnlock() {
        guard lockState?.locked == true,
              lockState?.canUnlock == true,
              let meta = vaultMeta,
              meta.autoUnlock,
              !autoTriedThisLock,
              !busy else { return }
        autoTriedThisLock = true
        Task { await triggerSavedUnlock(source: .auto) }
    }

    private func startBusyWatchdog() {
        busyWatchdog?.cancel()
        busyWatchdog = Task {
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard busy else { return }
                busy = false
                pendingSave = nil
                showManual = true
                localError = "解锁请求超时，请检查被控端锁屏解锁服务是否正常运行后重试"
            }
        }
    }

    private func cancelBusyWatchdog() {
        busyWatchdog?.cancel()
        busyWatchdog = nil
    }

    private func triggerSavedUnlock(source: AttemptSource) async {
        guard let hk = hostKey, !busy else { return }
        busy = true
        localError = nil
        lastSource = source
        startBusyWatchdog()
        do {
            let pw = try await UnlockVault.readForUnlock(hostKey: hk, reason: "解锁 \(session.hostName)")
            session.sendUnlock(pw)
        } catch {
            cancelBusyWatchdog()
            busy = false
            localError = error.localizedDescription
            showManual = true
        }
    }

    private func submitManual() {
        guard !password.isEmpty, !busy else { return }
        busy = true
        localError = nil
        startBusyWatchdog()
        let pw = password
        password = ""
        lastSource = .manual
        if remember, let hk = hostKey, hk.count == 64 {
            pendingSave = PendingSave(hostKey: hk, password: pw, remember: true, isUpdate: vaultMeta != nil)
        } else {
            pendingSave = nil
        }
        session.sendUnlock(pw)
    }

    private func handleLockStateChange(_ next: RemoteSession.LockState?) {
        guard let next else {
            cancelBusyWatchdog()
            busy = false
            autoTriedThisLock = false
            pendingSave = nil
            return
        }
        if !next.locked {
            cancelBusyWatchdog()
            busy = false
            autoTriedThisLock = false
            minimized = false
            showManual = false
            outdatedPrompt = false
            localError = nil

            if let pending = pendingSave {
                pendingSave = nil
                if pending.remember && (next.result == "unlocked" || next.result == nil) {
                    let bio = vaultMeta?.requireBiometric ?? false
                    if (try? UnlockVault.save(hostKey: pending.hostKey, password: pending.password, autoUnlock: true, requireBiometric: bio)) != nil {
                        refreshVault()
                        showSuccessToast(pending.isUpdate ? "已解锁，并自动更新记住的密码" : "已解锁，已记住密码（下次自动解锁）")
                    } else {
                        showSuccessToast("远端屏幕已解锁")
                    }
                } else if next.result == "unlocked" {
                    showSuccessToast("远端屏幕已解锁")
                }
            } else if next.result == "unlocked" {
                showSuccessToast("远端屏幕已解锁")
            }
            return
        }

        // Still locked: check if an unlock attempt returned an error result.
        if let res = next.result, res != "unlocked" {
            cancelBusyWatchdog()
            pendingSave = nil
            busy = false
            showManual = true
            minimized = false
            triggerShake()
            if res == "failed", lastSource == .auto, vaultMeta != nil {
                outdatedPrompt = true
                remember = true
            }
        } else {
            refreshVault()
            maybeAutoUnlock()
        }
    }

    private func showSuccessToast(_ text: String) {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        withAnimation { statusToast = text }
        Task {
            try? await Task.sleep(for: .seconds(2.4))
            await MainActor.run {
                if statusToast == text {
                    withAnimation { statusToast = nil }
                    session.clearLockResult()
                }
            }
        }
    }

    private func triggerShake() {
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        withAnimation(.linear(duration: 0.06)) { shakeOffset = -10 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            withAnimation(.linear(duration: 0.06)) { shakeOffset = 10 }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            withAnimation(.linear(duration: 0.06)) { shakeOffset = -6 }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            withAnimation(.spring(duration: 0.16)) { shakeOffset = 0 }
        }
    }
}

/// 按需打开的锁屏解锁与密码管理面板（从快捷栏 / 菜单进入）
struct UnlockSheet: View {
    let app: AppModel
    @Bindable var session: RemoteSession
    let onClose: () -> Void

    @State private var meta: UnlockVaultMeta?
    @State private var editingPassword = false
    @State private var password = ""
    @State private var remember = true
    @State private var reveal = false
    @State private var busy = false
    @State private var errorText: String?
    @State private var pendingSave: (hostKey: String, password: String)?
    @State private var watchdog: Task<Void, Never>?

    private var hostKey: String? { session.activeHostKey }
    private var canSaveToKeychain: Bool { hostKey?.count == 64 }
    private var phrase: String { hostPasswordPhrase(for: session) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Card(padding: 16) {
                        HStack(spacing: 14) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(Theme.warn.opacity(0.18))
                                    .frame(width: 46, height: 46)
                                Image(systemName: meta != nil && !editingPassword ? "lock.shield.fill" : "lock.open.fill")
                                    .font(.system(size: 21, weight: .semibold))
                                    .foregroundStyle(Theme.warn)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                Text("自动解锁 · \(session.hostName)")
                                    .font(.headline)
                                    .foregroundStyle(Theme.text)
                                Text("通过端到端加密通道直达主机锁屏服务，密码仅保存在本机钥匙串，绝不上传服务器。")
                                    .font(.caption)
                                    .foregroundStyle(Theme.sub)
                            }
                        }
                    }

                    if let m = meta, !editingPassword {
                        savedSection(m)
                    } else {
                        manualSection
                    }

                    if let errorText, !errorText.isEmpty {
                        Label(errorText, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(Theme.bad)
                    }
                }
                .padding(20)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("锁屏解锁与安全")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: onClose) { Image(systemName: "xmark") }
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { refreshMeta() }
        .onDisappear {
            watchdog?.cancel()
            watchdog = nil
        }
        .onChange(of: session.lockState) { _, next in
            guard busy || pendingSave != nil, let next else { return }
            if !next.locked {
                watchdog?.cancel()
                watchdog = nil
                busy = false
                if let p = pendingSave {
                    pendingSave = nil
                    try? UnlockVault.save(hostKey: p.hostKey, password: p.password, autoUnlock: true, requireBiometric: meta?.requireBiometric ?? false)
                    refreshMeta()
                    app.show("已解锁，并已保存密码到本机钥匙串")
                } else {
                    app.show("远端屏幕已解锁")
                }
                onClose()
            } else if let res = next.result, res != "unlocked" {
                watchdog?.cancel()
                watchdog = nil
                busy = false
                pendingSave = nil
                errorText = unlockErrorText(res, phrase: phrase, wasAutoOutdated: false)
            }
        }
    }

    private func savedSection(_ m: UnlockVaultMeta) -> some View {
        VStack(spacing: 14) {
            Card(padding: 14) {
                VStack(spacing: 12) {
                    Toggle(isOn: Binding(
                        get: { m.autoUnlock },
                        set: { on in updateFlags(auto: on, bio: m.requireBiometric) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("连上锁屏时静默自动解锁").font(.subheadline).foregroundStyle(Theme.text)
                            Text("连接锁屏设备时自动解锁进入桌面，无需手动输入").font(.caption).foregroundStyle(Theme.sub)
                        }
                    }
                    .tint(Theme.c2)

                    Divider().overlay(Theme.stroke)

                    Toggle(isOn: Binding(
                        get: { m.requireBiometric },
                        set: { bio in updateFlags(auto: m.autoUnlock, bio: bio) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("面容 ID / 触控 ID 双重验证").font(.subheadline).foregroundStyle(Theme.text)
                            Text("自动解锁前需本机生物识别确认").font(.caption).foregroundStyle(Theme.sub)
                        }
                    }
                    .tint(Theme.c2)
                }
            }

            Button {
                Task { await unlockWithSaved() }
            } label: {
                if busy {
                    ProgressView().tint(.white)
                } else {
                    Label("立即发送解锁", systemImage: "lock.open.fill")
                }
            }
            .buttonStyle(PrimaryButtonStyle(enabled: !busy))
            .disabled(busy)

            HStack(spacing: 10) {
                Button {
                    withAnimation {
                        editingPassword = true
                        password = ""
                        errorText = nil
                    }
                } label: {
                    Label("更新密码", systemImage: "key.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle(tint: Theme.c3))

                Button {
                    if let hk = hostKey { try? UnlockVault.delete(hostKey: hk) }
                    refreshMeta()
                    app.show("已清除本机保存的解锁密码")
                } label: {
                    Label("清除密码", systemImage: "trash").frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle(tint: Theme.bad))
            }
        }
    }

    private var manualSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "key.fill").foregroundStyle(Theme.faint)
                Group {
                    if reveal {
                        TextField("", text: $password, prompt: Text("输入\(phrase)").foregroundStyle(Theme.faint))
                    } else {
                        SecureField("", text: $password, prompt: Text("输入\(phrase)").foregroundStyle(Theme.faint))
                    }
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .foregroundStyle(Theme.text)
                Button { reveal.toggle() } label: {
                    Image(systemName: reveal ? "eye.slash" : "eye").foregroundStyle(Theme.sub)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
            .background(Theme.cardHi, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.stroke))

            if canSaveToKeychain {
                Toggle(isOn: $remember) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("记住密码，下次自动解锁").font(.subheadline).foregroundStyle(Theme.text)
                        Text("仅保存在本机钥匙串，绝不上传云端").font(.caption).foregroundStyle(Theme.sub)
                    }
                }
                .tint(Theme.c2)
            }

            Button {
                submitManual()
            } label: {
                Text(editingPassword ? "保存并尝试解锁" : "立即发送解锁")
            }
            .buttonStyle(PrimaryButtonStyle(enabled: !password.isEmpty && !busy))
            .disabled(password.isEmpty || busy)

            if editingPassword && meta != nil {
                Button("返回密码管理") {
                    withAnimation {
                        editingPassword = false
                        password = ""
                        errorText = nil
                    }
                }
                .font(.subheadline)
                .foregroundStyle(Theme.sub)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func refreshMeta() {
        if let hk = hostKey {
            meta = UnlockVault.meta(hostKey: hk)
        } else {
            meta = nil
        }
        if meta == nil { editingPassword = false }
    }

    private func updateFlags(auto: Bool, bio: Bool) {
        guard let hk = hostKey else { return }
        if let updated = try? UnlockVault.updateFlags(hostKey: hk, autoUnlock: auto, requireBiometric: bio) {
            meta = updated
        }
    }

    private func unlockWithSaved() async {
        guard let hk = hostKey else {
            errorText = "尚未获取主机身份公钥，请手动输入密码"
            editingPassword = true
            return
        }
        busy = true
        errorText = nil
        defer { busy = false }
        do {
            let pw = try await UnlockVault.readForUnlock(hostKey: hk, reason: "解锁 \(session.hostName)")
            session.sendUnlock(pw)
            app.show("已发送锁屏解锁指令")
            onClose()
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func submitManual() {
        guard !password.isEmpty, !busy else { return }
        let pw = password
        password = ""
        errorText = nil
        if session.lockState?.locked == true {
            // 锁屏中：等远端确认解锁成功后再写入钥匙串，防止错误密码覆盖已存密码
            busy = true
            if remember, let hk = hostKey, hk.count == 64 {
                pendingSave = (hk, pw)
            } else {
                pendingSave = nil
            }
            watchdog?.cancel()
            watchdog = Task {
                try? await Task.sleep(for: .seconds(12))
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard busy else { return }
                    busy = false
                    pendingSave = nil
                    errorText = "解锁请求超时，请检查被控端锁屏解锁服务状态"
                }
            }
            session.sendUnlock(pw)
        } else {
            // 未锁屏：直接预存密码到本机钥匙串，下次锁屏即可自动解锁
            if remember, let hk = hostKey, hk.count == 64 {
                try? UnlockVault.save(hostKey: hk, password: pw, autoUnlock: true, requireBiometric: meta?.requireBiometric ?? false)
                refreshMeta()
                app.show("已保存解锁密码到本机钥匙串")
            } else {
                session.sendUnlock(pw)
                app.show("已通过加密通道发送解锁指令")
            }
            onClose()
        }
    }
}
