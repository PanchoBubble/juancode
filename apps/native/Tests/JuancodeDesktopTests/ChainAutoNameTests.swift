import Testing
@testable import JuancodeDesktop

@Suite struct ChainAutoNameTests {
    @Test func cleansTheReplyIntoAShortTitle() {
        #expect(ChainAutoName.clean("\n  \"Chain rename and auto-naming.\"\nextra") == "Chain rename and auto-naming")
        #expect(ChainAutoName.clean("Name: Map   cleanup") == "Map cleanup")
        #expect(ChainAutoName.clean(String(repeating: "a", count: 90))?.count == ChainAutoName.maxChars)
        #expect(ChainAutoName.clean("  \n\"\"  ") == nil)
    }
}
