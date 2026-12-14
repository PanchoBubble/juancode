import Foundation
import Testing
import JuancodeCore
@testable import JuancodeApp

@Suite struct SidebarHistoryTests {
    private func session(_ id: String, at time: Int) -> SessionMeta {
        SessionMeta(id: id, provider: .codex, cwd: "/project", title: id,
                    status: .exited, exitCode: 0, createdAt: time, updatedAt: time,
                    cliSessionId: nil, skipPermissions: false, worktreePath: nil, usage: nil)
    }

    @Test func historyKeepsChainsTogetherAndIncludesSoloHistory() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let today = 1_800_000_000_000
        let yesterday = today - 86_400_000
        let rows = [session("lead", at: yesterday), session("worker", at: today),
                    session("solo", at: yesterday)]
        let days = SidebarHistory.days(rows, chain: { $0.id == "solo" ? nil : "chain" }, calendar: calendar)
        #expect(days.count == 3)
        #expect(days["lead"] == days["worker"])
        #expect(days["solo"]! < days["lead"]!)
        let now = Date(timeIntervalSince1970: Double(today) / 1000)
        #expect(SidebarHistory.label(days["lead"]!, now: now, calendar: calendar) == "Today")
        #expect(SidebarHistory.label(days["solo"]!, now: now, calendar: calendar) == "Yesterday")
        #expect(rows.allSatisfy { $0.status == .exited })
    }

    @Test func activeKeepsOnlyWorkingStartingStalledAndNeedsYou() {
        for state: MapState in [.working, .starting, .stalled, .needsYou] {
            #expect(SidebarHistory.isActive(state))
        }
        for state: MapState in [.idle, .failed, .done] {
            #expect(!SidebarHistory.isActive(state))
        }
        #expect(!SidebarHistory.isActive(nil))
    }
}
