// Isolated Phase 3 iOS multi-select Photos & Videos picker that exports selected items
// to temporary file URLs ready for `ClipFiles.offer(_:to:)`.

import Foundation
import PhotosUI
import UIKit
import UniformTypeIdentifiers

public final class PhotoPickerSender: NSObject, PHPickerViewControllerDelegate {
    private var onPicked: (([URL]) -> Void)?

    public func present(from presenter: UIViewController, onPicked: @escaping ([URL]) -> Void) {
        self.onPicked = onPicked
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.selectionLimit = 0 // multi-select unlimited
        config.filter = .any(of: [.images, .videos])
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        presenter.present(picker, animated: true)
    }

    public func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard !results.isEmpty else {
            onPicked?([])
            return
        }

        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airhand-photo-send-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []

        for (idx, result) in results.enumerated() {
            let provider = result.itemProvider
            let typeId: String
            if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                typeId = UTType.movie.identifier
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                typeId = UTType.image.identifier
            } else {
                continue
            }

            group.enter()
            provider.loadFileRepresentation(forTypeIdentifier: typeId) { srcURL, _ in
                defer { group.leave() }
                guard let srcURL else { return }
                let ext = srcURL.pathExtension.isEmpty ? (typeId == UTType.movie.identifier ? "mov" : "jpg") : srcURL.pathExtension
                let baseName = srcURL.deletingPathExtension().lastPathComponent
                let dst = stagingDir.appendingPathComponent("\(baseName)-\(idx + 1).\(ext)")
                if (try? FileManager.default.copyItem(at: srcURL, to: dst)) != nil {
                    lock.lock()
                    urls.append(dst)
                    lock.unlock()
                }
            }
        }

        group.notify(queue: .main) { [weak self] in
            self?.onPicked?(urls)
            self?.onPicked = nil
        }
    }
}
