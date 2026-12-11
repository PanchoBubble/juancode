import Foundation
import os
import Testing
import JuancodeCore
import JuancodeWire
@testable import JuancodeApp

/// The worktree scans' shared listing (juancode-zzwl.8): one `git worktree list` per
/// known repo, run concurrently but never more than four at once.
private func tree(_ path: String, main: Bool) -> Worktree {
    Worktree(path: path, branch: nil, head: nil, main: main, lockedReason: nil)
}

@Suite struct WorktreeListingTests {
    @Test func listsKnownReposOnceFromTheirRootAndBoundsConcurrency() async {
        let asked = OSAllocatedUnfairLock<[String]>(initialState: [])
        let inFlight = OSAllocatedUnfairLock(initialState: (now: 0, peak: 0))
        // Ten unknown repos plus two folders of a repo already placed at /a.
        let unknown = (0..<10).map { "/r\($0)" }
        let folders = Set(unknown + ["/a-worktrees/x", "/a-worktrees/gone"])
        let known = ["/a-worktrees/x": "/a", "/a-worktrees/gone": "/a"]

        let listed = await AppModel.listWorktrees(folders: folders, knownRoots: known) { folder in
            asked.withLock { $0.append(folder) }
            inFlight.withLock { $0.now += 1; $0.peak = max($0.peak, $0.now) }
            await Nap.ms(20)
            inFlight.withLock { $0.now -= 1 }
            return folder == "/a"
                ? [tree("/a", main: true), tree("/a-worktrees/x", main: false)]
                : [tree(folder, main: true)]
        }

        #expect(Set(asked.withLock { $0 }) == Set(unknown + ["/a"]))
        #expect(asked.withLock { $0.count } == 11, "the known repo is listed once")
        #expect(inFlight.withLock { $0.peak } == 4)
        #expect(listed.byRepo.count == 11)
        #expect(listed.roots["/a-worktrees/x"] == "/a")
        #expect(listed.roots["/r3"] == "/r3")
    }
}
