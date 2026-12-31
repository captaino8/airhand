import AVFoundation
import GameController
import Observation
import SwiftUI
import UIKit

/// 画面：AVSampleBufferDisplayLayer，大小就是画面显示的区域（放大、移动时改它的 frame）
final class VideoView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        displayLayer.videoGravity = .resize
        isUserInteractionEnabled = false
        backgroundColor = .black
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// 接收触摸的画布：把手指交给控制器
final class SessionCanvas: UIView {
    weak var controller: SessionController?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .black
    }

    required init?(coder: NSCoder) { fatalError() }

    override func touchesBegan(_ t: Set<UITouch>, with e: UIEvent?) { controller?.touches(t, e, .began) }
    override func touchesMoved(_ t: Set<UITouch>, with e: UIEvent?) { controller?.touches(t, e, .moved) }
    override func touchesEnded(_ t: Set<UITouch>, with e: UIEvent?) { controller?.touches(t, e, .ended) }
    override func touchesCancelled(_ t: Set<UITouch>, with e: UIEvent?) { controller?.touches(t, e, .cancelled) }
}

/// 软键盘的输入框（看不见）：输入法组字时等它组完再发；删除键在框是空的时候也收得到
final class KeyField: UITextField, UITextFieldDelegate {
    var onText: (String) -> Void = { _ in }
    var onBackspace: () -> Void = {}
    var onEnter: () -> Void = {}
    var onComposing: (String) -> Void = { _ in }
    var shouldInterceptComposing: () -> Bool = { false }
    var onPresses: (Set<UIPress>, Bool) -> Bool = { _, _ in false }

    override init(frame: CGRect) {
        super.init(frame: frame)
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        keyboardType = .default
        returnKeyType = .default
        keyboardAppearance = .dark
        textColor = .clear
        tintColor = .clear
        delegate = self
        addTarget(self, action: #selector(changed), for: .editingChanged)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func changed() {
        // 中文拼音输入法修复：只要工具栏点亮了 Ctrl / ⌘Cmd / ⌥Opt 修饰键，
        // 即使系统进入了拼音组字态（markedTextRange != nil），也直接截取输入的英文字母/数字发出组合键！
        if markedTextRange != nil {
            let current = text ?? ""
            if shouldInterceptComposing(), !current.isEmpty, current.allSatisfy(\.isASCII) {
                unmarkText()
                text = ""
                onComposing("")
                onText(current)
                return
            }
            onComposing(current)
            return
        }
        onComposing("")
        if let t = text, !t.isEmpty {
            onText(t)
            text = ""
        }
    }

    func clearComposing() {
        guard markedTextRange != nil || !(text ?? "").isEmpty else { return }
        unmarkText()
        text = ""
        onComposing("")
    }

    override func deleteBackward() {
        if (text ?? "").isEmpty { onBackspace() } else { super.deleteBackward() }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        if markedTextRange != nil {
            let raw = text ?? ""
            unmarkText()
            text = ""
            onComposing("")
            if !raw.isEmpty {
                onText(raw)
                return false
            }
        }
        onEnter()
        return false
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !onPresses(presses, true) { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !onPresses(presses, false) { super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !onPresses(presses, false) { super.pressesCancelled(presses, with: event) }
    }
}

/// 软键盘上面那一排特殊键的状态：修饰键是“粘滞”的——点一下只对下一个键有效，再点一下锁定，再点取消
@Observable
final class KeyboardState {
    enum Sticky { case off, once, locked }
    static let mods = ["ControlLeft", "AltLeft", "ShiftLeft", "MetaLeft"]
    var mods: [String: Sticky] = [:]
    var composing = ""
    @ObservationIgnored var send: ([JSON]) -> Void = { _ in }
    @ObservationIgnored var onModifierActivated: (() -> Void)?

    func state(_ m: String) -> Sticky { mods[m] ?? .off }

    func toggle(_ m: String) {
        switch state(m) {
        case .off:
            mods[m] = .once
            onModifierActivated?()
        case .once:
            mods[m] = .locked
            onModifierActivated?()
        case .locked:
            mods[m] = .off
        }
    }

    var activeModifiers: [String] { Self.mods.filter { state($0) != .off } }

    /// 只要点亮了 Ctrl / ⌥Opt / ⌘Cmd，或者锁定了 Shift，就应绕过中文拼音组字直接触发物理组合键
    var hasShortcutModifier: Bool {
        state("ControlLeft") != .off || state("AltLeft") != .off || state("MetaLeft") != .off || state("ShiftLeft") == .locked
    }

    func clearModifiers() {
        mods.removeAll()
    }

    func consumeOnce() {
        for m in Self.mods where state(m) == .once { mods[m] = .off }
    }

    /// 按一个键（带上按着的修饰键）
    func press(_ code: String, shift: Bool = false) {
        var chord = activeModifiers
        if shift && !chord.contains("ShiftLeft") { chord.append("ShiftLeft") }
        send(Input.chord(chord + [code]))
        consumeOnce()
    }

    func chord(_ codes: [String]) { send(Input.chord(codes)) }

    /// 软键盘打的字：没有修饰键时按文字发（输入法打的中文也行），有修饰键时按键发（Ctrl + C 这样的）
    func text(_ s: String) {
        let mods = activeModifiers
        if mods.isEmpty || mods == ["ShiftLeft"] && s.count > 1 {
            send([Input.text(s)])
            consumeOnce()
            return
        }
        for ch in s {
            if let (code, shift) = KeyMap.forChar(ch) { press(code, shift: shift) } else { send([Input.text(String(ch))]) }
        }
    }
}

/// 远程画面：画面、手势、键盘、鼠标、游戏按键，菜单和提示叠在上面
final class SessionController: UIViewController, Gestures.Out, UIPointerInteractionDelegate, UIGestureRecognizerDelegate,
    UIAdaptivePresentationControllerDelegate {
    let app: AppModel
    let session: RemoteSession
    private let canvas = SessionCanvas()
    private let video = VideoView()
    private let cursorLayer = CALayer()
    private let gestures = Gestures(slop: 8)
    private let keyField = KeyField()
    private let keyboard = KeyboardState()
    private let inputPage = InputPageState()
    private let game = GameLayerView()
    private lazy var virtualMouse = VirtualMouseView(output: game.output)
    private let edgeScrollStrip = EdgeScrollStripView()
    private var mouseModifierHold: [String: [String]] = [:]
    private let menuButton = FloatingMenuButton()
    private var overlayHost: UIHostingController<SessionOverlay>!
    private var controlConflictHost: UIHostingController<ControlConflictOverlay>!
    private var unlockOverlayHost: UIHostingController<SessionUnlockOverlay>!
    private var unlockOverlayBlocking = false
    private var bannerHost: UIHostingController<SessionBanner>!
    private var navHost: UIHostingController<NavKeysBar>?
    private var portraitDockHost: UIHostingController<PortraitControlDock>?
    private var leftWingHost: UIHostingController<LandscapeLeftWing>?
    private var rightWingHost: UIHostingController<LandscapeRightWing>?
    private var wingLeftButtonHeld = false
    private var virtualMouseHolding = false
    private let zoomBadge = ZoomBadgeView()
    private var accessory: UIHostingController<KeyBar>!
    private var accessoryContainer: AccessoryHostView!
    private var shortcutsInput: UIHostingController<ShortcutInputPanel>!
    private var shortcutsInputView: UIInputView!
    private let clipboardSync = IOSClipboardCoordinator()
    private let photoPickerSender = PhotoPickerSender()
    private var pipController: SessionPiPController?
    private let precisionLoupe = PrecisionLoupeView()
    private var loupeActive = false

    private var zoom: CGFloat = 1
    private var wasExtending = false
    private var offset: CGPoint = .zero
    private var preKeyboardView: (zoom: CGFloat, offset: CGPoint)?
    private var userAdjustedDuringKeyboard = false
    private var keyboardHeight: CGFloat = 0
    /// 刚才系统键盘（连上面那排特殊键）有多高：快捷键面板和它一样高，换的时候画面不跳
    private var systemKeyboardHeight: CGFloat = 0
    private var touchIds: [ObjectIdentifier: Int] = [:]
    private var nextTouchId = 0
    private var activeTouches: [ObjectIdentifier: UITouch] = [:]
    private var deltaRemainder = CGPoint.zero
    private var pressed: Set<String> = []
    private var escDownAt: Double?
    private var hoverPoint: CGPoint?
    private var lockSuspended = false
    private var mice: [GCMouse] = []
    /// 在远程画面上按下、已经发给对方的键。只有它们的松手才转发。
    private var remoteMouseButtons: Set<String> = []
    private weak var sheet: UIViewController?
    /// 菜单、画质、解锁、文件页正盖在画面上。以实际展示的页面为准，不管它是怎么关掉的。
    private var menuOpen: Bool { sheet != nil && sheet === presentedViewController }
    private var mouseButtonDown: String?
    private var orientationPortrait: Bool?
    private var manualOrientation = false
    private var requestedLandscape: Bool?
    private var requestedVirtualSize: ExtensionResolution?
    private var followingVirtual = false
    /// 这台设备接着的手柄：对方能接时插到对方电脑上（见 Gamepads.swift）
    private var gamepads: Gamepads!
    /// 画面在屏幕上（手柄只在这时交给对方）
    private var onScreen = false
    /// 对方接不了手柄的原因已经说过了（对方重新说了状态时再说）
    private var gamepadTold = false
    /// 画面上的手柄为什么没发出去已经说过了
    private var screenPadTold = false
    let ui = SessionUIState()

    init(app: AppModel, session: RemoteSession) {
        self.app = app
        self.session = session
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        clipboardSync.stopForegroundSync()
        session.onRemoteClipboard = nil
        gamepads?.release()
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var canBecomeFirstResponder: Bool { true }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return .all }
        guard let portrait = orientationPortrait else { return .allButUpsideDown }
        return portrait ? .portrait : .landscape
    }

    fileprivate var homeOrientation: UIInterfaceOrientationMask? {
        guard orientationPortrait != nil else { return nil }
        return SessionPresenter.homeOrientation(for: UIDevice.current.orientation)
    }

    /// 被控端的光标隐藏了（游戏里转视角）或者锁定了鼠标：发相对移动
    private var relative: Bool {
        guard !session.viewOnly, !session.os.isPhone else { return false }
        if session.mouseLock { return true }
        return !session.cursor.visible && !session.cursor.inFrame && !lockSuspended
    }

    override var prefersPointerLocked: Bool { relative && !mice.isEmpty }

    // ───────────────────────────── 视图 ─────────────────────────────

    override func loadView() {
        canvas.controller = self
        view = canvas
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.addSubview(video)
        view.addSubview(precisionLoupe)
        cursorLayer.zPosition = 10
        cursorLayer.isHidden = true
        cursorLayer.magnificationFilter = .nearest
        view.layer.addSublayer(cursorLayer)

        game.os = session.os
        game.output.send = { [weak self] e in self?.session.input(e) }
        game.output.look = { [weak self] dx, dy in self?.look(dx, dy) }
        // 画面上的手柄：和接着的手柄一样交给 Gamepads（游戏让它震动时 iPhone 跟着震，方案里关了“按下时振动”就不震）
        game.output.pad = { [weak self] s in self?.gamepads?.screen(s, rumble: self?.game.layout?.haptics ?? true) }
        view.addSubview(game)

        virtualMouse.moved = { [weak self] m in
            guard let self else { return }
            self.app.games.setMouse(self.session.deviceId, m)
        }
        virtualMouse.holding = { [weak self] held in
            guard let self else { return }
            self.virtualMouseHolding = held
            self.gestures.virtualButtonHeld = self.wingLeftButtonHeld || self.virtualMouseHolding
        }
        virtualMouse.onWheel = { [weak self] dx, dy in
            self?.wheel(dx, dy)
        }
        view.addSubview(virtualMouse)

        edgeScrollStrip.onWheel = { [weak self] dx, dy in
            self?.wheel(dx, dy)
        }
        view.addSubview(edgeScrollStrip)

        keyField.frame = CGRect(x: -100, y: -100, width: 10, height: 10)
        keyboard.send = { [weak self] e in self?.session.input(e) }
        keyboard.onModifierActivated = { [weak self] in self?.keyField.clearComposing() }
        keyField.onText = { [weak self] t in self?.keyboard.text(t) }
        keyField.onBackspace = { [weak self] in self?.keyboard.press("Backspace") }
        keyField.onEnter = { [weak self] in self?.keyboard.press("Enter") }
        keyField.onComposing = { [weak self] s in self?.keyboard.composing = s }
        keyField.shouldInterceptComposing = { [weak self] in self?.keyboard.hasShortcutModifier == true }
        keyField.onPresses = { [weak self] p, down in self?.hardwareKeys(p, down) ?? false }
        shortcutsInput = UIHostingController(rootView: ShortcutInputPanel(
            state: keyboard, os: session.os, page: inputPage,
            switchPage: { [weak self] page in self?.setInputPage(page) },
            hide: { [weak self] in self?.setKeyboard(false) },
            edit: { [weak self] item in self?.editShortcut(item) }
        ))
        shortcutsInputView = UIInputView(frame: CGRect(x: 0, y: 0, width: view.bounds.width, height: 300),
                                         inputViewStyle: .keyboard)
        shortcutsInputView.backgroundColor = UIColor(Theme.bg)
        shortcutsInput.view.backgroundColor = UIColor(Theme.bg)
        shortcutsInput.view.translatesAutoresizingMaskIntoConstraints = false
        shortcutsInputView.addSubview(shortcutsInput.view)
        NSLayoutConstraint.activate([
            shortcutsInput.view.topAnchor.constraint(equalTo: shortcutsInputView.topAnchor),
            shortcutsInput.view.leadingAnchor.constraint(equalTo: shortcutsInputView.leadingAnchor),
            shortcutsInput.view.trailingAnchor.constraint(equalTo: shortcutsInputView.trailingAnchor),
            shortcutsInput.view.bottomAnchor.constraint(equalTo: shortcutsInputView.bottomAnchor)
        ])
        accessory = UIHostingController(rootView: KeyBar(
            state: keyboard, os: session.os, page: inputPage,
            switchPage: { [weak self] page in self?.setInputPage(page) },
            hide: { [weak self] in self?.setKeyboard(false) }
        ))
        accessory.view.backgroundColor = .clear
        accessory.view.translatesAutoresizingMaskIntoConstraints = false
        accessoryContainer = AccessoryHostView(frame: CGRect(x: 0, y: 0, width: view.bounds.width, height: 52))
        accessoryContainer.autoresizingMask = [.flexibleWidth]
        accessoryContainer.addSubview(accessory.view)
        NSLayoutConstraint.activate([
            accessory.view.topAnchor.constraint(equalTo: accessoryContainer.topAnchor),
            accessory.view.leadingAnchor.constraint(equalTo: accessoryContainer.leadingAnchor),
            accessory.view.trailingAnchor.constraint(equalTo: accessoryContainer.trailingAnchor),
            accessory.view.bottomAnchor.constraint(equalTo: accessoryContainer.bottomAnchor)
        ])
        keyField.inputAccessoryView = accessoryContainer
        view.addSubview(keyField)

        menuButton.onTap = { [weak self] in
            guard let self, !self.menuOpen else { return }
            self.openMenu()
        }
        menuButton.onKeyboard = { [weak self] in
            guard let self, self.session.phase == .live, !self.session.viewOnly, !self.menuOpen else { return }
            self.toggleKeyboard()
        }
        view.addSubview(menuButton)

        bannerHost = UIHostingController(rootView: SessionBanner(
            session: session,
            app: app,
            onLayoutChange: { [weak self] in
                DispatchQueue.main.async { self?.view.setNeedsLayout() }
            }
        ))
        bannerHost.safeAreaRegions = []
        bannerHost.view.backgroundColor = .clear
        addChild(bannerHost)
        view.addSubview(bannerHost.view)
        bannerHost.didMove(toParent: self)

        zoomBadge.onReset = { [weak self] in self?.fitScreen() }
        view.addSubview(zoomBadge)

        overlayHost = UIHostingController(rootView: SessionOverlay(
            session: session,
            ui: ui,
            close: { [weak self] in self?.close() },
            reconnect: { [weak self] in self?.reconnectSession() }
        ))
        overlayHost.view.backgroundColor = .clear
        addChild(overlayHost)
        view.addSubview(overlayHost.view)
        overlayHost.didMove(toParent: self)

        unlockOverlayHost = UIHostingController(rootView: SessionUnlockOverlay(
            app: app,
            session: session,
            onBlockingChange: { [weak self] blocking in
                self?.unlockOverlayBlocking = blocking
                self?.updateUnlockOverlayHitTesting()
            }
        ))
        unlockOverlayHost.view.backgroundColor = .clear
        addChild(unlockOverlayHost)
        view.insertSubview(unlockOverlayHost.view, belowSubview: overlayHost.view)
        unlockOverlayHost.didMove(toParent: self)
        updateUnlockOverlayHitTesting()

        controlConflictHost = UIHostingController(rootView: ControlConflictOverlay(
            session: session,
            onTakeover: { [weak self] in self?.session.takeoverControl() },
            onStayViewOnly: { [weak self] in self?.session.stayViewOnlyFromConflict() },
            onDisconnect: { [weak self] in self?.close() }
        ))
        controlConflictHost.view.backgroundColor = .clear
        controlConflictHost.view.isHidden = true
        addChild(controlConflictHost)
        view.insertSubview(controlConflictHost.view, belowSubview: overlayHost.view)
        controlConflictHost.didMove(toParent: self)

        gestures.out = self
        gestures.doubleTapDragEnabled = app.settings.doubleTapDrag
        gestures.twoFingerDoubleTapZoom = app.settings.twoFingerDoubleTapZoom
        gestures.threeFingerSwipeDesktop = app.settings.threeFingerSwipeDesktop
        session.onCursor = { [weak self] c in self?.cursorChanged(c) }
        clipboardSync.isPaused = ui.clipboardPaused
        clipboardSync.onSendText = { [weak self] text in
            guard let self, self.session.phase == .live, !self.session.viewOnly else { return }
            self.session.sendClipboard(text)
            self.app.show(L.t("clipboard_sent"))
        }
        session.onRemoteClipboard = { [weak self] text in
            self?.clipboardSync.applyRemoteText(text)
        }
        clipboardSync.startForegroundSync()

        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hover(_:)))
        view.addGestureRecognizer(hover)
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scroll(_:)))
        scroll.allowedScrollTypesMask = .all
        scroll.allowedTouchTypes = []
        scroll.cancelsTouchesInView = false
        scroll.delegate = self
        view.addGestureRecognizer(scroll)
        view.addInteraction(UIPointerInteraction(delegate: self))

        NotificationCenter.default.addObserver(self, selector: #selector(keyboardFrame(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardFrame(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(mouseConnected(_:)), name: .GCMouseDidConnect, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(mouseDisconnected(_:)), name: .GCMouseDidDisconnect, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(resignActive), name: UIApplication.willResignActiveNotification, object: nil)
        GCMouse.mice().forEach(setupMouse)

        // 手柄：对方能接时发给它，游戏让它震动时这里跟着震；让对方释放所有按键之后重新发一遍手柄现在的样子
        gamepads = Gamepads { [weak self] events, now in self?.session.gamepad(events, now: now) }
        session.gamepads = gamepads
        session.onRumble = { [weak self] pad, large, small in self?.gamepads.rumble(pad, large: large, small: small) }
        session.onReleaseAll = { [weak self] in DispatchQueue.main.async { self?.gamepads.resync() } }
        gamepads.onRefused = { [weak self] in self?.gamepadRefused() }
        gamepads.onScreenIdle = { [weak self] in self?.screenPadIdle() }

        if SessionPiPController.isSupported {
            let pip = SessionPiPController(displayLayer: video.displayLayer)
            pip.autoStartFromInline = app.settings.autoPiP
            pip.onStateChanged = { [weak self] active in
                DispatchQueue.main.async {
                    self?.session.setPiPActive(active)
                }
            }
            pip.onRestore = { [weak self] done in
                DispatchQueue.main.async {
                    self?.app.showingSession = true
                    done(true)
                }
            }
            pipController = pip
        }

        observe { [weak self] in self?.sessionChanged() }
        observe { [weak self] in self?.gameChanged() }
        observe { [weak self] in self?.gamepadsChanged() }
        observe { [weak self] in self?.keyboardBarChanged() }
        cursorChanged(session.cursor)
    }

    private func keyboardBarChanged() {
        let needsTall = !keyboard.activeModifiers.isEmpty || !keyboard.composing.isEmpty
        let target: CGFloat = needsTall ? 80 : 52
        guard accessoryContainer.desiredHeight != target else { return }
        accessoryContainer.desiredHeight = target
        accessoryContainer.invalidateIntrinsicContentSize()
        accessoryContainer.frame.size.height = target
        accessoryContainer.superview?.setNeedsLayout()
    }

    /// 手柄交不交给对方：会话 live、对方说了它能不能接、开关打开、画面在屏幕上；对方接不了的照样读、不发
    private func gamepadsChanged() {
        let state = session.gamepadState
        if state == nil { gamepadTold = false }
        // 开关、对方的说法变了：画面上的手柄再发不出去时重新说
        screenPadTold = false
        gamepads.refuse = state?.usable != true
        gamepads.active = !session.viewOnly && onScreen && session.phase == .live && state != nil && session.gamepadEnabled && !menuOpen
    }

    /// 在手柄上按了按钮，对方却接不了：说一声为什么（对方每说一次状态只说一次）
    private func gamepadRefused() {
        guard !gamepadTold, let s = session.gamepadState else { return }
        gamepadTold = true
        app.show(L.t("gamepad_refused", GamepadPage.hint(s, os: session.os, detail: session.gamepadDetail)))
    }

    /// 按了画面上的手柄，却没有交给对方：开关关着，或者对方没说它能不能接（旧版本）。一样只说一次
    private func screenPadIdle() {
        guard !screenPadTold, onScreen, session.phase == .live else { return }
        let text: String
        if !session.gamepadEnabled {
            text = L.t("gamepad_screen_off")
        } else if session.gamepadState == nil {
            text = L.t("gamepad_screen_unknown")
        } else {
            return
        }
        screenPadTold = true
        app.show(text)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if UIDevice.current.userInterfaceIdiom == .phone {
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            // 初次加载时可能已有画面尺寸，但还没有 window 可以请求旋转。
            if orientationPortrait != nil { requestOrientation() }
        }
        session.decoder.setLayer(video.displayLayer) { [weak self] in
            self?.ui.hasVideo = true
            self?.updateOverlay()
        }
        view.bringSubviewToFront(precisionLoupe)
        becomeFirstResponder()
        onScreen = true
        updateIdleTimer()
        followDisplayOrientation()
        gamepadsChanged()
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "AirhandNoTips") { app.settings.tipsShown = true }
        if UserDefaults.standard.bool(forKey: "AirhandSelfTest") { DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.selfTest() } }
        if UserDefaults.standard.bool(forKey: "AirhandOpenMenu") { DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.openMenu() } }
        if UserDefaults.standard.bool(forKey: "AirhandGame") { app.games.setEnabled(session.deviceId, true) }
        if UserDefaults.standard.bool(forKey: "AirhandKeyboard") { DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.setKeyboard(true) } }
        if UserDefaults.standard.bool(forKey: "AirhandEditGame") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if let l = self.app.games.active(self.session.deviceId) { self.editGame(l) } }
        }
        #endif
        if !session.viewOnly && !app.settings.tipsShown {
            app.settings.tipsShown = true
            showTips()
        }
    }

    #if DEBUG
    /// 开发用（-AirhandSelfTest 1）：模拟一串手势、键盘，看被控端收到的输入对不对
    private func selfTest() {
        let c = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        var t = CACurrentMediaTime() * 1000
        func p(_ id: Int, _ x: CGFloat, _ y: CGFloat) -> Gestures.P { Gestures.P(id: id, x: x, y: y) }
        Log.info("selftest: slide")
        gestures.down(p(1, c.x, c.y), t)
        for i in 1...10 { t += 16; gestures.move([p(1, c.x + CGFloat(i) * 12, c.y + CGFloat(i) * 4)], t) }
        t += 16; gestures.up(p(1, c.x + 120, c.y + 40), t)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            Log.info("selftest: tap")
            var t = CACurrentMediaTime() * 1000
            self.gestures.down(p(2, c.x, c.y), t)
            t += 80; self.gestures.up(p(2, c.x, c.y), t)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            Log.info("selftest: two-finger scroll")
            var t = CACurrentMediaTime() * 1000
            self.gestures.down(p(3, c.x - 40, c.y), t)
            t += 10; self.gestures.pointerDown(p(4, c.x + 40, c.y), [p(3, c.x - 40, c.y), p(4, c.x + 40, c.y)], t)
            for i in 1...8 { t += 16; self.gestures.move([p(3, c.x - 40, c.y + CGFloat(i) * 10), p(4, c.x + 40, c.y + CGFloat(i) * 10)], t) }
            t += 16; self.gestures.pointerUp(p(4, c.x + 40, c.y + 80), remaining: 1, t)
            t += 16; self.gestures.up(p(3, c.x - 40, c.y + 80), t)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            Log.info("selftest: keyboard")
            self.keyboard.text("hello 你好")
            self.keyboard.toggle("ControlLeft")
            self.keyboard.text("c")
            self.keyboard.press("Enter")
        }
    }
    #endif

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        cancelInput()
        releaseWingLeftHold()
        game.releaseAll()
        releaseKeys()
        onScreen = false
        UIApplication.shared.isIdleTimerDisabled = false
        gamepadsChanged()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if UIDevice.current.userInterfaceIdiom == .phone {
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
        }
        hidePrecisionLoupe()
        if pipController?.isActive != true {
            session.decoder.setLayer(nil)
        }
    }

    /// 观察 RemoteSession / AppModel 的变化（UIKit 里用 Observation）
    private func observe(_ apply: @escaping () -> Void) {
        withObservationTracking(apply) { [weak self] in
            DispatchQueue.main.async { if self != nil { self?.observe(apply) } }
        }
    }

    private var wasViewOnly = false

    private func sessionChanged() {
        _ = session.phase
        _ = session.videoSize
        _ = session.mouseLock
        _ = session.hello
        _ = session.lockState
        _ = session.controlConflict
        _ = session.takenOverBy
        _ = session.takeoverPending
        _ = session.notices
        _ = session.audioError
        _ = app.toast
        let extending = session.extensionState == .on
        if extending && !wasExtending { fitScreen() }
        wasExtending = extending
        if session.viewOnly != wasViewOnly {
            wasViewOnly = session.viewOnly
            cancelInput()
            if wasViewOnly && keyField.isFirstResponder { setKeyboard(false) }
        }
        _ = app.settings.navKeys
        let nat = app.settings.naturalScroll
        let spd = CGFloat(app.settings.scrollSpeed)
        let showStrip = app.settings.edgeScrollBar && showsPortraitDock && !session.viewOnly
        gestures.naturalScroll = nat
        gestures.scrollSpeed = spd
        gestures.doubleTapDragEnabled = app.settings.doubleTapDrag
        gestures.twoFingerDoubleTapZoom = app.settings.twoFingerDoubleTapZoom
        gestures.threeFingerSwipeDesktop = app.settings.threeFingerSwipeDesktop
        clipboardSync.isPaused = ui.clipboardPaused
        virtualMouse.naturalScroll = nat
        virtualMouse.scrollSpeed = spd
        edgeScrollStrip.naturalScroll = nat
        edgeScrollStrip.scrollSpeed = spd
        edgeScrollStrip.isHidden = !showStrip
        if !showStrip { edgeScrollStrip.stopFling() }
        ui.edgeScrollBarOn = app.settings.edgeScrollBar
        menuButton.doubleTapEnabled = app.settings.doubleTapKeyboard && !session.viewOnly
        pipController?.autoStartFromInline = app.settings.autoPiP && session.phase == .live
        if !app.settings.precisionLoupe || session.viewOnly || session.phase != .live {
            hidePrecisionLoupe()
        }
        updateMode()
        updateOrientation()
        updateNavBar()
        updatePortraitDock()
        updateLandscapeWings()
        updateOverlay()
        view.setNeedsLayout()
        if session.phase != .live { cancelInput() }
        if session.phase != .live || session.viewOnly {
            releaseWingLeftHold()
            game.releaseAll()
            virtualMouse.reset()
            edgeScrollStrip.stopFling()
            releaseKeys()
        }
    }

    private func setWingLeftHold(_ down: Bool) {
        if down {
            guard !wingLeftButtonHeld, session.phase == .live, !session.viewOnly else { return }
            wingLeftButtonHeld = true
            gestures.virtualButtonHeld = true
            button("left", true)
        } else {
            releaseWingLeftHold()
        }
    }

    private func releaseWingLeftHold() {
        guard wingLeftButtonHeld else { return }
        wingLeftButtonHeld = false
        gestures.virtualButtonHeld = virtualMouseHolding
        button("left", false)
    }

    private func toggleEdgeScrollBar() {
        guard !session.viewOnly, !session.os.isPhone else { return }
        app.settings.edgeScrollBar.toggle()
        app.show(app.settings.edgeScrollBar ? "已开启右侧单指滚轮条（大拇指上下滑即可顺滑滚动）" : "已关闭右侧单指滚轮条")
    }

    private func gameChanged() {
        let l = session.viewOnly || session.os.isPhone ? nil : app.games.active(session.deviceId)
        game.apply(l)
        gestures.lookGain = l.map { CGFloat($0.lookSpeed) }
        if l?.usesPad != true { gamepads?.screen(nil) }
        let m = session.viewOnly || session.os.isPhone ? nil : app.games.pref(session.deviceId).mouse
        virtualMouse.apply(m)
        ui.virtualMouseOn = m?.enabled == true
        updatePortraitDock()
        updateLandscapeWings()
    }

    private func toggleVirtualMouse() {
        guard !session.viewOnly, !session.os.isPhone else { return }
        var m = app.games.pref(session.deviceId).mouse ?? VirtualMouse()
        m.enabled.toggle()
        app.games.setMouse(session.deviceId, m)
        app.show(m.enabled ? "已开启悬浮虚拟鼠标（顶部横条可拖动）" : "已关闭悬浮虚拟鼠标")
    }

    private func openShortcutsPanel() {
        guard !session.viewOnly, ShortcutProfiles.supports(session.os) else { return }
        if keyField.isFirstResponder && inputPage.selected == 1 {
            setKeyboard(false)
            return
        }
        setInputPage(1)
        setKeyboard(true)
    }

    private func updateUnlockOverlayHitTesting() {
        let locked = session.lockState?.locked == true
        let hasToast = session.lockState?.result == "unlocked"
        unlockOverlayHost?.view.isHidden = !locked && !hasToast
        unlockOverlayHost?.view.isUserInteractionEnabled = locked
        if unlockOverlayBlocking {
            game.releaseAll()
            virtualMouse.reset()
            releaseKeys()
        }
        view.setNeedsLayout()
    }

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = onScreen && session.phase == .live
    }

    private func updateOverlay() {
        let live = session.phase == .live
        updateIdleTimer()
        let hide = live && ui.hasVideo && (session.extensionSize == nil || session.extensionState == .on)
        overlayHost.view.isHidden = hide
        // 横屏双翼与竖屏底栏均已内置「更多」入口，移除多余的画面悬浮圆球；控电脑弹出键盘时也隐藏避免遮挡画面
        let hasDockMenu = showsPortraitDock || showsLandscapeWings || (keyboardHeight > 0 && !session.os.isPhone)
        menuButton.isHidden = !live || hasDockMenu
        let showConflict = live && session.controlConflict?.canTakeover == true
        controlConflictHost?.view.isHidden = !showConflict
        controlConflictHost?.view.isUserInteractionEnabled = showConflict
        updateUnlockOverlayHitTesting()
    }

    private var showsPortraitDock: Bool {
        UIDevice.current.userInterfaceIdiom == .phone
            && view.bounds.height > view.bounds.width
            && session.phase == .live
            && !session.os.isPhone
            && keyboardHeight == 0
    }

    private var showsLandscapeWings: Bool {
        view.bounds.width > view.bounds.height
            && session.phase == .live
            && !session.os.isPhone
            && keyboardHeight == 0
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        view.setNeedsLayout()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { [weak self] _ in
            self?.view.setNeedsLayout()
        }) { [weak self] _ in
            self?.view.setNeedsLayout()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        followDisplayOrientation()
        updatePortraitDock()
        updateLandscapeWings()
        let b = view.bounds
        overlayHost.view.frame = b
        controlConflictHost?.view.frame = b
        if session.lockState?.locked == true && !unlockOverlayBlocking {
            // 锁屏提示收起为顶部胶囊时，仅占顶部 64pt，下方远端桌面保持 100% 可触控
            unlockOverlayHost.view.frame = CGRect(x: 0, y: view.safeAreaInsets.top, width: b.width, height: 64)
        } else {
            unlockOverlayHost.view.frame = b
        }
        game.frame = availableRect()
        game.setNeedsLayout()
        var menuArea = b.inset(by: view.safeAreaInsets)
        menuArea.size.height = max(0, min(menuArea.maxY, game.frame.maxY) - menuArea.minY)
        virtualMouse.place(in: menuArea)
        // 独立单指滚轮条仅在竖屏显示（横屏已直接内嵌在右翼边栏中）
        let stripW: CGFloat = 38
        let stripH: CGFloat = min(204, max(124, menuArea.height * 0.42))
        let stripY = max(menuArea.minY + 12, min(menuArea.maxY - stripH - 14, menuArea.midY))
        edgeScrollStrip.frame = CGRect(x: b.maxX - view.safeAreaInsets.right - stripW - 8, y: stripY, width: stripW, height: stripH)
        edgeScrollStrip.isHidden = !(app.settings.edgeScrollBar && showsPortraitDock && !session.viewOnly)
        menuButton.layoutIn(menuArea)
        menuButton.isHidden = session.phase != .live || showsPortraitDock || showsLandscapeWings || (keyboardHeight > 0 && !session.os.isPhone)
        let maxBannerW = min(560, max(120, b.width - 32))
        let bannerSize = bannerHost.sizeThatFits(in: CGSize(width: maxBannerW, height: .greatestFiniteMagnitude))
        if bannerSize.height < 1 || bannerSize.width < 1 {
            bannerHost.view.isHidden = true
            bannerHost.view.frame = .zero
        } else {
            bannerHost.view.isHidden = false
            let w = min(maxBannerW, bannerSize.width)
            bannerHost.view.frame = CGRect(x: (b.width - w) / 2, y: view.safeAreaInsets.top + 8, width: w, height: bannerSize.height)
        }
        let zoomBadgeY = bannerHost.view.isHidden ? view.safeAreaInsets.top + 10 : bannerHost.view.frame.maxY + 8
        let zoomSize = zoomBadge.sizeThatFits(CGSize(width: 240, height: 40))
        zoomBadge.frame = CGRect(x: (b.width - zoomSize.width) / 2, y: zoomBadgeY, width: zoomSize.width, height: zoomSize.height)
        if let nav = navHost {
            let h: CGFloat = 52 + view.safeAreaInsets.bottom
            nav.view.frame = CGRect(x: 0, y: b.height - h - keyboardHeight, width: b.width, height: h)
        }
        if let dock = portraitDockHost {
            let h: CGFloat = 60 + view.safeAreaInsets.bottom
            dock.view.frame = CGRect(x: 0, y: b.height - h, width: b.width, height: h)
            dock.view.isHidden = !showsPortraitDock
        }
        if !showsLandscapeWings {
            releaseWingLeftHold()
        }
        let safeTop = view.safeAreaInsets.top + 8
        let safeBottom = view.safeAreaInsets.bottom + 8
        let wingMaxH = max(84, b.height - safeTop - safeBottom)
        let leftWingW: CGFloat = ui.wingsCollapsed ? 34 : 40
        let rightWingW: CGFloat = ui.wingsCollapsed ? 34 : 40
        let wingLayout = landscapeBlackBarLayout(leftWingWidth: leftWingW, rightWingWidth: rightWingW)
        if let lw = leftWingHost {
            let s = lw.sizeThatFits(in: CGSize(width: leftWingW, height: wingMaxH))
            let h = min(wingMaxH, max(s.height, ui.wingsCollapsed ? 84 : 68))
            let y = min(max(safeTop, (b.height - h) / 2), max(safeTop, b.height - safeBottom - h))
            lw.view.frame = CGRect(x: wingLayout.leftWingX, y: y, width: leftWingW, height: h)
            lw.view.isHidden = !showsLandscapeWings || session.viewOnly
        }
        if let rw = rightWingHost {
            let s = rw.sizeThatFits(in: CGSize(width: rightWingW, height: wingMaxH))
            let h = min(wingMaxH, max(s.height, ui.wingsCollapsed ? 84 : 68))
            let y = min(max(safeTop, (b.height - h) / 2), max(safeTop, b.height - safeBottom - h))
            rw.view.frame = CGRect(x: wingLayout.rightWingX, y: y, width: rightWingW, height: h)
            rw.view.isHidden = !showsLandscapeWings
        }
        layoutVideo()
    }

    private func landscapeBlackBarLayout(leftWingWidth: CGFloat = 40, rightWingWidth: CGFloat = 40) -> LandscapeBlackBarLayout {
        let orientation = view.window?.windowScene?.interfaceOrientation ?? .unknown
        return LandscapeBlackBarLayout.compute(
            bounds: availableRect(),
            videoSize: session.videoSize,
            safeArea: view.safeAreaInsets,
            orientation: orientation,
            wingsActive: showsLandscapeWings,
            wingsCollapsed: ui.wingsCollapsed,
            showLeftWing: !session.viewOnly,
            leftWingWidth: leftWingWidth,
            rightWingWidth: rightWingWidth,
            zoomed: zoom > 1.05
        )
    }

    /// 画面能用的区域：去掉键盘、手机导航键或竖屏底部快捷栏
    private func availableRect() -> CGRect {
        var r = view.bounds
        r.size.height -= keyboardHeight
        if let nav = navHost, !nav.view.isHidden { r.size.height -= 52 + (keyboardHeight > 0 ? 0 : view.safeAreaInsets.bottom) }
        if showsPortraitDock { r.size.height -= 60 + view.safeAreaInsets.bottom }
        return r
    }

    /// 画面整个按比例放进可用区域：
    /// - 竖屏在可用区域（扣掉顶部状态栏与底部快捷栏/键盘）中自然垂直居中，上下留白对称；
    /// - 横屏展开双翼且未放大时，把画面精确放在左右双翼之间的净空区，左右操作栏 100% 落在两侧黑边内（零遮挡）。
    private func fittedRect() -> CGRect {
        let avail = availableRect()
        guard let vs = session.videoSize, vs.width > 0, vs.height > 0 else { return avail }
        if showsLandscapeWings && !ui.wingsCollapsed {
            return landscapeBlackBarLayout(leftWingWidth: 40, rightWingWidth: 40).videoRect
        }
        let topPad: CGFloat = avail.height > avail.width ? view.safeAreaInsets.top : 0
        let contentAvail = CGRect(x: avail.minX, y: avail.minY + topPad, width: avail.width, height: max(1, avail.height - topPad))
        let s = min(contentAvail.width / vs.width, contentAvail.height / vs.height)
        let size = CGSize(width: vs.width * s, height: vs.height * s)
        return CGRect(x: contentAvail.midX - size.width / 2, y: contentAvail.midY - size.height / 2, width: size.width, height: size.height)
    }

    /// 画面现在显示在哪里（放大、移动之后）
    private var contentRect: CGRect {
        let fit = fittedRect()
        let size = CGSize(width: fit.width * zoom, height: fit.height * zoom)
        return CGRect(x: fit.midX - size.width / 2 + offset.x, y: fit.midY - size.height / 2 + offset.y, width: size.width, height: size.height)
    }

    /// 放大后画面不留空边：能铺满的方向上不让移出去；未放大于可用区域时尊重 `fittedRect()` 的对齐位置（横屏黑边避让 / 竖屏置顶）
    private func clampOffset() {
        let avail = availableRect()
        let fit = fittedRect()
        let size = CGSize(width: fit.width * zoom, height: fit.height * zoom)
        func clamp(_ o: CGFloat, _ content: CGFloat, _ space: CGFloat, _ fitMid: CGFloat, _ availMin: CGFloat) -> CGFloat {
            if content <= space { return 0 }
            let minO = availMin + space - (fitMid + content / 2)
            let maxO = availMin - (fitMid - content / 2)
            return min(max(o, minO), maxO)
        }
        offset.x = clamp(offset.x, size.width, avail.width, fit.midX, avail.minX)
        offset.y = clamp(offset.y, size.height, avail.height, fit.midY, avail.minY)
    }

    private func layoutVideo() {
        clampOffset()
        // Keep the transmission size independent of the keyboard, any
        // received frame's rounding, and the position of the panned picture.
        if let scale = view.window?.screen.scale {
            var size = view.bounds.size
            if !session.viewOnly && session.os.isPhone && app.settings.navKeys &&
                (session.hello?.actions.contains(.back) ?? false) {
                size.height -= 52 + view.safeAreaInsets.bottom
            }
            session.setViewport(.init(size: CGSize(width: size.width * scale, height: size.height * scale),
                                      zoom: zoom > 1.05 ? zoom : 1))
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.frame = contentRect.integral
        CATransaction.commit()
        updateCursorLayer()
    }

    // ───────────────────────────── 方向、模式 ─────────────────────────────

    /// 只按实际屏幕方向切换，不跟随分屏窗口的宽高或对方上一帧视频。
    private func followDisplayOrientation() {
        if onScreen, session.phase == .live, let display = session.virtualDisplay, display.size.follow,
           display.editable, let screen = view.window?.screen {
            var local = ExtensionResolution.localScreen(screen)
            local.follow = true
            if display.size == local { requestedVirtualSize = nil }
            else if local.valid && requestedVirtualSize != local {
                requestedVirtualSize = local
                session.configureVirtualDisplay(local, scale: display.scale)
            }
        } else {
            requestedVirtualSize = nil
        }
        guard onScreen, session.phase == .live, session.extensionRotatable, session.extensionState == .on,
              let size = session.extensionSize, size.follow, let bounds = view.window?.screen.bounds else {
            requestedLandscape = nil
            return
        }
        let wide = bounds.width > bounds.height
        if wide == size.landscape { requestedLandscape = nil; return }
        guard requestedLandscape != wide else { return }
        requestedLandscape = wide
        session.orientExtension(wide)
    }

    /// 普通会话跟着对方画面走。扩展屏反过来，由本机决定方向。
    private func updateOrientation() {
        guard !isBeingDismissed, UIDevice.current.userInterfaceIdiom == .phone else { return }
        let follow = session.virtualDisplay.flatMap { $0.size.follow && $0.state != "shared" ? $0.size : nil }
        if followingVirtual != (follow != nil) {
            followingVirtual = follow != nil
            manualOrientation = false
        }
        if let size = session.extensionSize ?? follow {
            if session.extensionRotatable { manualOrientation = false }
            guard !manualOrientation else { return }
            apply(size.follow || size.width == size.height ? nil : !size.landscape)
            return
        }
        guard !manualOrientation else { return }
        if app.settings.followPhoneOrientation {
            apply(nil)
        } else if let vs = session.videoSize, vs.width > 0, vs.height > 0 {
            // 对方转了屏（手机），这边也跟着转
            apply(vs.height > vs.width)
        } else if orientationPortrait == nil, session.os.isPhone {
            apply(true)
        }
    }

    private func apply(_ portrait: Bool?) {
        if orientationPortrait == portrait { return }
        orientationPortrait = portrait
        requestOrientation()
    }

    private func requestOrientation() {
        setNeedsUpdateOfSupportedInterfaceOrientations()
        view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: supportedInterfaceOrientations)) { error in
            Log.warn("Can't rotate the remote screen: \(error)")
        }
    }

    /// 菜单里的“旋转画面”：之后不再跟着对方的画面自动转
    func rotate() {
        if let size = session.extensionSize, session.extensionRotatable {
            session.setExtensionOrientation(size.landscape ? .portrait : .landscape)
            return
        }
        manualOrientation = true
        apply(!(orientationPortrait ?? (view.bounds.height > view.bounds.width)))
    }

    /// 操作方式：手机（能接收触摸就多点触摸，否则直通），电脑按设置（自动 = 触控板）或者菜单里的选择
    private func updateMode() {
        let os = session.os
        if os.isPhone {
            gestures.mode = (session.hello?.touch ?? false) ? .multitouch : .passthrough
        } else {
            let m = ui.mode ?? (app.settings.touchMode == "touch" ? "touch" : "trackpad")
            gestures.mode = m == "touch" ? .touch : .trackpad
        }
        gestures.relative = relative
        ui.effectiveMode = gestures.mode == .touch ? "touch" : (gestures.mode == .trackpad ? "trackpad" : "phone")
        setNeedsUpdateOfPrefersPointerLocked()
        updateCursorLayer()
    }

    func setMode(_ m: String) {
        ui.mode = m
        if app.settings.touchMode != m {
            app.settings.touchMode = m
        }
        updateMode()
    }

    private func updateNavBar() {
        let show = !session.viewOnly && session.os.isPhone && app.settings.navKeys
            && (session.hello?.actions.contains(.back) ?? false)
        if show, navHost == nil {
            let h = UIHostingController(rootView: NavKeysBar(action: { [weak self] a in
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                self?.session.system(a)
            }))
            h.view.backgroundColor = .clear
            addChild(h)
            view.addSubview(h.view)
            h.didMove(toParent: self)
            navHost = h
            view.bringSubviewToFront(menuButton)
            view.bringSubviewToFront(overlayHost.view)
        } else if !show, let h = navHost {
            h.willMove(toParent: nil)
            h.view.removeFromSuperview()
            h.removeFromParent()
            navHost = nil
        }
    }

    private func updatePortraitDock() {
        let shouldExist = UIDevice.current.userInterfaceIdiom == .phone && !session.os.isPhone
        let root = PortraitControlDock(
            session: session,
            ui: ui,
            virtualMouseOn: ui.virtualMouseOn,
            scrollBarOn: ui.edgeScrollBarOn,
            onToggleMode: { [weak self] in
                guard let self else { return }
                self.setMode(self.ui.effectiveMode == "touch" ? "trackpad" : "touch")
            },
            onKeyboard: { [weak self] in self?.setKeyboard(true) },
            onShortcuts: { [weak self] in self?.openShortcutsPanel() },
            onToggleScrollBar: { [weak self] in self?.toggleEdgeScrollBar() },
            onToggleMouse: { [weak self] in self?.toggleVirtualMouse() },
            onRotate: { [weak self] in self?.rotate() },
            onMenu: { [weak self] in self?.openMenu() }
        )
        if shouldExist, portraitDockHost == nil {
            let h = UIHostingController(rootView: root)
            h.safeAreaRegions = []
            h.view.backgroundColor = .clear
            addChild(h)
            view.insertSubview(h.view, belowSubview: unlockOverlayHost.view)
            h.didMove(toParent: self)
            portraitDockHost = h
        } else if let h = portraitDockHost {
            h.rootView = root
        }
        portraitDockHost?.view.isHidden = !showsPortraitDock
    }

    private func updateLandscapeWings() {
        let shouldExist = !session.os.isPhone
        let doubleTapKb = app.settings.doubleTapKeyboard && !session.viewOnly
        let leftRoot = LandscapeLeftWing(
            session: session,
            ui: ui,
            doubleTapKeyboard: doubleTapKb,
            onKeyboard: { [weak self] in self?.toggleKeyboard() },
            onShortcuts: { [weak self] in self?.openShortcutsPanel() },
            onToggleMode: { [weak self] in
                guard let self else { return }
                self.setMode(self.ui.effectiveMode == "touch" ? "trackpad" : "touch")
            },
            onLeftHold: { [weak self] down in self?.setWingLeftHold(down) },
            onRightClick: { [weak self] in
                guard let self else { return }
                self.button("right", true)
                self.button("right", false)
            },
            onLayoutChange: { [weak self] in
                DispatchQueue.main.async { self?.view.setNeedsLayout() }
            }
        )
        let rightRoot = LandscapeRightWing(
            session: session,
            app: app,
            ui: ui,
            showRotate: UIDevice.current.userInterfaceIdiom == .phone,
            doubleTapKeyboard: doubleTapKb,
            onKeyboard: { [weak self] in self?.toggleKeyboard() },
            onMenu: { [weak self] in self?.openMenu() },
            onCycleZoom: { [weak self] in self?.cycleQuickZoom() },
            onRotate: { [weak self] in self?.rotate() },
            onWheel: { [weak self] dx, dy in self?.wheel(dx, dy) },
            onLayoutChange: { [weak self] in
                DispatchQueue.main.async { self?.view.setNeedsLayout() }
            }
        )
        if shouldExist, leftWingHost == nil {
            let lh = UIHostingController(rootView: leftRoot)
            lh.safeAreaRegions = []
            lh.view.backgroundColor = .clear
            lh.view.isExclusiveTouch = false
            addChild(lh)
            view.insertSubview(lh.view, belowSubview: unlockOverlayHost.view)
            lh.didMove(toParent: self)
            leftWingHost = lh
        } else if let lh = leftWingHost {
            lh.rootView = leftRoot
        }
        if shouldExist, rightWingHost == nil {
            let rh = UIHostingController(rootView: rightRoot)
            rh.safeAreaRegions = []
            rh.view.backgroundColor = .clear
            rh.view.isExclusiveTouch = false
            addChild(rh)
            view.insertSubview(rh.view, belowSubview: unlockOverlayHost.view)
            rh.didMove(toParent: self)
            rightWingHost = rh
        } else if let rh = rightWingHost {
            rh.rootView = rightRoot
        }
        leftWingHost?.view.isHidden = !showsLandscapeWings || session.viewOnly
        rightWingHost?.view.isHidden = !showsLandscapeWings
    }

    // ───────────────────────────── 光标 ─────────────────────────────

    private static let defaultCursor: CGImage = {
        let r = UIGraphicsImageRenderer(size: CGSize(width: 18, height: 26))
        let img = r.image { ctx in
            let p = UIBezierPath()
            p.move(to: CGPoint(x: 1, y: 1))
            p.addLine(to: CGPoint(x: 1, y: 21))
            p.addLine(to: CGPoint(x: 6, y: 16.5))
            p.addLine(to: CGPoint(x: 9.5, y: 24.5))
            p.addLine(to: CGPoint(x: 12.5, y: 23))
            p.addLine(to: CGPoint(x: 9, y: 15))
            p.addLine(to: CGPoint(x: 15.5, y: 15))
            p.close()
            UIColor.black.setFill()
            p.fill()
            UIColor.white.setStroke()
            p.lineWidth = 1.4
            p.stroke()
        }
        return img.cgImage!
    }()

    private func cursorChanged(_ c: CursorState) {
        let was = gestures.relative
        gestures.relative = relative
        if was != gestures.relative {
            if gestures.relative { menuButton.hover(at: nil) } else { lockSuspended = false }
            setNeedsUpdateOfPrefersPointerLocked()
        }
        updateCursorLayer()
    }

    /// 本机画的光标：触控板模式在指针的位置，鼠标在鼠标的位置；对方隐藏了光标、相对移动时不画
    private func updateCursorLayer() {
        let c = session.cursor
        let mouse = hoverPoint != nil
        let show = !session.viewOnly && session.phase == .live && session.extensionState != .on && !session.os.isPhone && !relative && c.visible
            && (gestures.mode == .trackpad || mouse) && (!c.inFrame || app.settings.localCursor)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard show else {
            cursorLayer.isHidden = true
            return
        }
        let rect = contentRect
        let img: CGImage
        let size: CGSize
        let hot: CGPoint
        if let custom = c.image {
            // 光标图像是被控端显示器的像素：按画面显示的比例缩放（画面可能比对方的屏幕小）
            let d = session.displays.first { $0.index == session.currentDisplay }
            let srcW = CGFloat(d?.width ?? Int(session.videoSize?.width ?? CGFloat(custom.width)))
            let scale = max(0.5, min(rect.width / max(srcW, 1), 2.5))
            img = custom
            size = CGSize(width: CGFloat(custom.width) * scale, height: CGFloat(custom.height) * scale)
            hot = CGPoint(x: CGFloat(c.hotX) * scale, y: CGFloat(c.hotY) * scale)
        } else {
            img = Self.defaultCursor
            size = CGSize(width: 18, height: 26)
            hot = CGPoint(x: 1, y: 1)
        }
        let p = mouse ? hoverPoint! : CGPoint(x: rect.minX + rect.width * gestures.cursorX, y: rect.minY + rect.height * gestures.cursorY)
        cursorLayer.contents = img
        cursorLayer.frame = CGRect(x: p.x - hot.x, y: p.y - hot.y, width: size.width, height: size.height)
        cursorLayer.isHidden = false
    }

    // ───────────────────────────── 触摸 ─────────────────────────────

    /// 取消拖动、长按、惯性滚动和仍按着的鼠标键。这之后才到的移动和松手不再属于画面。
    private func cancelInput() {
        hidePrecisionLoupe()
        gestures.cancel()
        activeTouches.removeAll()
        touchIds.removeAll()
        if let b = mouseButtonDown { session.input([Input.button(b, false)]) }
        mouseButtonDown = nil
        if !remoteMouseButtons.isEmpty { session.input(remoteMouseButtons.map { Input.button($0, false) }) }
        remoteMouseButtons.removeAll()
        deltaRemainder = .zero
    }

    func touches(_ set: Set<UITouch>, _ event: UIEvent?, _ phase: UITouch.Phase) {
        // 仅观看也照样处理手势：双指缩放本机的画面，发出去的输入在会话那里丢掉
        guard session.phase == .live, !menuOpen else { return }
        var fingers: [UITouch] = []
        for t in set {
            if t.type == .indirectPointer {
                mouseTouch(t, event, phase)
            } else if phase == .began || activeTouches[ObjectIdentifier(t)] != nil {
                fingers.append(t)
            }
        }
        guard !fingers.isEmpty else { return }
        let ms = (fingers.first?.timestamp ?? 0) * 1000
        func p(_ t: UITouch) -> Gestures.P {
            let id = touchIds[ObjectIdentifier(t)] ?? 0
            let l = t.location(in: view)
            return Gestures.P(id: id, x: l.x, y: l.y)
        }
        switch phase {
        case .began:
            for t in fingers {
                touchIds[ObjectIdentifier(t)] = nextTouchId
                nextTouchId += 1
                let first = activeTouches.isEmpty
                activeTouches[ObjectIdentifier(t)] = t
                if first {
                    gestures.down(p(t), ms)
                } else {
                    gestures.pointerDown(p(t), activeTouches.values.map(p), ms)
                }
            }
            if activeTouches.count == 1, let only = activeTouches.values.first {
                updatePrecisionLoupeIfNeeded(at: only.location(in: view))
            } else {
                hidePrecisionLoupe()
            }
        case .moved:
            gestures.move(activeTouches.values.map(p), ms)
            if activeTouches.count == 1, let only = activeTouches.values.first {
                updatePrecisionLoupeIfNeeded(at: only.location(in: view))
            } else {
                hidePrecisionLoupe()
            }
        case .ended:
            for t in fingers {
                activeTouches[ObjectIdentifier(t)] = nil
                let remaining = activeTouches.count
                if remaining == 0 { gestures.up(p(t), ms) } else { gestures.pointerUp(p(t), remaining: remaining, ms) }
                touchIds[ObjectIdentifier(t)] = nil
            }
            if activeTouches.isEmpty { hidePrecisionLoupe() }
        default:
            for t in fingers {
                activeTouches[ObjectIdentifier(t)] = nil
                touchIds[ObjectIdentifier(t)] = nil
            }
            if activeTouches.isEmpty { gestures.cancel() }
            hidePrecisionLoupe()
        }
        if activeTouches.isEmpty { touchIds.removeAll() }
    }

    private func updatePrecisionLoupeIfNeeded(at point: CGPoint) {
        let shouldShow = app.settings.precisionLoupe
            && !session.viewOnly
            && !session.os.isPhone
            && session.phase == .live
            && (wingLeftButtonHeld || ui.effectiveMode == "touch")
        guard shouldShow else {
            hidePrecisionLoupe()
            return
        }
        if !loupeActive {
            loupeActive = true
            session.decoder.setLoupeLayer(precisionLoupe.displayLayer)
        }
        view.bringSubviewToFront(precisionLoupe)
        precisionLoupe.update(at: point, contentRect: contentRect, in: view.bounds)
    }

    private func hidePrecisionLoupe() {
        guard loupeActive || !precisionLoupe.isHidden else { return }
        loupeActive = false
        precisionLoupe.isHidden = true
        session.decoder.setLoupeLayer(nil)
    }

    /// 快捷缩放循环：适应 (1.0×) → 1.6× → 2.4× → 适应
    private func cycleQuickZoom() {
        let target: CGFloat = zoom < 1.3 ? 1.6 : (zoom < 2.1 ? 2.4 : 1.0)
        setZoomLevel(target)
    }

    /// 一步切到目标缩放倍率（1.0 为 1:1 适应屏幕）
    private func setZoomLevel(_ target: CGFloat) {
        if target <= 1.05 {
            fitScreen()
            return
        }
        if keyboardHeight > 0 { userAdjustedDuringKeyboard = true }
        zoom = min(max(target, 1), 6)
        offset = .zero
        layoutVideo()
        zoomChanged()
    }

    private func togglePiP() {
        guard let pip = pipController else {
            app.show("当前设备不支持画中画小窗")
            return
        }
        if pip.isActive {
            pip.stop()
        } else if !pip.start() {
            app.show("画中画暂未就绪，请待画面加载完成后重试")
        }
    }

    // ── Gestures.Out ──

    func toRemote(_ p: CGPoint) -> CGPoint? {
        guard session.videoSize != nil else { return nil }
        let r = contentRect
        guard r.width > 0, r.height > 0 else { return nil }
        return CGPoint(x: min(max((p.x - r.minX) / r.width, 0), 1), y: min(max((p.y - r.minY) / r.height, 0), 1))
    }

    func contentSize() -> CGSize { contentRect.size }

    func move(_ nx: CGFloat, _ ny: CGFloat) {
        session.input([Input.move(Double(nx), Double(ny))], now: false)
        if hoverPoint == nil { updateCursorLayer() }
    }

    /// 相对移动：画面宽 / 高的比例 → 对方显示器的像素
    func delta(_ nx: CGFloat, _ ny: CGFloat) {
        let d = session.displays.first { $0.index == session.currentDisplay }
        let w = CGFloat(d?.width ?? Int(session.videoSize?.width ?? 1920))
        let h = CGFloat(d?.height ?? Int(session.videoSize?.height ?? 1080))
        sendDelta(nx * w, ny * h)
    }

    private func sendDelta(_ dx: CGFloat, _ dy: CGFloat) {
        deltaRemainder.x += dx
        deltaRemainder.y += dy
        let ix = Int(deltaRemainder.x.rounded(.towardZero)), iy = Int(deltaRemainder.y.rounded(.towardZero))
        guard ix != 0 || iy != 0 else { return }
        deltaRemainder.x -= CGFloat(ix)
        deltaRemainder.y -= CGFloat(iy)
        session.input([Input.delta(ix, iy)], now: false)
    }

    /// 游戏按键上的拖动（点）→ 转视角
    private func look(_ dx: CGFloat, _ dy: CGFloat) {
        guard relative else { return }
        let size = contentRect.size
        guard size.width > 0, size.height > 0 else { return }
        let g = gestures.lookGain ?? 1
        delta(dx / size.width * g, dy / size.height * g)
    }

    func button(_ b: String, _ down: Bool) {
        if down {
            let mods = keyboard.activeModifiers
            if !mods.isEmpty {
                mouseModifierHold[b] = mods
                session.input(mods.map { Input.key($0, true) } + [Input.button(b, true)])
            } else {
                session.input([Input.button(b, true)])
            }
        } else {
            if let mods = mouseModifierHold.removeValue(forKey: b) {
                session.input([Input.button(b, false)] + mods.reversed().map { Input.key($0, false) })
                keyboard.consumeOnce()
            } else {
                session.input([Input.button(b, false)])
            }
        }
    }

    func wheel(_ dx: Int, _ dy: Int) {
        let mods = keyboard.activeModifiers
        if !mods.isEmpty {
            session.input(mods.map { Input.key($0, true) } + [Input.wheel(dx, dy)] + mods.reversed().map { Input.key($0, false) }, now: false)
        } else {
            session.input([Input.wheel(dx, dy)], now: false)
        }
    }

    func zoom(_ factor: CGFloat, _ focus: CGPoint) {
        if keyboardHeight > 0 { userAdjustedDuringKeyboard = true }
        let old = zoom
        zoom = min(max(zoom * factor, 1), 6)
        let f = zoom / old
        // 以手指为中心缩放
        let r = contentRect
        let cx = r.midX, cy = r.midY
        offset.x += (focus.x - cx) * (1 - f)
        offset.y += (focus.y - cy) * (1 - f)
        layoutVideo()
        zoomChanged()
    }

    func pan(_ dx: CGFloat, _ dy: CGFloat) {
        guard zoom > 1 else { return }
        if keyboardHeight > 0 { userAdjustedDuringKeyboard = true }
        offset.x += dx
        offset.y += dy
        layoutVideo()
    }

    /// 触控板模式：指针走到边上时画面跟着走
    func follow() {
        guard zoom > 1 else { updateCursorLayer(); return }
        let r = contentRect
        let avail = availableRect().insetBy(dx: 40, dy: 40)
        let p = CGPoint(x: r.minX + r.width * gestures.cursorX, y: r.minY + r.height * gestures.cursorY)
        if p.x < avail.minX { offset.x += avail.minX - p.x }
        if p.x > avail.maxX { offset.x -= p.x - avail.maxX }
        if p.y < avail.minY { offset.y += avail.minY - p.y }
        if p.y > avail.maxY { offset.y -= p.y - avail.maxY }
        layoutVideo()
    }

    private func zoomChanged() {
        ui.zoomScale = zoom
        zoomBadge.update(scale: zoom)
        view.setNeedsLayout()
    }

    func fitScreen() {
        zoom = 1
        offset = .zero
        layoutVideo()
        zoomChanged()
    }

    func toggleZoom(at focus: CGPoint) {
        if zoom > 1.15 {
            fitScreen()
        } else {
            zoom(2.0 / max(zoom, 0.5), focus)
        }
    }

    func switchDesktop(next: Bool) {
        guard session.phase == .live, !session.viewOnly, !session.os.isPhone else { return }
        let arrow = next ? "ArrowRight" : "ArrowLeft"
        let chord: [String]
        switch session.os {
        case .mac: chord = ["ControlLeft", arrow]
        case .windows: chord = ["ControlLeft", "MetaLeft", arrow]
        default: chord = ["ControlLeft", "AltLeft", arrow]
        }
        session.input(Input.chord(chord))
    }

    func haptic() { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }

    func ripple(_ p: CGPoint) {
        let l = CAShapeLayer()
        l.path = UIBezierPath(ovalIn: CGRect(x: -22, y: -22, width: 44, height: 44)).cgPath
        l.position = p
        l.fillColor = UIColor(white: 1, alpha: 0.28).cgColor
        l.strokeColor = UIColor(white: 1, alpha: 0.6).cgColor
        l.lineWidth = 1.5
        l.zPosition = 20
        view.layer.addSublayer(l)
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.5
        scale.toValue = 1.3
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        let g = CAAnimationGroup()
        g.animations = [scale, fade]
        g.duration = 0.35
        g.isRemovedOnCompletion = false
        g.fillMode = .forwards
        CATransaction.begin()
        CATransaction.setCompletionBlock { l.removeFromSuperlayer() }
        l.add(g, forKey: nil)
        CATransaction.commit()
    }

    func toggleKeyboard() { setKeyboard(!keyField.isFirstResponder) }

    func touch(_ id: Int, _ phase: String, _ nx: CGFloat, _ ny: CGFloat) {
        session.input([Input.touch(id, phase, Double(nx), Double(ny))], now: phase != "move")
    }

    // ───────────────────────────── 键盘 ─────────────────────────────

    func setKeyboard(_ on: Bool) {
        if on {
            guard !session.viewOnly else { return }
            releaseWingLeftHold()
            game.releaseAll()
            keyField.becomeFirstResponder()
        } else {
            keyField.resignFirstResponder()
            setInputPage(0)
            becomeFirstResponder()
        }
    }

    /// 键盘那里换成快捷键面板（1）或者系统键盘（0）。面板和刚才的系统键盘一样高，横屏时也不会盖住大半个画面
    private func setInputPage(_ page: Int) {
        guard inputPage.selected != page else { return }
        inputPage.selected = page
        if page == 1 {
            let h = systemKeyboardHeight > 0 ? systemKeyboardHeight - view.safeAreaInsets.bottom : 300
            shortcutsInputView.frame.size.height = min(max(h, 220), view.bounds.height * 0.6)
        }
        keyboardBarChanged()
        keyField.inputAccessoryView = page == 1 ? nil : accessoryContainer
        keyField.inputView = page == 1 ? shortcutsInputView : nil
        if keyField.isFirstResponder { keyField.reloadInputViews() }
    }

    /// 在快捷键面板上添加 / 编辑：编辑页要打字，先收起键盘；关掉之后直接回到快捷键面板（先换面板再打开，不会闪一下系统键盘）
    private func editShortcut(_ item: SavedShortcut) {
        let os = session.os
        setKeyboard(false)
        let host = UIHostingController(rootView: ShortcutEditor(
            shortcut: item, os: os,
            save: { changed in ShortcutStore.shared.upsert(changed, for: os) },
            close: { [weak self] in
                self?.dismiss(animated: true) { [weak self] in
                    self?.setInputPage(1)
                    self?.setKeyboard(true)
                }
            }
        ))
        host.overrideUserInterfaceStyle = .dark
        host.isModalInPresentation = true
        present(host, animated: true)
    }

    @objc private func keyboardFrame(_ n: Notification) {
        var h: CGFloat = 0
        if n.name != UIResponder.keyboardWillHideNotification, let f = n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect {
            let local = view.convert(f, from: nil)
            h = max(0, view.bounds.maxY - local.minY)
        }
        if inputPage.selected == 0, h > 0 { systemKeyboardHeight = h }
        if h == keyboardHeight { return }
        let wasVisible = keyboardHeight > 0
        keyboardHeight = h
        let nowVisible = h > 0
        // 打字的时候游戏按键与悬浮鼠标收起，避免挤在键盘上方误触
        game.isHidden = nowVisible
        virtualMouse.isHidden = nowVisible || !ui.virtualMouseOn
        if nowVisible && !wasVisible {
            // 智能焦点避让：若光标位于屏幕下半区，自动微放大并居中到键盘上方可视区
            preKeyboardView = (zoom, offset)
            userAdjustedDuringKeyboard = false
            if gestures.cursorY > 0.5 && session.videoSize != nil {
                zoom = max(zoom, view.bounds.height > view.bounds.width ? 1.4 : 1.25)
                let avail = availableRect()
                let fit = fittedRect()
                let size = CGSize(width: fit.width * zoom, height: fit.height * zoom)
                let cursorInContentX = (gestures.cursorX - 0.5) * size.width
                let cursorInContentY = (gestures.cursorY - 0.5) * size.height
                offset.x = avail.midX - (fit.midX + cursorInContentX)
                offset.y = avail.midY - (fit.midY + cursorInContentY)
                zoomChanged()
            }
        } else if !nowVisible && wasVisible, let prev = preKeyboardView {
            preKeyboardView = nil
            if !userAdjustedDuringKeyboard {
                zoom = prev.zoom
                offset = prev.offset
                zoomChanged()
            }
            userAdjustedDuringKeyboard = false
        }
        UIView.animate(withDuration: 0.25) {
            self.view.setNeedsLayout()
            self.view.layoutIfNeeded()
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !hardwareKeys(presses, true) { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !hardwareKeys(presses, false) { super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !hardwareKeys(presses, false) { super.pressesCancelled(presses, with: event) }
    }

    /// 外接键盘：按物理键发（游戏要按下 / 松开）；长按 Esc 放开锁定的鼠标
    private func hardwareKeys(_ presses: Set<UIPress>, _ down: Bool) -> Bool {
        guard session.phase == .live, !session.viewOnly, !menuOpen else { return false }
        var handled = false
        for p in presses {
            guard let key = p.key, let code = KeyMap.code(hid: key.keyCode.rawValue) else { continue }
            handled = true
            if down {
                if pressed.contains(code) { continue }
                pressed.insert(code)
            } else {
                guard pressed.remove(code) != nil else { continue }
            }
            session.input([Input.key(code, down)])
            if code == "Escape" {
                if down {
                    escDownAt = CACurrentMediaTime()
                } else if let t = escDownAt, CACurrentMediaTime() - t > 0.6, relative {
                    releasePointer()
                }
            }
        }
        return handled
    }

    private func releaseKeys() {
        if !pressed.isEmpty {
            session.input(pressed.map { Input.key($0, false) })
            pressed.removeAll()
        }
    }

    private func releasePointer() {
        session.mouseLock = false
        lockSuspended = true
        gestures.relative = relative
        setNeedsUpdateOfPrefersPointerLocked()
        updateCursorLayer()
    }

    @objc private func resignActive() {
        cancelInput()
        releaseWingLeftHold()
        game.releaseAll()
        releaseKeys()
        session.input([Input.releaseAll()])
    }

    // ───────────────────────────── 鼠标 ─────────────────────────────

    @objc private func mouseConnected(_ n: Notification) {
        if let m = n.object as? GCMouse { setupMouse(m) }
    }

    @objc private func mouseDisconnected(_ n: Notification) {
        mice.removeAll { $0 === n.object as? GCMouse }
        setNeedsUpdateOfPrefersPointerLocked()
    }

    private func setupMouse(_ m: GCMouse) {
        guard !mice.contains(where: { $0 === m }), let input = m.mouseInput else { return }
        mice.append(m)
        input.mouseMovedHandler = { [weak self] _, dx, dy in
            guard let self, self.session.phase == .live, self.relative, !self.menuOpen else { return }
            self.sendDelta(CGFloat(dx), CGFloat(-dy))
        }
        let buttons: [(GCControllerButtonInput?, String)] = [
            (input.leftButton, "left"), (input.rightButton, "right"), (input.middleButton, "middle"),
            (input.auxiliaryButtons?.first, "back"), (input.auxiliaryButtons?.dropFirst().first, "forward"),
        ]
        for (b, name) in buttons {
            b?.pressedChangedHandler = { [weak self] _, _, down in
                guard let self, self.session.phase == .live, !self.session.viewOnly else { return }
                // GCMouse 也会上报点在本机菜单上的按键。按下时决定归属，拖出热区或收起菜单后才松开的也不发给对方。
                if down {
                    guard !self.menuOpen, !self.menuButton.capturesMouse else { return }
                    self.remoteMouseButtons.insert(name)
                    self.lockSuspended = false
                    self.setNeedsUpdateOfPrefersPointerLocked()
                } else if self.remoteMouseButtons.remove(name) == nil { return }
                if !self.relative, let p = self.hoverPoint, let r = self.toRemote(p) { self.session.input([Input.move(r.x, r.y)]) }
                self.session.input([Input.button(name, down)])
            }
        }
        setNeedsUpdateOfPrefersPointerLocked()
    }

    /// 没有 GameController 的鼠标时（例如模拟器）：鼠标按下也是一种触摸
    private func mouseTouch(_ t: UITouch, _ e: UIEvent?, _ phase: UITouch.Phase) {
        let p = t.location(in: view)
        hoverPoint = p
        if !relative, let r = toRemote(p) { session.input([Input.move(r.x, r.y)], now: phase != .moved) }
        updateCursorLayer()
        guard mice.isEmpty, !session.viewOnly else { return }
        switch phase {
        case .began:
            let b = (e?.buttonMask.contains(.secondary) ?? false) ? "right" : "left"
            mouseButtonDown = b
            session.input([Input.button(b, true)])
        case .ended, .cancelled:
            if let b = mouseButtonDown { session.input([Input.button(b, false)]) }
            mouseButtonDown = nil
        default: break
        }
    }

    @objc private func hover(_ g: UIHoverGestureRecognizer) {
        hoverPoint = g.state == .began || g.state == .changed ? g.location(in: view) : nil
        menuButton.hover(at: relative ? nil : hoverPoint)
        if let p = hoverPoint, session.phase == .live, !relative, !session.viewOnly,
           !menuButton.capturesMouse, let r = toRemote(p) {
            session.input([Input.move(r.x, r.y)], now: false)
        }
        updateCursorLayer()
    }

    @objc private func scroll(_ g: UIPanGestureRecognizer) {
        guard session.phase == .live, !session.viewOnly, !menuButton.capturesMouse else { return }
        let t = g.translation(in: view)
        g.setTranslation(.zero, in: view)
        let dir: CGFloat = app.settings.naturalScroll ? 1 : -1
        let gain = Gestures.wheelPerPx * CGFloat(app.settings.scrollSpeed) * dir
        let dx = Int(-t.x * gain), dy = Int(t.y * gain)
        if dx != 0 || dy != 0 { wheel(dx, dy) }
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        session.phase == .live && !session.viewOnly && !session.os.isPhone ? .hidden() : nil
    }

    // ───────────────────────────── 菜单 ─────────────────────────────

    private func openMenu() {
        releaseWingLeftHold()
        game.releaseAll()
        releaseKeys()
        menuButton.menuOpen = true
        let isLandscape = view.bounds.width > view.bounds.height
        let menu = SessionMenu(app: app, session: session, ui: ui, actions: SessionMenuActions(
            closeMenu: { [weak self] in self?.dismissThen() },
            keyboard: { [weak self] in self?.dismissThen { self?.setKeyboard(true) } },
            unlock: !session.os.isPhone && !session.viewOnly ? { [weak self] in self?.dismissThen { self?.openUnlockSheet() } } : nil,
            toggleVirtualMouse: !session.os.isPhone && !session.viewOnly ? { [weak self] in self?.dismissThen { self?.toggleVirtualMouse() } } : nil,
            toggleScrollBar: !session.os.isPhone && !session.viewOnly && !isLandscape ? { [weak self] in self?.dismissThen { self?.toggleEdgeScrollBar() } } : nil,
            togglePiP: SessionPiPController.isSupported ? { [weak self] in self?.dismissThen { self?.togglePiP() } } : nil,
            toggleLoupe: !session.os.isPhone && !session.viewOnly ? { [weak self] in
                guard let self else { return }
                self.app.settings.precisionLoupe.toggle()
                self.app.show(self.app.settings.precisionLoupe ? "已开启精准放大镜" : "已关闭精准放大镜")
            } : nil,
            setZoom: { [weak self] scale in self?.dismissThen { self?.setZoomLevel(scale) } },
            fit: { [weak self] in self?.dismissThen { self?.fitScreen() } },
            rotate: UIDevice.current.userInterfaceIdiom == .phone ? { [weak self] in self?.dismissThen { self?.rotate() } } : nil,
            files: { [weak self] in self?.dismissThen { self?.pickFiles() } },
            photos: !session.viewOnly ? { [weak self] in self?.dismissThen { self?.pickPhotos() } } : nil,
            browseFiles: !session.os.isPhone ? { [weak self] in self?.dismissThen { self?.openRemoteFileBrowser() } } : nil,
            refreshFrame: { [weak self] in
                self?.dismissThen {
                    self?.session.requestKeyframeNow()
                    self?.app.show("已刷新远端画面")
                }
            },
            lockRemote: !session.os.isPhone && !session.viewOnly ? { [weak self] in
                self?.dismissThen {
                    self?.session.lockRemoteScreen()
                    self?.app.show("已发送锁屏指令")
                }
            } : nil,
            mode: { [weak self] m in self?.setMode(m) },
            editGame: { [weak self] l in self?.dismissThen { self?.editGame(l) } },
            tips: { [weak self] in self?.dismissThen { self?.showTips() } },
            disconnect: { [weak self] in self?.dismissThen { self?.close() } },
            minimize: { [weak self] in self?.dismissThen { self?.app.showingSession = false } }
        ))
        presentSheet(menu, detents: [.medium(), .large()])
    }

    private func openQualitySheet() {
        releaseWingLeftHold()
        game.releaseAll()
        releaseKeys()
        menuButton.menuOpen = true
        let page = NavigationStack {
            QualityPage(app: app, session: session)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { [weak self] in self?.dismissThen() } label: {
                            Image(systemName: "xmark")
                        }
                    }
                }
        }
        .preferredColorScheme(.dark)
        presentSheet(page, detents: [.medium(), .large()])
    }

    private func openUnlockSheet() {
        releaseWingLeftHold()
        game.releaseAll()
        releaseKeys()
        menuButton.menuOpen = true
        let sheet = UnlockSheet(app: app, session: session) { [weak self] in
            self?.dismissThen()
        }
        presentSheet(sheet, detents: [.medium(), .large()])
    }

    private func openRemoteFileBrowser() {
        releaseWingLeftHold()
        game.releaseAll()
        releaseKeys()
        menuButton.menuOpen = true
        let sheet = RemoteFileBrowserSheet(app: app, session: session) { [weak self] in
            self?.dismissThen()
        }
        presentSheet(sheet, detents: [.large()])
    }

    private func presentSheet<V: View>(_ rootView: V, detents: [UISheetPresentationController.Detent]) {
        let host = SheetHost(rootView: rootView)
        host.onDisappear = { [weak self] in self?.sheetClosed() }
        defer {
            // 页面已经盖上：画面上进行到一半的操作全部放开，手柄也先停下
            cancelInput()
            virtualMouse.reset()
            edgeScrollStrip.stopFling()
            hoverPoint = nil
            gamepadsChanged()
            updateCursorLayer()
        }
        host.view.backgroundColor = UIColor(Theme.bg)
        host.overrideUserInterfaceStyle = .dark
        // 横屏模式下以右侧半屏侧边抽屉呈现，不遮挡左侧远端桌面，调节画质/分辨率时可实时观察画面变化
        if view.bounds.width > view.bounds.height {
            let drawer = SideDrawerHostController(content: host) { [weak self] in
                self?.sheetClosed()
                if self?.keyField.isFirstResponder == false { self?.becomeFirstResponder() }
            }
            sheet = drawer
            present(drawer, animated: false)
            return
        }
        if let sheet = host.sheetPresentationController {
            sheet.detents = detents
            sheet.prefersGrabberVisible = true
            sheet.prefersScrollingExpandsWhenScrolledToEdge = true
            sheet.preferredCornerRadius = 24
        }
        host.presentationController?.delegate = self
        sheet = host
        present(host, animated: true)
    }

    /// 页面从画面上消失了，不管是按钮、下拉、点空白还是页面自己关的。上面又盖了别的页面时还没关。
    private func sheetClosed() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.menuOpen else { return }
            self.menuButton.menuOpen = false
            self.gamepadsChanged()
            self.updateCursorLayer()
        }
    }

    /// 菜单被拖下去关掉了：键盘焦点回到画面（外接键盘接着能用）
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        sheetClosed()
        if !keyField.isFirstResponder { becomeFirstResponder() }
    }

    private func dismissThen(_ f: @escaping () -> Void = {}) {
        if let drawer = presentedViewController as? SideDrawerHostController {
            drawer.dismissDrawer { [weak self] in
                self?.sheetClosed()
                if self?.keyField.isFirstResponder == false { self?.becomeFirstResponder() }
                f()
            }
        } else if let p = presentedViewController {
            p.dismiss(animated: true) { [weak self] in
                self?.sheetClosed()
                if self?.keyField.isFirstResponder == false { self?.becomeFirstResponder() }
                f()
            }
        } else {
            f()
        }
    }

    private func pickFiles() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = filePickerDelegate
        present(picker, animated: true)
    }

    private func pickPhotos() {
        photoPickerSender.present(from: self) { [weak self] urls in
            guard let self, !urls.isEmpty else { return }
            ClipFiles.offer(urls, to: self.session)
            self.app.show("已发送 \(urls.count) 项相册媒体")
        }
    }

    private lazy var filePickerDelegate = FilePickerDelegate { [weak self] urls in
        guard let self else { return }
        ClipFiles.offer(urls, to: self.session)
    }

    private func editGame(_ layout: GameLayout) {
        game.isHidden = true
        let editor = GameEditor(app: app, original: layout, os: session.os, done: { [weak self] in
            guard let self else { return }
            self.dismiss(animated: true)
            self.game.isHidden = self.keyboardHeight > 0
        })
        let host = UIHostingController(rootView: editor)
        host.modalPresentationStyle = .overFullScreen
        host.view.backgroundColor = .clear
        host.overrideUserInterfaceStyle = .dark
        present(host, animated: true)
    }

    private func showTips() {
        let mode: Gestures.Mode = gestures.mode
        let host = UIHostingController(rootView: GestureTips(mode: mode, os: session.os))
        host.overrideUserInterfaceStyle = .dark
        if let sheet = host.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = true
        }
        present(host, animated: true)
    }

    private func close() {
        guard app.session === session else { return }
        releaseWingLeftHold()
        game.releaseAll()
        releaseKeys()
        app.closeSession()
    }

    private func reconnectSession() {
        guard app.session === session else { return }
        let code = session.code
        let hostKey = session.activeHostKey
        let viewOnly = session.viewOnly
        let ext = session.extensionSize
        let sameAccount = app.cloudDevice(on: session.server, hostKey: hostKey, code: code) != nil
        releaseWingLeftHold()
        game.releaseAll()
        releaseKeys()
        app.selectServer(session.server)
        app.connect(code: code, viewOnly: viewOnly, extensionSize: ext, hostKey: hostKey, sameAccount: sameAccount)
    }
}

/// 键盘附件栏动态高度容器：组合修饰键/拼音组字条出现时自动展开到 80pt，避免裁切顶部提示
private final class AccessoryHostView: UIView {
    var desiredHeight: CGFloat = 52
    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: desiredHeight)
    }
}

/// 远程画面上界面层的状态（SwiftUI 部分观察）
@Observable
final class SessionUIState {
    var hasVideo = false
    /// 菜单里选的操作方式（电脑）：trackpad / touch；nil = 按设置
    var mode: String?
    var effectiveMode = "trackpad"
    var virtualMouseOn = false
    var edgeScrollBarOn = false
    var clipboardPaused = false
    var wingsCollapsed = false
    var wingsIdleTick = 0
    var zoomScale: CGFloat = 1
}

private final class SheetHost<V: View>: UIHostingController<V> {
    var onDisappear: () -> Void = {}
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        onDisappear()
    }
}

/// 横屏黑边几何布局器：
/// 区分真机灵动岛/刘海所在侧与纯平侧，把左右操作栏精确放进左右黑边中；
/// - 展开双翼且未放大时，100% 保证左右操作栏位于两侧黑边内（与预览画面 0 像素重叠）：
///   黑边够宽（如 16:9 / 16:10）时画面 0 像素缩小并微移偏向纯平侧；极宽屏黑边不足时按两翼间净空区微缩适配；
/// - 收起双翼或双指放大时，画面恢复 100% 全屏居中铺满。
struct LandscapeBlackBarLayout: Equatable {
    let videoRect: CGRect
    let leftWingX: CGFloat
    let rightWingX: CGFloat

    static func compute(
        bounds: CGRect,
        videoSize: CGSize?,
        safeArea: UIEdgeInsets,
        orientation: UIInterfaceOrientation,
        wingsActive: Bool,
        wingsCollapsed: Bool,
        showLeftWing: Bool,
        leftWingWidth: CGFloat,
        rightWingWidth: CGFloat,
        zoomed: Bool
    ) -> Self {
        let fullFitted: CGSize = {
            guard let vs = videoSize, vs.width > 0, vs.height > 0 else { return bounds.size }
            let s = min(bounds.width / vs.width, bounds.height / vs.height)
            return CGSize(width: vs.width * s, height: vs.height * s)
        }()

        let rawCutout = max(safeArea.left, safeArea.right)
        let hasCutout = rawCutout > 20
        // 灵动岛实际只占物理边起 ~50pt（safeArea 是对称的 59pt）；刘海机约 38pt；纯平侧仅需 6pt 留白
        let cutoutClearance: CGFloat = !hasCutout ? 6 : (rawCutout >= 52 ? 52 : 40)
        let flatClearance: CGFloat = 6
        // UIInterfaceOrientation.landscapeRight：Home 条在右，灵动岛/刘海在左；landscapeLeft 反之
        let cutoutOnLeft = hasCutout && orientation != .landscapeLeft
        let cutoutOnRight = hasCutout && orientation == .landscapeLeft
        let leftMinX = bounds.minX + (cutoutOnLeft ? cutoutClearance : flatClearance)
        let rightMaxX = bounds.maxX - (cutoutOnRight ? cutoutClearance : flatClearance)
        let innerGap: CGFloat = 4

        if wingsActive && !wingsCollapsed && !zoomed {
            let leftEdge = leftMinX + (showLeftWing ? leftWingWidth + innerGap : 0)
            let rightEdge = rightMaxX - rightWingWidth - innerGap
            let innerWidth = max(1, rightEdge - leftEdge)
            let fittedSize: CGSize = {
                guard let vs = videoSize, vs.width > 0, vs.height > 0 else {
                    return CGSize(width: innerWidth, height: bounds.height)
                }
                let s = min(innerWidth / vs.width, bounds.height / vs.height)
                return CGSize(width: vs.width * s, height: vs.height * s)
            }()
            let videoX = leftEdge + (innerWidth - fittedSize.width) / 2
            let videoY = bounds.midY - fittedSize.height / 2
            let videoRect = CGRect(x: videoX, y: videoY, width: fittedSize.width, height: fittedSize.height)
            let leftUsable = max(leftWingWidth, videoRect.minX - innerGap - leftMinX)
            let leftX = leftMinX + (leftUsable - leftWingWidth) / 2
            let rightBarStart = videoRect.maxX + innerGap
            let rightUsable = max(rightWingWidth, rightMaxX - rightBarStart)
            let rightX = rightBarStart + (rightUsable - rightWingWidth) / 2
            return Self(videoRect: videoRect, leftWingX: leftX, rightWingX: rightX)
        }

        // 收起态或放大态：画面全屏居中，双翼贴物理边缘（灵动岛侧避开开孔，纯平侧贴边）
        let videoRect = CGRect(
            x: bounds.midX - fullFitted.width / 2,
            y: bounds.midY - fullFitted.height / 2,
            width: fullFitted.width,
            height: fullFitted.height
        )
        let leftX = wingsCollapsed ? (cutoutOnLeft ? leftMinX : bounds.minX + 4) : leftMinX
        let rightX = (wingsCollapsed ? (cutoutOnRight ? rightMaxX : bounds.maxX - 4) : rightMaxX) - rightWingWidth
        return Self(videoRect: videoRect, leftWingX: leftX, rightWingX: rightX)
    }
}

/// 纯 UIKit 单例缩放倍率提示胶囊：零 SwiftUI transition 叠影闪动，捏合时原地刷新倍率，停止 2.2 秒后自动平滑淡出，点一下 1:1 复原。
final class ZoomBadgeView: UIControl {
    private let iconView = UIImageView()
    private let scaleLabel = UILabel()
    private let hintLabel = UILabel()
    private let stack = UIStackView()
    private var hideWork: DispatchWorkItem?
    var onReset: (() -> Void)?

    var displayedScaleText: String { scaleLabel.text ?? "" }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        alpha = 0
        backgroundColor = UIColor(Theme.card).withAlphaComponent(0.92)
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        layer.borderColor = UIColor.white.withAlphaComponent(0.22).cgColor
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.45
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: 3)

        let cfg = UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        iconView.image = UIImage(systemName: "magnifyingglass", withConfiguration: cfg)
        iconView.tintColor = UIColor(Theme.c3)
        iconView.isUserInteractionEnabled = false

        scaleLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .bold)
        scaleLabel.textColor = .white
        scaleLabel.isUserInteractionEnabled = false

        hintLabel.text = "点此复原"
        hintLabel.font = .systemFont(ofSize: 11, weight: .medium)
        hintLabel.textColor = UIColor.white.withAlphaComponent(0.78)
        hintLabel.isUserInteractionEnabled = false

        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 6
        stack.isUserInteractionEnabled = false
        stack.addArrangedSubview(iconView)
        stack.addArrangedSubview(scaleLabel)
        stack.addArrangedSubview(hintLabel)
        addSubview(stack)

        addTarget(self, action: #selector(tapped), for: .touchUpInside)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let s = stack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        return CGSize(width: max(124, ceil(s.width) + 24), height: max(32, ceil(s.height) + 14))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
        stack.frame = bounds.insetBy(dx: 12, dy: 7)
    }

    func update(scale: CGFloat) {
        hideWork?.cancel()
        hideWork = nil
        guard scale > 1.05 else {
            layer.removeAllAnimations()
            alpha = 0
            isHidden = true
            return
        }
        scaleLabel.text = String(format: "%.1f×", scale)
        setNeedsLayout()
        if isHidden || alpha < 0.99 {
            isHidden = false
            layer.removeAllAnimations()
            UIView.animate(withDuration: 0.16, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.alpha = 1
            }
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            UIView.animate(withDuration: 0.22, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: {
                self.alpha = 0
            }) { finished in
                if finished && self.alpha < 0.05 {
                    self.isHidden = true
                }
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: work)
    }

    @objc private func tapped() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onReset?()
    }
}

/// 横屏专用右侧半屏滑出抽屉容器：保留左侧实时桌面预览，支持点空白处或从左边缘向右轻扫关闭（不拦截内部滑块和横向滚动）
final class SideDrawerHostController: UIViewController, UIGestureRecognizerDelegate {
    private let contentVC: UIViewController
    private let onDidDismiss: () -> Void
    private let backdrop = UIView()
    private let drawerContainer = UIView()
    private var shown = false

    init(content: UIViewController, onDidDismiss: @escaping () -> Void) {
        self.contentVC = content
        self.onDidDismiss = onDidDismiss
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        overrideUserInterfaceStyle = .dark
    }

    required init?(coder: NSCoder) { fatalError() }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        backdrop.backgroundColor = UIColor.black.withAlphaComponent(0.38)
        backdrop.alpha = 0
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleBackdropTap))
        backdrop.addGestureRecognizer(tap)
        view.addSubview(backdrop)

        drawerContainer.backgroundColor = UIColor(Theme.bg)
        drawerContainer.layer.cornerRadius = 22
        drawerContainer.layer.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
        drawerContainer.layer.borderWidth = 1
        drawerContainer.layer.borderColor = UIColor.white.withAlphaComponent(0.14).cgColor
        drawerContainer.clipsToBounds = true
        view.addSubview(drawerContainer)

        let swipe = UISwipeGestureRecognizer(target: self, action: #selector(handleBackdropTap))
        swipe.direction = .right
        swipe.delegate = self
        drawerContainer.addGestureRecognizer(swipe)

        addChild(contentVC)
        drawerContainer.addSubview(contentVC.view)
        contentVC.didMove(toParent: self)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var v = touch.view
        while let cur = v, cur !== drawerContainer {
            if cur is UISlider { return false }
            if let sv = cur as? UIScrollView, sv.contentSize.width > sv.bounds.width + 4 {
                return false
            }
            v = cur.superview
        }
        let loc = touch.location(in: drawerContainer)
        return loc.x <= 64
    }

    private func drawerWidth(for bounds: CGRect) -> CGFloat {
        if bounds.width <= bounds.height {
            return bounds.width
        }
        return min(max(bounds.width * 0.46, 340), min(440, bounds.width - 56))
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let b = view.bounds
        backdrop.frame = b
        let w = drawerWidth(for: b)
        drawerContainer.layer.cornerRadius = b.width <= b.height ? 0 : 22
        let targetFrame = CGRect(x: b.width - w, y: 0, width: w, height: b.height)
        if shown {
            drawerContainer.frame = targetFrame
        } else {
            drawerContainer.frame = targetFrame.offsetBy(dx: w, dy: 0)
        }
        contentVC.view.frame = drawerContainer.bounds
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !shown else { return }
        shown = true
        let b = view.bounds
        let w = drawerWidth(for: b)
        drawerContainer.frame = CGRect(x: b.width, y: 0, width: w, height: b.height)
        UIView.animate(withDuration: 0.26, delay: 0, usingSpringWithDamping: 0.92, initialSpringVelocity: 0.4) {
            self.backdrop.alpha = 1
            self.drawerContainer.frame = CGRect(x: b.width - w, y: 0, width: w, height: b.height)
        }
    }

    @objc private func handleBackdropTap() {
        dismissDrawer()
    }

    func dismissDrawer(completion: (() -> Void)? = nil) {
        UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseIn]) {
            self.backdrop.alpha = 0
            self.drawerContainer.frame.origin.x = self.view.bounds.width + 8
        } completion: { _ in
            self.dismiss(animated: false) {
                self.onDidDismiss()
                completion?()
            }
        }
    }
}

final class FilePickerDelegate: NSObject, UIDocumentPickerDelegate {
    let picked: ([URL]) -> Void
    init(_ f: @escaping ([URL]) -> Void) { picked = f }
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { picked(urls) }
}

/// 松手后贴到左 / 右边，闲置后收成一条线。细线也可以直接点按、拖动。
final class FloatingMenuButton: UIView {
    var onTap: () -> Void = {}
    var onKeyboard: () -> Void = {}
    /// 双击开关键盘。打开时单击要等一会儿，确认不是双击。
    var doubleTapEnabled = false
    private var pendingTap: Task<Void, Never>?
    /// 这次触摸从细线（而不是展开的圆钮）开始：横着往里滑是打开菜单，不是搬动
    private var fromLine = false
    /// 细线到屏幕物理边缘的距离（横屏的刘海、圆角）。这一段也算热区，不会点到远程画面。
    private var edgeInset: CGFloat = 0
    var menuOpen = false { didSet { resetIdleTimer() } }
    var capturesMouse: Bool { hovered || grab != nil || menuOpen }
    private let icon = UIImageView(image: UIImage(systemName: "circle.grid.2x2.fill"))
    private let gradient = CAGradientLayer()
    private var right = UserDefaults.standard.object(forKey: "menu.right") as? Bool ?? true
    private var yFraction = UserDefaults.standard.object(forKey: "menu.y") as? CGFloat ?? 0.42
    private var area: CGRect = .zero
    private var dragging = false
    private var grab: CGPoint?
    private var hovered = false
    private var collapsed = false
    private var idleTask: Task<Void, Never>?
    static let size: CGFloat = 46
    private static let gap: CGFloat = 6

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: Self.size, height: Self.size))
        gradient.colors = [UIColor(Theme.c1).cgColor, UIColor(Theme.c2).cgColor, UIColor(Theme.c3).cgColor]
        gradient.startPoint = CGPoint(x: 0, y: 0)
        gradient.endPoint = CGPoint(x: 1, y: 1)
        gradient.opacity = 0.92
        layer.addSublayer(gradient)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.4
        layer.shadowRadius = 8
        layer.shadowOffset = CGSize(width: 0, height: 3)
        icon.tintColor = .white
        icon.contentMode = .scaleAspectFit
        addSubview(icon)
        alpha = 0.85
        accessibilityLabel = L.t("menu_more")
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: L.t("menu_swap_edge")) { [weak self] _ in
                guard let self else { return false }
                self.right.toggle()
                UserDefaults.standard.set(self.right, forKey: "menu.right")
                self.layoutIn(self.area)
                self.setNeedsLayout()
                return true
            }
        ]
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isHidden: Bool {
        didSet {
            guard oldValue != isHidden else { return }
            hovered = false
            if isHidden { pendingTap?.cancel(); pendingTap = nil }
            resetIdleTimer()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        resetIdleTimer()
    }

    func hover(at point: CGPoint?) {
        let inside = !isHidden && point.map { frame.contains($0) } == true
        guard inside != hovered else { return }
        hovered = inside
        resetIdleTimer()
    }

    private func resetIdleTimer() {
        idleTask?.cancel()
        guard window != nil, !isHidden else { return }
        setCollapsed(false)
        guard !capturesMouse else { return }
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1800))
            guard !Task.isCancelled else { return }
            self?.setCollapsed(true)
        }
    }

    private func setCollapsed(_ value: Bool) {
        guard collapsed != value else { return }
        collapsed = value
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.16,
                       delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.layoutIn(self.area)
            self.layoutIfNeeded()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width: CGFloat = collapsed ? 6 : Self.size
        let gap = collapsed ? 0 : Self.gap
        let x = right ? bounds.width - edgeInset - gap - width : edgeInset + gap
        gradient.frame = CGRect(x: x, y: 0, width: width, height: Self.size)
        gradient.cornerRadius = width / 2
        icon.frame = CGRect(x: gradient.frame.midX - 10, y: bounds.midY - 10, width: 20, height: 20)
        icon.alpha = collapsed ? 0 : 1
    }

    func layoutIn(_ a: CGRect) {
        area = a
        guard !dragging else { return }
        // 展开时热区仍覆盖原来的细线，指针停在屏幕边缘不会反复开合。
        let screen = superview?.bounds ?? a
        edgeInset = max(0, right ? screen.maxX - a.maxX : a.minX - screen.minX)
        let width = edgeInset + (collapsed ? 24 : Self.size + Self.gap)
        let x = right ? a.maxX + edgeInset - width : a.minX - edgeInset
        let y = a.minY + max(a.height - Self.size, 0) * min(max(yFraction, 0), 1)
        frame = CGRect(x: x, y: y, width: width, height: Self.size)
    }

    override func accessibilityActivate() -> Bool {
        onTap()
        return true
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        idleTask?.cancel()
        fromLine = collapsed
        setCollapsed(false)
        grab = touches.first?.location(in: self)
        dragging = false
        alpha = 1
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touches.first, let sv = superview, let grab else { return }
        let local = t.location(in: self)
        let dx = local.x - grab.x, dy = local.y - grab.y
        if !dragging, hypot(dx, dy) < 10 { return }
        if !dragging, fromLine, abs(dx) > abs(dy) {
            // 起手横着往里滑：打开菜单。先竖着拖再换边仍是搬动。
            guard (right ? -dx : dx) >= 16 else { return }
            self.grab = nil
            alpha = 0.85
            tapped(now: true)
            resetIdleTimer()
            return
        }
        let p = t.location(in: sv)
        dragging = true
        frame.origin = CGPoint(x: p.x - grab.x, y: p.y - grab.y)
    }

    private func tapped(now: Bool = false) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let second = pendingTap != nil
        pendingTap?.cancel()
        pendingTap = nil
        if now || !doubleTapEnabled { return onTap() }
        if second { return onKeyboard() }
        pendingTap = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled, let self else { return }
            self.pendingTap = nil
            self.onTap()
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard grab != nil else { return }
        grab = nil
        alpha = 0.85
        if dragging {
            right = center.x > area.midX
            yFraction = (frame.minY - area.minY) / max(area.height - Self.size, 1)
            UserDefaults.standard.set(right, forKey: "menu.right")
            UserDefaults.standard.set(yFraction, forKey: "menu.y")
            dragging = false
            setNeedsLayout()
            UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.75, initialSpringVelocity: 0.5) { self.layoutIn(self.area) }
        } else {
            tapped()
        }
        resetIdleTimer()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        dragging = false
        grab = nil
        alpha = 0.85
        layoutIn(area)
        resetIdleTimer()
    }
}

/// 把远程画面（UIKit）全屏推出来、收回去（AppModel.showingSession 改了就调用）
@MainActor
enum SessionPresenter {
    /// 设备的左右方向和界面相反。平放或方向未知时，不沿用远程桌面强制的横屏。
    static func homeOrientation(for device: UIDeviceOrientation) -> UIInterfaceOrientationMask {
        switch device {
        case .landscapeLeft: return .landscapeRight
        case .landscapeRight: return .landscapeLeft
        default: return .portrait
        }
    }

    static func sync(_ app: AppModel) {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first,
              let root = window.rootViewController else { return }
        if let current = findSession(root) {
            if app.showingSession, current.session === app.session { return }
            guard !current.isBeingDismissed, let host = current.presentingViewController else { return }
            // 先读手机方向，再收回整个会话（包括它上面的菜单）。仅请求 .all 不会离开横屏。
            let target = current.homeOrientation
            host.dismiss(animated: !app.showingSession) {
                if app.showingSession {
                    // 旧会话退出期间可能已经连上了另一台设备。
                    sync(app)
                } else if let target {
                    root.setNeedsUpdateOfSupportedInterfaceOrientations()
                    window.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { error in
                        Log.warn("Can't restore the home screen orientation: \(error)")
                    }
                }
            }
            return
        }
        guard app.showingSession, let s = app.session else { return }
        var host = root
        while let p = host.presentedViewController { host = p }
        host.present(SessionController(app: app, session: s), animated: true)
    }

    static func findSession(_ root: UIViewController) -> SessionController? {
        var v: UIViewController? = root
        while let c = v {
            if let s = c as? SessionController { return s }
            v = c.presentedViewController
        }
        return nil
    }
}
