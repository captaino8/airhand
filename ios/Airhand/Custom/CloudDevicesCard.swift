// UU-Remote–inspired Account login/register card and profile sheet for iOS.
// Uses unified `AccountStore` from `AppModel`; hides technical Sidecar URL behind an optional disclosure.

import SwiftUI

struct AccountAuthCard: View {
    @Bindable var app: AppModel
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var inviteCode: String = ""
    @State private var registerMode: Bool = false
    @State private var showAdvanced: Bool = false
    @State private var customServerURL: String = ""

    var body: some View {
        Card(padding: 20) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Theme.softGradient)
                            .frame(width: 44, height: 44)
                        Image(systemName: "person.crop.circle.badge.checkmark")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(registerMode ? "注册 Airhand 账号" : "登录账号，免协助码直连")
                            .font(.headline)
                            .foregroundStyle(Theme.text)
                        Text("同账号下的电脑自动同步，点击即连")
                            .font(.caption)
                            .foregroundStyle(Theme.sub)
                    }
                }

                VStack(spacing: 10) {
                    styledField(
                        icon: "person",
                        placeholder: "手机号或邮箱",
                        text: $username,
                        keyboard: .emailAddress
                    )
                    styledSecureField(
                        icon: "lock",
                        placeholder: "密码",
                        text: $password
                    )
                    if registerMode {
                        styledField(
                            icon: "ticket",
                            placeholder: "邀请码（如服务器已开启）",
                            text: $inviteCode,
                            keyboard: .asciiCapable
                        )
                    }
                }

                if let err = app.account.errorMessage, !err.isEmpty {
                    Label(err, systemImage: "exclamationmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(Theme.bad)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button {
                    Task { await submit() }
                } label: {
                    if app.account.busy {
                        ProgressView().tint(.white)
                    } else {
                        Text(registerMode ? "注册并登录" : "立即登录")
                    }
                }
                .buttonStyle(PrimaryButtonStyle(enabled: canSubmit))
                .disabled(!canSubmit || app.account.busy)

                HStack {
                    Button(registerMode ? "已有账号？去登录" : "没有账号？首次注册") {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            registerMode.toggle()
                            app.account.errorMessage = nil
                        }
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.c3)

                    Spacer()

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { showAdvanced.toggle() }
                    } label: {
                        HStack(spacing: 4) {
                            Text("服务器")
                            Image(systemName: showAdvanced ? "chevron.up" : "chevron.down")
                                .font(.caption2)
                        }
                        .font(.caption)
                        .foregroundStyle(Theme.faint)
                    }
                }

                if showAdvanced {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("账号服务地址（默认已配置）")
                            .font(.caption)
                            .foregroundStyle(Theme.sub)
                        styledField(
                            icon: "server.rack",
                            placeholder: AccountStore.defaultBakedURL,
                            text: $customServerURL,
                            keyboard: .URL
                        )
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
        .onAppear {
            if username.isEmpty { username = app.account.username }
            if customServerURL.isEmpty { customServerURL = app.account.effectiveServerURL }
        }
    }

    private var canSubmit: Bool {
        !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty
    }

    private func submit() async {
        let trimmedUrl = customServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedUrl.isEmpty, trimmedUrl != app.account.serverURL {
            app.account.updateServerURL(trimmedUrl)
        }
        let ok = await app.account.authenticate(
            username: username,
            password: password,
            inviteCode: inviteCode,
            register: registerMode
        ) { server, fp in
            app.syncRelayFromCloud(server: server, fingerprint: fp)
        }
        if ok {
            password = ""
            app.show("已登录 @\(app.account.username)")
        }
    }

    private func styledField(icon: String, placeholder: String, text: Binding<String>, keyboard: UIKeyboardType) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.subheadline)
                .foregroundStyle(Theme.faint)
                .frame(width: 20)
            TextField("", text: text, prompt: Text(placeholder).foregroundStyle(Theme.faint))
                .keyboardType(keyboard)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .foregroundStyle(Theme.text)
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
        .background(Theme.cardHi, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(Theme.stroke))
    }

    private func styledSecureField(icon: String, placeholder: String, text: Binding<String>) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.subheadline)
                .foregroundStyle(Theme.faint)
                .frame(width: 20)
            SecureField("", text: text, prompt: Text(placeholder).foregroundStyle(Theme.faint))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .foregroundStyle(Theme.text)
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
        .background(Theme.cardHi, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(Theme.stroke))
    }
}

struct AccountProfileSheet: View {
    @Bindable var app: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmSignOut = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    Card(padding: 20) {
                        HStack(spacing: 14) {
                            ZStack {
                                Circle().fill(Theme.gradient).frame(width: 52, height: 52)
                                Text(String(app.account.username.prefix(1)).uppercased())
                                    .font(.title2.weight(.bold))
                                    .foregroundStyle(.white)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                Text(app.account.username)
                                    .font(.title3.weight(.bold))
                                    .foregroundStyle(Theme.text)
                                Label("同账号免协助码直连已启用", systemImage: "checkmark.shield.fill")
                                    .font(.caption)
                                    .foregroundStyle(Theme.good)
                            }
                            Spacer()
                        }
                    }

                    Card(padding: 16) {
                        VStack(spacing: 14) {
                            infoRow("云端设备", value: "\(app.account.devices.count) 台（\(app.account.devices.filter(\.online).count) 台在线）")
                            Divider().overlay(Theme.stroke)
                            infoRow("当前中继", value: app.settings.server.isEmpty ? "未配置" : app.settings.server)
                            Divider().overlay(Theme.stroke)
                            infoRow("账号服务", value: app.account.effectiveServerURL)
                        }
                    }

                    VStack(spacing: 10) {
                        Button {
                            Task {
                                await app.account.syncRelays { s, fp in app.syncRelayFromCloud(server: s, fingerprint: fp) }
                                await app.account.refreshDevices()
                                app.show("已同步云端设备与中继配置")
                            }
                        } label: {
                            Label("立即同步设备与中继", systemImage: "arrow.triangle.2.circlepath")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(SecondaryButtonStyle(tint: Theme.c3))
                        .disabled(app.account.busy)

                        Button {
                            confirmSignOut = true
                        } label: {
                            Label("退出登录", systemImage: "rectangle.portrait.and.arrow.right")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(SecondaryButtonStyle(tint: Theme.bad))
                    }
                }
                .padding(20)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("账号信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .confirmationDialog("确定退出当前账号？", isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button("退出登录", role: .destructive) {
                    Task {
                        await app.account.signOut()
                        dismiss()
                        app.show("已退出登录")
                    }
                }
            } message: {
                Text("退出后将清除本机的云端设备同步与同账号免密信任，可随时重新登录。")
            }
        }
        .preferredColorScheme(.dark)
    }

    private func infoRow(_ title: String, value: String) -> some View {
        HStack {
            Text(title).font(.subheadline).foregroundStyle(Theme.sub)
            Spacer()
            Text(value).font(.subheadline.weight(.medium)).foregroundStyle(Theme.text).lineLimit(1)
        }
    }
}
