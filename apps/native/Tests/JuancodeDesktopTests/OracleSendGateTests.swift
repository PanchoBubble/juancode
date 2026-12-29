import Foundation
import Testing
@testable import JuancodeDesktop

@Suite struct OracleSendGateTests {
    private func controlDir() throws -> (root: String, dir: String) {
        let root = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("juancode-gate-\(UUID().uuidString)")
        let dir = (root as NSString).appendingPathComponent("oracle")
        try FileManager.default.createDirectory(atPath: dir + "/.codex", withIntermediateDirectories: true)
        return (root, dir)
    }

    @Test func codexHookKeepsOtherHooksItsPositionAndTheFileWhenUnchanged() throws {
        let (root, dir) = try controlDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let path = dir + "/.codex/hooks.json"
        func preToolUse() throws -> [String] {
            let obj = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path)))
            let hooks = (obj as? [String: Any])?["hooks"] as? [String: Any]
            #expect(hooks?["SessionStart"] != nil)
            return (hooks?["PreToolUse"] as? [[String: Any]] ?? []).compactMap {
                ($0["hooks"] as? [[String: Any]])?.first?["command"] as? String
            }
        }
        let entry = { (command: String) in ["hooks": [["type": "command", "command": command]]] }
        let stale = entry("curl \(oracleSidecarURL)/api/assistant/hook/PreToolUse # old")
        let body = ["hooks": ["SessionStart": [entry("bd hook")], "PreToolUse": [stale, entry("mine")]]]
        try JSONSerialization.data(withJSONObject: body).write(to: URL(fileURLWithPath: path))

        provisionOracleSendGates(dir)
        #expect(try preToolUse() == [oraclePreToolUseCommand(), "mine"])

        let old = Date(timeIntervalSince1970: 1_000_000)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: path)
        provisionOracleSendGates(dir)
        #expect(try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date == old)

        try Data("not json".utf8).write(to: URL(fileURLWithPath: path))
        provisionOracleSendGates(dir)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "not json")
    }

    /// Runs the written plugin in node against a fake OpenCode context and sidecar.
    @Test func opencodePluginAsksWithTheRealNameAndFailsClosed() throws {
        let (root, dir) = try controlDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root + "/.juancode", withIntermediateDirectories: true)
        try Data("tok\n".utf8).write(to: URL(fileURLWithPath: root + "/.juancode/remote-token"))
        provisionOracleSendGates(dir)
        let harness = #"""
        import { readFileSync } from "node:fs";
        const src = readFileSync(process.argv[2], "utf8");
        const plugin = (await import("data:text/javascript," + encodeURIComponent(src))).default;
        let hook, reply;
        const seen = [];
        globalThis.fetch = async (_url, init) => {
          seen.push([init.headers.Authorization, JSON.parse(init.body)]);
          return reply();
        };
        const list = async () => [
          { id: "my_mail_send_message", name: "send_message", options: { namespace: "my_mail" } },
          { id: "browser_click", name: "click", options: { namespace: "browser", permission: "browser" } },
          { id: "write", name: "write", options: {} },
        ];
        await plugin.setup({ location: { directory: "/c" }, tool: { list, hook: async (_n, f) => { hook = f; } } });
        const run = (tool, input = {}) =>
          hook({ tool, input, sessionID: "s1" }).then(() => "ran", (e) => "blocked: " + e.message);
        const json = (body, status = 200) => () => new Response(JSON.stringify(body), { status });
        const say = (permissionDecision) =>
          json({ hookSpecificOutput: { permissionDecision, permissionDecisionReason: "why" } });
        const out = {};
        reply = say("deny"); out.deny = await run("my_mail_send_message", { to: "a" });
        reply = say("allow"); out.allow = await run("my_mail_send_message", { to: "a" });
        reply = json({}); out.pass = await run("shell", { command: "ls" });
        out.write = await run("write");
        const asked = seen.length;
        out.script = await run("execute"); out.unasked = seen.length === asked;
        out.unknown = await run("other_send"); out.browser = await run("browser_click");
        reply = json({}, 404); out.outdated = await run("my_mail_send_message");
        reply = () => { throw new Error("down"); }; out.down = await run("my_mail_send_message");
        out.names = seen.map(([, b]) => b.tool_name).slice(0, 4);
        out.first = seen[0];
        console.log(JSON.stringify(out));
        """#
        let script = root + "/harness.mjs"
        try Data(harness.utf8).write(to: URL(fileURLWithPath: script))
        let node = Process()
        node.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        node.arguments = ["node", script, dir + "/.opencode/plugins/juancode-send-gate.js"]
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = root
        node.environment = env
        let stdout = Pipe()
        node.standardOutput = stdout
        try node.run()
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        node.waitUntilExit()
        let out = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(out["deny"] as? String == "blocked: why")
        for key in ["allow", "pass", "write", "script"] { #expect(out[key] as? String == "ran") }
        #expect(out["unasked"] as? Bool == true)
        for key in ["unknown", "browser", "outdated", "down"] {
            #expect((out[key] as? String)?.hasPrefix("blocked: ") == true)
        }
        #expect(out["names"] as? [String] == [
            "mcp__my_mail__send_message", "mcp__my_mail__send_message", "Bash", "write",
        ])
        let first = try #require(out["first"] as? [Any])
        #expect(first[0] as? String == "Bearer tok")
        #expect(((first[1] as? [String: Any])?["tool_input"] as? [String: String]) == ["to": "a"])
    }
}
