// Isolated Phase 3 iPadOS Magic Keyboard / Bluetooth mouse polish & KeyBar pinned macros.

import Foundation
import CoreGraphics

public struct PinnedMacro: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public var label: String
    /// DOM-style key codes sent in chord order (e.g. `["MetaLeft", "Tab"]`).
    public var codes: [String]

    public init(id: String = UUID().uuidString, label: String, codes: [String]) {
        self.id = id
        self.label = label
        self.codes = codes
    }
}

public enum IPadInputPolish {
    private static let macrosKey = "airhand.custom.pinnedMacros.v1"

    /// Default pinned macros tailored for Mac & Windows remote sessions on iPad/iPhone KeyBar.
    public static let defaultMacros: [PinnedMacro] = [
        PinnedMacro(id: "cmd-tab", label: "⌘Tab", codes: ["MetaLeft", "Tab"]),
        PinnedMacro(id: "cmd-space", label: "⌘Space", codes: ["MetaLeft", "Space"]),
        PinnedMacro(id: "esc", label: "Esc", codes: ["Escape"]),
        PinnedMacro(id: "cmd-c", label: "⌘C", codes: ["MetaLeft", "KeyC"]),
        PinnedMacro(id: "cmd-v", label: "⌘V", codes: ["MetaLeft", "KeyV"]),
        PinnedMacro(id: "ctrl-c", label: "⌃C", codes: ["ControlLeft", "KeyC"]),
        PinnedMacro(id: "ctrl-alt-del", label: "Ctrl+Alt+Del", codes: ["ControlLeft", "AltLeft", "Delete"]),
    ]

    public static func loadPinnedMacros() -> [PinnedMacro] {
        guard let data = UserDefaults.standard.data(forKey: macrosKey),
              let decoded = try? JSONDecoder().decode([PinnedMacro].self, from: data),
              !decoded.isEmpty else {
            return defaultMacros
        }
        return decoded
    }

    public static func savePinnedMacros(_ macros: [PinnedMacro]) {
        if let data = try? JSONEncoder().encode(macros) {
            UserDefaults.standard.set(data, forKey: macrosKey)
        }
    }

    /// Maps Bluetooth mouse side buttons (GCMouse auxiliary buttons) to Airhand protocol button names.
    public static func mapSideButton(index: Int) -> String? {
        switch index {
        case 3: return "back"
        case 4: return "forward"
        default: return nil
        }
    }

    /// Scales trackpad/mouse scroll deltas smoothly for 120Hz ProMotion iPads while keeping natural feel.
    public static func smoothScrollDelta(rawX: CGFloat, rawY: CGFloat, isProMotion: Bool, sensitivity: CGFloat = 1.0) -> (dx: Int, dy: Int) {
        let factor: CGFloat = (isProMotion ? 1.15 : 1.0) * sensitivity
        let dx = Int((rawX * factor).rounded())
        let dy = Int((rawY * factor).rounded())
        return (dx, dy)
    }

    /// Clamps relative mouse delta spikes when pointer lock re-centers near screen edges.
    public static func clampedMouseDelta(dx: CGFloat, dy: CGFloat, maxStep: CGFloat = 240) -> (Int, Int) {
        let cx = max(-maxStep, min(maxStep, dx))
        let cy = max(-maxStep, min(maxStep, dy))
        return (Int(cx.rounded()), Int(cy.rounded()))
    }
}
