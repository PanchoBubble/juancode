import AppKit
import Testing
@testable import JuancodeApp

@Suite struct DesignCanvasTests {
    private let page = DesignCanvasPage(base: URL(string: "http://127.0.0.1:4281")!)

    @Test func onlyTheSidecarsCanvasPageMayLoadAndOnlyInTheMainFrame() {
        let url = page.url(doc: "/tmp/a b+c&d.fig", frame: "1:2")
        #expect(page.allows(url, mainFrame: true))
        #expect(!page.allows(url, mainFrame: false))
        for other in ["https://example.com/designs/canvas/", "http://127.0.0.1:4280/designs/canvas/",
                      "https://127.0.0.1:4281/designs/canvas/", "http://127.0.0.1:4281/api/designs/fonts",
                      "http://127.0.0.1:4281/designs/canvas/../../chat", "about:blank", "file:///tmp/x.html"] {
            #expect(!page.allows(URL(string: other), mainFrame: true), "\(other)")
        }
        // The page reads it with URLSearchParams, where a bare "+" is a space.
        #expect(url.query(percentEncoded: true) == "path=/tmp/a%20b%2Bc%26d.fig&frame=1:2")
    }

    @Test func eachWebViewMayLoadOnlyItsOwnPage() {
        let architecture = DesignCanvasPage.architecture(base: page.base)
        let url = architecture.url(doc: "/tmp/architecture/a/model.c4", frame: "")
        #expect(url.path == "/architecture/canvas")
        #expect(architecture.allows(url, mainFrame: true))
        #expect(!page.allows(url, mainFrame: true))
        #expect(!architecture.allows(page.url(doc: "/tmp/a.fig", frame: ""), mainFrame: true))
    }

    /// The page's messages (apps/design-canvas/src/marks.ts): a new pin must not be lost in decoding.
    @Test func aPinFromThePageDecodes() {
        let at: [String: Any] = ["x": 3.0, "y": 4.0]
        let pin: [String: Any] = ["frame": "1:2", "x": 10.0, "y": 20.0, "width": 0.0, "height": 0.0, "nodes": ["1:3"]]
        #expect(DesignCanvasEvent(["pin": pin, "at": at])
            == .pin(frame: "1:2", x: 10, y: 20, width: 0, height: 0, nodes: ["1:3"], at: CGPoint(x: 3, y: 4)))
        #expect(DesignCanvasEvent(["open": "c1", "at": at]) == .open(id: "c1", at: CGPoint(x: 3, y: 4)))
        #expect(DesignCanvasEvent(["busy": true]) == nil)
    }

    @Test func canvasKeysGoAheadOfTheAppsOwn() {
        func route(_ code: UInt16, _ c: String, _ m: NSEvent.ModifierFlags = [], busy: Bool = false) -> DesignCanvasKeys.Route {
            DesignCanvasKeys.route(keyCode: code, characters: c, modifiers: m, busy: busy)
        }
        #expect(route(6, "z", .command) == .page)
        #expect(route(6, "Z", [.command, .shift]) == .page)
        #expect(route(53, "\u{1b}", busy: true) == .page)
        #expect(route(53, "\u{1b}") == .close)
        #expect(route(124, "\u{F703}", [.function, .numericPad]) == .canvas) // nudges, not the next state
        #expect(route(29, "0", .command) == .fit)
        #expect(route(13, "w", .command) == .app)
        #expect(route(3, "f", .control) == .app)
    }
}
