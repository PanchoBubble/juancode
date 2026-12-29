import AppKit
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

    @MainActor @Test func launcherOpensOnTheLastUsedProviderElseClaude() throws {
        let defaults = try #require(UserDefaults(suiteName: "NewSessionChoiceTests-\(UUID())"))
        let entry = WorkspaceEntryModel(rememberedProvider: {
            NewSessionChoice.lastProvider(among: [.claude, .codex], defaults: defaults)
        })
        entry.open(.launcher)
        #expect(entry.provider == .claude)

        // Highlighting and cancelling remembers nothing.
        entry.selectProvider(.codex)
        entry.surface = nil
        entry.open(.launcher)
        #expect(entry.provider == .claude)

        NewSessionChoice.rememberProvider(.codex, defaults: defaults)
        entry.surface = nil
        entry.open(.launcher)
        #expect(entry.provider == .codex)

        NewSessionChoice.rememberProvider(.opencode, defaults: defaults)
        #expect(NewSessionChoice.lastProvider(among: [.claude, .codex], defaults: defaults) == .claude)
    }

    @Test func aClosedOrDeletedChainIsNotRestored() {
        let choice = NewSessionChoice(chain: "gone")
        #expect(choice.chain(among: [Chain(slug: "live")]) == nil)
        #expect(NewSessionChoice(chain: "live").chain(among: [Chain(slug: "live")]) == "live")
    }

    @Test func chainPromptBlockCarriesBriefAndContextPointer() {
        let block = chainPromptBlock(name: "Ship it", parent: "Orchestrator (s1)", brief: "  Land lrb3.  ")
        #expect(block.hasPrefix("<chain>\nname: Ship it\nparent: Orchestrator (s1)\nbrief:\nLand lrb3.\n"))
        #expect(block.contains("chain_notes kind=context"))
        #expect(block.hasSuffix("</chain>"))
        #expect(!chainPromptBlock(name: "n", parent: nil, brief: " ").contains("brief:"))
    }

    @Test func orchestratorWaitsForATask() {
        let instruction = NewSessionDraft.orchestratorInstruction
        #expect(NewSessionDraft.initialInput(prompt: "", attachments: [], orchestrator: true) == nil)
        #expect(NewSessionDraft.initialInput(prompt: "one\ntwo", attachments: [], orchestrator: true)
            == instruction + "\n\none\ntwo")
        #expect(instruction == "Use orchestrator mode")
        #expect(NewSessionDraft.initialInput(prompt: "", attachments: [], orchestrator: false) == nil)
        let shot = URL(fileURLWithPath: "/tmp/a b.png")
        #expect(NewSessionDraft.initialInput(prompt: "", attachments: [shot], orchestrator: true)
            == instruction + "\n\n" + shellQuote(shot.path))
    }

    @MainActor @Test func launchesEmptyWithoutATurnAndPrefixesOnlyThePopoverPrompt() async throws {
        _ = NSApplication.shared
        let core = FakeOracleCore([])
        let app = AppModel(core: core)
        for provider in [ProviderId.claude, .codex, .opencode] {
            _ = try #require(await app.create(provider: provider, cwd: "/tmp", skipPermissions: false,
                isolateWorktree: false, orchestrator: true) as? FakeLiveSession)
            #expect(core.initialInputs.withLock { $0.last! } == nil)

            let input = "  fix it\n\n'/tmp/a b.png'  "
            _ = try #require(await app.create(provider: provider, cwd: "/tmp", skipPermissions: false,
                isolateWorktree: false, initialInput: input, orchestrator: true) as? FakeLiveSession)
            #expect(core.initialInputs.withLock { $0.last! } == "Use orchestrator mode\n\n" + input)

            _ = try #require(await app.create(provider: provider, cwd: "/tmp", skipPermissions: false,
                isolateWorktree: false, initialInput: input) as? FakeLiveSession)
            #expect(core.initialInputs.withLock { $0.last! } == input)
        }
    }

    /// The full form ("More options…") sends the quick form's attachments with the prompt.
    @Test func openingPromptCarriesAttachmentPaths() {
        let shot = URL(fileURLWithPath: "/tmp/a b.png")
        #expect(NewSessionDraft.initialInput(prompt: "  ", attachments: []) == nil)
        #expect(NewSessionDraft.initialInput(prompt: " fix it ", attachments: []) == "fix it")
        #expect(NewSessionDraft.initialInput(prompt: "", attachments: [shot]) == shellQuote(shot.path))
        #expect(NewSessionDraft.initialInput(prompt: "fix it", attachments: [shot]) == "fix it\n\n" + shellQuote(shot.path))
    }
}
