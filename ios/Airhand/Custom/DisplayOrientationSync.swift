// Isolated Phase 3 iOS/iPadOS auto-orientation 1:1 HiDPI virtual display matcher.
// Debounces rotation/split-view resize events by 300ms and emits even physical pixel dimensions.

import Foundation
import UIKit

public struct PhysicalDisplayMatch: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let isLandscape: Bool
    public let scale: CGFloat
}

public final class DisplayOrientationSync {
    public var debounceSeconds: TimeInterval = 0.30
    public var onMatchChanged: ((PhysicalDisplayMatch) -> Void)?

    private var pendingWork: DispatchWorkItem?
    private var lastSent: PhysicalDisplayMatch?

    public init() {}

    /// Call from `viewDidLayoutSubviews` or `viewWillTransition(to:with:)`.
    public func scheduleUpdate(bounds: CGRect, screenScale: CGFloat = UIScreen.main.nativeScale) {
        let match = Self.computeMatch(bounds: bounds, scale: screenScale)
        guard match != lastSent else { return }

        pendingWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lastSent = match
            self.onMatchChanged?(match)
        }
        pendingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + debounceSeconds, execute: work)
    }

    public func reset() {
        pendingWork?.cancel()
        pendingWork = nil
        lastSent = nil
    }

    /// Computes even-aligned physical pixel dimensions clamped to Airhand's valid display range.
    public static func computeMatch(bounds: CGRect, scale: CGFloat) -> PhysicalDisplayMatch {
        let s = max(1.0, scale)
        let rawW = Int((bounds.width * s).rounded())
        let rawH = Int((bounds.height * s).rounded())
        let evenW = max(320, min(5120, rawW & ~1))
        let evenH = max(320, min(5120, rawH & ~1))
        return PhysicalDisplayMatch(
            width: evenW,
            height: evenH,
            isLandscape: evenW >= evenH,
            scale: s
        )
    }
}
