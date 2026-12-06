import Foundation
import Testing
@testable import JuancodeDesktop

/// Swift Testing so it runs without XCTest.
@Suite struct OracleBrowserProvisionTests {
    @Test func provisionKeepsOwnerEditsToThePlaywrightEntry() throws {
        let root = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("juancode-prov-\(UUID().uuidString)")
        let dir = (root as NSString).appendingPathComponent("oracle")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let path = (dir as NSString).appendingPathComponent(".mcp.json")
        func playwright() throws -> [String: Any]? {
            let obj = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path)))
            return ((obj as? [String: Any])?["mcpServers"] as? [String: Any])?["playwright"] as? [String: Any]
        }

        provisionOracleAgentConfig(dir)  // missing -> generated, with the idle flag
        #expect((try playwright()?["args"] as? [String])?.contains("--idle-timeout") == true)

        let edited: [String: Any] = ["command": "npx", "args": ["-y", "@playwright/mcp@0.0.86", "--headless"]]
        let body = ["mcpServers": ["playwright": edited]]
        try JSONSerialization.data(withJSONObject: body).write(to: URL(fileURLWithPath: path))
        provisionOracleAgentConfig(dir)  // owner edit survives
        #expect(NSDictionary(dictionary: try #require(try playwright())).isEqual(to: edited))
    }

    @Test func checkWorkDirGetsItsOwnBrowserProfile() throws {
        let root = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("juancode-prov-\(UUID().uuidString)")
        let work = (root as NSString).appendingPathComponent("assistant-work")
        try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let path = (work as NSString).appendingPathComponent(".mcp.json")
        func profile() throws -> String? {
            let obj = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path)))
            let args = (((obj as? [String: Any])?["mcpServers"] as? [String: Any])?["playwright"]
                as? [String: Any])?["args"] as? [String]
            return args?.drop(while: { $0 != "--user-data-dir" }).dropFirst().first
        }
        // A work dir provisioned before .41 pointed at the chat's profile; it migrates.
        let legacy = oraclePlaywrightServer(work, profileName: "assistant-browser")
        try JSONSerialization.data(withJSONObject: ["mcpServers": ["playwright": legacy]])
            .write(to: URL(fileURLWithPath: path))
        provisionOracleAgentConfig(work)
        #expect(try profile()?.hasSuffix("/assistant-work-browser") == true)
    }
}
