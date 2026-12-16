// Isolated Phase 4 iOS/iPadOS 10-bit HDR10 / EDR display support.
// Parses `EXT_COLOR = 200` TLV from Airhand `VideoHeader` and configures `AVSampleBufferDisplayLayer`
// & `CMVideoFormatDescription` color extensions for Apple XDR (BT.2020 + SMPTE ST 2084 PQ).

import AVFoundation
import CoreMedia
import Foundation
import UIKit

public struct VideoColorMeta: Equatable, Sendable {
    public let primaries: UInt8
    public let transfer: UInt8
    public let matrix: UInt8
    public let bitDepth: UInt8
    public let fullRange: Bool

    public var isHDR10: Bool {
        bitDepth >= 10 && (transfer == 16 || transfer == 18)
    }

    /// Parses optional Phase 4 `EXT_COLOR` (type 200, len 4) TLV from a raw Airhand video packet.
    public static func parse(fromPacket data: Data) -> VideoColorMeta? {
        guard data.count >= 24, data[0] == 1 else { return nil }
        let headerLen = Int(data[3])
        guard headerLen >= 24, headerLen <= data.count else { return nil }
        var idx = 24
        while idx + 2 <= headerLen {
            let t = data[idx]
            let l = Int(data[idx + 1])
            let valStart = idx + 2
            let valEnd = valStart + l
            guard valEnd <= headerLen else { break }
            if t == 200 && l == 4 {
                let flags = data[valStart + 3]
                return VideoColorMeta(
                    primaries: data[valStart],
                    transfer: data[valStart + 1],
                    matrix: data[valStart + 2],
                    bitDepth: flags & 0x7F,
                    fullRange: (flags & 0x80) != 0
                )
            }
            idx = valEnd
        }
        return nil
    }
}

public enum HdrDisplaySupport {
    /// Returns the device screen's potential EDR headroom (`> 1.0` on iPhone/iPad Pro XDR displays).
    @MainActor
    public static var potentialEDRHeadroom: CGFloat {
        if #available(iOS 16.0, *) {
            return UIScreen.main.potentialEDRHeadroom
        }
        return 1.0
    }

    /// Builds CoreMedia HEVC format-description color extensions for 10-bit BT.2020 PQ HDR10.
    public static func formatExtensions(for color: VideoColorMeta?) -> CFDictionary? {
        guard let color, color.isHDR10 else { return nil }
        let dict: [CFString: Any] = [
            kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_2020,
            kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020,
        ]
        return dict as CFDictionary
    }

    /// Ensures the iOS `AVSampleBufferDisplayLayer` is configured to prevent tone-clipping on XDR displays.
    @MainActor
    public static func configureLayerForEDR(_ layer: AVSampleBufferDisplayLayer) {
        layer.preventsDisplaySleepDuringVideoPlayback = true
        if #available(iOS 17.0, *) {
            layer.wantsExtendedDynamicRangeContent = potentialEDRHeadroom > 1.0
        }
    }
}
