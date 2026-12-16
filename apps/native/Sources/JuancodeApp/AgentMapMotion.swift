import Foundation
import JuancodeCore
import SwiftUI

enum PebbleMotion {
    /// States whose pebble loops while visible, with no hover or selection needed.
    static func loops(_ s: MapState) -> Bool {
        s == .working || s == .needsYou || s == .starting || s == .stalled
    }
}

/// Discrete panel state driving animated transitions on the Agents at work map
/// (open/close session or right panel, beside push, Work/Focus toggle). Dragged widths
/// and window resizes are excluded so active drags and window resizes stay 1:1 immediate.
struct AgentMapPanelMotion: Equatable {
    static let duration: TimeInterval = 0.22
    /// Wait just past `duration` before releasing `deferResize` so the terminal applies
    /// its final bounds once at rest rather than per animation frame.
    static let settleDelayMs = 250
    /// LayoutTransitionGate window spanning the slide and expiring before `settleDelayMs`,
    /// so releasing `deferResize` applies one immediate fit + resize without a second gate delay.
    static let gateDurationMs = 230

    var sessionOpen: Bool
    var tab: MapPanelTab?
    var panelWidth: AgentMapPanelWidth
    /// The tucked edge tabs, so a tuck, resume or dismiss slides them in and out.
    var tucked: [String] = []

    static func animation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: duration)
    }

    /// True when changing from `previous` to `self` resizes an already-mounted session panel
    /// (opening/closing a beside panel or toggling Work/Focus), so the embedded terminal
    /// defers PTY resize until the animation settles instead of spamming SIGWINCH.
    func defersTerminalResize(from previous: AgentMapPanelMotion?, reduceMotion: Bool) -> Bool {
        guard !reduceMotion, sessionOpen, let previous, previous.sessionOpen else { return false }
        var settled = previous
        settled.tucked = tucked
        return settled != self
    }
}
