import CoreGraphics
import Foundation
import Observation
import UIKit

struct VirtualDisplayStatus {
    let size: ExtensionResolution
    let scale: Int
    let state: String
    let width, height, actualScale: Int
    var editable: Bool { state != "shared" && state != "applying" }
    /// 被控端记着的请求和实际的桌面对不上（和 client/src/lib/host-resolution.ts 的 hasDrifted 一致）
    var drifted: Bool {
        guard state == "ready", size.width > 0, width > 0 else { return false }
        func off(_ want: Int, _ got: Int) -> Bool { abs(want - got) > want / 20 + 8 }
        if off(size.width, width) || off(size.height, height) { return true }
        return actualScale > 0 && scale >= 100 && (scale >= 150) != (actualScale >= 150)
    }

    init?(_ v: JSON) {
        guard let settings = v.obj("settings"), let state = v.str("state") else { return nil }
        size = ExtensionResolution(width: settings.int("width") ?? 0, height: settings.int("height") ?? 0,
                                   follow: settings.bool("follow"))
        scale = settings.int("scale") ?? 0
        self.state = state
        width = v.int("width") ?? 0
        height = v.int("height") ?? 0
        actualScale = v.int("scale") ?? 0
    }
}

/// 远端光标：形状由被控端发来，位置由本机决定（触控板模式下本机画出来）
struct CursorState {
    var visible = true
    var image: CGImage? = nil
    var hotX = 0
    var hotY = 0
    var inFrame = false
}

/// 一个远程会话（看 / 操作一台设备）。连接、断线重连、等对方上线都在这里，界面只观察状态。
///
/// * 第一次连接失败（控制码不对、对方不在线、要配对码……）：`.failed`，回到首页显示原因；
/// * 连上之后断了：带着重连凭证自动重连（`.reconnecting`）；对方离线了就等它上线（`.waitingHost`）；
/// * 对方断开了我们 / 换了控制码：`.ended`，不再重连。
///
/// 和 Android 的 RemoteSession.kt 是同一套逻辑。
@Observable
final class RemoteSession {
    enum Phase: Equatable {
        case connecting, live, reconnecting(Problem), waitingHost(Problem?), failed(Problem), ended(Problem), closed

        var isActive: Bool {
            switch self {
            case .connecting, .live, .reconnecting, .waitingHost: return true
            default: return false
            }
        }
    }

    struct LockState: Equatable {
        let locked: Bool
        let canUnlock: Bool
        var result: String?
    }

    let code: String
    let sameAccount: Bool
    private(set) var activeHostKey: String?
    private(set) var lockState: LockState?
    var server: String { client.address }
    var deviceId: String { deviceKey(server, code) }
    /// 按控制码记的偏好用这个键：主服务器沿用控制码（和云端一致），额外服务器带上地址，免得相同的控制码串到别的设备。
    @ObservationIgnored private let prefCode: String
    private(set) var phase: Phase = .connecting
    var hostName: String
    private(set) var hostOs: String
    private(set) var hello: HostHello?
    private(set) var displays: [DisplayInfo] = []
    private(set) var currentDisplay = 0
    private(set) var extensionState: ExtensionState?
    private(set) var virtualDisplay: VirtualDisplayStatus?
    private(set) var extensionSize: ExtensionResolution?
    private(set) var extensionRotatable = false
    private(set) var extensionPositionSupported = false
    private(set) var extensionShared = false
    private(set) var encoder: EncoderInfo?
    private(set) var stats: Stats?
    /// 被控端的提示，按类别（capture / audio / permissions / other）各保留一条
    private(set) var notices: [String: Notice] = [:]
    private(set) var videoSize: CGSize?
    private(set) var audioOn: Bool
    private(set) var hostMute: Bool?
    private(set) var hostMuteFailed = false
    @ObservationIgnored private var hostMuteWanted = false
    private(set) var avSyncOn: Bool
    /// 锁定鼠标：一直只发移动了多少（被控端隐藏光标时会自动这样，这是手动打开的）
    var mouseLock = false
    private(set) var audioError: String?
    private(set) var quality: Quality
    /// 安全码（连上之后才有）：对方屏幕上显示的是同一个
    private(set) var safety: String?
    /// 被控端能不能接本机的麦克风（ready / busy / noDevice ...），nil：不支持
    private(set) var micState: String?
    private(set) var micOn = false
    /// 对方的防窥模式（Hello 之后对方会说，之后有变化再说）。对方不支持（Linux、手机、旧版本）、还没说、
    /// 重连的间隙里为 nil：不显示这个开关。整台被控端一个状态，别的控制端打开 / 关掉了这里也跟着变
    private(set) var privacyState: PrivacyState?
    /// 没能打开防窥的原因（英文技术信息，对方给的）
    private(set) var privacyDetail: String?
    /// 对方能不能接这里的手柄（Hello 之后对方会说，见 Gamepads.swift）。对方不能接（手机、旧版本）、还没说、
    /// 重连的间隙里为 nil：不读手柄
    private(set) var gamepadState: GamepadSupport?
    /// 对方插不上虚拟手柄的原因（英文技术信息）
    private(set) var gamepadDetail: String?
    /// 把这里的手柄插到对方电脑上（开关，默认开）
    private(set) var gamepadEnabled = true
    /// 游戏让第 pad 个手柄震动（大、小马达 0-255；在会话的线程上）：界面交给 Gamepads
    @ObservationIgnored var onRumble: ((Int, Int, Int) -> Void)?
    /// 让对方释放了所有按键（对方也把手柄放回了原位）：界面让 Gamepads 重新发一遍手柄现在的样子
    @ObservationIgnored var onReleaseAll: (() -> Void)?
    /// 这里接着的手柄（会话界面建的，菜单里列出来）
    @ObservationIgnored weak var gamepads: Gamepads?
    /// 远端光标（UIKit 的画面直接观察，不经过 SwiftUI）
    @ObservationIgnored var onCursor: ((CursorState) -> Void)?
    @ObservationIgnored var onRemoteClipboard: ((String) -> Void)?
    @ObservationIgnored var onPhase: ((Phase) -> Void)?
    @ObservationIgnored private(set) var cursor = CursorState()

    /// 对方的平台：连上之后以对方报告的为准，之前按系统名称猜
    var os: OsKind {
        if let p = hello?.platform, p != .unknown { return p }
        return OsKind.of(hostOs)
    }

    struct ControlConflict: Equatable {
        let holderName: String
        let canTakeover: Bool
    }

    /// 重连沿用当前模式；没有收到被控端的权限消息时不提供切换。
    private(set) var requestedViewOnly: Bool
    private(set) var viewOnlyLocked: Bool?
    private(set) var viewOnlyPending = false
    /// 单控模式：当前已有其他设备控制时弹出接管提示；若本机被其他设备接管则记录对方名称。
    private(set) var controlConflict: ControlConflict?
    private(set) var takenOverBy: String?
    private(set) var takeoverPending = false
    var viewOnly: Bool { requestedViewOnly || os == .ios }
    var viewOnlyLabel: String {
        L.t(os == .ios ? "view_only_host" : viewOnlyLocked == true ? "view_only_locked" : "view_only")
    }

    @ObservationIgnored private weak var app: AppModel?
    @ObservationIgnored private let client: ControllerClient
    @ObservationIgnored private let saved: SavedDevice?
    @ObservationIgnored private var resume: String?
    @ObservationIgnored private var hostKey: String?
    @ObservationIgnored private var pairing: String?
    @ObservationIgnored private let wake = NSCondition()
    @ObservationIgnored private var woken = false
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var background = false
    /// 远程画面不在屏幕上（回到了首页）：降到 5 fps，声音照常
    @ObservationIgnored private var hidden = false
    /// 系统画中画（PiP）小窗正在运行：退后台时继续保持流畅视频流
    private(set) var pipActive = false
    @ObservationIgnored private var connectedOnce = false
    @ObservationIgnored private var handle: Int64 = 0
    @ObservationIgnored private var sid: Int64 = -1
    @ObservationIgnored private var cursorSlots: [Int: CursorState] = [:]
    @ObservationIgnored let sync = AvSync()
    @ObservationIgnored private(set) var decoder: VideoDecoder!
    @ObservationIgnored private var audio: AudioPlayer?
    @ObservationIgnored private let audioLock = NSLock()
    @ObservationIgnored private var mic: MicCapture?
    @ObservationIgnored private var micRequest: UUID?
    @ObservationIgnored private var sender: InputSender!
    @ObservationIgnored private var sentSettings: Quality?
    @ObservationIgnored private var sentAudio = false
    /// 要防窥模式（开关）：重连时在连接选项里带上，对方就一直保持着。跟着对方说的状态变。只在主线程上用
    @ObservationIgnored private var privacyWanted = false
    @ObservationIgnored private var initialVirtualDisplayPref: CloudVirtualDisplayPref?
    @ObservationIgnored private var appliedSavedVirtualDisplay = false
    @ObservationIgnored private var viewport: VideoFit.Viewport?
    @ObservationIgnored private var pendingViewport: VideoFit.Viewport?
    @ObservationIgnored private var viewportWork: DispatchWorkItem?
    @ObservationIgnored private var frameLimit: (Codec, Int)?
    @ObservationIgnored private var handlerIds: [UUID] = []
    @ObservationIgnored private var grantName = ""
    @ObservationIgnored private var grantOs = ""
    @ObservationIgnored private let fsLock = NSLock()
    @ObservationIgnored private var nextFsReqId: UInt32 = 1
    @ObservationIgnored private var fsWaiters: [UInt32: (Result<JSON, Error>) -> Void] = [:]
    @ObservationIgnored var onClipboardFiles: ((Int64, [JSON]) -> Void)?

    init(app: AppModel, code: String, resume: String?, hostKey: String?, pairing: String?, viewOnly: Bool,
         extensionSize: ExtensionResolution?, sameAccount: Bool = false) {
        self.sameAccount = sameAccount
        self.activeHostKey = hostKey
        requestedViewOnly = viewOnly
        self.extensionSize = extensionSize
        self.app = app
        let client = app.controller
        self.client = client
        self.code = code
        self.pairing = pairing
        self.resume = resume
        self.hostKey = hostKey
        let cloud = app.cloudDevice(on: client.address, code: code)
        let prefCode = client.address == app.settings.server ? code : deviceKey(client.address, code)
        self.prefCode = prefCode
        saved = app.devices.get(deviceKey(client.address, code))
        hostName = saved?.title ?? cloud?.displayName ?? Code.format(code)
        hostOs = saved?.hostOs ?? cloud?.os ?? ""
        let savedSlot = DeviceSessionPrefStore.load(code: prefCode, hostKey: hostKey)
        audioOn = savedSlot?.audio ?? app.settings.audio
        if let hm = savedSlot?.hostMute { hostMuteWanted = hm }
        if let pr = savedSlot?.privacy { privacyWanted = pr }
        initialVirtualDisplayPref = savedSlot?.virtualDisplay
        avSyncOn = app.settings.avSync
        // 握手和 Hello 后使用同一套偏好，优先恢复该设备上次记住的画质（本地或云端同步）。
        let codec = Self.preferredCodec(local: VideoDecoder.decodable, preferred: Codec.fromWire(app.settings.codec))
        if var remembered = DeviceQualityStore.load(code: prefCode, hostKey: hostKey) {
            if !VideoDecoder.decodable.contains(remembered.codec) { remembered.codec = codec }
            quality = remembered
        } else if let cq = savedSlot?.quality, let cc = Codec.fromWire(cq.codec) {
            let resolvedCodec = VideoDecoder.decodable.contains(cc) ? cc : codec
            quality = Quality(fps: cq.fps, kbps: cq.bitrateKbps, maxShort: cq.maxShort, adaptive: cq.adaptive, codec: resolvedCodec,
                              autoResolution: cq.autoResolution ?? false)
        } else {
            quality = Preset.of(app.settings.preset).quality(codec)
        }
        decoder = VideoDecoder(sync: sync, requestKeyframe: { [weak self] in
            self?.command { Commands.keyframe($0) }
        }, onTooLarge: { [weak self] c, w, h in self?.onTooLarge(c, w, h) })
        sender = InputSender { [weak self] events in
            guard let self, !self.viewOnly else { return }
            self.command { Commands.input($0, events) }
        }
    }

    func start() {
        handlerIds.append(client.onHostOnline { [weak self] c in if c == self?.code { self?.signal() } })
        var was: ServerState?
        handlerIds.append(client.onServer { [weak self] s in
            if s.isConnected, was?.isConnected != true { self?.signal() }
            was = s
        })
        if client.lan { handlerIds.append(client.onNetwork { [weak self] in self?.signal() }) }
        let t = Thread { [weak self] in self?.run() }
        t.name = "airhand-session"
        t.qualityOfService = .userInteractive
        t.start()
    }

    // ───────────────────────────── 连接 ─────────────────────────────

    private func signal() {
        wake.lock()
        woken = true
        wake.broadcast()
        wake.unlock()
    }

    private func sleep(_ seconds: Double) {
        wake.lock()
        if !woken && !closed { _ = wake.wait(until: Date().addingTimeInterval(seconds)) }
        woken = false
        wake.unlock()
    }

    private func main(_ f: @escaping () -> Void) { DispatchQueue.main.async(execute: f) }

    private func setPhase(_ p: Phase) {
        main {
            guard self.phase != .closed || p == .closed else { return }
            self.phase = p
            self.onPhase?(p)
        }
    }

    private func run() {
        client.acquire()
        defer {
            stopAudio()
            client.release()
            if closed { setPhase(.closed) }
        }
        var attempts = 0
        while !closed {
            if let p = waitServer(connectedOnce ? .infinity : 12) {
                setPhase(.failed(p))
                break
            }
            if closed { break }
            let h = client.handle
            // 画质、显示器、防窥这些状态都在主线程上改：在主线程上读
            let (settings, privacy, size, route, only) = DispatchQueue.main.sync {
                let settings = currentSettings()
                sentSettings = settings
                return (settings, privacyWanted, extensionSize, app?.settings.route ?? .auto, requestedViewOnly)
            }
            let withAudio = audioOn && !background
            sentAudio = withAudio
            // 防窥模式也在握手里就说：断线重连时对方一直保持着，它的屏幕不会在重连的间隙露出来
            let cmd = Commands.connect(code: code, resume: resume, settings: settings, hostKey: hostKey, pairing: pairing, audio: withAudio,
                                       privacy: privacy, viewOnly: only, extensionSize: size, route: route)
            let r = Json.parse(Native.ctlCall(h, Json.string(cmd))) ?? ["err": ["kind": "failed", "detail": "bad reply"]]
            if closed {
                if let ok = r.obj("ok"), let s = ok.int("sid") { _ = Native.ctlCall(h, Json.string(Commands.disconnect(UInt32(s)))) }
                break
            }
            if let ok = r.obj("ok"), let s = ok.int("sid") {
                attempts = 0
                onConnected(h, ok, UInt32(s))
                guard let end = pump(h, UInt32(s)) else { break }
                sid = -1
                // 对方还没重新说它的防窥模式（要不要开着留着，重连时告诉它）
                main {
                    self.stats = nil
                    self.stopMic()
                    self.hostMute = nil
                    self.privacyState = nil
                    self.lockState = nil
                    self.controlConflict = nil
                    self.takeoverPending = false
                    self.extensionState = nil
                    self.virtualDisplay = nil
                    // 重连后被控端可能已经换回默认的分辨率：再恢复一次
                    self.appliedSavedVirtualDisplay = false
                    self.extensionRotatable = false
                    self.extensionPositionSupported = false
                    self.extensionShared = false
                    self.privacyDetail = nil
                }
                failAllFsWaiters("连接已断开")
                decoder.resetStream()
                stopAudio()
                if closed { break }
                if !end.retry {
                    setPhase(connectedOnce ? .ended(end.problem) : .failed(end.problem))
                    break
                }
                setPhase(.reconnecting(end.problem))
                sleep(0.8)
                continue
            }
            let p = Problem.parse(r.obj("err"))
            attempts += 1
            switch p.kind {
            case "hostOffline" where !client.lan:
                setPhase(.waitingHost(p))
                sleep(60)
            case "kicked":
                let retryPlain = resume != nil && !connectedOnce
                resume = nil
                if retryPlain { continue }
                setPhase(connectedOnce ? .ended(p) : .failed(p))
                return
            // 局域网没有“等它上线”：断了之后隔一会儿重拨，直到用户断开。第一次就连不上的直接说明
            case "hostUnresponsive" where client.lan && connectedOnce:
                setPhase(.reconnecting(p))
                sleep(LANEndpoint.redial(attempts))
            case "notConnected", "serverTimeout", "serverLost":
                if !connectedOnce && attempts >= 3 {
                    setPhase(.failed(p))
                    return
                }
                if connectedOnce { setPhase(.reconnecting(p)) }
                sleep(1.6)
            default:
                setPhase(connectedOnce ? .ended(p) : .failed(p))
                return
            }
        }
    }

    /// 等到连上服务器。返回 nil 表示连上了；第一次连接时等不到就返回原因
    private func waitServer(_ limit: Double) -> Problem? {
        let start = Date()
        while !closed {
            let s = client.state
            switch s {
            case .connected:
                if client.handle != 0 { return nil }
            case .disconnected(let reason):
                if !connectedOnce && ["incompatible", "certMismatch", "failed"].contains(reason.kind) { return reason }
                if Date().timeIntervalSince(start) > limit { return reason }
            case .connecting:
                if Date().timeIntervalSince(start) > limit { return Problem(kind: "serverTimeout") }
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return nil
    }

    private func onConnected(_ h: Int64, _ ok: JSON, _ s: UInt32) {
        handle = h
        sid = Int64(s)
        cursorSlots.removeAll()
        resume = Resume.fromJson(ok.arr("resume")) ?? resume
        if let k = ok.str("hostKey"), !k.isEmpty { hostKey = k }
        let confirmedHostKey = hostKey
        let safety = ok.str("safety")
        pairing = nil
        grantName = ok.str("hostName") ?? ""
        grantOs = ok.str("hostOs") ?? ""
        main {
            self.activeHostKey = confirmedHostKey
            self.safety = safety?.isEmpty == false ? safety : nil
            self.viewOnlyLocked = nil
            self.viewOnlyPending = false
            if !self.grantName.isEmpty, self.saved?.alias.isEmpty != false { self.hostName = self.grantName }
            if !self.grantOs.isEmpty { self.hostOs = self.grantOs }
            self.micState = nil
            self.micOn = false
            self.hostMute = nil
            self.hostMuteFailed = false
            // 防窥模式：对方在 Hello 之后重新说（要不要开着已经在握手里告诉它了）；手柄也是
            self.privacyState = nil
            self.lockState = nil
            self.extensionState = nil
            self.virtualDisplay = nil
            self.privacyDetail = nil
            self.gamepadState = nil
            self.gamepadDetail = nil
        }
        if audioOn && !background { startAudio(tell: !sentAudio) } else if sentAudio { command { Commands.audio($0, false) } }
        if background { applyBackground() }
        Log.info("connected to \(client.lan ? "a LAN address" : code) (\(grantName), \(grantOs))")
    }

    private func onHello() {
        main { [grantName, grantOs, resume, hostKey] in
            guard let app = self.app, app.session === self else { return }
            app.devices.connected(server: self.server, code: self.code, name: grantName,
                                  os: grantOs, resume: resume ?? "", hostKey: hostKey)
        }
        connectedOnce = true
        setPhase(.live)
    }

    /// 读会话数据直到会话结束。返回 (原因, 是否重连)；用户关闭时返回 nil
    private func pump(_ h: Int64, _ s: UInt32) -> (problem: Problem, retry: Bool)? {
        while !closed {
            if client.handle != h { return (Problem(kind: "serverLost", detail: "connection restarted"), true) }
            switch Native.ctlPollSession(h, s, 250) {
            case .timeout: continue
            case .gone: return (Problem(kind: "sessionEnded"), true)
            case .data(let b):
                if b.first == UInt8(ascii: "{") {
                    guard let e = Json.parse(b) else { continue }
                    if e.str("type") == "closed" {
                        _ = Native.ctlCall(h, Json.string(Commands.disconnect(s)))
                        return (Problem.parse(e.obj("reason")), (e["retry"] as? Bool) ?? true)
                    }
                    handleEvent(e)
                } else {
                    handlePacket(h, s, b)
                }
            }
        }
        return nil
    }

    private func handlePacket(_ h: Int64, _ s: UInt32, _ b: Data) {
        b.withUnsafeBytes { raw in
            switch Media.kind(raw) {
            case Media.video:
                guard let v = Media.video(raw) else {
                    Native.ctlAck(h, s, Media.seq(raw))
                    return
                }
                let size = CGSize(width: v.width, height: v.height)
                if videoSizeCache != size {
                    videoSizeCache = size
                    main { self.videoSize = size }
                }
                decoder.submit(VideoPacket(seq: v.seq, key: v.key, codec: v.codec, width: v.width, height: v.height,
                                           ptsUs: v.captureUs, data: b, offset: Media.headerLen(raw)) {
                    Native.ctlAck(h, s, v.seq)
                })
            case Media.cursor:
                let c = Media.cursor(raw)
                var shape: CursorState?
                if let sh = c.shape {
                    if let img = Self.cursorImage(raw, sh.w, sh.h) {
                        shape = CursorState(visible: c.visible, image: img, hotX: sh.hx, hotY: sh.hy)
                        cursorSlots[c.slot] = shape
                    }
                } else if c.cached {
                    shape = cursorSlots[c.slot]
                }
                var next = shape ?? cursor
                next.visible = c.visible
                next.inFrame = c.inFrame
                cursor = next
                main { self.onCursor?(next) }
            case Media.audio:
                let hl = Media.headerLen(raw)
                let start = raw[1] & 1 != 0
                let pts = Int64(bitPattern: Media.u64(raw, 16))
                audioLock.lock()
                let a = audio
                audioLock.unlock()
                a?.submit(AudioPacket(start: start, ptsUs: pts, data: b.dropFirst(hl), arrivedNs: Clock.nowNs))
            default: break
            }
        }
    }

    @ObservationIgnored private var videoSizeCache: CGSize?

    private func handleEvent(_ e: JSON) {
        switch e.str("type") {
        case "hello":
            let codecs = e.strings("codecs").compactMap(Codec.fromWire)
            let h = HostHello(hostname: e.str("hostname") ?? "", os: e.str("os") ?? "", version: e.str("version") ?? "",
                              displays: DisplayInfo.parseList(e.arr("displays")), current: e.int("current") ?? 0,
                              codecs: codecs, platform: OsKind.fromWire(e.str("platform")), touch: e.bool("touch"),
                              actions: e.strings("actions").compactMap { SystemAction(rawValue: $0) })
            main {
                self.hello = h
                self.displays = h.displays
                self.currentDisplay = h.current
                if !h.hostname.isEmpty, self.saved?.alias.isEmpty != false { self.hostName = h.hostname }
                let best = self.pickCodec(codecs)
                if self.quality.codec != best {
                    var q = self.quality
                    q.codec = best
                    self.setQuality(q)
                } else {
                    self.refreshSettings()
                }
            }
            onHello()
        case "viewOnly":
            let on = e.bool("on"), locked = e.bool("locked")
            main {
                guard self.extensionSize == nil else { return }
                self.viewOnlyPending = false
                self.viewOnlyLocked = locked || self.os == .ios
                self.applyViewOnly(on || locked || self.os == .ios)
            }
        case "encoder":
            let info = EncoderInfo(codec: Codec.fromWire(e.str("codec")) ?? .h264, name: e.str("name") ?? "", hardware: e.bool("hardware"),
                                   width: e.int("width") ?? 0, height: e.int("height") ?? 0)
            main { self.encoder = info }
        case "displays":
            let list = DisplayInfo.parseList(e.arr("displays"))
            let cur = e.int("current") ?? 0
            main {
                self.displays = list
                self.currentDisplay = cur
                self.frameLimit = nil
                self.refreshSettings()
            }
        case "stats":
            let route = e.obj("route")
            let st = Stats(fps: e.dbl("fps") ?? 0, kbps: e.dbl("kbps") ?? 0, rttMs: e.dbl("rttMs"), width: e.int("width") ?? 0,
                           height: e.int("height") ?? 0, direct: e.bool("direct"), routeState: route?.str("state"),
                           directMs: route?.dbl("directMs"), relayMs: route?.dbl("relayMs"), family: route?.int("family"))
            main { self.stats = st }
        case "notice":
            guard let o = e.obj("notice") else { return }
            let n = Notice(kind: o.str("kind") ?? "", detail: o.str("detail"), screen: o.bool("screen"), input: o.bool("input"),
                           active: o.bool("active"))
            main {
                var m = self.notices
                switch n.kind {
                case "captureRecovered": m["capture"] = nil
                case "audioRecovered": m["audio"] = nil
                case "captureFailed": m["capture"] = n
                case "audioFailed": m["audio"] = n
                case "missingPermissions": m["permissions"] = (!n.screen && !n.input) ? nil : n
                // 对方 Mac 走 Wi-Fi、AWDL 开着：插上网线、暂停了 AWDL 时撤下
                case "awdl": m["awdl"] = n.active ? n : nil
                default: m[n.kind] = n
                }
                self.notices = m
            }
        case "clipboard":
            if let text = e.str("text"), !text.isEmpty {
                main {
                    guard !self.viewOnly else { return }
                    if let cb = self.onRemoteClipboard {
                        cb(text)
                    } else {
                        UIPasteboard.general.string = text
                    }
                    self.app?.show(L.t("clipboard_received"))
                }
            }
        case "clipboardFiles":
            let items = (e.arr("items") ?? []).compactMap { $0 as? JSON }
            let clip = e.int("clip") ?? 0
            guard handle != 0, sid >= 0, !items.isEmpty else { return }
            let r = Json.parse(Native.ctlCall(handle, Json.string(["cmd": "remoteFiles", "sid": sid, "clip": clip])))
            if let key = (r?["ok"] as? NSNumber)?.int64Value {
                main { if !self.viewOnly { ClipFiles.received(key: key, items: items) } }
            }
        case "fileError":
            Log.warn("a clipboard file couldn't be transferred: \(e.str("name") ?? "") (\(e.str("error") ?? ""))")
        case "mic":
            let state = e.str("state")
            main {
                guard !self.viewOnly else { return }
                self.micState = state
                if state != "ready" && state != "preparing" && self.micOn { self.setMic(false) }
            }
        case "virtualDisplay":
            let status = e.obj("status").flatMap(VirtualDisplayStatus.init)
            main {
                guard !self.viewOnly else { return }
                self.virtualDisplay = status
                if let st = status,
                   !self.appliedSavedVirtualDisplay,
                   self.extensionSize == nil,
                   st.editable,
                   let pref = self.initialVirtualDisplayPref {
                    self.appliedSavedVirtualDisplay = true
                    let target = ExtensionResolution(width: pref.width, height: pref.height, follow: pref.follow)
                    if st.size != target || (self.os == .windows && st.scale != pref.scale) || (self.os == .mac && st.drifted) {
                        if target.follow || target.valid || (target.width == 0 && st.size.valid) {
                            self.command { Commands.virtualDisplay($0, target, pref.scale) }
                        }
                    }
                }
            }
        case "lockState":
            let locked = e.bool("locked")
            let canUnlock = e.bool("canUnlock")
            let result = e.str("result")
            main {
                self.lockState = LockState(locked: locked, canUnlock: canUnlock, result: result)
            }
        case "controlConflict":
            let holder = e.str("holderName") ?? ""
            let canTakeover = e.bool("canTakeover")
            let takenOver = e.str("takenOverBy")
            main {
                self.takeoverPending = false
                if let by = takenOver, !by.isEmpty {
                    self.takenOverBy = by
                    self.controlConflict = nil
                } else if canTakeover && !holder.isEmpty {
                    self.controlConflict = ControlConflict(holderName: holder, canTakeover: true)
                } else {
                    self.controlConflict = nil
                }
            }
        case "fileManager":
            if let resp = e.obj("response"), let reqId = resp.int("reqId") {
                resolveFsWaiter(UInt32(reqId), response: resp)
            }
        case "extension":
            let state = ExtensionState.fromWire(e.str("state"))
            let wide = e["landscape"] as? Bool
            let shared = e.bool("shared")
            let position = e.str("position").flatMap(ExtensionPosition.init(rawValue:))
            main {
                guard var size = self.extensionSize else { return }
                self.extensionState = state
                self.extensionShared = shared
                self.extensionRotatable = wide != nil && !shared
                self.extensionPositionSupported = position != nil
                if let wide { size = size.oriented(wide) }
                if state == .on, let position { size.position = position }
                self.extensionSize = size
            }
        case "hostMute":
            let on = e.bool("on"), failed = e.bool("failed")
            main {
                guard !self.viewOnly else { return }
                let first = self.hostMute == nil
                self.hostMute = on
                self.hostMuteFailed = failed
                if first && self.hostMuteWanted && !on { self.setHostMute(true) }
                else { self.hostMuteWanted = on }
            }
        case "privacy":
            let state = PrivacyState.fromWire(e.str("state"))
            let detail = e.str("detail")
            main {
                guard !self.viewOnly, self.extensionSize == nil else { return }
                let was = self.privacyState
                let previousDetail = self.privacyDetail
                // 开关跟着对方说的变：别的控制端打开 / 关掉了、没能打开，都以对方的为准
                self.privacyWanted = state.active
                self.privacyState = state
                self.privacyDetail = detail
                if state == .screenOnly, was != state { self.app?.show(L.t("privacy_screen_only")) }
                // 没能打开（Windows 换虚拟显示器要几秒，用户可能已经关了菜单）：提示一下
                if state == .failed, was != .failed { self.app?.show(L.t("privacy_failed", detail ?? "—")) }
                // 自动开启或重连时尝试过才带原因，单纯缺权限或驱动不打扰。
                if state == .unavailable, detail != nil, was != state || previousDetail != detail {
                    self.app?.show(L.t(self.os == .mac ? "privacy_unavailable_mac" : "privacy_unavailable"))
                }
            }
        case "gamepad":
            let state = GamepadSupport.fromWire(e.str("state"))
            let detail = e.str("detail")
            main {
                guard !self.viewOnly else { return }
                self.gamepadDetail = detail
                self.gamepadState = state
            }
        case "rumble":
            guard !viewOnly else { return }
            onRumble?(e.int("pad") ?? 0, e.int("large") ?? 0, e.int("small") ?? 0)
        default: break
        }
    }

    // ───────────────────────────── 画质 ─────────────────────────────

    private func currentSettings() -> Quality {
        var q = quality
        q.maxShort = decodableMaxShort(q)
        q.autoResolution = false
        if background && pipActive {
            q.fps = min(q.fps, 30)
        } else if background {
            q.fps = 2
        } else if hidden {
            q.fps = min(q.fps, 5)
        }
        return q
    }

    private func decodableMaxShort(_ q: Quality) -> Int {
        var s = q.maxShort
        if let d = displays.first(where: { $0.index == currentDisplay }), let viewport {
            s = viewport.limit(d.width, d.height, cap: s, auto: q.autoResolution && extensionSize == nil)
        }
        if let (c, limit) = frameLimit, c == q.codec { s = VideoFit.stricter(s, limit) }
        return s
    }

    private func onTooLarge(_ c: Codec, _ w: Int, _ h: Int) {
        main {
            let short = min(w, h)
            let limit = short > 1440 ? 1440 : (short > 1080 ? 1080 : 720)
            self.frameLimit = (c, limit)
            Log.info("\(w)x\(h) doesn't fit the \(c.label) decoder, asking for a short side of at most \(limit)")
            self.refreshSettings()
        }
    }

    private func refreshSettings() {
        if currentSettings() != sentSettings { sendSettings() }
    }

    private func sendSettings() {
        let s = currentSettings()
        if sendCommand({ Commands.settings($0, s) }) { sentSettings = s }
    }

    // ───────────────────────────── 命令 ─────────────────────────────

    /// 给当前会话发命令。没连上时丢掉
    func command(_ make: @escaping (UInt32) -> JSON) {
        _ = sendCommand(make)
    }

    private func sendCommand(_ make: (UInt32) -> JSON) -> Bool {
        let h = handle
        let s = sid
        guard h != 0, s >= 0, !closed else { return false }
        let cmd = make(UInt32(s))
        let r = Native.ctlCall(h, Json.string(cmd))
        if r.contains("\"err\"") {
            Log.warn("\(cmd.str("cmd") ?? "?") failed: \(r)")
            return false
        }
        return true
    }

    /// 输入事件（触控、键盘）。`now=false` 的会和后面的鼠标移动合并
    func input(_ events: [JSON], now: Bool = true) {
        guard !viewOnly, phase == .live, extensionSize == nil || extensionState == .on else { return }
        sender.send(events, now: now)
        if events.contains(where: { $0.str("type") == "releaseAll" }) { onReleaseAll?() }
    }

    /// 这里的手柄的输入（Gamepads 拼好的）。`now=false` 的和后面的合并
    func gamepad(_ events: [JSON], now: Bool) {
        if !viewOnly, phase == .live, gamepadEnabled { sender.send(events, now: now) }
    }

    /// 把这里的手柄插到对方电脑上（开关）：关掉时对方拔掉它们
    func setGamepadEnabled(_ on: Bool) {
        guard !viewOnly, on != gamepadEnabled else { return }
        if !on, phase == .live, gamepadState != nil {
            sender.send((0..<Gamepads.maxPads).map { Input.gamepadRemoved($0) }, now: true)
        }
        gamepadEnabled = on
    }

    func setQuality(_ q: Quality) {
        quality = q
        DeviceQualityStore.save(q, code: prefCode, hostKey: activeHostKey)
        let cq = CloudQualityPref(fps: q.fps, bitrateKbps: q.kbps, maxShort: q.maxShort, adaptive: q.adaptive,
                                  codec: q.codec.wire, autoResolution: q.autoResolution)
        let hk = activeHostKey
        let c = prefCode
        Task { @MainActor [weak app] in
            app?.account.schedulePushDeviceMobilePref(hostKey: hk, code: c, patch: CloudDeviceSlotPref(quality: cq))
        }
        sendSettings()
    }

    /// Use the first layout immediately. Rotation, split view and pinch zoom
    /// share one settling timer so an intermediate layout cannot reset zoom.
    func setViewport(_ next: VideoFit.Viewport) {
        guard next.size.width > 0, next.size.height > 0, next != pendingViewport else { return }
        pendingViewport = next
        viewportWork?.cancel()
        if viewport == nil {
            viewport = next
            refreshSettings()
            return
        }
        let w = DispatchWorkItem { [weak self] in
            self?.viewport = next
            self?.refreshSettings()
        }
        viewportWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
    }

    /// 双方都支持的编码格式（对方能编码、本机能硬件解码），压缩率从高到低
    var usableCodecs: [Codec] { Codec.priority.filter { (hello?.codecs ?? []).contains($0) && VideoDecoder.decodable.contains($0) } }

    private func pickCodec(_ host: [Codec]) -> Codec {
        Self.preferredCodec(local: VideoDecoder.decodable, host: host, preferred: Codec.fromWire(app?.settings.codec))
    }

    static func preferredCodec(local: [Codec], host: [Codec] = Codec.priority, preferred: Codec?) -> Codec {
        if let preferred, local.contains(preferred), host.contains(preferred) { return preferred }
        return Codec.priority.first { local.contains($0) && host.contains($0) } ?? .h264
    }

    /// 选编码格式（nil = 自动）：记进设置，以后的会话也用它
    func setCodec(_ c: Codec?) {
        app?.settings.codec = c?.wire ?? ""
        guard let host = hello?.codecs else { return }
        let next = pickCodec(host)
        if quality.codec != next {
            var q = quality
            q.codec = next
            setQuality(q)
        }
    }

    func setExtensionOrientation(_ mode: ExtensionOrientation) {
        guard extensionRotatable, extensionState == .on else { return }
        extensionSize?.follow = mode == .follow
        if mode != .follow { orientExtension(mode == .landscape) }
    }

    func setExtensionPosition(_ position: ExtensionPosition) {
        guard phase == .live, extensionPositionSupported, !extensionShared, extensionState == .on,
              let size = extensionSize, size.position != position else { return }
        command { Commands.positionExtension($0, position) }
    }

    func configureVirtualDisplay(_ size: ExtensionResolution, scale: Int) {
        guard !viewOnly, phase == .live, virtualDisplay?.editable == true,
              size == ExtensionResolution(width: 0, height: 0) || (extensionSize == nil && size.valid) else { return }
        appliedSavedVirtualDisplay = true
        let pref = CloudVirtualDisplayPref(width: size.width, height: size.height, scale: scale, follow: size.follow)
        initialVirtualDisplayPref = pref
        let hk = activeHostKey
        let c = prefCode
        Task { @MainActor [weak app] in
            app?.account.schedulePushDeviceMobilePref(hostKey: hk, code: c, patch: CloudDeviceSlotPref(virtualDisplay: pref))
        }
        command { Commands.virtualDisplay($0, size, scale) }
    }

    func orientExtension(_ wide: Bool) {
        guard phase == .live, extensionRotatable, extensionState == .on,
              let size = extensionSize, size.landscape != wide else { return }
        command { Commands.orientExtension($0, wide) }
    }

    func selectDisplay(_ index: Int) {
        guard extensionSize == nil else { return }
        command { Commands.display($0, index) }
    }

    /// 请求接管当前设备的独占控制权（会断开原控制端）
    func takeoverControl() {
        guard phase == .live, sid >= 0, !closed, !takeoverPending else { return }
        takeoverPending = true
        command { Commands.takeoverControl($0) }
    }

    /// 暂不接管，保持仅观看模式
    func stayViewOnlyFromConflict() {
        controlConflict = nil
        takeoverPending = false
        if phase == .live, sid >= 0, !closed {
            command { Commands.viewOnly($0, true) }
        }
    }

    /// 主动向被控端请求一个关键帧，花屏或偶发卡顿时快速自愈
    func requestKeyframeNow() {
        guard phase == .live, sid >= 0, !closed else { return }
        command { Commands.keyframe($0) }
    }

    /// 一键锁定远端电脑屏幕（Mac: Ctrl+⌘+Q，Windows/Linux: Win+L）
    func lockRemoteScreen() {
        guard phase == .live, !viewOnly else { return }
        let keys: [String] = os == .mac ? ["ControlLeft", "MetaLeft", "KeyQ"] : ["MetaLeft", "KeyL"]
        var events: [JSON] = []
        for k in keys { events.append(Input.key(k, true)) }
        for k in keys.reversed() { events.append(Input.key(k, false)) }
        sender.send(events)
    }

    /// 通过 Noise 加密隧道向远端发送文件管理器请求并等待配对响应
    func fsRequest(_ payload: JSON, timeout: TimeInterval = 20) async throws -> JSON {
        guard phase == .live, sid >= 0, !closed else {
            throw NSError(domain: "AirhandFS", code: -1, userInfo: [NSLocalizedDescriptionKey: "远端会话未就绪"])
        }
        let reqId: UInt32 = {
            fsLock.lock()
            defer { fsLock.unlock() }
            let id = nextFsReqId
            nextFsReqId = nextFsReqId &+ 1
            if nextFsReqId == 0 { nextFsReqId = 1 }
            return id
        }()
        var req = payload
        req["reqId"] = Int(reqId)
        return try await withCheckedThrowingContinuation { cont in
            let done = NSLock()
            var finished = false
            let finish: (Result<JSON, Error>) -> Void = { result in
                done.lock()
                if finished { done.unlock(); return }
                finished = true
                done.unlock()
                cont.resume(with: result)
            }
            fsLock.lock()
            fsWaiters[reqId] = finish
            fsLock.unlock()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self else { return }
                self.fsLock.lock()
                let cb = self.fsWaiters.removeValue(forKey: reqId)
                self.fsLock.unlock()
                cb?(.failure(NSError(domain: "AirhandFS", code: -2, userInfo: [NSLocalizedDescriptionKey: "远端响应超时"])))
            }
            command { Commands.fileManager($0, req) }
        }
    }

    private func resolveFsWaiter(_ reqId: UInt32, response: JSON) {
        fsLock.lock()
        let cb = fsWaiters.removeValue(forKey: reqId)
        fsLock.unlock()
        cb?(.success(response))
    }

    private func failAllFsWaiters(_ message: String) {
        fsLock.lock()
        let pending = fsWaiters
        fsWaiters.removeAll()
        fsLock.unlock()
        let err = NSError(domain: "AirhandFS", code: -3, userInfo: [NSLocalizedDescriptionKey: message])
        for (_, cb) in pending { cb(.failure(err)) }
    }

    func setViewOnly(_ on: Bool) {
        guard phase == .live, sid >= 0, !closed, extensionSize == nil, os != .ios,
              viewOnlyLocked == false, !viewOnlyPending, on != viewOnly else { return }
        viewOnlyPending = true
        // 先停止操作，恢复控制必须等对方确认。
        if on { applyViewOnly(true) }
        command { Commands.viewOnly($0, on) }
    }

    private func applyViewOnly(_ on: Bool) {
        requestedViewOnly = on
        guard on else { return }
        sender.clear()
        mouseLock = false
        stopMic()
        micState = nil
        hostMute = nil
        hostMuteWanted = false
        privacyState = nil
        privacyWanted = false
        virtualDisplay = nil
        gamepadState = nil
    }

    func setHostMute(_ on: Bool) {
        guard !viewOnly, hostMute != nil else { return }
        hostMuteWanted = on
        let hk = activeHostKey
        let c = prefCode
        Task { @MainActor [weak app] in
            app?.account.schedulePushDeviceMobilePref(hostKey: hk, code: c, patch: CloudDeviceSlotPref(hostMute: on))
        }
        command { Commands.hostMute($0, on) }
    }

    func setAudio(_ on: Bool) {
        audioOn = on
        let hk = activeHostKey
        let c = prefCode
        Task { @MainActor [weak app] in
            app?.account.schedulePushDeviceMobilePref(hostKey: hk, code: c, patch: CloudDeviceSlotPref(audio: on))
        }
        if on { startAudio() } else { stopAudio() }
    }

    func setAvSync(_ on: Bool) {
        avSyncOn = on
        app?.settings.avSync = on
        audioLock.lock()
        sync.setEnabled(on && audio != nil)
        audioLock.unlock()
        decoder.refreshTiming()
    }

    private func startAudio(tell: Bool = true) {
        audioLock.lock()
        guard !closed, !background, audioOn else { audioLock.unlock(); return }
        if audio == nil {
            let token = sync.reset()
            do {
                let player = try AudioPlayer(sync: sync, token: token) { [weak self] player, error in
                    // 引擎启停和换设备的结果异步回到主线程，忽略重连前的旧播放器。
                    guard let self, self.audioLock.withLock({ self.audio === player }) else { return }
                    self.audioError = error
                }
                audio = player
                sync.setEnabled(avSyncOn)
                AudioIO.shared.start(player)
            } catch {
                // 初始化失败不能同步回调再取 audioLock，否则连收画面的线程也会卡住。
                sync.setEnabled(false)
                audioLock.unlock()
                decoder.refreshTiming()
                main { self.audioError = String(describing: error) }
                command { Commands.audio($0, false) }
                return
            }
        }
        audioLock.unlock()
        if tell { command { Commands.audio($0, true) } }
    }

    private func stopAudio() {
        command { Commands.audio($0, false) }
        audioLock.lock()
        audio?.release()
        audio = nil
        _ = sync.reset()
        sync.setEnabled(false)
        audioLock.unlock()
        decoder.refreshTiming()
        main {
            if self.audioLock.withLock({ self.audio == nil }) { self.audioError = nil }
        }
    }

    // ── 麦克风 ──

    /// 打开 / 关闭本机麦克风（转发给被控端，它那边的程序当作一个麦克风用）
    func setMic(_ on: Bool) {
        if on && viewOnly { return }
        if on == micOn { return }
        if on {
            guard micState == "ready" else {
                app?.show(L.t(micState == "busy" ? "mic_busy" : "mic_unavailable"))
                return
            }
            let request = UUID()
            micRequest = request
            MicCapture.requestPermission { [weak self] granted in
                guard let self, self.micRequest == request else { return }
                self.micRequest = nil
                guard !self.closed, !self.background, !self.viewOnly, self.phase == .live, self.micState == "ready" else { return }
                guard granted else {
                    self.app?.show(L.t("mic_denied"))
                    return
                }
                let h = self.handle
                let s = self.sid
                guard h != 0, s >= 0 else { return }
                self.command { Commands.mic($0, true) }
                let m = MicCapture(onFailure: { [weak self] capture in
                    guard let self, self.mic === capture else { return }
                    self.stopMic()
                    self.app?.show(L.t("mic_unavailable"))
                }) { packet in Native.ctlMic(h, UInt32(s), packet) }
                do {
                    try m.start()
                    self.mic = m
                    self.micOn = true
                    self.app?.show(L.t("mic_on_toast"))
                } catch {
                    Log.warn("can't start the microphone: \(error)")
                    self.command { Commands.mic($0, false) }
                    self.app?.show(L.t("mic_unavailable"))
                }
            }
        } else {
            stopMic()
        }
    }

    private func stopMic() {
        micRequest = nil
        let m = mic
        mic = nil
        m?.stop()
        if micOn || m != nil { command { Commands.mic($0, false) } }
        micOn = false
    }

    // ── 防窥模式 ──

    /// 打开 / 关闭对方的防窥模式。实际保护范围由对方的 privacy 状态说明。
    /// 先显示成正在打开 / 已关闭，对方换好了再说（Windows 换成虚拟显示器要几秒）。对方还没说它的状态时只记下来
    func setPrivacy(_ on: Bool) {
        guard !viewOnly, extensionSize == nil else { return }
        if let s = privacyState, !s.usable { return }
        privacyWanted = on
        let hk = activeHostKey
        let c = prefCode
        Task { @MainActor [weak app] in
            app?.account.schedulePushDeviceMobilePref(hostKey: hk, code: c, patch: CloudDeviceSlotPref(privacy: on))
        }
        guard privacyState != nil, handle != 0, sid >= 0, !closed else { return }
        command { Commands.privacy($0, on) }
        privacyDetail = nil
        privacyState = on ? .starting : .off
    }

    /// Fork Phase 2: send E2E unlock credentials directly to the host's privileged unlock service.
    func sendUnlock(_ password: String) {
        guard !viewOnly, !password.isEmpty, handle != 0, sid >= 0, !closed else { return }
        command { Commands.unlock($0, password) }
    }

    func clearLockResult() {
        lockState?.result = nil
    }

    // ── 其他 ──

    /// 系统操作（只有对方在 Hello 里列出的才发）
    func system(_ a: SystemAction) {
        if hello?.actions.contains(a) == true { input([Input.system(a)]) }
    }

    func sendClipboard(_ text: String) {
        if !viewOnly, !text.isEmpty { command { Commands.clipboard($0, text) } }
    }

    /// 以键盘输入的方式把文本打到对方当前的输入框里
    func typeText(_ text: String) {
        var rest = Substring(text)
        while !rest.isEmpty {
            let chunk = rest.prefix(512)
            input([Input.text(String(chunk))])
            rest = rest.dropFirst(chunk.count)
        }
    }

    /// 把本机的文件放进对方的剪贴板（对方粘贴时才传）。文件描述符不管成不成都归这里：
    /// 交给 Rust 就由 Rust 关（出错时也是），没连着时在这里关
    func offerFiles(_ files: [JSON]) -> Bool {
        let h = handle
        let s = sid
        guard !viewOnly, h != 0, s >= 0, !closed else {
            for f in files { if let fd = f.int("fd") { Darwin.close(Int32(fd)) } }
            return false
        }
        let r = Native.ctlCall(h, Json.string(["cmd": "offerFiles", "sid": s, "files": files]))
        return !r.contains("\"err\"")
    }

    func retryNow() { signal() }

    func setHidden(_ h: Bool) {
        if hidden == h { return }
        hidden = h
        sendSettings()
    }

    func setPiPActive(_ active: Bool) {
        if pipActive == active { return }
        pipActive = active
        applyBackground()
    }

    /// 画面不在屏幕上（应用切到后台）：降到很低的帧率（画中画小窗期间保持流式更新），回来时极速恢复并立即唤醒重连
    func setBackground(_ bg: Bool) {
        if background == bg { return }
        background = bg
        applyBackground()
    }

    private func applyBackground() {
        sendSettings()
        if background {
            stopMic()
            if !pipActive { stopAudio() }
        } else if audioOn {
            startAudio()
        }
        // 回到前台：若断线等待中则立即唤醒重连；若仍在会话中则重建解码器并强制立刻要关键帧，避免黑屏干等
        if !background {
            if case .reconnecting = phase { signal() }
            else if case .waitingHost = phase { signal() }
            else if phase == .live {
                decoder.restart()
            }
        }
    }

    func close() {
        if closed { return }
        closed = true
        failAllFsWaiters("会话已关闭")
        signal()
        handlerIds.forEach { client.removeHandler($0) }
        let h = handle
        let s = sid
        if h != 0, s >= 0 {
            DispatchQueue.global().async { _ = Native.ctlCall(h, Json.string(Commands.disconnect(UInt32(s)))) }
        }
        stopMic()
        stopAudio()
        decoder.release()
        if case .failed = phase {} else { phase = .closed }
    }

    /// 光标形状：头后面的 RGBA（非预乘）→ CGImage
    static func cursorImage(_ b: UnsafeRawBufferPointer, _ w: Int, _ h: Int) -> CGImage? {
        let o = Media.headerLen(b)
        guard w > 0, h > 0, w <= 256, h <= 256, b.count >= o + w * h * 4 else { return nil }
        let data = Data(bytes: b.baseAddress!.advanced(by: o), count: w * h * 4)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// 向对方要多大的画面（被控端只认“短边上限”），和 Android 的 VideoFit 一样
enum VideoFit {
    struct Viewport: Equatable {
        let size: CGSize
        let zoom: CGFloat

        func limit(_ srcW: Int, _ srcH: Int, cap: Int, auto: Bool) -> Int {
            let short = min(srcW, srcH)
            guard short > 0, size.width > 0, size.height > 0 else { return cap }
            if zoom > 1 {
                let need = VideoFit.zoomMaxShort(srcW, srcH, size.width * zoom, size.height * zoom)
                return auto && cap == 0 ? need : VideoFit.looser(cap, need)
            }
            let scale = min(size.width / CGFloat(srcW), size.height / CGFloat(srcH))
            guard auto, scale < 1 else { return cap }
            return VideoFit.stricter(cap, max(360, Int(CGFloat(short) * scale + 1e-6)))
        }
    }

    static let zoomSteps = [720, 1080, 1440, 2160]

    /// 双指放大之后要的短边上限（按档位往上取，够到对方屏幕的短边就是原始分辨率 0）
    static func zoomMaxShort(_ srcW: Int, _ srcH: Int, _ shownW: CGFloat, _ shownH: CGFloat) -> Int {
        let short = min(srcW, srcH)
        guard short > 0, shownW > 0, shownH > 0 else { return 0 }
        let need = CGFloat(short) * min(shownW / CGFloat(srcW), shownH / CGFloat(srcH)) / 1.04
        guard let step = zoomSteps.first(where: { CGFloat($0) >= need }) else { return 0 }
        return step >= short ? 0 : step
    }

    static func stricter(_ a: Int, _ b: Int) -> Int { a == 0 ? b : (b == 0 ? a : min(a, b)) }
    static func looser(_ a: Int, _ b: Int) -> Int { (a == 0 || b == 0) ? 0 : max(a, b) }
}
