import CryptoKit
import Darwin
import Foundation

/// App 和屏幕广播扩展共用的存储：都在 App Group 的共享目录里（没有 App Group 时退回 App 自己的目录，
/// 例如没签名的调试构建；那样扩展读不到，共享本机就用不了）。只有这台设备上 Airhand 自己的两个进程能读，
/// 不备份，卸载应用时系统一并删除。
enum SharedStore {
    static let group: String = (Bundle.main.object(forInfoDictionaryKey: "AirhandAppGroup") as? String)
        .flatMap { $0.isEmpty ? nil : $0 } ?? "group.app.airhand.ios"

    static let dir: URL = {
        let fm = FileManager.default
        let base = fm.containerURL(forSecurityApplicationGroupIdentifier: group)
            ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("Airhand", isDirectory: true)
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        var u = d
        var v = URLResourceValues()
        v.isExcludedFromBackup = true
        try? u.setResourceValues(v)
        return d
    }()

    static var hasGroup: Bool { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) != nil }

    static func url(_ name: String) -> URL { dir.appendingPathComponent(name) }

    static func read<T: Decodable>(_ name: String, as: T.Type) -> T? {
        guard let d = try? Data(contentsOf: url(name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }

    static func write<T: Encodable>(_ name: String, _ v: T) {
        try? put(name, v)
    }

    static func put<T: Encodable>(_ name: String, _ v: T) throws {
        try JSONEncoder().encode(v).write(to: url(name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// 没有这个文件时为 nil；读不出、内容坏了时出错，不当成没有
    static func existing<T: Decodable>(_ name: String, as: T.Type) throws -> T? {
        do {
            return try JSONDecoder().decode(T.self, from: Data(contentsOf: url(name)))
        } catch let e as CocoaError where e.code == .fileReadNoSuchFile {
            return nil
        }
    }

    /// 原子替换只能保护单次写入。App 和扩展读、改、写同一份数据时锁住同一个不被替换的文件。不能嵌套
    private static let processLock = NSLock()

    static func locked<T>(_ work: () throws -> T) throws -> T {
        processLock.lock()
        defer { processLock.unlock() }
        let fd = open(url("host.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        defer { flock(fd, LOCK_UN) }
        return try work()
    }

    static func readRaw(_ name: String) -> JSON? {
        guard let d = try? Data(contentsOf: url(name)) else { return nil }
        return Json.parse(d)
    }

    static func writeRaw(_ name: String, _ o: Any) {
        try? Json.string(o).data(using: .utf8)?.write(to: url(name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func remove(_ name: String) { try? FileManager.default.removeItem(at: url(name)) }

    // ── 文件名 ──
    static let settingsFile = "settings.json"
    /// 广播扩展首次连接主服务器时记下的证书，不能由扩展回写整份设置。
    static let hostTrustFile = "host-trust.json"
    static let identityFile = "identity.json"
    /// 本机做被控端时分配到的控制码和取回它用的密钥
    static let hostCodeFile = "host.json"
    /// 配对码和配对过的控制端（Rust 的 PairingState，原样存、原样传回去）
    static let pairingFile = "pairing.json"
    /// 广播扩展的实时状态（扩展写、App 读）
    static let hostLiveFile = "host-live.json"
    /// App 发给广播扩展的命令
    static let hostCommandFile = "host-command.json"
    /// 局域网直连自己的身份、局域网共享自己的配对状态：和经服务器的分开存（见 LANStore）
    static let lanIdentityFile = "lan-identity.json"
    static let lanPairingFile = "lan-pairing.json"
}

/// 设置（App 和扩展都读；只有 App 写）
struct AppSettings: Codable, Equatable {
    var server: String = BuildDefaults.server
    var route: RoutePolicy = .auto
    var fingerprint: String = BuildDefaults.fingerprint
    /// 第一次连上服务器时记下的证书指纹（指纹留空时）
    var trustServer: String? = nil
    var trustFp: String? = nil
    var relays: [Relay] = []
    /// 远程页选中的额外服务器；空表示主服务器。
    var selectedServer = ""
    /// 远程页选的是局域网直连。这几项只在本机用，不和账号同步
    var useLAN = false
    /// 局域网共享：只在屏幕直播期间监听，默认关闭
    var lanEnabled = false
    var lanPort = LANEndpoint.defaultPort
    /// 每次改局域网共享加一（见 `setLANSharing`），也是交给 Rust 的 generation
    var lanRevision: UInt32 = 0
    var deviceName: String = ""
    var preset: String = Preset.default.rawValue
    /// 用户选的编码格式（空 = 自动）
    var codec: String = ""
    /// auto / trackpad / touch
    var touchMode: String = "auto"
    var followPhoneOrientation: Bool = true
    /// 滚动方向：true = Mac 触控板自然滚动；false = Windows 传统鼠标滚轮方向
    var naturalScroll: Bool = true
    /// 滚动灵敏度：0.7（细腻）/ 1.0（标准）/ 1.6（快速）
    var scrollSpeed: Double = 1.0
    /// 画面右侧单指专用滚轮条
    var edgeScrollBar: Bool = false
    var doubleTapKeyboard: Bool = false
    /// 触控板双击不松手拖拽
    var doubleTapDrag: Bool = true
    /// 双指双击快速缩放（关闭时双指右键零延迟）
    var twoFingerDoubleTapZoom: Bool = false
    /// 三指左右滑切换远端桌面空间
    var threeFingerSwipeDesktop: Bool = false
    /// 切到后台时自动开启系统画中画（PiP）小窗监看
    var autoPiP: Bool = false
    /// 精准放大镜：按住左键拖拽或直触精点时在手指上方弹出 2.4× 局部放大镜
    var precisionLoupe: Bool = true
    var audio: Bool = true
    var avSync: Bool = false
    var navKeys: Bool = true
    var localCursor: Bool = true
    var tipsShown: Bool = false
    /// 更新通道：stable（默认）/ prerelease（见 Updater.swift 的 UpdateChannel）
    var updateChannel: String = "stable"
    /// 回到 Airhand 时自动检查更新（最多 6 小时一次）
    var checkUpdates: Bool = true
    /// 远程终端的字号（终端页面的 CSS 像素，8...28）：双指缩放、菜单里改，所有终端共用
    var terminalFont: Int = 13
    /// 首页输满控制码时沿用最近一次的连接方式。点设备名时也沿用仅观看。
    var preferTerminal: Bool = false
    var preferViewOnly: Bool = false
    var preferExtension: Bool = false

    init() {}

    init(from decoder: Decoder) throws {
        // 每一项都有默认值：以后加了新的设置，旧文件照样读得出
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        server = ((try? c.decode(String.self, forKey: .server)) ?? d.server).trimmingCharacters(in: .whitespacesAndNewlines)
        route = (try? c.decode(RoutePolicy.self, forKey: .route)) ?? d.route
        if Relay.reserved(server) { server = "" }
        fingerprint = (try? c.decode(String.self, forKey: .fingerprint)) ?? d.fingerprint
        trustServer = try? c.decode(String.self, forKey: .trustServer)
        trustFp = try? c.decode(String.self, forKey: .trustFp)
        relays = Relay.validated((try? c.decode([Relay].self, forKey: .relays)) ?? [], primary: server)
        let selected = try? c.decode(String.self, forKey: .selectedServer)
        selectedServer = relays.first { $0.server == selected }?.server ?? ""
        useLAN = (try? c.decode(Bool.self, forKey: .useLAN)) ?? d.useLAN
        // 端口和开关有一个不对就当作没打开，不在别的端口上监听
        if let port = try? c.decode(Int.self, forKey: .lanPort), (1...65535).contains(port) {
            lanPort = port
            lanEnabled = (try? c.decode(Bool.self, forKey: .lanEnabled)) ?? d.lanEnabled
        }
        lanRevision = (try? c.decode(UInt32.self, forKey: .lanRevision)) ?? d.lanRevision
        deviceName = (try? c.decode(String.self, forKey: .deviceName)) ?? d.deviceName
        preset = (try? c.decode(String.self, forKey: .preset)) ?? d.preset
        codec = (try? c.decode(String.self, forKey: .codec)) ?? d.codec
        touchMode = (try? c.decode(String.self, forKey: .touchMode)) ?? d.touchMode
        followPhoneOrientation = (try? c.decode(Bool.self, forKey: .followPhoneOrientation)) ?? d.followPhoneOrientation
        naturalScroll = (try? c.decode(Bool.self, forKey: .naturalScroll)) ?? d.naturalScroll
        scrollSpeed = (try? c.decode(Double.self, forKey: .scrollSpeed)).flatMap { (0.4...2.5).contains($0) ? $0 : nil } ?? d.scrollSpeed
        doubleTapKeyboard = (try? c.decode(Bool.self, forKey: .doubleTapKeyboard)) ?? d.doubleTapKeyboard
        edgeScrollBar = (try? c.decode(Bool.self, forKey: .edgeScrollBar)) ?? d.edgeScrollBar
        doubleTapDrag = (try? c.decode(Bool.self, forKey: .doubleTapDrag)) ?? d.doubleTapDrag
        twoFingerDoubleTapZoom = (try? c.decode(Bool.self, forKey: .twoFingerDoubleTapZoom)) ?? d.twoFingerDoubleTapZoom
        threeFingerSwipeDesktop = (try? c.decode(Bool.self, forKey: .threeFingerSwipeDesktop)) ?? d.threeFingerSwipeDesktop
        autoPiP = (try? c.decode(Bool.self, forKey: .autoPiP)) ?? d.autoPiP
        precisionLoupe = (try? c.decode(Bool.self, forKey: .precisionLoupe)) ?? d.precisionLoupe
        audio = (try? c.decode(Bool.self, forKey: .audio)) ?? d.audio
        avSync = (try? c.decode(Bool.self, forKey: .avSync)) ?? d.avSync
        navKeys = (try? c.decode(Bool.self, forKey: .navKeys)) ?? d.navKeys
        localCursor = (try? c.decode(Bool.self, forKey: .localCursor)) ?? d.localCursor
        tipsShown = (try? c.decode(Bool.self, forKey: .tipsShown)) ?? d.tipsShown
        updateChannel = (try? c.decode(String.self, forKey: .updateChannel)).flatMap { ["stable", "prerelease"].contains($0) ? $0 : nil } ?? d.updateChannel
        checkUpdates = (try? c.decode(Bool.self, forKey: .checkUpdates)) ?? d.checkUpdates
        terminalFont = (try? c.decode(Int.self, forKey: .terminalFont)).flatMap { (8...28).contains($0) ? $0 : nil } ?? d.terminalFont
        preferTerminal = (try? c.decode(Bool.self, forKey: .preferTerminal)) ?? d.preferTerminal
        preferViewOnly = (try? c.decode(Bool.self, forKey: .preferViewOnly)) ?? d.preferViewOnly
        preferExtension = (try? c.decode(Bool.self, forKey: .preferExtension)) ?? d.preferExtension
    }

    static func load() -> AppSettings {
        var s = SharedStore.read(SharedStore.settingsFile, as: AppSettings.self) ?? AppSettings()
        let migKey = "airhand.migrated.portrait_default_v1"
        if !UserDefaults.standard.bool(forKey: migKey) {
            UserDefaults.standard.set(true, forKey: migKey)
            if !s.followPhoneOrientation {
                s.followPhoneOrientation = true
                s.save()
            }
        }
        s.readHostTrust()
        return s
    }
    func save() { SharedStore.write(SharedStore.settingsFile, self) }

    /// 广播扩展读设置：不做迁移、不写回去（设置只由 App 写）
    static func stored() -> AppSettings {
        var s = SharedStore.read(SharedStore.settingsFile, as: AppSettings.self) ?? AppSettings()
        s.readHostTrust()
        return s
    }

    mutating func readHostTrust() {
        guard fingerprint.isEmpty, primaryRelay.remembered == nil,
              let t = SharedStore.readRaw(SharedStore.hostTrustFile), t.str("server") == server, let fp = t.str("fp") else { return }
        learnTrust(server, fp: fp)
    }
}

/// 编译时写进 Info.plist 的默认服务器（AIRHAND_SERVER / AIRHAND_SERVER_FP）
enum BuildDefaults {
    static var server: String {
        let s = plist("AirhandServer")
        return Relay.reserved(s) ? "" : s
    }
    static var fingerprint: String { plist("AirhandServerFingerprint") }

    private static func plist(_ k: String) -> String {
        let v = (Bundle.main.object(forInfoDictionaryKey: k) as? String) ?? ""
        return v.hasPrefix("$(") ? "" : v.trimmingCharacters(in: .whitespaces)
    }
}

/// 本机的端到端加密身份（64 位十六进制的私钥）：做控制端、被控端用的是同一个，配对过的设备靠它认出本机
enum IdentityStore {
    struct File: Codable { var key: String }

    static func load() -> String? { SharedStore.read(SharedStore.identityFile, as: File.self)?.key }

    static func save(_ key: String) {
        guard key.count == 64, load() == nil else { return }
        SharedStore.write(SharedStore.identityFile, File(key: key))
    }

    /// 保证在连接中继或登录账号之前本机就已经有持久化 X25519 私钥，避免 Rust 侧与账号侧生成两把不同密钥。
    static func ensurePrivateKeyHex() -> String {
        if let existing = load(), existing.count == 64 { return existing }
        let priv = Curve25519.KeyAgreement.PrivateKey()
        let privHex = priv.rawRepresentation.map { String(format: "%02x", $0) }.joined()
        save(privHex)
        return load() ?? privHex
    }

    /// 返回本机控制端的 X25519 公钥（64 位小写十六进制），用于向同账号被控端注册免协助码信任。
    static func publicKeyHex() -> String? {
        let clean = ensurePrivateKeyHex().trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count == 64 else { return nil }
        var bytes = Data(capacity: 32)
        var idx = clean.startIndex
        for _ in 0..<32 {
            let next = clean.index(idx, offsetBy: 2)
            guard let byte = UInt8(clean[idx..<next], radix: 16) else { return nil }
            bytes.append(byte)
            idx = next
        }
        guard let priv = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: bytes) else { return nil }
        return priv.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
    }
}

/// 本机做被控端时的控制码（固定不变，直到用户更换）
struct SavedHostCode: Codable, Equatable {
    var code: Int
    var secret: String

    static func load() -> SavedHostCode? { SharedStore.read(SharedStore.hostCodeFile, as: SavedHostCode.self) }
    func save() { SharedStore.write(SharedStore.hostCodeFile, self) }
    static func clear() { SharedStore.remove(SharedStore.hostCodeFile) }
}

/// 广播扩展的实时状态（扩展每隔一会儿、有变化时写）
struct HostLive: Codable, Equatable {
    struct Viewer: Codable, Equatable, Identifiable {
        var id: String
        var key: String
        var name: String
        var ip: String
        var safety: String
        var justPaired: Bool

        static func parseList(_ e: JSON) -> [Viewer] {
            (e.arr("list") ?? []).compactMap { $0 as? JSON }.map {
                Viewer(id: $0.str("id") ?? "", key: $0.str("key") ?? "", name: $0.str("name") ?? "", ip: $0.str("ip") ?? "",
                       safety: $0.str("safety") ?? "", justPaired: $0.bool("justPaired"))
            }
        }
    }

    var running = false
    /// 写入的时间（秒）：扩展被系统停掉时来不及写，太旧的状态当作没在共享
    var updated: Double = 0
    /// connecting / connected / disconnected
    var server = "connecting"
    var serverProblem: String? = nil
    var code: Int? = nil
    var pairingCode: String? = nil
    var pairingLocked = false
    var pairedCount = 0
    var viewers: [Viewer] = []
    var watching = false
    var audioActive = false
    var audioFailure: String? = nil
    /// 这一次广播的编号（扩展开始时生成）
    var broadcast: String? = nil
    /// 这次广播经不经服务器。只在局域网共享时为 false；没有这一项的是旧版本写的，都经服务器
    var relay: Bool? = nil
    /// 局域网共享的状态，没打开时为 nil
    var lan: LANShare? = nil

    var isLive: Bool { running && Date().timeIntervalSince1970 - updated < 6 }
    var usesRelay: Bool { relay ?? true }
    var anyViewers: Bool { !viewers.isEmpty || lan?.viewers.isEmpty == false }

    static func load() -> HostLive? { SharedStore.read(SharedStore.hostLiveFile, as: HostLive.self) }
}

/// App 发给广播扩展的命令。排成队列（见 LANStore），连着发的几条不会互相盖掉
struct HostCommand: Codable, Equatable {
    /// kickAll / newCode / newPairingCode / forgetPaired / stop
    var op: String
    /// 局域网共享的命令带着它的代号：换过端口、关掉之后就作废。经服务器的没有
    var lan: UInt32? = nil

    /// 交给 Rust 的样子。`lan` 总是写明：不写的 kickAll 会把两边都断开
    var json: JSON {
        var o: JSON = ["op": op]
        if op != "newCode" { o["lan"] = lan != nil }
        return o
    }

    /// 发给经服务器的共享（或者停止整个广播）
    static func send(_ op: String) {
        try? LANStore.shared.enqueue(HostCommand(op: op))
        IPC.post(IPC.hostCommand)
    }
}

/// 配对状态（Rust 的 PairingState：`{code, locked, paired:[{key,name,since}]}`），原样存着
enum PairingFile {
    static func load() -> JSON? { SharedStore.readRaw(SharedStore.pairingFile) }
    static func save(_ state: Any) { SharedStore.writeRaw(SharedStore.pairingFile, state) }
    static var pairedCount: Int { (load()?.arr("paired") ?? []).count }

    /// 忘掉配对过的设备（没在共享时直接改文件）
    static func forgetPaired() {
        guard var s = load() else { return }
        s["paired"] = [Any]()
        save(s)
    }

    /// 换一个配对码：下次开始共享时由 Rust 生成
    static func reset() { SharedStore.remove(SharedStore.pairingFile) }
}

/// 进程之间的通知（Darwin notify）：只是“有变化了，去读文件”
enum IPC {
    static let hostLive = "app.airhand.ios.host.live"
    static let hostCommand = "app.airhand.ios.host.command"

    private final class Box { let f: () -> Void; init(_ f: @escaping () -> Void) { self.f = f } }
    private static var boxes: [String: Box] = [:]
    private static let lock = NSLock()

    static func post(_ name: String) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(name as CFString), nil, nil, true)
    }

    /// 观察一个通知（每个名字一个回调，在主线程上调用）
    static func observe(_ name: String, _ f: @escaping () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        let box = Box(f)
        if let old = boxes[name] {
            CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(old).toOpaque(),
                                               CFNotificationName(name as CFString), nil)
        }
        boxes[name] = box
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(box).toOpaque(), { _, observer, _, _, _ in
            guard let observer else { return }
            let box = Unmanaged<Box>.fromOpaque(observer).takeUnretainedValue()
            DispatchQueue.main.async { box.f() }
        }, name as CFString, nil, .deliverImmediately)
    }
}
