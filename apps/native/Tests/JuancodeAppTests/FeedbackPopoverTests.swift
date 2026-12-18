import AppKit
import Testing
@testable import JuancodeApp

@Suite(.serialized)
@MainActor
struct FeedbackPopoverTests {
    @Test(arguments: [false, true])
    func dismissalPolicy(requiresExplicitDismissal: Bool) {
        let view = PopoverFirstClickFix.KeyOnAttachView()
        view.survivesAppSwitch = true
        view.requiresExplicitDismissal = requiresExplicitDismissal
        let controller = NSViewController()
        controller.view = view
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let popover = NSPopover()
        popover.contentViewController = controller
        NotificationCenter.default.post(name: NSPopover.didShowNotification, object: popover)
        #expect(popover.behavior == (requiresExplicitDismissal ? .applicationDefined : .semitransient))
        // Focus changes and modal windows have no automatic dismissal behavior.
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        #expect(popover.behavior == (requiresExplicitDismissal ? .applicationDefined : .semitransient))
    }
}
