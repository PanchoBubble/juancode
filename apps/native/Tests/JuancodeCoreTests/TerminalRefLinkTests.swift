import Testing
@testable import JuancodeCore

/// ⌘-click on an id in agent output (oracle-cpg): the word under the click resolves
/// to a known session, chain or ticket, short ticket forms included.
@Suite struct TerminalRefLinkTests {
    let sessions = ["186083c6-df2c-4b40-ad44-6200ab9dab77"]
    let chains = ["sp-masters-items"]
    let tickets = ["oracle-3m0.10", "oracle-3m0.2", "juancode-abc"]

    func resolve(_ line: String, at needle: String) -> TerminalRefLink? {
        let col = line.distance(from: line.startIndex, to: line.range(of: needle)!.lowerBound) + 1
        guard let word = TerminalRefLink.word(in: line, column: col) else { return nil }
        return TerminalRefLink.resolve(word, sessionIds: sessions, chainSlugs: chains, ticketIds: tickets)
    }

    @Test func resolvesIdsInProse() {
        #expect(resolve("a Claude Opus session (186083c6-df2c-4b40-ad44-6200ab9dab77) in luma-core", at: "186083c6")
            == .session("186083c6-df2c-4b40-ad44-6200ab9dab77"))
        #expect(resolve("it's on new ticket oracle-3m0.10, which sits", at: "oracle-3m0.10") == .ticket("oracle-3m0.10"))
        #expect(resolve("next to 3m0.2 (choosing the path)", at: "3m0.2") == .ticket("oracle-3m0.2"))
        #expect(resolve("you recorded on 3m0.2.", at: "3m0.2") == .ticket("oracle-3m0.2"))
        #expect(resolve("chain sp-masters-items is open", at: "sp-masters") == .chain("sp-masters-items"))
    }

    @Test func unknownWordsDoNotResolve() {
        #expect(resolve("read main and origin/main", at: "main") == nil)
        #expect(resolve("closing 3m0.8 gaps", at: "3m0.8") == nil) // not in any loaded tracker
        #expect(TerminalRefLink.resolve("abc", sessionIds: [], chainSlugs: [],
                                        ticketIds: ["a-abc", "b-abc"]) == nil) // ambiguous short form
    }

    @Test func findsKnownTicketIdsInNoteText() {
        let text = "juancode-abc (cleanup), then oracle-3m0.10. Not juancode-zzz."
        let ids = TerminalRefLink.ticketSpans(in: text, ticketIds: tickets).map(\.id)
        #expect(ids == ["juancode-abc", "oracle-3m0.10"])
    }

    @Test func titlesKnownIdsOnceAndLeavesTheRestAlone() {
        let titles = ["juancode-abc": "Cleanup of sessions", "oracle-3m0.10": "Ten"]
        let text = "juancode-abc, oracle-3m0.10 (ten) and juancode-zzz."
        #expect(TerminalRefLink.titled(text, titles: titles)
            == "juancode-abc (Cleanup of sessions), oracle-3m0.10 (ten) and juancode-zzz.")
    }
}
