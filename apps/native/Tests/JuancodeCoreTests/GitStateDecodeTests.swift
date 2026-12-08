import Foundation
import Testing
import JuancodeWire

@Suite struct GitStateDecodeTests {
    private let base = #""git":true,"branch":"feat","detached":false,"upstream":null,"ahead":1,"behind":0,"dirty":false,"remote":true"#

    @Test func decodesTheDefaultBranchWhenTheDaemonSendsIt() throws {
        let json = "{\(base),\"defaultBranch\":\"main\"}"
        let state = try JSONDecoder().decode(GitState.self, from: Data(json.utf8))
        #expect(state.defaultBranch == "main")
    }

    @Test func decodesAnOlderDaemonsPayloadWithoutIt() throws {
        let state = try JSONDecoder().decode(GitState.self, from: Data("{\(base)}".utf8))
        #expect(state.defaultBranch == nil)
        #expect(state.branch == "feat")
    }
}
