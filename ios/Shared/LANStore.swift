import CryptoKit
import Foundation

/// 局域网共享自己的配对状态（和 Rust 的 PairingState 一样）
struct LANPairing: Codable, Equatable {
    struct Paired: Codable, Equatable {
        var key: String
        var name: String
        var since: Int64
    }

    var code: String
    var locked: Bool
    var paired: [Paired]

    static func parse(_ o: JSON?) -> LANPairing? {
        guard let o, let d = try? JSONSerialization.data(withJSONObject: o),
              let p = try? JSONDecoder().decode(LANPairing.self, from: d),
              p.code.count == 6, p.code.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return p
    }

    var json: JSON {
        let list: [JSON] = paired.map { ["key": $0.key, "name": $0.name, "since": $0.since] }
        return ["code": code, "locked": locked, "paired": list]
    }

    /// 换一个码并恢复配对，配对过的不受影响
    mutating func rotate() {
        let old = code
        repeat { code = String(format: "%06d", Int.random(in: 0..<1_000_000)) } while code == old
        locked = false
    }
}

/// 局域网共享的实时状态（HostLive 的一部分，扩展写、App 读）
struct LANShare: Codable, Equatable {
    /// 设置里的 `lanRevision`。Rust 的事件带着它，对不上的是之前那次监听留下的
    var generation: UInt32
    var port: Int
    /// connecting / connected / disconnected
    var server = "connecting"
    var problem: String? = nil
    var addresses: [String]? = nil
    var pairingCode: String? = nil
    var pairingLocked = false
    var pairedCount = 0
    var viewers: [HostLive.Viewer] = []
    /// 忘掉设备、换协助码的命令已经执行，还没等到 Rust 的回报：这期间排在前面的旧事件不能把撤销掉的带回来
    var forgetting = false
    var revokedCode: String? = nil

    /// 配对状态之外的事件。返回有没有变化
    mutating func receive(_ e: JSON) -> Bool {
        switch e.str("type") {
        case "server":
            problem = nil
            switch ServerState.parse(e.obj("state")) {
            case .connected: server = "connected"
            case .connecting: server = "connecting"
            case .disconnected(let p):
                server = "disconnected"
                problem = Messages.problem(p)
                addresses = nil
            }
        case "lanAddresses":
            guard let list = e["addresses"] as? [String] else { return false }
            var seen = Set<String>()
            addresses = list.filter { text in
                guard let a = LANEndpoint(text), a.address == text, a.port == port else { return false }
                return seen.insert(text).inserted
            }
        case "controllers":
            viewers = HostLive.Viewer.parseList(e)
        default: return false
        }
        return true
    }

    /// 收到新的配对状态。过时的（命令的回报还没到）不收
    mutating func accept(_ p: LANPairing) -> Bool {
        if forgetting && !p.paired.isEmpty { return false }
        if let revokedCode, p.code == revokedCode { return false }
        forgetting = false
        revokedCode = nil
        pairingCode = p.code
        pairingLocked = p.locked
        pairedCount = p.paired.count
        return true
    }

    /// 记下刚执行的命令撤销了什么
    mutating func executed(_ op: String) {
        if op == "forgetPaired" {
            forgetting = true
            pairedCount = 0
        } else if op == "newPairingCode" {
            revokedCode = pairingCode ?? revokedCode
            pairingCode = nil
        }
    }
}

/// 局域网的身份、配对，以及 App 和广播扩展之间的命令和状态。都在 App Group 的共享目录里，
/// 两个进程都会改的在同一把锁里读、改、写（`SharedStore.locked`）。
///
/// * 设置只由 App 写，扩展只读；
/// * 身份和配对与经服务器的分开：更换服务器、控制码不影响这里，反过来也一样；从不上传到账号；
/// * 撤销（忘掉设备、换协助码）先写进文件再发命令：扩展来不及处理就停了，下次也不会带回来。
struct LANStore {
    static let shared = LANStore()

    private let settingsFile, identityFile, pairingFile, liveFile, commandFile: String

    /// `prefix`：测试用自己的一套文件
    init(prefix: String = "") {
        settingsFile = prefix + SharedStore.settingsFile
        identityFile = prefix + SharedStore.lanIdentityFile
        pairingFile = prefix + SharedStore.lanPairingFile
        liveFile = prefix + SharedStore.hostLiveFile
        commandFile = prefix + SharedStore.hostCommandFile
    }

    var files: [String] { [settingsFile, identityFile, pairingFile, liveFile, commandFile] }

    // ── 身份、配对 ──

    /// 本机在局域网直连里的身份（做控制端、被控端是同一个），没有时生成。
    /// 存着的读不出或坏了时出错，不悄悄换一个：配对过的设备会以为换了一台
    func identity() throws -> String {
        try SharedStore.locked {
            if let key = try SharedStore.existing(identityFile, as: IdentityStore.File.self)?.key {
                guard key.count == 64, key.allSatisfy({ $0.isASCII && $0.isHexDigit }), key.contains(where: { $0 != "0" }) else { throw CocoaError(.fileReadCorruptFile) }
                return key
            }
            let key = hexString(Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
            try SharedStore.put(identityFile, IdentityStore.File(key: key))
            return key
        }
    }

    func pairing() -> LANPairing? { SharedStore.read(pairingFile, as: LANPairing.self) }

    // ── App ──

    /// 确认框打开时看到的状态。点确定时变了就不执行：不能把“下次直播”变成“现在就开始”
    struct Snapshot: Equatable {
        var enabled: Bool
        var port: Int
        var revision: UInt32
        /// 正在进行的广播
        var broadcast: String?
        var relay: Bool
    }

    func snapshot(_ s: AppSettings) -> Snapshot { Self.snapshot(s, live: SharedStore.read(liveFile, as: HostLive.self)) }

    static func snapshot(_ s: AppSettings, live: HostLive?) -> Snapshot {
        let live = live?.isLive == true ? live : nil
        return Snapshot(enabled: s.lanEnabled, port: s.lanPort, revision: s.lanRevision,
                        broadcast: live.map { $0.broadcast ?? "" }, relay: live?.usesRelay ?? false)
    }

    /// 打开、关掉局域网共享或换端口，写进设置。返回新的设置；和 `seen` 对不上、没有变化时为 nil
    func setSharing(_ settings: AppSettings, seen: Snapshot, enabled: Bool, port: Int) throws -> AppSettings? {
        try SharedStore.locked {
            var next = settings
            guard snapshot(settings) == seen, next.setLANSharing(enabled, port: port) else { return nil }
            if seen.broadcast == nil { retire() }
            try SharedStore.put(settingsFile, next)
            return next
        }
    }

    /// 撤销局域网的配对（`forgetPaired`）或协助码（`newPairingCode`）。扩展在运行的话还要它照做，返回 true
    func revoke(_ op: String, generation: UInt32) throws -> Bool {
        try SharedStore.locked {
            var saved: LANPairing?
            do {
                saved = try SharedStore.existing(pairingFile, as: LANPairing.self)
            } catch is DecodingError {
                // 内容坏了：删掉就是全部忘掉，下次由 Rust 生成新的
                SharedStore.remove(pairingFile)
            }
            if var p = saved {
                if op == "forgetPaired" { p.paired = [] } else { p.rotate() }
                try SharedStore.put(pairingFile, p)
            }
            guard snapshot(AppSettings()).broadcast != nil else { retire(); return false }
            try append(HostCommand(op: op, lan: generation))
            return true
        }
    }

    func enqueue(_ c: HostCommand) throws { try SharedStore.locked { try append(c) } }

    /// 太久没有动静的广播可能只是被挂起了。改了局域网的设置、撤销了配对之后不让它接着用旧的：醒来时它看到编号不对就停下
    private func retire() {
        if let live = SharedStore.read(liveFile, as: HostLive.self), live.running, !live.isLive {
            SharedStore.write(liveFile, HostLive())
        }
    }

    private func append(_ c: HostCommand) throws {
        try SharedStore.put(commandFile, commands() + [c])
    }

    private func commands() -> [HostCommand] { SharedStore.read(commandFile, as: [HostCommand].self) ?? [] }

    // ── 广播扩展 ──

    /// 开始一次广播：不继承上一次留下的命令。`read` 在同一把锁里读设置，返回 nil 就不开始
    func begin(_ read: () -> HostLive?) throws -> Bool {
        try SharedStore.locked {
            guard let live = read() else { return false }
            SharedStore.remove(commandFile)
            try SharedStore.put(liveFile, live)
            return true
        }
    }

    private func owns(_ broadcast: String?) -> Bool {
        guard let now = SharedStore.read(liveFile, as: HostLive.self) else { return true }
        return now.broadcast == broadcast
    }

    /// 写实时状态。App 已经作废了这次广播时返回 false
    func publish(_ live: HostLive) -> Bool {
        (try? SharedStore.locked {
            guard owns(live.broadcast) else { return false }
            SharedStore.write(liveFile, live)
            return true
        }) ?? true
    }

    /// 取走排队的命令，连同这时的设置和配对。要在同一把锁里读：不然刚撤销的配对可能跟着新端口又交给 Rust。
    /// 读不出时出错；设置文件还没有时 `settings` 为 nil。`current`：App 没有作废这次广播。作废了的什么都不取
    func take(_ broadcast: String?) throws -> (current: Bool, commands: [HostCommand], settings: AppSettings?, pairing: LANPairing?) {
        try SharedStore.locked {
            guard owns(broadcast) else { return (false, [], nil, nil) }
            let settings = try SharedStore.existing(settingsFile, as: AppSettings.self)
            let list = commands()
            if !list.isEmpty { SharedStore.remove(commandFile) }
            return (true, list, settings, pairing())
        }
    }

    /// 交给 Rust 的局域网配置。身份读不出时给一个空的：Rust 不监听，把原因作为它的状态报回来，不影响经服务器的共享
    func config(port: Int, generation: UInt32, pairing: LANPairing?) -> JSON {
        var key = ""
        do { key = try identity() } catch { Log.error("LAN identity unavailable: \(error)") }
        return ["port": port, "generation": generation, "identity": key, "pairing": pairing?.json ?? NSNull()]
    }

    /// Rust 发来的局域网事件。返回有没有变化；不是这一次监听的、过时的都丢掉
    func receive(_ e: JSON, _ row: inout LANShare, broadcast: String?) -> Bool {
        guard e.int("lan") == Int(row.generation) else { return false }
        guard e.str("type") == "pairing" else { return row.receive(e) }
        guard let p = LANPairing.parse(e.obj("state")) else { return false }
        var next = row
        let saved = try? SharedStore.locked { () -> Bool in
            guard owns(broadcast) else { return false }
            // 还有没处理的撤销命令：这份是撤销之前的，不能写回去
            if commands().contains(where: { $0.lan != nil && $0.op != "kickAll" }) { return false }
            guard next.accept(p) else { return false }
            try SharedStore.put(pairingFile, p)
            return true
        }
        guard saved == true else { return false }
        row = next
        return true
    }
}
