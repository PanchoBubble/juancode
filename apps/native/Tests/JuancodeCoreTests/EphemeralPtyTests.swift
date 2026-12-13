import XCTest
@testable import JuancodeCore

final class EphemeralPtyTests: XCTestCase {
    private func editorName(_ env: [String: String]) -> String {
        (resolveEditorCommand(editorCommandString(env: env)).executable as NSString).lastPathComponent
    }

    func testEditorCommandDefaultsToNvim() {
        XCTAssertEqual(editorName([:]), "nvim")
        XCTAssertTrue(resolveEditorCommand(editorCommandString(env: [:])).args.isEmpty)
    }

    func testEditorCommandSplitsArgs() {
        let (cmd, args) = resolveEditorCommand(editorCommandString(env: ["VISUAL": "code -w"]))
        XCTAssertEqual((cmd as NSString).lastPathComponent, "code")
        XCTAssertEqual(args, ["-w"])
    }

    /// One precedence for every editor path: the documented JUANCODE_EDITOR knob
    /// wins, and $VISUAL/$EDITOR remain the fallbacks under it.
    func testEditorCommandPrecedence() {
        XCTAssertEqual(editorName(["JUANCODE_EDITOR": "vim", "VISUAL": "nano", "EDITOR": "ed"]), "vim")
        XCTAssertEqual(editorName(["VISUAL": "vim", "EDITOR": "nano"]), "vim")
        XCTAssertEqual(editorName(["EDITOR": "nano"]), "nano")
        XCTAssertEqual(editorName([:]), "nvim")
    }
}
