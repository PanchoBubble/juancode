import Foundation
import Testing
import JuancodeCore
@testable import JuancodeDesktop

@Suite struct ReviewRiskTests {
    private func file(_ path: String = "main.swift", diff: String = "+changed", binary: Bool = false,
                      truncated: Bool = false) -> DiffFile {
        DiffFile(path: path, oldPath: nil, status: .modified, additions: 1, deletions: 0,
                 binary: binary, diff: diff, truncated: truncated)
    }

    @Test func cacheSurvivesRestartAndSeparatesRevisionsRepositoriesAndModels() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = [file(), file("readme.md")]
        let key = try ReviewRisk.key(prURL: "https://github.com/acme/repo/pull/1", files: files,
                                     provider: .codex, model: "fast")
        #expect(key == (try ReviewRisk.key(prURL: "https://github.com/acme/repo/pull/1", files: files.reversed(),
                                           provider: .codex, model: "fast")))
        for (url, patches, provider, model) in [
            ("https://github.com/other/repo/pull/1", files, ProviderId.codex, "fast"),
            ("https://github.com/acme/repo/pull/1", [file(diff: "+new")], .codex, "fast"),
            ("https://github.com/acme/repo/pull/1", files, .claude, "fast"),
            ("https://github.com/acme/repo/pull/1", files, .codex, "other")
        ] {
            #expect(key != (try ReviewRisk.key(prURL: url, files: patches, provider: provider, model: model)))
        }
        let result = ReviewRiskResult(scores: [.init(path: "main.swift", score: 90, reason: "Data loss")], elapsed: 2)
        try ReviewRisk(cacheDirectory: dir).save(result, key: key)
        #expect(try ReviewRisk(cacheDirectory: dir).load(key) == result)
        #expect(try ReviewRisk(cacheDirectory: dir).load("missing") == nil)
    }

    @Test func validatesScoresAndLeavesOmittedAndUnavailableFilesUnassessed() throws {
        let files = [file(), file("doc"), file("binary", binary: true), file("partial", truncated: true), file("empty", diff: "")]
        let parsed = try ReviewRisk.parse("""
        {"scores":[{"path":"doc","score":5,"reason":"Docs"},{"path":"main.swift","score":90,"reason":"Data loss"}]}
        """, files: files)
        #expect(parsed.map(\.path) == ["main.swift", "doc"])
        for invalid in [
            "{\"scores\":[{\"path\":\"unknown\",\"score\":90,\"reason\":\"x\"}]}",
            "{\"scores\":[{\"path\":\"binary\",\"score\":90,\"reason\":\"x\"}]}",
            "{\"scores\":[{\"path\":\"main.swift\",\"score\":101,\"reason\":\"x\"}]}",
            "{\"scores\":[{\"path\":\"main.swift\",\"score\":10,\"reason\":\" \"}]}",
            "{\"scores\":[{\"path\":\"doc\",\"score\":10,\"reason\":\"x\"},{\"path\":\"doc\",\"score\":20,\"reason\":\"y\"}]}"
        ] { #expect(throws: (any Error).self) { try ReviewRisk.parse(invalid, files: files) } }
        #expect(try ReviewRisk.parse("{\"scores\":[]}", files: files).isEmpty)
        #expect(files.suffix(3).allSatisfy { ReviewRisk.unavailable($0) != nil })
        let prompt = try ReviewRisk.prompt(files: files)
        #expect(!prompt.contains("\"path\":\"binary\""))
        #expect(!prompt.contains("\"path\":\"partial\""))
        #expect(throws: (any Error).self) {
            try ReviewRisk.prompt(files: (0..<5).map { file("\($0)", diff: String(repeating: "+", count: 150_000)) })
        }
    }
    @Test func realCLIEnvelopeAndFailureAreHandledWithoutChangingInheritedEnvironment() async throws {
        struct Resolver: BinaryResolver {
            let path: String
            func command(for provider: ProviderId) -> String { path }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cli = dir.appendingPathComponent("fake-cli")
        let script = #"""
        #!/bin/sh
        test "$HOME" = '__HOME__' || exit 8
        test "$1" = '-p' || exit 9
        test "$2" = '--model' || exit 10
        test "$3" = 'test-model' || exit 11
        cat >/dev/null
        echo '{"result":"{\"scores\":[{\"path\":\"main.swift\",\"score\":80,\"reason\":\"Core behavior\"}]}"}'
        """#.replacingOccurrences(of: "__HOME__", with: NSHomeDirectory())
        try script.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let result = try await ReviewRisk.assess(files: [file()], provider: .claude, model: "test-model",
                                                resolver: Resolver(path: cli.path))
        #expect(result.scores.first?.score == 80)
        let codexScript = #"""
        #!/bin/sh
        test "$1" = exec || exit 12
        test "$4" = --sandbox || exit 13
        test "$5" = read-only || exit 14
        test "$6" = --skip-git-repo-check || exit 15
        test "$7" = --ephemeral || exit 16
        test "$8" = --output-last-message || exit 17
        cat >/dev/null
        echo '{"scores":[{"path":"main.swift","score":70,"reason":"Protocol failure"}]}' > "$9"
        """#
        try codexScript.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let codexResult = try await ReviewRisk.assess(files: [file()], provider: .codex, model: "test-model",
                                                     resolver: Resolver(path: cli.path))
        #expect(codexResult.scores.first?.score == 70)
        try "#!/bin/sh\ncat >/dev/null\necho failure >&2\nexit 1\n".write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        await #expect(throws: (any Error).self) {
            try await ReviewRisk.assess(files: [file()], provider: .claude, model: "test-model",
                                        resolver: Resolver(path: cli.path))
        }
    }

}
