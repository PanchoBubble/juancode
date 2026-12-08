import Foundation

@main
struct TrackedPrsCheck {
    static func main() throws {
        // A `trackedPrs` frame as juancoded's wire.rs writes it, including a watch with no
        // shepherd yet (`sessionId: null`): a non-optional field would drop the whole frame.
        let frame = """
        {"type":"trackedPrs","tracked":[
          {"id":"a","number":12,"title":"Fix","branch":"fix","url":"https://github.com/Acme/app/pull/12",
           "cwd":"/r","sessionId":"s1","state":"needs_decision","checks":"passing",
           "notifications":[{"id":"n1","prNumber":12,"message":"Changes requested","createdAt":1}],
           "lastPolledAt":1700000000000},
          {"id":"b","number":7,"title":"New","branch":"b","url":"https://example.com/x",
           "cwd":"/r","sessionId":null,"state":"watching","checks":"none","notifications":[],"lastPolledAt":null}
        ]}
        """
        struct Frame: Decodable { var tracked: [TrackedPrInfo] }
        let prs = try JSONDecoder().decode(Frame.self, from: Data(frame.utf8)).tracked
        assert(prs.count == 2)
        assert(prs[0].repo == "Acme/app" && prs[0].needsAttention && prs[0].decisions.count == 1)
        assert(prs[1].sessionId == nil && prs[1].repo == nil && !prs[1].needsAttention)
        var red = prs[1]; red.checks = "failing"
        assert(red.needsAttention)
        print("Tracked PR checks passed")
    }
}
