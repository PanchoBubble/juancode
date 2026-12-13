import AppKit
import SwiftTerm
import Testing
@testable import JuancodeApp

/// juancode-l4im.49: a terminal another view covers (the Sessions view under the map)
/// is still in AppKit's drag routing; a file dropped on the cover must type nothing.
@MainActor @Suite struct TerminalDropCoverTests {
    @Test func coveredTerminalRefusesFileDrops() {
        let host = TerminalHostView(terminal: TerminalView(frame: CGRect(x: 0, y: 0, width: 200, height: 100)))
        var typed: [String] = []
        host.onDrop = { typed.append($0) }
        let drag = FileDrag(URL(fileURLWithPath: "/tmp/shot.png"))

        host.dropsAllowed = false
        #expect(host.draggingEntered(drag) == [])
        #expect(!host.performDragOperation(drag))
        #expect(typed.isEmpty)

        host.dropsAllowed = true
        #expect(host.draggingEntered(drag) == .copy)
        #expect(host.performDragOperation(drag))
        #expect(typed == ["/tmp/shot.png "])
    }
}

@MainActor private final class FileDrag: NSObject, @MainActor NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    init(_ url: URL) {
        draggingPasteboard = NSPasteboard(name: NSPasteboard.Name("TerminalDropCoverTests-\(UUID())"))
        draggingPasteboard.clearContents()
        draggingPasteboard.writeObjects([url as NSURL])
    }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 0 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?,
                                classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func resetSpringLoading() {}
}
