import Foundation
import Network
import Observation
import UIKit

/// 控制端与中转服务器的连接（Rust 的 `ControllerService`）：应用在前台、或者有会话时保持连接，
/// 掉线后 Rust 那边自动重连。`address` 是 `lan` 时是局域网直连：没有要连的服务器，随时可以按地址拨号。
/// 应用退到后台、也没有会话一段时间后断开，省电。
@Observable
final class ControllerClient {
    let address: String
    var lan: Bool { address == LANEndpoint.server }
    private(set) var server: ServerState = .connecting
    private(set) var deviceWatch: DeviceWatch
    /// 设置不完整（没有服务器地址）等启动失败的原因
    private(set) var startError: String?

    @ObservationIgnored private let lock = NSLock()
    @ObservationIgnored private var _handle: Int64 = 0
    @ObservationIgnored private var foreground = false
    @ObservationIgnored private var disposed = false
    @ObservationIgnored private var users = 0
    @ObservationIgnored private var stopWork: DispatchWorkItem?
    @ObservationIgnored private let settings: () -> AppSettings
    @ObservationIgnored private let learnTrust: (String, String) -> Void
    @ObservationIgnored private var hostOnlineHandlers: [UUID: (String) -> Void] = [:]
    @ObservationIgnored private var serverHandlers: [UUID: (ServerState) -> Void] = [:]
    @ObservationIgnored private var networkHandlers: [UUID: () -> Void] = [:]
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private let pathQueue = DispatchQueue(label: "app.airhand.netpath")
    @ObservationIgnored private var lastInterfaceSignature: String?

    init(address: String, settings: @escaping () -> AppSettings, learnTrust: @escaping (String, String) -> Void) {
        self.address = address
        deviceWatch = DeviceWatch(server: address)
        self.settings = settings
        self.learnTrust = learnTrust
        startNetworkMonitor()
    }

    /// 监听 Wi-Fi ↔ 4G/5G 切网：主接口切换时立刻重建控制端连接，避免等 10-20s QUIC 空闲超时。
    /// 局域网直连不重建：没有服务器连接可换，重建反而会断开还能用的会话（例如同一个网里 Wi-Fi 换成网线）。
    /// 真断了的由会话自己重拨，网络一变就马上试，不等下一次。
    private func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self, path.status == .satisfied else { return }
            if self.lan {
                self.lock.lock(); let handlers = Array(self.networkHandlers.values); self.lock.unlock()
                handlers.forEach { $0() }
                return
            }
            let types: [String] = [
                path.usesInterfaceType(.wifi) ? "wifi" : nil,
                path.usesInterfaceType(.cellular) ? "cell" : nil,
                path.usesInterfaceType(.wiredEthernet) ? "eth" : nil,
            ].compactMap { $0 }
            let sig = types.joined(separator: "+")
            guard !sig.isEmpty else { return }
            self.lock.lock()
            let prev = self.lastInterfaceSignature
            self.lastInterfaceSignature = sig
            let active = self._handle != 0 && (self.foreground || self.users > 0)
            self.lock.unlock()
            if let prev, prev != sig, active {
                Log.info("network interface changed (\(prev) -> \(sig)), refreshing controller connection")
                DispatchQueue.main.async {
                    self.restart()
                }
            }
        }
        pathMonitor.start(queue: pathQueue)
    }

    /// 当前的句柄，没有连接（例如设置不对）时为 0
    var handle: Int64 { lock.lock(); defer { lock.unlock() }; return _handle }

    /// 当前的服务器状态（任意线程）
    @ObservationIgnored private var _state: ServerState = .connecting
    var state: ServerState { lock.lock(); defer { lock.unlock() }; return _state }

    /// 在主队列按顺序更新 Rust 本地订阅；不等网络，快照从事件队列返回。
    func watchDevices(_ devices: [SavedDevice]) {
        sendWatch(deviceWatch.replace(devices))
    }

    private func sendWatch(_ command: JSON?) {
        guard let command else { return }
        let h = handle
        if h != 0 { _ = Native.ctlCall(h, Json.string(command)) }
    }

    func onHostOnline(_ f: @escaping (String) -> Void) -> UUID {
        let id = UUID()
        lock.lock(); hostOnlineHandlers[id] = f; lock.unlock()
        return id
    }

    func onServer(_ f: @escaping (ServerState) -> Void) -> UUID {
        let id = UUID()
        lock.lock(); serverHandlers[id] = f; lock.unlock()
        return id
    }

    /// 网络变了（只有局域网直连用）
    func onNetwork(_ f: @escaping () -> Void) -> UUID {
        let id = UUID()
        lock.lock(); networkHandlers[id] = f; lock.unlock()
        return id
    }

    func removeHandler(_ id: UUID) {
        lock.lock(); hostOnlineHandlers[id] = nil; serverHandlers[id] = nil; networkHandlers[id] = nil; lock.unlock()
    }

    func setForeground(_ fg: Bool) {
        lock.lock()
        foreground = fg
        lock.unlock()
        if fg {
            stopWork?.cancel()
            start()
        } else {
            scheduleStop()
        }
    }

    /// 会话开始用这条连接（会话结束时 release）
    func acquire() {
        lock.lock(); users += 1; lock.unlock()
        DispatchQueue.main.async { self.stopWork?.cancel() }
        start()
    }

    func release() {
        lock.lock(); users = max(0, users - 1); lock.unlock()
        DispatchQueue.main.async { self.scheduleStop() }
    }

    /// 被删除或改过信任设置的连接不能再让旧会话启动。
    func dispose() {
        lock.lock(); disposed = true; lock.unlock()
        pathMonitor.cancel()
        stopWork?.cancel()
        stop()
    }

    /// 切换网络后重新连接（正在进行的会话会自己重连）
    private func restart() {
        stop()
        lock.lock(); let need = foreground || users > 0; lock.unlock()
        if need { start() }
    }

    private func scheduleStop() {
        lock.lock(); let idle = !foreground && users == 0; lock.unlock()
        guard idle else { return }
        stopWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock(); let idle = !self.foreground && self.users == 0; self.lock.unlock()
            if idle { self.stop() }
        }
        stopWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: w)
    }

    private func start() {
        lock.lock()
        if disposed || _handle != 0 { lock.unlock(); return }
        let s = settings()
        // 局域网用自己的身份：经服务器的那个公钥登记在账号里
        guard lan || (s.relay(address) != nil && !address.isEmpty) else {
            lock.unlock()
            setState(.disconnected(Problem(kind: "failed", detail: L.t("server_not_set"))), error: L.t("server_not_set"))
            return
        }
        do {
            let identity = try lan ? LANStore.shared.identity() : IdentityStore.ensurePrivateKeyHex()
            let cfg = s.controllerConfig(address, identity: identity, name: AppModel.deviceName(s), os: AppModel.osName) ?? [:]
            let h = try Native.ctlStart(Json.string(cfg))
            _handle = h
            _state = .connecting
            lock.unlock()
            setState(.connecting, error: nil, handle: h)
            let t = Thread { [weak self] in self?.pump(h) }
            t.name = "airhand-ctl-events"
            t.start()
        } catch {
            lock.unlock()
            Log.warn("can't start the controller: \(error)")
            setState(.disconnected(Problem(kind: "failed", detail: "\(error)")), error: "\(error)")
        }
    }

    private func stop() {
        lock.lock()
        let h = _handle
        _handle = 0
        _state = .connecting
        lock.unlock()
        if h != 0 {
            DispatchQueue.global().async { Native.ctlStop(h) }
        }
        DispatchQueue.main.async {
            guard self.handle == 0 else { return }
            self.server = .connecting
            _ = self.deviceWatch.setConnected(false)
        }
    }

    private func setState(_ s: ServerState, error: String?, handle h: Int64 = 0) {
        lock.lock()
        guard _handle == h else { lock.unlock(); return }
        _state = s
        let handlers = Array(serverHandlers.values)
        lock.unlock()
        handlers.forEach { $0(s) }
        DispatchQueue.main.async {
            guard self.handle == h else { return }
            self.server = s
            self.startError = error
            self.sendWatch(self.deviceWatch.setConnected(s.isConnected))
        }
    }

    private func pump(_ h: Int64) {
        while handle == h {
            guard let text = Native.ctlPollEvent(h, 500), let e = Json.parse(text) else { continue }
            switch e.str("type") {
            case "server":
                setState(ServerState.parse(e.obj("state")), error: nil, handle: h)
            case "devicePresence":
                DispatchQueue.main.async {
                    guard self.handle == h else { return }
                    self.deviceWatch.apply(e)
                }
            case "hostOnline":
                let code = String(e.int("code") ?? 0)
                lock.lock(); let handlers = Array(hostOnlineHandlers.values); lock.unlock()
                handlers.forEach { $0(code) }
            case "serverTrust":
                if e.str("server") == address, let fp = e.str("fp") {
                    DispatchQueue.main.async {
                        if self.handle == h { self.learnTrust(self.address, fp) }
                    }
                }
            case "identity":
                if !lan, let k = e.str("key") { IdentityStore.save(k) }
            default: break
            }
        }
    }
}
