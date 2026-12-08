import Foundation
import JuancodeCore
import Testing
@testable import JuancodeApp

@Suite struct NewSessionChoiceTests {
    @Test func remembersEachProjectsLastChoiceSeparately() throws {
        let defaults = try #require(UserDefaults(suiteName: "NewSessionChoiceTests-\(UUID())"))
        var a = NewSessionChoice(provider: .codex)
        a.models["codex"] = "gpt-6-luna"
        a.chain = "c1"
        NewSessionChoice.save(a, project: "/p/a", defaults: defaults)
        NewSessionChoice.save(NewSessionChoice(provider: .opencode), project: "/p/b", defaults: defaults)

        #expect(NewSessionChoice.load(project: "/p/a", defaults: defaults) == a)
        #expect(NewSessionChoice.load(project: "/p/b", defaults: defaults).provider == .opencode)
        #expect(NewSessionChoice.load(project: "/p/c", defaults: defaults) == NewSessionChoice())
    }

    @Test func aClosedOrDeletedChainIsNotRestored() {
        let choice = NewSessionChoice(chain: "gone")
        #expect(choice.chain(among: [Chain(slug: "live")]) == nil)
        #expect(NewSessionChoice(chain: "live").chain(among: [Chain(slug: "live")]) == "live")
    }
}
