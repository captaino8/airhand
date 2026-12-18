// UU-Remote–inspired zero-knowledge Lock-Screen Unlock sheet for iOS.
// Passwords live strictly in iOS Keychain (`UnlockVault`), gated by Face ID / Touch ID / passcode,
// and are typed straight over the E2E encrypted input channel to the remote host.

import SwiftUI

struct UnlockSheet: View {
    let app: AppModel
    let session: RemoteSession
    let onClose: () -> Void

    @State private var hasSaved = false
    @State private var editingPassword = false
    @State private var password = ""
    @State private var remember = true
    @State private var reveal = false
    @State private var busy = false
    @State private var errorText: String?

    private var hostKey: String? { session.activeHostKey }
    private var canSaveToKeychain: Bool { hostKey?.count == 64 }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Card(padding: 18) {
                        HStack(spacing: 14) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(Theme.warn.opacity(0.18))
                                    .frame(width: 48, height: 48)
                                Image(systemName: hasSaved && !editingPassword ? "faceid" : "lock.open.fill")
                                    .font(.system(size: 22, weight: .semibold))
                                    .foregroundStyle(Theme.warn)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                Text("解锁 \(session.hostName)")
                                    .font(.headline)
                                    .foregroundStyle(Theme.text)
                                Text("开机密码仅加密保存在本机钥匙串中，绝不上传至任何服务器。")
                                    .font(.caption)
                                    .foregroundStyle(Theme.sub)
                            }
                        }
                    }

                    if hasSaved && !editingPassword {
                        savedUnlockSection
                    } else {
                        manualUnlockSection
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
            .navigationTitle("锁屏解锁")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: onClose) { Image(systemName: "xmark") }
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { refreshSavedState() }
    }

    private var savedUnlockSection: some View {
        VStack(spacing: 12) {
            Button {
                Task { await unlockWithSaved() }
            } label: {
                if busy {
                    ProgressView().tint(.white)
                } else {
                    Label("一键验证并解锁电脑", systemImage: "lock.open.fill")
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
                    Label("更新密码", systemImage: "key.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle(tint: Theme.c3))

                Button {
                    if let hk = hostKey {
                        try? UnlockVault.delete(hostKey: hk)
                    }
                    refreshSavedState()
                    app.show("已清除本机保存的解锁密码")
                } label: {
                    Label("清除密码", systemImage: "trash")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle(tint: Theme.bad))
            }
        }
    }

    private var manualUnlockSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "key.fill")
                    .foregroundStyle(Theme.faint)
                Group {
                    if reveal {
                        TextField("", text: $password, prompt: Text("输入电脑锁屏 / 登录密码").foregroundStyle(Theme.faint))
                    } else {
                        SecureField("", text: $password, prompt: Text("输入电脑锁屏 / 登录密码").foregroundStyle(Theme.faint))
                    }
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .foregroundStyle(Theme.text)
                Button { reveal.toggle() } label: {
                    Image(systemName: reveal ? "eye.slash" : "eye")
                        .foregroundStyle(Theme.sub)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
            .background(Theme.cardHi, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.stroke))

            if canSaveToKeychain {
                Toggle(isOn: $remember) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("记住密码（仅存本机钥匙串）")
                            .font(.subheadline)
                            .foregroundStyle(Theme.text)
                        Text("下次解锁时可通过面容 ID / 触控 ID 一键输入")
                            .font(.caption)
                            .foregroundStyle(Theme.sub)
                    }
                }
                .tint(Theme.c2)
            }

            Button {
                Task { await unlockWithEnteredPassword() }
            } label: {
                if busy {
                    ProgressView().tint(.white)
                } else {
                    Text(editingPassword ? "保存并立即解锁" : "立即解锁")
                }
            }
            .buttonStyle(PrimaryButtonStyle(enabled: !password.isEmpty && !busy))
            .disabled(password.isEmpty || busy)

            if editingPassword && hasSaved {
                Button("返回一键解锁") {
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

    private func refreshSavedState() {
        if let hk = hostKey {
            hasSaved = UnlockVault.hasPassword(hostKey: hk)
        } else {
            hasSaved = false
        }
        if !hasSaved { editingPassword = false }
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
            let pw = try await UnlockVault.readWithBiometrics(hostKey: hk, reason: "解锁 \(session.hostName)")
            await sendUnlockSequence(pw)
            app.show("已发送锁屏解锁密码")
            onClose()
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func unlockWithEnteredPassword() async {
        guard !password.isEmpty else { return }
        busy = true
        errorText = nil
        defer { busy = false }
        if remember, let hk = hostKey {
            do {
                try UnlockVault.save(hostKey: hk, password: password)
                hasSaved = true
            } catch {
                errorText = error.localizedDescription
                return
            }
        }
        let pw = password
        password = ""
        await sendUnlockSequence(pw)
        app.show(remember && canSaveToKeychain ? "已发送解锁密码并保存到本机钥匙串" : "已发送锁屏解锁密码")
        onClose()
    }

    /// 唤醒锁屏输入焦点 -> 短暂等待 -> 发送密码文本 -> 回车确认
    private func sendUnlockSequence(_ pw: String) async {
        session.input(Input.chord(["Enter"]), now: true)
        try? await Task.sleep(for: .milliseconds(260))
        session.typeText(pw)
        try? await Task.sleep(for: .milliseconds(160))
        session.input(Input.chord(["Enter"]), now: true)
    }
}
