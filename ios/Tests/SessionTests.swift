import AVFoundation
import UIKit
import XCTest
@testable import Airhand

final class SessionTests: XCTestCase {
    func testAutoResolutionSurvivesSavingAndOldLimitsStayFixed() throws {
        for short in [0, 1080] {
            let old = Data(#"{"fps":60,"kbps":8000,"maxShort":\#(short),"adaptive":true,"codec":1}"#.utf8)
            let q = try JSONDecoder().decode(Quality.self, from: old)
            XCTAssertEqual(q.maxShort, short)
            XCTAssertFalse(q.autoResolution)
        }
        let auto = Preset.hd.quality(.h265)
        XCTAssertTrue(auto.autoResolution)
        XCTAssertEqual(try JSONDecoder().decode(Quality.self, from: JSONEncoder().encode(auto)), auto)
        XCTAssertNil(auto.json["autoResolution"])
        XCTAssertFalse(Preset.native.quality(.h265).autoResolution)
        XCTAssertFalse(Preset.hd.quality(.h265, preserveNativeResolution: true).autoResolution)
        XCTAssertEqual(auto.fixed(0).automatic(hostResolution: false), auto)
        XCTAssertEqual(auto.automatic(hostResolution: true).maxShort, 0)
    }

    func testViewportUsesPhysicalPixelsWithoutChangingNativeOrFixedLimits() {
        let phone = VideoFit.Viewport(size: CGSize(width: 2400, height: 1080), zoom: 1)
        XCTAssertEqual(phone.limit(3840, 2160, cap: 0, auto: true), 1080)
        XCTAssertEqual(phone.limit(3840, 2160, cap: 720, auto: true), 720)
        XCTAssertEqual(phone.limit(2160, 3840, cap: 1440, auto: true), 607)
        XCTAssertEqual(phone.limit(3840, 2160, cap: 0, auto: false), 0)
        XCTAssertEqual(phone.limit(3840, 2160, cap: 1440, auto: false), 1440)
        let zoom = VideoFit.Viewport(size: phone.size, zoom: 1.2)
        XCTAssertEqual(zoom.limit(3840, 2160, cap: 0, auto: true), 1440)
        XCTAssertEqual(zoom.limit(3840, 2160, cap: 0, auto: false), 0)
        let tablet = VideoFit.Viewport(size: CGSize(width: 2266, height: 1488), zoom: 1)
        XCTAssertEqual(tablet.limit(3840, 2160, cap: 0, auto: true), 1274)
    }

    func testCodeModeDoesNotChangeSavedDeviceAction() throws {
        let computer = SavedDevice(code: "123456", name: "Desk", hostOs: "Windows 11")
        let tablet = SavedDevice(code: "345678", name: "Tablet", hostOs: "iPadOS 18")
        var settings = AppSettings()
        for mode in ConnectMode.allCases {
            settings.codeMode = mode
            settings = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
            XCTAssertEqual(settings.codeMode, mode)
            XCTAssertEqual(settings.preferViewOnly, mode == .viewOnly)
            XCTAssertEqual(settings.preferTerminal, mode == .terminal)
            XCTAssertEqual(settings.preferExtension, mode == .extend)
            XCTAssertEqual(computer.defaultMode, .control)
            XCTAssertEqual(tablet.defaultMode, .viewOnly)
            XCTAssertNotNil(L.zhTable[mode.rawValue], mode.rawValue)
            XCTAssertNotNil(L.enTable[mode.rawValue], mode.rawValue)
        }
    }

    func testSafetyCodeHelpIsLocalized() {
        XCTAssertTrue(L.t("session_safety", "012-345").contains("012-345"))
        for key in ["safety_title", "safety_intro", "safety_peer", "safety_read_peer", "safety_encrypted",
                    "safety_relay", "safety_check", "safety_match", "safety_mismatch", "menu_return"] {
            XCTAssertFalse(L.zhTable[key]?.isEmpty ?? true, key)
            XCTAssertFalse(L.enTable[key]?.isEmpty ?? true, key)
        }
    }

    func testPlaybackGraphNeverOpensInput() throws {
        let player = try AudioPlayer(sync: AvSync(), token: 1) { _, _ in }
        let first = try AudioIO.shared.makeEngine(player: player, mic: nil)
        let reconnect = try AudioIO.shared.makeEngine(player: player, mic: nil)
        XCTAssertFalse(first === reconnect)
        for graph in [first, reconnect] {
            XCTAssertTrue(graph.attachedNodes.contains { $0 is AVAudioSourceNode })
            // 不能为了检查而读 graph.inputNode，读取本身就会打开输入。
            XCTAssertFalse(graph.attachedNodes.contains { $0 is AVAudioInputNode })
        }
    }

    @MainActor
    func testHomeOrientationDoesNotKeepForcedLandscape() {
        for position in [UIDeviceOrientation.portrait, .portraitUpsideDown, .faceUp, .faceDown, .unknown] {
            XCTAssertEqual(SessionPresenter.homeOrientation(for: position), .portrait)
        }
        XCTAssertEqual(SessionPresenter.homeOrientation(for: .landscapeLeft), .landscapeRight)
        XCTAssertEqual(SessionPresenter.homeOrientation(for: .landscapeRight), .landscapeLeft)
    }

    func testPhoneOrientationPreference() throws {
        var settings = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(settings.followPhoneOrientation)
        settings.followPhoneOrientation = false
        let saved = try JSONEncoder().encode(settings)
        XCTAssertFalse(try JSONDecoder().decode(AppSettings.self, from: saved).followPhoneOrientation)
    }

    /// 横屏黑边布局：16:9 / 16:10 远端画面在灵动岛机型上双翼必须 100% 落在黑边里，不遮挡画面、不缩小画面且避开灵动岛。
    func testLandscapeWingsSitInsideBlackBarsWithoutCoveringVideo() {
        let iphone16Pro = CGRect(x: 0, y: 0, width: 852, height: 393)
        let dynamicIslandSafe = UIEdgeInsets(top: 0, left: 59, bottom: 21, right: 59)

        // 16:9 电脑画面 + 灵动岛在左（.landscapeRight）
        let r16x9 = LandscapeBlackBarLayout.compute(
            bounds: iphone16Pro,
            videoSize: CGSize(width: 1920, height: 1080),
            safeArea: dynamicIslandSafe,
            orientation: .landscapeRight,
            wingsActive: true,
            wingsCollapsed: false,
            showLeftWing: true,
            leftWingWidth: 40,
            rightWingWidth: 40,
            zoomed: false
        )
        // 画面未被缩小
        XCTAssertEqual(r16x9.videoRect.height, 393, accuracy: 0.5)
        XCTAssertEqual(r16x9.videoRect.width, 393 * 16 / 9, accuracy: 0.5)
        // 左翼避开灵动岛 (>= 52) 且完全在画面左侧黑边内 (maxX < video.minX)
        XCTAssertGreaterThanOrEqual(r16x9.leftWingX, 52)
        XCTAssertLessThan(r16x9.leftWingX + 40, r16x9.videoRect.minX)
        // 右翼完全在画面右侧黑边内 (minX > video.maxX) 且不超屏幕
        XCTAssertGreaterThan(r16x9.rightWingX, r16x9.videoRect.maxX)
        XCTAssertLessThanOrEqual(r16x9.rightWingX + 40, iphone16Pro.maxX - 6)

        // 16:9 电脑画面 + 灵动岛在右（.landscapeLeft）
        let l16x9 = LandscapeBlackBarLayout.compute(
            bounds: iphone16Pro,
            videoSize: CGSize(width: 1920, height: 1080),
            safeArea: dynamicIslandSafe,
            orientation: .landscapeLeft,
            wingsActive: true,
            wingsCollapsed: false,
            showLeftWing: true,
            leftWingWidth: 40,
            rightWingWidth: 40,
            zoomed: false
        )
        XCTAssertGreaterThanOrEqual(l16x9.leftWingX, 6)
        XCTAssertLessThan(l16x9.leftWingX + 40, l16x9.videoRect.minX)
        XCTAssertGreaterThan(l16x9.rightWingX, l16x9.videoRect.maxX)
        XCTAssertLessThanOrEqual(l16x9.rightWingX + 40, iphone16Pro.maxX - 52)

        // 16:10 MacBook 画面：双翼都完全落在宽裕黑边中
        let mac16x10 = LandscapeBlackBarLayout.compute(
            bounds: iphone16Pro,
            videoSize: CGSize(width: 2880, height: 1800),
            safeArea: dynamicIslandSafe,
            orientation: .landscapeRight,
            wingsActive: true,
            wingsCollapsed: false,
            showLeftWing: true,
            leftWingWidth: 40,
            rightWingWidth: 40,
            zoomed: false
        )
        XCTAssertGreaterThanOrEqual(mac16x10.leftWingX, 52)
        XCTAssertLessThan(mac16x10.leftWingX + 40, mac16x10.videoRect.minX)
        XCTAssertGreaterThan(mac16x10.rightWingX, mac16x10.videoRect.maxX)

        // 21:9 超宽带鱼屏：黑边原本不足时，画面自动微缩适配两翼净空区，左右翼依然 100% 落在黑边里（0 像素重叠）
        let ultraWide = LandscapeBlackBarLayout.compute(
            bounds: CGRect(x: 0, y: 0, width: 932, height: 430),
            videoSize: CGSize(width: 3440, height: 1440),
            safeArea: dynamicIslandSafe,
            orientation: .landscapeRight,
            wingsActive: true,
            wingsCollapsed: false,
            showLeftWing: true,
            leftWingWidth: 40,
            rightWingWidth: 40,
            zoomed: false
        )
        XCTAssertGreaterThanOrEqual(ultraWide.leftWingX, 52)
        XCTAssertLessThan(ultraWide.leftWingX + 40, ultraWide.videoRect.minX)
        XCTAssertGreaterThan(ultraWide.rightWingX, ultraWide.videoRect.maxX)
        XCTAssertLessThanOrEqual(ultraWide.rightWingX + 40, 932 - 6)

        // 缩放时两侧操作栏坐标与基准框必须完全稳定，不能发生跳动
        let zoomed16x9 = LandscapeBlackBarLayout.compute(
            bounds: iphone16Pro,
            videoSize: CGSize(width: 1920, height: 1080),
            safeArea: dynamicIslandSafe,
            orientation: .landscapeRight,
            wingsActive: true,
            wingsCollapsed: false,
            showLeftWing: true,
            leftWingWidth: 40,
            rightWingWidth: 40,
            zoomed: true
        )
        XCTAssertEqual(zoomed16x9.leftWingX, r16x9.leftWingX, accuracy: 0.01)
        XCTAssertEqual(zoomed16x9.rightWingX, r16x9.rightWingX, accuracy: 0.01)
        XCTAssertEqual(zoomed16x9.videoRect, r16x9.videoRect)

        // 收起双翼后画面重新居中
        let collapsed = LandscapeBlackBarLayout.compute(
            bounds: iphone16Pro,
            videoSize: CGSize(width: 1920, height: 1080),
            safeArea: dynamicIslandSafe,
            orientation: .landscapeRight,
            wingsActive: true,
            wingsCollapsed: true,
            showLeftWing: true,
            leftWingWidth: 34,
            rightWingWidth: 34,
            zoomed: false
        )
        XCTAssertEqual(collapsed.videoRect.midX, iphone16Pro.midX, accuracy: 0.5)
    }

    @MainActor
    func testZoomBadgeUpdatesInPlaceWithoutDuplicates() {
        let badge = ZoomBadgeView()
        XCTAssertTrue(badge.isHidden)
        for i in 1...60 {
            badge.update(scale: 1.0 + CGFloat(i) * 0.02)
        }
        XCTAssertFalse(badge.isHidden)
        XCTAssertEqual(badge.displayedScaleText, "2.2×")
        let s = badge.sizeThatFits(CGSize(width: 240, height: 40))
        XCTAssertGreaterThanOrEqual(s.width, 124)
        XCTAssertGreaterThanOrEqual(s.height, 32)
        badge.update(scale: 1.0)
        XCTAssertTrue(badge.isHidden)
    }

    @MainActor
    func testPrecisionLoupeStaysInsideBoundsAndPersistsSettings() throws {
        var settings = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertFalse(settings.autoPiP)
        XCTAssertTrue(settings.precisionLoupe)
        settings.autoPiP = true
        settings.precisionLoupe = false
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertTrue(decoded.autoPiP)
        XCTAssertFalse(decoded.precisionLoupe)

        let loupe = PrecisionLoupeView()
        let bounds = CGRect(x: 0, y: 0, width: 852, height: 393)
        let content = CGRect(x: 100, y: 0, width: 698, height: 393)
        // 手指贴近顶部边缘时，放大镜应自动翻到下方并保持在屏幕内
        loupe.update(at: CGPoint(x: 120, y: 20), contentRect: content, in: bounds)
        XCTAssertFalse(loupe.isHidden)
        XCTAssertGreaterThan(loupe.center.y, 20)
        XCTAssertGreaterThanOrEqual(loupe.frame.minY, bounds.minY)
        XCTAssertLessThanOrEqual(loupe.frame.maxY, bounds.maxY)
    }

    /// 回到首页只撤下显示层；再打开同一会话时，新画面也要能撤掉等待遮罩。
    @MainActor
    func testFirstFrameAfterReturningHome() throws {
        // 64 × 64 黑色关键帧（libx264 baseline，Annex B，含 SPS / PPS）。
        let data = try XCTUnwrap(Data(base64Encoded: "AAAAAWdCwArZBCbARAAAAwAEAAADAMo8SJkgAAAAAWjLg8sgAAABZYiEBLyYoAA4oycnJ1111111111114A="))
        let decoder = VideoDecoder(sync: AvSync(), requestKeyframe: {}, onTooLarge: { _, _, _ in XCTFail() })
        defer { decoder.release() }
        for seq: UInt32 in 1...2 {
            let ready = expectation(description: "First frame on layer \(seq)")
            decoder.setLayer(AVSampleBufferDisplayLayer()) {
                XCTAssertTrue(Thread.isMainThread)
                ready.fulfill()
            }
            decoder.submit(VideoPacket(seq: seq, key: true, codec: .h264, width: 64, height: 64,
                                       ptsUs: Int64(seq) * 40_000, data: data, offset: 0) {})
            wait(for: [ready], timeout: 5)
            decoder.setLayer(nil)
        }
    }
}
