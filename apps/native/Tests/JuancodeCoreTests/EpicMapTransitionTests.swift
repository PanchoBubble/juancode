import Foundation
import CoreGraphics
import Testing
@testable import JuancodeCore

@Suite struct EpicMapTransitionTests {
    typealias G = EpicMapGeometry
    typealias T = EpicMapTransition

    private let viewport = G.Viewport(size: CGSize(width: 1200, height: 800), leading: 0, trailing: 0, top: 16, bottom: 48)

    private func epic(_ id: String, project: String = "/work/a", workerCount: Int = 2) -> G.Epic {
        G.Epic(
            id: id,
            project: project,
            lead: G.Node(id: "\(id)-lead", sessionID: "\(id)-lead-s"),
            agents: (0..<workerCount).map { i in
                G.Node(
                    id: "\(id)-w\(i)",
                    sessionID: "\(id)-w\(i)-s",
                    children: i == 0 ? [G.Node(id: "\(id)-w0-child", sessionID: "\(id)-w0-child-s")] : []
                )
            }
        )
    }

    @Test func initialLayoutSnapsImmediatelyWithNoAnimation() throws {
        let layout = G.layout([epic("e1"), epic("e2")], in: viewport)
        var transition = T()
        #expect(!transition.isActive(at: 10.0))

        transition.update(to: layout, at: 10.0, failedSessionIDs: ["e1-lead-s"])
        #expect(!transition.isActive(at: 10.0))
        #expect(transition.endTime == nil)

        let snap = transition.snapshot(at: 10.0)
        #expect(snap.departing.isEmpty)
        #expect(snap.clusters.count == layout.clusters.count)
        for (sc, lc) in zip(snap.clusters, layout.clusters) {
            #expect(sc.id == lc.id)
            #expect(sc.frame == lc.frame)
            #expect(sc.title == lc.title)
            #expect(sc.metadata == lc.metadata)
            #expect(sc.opacity == 1)
            #expect(sc.highlightProgress == nil)
            for (sa, la) in zip(sc.agents, lc.agents) {
                #expect(sa.frame == la.frame)
                #expect(sa.scale == 1)
                #expect(sa.opacity == 1)
                #expect(sa.highlightProgress == nil)
                #expect(sa.shake == nil)
            }
        }
    }

    @Test func movedClusterAndPebbleInterpolateMonotonicallyAndLandExactlyOnTarget() throws {
        let epics = [epic("e1"), epic("e2")]
        let layout1 = G.layout(epics, in: viewport, runningSessionIDs: [])
        // Marking e2's worker 1 as running promotes e2 ahead of e1 AND promotes e2-w1 ahead of e2-w0.
        let layout2 = G.layout(epics, in: viewport, runningSessionIDs: ["e2-w1-s"])

        let e2Start = try #require(layout1.clusters.first { $0.id == "e2" })
        let e2Target = try #require(layout2.clusters.first { $0.id == "e2" })
        #expect(e2Start.frame.minX != e2Target.frame.minX)

        let w1Start = try #require(e2Start.agents.first { $0.node.id == "e2-w1" })
        let w1Target = try #require(e2Target.agents.first { $0.node.id == "e2-w1" })
        #expect(w1Start.frame != w1Target.frame)

        var transition = T()
        transition.update(to: layout1, at: 0.0)
        transition.update(to: layout2, at: 1.0)
        #expect(transition.isActive(at: 1.0))
        #expect(transition.isActive(at: 1.0 + T.moveDuration - 0.01))
        #expect(!transition.isActive(at: 1.0 + T.moveDuration))

        // Sample monotonically across [1.0, 1.0 + moveDuration].
        var prevClusterX = e2Start.frame.minX
        var prevAgentX = w1Start.frame.minX
        let steps = 8
        for i in 1..<steps {
            let t = 1.0 + T.moveDuration * Double(i) / Double(steps)
            let snap = transition.snapshot(at: t)
            let c = try #require(snap.clusters.first { $0.id == "e2" })
            let a = try #require(c.agents.first { $0.node.id == "e2-w1" })

            // e2 moved left (minX decreased monotonically).
            #expect(c.frame.minX < prevClusterX)
            #expect(c.frame.minX > e2Target.frame.minX)
            prevClusterX = c.frame.minX

            #expect(a.frame.minX < prevAgentX)
            #expect(a.frame.minX > w1Target.frame.minX)
            prevAgentX = a.frame.minX

            // Title and metadata translate rigidly by cluster origin delta so text never re-wraps.
            let dx = c.frame.minX - e2Target.frame.minX
            let dy = c.frame.minY - e2Target.frame.minY
            #expect(c.title.size == e2Target.title.size)
            #expect(abs(c.title.minX - (e2Target.title.minX + dx)) < 1e-9)
            #expect(abs(c.title.minY - (e2Target.title.minY + dy)) < 1e-9)
            #expect(c.metadata.size == e2Target.metadata.size)

            // Disclosure on moved agent translates rigidly with its agent.
            let w0Target = try #require(e2Target.agents.first { $0.node.id == "e2-w0" })
            let w0 = try #require(c.agents.first { $0.node.id == "e2-w0" })
            let disc = try #require(w0.disclosure)
            let targetDisc = try #require(w0Target.disclosure)
            #expect(disc.size == targetDisc.size)
            #expect(abs(disc.minX - (targetDisc.minX + (w0.frame.minX - w0Target.frame.minX))) < 1e-9)
        }

        // Exact landing at t >= duration.
        let settled = transition.snapshot(at: 1.0 + T.moveDuration)
        let cEnd = try #require(settled.clusters.first { $0.id == "e2" })
        let aEnd = try #require(cEnd.agents.first { $0.node.id == "e2-w1" })
        #expect(cEnd.frame == e2Target.frame)
        #expect(cEnd.title == e2Target.title)
        #expect(cEnd.metadata == e2Target.metadata)
        #expect(aEnd.frame == w1Target.frame)
    }

    @Test func chainingMidFlightPreservesCurrentPositionWithoutJump() throws {
        let epics = [epic("e1"), epic("e2"), epic("e3")]
        let l0 = G.layout(epics, in: viewport, runningSessionIDs: [])
        let l1 = G.layout(epics, in: viewport, runningSessionIDs: ["e3-lead-s"])
        let l2 = G.layout(epics, in: viewport, runningSessionIDs: ["e2-lead-s"])

        var transition = T()
        transition.update(to: l0, at: 0.0)
        transition.update(to: l1, at: 1.0)

        let midTime = 1.0 + T.moveDuration * 0.5
        let beforeChain = transition.snapshot(at: midTime)
        let e3Before = try #require(beforeChain.clusters.first { $0.id == "e3" })
        let e3Start = try #require(l0.clusters.first { $0.id == "e3" })
        let e3MidTarget = try #require(l1.clusters.first { $0.id == "e3" })
        #expect(e3Before.frame.minX < e3Start.frame.minX && e3Before.frame.minX > e3MidTarget.frame.minX)

        // New layout arrives mid-flight.
        transition.update(to: l2, at: midTime)
        let atChain = transition.snapshot(at: midTime)
        let e3AtChain = try #require(atChain.clusters.first { $0.id == "e3" })
        #expect(abs(e3AtChain.frame.minX - e3Before.frame.minX) < 1e-9)
        #expect(abs(e3AtChain.frame.minY - e3Before.frame.minY) < 1e-9)

        // Lands cleanly on l2 after moveDuration from midTime.
        let l2Target = try #require(l2.clusters.first { $0.id == "e3" })
        let finalSnap = transition.snapshot(at: midTime + T.moveDuration)
        let e3Final = try #require(finalSnap.clusters.first { $0.id == "e3" })
        #expect(e3Final.frame == l2Target.frame)
        #expect(!transition.isActive(at: midTime + T.moveDuration))
    }

    @Test func newlyAppearedPebbleAndClusterEmitEnterScaleOpacityAndHighlight() throws {
        let baseEpic = epic("e1", workerCount: 1)
        let l0 = G.layout([baseEpic], in: viewport)

        // Add a new worker to e1 AND a brand-new cluster e2.
        var expanded = baseEpic
        expanded.agents.append(G.Node(id: "e1-wNew", sessionID: "e1-wNew-s"))
        let l1 = G.layout([expanded, epic("e2", workerCount: 1)], in: viewport)

        var transition = T()
        transition.update(to: l0, at: 0.0)
        transition.update(to: l1, at: 2.0)

        let atStart = transition.snapshot(at: 2.0)
        let e1Start = try #require(atStart.clusters.first { $0.id == "e1" })
        let lead = try #require(e1Start.agents.first { $0.isLead })
        let newWorkerStart = try #require(e1Start.agents.first { $0.node.id == "e1-wNew" })
        // Starts at lead center with scale 0.4, opacity 0, and highlightProgress 0.
        #expect(abs(newWorkerStart.frame.midX - lead.frame.midX) < 1e-6)
        #expect(abs(newWorkerStart.frame.midY - lead.frame.midY) < 1e-6)
        #expect(abs(newWorkerStart.scale - T.enterInitialScale) < 1e-9)
        #expect(abs(newWorkerStart.opacity) < 1e-9)
        #expect(newWorkerStart.highlightProgress == 0)

        // New cluster fades in and emits highlight border.
        let e2Start = try #require(atStart.clusters.first { $0.id == "e2" })
        #expect(abs(e2Start.opacity) < 1e-9)
        #expect(e2Start.highlightProgress == 0)

        // Mid-enter: scale & opacity progress smoothly, highlight active.
        let midEnter = transition.snapshot(at: 2.0 + T.enterDuration * 0.5)
        let newWorkerMid = try #require(midEnter.clusters.first { $0.id == "e1" }?.agents.first { $0.node.id == "e1-wNew" })
        #expect(newWorkerMid.scale > T.enterInitialScale && newWorkerMid.scale < 1.0)
        #expect(newWorkerMid.opacity > 0 && newWorkerMid.opacity < 1.0)
        let midHighlight = try #require(newWorkerMid.highlightProgress)
        #expect(midHighlight > 0 && midHighlight < 1)

        // After enterDuration: fully settled position/scale/opacity, highlight still running.
        let postEnter = transition.snapshot(at: 2.0 + T.enterDuration)
        let newWorkerPost = try #require(postEnter.clusters.first { $0.id == "e1" }?.agents.first { $0.node.id == "e1-wNew" })
        let targetWorker = try #require(l1.clusters.first { $0.id == "e1" }?.agents.first { $0.node.id == "e1-wNew" })
        #expect(newWorkerPost.frame == targetWorker.frame)
        #expect(newWorkerPost.scale == 1.0)
        #expect(newWorkerPost.opacity == 1.0)
        #expect(newWorkerPost.highlightProgress != nil)
        #expect(transition.isActive(at: 2.0 + T.enterDuration))

        // After highlightDuration: highlight gone and transition settled.
        let settled = transition.snapshot(at: 2.0 + T.highlightDuration)
        let newWorkerSettled = try #require(settled.clusters.first { $0.id == "e1" }?.agents.first { $0.node.id == "e1-wNew" })
        let e2Settled = try #require(settled.clusters.first { $0.id == "e2" })
        #expect(newWorkerSettled.highlightProgress == nil)
        #expect(e2Settled.highlightProgress == nil)
        #expect(e2Settled.opacity == 1.0)
        #expect(!transition.isActive(at: 2.0 + T.highlightDuration))
    }

    @Test func pebbleMovingIntoOverflowTargetsOverflowRectAndRemovedPebbleFadesOut() throws {
        // 6 workers -> w0..w4 visible, w5 in overflow.
        let eFull = epic("e1", workerCount: 6)
        let l0 = G.layout([eFull], in: viewport, runningSessionIDs: [])
        let c0 = try #require(l0.clusters.first)
        let w4Before = try #require(c0.agents.first { $0.node.id == "e1-w4" })

        // w5 becomes running -> promoted into visible slots, pushing w4 into overflow (+1).
        let l1 = G.layout([eFull], in: viewport, runningSessionIDs: ["e1-w5-s"])
        let c1 = try #require(l1.clusters.first)
        let overflowRect = try #require(c1.overflow)
        #expect(c1.agents.allSatisfy { $0.node.id != "e1-w4" })

        var transition = T()
        transition.update(to: l0, at: 0.0)
        transition.update(to: l1, at: 1.0)

        let mid = transition.snapshot(at: 1.0 + T.overflowExitDuration * 0.5)
        let dep = try #require(mid.departing.first { $0.node.id == "e1-w4" })
        #expect(dep.movedToOverflow == true)
        #expect(dep.scale < 1.0 && dep.scale > T.exitFinalScale)
        #expect(dep.opacity > 0.0 && dep.opacity < 1.0)
        // Moving right from w4's slot toward overflowRect.
        #expect(dep.frame.midX > w4Before.frame.midX && dep.frame.midX < overflowRect.midX)

        // Near end of overflow exit, converges right onto overflowRect center.
        let nearEnd = transition.snapshot(at: 1.0 + T.overflowExitDuration - 0.001)
        let depNearEnd = try #require(nearEnd.departing.first { $0.node.id == "e1-w4" })
        #expect(abs(depNearEnd.frame.midX - overflowRect.midX) < 1.0)
        #expect(abs(depNearEnd.frame.midY - overflowRect.midY) < 1.0)

        // After overflowExitDuration, departing pebble is pruned.
        let afterExit = transition.snapshot(at: 1.0 + T.overflowExitDuration)
        #expect(afterExit.departing.isEmpty)

        // Meanwhile w5 (promoted from overflow) started at overflowRect and glides to slot 0.
        let atStart = transition.snapshot(at: 1.0)
        let w5Start = try #require(atStart.clusters.first?.agents.first { $0.node.id == "e1-w5" })
        #expect(abs(w5Start.frame.midX - overflowRect.midX) < 1e-6)
        #expect(w5Start.highlightProgress == nil)

        // Removing a pebble completely emits movedToOverflow == false over removeExitDuration.
        let shrunk = epic("e1", workerCount: 1)
        let l2 = G.layout([shrunk], in: viewport)
        transition.update(to: l2, at: 5.0)
        let remMid = transition.snapshot(at: 5.0 + T.removeExitDuration * 0.5)
        #expect(!remMid.departing.isEmpty)
        #expect(remMid.departing.allSatisfy { !$0.movedToOverflow && $0.opacity > 0 && $0.opacity < 1 })
        #expect(transition.snapshot(at: 5.0 + T.removeExitDuration).departing.isEmpty)
    }

    @Test func failedEntryShakeAndReduceMotionDisablesAllTransitions() throws {
        let epics = [epic("e1"), epic("e2")]
        let l0 = G.layout(epics, in: viewport)
        let l1 = G.layout(epics, in: viewport, runningSessionIDs: ["e2-lead-s"])

        // Failed-entry shake runs for shakeDuration on newly failed sessions only.
        var shakeTransition = T()
        shakeTransition.update(to: l0, at: 0.0, failedSessionIDs: [])
        shakeTransition.update(to: l0, at: 1.0, failedSessionIDs: ["e1-w0-s"])
        #expect(shakeTransition.isActive(at: 1.0))
        let midShake = shakeTransition.snapshot(at: 1.0 + T.shakeDuration * 0.5)
        let w0Shake = try #require(midShake.clusters.first { $0.id == "e1" }?.agents.first { $0.node.id == "e1-w0" }?.shake)
        #expect(abs(w0Shake - 0.5) < 1e-9)
        #expect(!shakeTransition.isActive(at: 1.0 + T.shakeDuration))
        let postShake = shakeTransition.snapshot(at: 1.0 + T.shakeDuration)
        #expect(postShake.clusters.first { $0.id == "e1" }?.agents.first { $0.node.id == "e1-w0" }?.shake == nil)

        // Updating again while still failed does not re-trigger shake.
        shakeTransition.update(to: l0, at: 2.0, failedSessionIDs: ["e1-w0-s"])
        #expect(!shakeTransition.isActive(at: 2.0))

        // Reduce Motion disables all layout transitions and shakes immediately.
        var reduced = T()
        reduced.update(to: l0, at: 0.0)
        reduced.update(to: l1, at: 1.0, failedSessionIDs: ["e1-w0-s"], reduceMotion: true)
        #expect(!reduced.isActive(at: 1.0))
        let snap = reduced.snapshot(at: 1.0)
        #expect(snap.clusters.map(\.frame) == l1.clusters.map(\.frame))
        #expect(snap.departing.isEmpty)
        #expect(snap.clusters.flatMap(\.agents).allSatisfy { $0.shake == nil && $0.highlightProgress == nil })

        // Pure resize (`animate: false`) snaps immediately and cancels in-flight motion.
        var resized = T()
        resized.update(to: l0, at: 0.0)
        resized.update(to: l1, at: 1.0)
        #expect(resized.isActive(at: 1.05))
        resized.update(to: l0, at: 1.05, animate: false)
        #expect(!resized.isActive(at: 1.05))
        #expect(resized.snapshot(at: 1.05).clusters.map(\.frame) == l0.clusters.map(\.frame))
    }
}
