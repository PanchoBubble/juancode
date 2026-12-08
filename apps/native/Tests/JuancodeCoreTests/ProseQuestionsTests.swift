import Testing
@testable import JuancodeCore

/// A reply that asks the owner something reaches Needs you; a plain report does not
/// (juancode-245v).
@Suite struct ProseQuestionsTests {
    @Test func listUnderAHeadingIsFoundMidReply() {
        let reply = """
        I made the shortcut change and pushed it to main.

        Questions for you:
        1. Should a folded chain show a dot for every session or only the running ones?
        2. Should chains sit under the assistant chat instead of under the project?

        The questions are also listed in the README.

        I only checked that the app builds.
        """
        #expect(ProseQuestions.extract(reply) == [
            "Should a folded chain show a dot for every session or only the running ones?",
            "Should chains sit under the assistant chat instead of under the project?",
        ])
    }

    @Test func closingQuestionCounts() {
        #expect(ProseQuestions.extract("Done, tests pass.\n\nWant me to push it to main?") == ["Want me to push it to main?"])
    }

    @Test func resultBlockQuestionCountsAndIsNotReadAsProse() {
        let reply = "I need a call on the schema.\n\nRESULT\nstatus: question\nchanged: none"
        #expect(ProseQuestions.extract(reply) == ["I need a call on the schema."])
        #expect(ProseQuestions.extract("Shipped.\n\nRESULT\nstatus: done\nverified: why?") == nil)
    }

    @Test func plainReportAsksNothing() {
        #expect(ProseQuestions.extract("Fixed the bug in foo.swift and pushed 1234abc.") == nil)
        #expect(ProseQuestions.extract("") == nil)
    }
}
