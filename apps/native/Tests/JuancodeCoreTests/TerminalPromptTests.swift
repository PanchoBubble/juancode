import XCTest
@testable import JuancodeCore

/// Screens captured from Claude Code 2.1.358, Codex 0.180.0 and OpenCode 2.2.1.
final class TerminalPromptTests: XCTestCase {
    private let claudePermission = """
    ⏺ Creating the empty probe file
      ⎿  $ touch /tmp/zz-probe

    ────────────────────────────────────────────────────────────
     Bash command
     Create the empty probe file

    ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
     touch /tmp/zz-probe
    ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌

     Do you want to proceed?
     ❯ 1. Yes
       2. Yes, and always allow access to /tmp from this project
       3. No

     tab to amend · esc to cancel

    """

    private let claudeAsk = """
    ────────────────────────────────────────────────────────────
    ←  ☐ Color  ☐ Size  ✔ Submit  →

      Which color do you prefer?
      ❯ 1. Red (warm) (Recommended)
           Use the warm red option.
        2. Green (cool)
           Use the cool green option.
        3. Type something.
    ────────────────────────────────────────────────────────────
        4. Chat about this

      Enter to select · ↑/↓ to navigate · Esc to cancel
    """

    func testReadsClaudePermissionPrompt() {
        let prompt = TerminalPrompt.parse(claudePermission)
        XCTAssertEqual(prompt?.commandLine, "$ touch /tmp/zz-probe")
        XCTAssertEqual(prompt?.question.text, "Do you want to proceed?")
        XCTAssertEqual(prompt?.question.context, "Bash command\nCreate the empty probe file\ntouch /tmp/zz-probe")
        XCTAssertEqual(prompt?.question.options.map(\.label),
                       ["Yes", "Yes, and always allow access to /tmp from this project", "No"])
        XCTAssertEqual(prompt?.keys, ["1", "2", "3"])
    }

    func testReadsClaudeAskUserQuestionWithoutTextFieldRows() {
        let prompt = TerminalPrompt.parse(claudeAsk)
        XCTAssertNil(prompt?.commandLine)
        XCTAssertEqual(prompt?.question.text, "Which color do you prefer?")
        XCTAssertEqual(prompt?.question.context, "")
        XCTAssertEqual(prompt?.question.options.map(\.label), ["Red (warm)", "Green (cool)"])
        XCTAssertEqual(prompt?.question.options.first?.detail, "Use the warm red option.")
        XCTAssertEqual(prompt?.question.recommended, 0)
        XCTAssertEqual(prompt?.keys, ["1", "2"])
    }

    func testSingleQuestionHeaderIsNotContext() {
        let single = claudeAsk.replacingOccurrences(of: "←  ☐ Color  ☐ Size  ✔ Submit  →", with: "  Ask · Color")
        XCTAssertEqual(TerminalPrompt.parse(single)?.question.context, "")
    }

    func testReadsCodexApproval() {
        let prompt = TerminalPrompt.parse("""
        › Run exactly this: touch /tmp/zz

          Would you like to run the following command?

          Environment: local

          Reason: Do you want to allow this exact touch command?

          $ touch /tmp/zz

        › 1. Yes, proceed (y)
          2. No, and tell Codex what to do differently (esc)

          Press enter to confirm or esc to cancel
        """)
        XCTAssertEqual(prompt?.question.text, "Would you like to run the following command?")
        XCTAssertEqual(prompt?.question.context.hasSuffix("$ touch /tmp/zz"), true)
        XCTAssertEqual(prompt?.commandLine, "$ touch /tmp/zz")
        XCTAssertEqual(prompt?.keys, ["1", "2"])
    }

    func testReadsOpenCodeQuestionAndPermission() {
        let question = TerminalPrompt.parse("""
          ┃  Questions
          ┃
          ┃  Which color do you prefer?
          ┃
          ┃  1. Red (warm)
          ┃     warm
          ┃  2. Green (cool)
          ┃     cool
          ┃  3. Type your own answer
          ┃
          ┃  ↑↓ select  enter submit  esc dismiss
          ┃
        """)
        XCTAssertEqual(question?.question.text, "Which color do you prefer?")
        XCTAssertEqual(question?.keys, ["1", "2"])

        let permission = TerminalPrompt.parse("""
          ┃  △ Permission required
          ┃
          ┃  $ touch zz-oc
          ┃
          ┃   Allow once   Always allow   Reject        ctrl+f fullscreen  ⇆ select  enter confirm
        """)
        XCTAssertEqual(permission?.question.context, "$ touch zz-oc")
        XCTAssertEqual(permission?.commandLine, "$ touch zz-oc")
        XCTAssertEqual(permission?.question.options.map(\.label), ["Allow once", "Always allow", "Reject"])
        XCTAssertEqual(permission?.keys, [])
    }

    func testNoPromptFromProseListsOrAnIdleComposer() {
        XCTAssertNil(TerminalPrompt.parse("Options:\n1. Retry\n2. Stop\n\n❯ \n  ? for shortcuts"))
    }

    func testChangedPromptGetsNoKey() throws {
        let shown = try XCTUnwrap(TerminalPrompt.parse(claudePermission))
        XCTAssertEqual(TerminalPrompt.key(for: 0, shown: shown, screen: claudePermission), "1")
        // Moving the cursor is the same prompt.
        let moved = claudePermission.replacingOccurrences(of: "❯ 1.", with: "  1.")
            .replacingOccurrences(of: "  3. No", with: "❯ 3. No")
        XCTAssertEqual(TerminalPrompt.key(for: 0, shown: shown, screen: moved), "1")
        // Same choices, another command; another prompt; no prompt.
        let other = claudePermission.replacingOccurrences(of: "zz-probe", with: "other")
        XCTAssertNil(TerminalPrompt.key(for: 0, shown: shown, screen: other))
        XCTAssertNil(TerminalPrompt.key(for: 0, shown: shown, screen: claudeAsk))
        XCTAssertNil(TerminalPrompt.key(for: 0, shown: shown, screen: "❯ "))
    }

    private func countdown(_ time: String, path: String = "$TMP/x") -> String {
        """
        ────────────────────────────────────────────────────────────
         Bash command

         rm -rf \(path)

         Dangerous rm operation on possibly-empty variable path: \(path)
         ⚠ Claude Code will automatically block this request in \(time), to avoid
         holding up an unattended session

         Do you want to proceed?
         ❯ 1. Yes
           2. No

         tab to amend · esc to cancel
        """
    }

    func testCountdownDoesNotChangeThePrompt() throws {
        let shown = try XCTUnwrap(TerminalPrompt.parse(countdown("1:55")))
        XCTAssertEqual(shown.commandLine, "$ rm -rf $TMP/x")
        XCTAssertEqual(shown.question.context,
                       "Bash command\nrm -rf $TMP/x\nDangerous rm operation on possibly-empty variable path: $TMP/x")
        // Narrower terminals wrap the countdown anywhere, even inside its last words.
        let wrapped = countdown("1:54")
            .replacingOccurrences(of: "block this", with: "block\n this")
            .replacingOccurrences(of: "unattended session", with: "unattended\n session")
        for screen in [countdown("0:09"), wrapped] {
            XCTAssertEqual(TerminalPrompt.parse(screen), shown)
            XCTAssertEqual(TerminalPrompt.key(for: 0, shown: shown, screen: screen), "1")
        }
        XCTAssertNil(TerminalPrompt.key(for: 0, shown: shown, screen: countdown("1:55", path: "$TMP/y")))
    }
}
