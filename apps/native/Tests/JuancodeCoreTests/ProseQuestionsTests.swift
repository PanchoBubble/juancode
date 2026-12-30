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
        #expect(ProseQuestions.extract(reply)?.map(\.text) == [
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
        #expect(ProseQuestions.extract("Done, tests pass.\n\nWant me to push it to main?")?.map(\.text) == ["Want me to push it to main?"])
    }

    @Test func resultBlockQuestionCountsAndIsNotReadAsProse() {
        let reply = "I need a call on the schema.\n\nRESULT\nstatus: question\nchanged: none"
        #expect(ProseQuestions.extract(reply)?.map(\.text) == ["I need a call on the schema."])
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
        #expect(ProseQuestions.extract(reply)?.map(\.text) == ["Are the uncommitted edits in luma-adobe-panel yours?"])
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

    @Test func blankLinesWrappingAndNestedOptionsStayWithTheirQuestion() throws {
        let reply = """
        Pushed.

        Questions for you:

        2. **Cache: where should it live?** Today it is in memory
        and is lost on restart.
           - **On disk (recommended):** survives a restart.
           - **In memory:** nothing changes.

        3. Which name should the flag get, given
        that "fast" is taken?
           a) quick
           b) turbo (my pick)

        Not checked: the Linux build.

        RESULT
        status: question
        """
        let questions = try #require(ProseQuestions.extract(reply))
        #expect(questions.map(\.text) == ["Cache: where should it live?",
                                         "Which name should the flag get, given that \"fast\" is taken?"])
        #expect(questions[0].context == "Today it is in memory and is lost on restart.")
        #expect(questions[0].options.map(\.label) == ["On disk", "In memory"])
        #expect(questions[0].options[0].detail == "survives a restart.")
        #expect(questions[0].recommended == 0)
        #expect(questions[1].options.map(\.label) == ["a) quick", "b) turbo"])
        #expect(questions[1].recommended == 1)
        #expect(ProseQuestions.combine(["On disk", "b) turbo"], numbers: questions.map(\.number)) == "2. On disk\n3. b) turbo")
    }

    @Test func listAfterResultWithOneLeadQuestionBecomesItsOptions() throws {
        let reply = """
        RESULT
        status: question

        Questions for you:

        What should happen to the importer?
        - **Ship it (my pick):** I push to main.
        - **Hold:** nothing is pushed.

        Not checked: large files.
        """
        let question = try #require(ProseQuestions.extract(reply)?.first)
        #expect(question.text == "What should happen to the importer?")
        #expect(question.options.map(\.label) == ["Ship it", "Hold"])
        #expect(question.recommended == 0)
    }

    @Test func optionsBeforeAClosingQuestionAreKept() throws {
        let question = try #require(ProseQuestions.extract("""
        There are two ways to fix the importer:

        1. Rewrite the reader.
        2. Patch the offset.

        Which do you prefer?
        """)?.first)
        #expect(question.options.map(\.label) == ["Rewrite the reader.", "Patch the offset."])
        #expect(question.context == "There are two ways to fix the importer:")
        // A report list before a yes/no question is not a set of choices.
        let report = ProseQuestions.extract("- Fixed the reader.\n- Added a test.\n\nWant me to push?")
        #expect(report?.first?.options == [])
    }

    @Test func unclearSectionIsShownWhole() {
        let reply = "Questions for you:\n- the schema\n- the port"
        #expect(ProseQuestions.extract(reply)?.map(\.text) == ["- the schema\n- the port"])
    }

    @Test func codeAndRhetoricalQuestionsAskNothing() {
        #expect(ProseQuestions.extract("Fixed.\n\n```\nQuestions for you:\n1. ok?\nwhat?\n```") == nil)
        #expect(ProseQuestions.extract("Why did it fail?\n\nThe cache was stale. Fixed.") == nil)
    }
}
