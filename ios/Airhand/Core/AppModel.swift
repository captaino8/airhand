import Foundation
import Observation
import UIKit

/// 整个应用的状态：设置、我的设备、与服务器的连接、当前的远程会话、本机的共享状态
@Observable
final class AppModel {
    static let shared = AppModel()

    var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            if oldValue.server != settings.server { SavedHostCode.clear() }
            if oldValue.primaryRelay.needsRestart(settings.primaryRelay) { SharedStore.remove(SharedStore.hostTrustFile) }
            settings.save()
            if oldValue.deviceName != settings.deviceName || oldValue.primaryRelay != settings.primaryRelay ||
                oldValue.relays != settings.relays || oldValue.controllerServer != settings.controllerServer {
                updateControllers(from: oldValue)
            }
            // 同步检查 suppressPrefPush，防止前台下拉云端偏好时触发多余回声 PUT，同时始终携带 shortcuts 避免丢失。
            guard !account.suppressPrefPush else { return }
            let snap = settings
            let shortcuts = ShortcutStore.shared.profiles
            Task { @MainActor [weak self] in
                self?.account.schedulePushMobilePreferences(settings: snap, shortcuts: shortcuts)
            }
        }
    }

    let devices: DeviceStore
    let games: GameStore
    let account = AccountStore()
    /// 检查更新（见 Updater.swift）
    let updater = Updater()
    @ObservationIgnored private var controllers: [String: ControllerClient] = [:]
    @ObservationIgnored private var foreground = false
    /// 远程页选中的连接。已打开的会话各自持有原来的 ControllerClient。
    private(set) var controller: ControllerClient
    /// 同账号免协助码的自动重试：次数按“服务器/控制码”记；等着重试的控制码总是属于选中的服务器，切换服务器就取消。
    @ObservationIgnored private var sameAccountRetries: [String: Int] = [:]
    @ObservationIgnored private var sameAccountRetryWork: DispatchWorkItem?
    @ObservationIgnored private var sameAccountTerminalRetries: [String: Int] = [:]
    @ObservationIgnored private var sameAccountTerminalRetryWork: DispatchWorkItem?
    private var retryingCode: String?
    private var retryingTerminalCode: String?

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
    /// 只有当前服务器的连接进度才显示在输入框和设备行里。
    var connectingCode: String? {
        guard let session, session.server == controller.address, session.phase == .connecting else { return retryingCode }
        return session.code
    }
    func connectingTerminal(_ code: String) -> Bool {
        retryingTerminalCode == code || terminal(onSelectedServer: code)?.phase == .connecting
    }
    func terminal(onSelectedServer code: String) -> TerminalSession? {
        terminals.first { $0.server == controller.address && $0.code == code }
    }
    var connectError: String?
    /// 局域网页里填的地址
    var lanInput = ""
    let lanAccess = LocalNetworkAccess()
    /// 对方要求配对码：弹出对话框
    var pairingFor: PairingRequest?
    /// 广播扩展的实时状态
    var hostLive: HostLive?
    var toast: Toast?
    var tab: Tab = .connect

    enum Tab: Hashable { case connect, share, settings }

    struct PairingRequest: Identifiable {
        var server: String
        var code: String
        var problem: Problem
        /// 是在开终端（输入协助码之后接着开终端）
        var terminal = false
        var viewOnly = false
        var extensionSize: ExtensionResolution? = nil
        var hostKey: String? = nil
        var id: String { deviceKey(server, code) + problem.kind + (terminal ? "/terminal" : viewOnly ? "/viewOnly" : extensionSize != nil ? "/extension" : "") }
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
        let initial = AppSettings.load()
        settings = initial
        devices = DeviceStore(primary: initial.server)
        games = GameStore(primary: initial.server)
        controller = Self.makeController(initial.controllerServer)
        controllers[controller.address] = controller
        hostLive = HostLive.load()
        devices.onChange = { [weak self] list in
            guard let self, self.foreground else { return }
            self.controller.watchDevices(list)
        }
        IPC.observe(IPC.hostLive) { [weak self] in
            self?.hostLive = HostLive.load()
            self?.settings.readHostTrust()
        }
        // 扩展被系统停掉时来不及说：隔一会儿看一下状态是不是太旧了
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            let live = HostLive.load()
            if live != self.hostLive { self.hostLive = live }
        }
    }

    private static func makeController(_ address: String) -> ControllerClient {
        ControllerClient(address: address, settings: { AppModel.shared.settings }, learnTrust: { server, fp in
            AppModel.shared.settings.learnTrust(server, fp: fp)
        })
    }

    func setForeground(_ active: Bool) {
        foreground = active
        if active {
            settings.readHostTrust()
            // 可能刚从系统设置里允许了“本地网络”回来
            if lanAccess.denied { lanAccess.request() }
        }
        controller.setForeground(active)
        controller.watchDevices(active ? devices.list : [])
    }

    func serverInUse(_ address: String) -> Bool {
        (address == settings.server && sharingRelay) || session?.server == address || terminals.contains { $0.server == address }
    }

    /// 云端设备都登记在主服务器上：别的服务器上相同的控制码不是同一台，只能按对方公钥认。
    func cloudDevice(on server: String, hostKey: String? = nil, code: String) -> CloudAccountDevice? {
        guard account.isSignedIn, server != LANEndpoint.server else { return nil }
        if server == settings.server { return account.matchesCloudDevice(hostKey: hostKey, code: code) }
        guard let hk = hostKey?.lowercased(), !hk.isEmpty else { return nil }
        return account.devices.first { $0.hostKey.lowercased() == hk }
    }

    /// 切到这台服务器（连接云端设备、从会话里重新连接之前）
    func selectServer(_ address: String) {
        var next = settings
        next.selectController(address)
        if next != settings { settings = next }
    }

    private func updateControllers(from old: AppSettings) {
        for (address, client) in controllers {
            // 局域网直连和服务器的设置无关
            if old.deviceName == settings.deviceName,
               address == LANEndpoint.server || old.relay(address)?.needsRestart(settings.relay(address)) == false { continue }
            if session?.server == address { closeSession() }
            for t in terminals where t.server == address { closeTerminal(t) }
            controllers[address] = nil
            client.dispose()
        }
        let address = settings.controllerServer
        let next = controllers[address] ?? Self.makeController(address)
        guard controller !== next else { return }
        controllers[address] = next
        cancelRetry()
        cancelTerminalRetry()
        controller.watchDevices([])
        controller.setForeground(false)
        controller = next
        connectError = nil
        pairingFor = nil
        if foreground {
            controller.setForeground(true)
            controller.watchDevices(devices.list)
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
    func connect(code input: String, pairing: String? = nil, forgetKey: Bool = false, viewOnly: Bool? = nil,
                 extensionSize: ExtensionResolution? = nil, hostKey: String? = nil, sameAccount: Bool = false) {
        cancelRetry()
        guard let code = target(input) else { return }
        let only = extensionSize == nil && (viewOnly ?? settings.preferViewOnly)
        if let s = session {
            if s.server == controller.address, s.code == code, s.requestedViewOnly == only, s.extensionSize == extensionSize,
               pairing == nil, s.phase.isActive {
                if s.phase == .live { showingSession = true }
                return
            }
            s.close()
            session = nil
        }
        let id = deviceKey(controller.address, code)
        let cloudMatch = cloudDevice(on: controller.address, code: code)
        let isSameAccount = sameAccount || cloudMatch != nil
        if pairing != nil { sameAccountRetries[id] = 0 }
        let saved = devices.get(id)
        let resolvedHostKey = forgetKey ? nil : (hostKey ?? cloudMatch?.hostKey ?? saved?.hostKey)
        let s = RemoteSession(app: self, code: code, resume: saved?.resume.isEmpty == false ? saved?.resume : nil,
                              hostKey: resolvedHostKey, pairing: pairing, viewOnly: only, extensionSize: extensionSize,
                              sameAccount: isSameAccount)
        session = s
        connectError = nil
        s.onPhase = { [weak self, weak s] phase in
            guard let self, let s, self.session === s else { return }
            self.onPhase(s, phase)
        }
        s.start()
    }

    /// 用户点了连接：局域网的换成规范写法的地址（不合法就提示），顺便触发系统的“本地网络”询问；控制码原样
    private func target(_ input: String) -> String? {
        guard controller.lan else { return input }
        guard let endpoint = LANEndpoint.pasted(input) else {
            connectError = L.t("lan_invalid")
            return nil
        }
        lanAccess.request(to: endpoint)
        return endpoint.address
    }

    func syncRelayFromCloud(server: String, fingerprint: String) {
        let cleanServer = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanFp = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanServer.isEmpty, !Relay.reserved(cleanServer) else { return }
        guard settings.server != cleanServer || (!cleanFp.isEmpty && settings.fingerprint != cleanFp) else { return }
        // 一次改完：didSet 会断开受影响的会话并换上新的连接
        var s = settings
        // 云端的主服务器可能已经手动加成了额外服务器：并过来，不留两份
        if let i = s.relays.firstIndex(where: { $0.server.lowercased() == cleanServer.lowercased() }) {
            let extra = s.relays[i]
            s.removeRelay(extra.server)
            s.fingerprint = extra.fingerprint
            s.trustServer = extra.remembered == nil ? nil : cleanServer
            s.trustFp = extra.remembered
        }
        s.server = cleanServer
        if !cleanFp.isEmpty { s.fingerprint = cleanFp }
        settings = s
    }

    private func onPhase(_ s: RemoteSession, _ phase: RemoteSession.Phase) {
        switch phase {
        case .live:
            sameAccountRetries[s.deviceId] = 0
            if s.server == controller.address { showingSession = true }
        case .failed(let p):
            session = nil
            showingSession = false
            guard s.server == controller.address else { return }
            // 同账号免协助码：若对方主机尚在 15s 心跳间隔内未刷新信任表，自动补上报本机公钥并静默重试最多 2 次
            if p.kind == "pairingRequired", s.sameAccount, account.isSignedIn {
                let tried = sameAccountRetries[s.deviceId] ?? 0
                if tried < 2 {
                    sameAccountRetries[s.deviceId] = tried + 1
                    show("正在同步同账号设备信任，自动重连中…")
                    let code = s.code
                    let viewOnly = s.requestedViewOnly
                    let extSize = s.extensionSize
                    let hk = s.activeHostKey
                    retryingCode = code
                    Task { @MainActor in
                        await self.account.ensureControllerKeyRegistered()
                    }
                    let work = DispatchWorkItem { [weak self] in
                        guard let self, self.retryingCode == code else { return }
                        self.connect(code: code, viewOnly: viewOnly, extensionSize: extSize, hostKey: hk, sameAccount: true)
                    }
                    sameAccountRetryWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: work)
                    return
                }
            }
            sameAccountRetries[s.deviceId] = 0
            if p.needsPairing {
                pairingFor = PairingRequest(server: s.server, code: s.code, problem: p, viewOnly: s.requestedViewOnly,
                                            extensionSize: s.extensionSize, hostKey: s.activeHostKey)
            } else {
                connectError = Messages.problem(p, lan: s.server == LANEndpoint.server)
            }
        case .ended(let p):
            if !showingSession {
                session = nil
                if s.server == controller.address { connectError = Messages.problem(p, lan: s.server == LANEndpoint.server) }
            }
        case .closed:
            if session === s { session = nil }
        default: break
        }
    }

    private func cancelRetry() {
        sameAccountRetryWork?.cancel()
        sameAccountRetryWork = nil
        retryingCode = nil
    }

    func cancelTerminalRetry() {
        sameAccountTerminalRetryWork?.cancel()
        sameAccountTerminalRetryWork = nil
        retryingTerminalCode = nil
    }

    /// 关掉当前会话（断开、取消等待）
    func closeSession() {
        cancelRetry()
        session?.close()
        session = nil
        showingSession = false
    }

    // ───────────────────────────── 远程终端 ─────────────────────────────

    func showTerminal(_ t: TerminalSession) {
        guard terminals.contains(where: { $0 === t }) else { return }
        terminal = t
        t.presented = true
        showingTerminal = true
    }

    func openTerminal(code input: String, pairing: String? = nil, hostKey: String? = nil) {
        cancelTerminalRetry()
        guard let code = target(input) else { return }
        if let t = terminal(onSelectedServer: code) {
            if pairing == nil, t.phase.isActive {
                if t.phase == .live || t.presented { showTerminal(t) }
                return
            }
            closeTerminal(t)
        }
        let resolvedHostKey = hostKey ?? cloudDevice(on: controller.address, code: code)?.hostKey
        let s = TerminalSession(app: self, code: code, pairing: pairing, hostKey: resolvedHostKey)
        terminals.append(s)
        terminal = s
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
            sameAccountTerminalRetries[s.deviceId] = 0
            if terminal === s, !s.presented, s.server == controller.address { showTerminal(s) }
        case .failed(let p):
            let code = s.code
            let hk = s.activeHostKey
            let isCloud = cloudDevice(on: s.server, hostKey: hk, code: code) != nil
            closeTerminal(s)
            guard s.server == controller.address else { return }
            if p.kind == "pairingRequired", isCloud {
                let tried = sameAccountTerminalRetries[s.deviceId] ?? 0
                if tried < 2 {
                    sameAccountTerminalRetries[s.deviceId] = tried + 1
                    retryingTerminalCode = code
                    show("正在同步同账号设备信任，自动重连终端…")
                    Task { @MainActor in
                        await self.account.ensureControllerKeyRegistered()
                    }
                    let work = DispatchWorkItem { [weak self] in
                        guard let self, self.retryingTerminalCode == code else { return }
                        self.openTerminal(code: code, hostKey: hk)
                    }
                    sameAccountTerminalRetryWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: work)
                    return
                }
            }
            sameAccountTerminalRetries[s.deviceId] = 0
            if p.needsPairing {
                pairingFor = PairingRequest(server: s.server, code: code, problem: p, terminal: true)
            } else {
                connectError = Messages.problem(p, lan: s.server == LANEndpoint.server)
            }
        case .ended(let p):
            if !showingTerminal || terminal !== s {
                closeTerminal(s)
                if s.server == controller.address { connectError = Messages.problem(p, lan: s.server == LANEndpoint.server) }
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
    }

    func closeTerminals() {
        for t in terminals { closeTerminal(t) }
    }

    /// 扫到、粘贴了一个局域网地址：只切到局域网页填好，连不连由用户核对之后决定
    func prepareLAN(_ endpoint: LANEndpoint) {
        tab = .connect
        selectServer(LANEndpoint.server)
        lanInput = endpoint.address
        connectError = nil
    }

    /// 链接：`airhand://lan/192.168.1.2:4434` 只填好地址；
    /// `airhand://connect/123456?pairing=654321`（分享控制码时可以发这样的链接，点一下就连）
    func open(_ url: URL) {
        if let endpoint = LANEndpoint.opened(url) {
            prepareLAN(endpoint)
            return
        }
        guard url.scheme == "airhand", url.host == "connect" || url.host == "c" else { return }
        let code = Code.parse(url.lastPathComponent) ?? Code.find(url.absoluteString)
        guard let code else { return }
        let pairing = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "pairing" }?.value
            .flatMap { $0.count == 6 && $0.allSatisfy(\.isNumber) ? $0 : nil }
        tab = .connect
        // 控制码总是经服务器的
        if settings.useLAN { selectServer(settings.selectedRelay.server) }
        connect(code: code, pairing: pairing)
    }

    // ───────────────────────────── 共享本机 ─────────────────────────────

    var sharing: Bool { hostLive?.isLive == true }
    /// 正在经服务器共享（不只是局域网）
    var sharingRelay: Bool { sharing && hostLive?.usesRelay == true }

    /// 更换控制码（没在共享时：下次共享时分配新的；配对码也换一个、配对过的全部忘掉）
    func newHostCode() {
        if sharingRelay {
            HostCommand.send("newCode")
        } else {
            SavedHostCode.clear()
            PairingFile.reset()
            show(L.t("settings_code_reset"))
        }
    }

    func forgetPaired() {
        if sharingRelay { HostCommand.send("forgetPaired") } else { PairingFile.forgetPaired() }
    }

    /// 打开、关掉局域网共享或换端口。`seen`：用户确认时看到的状态，变了就不改
    func setLANSharing(_ enabled: Bool, port: Int, seen: LANStore.Snapshot) {
        do {
            guard let next = try LANStore.shared.setSharing(settings, seen: seen, enabled: enabled, port: port) else {
                show(L.t("share_changed"))
                return
            }
            settings = next
        } catch {
            show(L.t("problem_failed", error.localizedDescription))
            return
        }
        IPC.post(IPC.hostCommand)
        // 广播扩展在后台，弹不出“本地网络”的询问
        if enabled { lanAccess.request() }
    }

    /// 只对局域网共享的：断开（kickAll）、换协助码（newPairingCode）、忘掉配对过的（forgetPaired）
    func lanCommand(_ op: String) {
        do {
            if op == "kickAll" {
                try LANStore.shared.enqueue(HostCommand(op: op, lan: settings.lanRevision))
            } else {
                _ = try LANStore.shared.revoke(op, generation: settings.lanRevision)
            }
        } catch {
            show(L.t("problem_failed", error.localizedDescription))
            return
        }
        IPC.post(IPC.hostCommand)
    }
}
