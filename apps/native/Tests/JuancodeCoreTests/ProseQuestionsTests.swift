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

    /// Several questions go back as ONE reply, numbered by the question each answers.
    @Test func answersCombineIntoOneNumberedReply() {
        #expect(ProseQuestions.answer(option: "Something's off", note: " chips wrap ") == "Something's off — chips wrap")
        #expect(ProseQuestions.answer(option: nil, note: "later") == "later")
        #expect(ProseQuestions.combine(["  yes "]) == "yes")
        #expect(ProseQuestions.combine(["A", "", "C"]) == "1. A\n3. C")
    }

    @Test func closingQuestionCounts() {
        #expect(ProseQuestions.extract("Done, tests pass.\n\nWant me to push it to main?") == ["Want me to push it to main?"])
    }

    @Test func resultBlockQuestionCountsAndIsNotReadAsProse() {
        let reply = "I need a call on the schema.\n\nRESULT\nstatus: question\nchanged: none"
        #expect(ProseQuestions.extract(reply) == ["I need a call on the schema."])
        #expect(ProseQuestions.extract("Shipped.\n\nRESULT\nstatus: done\nverified: why?") == nil)
    }

    /// The list after the RESULT block is the question, not the reply's opening line.
    @Test func headingAfterResultBlockIsFound() {
        let reply = """
        This is the same blocked result I reported a moment ago.

        RESULT
        status: question
        changed: chain summary updated

        Questions for you:
        1. Are the uncommitted edits in luma-adobe-panel yours?
        """
        #expect(ProseQuestions.extract(reply) == ["Are the uncommitted edits in luma-adobe-panel yours?"])
    }

    @Test func yesNoQuestionGetsYesNoOptions() {
        #expect(ProseQuestions.yesNoOptions("Are the edits yours? Once committed, I'll merge or rebase.") == ["Yes", "No"])
        #expect(ProseQuestions.yesNoOptions("Should it merge now or wait?") == [])
        #expect(ProseQuestions.yesNoOptions("Which branch should it use?") == [])
        #expect(ProseQuestions.yesNoOptions("I need a call on the schema.") == [])
    }

    @Test func plainReportAsksNothing() {
        #expect(ProseQuestions.extract("Fixed the bug in foo.swift and pushed 1234abc.") == nil)
        #expect(ProseQuestions.extract("") == nil)
    }
}
