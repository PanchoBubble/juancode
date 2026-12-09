import Foundation
import Testing
@testable import JuancodeCore

/// The Designs panel reads the sidecar's design routes (apps/oracle-mcp/src/design-tools.ts).
@Suite struct DesignDocsTests {
    @Test func decodesTheSidecarsDocsAndFrames() throws {
        let docs = try JSONDecoder().decode([DesignDoc].self, from: Data(
            #"[{"path":"/p/designs/app/card.fig","name":"app/card.fig","mtimeMs":1765300000123.456}]"#.utf8))
        #expect(docs == [DesignDoc(path: "/p/designs/app/card.fig", name: "app/card.fig", mtimeMs: 1765300000123.456)])
        let pages = try JSONDecoder().decode([DesignPage].self, from: Data(
            #"[{"id":"0:1","name":"Page 1","frames":[{"id":"1:2","name":"Card","width":200,"height":120}]}]"#.utf8))
        #expect(pages[0].frames == [DesignFrame(id: "1:2", name: "Card", width: 200, height: 120)])
    }

    @Test func pngURLKeepsPathsIntactAndChangesWithTheDocVersion() throws {
        let base = URL(string: "http://127.0.0.1:4281")!
        let path = "/p/designs/a+b c&d.fig"
        let v1 = DesignRoutes.png(base, path: path, frame: "1:2", scale: 0.5, version: 100)
        let q = try #require(URLComponents(url: v1, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        #expect(q.contains("%2B") && !q.contains("+"))
        let items = URLComponents(url: v1, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(items.first { $0.name == "path" }?.value == path)
        #expect(v1 != DesignRoutes.png(base, path: path, frame: "1:2", scale: 0.5, version: 101))
        #expect(DesignRoutes.scale(fitting: 600, width: 100_000) > 0)
    }
}
