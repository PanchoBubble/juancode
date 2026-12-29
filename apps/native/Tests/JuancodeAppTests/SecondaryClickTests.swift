import AppKit
import XCTest
@testable import JuancodeApp

@MainActor final class SecondaryClickTests: XCTestCase {
    /// Stacked tiles: only the one under the pointer may claim a right-click.
    func testPointOutsideBoundsIsNotClaimed() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 56, height: 200),
                              styleMask: .borderless, backing: .buffered, defer: true)
        let tile = SecondaryClick.Catcher(frame: NSRect(x: 0, y: 100, width: 56, height: 54))
        window.contentView?.addSubview(tile)

        XCTAssertTrue(tile.claims(NSPoint(x: 28, y: 120)))
        XCTAssertFalse(tile.claims(NSPoint(x: 28, y: 60)), "the tile below")
        XCTAssertFalse(tile.claims(NSPoint(x: 28, y: 180)), "the tile above")
    }
}
