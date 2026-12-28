import Foundation
import Observation
import UIKit

/// 整个应用的状态：设置、我的设备、与服务器的连接、当前的远程会话、本机的共享状态
@Observable
final class AppModel {
    static let shared = AppModel()

    var settings: AppSettings {
        didSet {
            if settings != oldValue {
                settings.save()
                // 同步检查 suppressPrefPush，防止前台下拉云端偏好时触发多余回声 PUT，同时始终携带 shortcuts 避免丢失。
                guard !account.suppressPrefPush else { return }
                let snap = settings
                let shortcuts = ShortcutStore.shared.profiles
                Task { @MainActor [weak self] in
                    self?.account.schedulePushMobilePreferences(settings: snap, shortcuts: shortcuts)
                }
            }
        }
    }

    let devices = DeviceStore()
    let games = GameStore()
    let account = AccountStore()
    /// 检查更新（见 Updater.swift）
    let updater = Updater()
    @ObservationIgnored private(set) var controller: ControllerClient!
    @ObservationIgnored private var sameAccountRetries: [String: Int] = [:]
    @ObservationIgnored private var sameAccountRetryWork: DispatchWorkItem?
    @ObservationIgnored private var sameAccountTerminalRetries: [String: Int] = [:]
    @ObservationIgnored private var sameAccountTerminalRetryWork: DispatchWorkItem?

    /// 当前的远程会话（同一时间一个，和 Android 一样）
    var session: RemoteSession?
    /// 远程画面全屏显示着
    var showingSession = false {
        didSet {
            session?.setHidden(!showingSession)
            // 在这里推出 / 收回远程画面，不能靠 SwiftUI 的 onChange：远程画面是 .fullScreen 弹出的，
            // 下面的 SwiftUI 视图被移出窗口、不再更新，回到首页和断开时 onChange 不会触发。
            // 放到下一轮：session 和 showingSession 都改完了再同步
            DispatchQueue.main.async { [self] in SessionPresenter.sync(self) }
        }
    }
    /// 每台电脑独立的终端连接；terminal 是当前选择的电脑。
    private(set) var terminals: [TerminalSession] = []
    private(set) var terminal: TerminalSession?
    /// 远程终端全屏显示着（和 showingSession 一样在这里推出 / 收回）
    var showingTerminal = false {
        didSet { DispatchQueue.main.async { [self] in TerminalPresenter.sync(self) } }
    }
    /// 首页正在开终端的控制码（按钮上转圈）
    var connectingTerminalCode: String?
    /// 首页正在连接的控制码（按钮上转圈），以及连接失败的原因
    var connectingCode: String?
    var connectError: String?
    /// 对方要求配对码：弹出对话框
    var pairingFor: PairingRequest?
    /// 广播扩展的实时状态
    var hostLive: HostLive?
    var toast: Toast?
    var tab: Tab = .connect

    enum Tab: Hashable { case connect, share, settings }

    struct PairingRequest: Identifiable {
        var code: String
        var problem: Problem
        /// 是在开终端（输入协助码之后接着开终端）
        var terminal = false
        var viewOnly = false
        var extensionSize: ExtensionResolution? = nil
        var hostKey: String? = nil
        var id: String { code + problem.kind + (terminal ? "/terminal" : viewOnly ? "/viewOnly" : extensionSize != nil ? "/extension" : "") }
    }

    struct Toast: Equatable, Identifiable {
        var text: String
        var action: String? = nil
        var id = UUID()
        static func == (a: Toast, b: Toast) -> Bool { a.id == b.id }
    }

    @ObservationIgnored var toastAction: (() -> Void)?
    @ObservationIgnored private var phaseWatch: Timer?

    private init() {
        settings = AppSettings.load()
        controller = ControllerClient(settings: { AppModel.shared.settings }, learnTrust: { server, fp in
            AppModel.shared.settings.trustServer = server
            AppModel.shared.settings.trustFp = fp
        })
        hostLive = HostLive.load()
        IPC.observe(IPC.hostLive) { [weak self] in self?.hostLive = HostLive.load() }
        // 扩展被系统停掉时来不及说：隔一会儿看一下状态是不是太旧了
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            let live = HostLive.load()
            if live != self.hostLive { self.hostLive = live }
        }
    }

    static func deviceName(_ s: AppSettings) -> String {
        let n = s.deviceName.trimmingCharacters(in: .whitespaces)
        return n.isEmpty ? UIDevice.current.name : n
    }

    static var osName: String {
        let d = UIDevice.current
        let name = d.userInterfaceIdiom == .pad ? "iPadOS" : "iOS"
        return "\(name) \(d.systemVersion)"
    }

    /// 完整的版本号（`0.4.1-rc.4`）：Info.plist 的 AirhandVersion（发布时 set-version.mjs 写进 project.yml）；
    /// 没有的话用 CFBundleShortVersionString（只能是 X.Y.Z）
    static var version: String {
        if let full = Bundle.main.object(forInfoDictionaryKey: "AirhandVersion") as? String, !full.isEmpty, !full.hasPrefix("$(") {
            return full
        }
        return (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0"
    }

    func show(_ text: String, action: String? = nil, _ f: (() -> Void)? = nil) {
        toastAction = f
        toast = Toast(text: text, action: action)
    }

    // ───────────────────────────── 远程会话 ─────────────────────────────

    /// 连接一台设备（首页输入的控制码、我的设备、协助码对话框）。连接过程留在首页，连上了才进入远程画面
    func connect(code: String, pairing: String? = nil, forgetKey: Bool = false, viewOnly: Bool? = nil,
                 extensionSize: ExtensionResolution? = nil, hostKey: String? = nil, sameAccount: Bool = false) {
        sameAccountRetryWork?.cancel()
        sameAccountRetryWork = nil
        let only = extensionSize == nil && (viewOnly ?? settings.preferViewOnly)
        if let s = session {
            if s.code == code, s.requestedViewOnly == only, s.extensionSize == extensionSize, pairing == nil, s.phase.isActive {
                if s.phase == .live { showingSession = true }
                return
            }
            s.close()
            session = nil
        }
        let cloudMatch = account.matchesCloudDevice(code: code)
        let isSameAccount = sameAccount || cloudMatch != nil
        if pairing != nil { sameAccountRetries[code] = 0 }
        let saved = devices.get(code)
        let resolvedHostKey = forgetKey ? nil : (hostKey ?? cloudMatch?.hostKey ?? saved?.hostKey)
        let s = RemoteSession(app: self, code: code, resume: saved?.resume.isEmpty == false ? saved?.resume : nil,
                              hostKey: resolvedHostKey, pairing: pairing, viewOnly: only, extensionSize: extensionSize,
                              sameAccount: isSameAccount)
        session = s
        connectingCode = code
        connectError = nil
        s.onPhase = { [weak self, weak s] phase in
            guard let self, let s, self.session === s else { return }
            self.onPhase(s, phase)
        }
        s.start()
    }

    func syncRelayFromCloud(server: String, fingerprint: String) {
        let cleanServer = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanFp = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanServer.isEmpty else { return }
        if settings.server != cleanServer || (!cleanFp.isEmpty && settings.fingerprint != cleanFp) {
            settings.server = cleanServer
            if !cleanFp.isEmpty { settings.fingerprint = cleanFp }
            controller.restart()
        }
    }

    private func onPhase(_ s: RemoteSession, _ phase: RemoteSession.Phase) {
        switch phase {
        case .live:
            sameAccountRetries[s.code] = 0
            connectingCode = nil
            showingSession = true
        case .waitingHost:
            // 我的设备里的设备不在线：等它上线（卡片上显示“对方不在线 · 上线后自动连接”）
            connectingCode = nil
        case .failed(let p):
            session = nil
            showingSession = false
            // 同账号免协助码：若对方主机尚在 15s 心跳间隔内未刷新信任表，自动补上报本机公钥并静默重试最多 2 次
            if p.kind == "pairingRequired", s.sameAccount, account.isSignedIn {
                let tried = sameAccountRetries[s.code] ?? 0
                if tried < 2 {
                    sameAccountRetries[s.code] = tried + 1
                    connectingCode = s.code
                    show("正在同步同账号设备信任，自动重连中…")
                    let code = s.code
                    let viewOnly = s.requestedViewOnly
                    let extSize = s.extensionSize
                    let hk = s.activeHostKey
                    Task { @MainActor in
                        await self.account.ensureControllerKeyRegistered()
                    }
                    let work = DispatchWorkItem { [weak self] in
                        guard let self, self.connectingCode == code else { return }
                        self.connect(code: code, viewOnly: viewOnly, extensionSize: extSize, hostKey: hk, sameAccount: true)
                    }
                    sameAccountRetryWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: work)
                    return
                }
            }
            sameAccountRetries[s.code] = 0
            connectingCode = nil
            if p.needsPairing {
                pairingFor = PairingRequest(code: s.code, problem: p, viewOnly: s.requestedViewOnly,
                                            extensionSize: s.extensionSize, hostKey: s.activeHostKey)
            } else {
                connectError = Messages.problem(p)
            }
        case .ended(let p):
            if !showingSession {
                session = nil
                connectError = Messages.problem(p)
            }
        case .closed:
            if session === s { session = nil }
            connectingCode = nil
        default: break
        }
    }

    /// 关掉当前会话（断开、取消等待）
    func closeSession() {
        sameAccountRetryWork?.cancel()
        sameAccountRetryWork = nil
        session?.close()
        session = nil
        showingSession = false
        connectingCode = nil
    }

    // ───────────────────────────── 远程终端 ─────────────────────────────

    func showTerminal(_ t: TerminalSession) {
        guard terminals.contains(where: { $0 === t }) else { return }
        terminal = t
        t.presented = true
        showingTerminal = true
    }

    func openTerminal(code: String, pairing: String? = nil, hostKey: String? = nil) {
        if let t = terminals.first(where: { $0.code == code }) {
            if pairing == nil, t.phase.isActive {
                if t.phase == .live || t.presented { showTerminal(t) }
                return
            }
            closeTerminal(t)
        }
        let resolvedHostKey = hostKey ?? account.matchesCloudDevice(code: code)?.hostKey
        let s = TerminalSession(app: self, code: code, pairing: pairing, hostKey: resolvedHostKey)
        terminals.append(s)
        terminal = s
        connectingTerminalCode = code
        connectError = nil
        s.onPhase = { [weak self, weak s] phase in
            guard let self, let s, self.terminals.contains(where: { $0 === s }) else { return }
            self.onTerminalPhase(s, phase)
        }
        s.start()
    }

    private func onTerminalPhase(_ s: TerminalSession, _ phase: RemoteSession.Phase) {
        switch phase {
        case .live:
            sameAccountTerminalRetries[s.code] = 0
            if connectingTerminalCode == s.code { connectingTerminalCode = nil }
            if terminal === s, !s.presented { showTerminal(s) }
        case .waitingHost:
            if connectingTerminalCode == s.code { connectingTerminalCode = nil }
        case .failed(let p):
            let code = s.code
            let hk = s.activeHostKey
            let isCloud = account.isSignedIn && account.matchesCloudDevice(hostKey: hk, code: code) != nil
            closeTerminal(s)
            if p.kind == "pairingRequired", isCloud {
                let tried = sameAccountTerminalRetries[code] ?? 0
                if tried < 2 {
                    sameAccountTerminalRetries[code] = tried + 1
                    connectingTerminalCode = code
                    show("正在同步同账号设备信任，自动重连终端…")
                    Task { @MainActor in
                        await self.account.ensureControllerKeyRegistered()
                    }
                    let work = DispatchWorkItem { [weak self] in
                        guard let self, self.connectingTerminalCode == code else { return }
                        self.openTerminal(code: code, hostKey: hk)
                    }
                    sameAccountTerminalRetryWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: work)
                    return
                }
            }
            sameAccountTerminalRetries[code] = 0
            if p.needsPairing {
                pairingFor = PairingRequest(code: code, problem: p, terminal: true)
            } else {
                connectError = Messages.problem(p)
            }
        case .ended(let p):
            if !showingTerminal || terminal !== s {
                closeTerminal(s)
                connectError = Messages.problem(p)
            }
        case .closed:
            closeTerminal(s)
        default: break
        }
    }

    /// 结束这台电脑上的所有标签，不影响其它电脑。
    func closeTerminal(_ t: TerminalSession) {
        terminals.removeAll { $0 === t }
        t.close()
        if terminal === t {
            terminal = nil
            showingTerminal = false
        }
        if connectingTerminalCode == t.code { connectingTerminalCode = nil }
    }

    func closeTerminals() {
        for t in terminals { closeTerminal(t) }
    }

    /// 链接：`airhand://connect/123456?pairing=654321`（分享控制码时可以发这样的链接，点一下就连）
    func open(_ url: URL) {
        guard url.scheme == "airhand", url.host == "connect" || url.host == "c" else { return }
        let code = Code.parse(url.lastPathComponent) ?? Code.find(url.absoluteString)
        guard let code else { return }
        let pairing = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "pairing" }?.value
            .flatMap { $0.count == 6 && $0.allSatisfy(\.isNumber) ? $0 : nil }
        tab = .connect
        connect(code: code, pairing: pairing)
    }

    // ───────────────────────────── 共享本机 ─────────────────────────────

    var sharing: Bool { hostLive?.isLive == true }

    /// 更换控制码（没在共享时：下次共享时分配新的；配对码也换一个、配对过的全部忘掉）
    func newHostCode() {
        if sharing {
            HostCommand.send("newCode")
        } else {
            SavedHostCode.clear()
            PairingFile.reset()
            show(L.t("settings_code_reset"))
        }
    }

    func forgetPaired() {
        if sharing { HostCommand.send("forgetPaired") } else { PairingFile.forgetPaired() }
    }
}
