import Foundation
import XCTest
@testable import Airhand

final class LANHostTests: XCTestCase {
    private let a = String(repeating: "ab", count: 32)
    private let b = String(repeating: "cd", count: 32)
    private var store: LANStore!

    override func setUp() { store = LANStore(prefix: "lan-test-\(UUID().uuidString)-") }
    override func tearDown() { store.files.forEach(SharedStore.remove) }

    private func file(_ name: String) -> String { store.files.first { $0.hasSuffix(name) }! }

    /// 开始一次广播
    private func begin(_ id: String, relay: Bool = true) throws -> HostLive {
        let live = HostLive(running: true, updated: Date().timeIntervalSince1970, broadcast: id, relay: relay)
        XCTAssertTrue(try store.begin { live })
        return live
    }

    private func pairing(_ code: String, _ keys: [String] = [], locked: Bool = false) -> LANPairing {
        LANPairing(code: code, locked: locked, paired: keys.map { .init(key: $0, name: "Desk", since: 1) })
    }

    private func event(_ p: LANPairing, _ generation: Int) -> JSON { ["type": "pairing", "lan": generation, "state": p.json] }

    func testHostIsDisabledByDefaultAndInvalidValuesFailClosed() throws {
        for data in ["{}", #"{"lanEnabled":true}"#, #"{"lanEnabled":true,"lanPort":0}"#, #"{"lanEnabled":true,"lanPort":65536}"#,
                     #"{"lanEnabled":true,"lanPort":"4434"}"#, #"{"lanEnabled":"yes","lanPort":4434}"#] {
            let s = try JSONDecoder().decode(AppSettings.self, from: Data(data.utf8))
            XCTAssertFalse(s.lanEnabled, data)
            XCTAssertEqual(s.lanPort, 4434)
        }
        var s = AppSettings()
        XCTAssertFalse(s.setLANSharing(true, port: 0))
        XCTAssertFalse(s.setLANSharing(true, port: 65536))
        XCTAssertFalse(s.setLANSharing(false, port: 4434))
        XCTAssertEqual(s, AppSettings())
        XCTAssertTrue(s.setLANSharing(true, port: 54321))
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s)), s)
        // 关掉又马上打开也算换了一次
        let before = s.lanRevision
        XCTAssertTrue(s.setLANSharing(false, port: 54321))
        XCTAssertTrue(s.setLANSharing(true, port: 54321))
        XCTAssertNotEqual(s.lanRevision, before)
    }

    func testOldStatusFilesStillMeanSharingThroughTheServer() throws {
        let old = Data("""
            {"running":true,"updated":1,"server":"connected","pairingLocked":false,"pairedCount":0,"viewers":[],"watching":false,"audioActive":false}
            """.utf8)
        let live = try JSONDecoder().decode(HostLive.self, from: old)
        XCTAssertTrue(live.usesRelay)
        XCTAssertNil(live.lan)
        XCTAssertFalse(live.anyViewers)
    }

    func testAddressEventsOnlyApplyToTheActiveListenerAndPort() throws {
        let live = try begin("one")
        var row = LANShare(generation: 3, port: 4434)
        let good = ["192.168.1.2:4434", "[fd00::1]:4434"]
        let bad = ["192.168.1.2:1", "[fc::1]:4434", "8.8.8.8:4434", "host.local:4434", "10.0.1.1:4434?key=secret"]
        func send(_ generation: Any) -> Bool {
            store.receive(["type": "lanAddresses", "lan": generation, "addresses": good + bad + good], &row, broadcast: live.broadcast)
        }
        for stale in [2, 4, NSNull(), "3"] as [Any] { XCTAssertFalse(send(stale)) }
        XCTAssertNil(row.addresses)
        XCTAssertTrue(send(3))
        XCTAssertEqual(row.addresses, good)
        XCTAssertTrue(store.receive(["type": "server", "lan": 3, "state": ["state": "connected"] as JSON], &row, broadcast: live.broadcast))
        XCTAssertEqual(row.server, "connected")
        XCTAssertTrue(store.receive(["type": "server", "lan": 3, "state": ["state": "disconnected"] as JSON], &row, broadcast: live.broadcast))
        XCTAssertNil(row.addresses)
        XCTAssertNotNil(row.problem)
        XCTAssertFalse(store.receive(["type": "registered", "lan": 3, "code": 123456], &row, broadcast: live.broadcast))
    }

    func testIdentityIsCreatedOnceAndNeverSilentlyReplaced() throws {
        let key = try store.identity()
        XCTAssertEqual(key.count, 64)
        XCTAssertEqual(try store.identity(), key)
        XCTAssertNotEqual(key, IdentityStore.load())
        XCTAssertEqual(store.config(port: 5555, generation: 2, pairing: nil).str("identity"), key)
        SharedStore.write(file("lan-identity.json"), IdentityStore.File(key: "broken"))
        XCTAssertThrowsError(try store.identity())
        XCTAssertEqual(store.config(port: 5555, generation: 2, pairing: nil).str("identity"), "")
        XCTAssertEqual(SharedStore.read(file("lan-identity.json"), as: IdentityStore.File.self)?.key, "broken")
    }

    func testCommandsAreQueuedAndDoNotOutliveTheBroadcast() throws {
        let live = try begin("one")
        try store.enqueue(HostCommand(op: "kickAll"))
        try store.enqueue(HostCommand(op: "kickAll", lan: 0))
        try store.enqueue(HostCommand(op: "newPairingCode"))
        let taken = try store.take(live.broadcast)
        XCTAssertTrue(taken.current)
        XCTAssertEqual(taken.commands.count, 3)
        // 两个入口的命令分得清：不写 lan 的 kickAll 会把两边都断开
        XCTAssertEqual(taken.commands.map { $0.json["lan"] as? Bool }, [false, true, false])
        XCTAssertNil(HostCommand(op: "newCode").json["lan"])
        XCTAssertEqual(try store.take(live.broadcast).commands, [])
        try store.enqueue(HostCommand(op: "stop"))
        let next = try begin("two")
        XCTAssertEqual(try store.take(next.broadcast).commands, [])
        XCTAssertEqual(try store.take(live.broadcast).current, false)
        XCTAssertFalse(store.publish(live))
    }

    func testConsentIsCheckedAgainstTheBroadcastTheUserSaw() throws {
        var s = AppSettings()
        let idle = store.snapshot(s)
        XCTAssertNil(idle.broadcast)
        // 确认“下次直播”时广播已经开始了：不能立即共享
        _ = try begin("one", relay: false)
        XCTAssertNil(try store.setSharing(s, seen: idle, enabled: true, port: 4434))
        let seen = store.snapshot(s)
        XCTAssertEqual(seen.broadcast, "one")
        XCTAssertFalse(seen.relay)
        s = try XCTUnwrap(try store.setSharing(s, seen: seen, enabled: true, port: 5555))
        XCTAssertEqual(try store.take("one").settings, s)
        XCTAssertNil(try store.setSharing(s, seen: seen, enabled: false, port: 5555))
    }

    func testOfflineConsentRetiresASuspendedBroadcast() throws {
        var live = try begin("one")
        live.updated -= 10
        XCTAssertTrue(store.publish(live))
        let s = AppSettings()
        XCTAssertNotNil(try store.setSharing(s, seen: store.snapshot(s), enabled: true, port: 4434))
        XCTAssertEqual(try store.take("one").current, false)
        XCTAssertFalse(store.publish(live))
        var row = LANShare(generation: 0, port: 4434)
        XCTAssertFalse(store.receive(event(pairing("123456", [a]), 0), &row, broadcast: "one"))
        XCTAssertNil(store.pairing())
    }

    func testForgottenDevicesDoNotComeBack() throws {
        let live = try begin("one")
        var row = LANShare(generation: 1, port: 4434)
        let known = pairing("012345", [a], locked: true)
        XCTAssertTrue(store.receive(event(known, 1), &row, broadcast: live.broadcast))
        XCTAssertEqual(row.pairedCount, 1)
        XCTAssertTrue(row.pairingLocked)
        XCTAssertEqual(store.pairing(), known)
        XCTAssertTrue(try store.revoke("forgetPaired", generation: 1))
        // 命令还没执行，排在前面的旧事件不能写回去
        XCTAssertFalse(store.receive(event(known, 1), &row, broadcast: live.broadcast))
        XCTAssertEqual(try store.take(live.broadcast).commands, [HostCommand(op: "forgetPaired", lan: 1)])
        row.executed("forgetPaired")
        XCTAssertFalse(store.receive(event(known, 1), &row, broadcast: live.broadcast))
        XCTAssertEqual(store.pairing(), pairing("012345", locked: true))
        XCTAssertTrue(store.receive(event(pairing("012345", locked: true), 1), &row, broadcast: live.broadcast))
        // 之后新配对的照常记住
        XCTAssertTrue(store.receive(event(pairing("012345", [b]), 1), &row, broadcast: live.broadcast))
        XCTAssertEqual(store.pairing()?.paired.map(\.key), [b])
    }

    func testRotationSurvivesPortChangeAndStopWithoutForgettingDevices() throws {
        let live = try begin("one")
        var row = LANShare(generation: 1, port: 4434)
        let old = pairing("123456", [a], locked: true)
        XCTAssertTrue(store.receive(event(old, 1), &row, broadcast: live.broadcast))
        XCTAssertTrue(try store.revoke("newPairingCode", generation: 1))
        let taken = try store.take(live.broadcast)
        // 扩展这时才换端口的话，交给 Rust 的已经是新的码
        let replacement = try XCTUnwrap(taken.pairing)
        XCTAssertNotEqual(replacement.code, old.code)
        XCTAssertEqual(replacement.code.count, 6)
        XCTAssertFalse(replacement.locked)
        XCTAssertEqual(replacement.paired, old.paired)
        row.executed("newPairingCode")
        XCTAssertNil(row.pairingCode)
        XCTAssertFalse(store.receive(event(old, 1), &row, broadcast: live.broadcast))
        XCTAssertEqual(store.pairing(), replacement)
        let fresh = pairing("654321", [a])
        XCTAssertTrue(store.receive(event(fresh, 1), &row, broadcast: live.broadcast))
        XCTAssertEqual(row.pairingCode, fresh.code)
        XCTAssertEqual(store.pairing(), fresh)
        // 没在直播时直接改文件，不留下命令
        SharedStore.remove(file("host-live.json"))
        XCTAssertFalse(try store.revoke("forgetPaired", generation: 1))
        XCTAssertEqual(store.pairing()?.paired, [])
        XCTAssertEqual(try store.take(nil).commands, [])
    }

    /// 忘掉设备之后马上换端口：命令对不上新的代号、不再执行，交给新监听的和留在文件里的都是撤销之后的
    func testRevocationThenPortChangeNeverRestoresGrants() throws {
        let live = try begin("one")
        var s = try XCTUnwrap(try store.setSharing(AppSettings(), seen: store.snapshot(AppSettings()), enabled: true, port: 4434))
        let first = Int(s.lanRevision)
        var row = LANShare(generation: s.lanRevision, port: 4434)
        let known = pairing("123456", [a])
        XCTAssertTrue(store.receive(event(known, first), &row, broadcast: live.broadcast))
        for op in ["forgetPaired", "newPairingCode"] { XCTAssertTrue(try store.revoke(op, generation: s.lanRevision)) }
        s = try XCTUnwrap(try store.setSharing(s, seen: store.snapshot(s), enabled: true, port: 5555))
        XCTAssertFalse(store.receive(event(known, first), &row, broadcast: live.broadcast))
        let next = try store.take(live.broadcast)
        XCTAssertEqual(next.settings?.lanRevision, s.lanRevision)
        XCTAssertTrue(next.commands.allSatisfy { $0.lan != s.lanRevision })
        XCTAssertEqual(next.pairing?.paired, [])
        XCTAssertNotEqual(next.pairing?.code, known.code)
        row = LANShare(generation: s.lanRevision, port: 5555)
        XCTAssertFalse(store.receive(event(known, first), &row, broadcast: live.broadcast))
        XCTAssertEqual(store.pairing(), next.pairing)
        // 命令先执行了、回报还没到时才换端口：也一样
        row = LANShare(generation: UInt32(first), port: 4434, pairingCode: known.code)
        for op in ["forgetPaired", "newPairingCode"] { row.executed(op) }
        XCTAssertFalse(store.receive(event(known, first), &row, broadcast: live.broadcast))
        XCTAssertEqual(store.pairing(), next.pairing)
    }

    func testUnreadableFilesAreNotTreatedAsPermission() throws {
        _ = try begin("one")
        SharedStore.write(file("settings.json"), "damaged")
        XCTAssertThrowsError(try store.take("one"))
        SharedStore.write(file("lan-pairing.json"), "damaged")
        XCTAssertTrue(try store.revoke("forgetPaired", generation: 1))
        XCTAssertNil(try SharedStore.existing(file("lan-pairing.json"), as: LANPairing.self))
        SharedStore.write(file("lan-identity.json"), IdentityStore.File(key: String(repeating: "0", count: 64)))
        XCTAssertThrowsError(try store.identity())
    }

    /// 只检查和 Rust 的约定。身份故意是坏的：核心不监听，不在测试机的网络上打开端口
    func testLANOnlyBridgeReportsItsGenerationWithoutListening() throws {
        SharedStore.write(file("lan-identity.json"), IdentityStore.File(key: "broken"))
        let config: JSON = [
            "server": "", "fingerprint": "", "trust": NSNull(), "name": "Test", "os": "iOS", "identity": a, "version": "test",
            "displays": [JSON](), "codecs": ["h264"], "input": false, "platform": "ios", "pairing": NSNull(), "reclaim": NSNull(),
            "lan": store.config(port: 4434, generation: 7, pairing: pairing("123456")),
        ]
        let handle = try Native.hostStart(Json.string(config))
        defer { Native.hostStop(handle) }
        let live = try begin("one", relay: false)
        func next(_ generation: UInt32) throws {
            let e = try XCTUnwrap(Native.hostPollEvent(handle, 1000).flatMap { Json.parse($0) })
            var row = LANShare(generation: generation, port: 4434)
            XCTAssertTrue(store.receive(e, &row, broadcast: live.broadcast))
            XCTAssertEqual(row.server, "disconnected")
        }
        try next(7)
        let update: JSON = ["op": "lan", "config": store.config(port: 5555, generation: 8, pairing: nil)]
        XCTAssertNil(Native.hostCall(handle, Json.string(update)))
        try next(8)
        XCTAssertNil(Native.hostCall(handle, Json.string(["op": "lan", "config": NSNull()])))
        for op in ["kickAll", "newPairingCode", "forgetPaired"] {
            XCTAssertNil(Native.hostCall(handle, Json.string(HostCommand(op: op, lan: 8).json)))
            XCTAssertNil(Native.hostCall(handle, Json.string(HostCommand(op: op).json)))
        }
        XCTAssertNil(Native.hostPollEvent(handle, 0))
    }
}
