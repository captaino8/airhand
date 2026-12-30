import AVFoundation
import AVKit
import CoreMedia
import UIKit

/// 原生系统画中画（PiP）小窗控制器：直接复用 `AVSampleBufferDisplayLayer`，零拷贝、退后台持续监看远端画面。
final class SessionPiPController: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    static var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    private var pip: AVPictureInPictureController?
    private weak var displayLayer: AVSampleBufferDisplayLayer?
    private(set) var isActive = false

    var onStateChanged: ((Bool) -> Void)?
    var onRestore: ((@escaping (Bool) -> Void) -> Void)?

    var autoStartFromInline: Bool = false {
        didSet {
            pip?.canStartPictureInPictureAutomaticallyFromInline = autoStartFromInline
        }
    }

    init(displayLayer: AVSampleBufferDisplayLayer) {
        self.displayLayer = displayLayer
        super.init()
        guard Self.isSupported else { return }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.requiresLinearPlayback = true
        pip = controller
    }

    var isPossible: Bool {
        pip?.isPictureInPicturePossible == true
    }

    func start() -> Bool {
        guard let pip, Self.isSupported else { return false }
        prepareAudioSession()
        if pip.isPictureInPictureActive { return true }
        pip.startPictureInPicture()
        return true
    }

    func stop() {
        guard let pip, pip.isPictureInPictureActive else { return }
        pip.stopPictureInPicture()
    }

    func prepareAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            Log.warn("PiP audio session activation failed: \(error)")
        }
    }

    // MARK: - AVPictureInPictureControllerDelegate

    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        prepareAudioSession()
        isActive = true
        onStateChanged?(true)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        isActive = false
        onStateChanged?(false)
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        Log.warn("PiP failed to start: \(error)")
        isActive = false
        onStateChanged?(false)
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        if let onRestore {
            onRestore(completionHandler)
        } else {
            completionHandler(true)
        }
    }

    // MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {}

    func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        false
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime) async {}
}

/// 硬件零拷贝精准放大镜（2.4×）：复现实时视频流并在手指上方悬浮放大圆镜 + 十字准星，方便小屏精准点击与框选。
final class PrecisionLoupeView: UIView {
    static let diameter: CGFloat = 114
    static let magnification: CGFloat = 2.4

    private let contentHost = UIView()
    let displayLayer = AVSampleBufferDisplayLayer()
    private let crosshairH = UIView()
    private let crosshairV = UIView()
    private let centerDot = UIView()

    override init(frame: CGRect) {
        let size = CGRect(x: 0, y: 0, width: Self.diameter, height: Self.diameter)
        super.init(frame: size)
        isUserInteractionEnabled = false
        isHidden = true
        backgroundColor = .black
        layer.cornerRadius = Self.diameter / 2
        layer.borderWidth = 2.5
        layer.borderColor = UIColor.white.withAlphaComponent(0.88).cgColor
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.65
        layer.shadowRadius = 12
        layer.shadowOffset = CGSize(width: 0, height: 4)

        contentHost.frame = bounds
        contentHost.clipsToBounds = true
        contentHost.layer.cornerRadius = Self.diameter / 2
        addSubview(contentHost)

        displayLayer.videoGravity = .resize
        contentHost.layer.addSublayer(displayLayer)

        for bar in [crosshairH, crosshairV] {
            bar.backgroundColor = UIColor.white.withAlphaComponent(0.75)
            bar.layer.shadowColor = UIColor.black.cgColor
            bar.layer.shadowOpacity = 0.9
            bar.layer.shadowRadius = 1.5
            bar.layer.shadowOffset = .zero
            addSubview(bar)
        }
        crosshairH.frame = CGRect(x: Self.diameter / 2 - 9, y: Self.diameter / 2 - 0.75, width: 18, height: 1.5)
        crosshairV.frame = CGRect(x: Self.diameter / 2 - 0.75, y: Self.diameter / 2 - 9, width: 1.5, height: 18)

        centerDot.frame = CGRect(x: Self.diameter / 2 - 2.5, y: Self.diameter / 2 - 2.5, width: 5, height: 5)
        centerDot.layer.cornerRadius = 2.5
        centerDot.backgroundColor = UIColor(Theme.c3)
        centerDot.layer.borderWidth = 1
        centerDot.layer.borderColor = UIColor.black.cgColor
        addSubview(centerDot)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// 更新放大镜悬浮位置与内部视频切片坐标（`point` 为手指在父视图中的位置，`contentRect` 为当前画面显示区域）
    func update(at point: CGPoint, contentRect: CGRect, in container: CGRect) {
        guard contentRect.width > 1, contentRect.height > 1 else {
            isHidden = true
            return
        }
        let nx = min(max((point.x - contentRect.minX) / contentRect.width, 0), 1)
        let ny = min(max((point.y - contentRect.minY) / contentRect.height, 0), 1)

        // 优先悬浮在手指正上方 88pt，若贴近屏幕顶部则自动翻到手指下方，避免被裁切
        let radius = Self.diameter / 2
        let margin: CGFloat = 10
        var cx = min(max(container.minX + radius + margin, point.x), container.maxX - radius - margin)
        var cy = point.y - 88
        if cy - radius < container.minY + margin {
            cy = min(container.maxY - radius - margin, point.y + 88)
        }
        cx = min(max(container.minX + radius + margin, cx), container.maxX - radius - margin)
        center = CGPoint(x: cx, y: cy)

        let scaledW = contentRect.width * Self.magnification
        let scaledH = contentRect.height * Self.magnification
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = CGRect(
            x: radius - nx * scaledW,
            y: radius - ny * scaledH,
            width: scaledW,
            height: scaledH
        )
        CATransaction.commit()
        isHidden = false
    }
}
