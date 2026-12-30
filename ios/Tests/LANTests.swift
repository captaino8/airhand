import CoreGraphics
import Foundation
import XCTest
@testable import Airhand

final class LANTests: XCTestCase {
    private let lan = LANEndpoint.server
    private let hostKey = String(repeating: "ab", count: 32)
    private let resume = String(repeating: "cd", count: 16)

    func testPrivateAddressesCanonicalizeBeforeAnyDeviceLookup() {
        let valid = [
            " 192.168.1.2:4434\n": "192.168.1.2:4434",
            "10.0.0.2:00001": "10.0.0.2:1",
            "172.16.0.1:65535": "172.16.0.1:65535",
            "172.31.255.254": "172.31.255.254:4434",
            "[FC00:0000:0000:0:0:0:0:1]:80": "[fc00::1]:80",
            "[FDFF:1234::1]": "[fdff:1234::1]:4434",
            "fd00::1": "[fd00::1]:4434",
            "fd00::1:1234": "[fd00::1:1234]:4434",
            "airhand://lan/[fd00::1]:4434": "[fd00::1]:4434",
        ]
        for (input, address) in valid {
            XCTAssertEqual(LANEndpoint.pasted(input)?.address, address, input)
            XCTAssertEqual(LANEndpoint(address)?.address, address)
        }
        for name in ["lan", " LAN "] {
            XCTAssertTrue(Relay.reserved(name))
            XCTAssertFalse(Relay.validAddress(name))
        }
        XCTAssertTrue(Relay.validAddress("lan:4434"))
    }

    func testInvalidDestinationsNeverFallThroughToDNSOrControlCodes() {
        let bad = [
            "", "123456", "localhost:4434", "phone.local:4434", "192.168.1.2.:4434", "10.1:2", "10.0.01.2:3",
            "10.0.0.256:2", "10.0.0.1:0", "10.0.0.1:", "10.0.0.1:+1", "10.0.0.1:-1", "10.0.0.1:６",
            "10.0.0.1:65536", "10.0.0.1:8:9", "10.0.0.1:80\0", "10.0.0.1#x", "10.0.0.1?pairing=654321",
            "0.0.0.0:1", "127.0.0.1:2", "8.8.8.8:4434", "100.64.0.1:4434", "169.254.1.1:4434",
            "172.15.255.255:1", "172.32.0.0:1", "192.169.1.1:2", "224.0.0.1:9", "255.255.255.255:9",
            "[::]:4434", "[::1]:4434", "[::ffff:192.168.0.1]:1", "[2001:db8::1]:1", "[fe80::1]:1",
            "[fc::1]:4434", "[fd1::1]:4434", "[0fc0::1]:4434", "fd1::1", "[fd00::1%en0]:1",
            "[fd00::1%0]:1", "[fd00::1\0]:1", "[fd00::1]:0", "[fd00::1]:65536", "[fd00::1]:+123",
            "https://10.0.0.1:80", "user@10.0.0.1:5", "[10.0.0.1]:80", "airhand://connect/123456",
        ]
        for text in bad { XCTAssertNil(LANEndpoint.pasted(text), text) }
    }

    @MainActor
    func testQRAndSystemLinksContainExactlyTheAddress() throws {
        for address in ["192.168.1.2:4434", "[fd00::1]:4434"] {
            let endpoint = try XCTUnwrap(LANEndpoint(address))
            let payload = "airhand://lan/" + address
            XCTAssertEqual(endpoint.qrPayload, payload)
            XCTAssertEqual(LANEndpoint.scanned(payload), endpoint)
            XCTAssertEqual(LANEndpoint.opened(try XCTUnwrap(URL(string: payload))), endpoint)
            let qr = try XCTUnwrap(LANQRCode.makeImage(endpoint))
            XCTAssertEqual(qr.width, qr.height)
            XCTAssertGreaterThan(qr.width, 20)
            for extra in ["?pairing=123456", "?key=x", "#fragment", "/", "\n", " ", "\0"] {
                XCTAssertNil(LANEndpoint.scanned(payload + extra))
            }
            XCTAssertNil(LANEndpoint.scanned(address))
        }
        let escaped = try XCTUnwrap(URL(string: "airhand://lan/%5Bfd00::1%5D:4434"))
        XCTAssertEqual(LANEndpoint.opened(escaped)?.address, "[fd00::1]:4434")
        for payload in ["airhand://lan/10.0.0.1", "airhand://lan/[FD00::1]:4434", "airhand://lan/10.0.0.1:04434",
                        "airhand://lan/8.8.8.8:4434", "airhand://lan/10.0.0.1:44?pairing=123456",
                        "airhand://lan/%5Bfd00::1%5D:4434", "airhand://lan/user@192.168.1.2:4434",
                        "airhand://lan/192.168.1.2%3A4434", "airhand://connect/123456", "airhand://lan/123456"] {
            XCTAssertNil(LANEndpoint.scanned(payload), payload)
        }
    }

    func testControlCodeFieldNeverTakesDigitsOutOfAnAddress() {
        for text in ["airhand://lan/10.0.0.1:44?pairing=123456", "192.168.1.2:4434", "http://10.123.456.7", "[fd00::1]:123456", "AIRHAND://LAN/123456"] {
            XCTAssertTrue(LANEndpoint.resembles(text), text)
        }
        for text in ["123 456", "482-913", "控制码：482 913，协助码：305127", "airhand://connect/123456?pairing=654321"] {
            XCTAssertFalse(LANEndpoint.resembles(text), text)
            XCTAssertNotNil(Code.find(text), text)
        }
    }

    func testLANSelectionIsIndependentOfRelayTrustAndListener() throws {
        var settings = AppSettings()
        settings.server = "home:4433"
        settings.fingerprint = ""
        settings.setRelay(original: nil, address: "lan:4434", fingerprint: hostKey)
        XCTAssertEqual(settings.controllerServer, "lan:4434")
        settings.selectController(lan)
        XCTAssertEqual(settings.controllerServer, lan)
        XCTAssertEqual(settings.selectedServer, "lan:4434")
        XCTAssertFalse(settings.lanEnabled)
        XCTAssertNil(settings.relay(lan))
        let saved = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(saved, settings)
        let config = try XCTUnwrap(saved.controllerConfig(lan, identity: hostKey, name: "Test", os: "iOS"))
        XCTAssertEqual(config.str("server"), "lan")
        XCTAssertEqual(config.str("fingerprint"), "")
        XCTAssertTrue(config["trust"] is NSNull)
        XCTAssertEqual(config.str("identity"), hostKey)
        XCTAssertEqual(saved.controllerConfig("lan:4434", identity: hostKey, name: "", os: "")?.str("fingerprint"), hostKey)
        XCTAssertNil(saved.controllerConfig("other:1", identity: hostKey, name: "", os: ""))
        settings.selectController("home:4433")
        XCTAssertEqual(settings.controllerServer, "home:4433")
        XCTAssertEqual(settings.selectedServer, "")
    }

    func testReservedNameIsDroppedFromSavedServers() throws {
        let data = Data(#"{"server":" LAN ","relays":[{"server":"lan","fingerprint":"","name":""}],"selectedServer":"lan"}"#.utf8)
        let settings = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertEqual(settings.server, "")
        XCTAssertTrue(settings.relays.isEmpty)
        XCTAssertEqual(settings.selectedServer, "")
        XCTAssertFalse(settings.useLAN)
    }

    func testLANDevicesAndPinsAreIsolatedAndNeverWatched() throws {
        let file = "devices-\(UUID().uuidString).json"
        defer { SharedStore.remove(file) }
        let store = DeviceStore(primary: "", file: file)
        let address = "192.168.1.2:4434"
        let server = "lan:4434"
        let relayKey = String(repeating: "12", count: 32)
        store.connected(server: server, code: "123456", name: "Relay", os: "macOS", resume: resume, hostKey: relayKey)
        store.connected(server: lan, code: address, name: "LAN", os: "iPadOS", resume: resume, hostKey: hostKey)
        store.connected(server: lan, code: "123456", name: "Invalid", os: "", resume: resume, hostKey: relayKey)
        store.connected(server: lan, code: "8.8.8.8:1", name: "Public", os: "", resume: resume, hostKey: relayKey)
        store.connected(server: lan, code: "192.168.1.2", name: "Not canonical", os: "", resume: "", hostKey: relayKey)
        let saved = DeviceStore(primary: "", file: file)
        XCTAssertEqual(saved.list.count, 2)
        let device = try XCTUnwrap(saved.get(deviceKey(lan, address)))
        XCTAssertEqual(device.hostKey, hostKey)
        XCTAssertEqual(device.resume, "")
        XCTAssertEqual(saved.devices(on: lan), [device])
        XCTAssertEqual(saved.get(deviceKey(server, "123456"))?.hostKey, relayKey)
        XCTAssertEqual(saved.get(deviceKey(server, "123456"))?.resume, resume)
        // 只有局域网设备的偏好不和账号同步
        XCTAssertTrue(LANEndpoint.ownsKey(device.id))
        XCTAssertFalse(LANEndpoint.ownsKey(deviceKey(server, "123456")))
        XCTAssertFalse(LANEndpoint.ownsKey("123456"))
        var watch = DeviceWatch(server: lan)
        XCTAssertNil(watch.setConnected(true))
        XCTAssertNil(watch.replace(saved.list + [SavedDevice(code: "123456", name: "", resume: resume, server: lan)]))
        XCTAssertNil(watch.setConnected(false))
    }

    func testLANHandshakeRetainsPinAndModeNotRelayCredentials() {
        let address = "[fd00::1]:4434"
        for key in ["terminal", "viewOnly", nil] {
            let command = Commands.connect(code: address, resume: resume, settings: Preset.hd.quality(.h265), hostKey: hostKey,
                                           pairing: "012345", audio: false, terminal: key == "terminal", viewOnly: key == "viewOnly",
                                           route: .relayOnly)
            XCTAssertEqual(command.str("code"), address)
            XCTAssertTrue(command["resume"] is NSNull)
            XCTAssertNil(command["route"])
            XCTAssertEqual(command.str("hostKey"), hostKey)
            XCTAssertEqual(command.str("pairing"), "012345")
            for flag in ["terminal", "viewOnly"] { XCTAssertEqual(command.bool(flag), flag == key) }
        }
        let relay = Commands.connect(code: "123456", resume: resume, settings: Preset.hd.quality(.h265), hostKey: hostKey,
                                     pairing: nil, audio: false, route: .relayOnly)
        XCTAssertNotNil(relay["resume"] as? [Int])
        XCTAssertEqual(relay.str("route"), "relayOnly")
    }

    func testRedialSlowsDownAndLANProblemsAreExplained() {
        XCTAssertEqual([1, 2, 3, 4, 50].map(LANEndpoint.redial), [1.5, 3, 6, 10, 10])
        for kind in ["hostUnresponsive", "pairingRequired", "hostKeyChanged"] {
            XCTAssertNotEqual(Messages.problem(Problem(kind: kind), lan: true), Messages.problem(Problem(kind: kind)))
            XCTAssertEqual(Messages.problem(Problem(kind: kind), lan: false), Messages.problem(Problem(kind: kind)))
        }
        let keys = { (t: [String: String]) in Set(t.keys.filter { $0.hasPrefix("lan_") || $0 == "share_changed" }) }
        XCTAssertEqual(keys(L.zhTable), keys(L.enTable))
        XCTAssertGreaterThan(keys(L.enTable).count, 40)
    }

    func testControllerBridgeStartsOfflineWithoutRelayOrWatch() throws {
        let config = try XCTUnwrap(AppSettings().controllerConfig(lan, identity: hostKey, name: "Test", os: "iOS"))
        let handle = try Native.ctlStart(Json.string(config))
        defer { Native.ctlStop(handle) }
        let text = try XCTUnwrap(Native.ctlPollEvent(handle, 100))
        let event = try XCTUnwrap(Json.parse(text))
        XCTAssertEqual(event.str("type"), "server")
        XCTAssertEqual(ServerState.parse(event.obj("state")), .connected)
        for address in ["192.168.1.2:4434", "[fd00::1]:4434"] {
            // 没有固定公钥也没有配对码时，核心应直接要求配对，不会向未验证的目标发出探测。
            let request = Commands.connect(code: address, resume: resume, settings: Preset.hd.quality(.h264), hostKey: nil,
                                           pairing: nil, audio: false, viewOnly: true)
            let error = try XCTUnwrap(Json.parse(Native.ctlCall(handle, Json.string(request)))?.obj("err"))
            XCTAssertEqual(Problem.parse(error).kind, "pairingRequired")
        }
        let code = Commands.connect(code: "123456", resume: nil, settings: Preset.hd.quality(.h264), hostKey: nil, pairing: nil, audio: false)
        XCTAssertEqual(Json.parse(Native.ctlCall(handle, Json.string(code)))?.obj("err")?.str("kind"), "failed")
        XCTAssertNil(Native.ctlPollEvent(handle, 0))
    }
}
