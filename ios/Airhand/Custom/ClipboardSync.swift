// Isolated Phase 3 iOS bidirectional clipboard sync (text + image), foreground auto-sync,
// pause toggle, and one-tap Save to Photos library.

import Foundation
import Photos
import UIKit

public final class IOSClipboardCoordinator {
    public static let maxPngBytes = 32 * 1024 * 1024

    public var isPaused: Bool = false
    public var onSendText: ((String) -> Void)?
    public var onSendImagePng: ((Data) -> Void)?

    private var lastChangeCount: Int = UIPasteboard.general.changeCount
    private var lastAppliedHash: Int = 0
    private var observer: NSObjectProtocol?

    public init() {}

    deinit {
        stopForegroundSync()
    }

    /// Observe `willEnterForegroundNotification` so returning to Airhand auto-syncs the pasteboard.
    public func startForegroundSync() {
        guard observer == nil else { return }
        lastChangeCount = UIPasteboard.general.changeCount
        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.syncLocalToRemoteIfChanged()
        }
    }

    public func stopForegroundSync() {
        if let obs = observer {
            NotificationCenter.default.removeObserver(obs)
            observer = nil
        }
    }

    /// Reads local `UIPasteboard` if `changeCount` advanced and pushes text or PNG image to remote.
    public func syncLocalToRemoteIfChanged() {
        guard !isPaused else {
            lastChangeCount = UIPasteboard.general.changeCount
            return
        }
        let pb = UIPasteboard.general
        guard pb.changeCount != lastChangeCount else { return }
        lastChangeCount = pb.changeCount

        if pb.hasImages, let image = pb.image, let png = Self.encodePngWithinLimit(image) {
            let h = png.hashValue
            if h != lastAppliedHash {
                lastAppliedHash = h
                onSendImagePng?(png)
            }
            return
        }
        if pb.hasStrings, let text = pb.string, !text.isEmpty {
            let h = text.hashValue
            if h != lastAppliedHash {
                lastAppliedHash = h
                onSendText?(text)
            }
        }
    }

    /// Applies an incoming remote PNG image directly onto the iOS system pasteboard.
    public func applyRemoteImage(pngData: Data) {
        guard !isPaused, let image = UIImage(data: pngData) else { return }
        lastAppliedHash = pngData.hashValue
        UIPasteboard.general.image = image
        lastChangeCount = UIPasteboard.general.changeCount
    }

    /// Applies incoming remote text directly onto the iOS system pasteboard.
    public func applyRemoteText(_ text: String) {
        guard !isPaused else { return }
        lastAppliedHash = text.hashValue
        UIPasteboard.general.string = text
        lastChangeCount = UIPasteboard.general.changeCount
    }

    /// Encodes a UIImage to PNG; automatically downscales large screenshots if > 32 MiB.
    public static func encodePngWithinLimit(_ image: UIImage) -> Data? {
        if let raw = image.pngData(), raw.count <= maxPngBytes {
            return raw
        }
        for factor in [CGFloat(0.75), 0.5, 0.35] {
            let newSize = CGSize(
                width: max(1, (image.size.width * factor).rounded()),
                height: max(1, (image.size.height * factor).rounded())
            )
            let renderer = UIGraphicsImageRenderer(size: newSize)
            let resized = renderer.image { _ in
                image.draw(in: CGRect(origin: .zero, size: newSize))
            }
            if let data = resized.pngData(), data.count <= maxPngBytes {
                return data
            }
        }
        return nil
    }

    /// One-tap save of a received image or video file into the iOS Photos library.
    public static func saveMediaToPhotos(fileURL: URL, isVideo: Bool, completion: @escaping (Result<Void, Error>) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    completion(.failure(NSError(domain: "AirhandPhotos", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "Photos add permission not granted"
                    ])))
                }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                if isVideo {
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
                } else {
                    PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: fileURL)
                }
            }) { ok, err in
                DispatchQueue.main.async {
                    if ok {
                        completion(.success(()))
                    } else {
                        completion(.failure(err ?? NSError(domain: "AirhandPhotos", code: 2)))
                    }
                }
            }
        }
    }
}
