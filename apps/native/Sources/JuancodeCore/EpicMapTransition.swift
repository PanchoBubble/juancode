import Foundation
import CoreGraphics

/// Pure, testable layout transition state and interpolator for `EpicMapGeometry.Layout`.
/// Diffs previous vs next layouts by stable IDs (`cluster.id`, `agent.node.id`, `sessionID`)
/// and computes interpolated world-space geometry at any timestamp `t`.
public struct EpicMapTransition: Sendable {
    public static let moveDuration: Double = 0.32
    public static let enterDuration: Double = 0.28
    public static let overflowExitDuration: Double = 0.24
    public static let removeExitDuration: Double = 0.22
    public static let highlightDuration: Double = 0.70
    public static let shakeDuration: Double = 0.24
    public static let enterInitialScale: Double = 0.4
    public static let exitFinalScale: Double = 0.4

    public static func easeOutCubic(_ t: Double) -> Double {
        let u = min(1, max(0, t))
        let inv = 1 - u
        return 1 - inv * inv * inv
    }

    public struct AgentSnapshot: Equatable, Sendable {
        public var node: EpicMapGeometry.Node
        public var frame: CGRect
        public var isLead: Bool
        public var disclosure: CGRect?
        public var scale: Double
        public var opacity: Double
        /// 0…1 while the one-shot appear highlight ring is expanding/fading, nil once settled.
        public var highlightProgress: Double?
        /// 0…1 while a failed-entry shake is active, nil otherwise.
        public var shake: Double?
    }

    public struct ClusterSnapshot: Equatable, Sendable {
        public var id: String
        public var project: String
        public var frame: CGRect
        /// Bounds used for viewport culling (cluster frame unioned with any cross-cluster agent frames).
        public var cullFrame: CGRect
        public var title: CGRect
        public var metadata: CGRect
        public var agents: [AgentSnapshot]
        public var overflow: CGRect?
        public var overflowCount: Int
        public var opacity: Double
        /// 0…1 while a newly appeared cluster's highlight border is fading out, nil once settled.
        public var highlightProgress: Double?
    }

    public struct DepartingPebble: Equatable, Sendable {
        public var node: EpicMapGeometry.Node
        public var isLead: Bool
        public var clusterID: String
        public var frame: CGRect
        public var scale: Double
        public var opacity: Double
        public var movedToOverflow: Bool
    }

    public struct Snapshot: Equatable, Sendable {
        public var clusters: [ClusterSnapshot]
        public var departing: [DepartingPebble]
    }

    private struct AgentTrack: Sendable {
        var target: EpicMapGeometry.Agent
        var fromFrame: CGRect
        var moveStart: Double
        var moveDuration: Double
        var fromScale: Double
        var fromOpacity: Double
        var enterStart: Double
        var enterDuration: Double
        var highlightStart: Double?
        var shakeStart: Double?
    }

    private struct ClusterTrack: Sendable {
        var target: EpicMapGeometry.Cluster
        var fromFrame: CGRect
        var moveStart: Double
        var moveDuration: Double
        var fromOpacity: Double
        var fadeStart: Double
        var fadeDuration: Double
        var highlightStart: Double?
        var agents: [AgentTrack]
    }

    private struct DepartingTrack: Sendable {
        var node: EpicMapGeometry.Node
        var isLead: Bool
        var clusterID: String
        /// Target cluster ID in `targetLayout` whose `(dx, dy)` this departing pebble follows, if any.
        var followClusterID: String?
        var fromFrame: CGRect
        /// Target rect in the target layout's world space (cluster overflow or original frame).
        var toFrame: CGRect
        var fromScale: Double
        var fromOpacity: Double
        var startTime: Double
        var duration: Double
        var movedToOverflow: Bool
    }

    private var hasInitialLayout = false
    private var targetLayout: EpicMapGeometry.Layout?
    private var clusterTracks: [ClusterTrack] = []
    private var departingTracks: [DepartingTrack] = []
    private var knownFailedSessionIDs: Set<String> = []
    public private(set) var endTime: Double?

    public init() {}

    /// True while any cluster/pebble move, enter/exit, highlight, or shake is still in flight at `time`.
    public func isActive(at time: Double) -> Bool {
        guard let endTime else { return false }
        return time < endTime
    }

    /// Remaining seconds until the active transition settles, or nil if settled.
    public func remainingDuration(at time: Double) -> Double? {
        guard let endTime, time < endTime else { return nil }
        return endTime - time
    }

    /// Immediately snaps to the current target layout and cancels all in-flight motion.
    public mutating func cancel() {
        guard let targetLayout else {
            clusterTracks = []
            departingTracks = []
            endTime = nil
            return
        }
        snap(to: targetLayout)
    }

    /// Updates the transition toward `next` at timestamp `now`.
    /// - Initial layout always snaps immediately (no animation).
    /// - `reduceMotion == true` or `animate == false` snaps immediately and clears active motion.
    /// - Mid-flight updates snapshot current interpolated geometry so rapid changes chain seamlessly.
    public mutating func update(
        to next: EpicMapGeometry.Layout,
        at now: Double,
        failedSessionIDs: Set<String> = [],
        reduceMotion: Bool = false,
        animate: Bool = true
    ) {
        if !hasInitialLayout || reduceMotion || !animate {
            hasInitialLayout = true
            knownFailedSessionIDs = failedSessionIDs
            snap(to: next)
            return
        }

        let prevLayout = targetLayout
        let current = snapshot(at: now)
        let prevClusterTracksByID = Dictionary(
            clusterTracks.map { ($0.target.id, $0) },
            uniquingKeysWith: { a, _ in a }
        )

        // Index current visual state for chaining.
        var prevClusters: [String: ClusterSnapshot] = [:]
        prevClusters.reserveCapacity(current.clusters.count)
        var prevAgentsByNodeID: [String: (agent: AgentSnapshot, clusterID: String, track: AgentTrack?)] = [:]
        var prevAgentsBySessionID: [String: (agent: AgentSnapshot, clusterID: String, track: AgentTrack?)] = [:]
        var prevLeadCenterByClusterID: [String: CGPoint] = [:]

        for cluster in current.clusters {
            prevClusters[cluster.id] = cluster
            let trackByNodeID = prevClusterTracksByID[cluster.id].map {
                Dictionary($0.agents.map { ($0.target.node.id, $0) }, uniquingKeysWith: { a, _ in a })
            } ?? [:]
            for agent in cluster.agents {
                let track = trackByNodeID[agent.node.id]
                let entry = (agent: agent, clusterID: cluster.id, track: track)
                prevAgentsByNodeID[agent.node.id] = entry
                if let sid = agent.node.sessionID {
                    prevAgentsBySessionID[sid] = entry
                }
                if agent.isLead {
                    prevLeadCenterByClusterID[cluster.id] = CGPoint(x: agent.frame.midX, y: agent.frame.midY)
                }
            }
        }

        var prevDepartingByNodeID: [String: DepartingPebble] = [:]
        var prevDepartingBySessionID: [String: DepartingPebble] = [:]
        for dep in current.departing {
            prevDepartingByNodeID[dep.node.id] = dep
            if let sid = dep.node.sessionID {
                prevDepartingBySessionID[sid] = dep
            }
        }

        let newlyFailed = failedSessionIDs.subtracting(knownFailedSessionIDs)
        knownFailedSessionIDs = failedSessionIDs

        var maxEnd: Double?
        func recordEnd(_ t: Double) {
            if let existing = maxEnd {
                if t > existing { maxEnd = t }
            } else {
                maxEnd = t
            }
        }

        var matchedPrevNodeIDs = Set<String>()
        var matchedPrevSessionIDs = Set<String>()
        var nextClusterTracks: [ClusterTrack] = []
        nextClusterTracks.reserveCapacity(next.clusters.count)

        for cluster in next.clusters {
            let prevCluster = prevClusters[cluster.id]
            let prevClusterTrack = prevClusterTracksByID[cluster.id]

            let fromClusterFrame: CGRect
            let clusterMoveDur: Double
            let fromClusterOpacity: Double
            let clusterFadeDur: Double
            let clusterHighlightStart: Double?

            if let prevCluster {
                fromClusterFrame = prevCluster.frame
                if Self.rectsEqual(fromClusterFrame, cluster.frame) {
                    clusterMoveDur = 0
                } else {
                    clusterMoveDur = Self.moveDuration
                    recordEnd(now + clusterMoveDur)
                }
                fromClusterOpacity = prevCluster.opacity
                if fromClusterOpacity < 1 - 1e-4 {
                    if let prevFadeEnd = prevClusterTrack.map({ $0.fadeStart + $0.fadeDuration }), prevFadeEnd > now {
                        clusterFadeDur = prevFadeEnd - now
                    } else {
                        clusterFadeDur = Self.enterDuration * max(0.05, 1 - fromClusterOpacity)
                    }
                    recordEnd(now + clusterFadeDur)
                } else {
                    clusterFadeDur = 0
                }
                if let hs = prevClusterTrack?.highlightStart, now < hs + Self.highlightDuration {
                    clusterHighlightStart = hs
                    recordEnd(hs + Self.highlightDuration)
                } else {
                    clusterHighlightStart = nil
                }
            } else {
                // Newly appeared cluster.
                fromClusterFrame = cluster.frame
                clusterMoveDur = 0
                fromClusterOpacity = 0
                clusterFadeDur = Self.enterDuration
                clusterHighlightStart = now
                recordEnd(now + Self.highlightDuration)
            }

            let fallbackLeadCenter: CGPoint? = prevLeadCenterByClusterID[cluster.id]
                ?? cluster.agents.first(where: \.isLead).map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) }
            let clusterOriginCenter = CGPoint(x: fromClusterFrame.minX + 24, y: fromClusterFrame.minY + 24)

            var nextAgents: [AgentTrack] = []
            nextAgents.reserveCapacity(cluster.agents.count)

            for agent in cluster.agents {
                let prevMatch = prevAgentsByNodeID[agent.node.id]
                    ?? agent.node.sessionID.flatMap { prevAgentsBySessionID[$0] }

                let fromFrame: CGRect
                let moveDur: Double
                let fromScale: Double
                let fromOpacity: Double
                let enterDur: Double
                var highlightStart: Double?
                var shakeStart: Double?

                if let prevMatch {
                    matchedPrevNodeIDs.insert(prevMatch.agent.node.id)
                    if let sid = prevMatch.agent.node.sessionID {
                        matchedPrevSessionIDs.insert(sid)
                    }
                    fromFrame = prevMatch.agent.frame
                    if Self.rectsEqual(fromFrame, agent.frame) {
                        moveDur = 0
                    } else {
                        moveDur = Self.moveDuration
                        recordEnd(now + moveDur)
                    }
                    fromScale = prevMatch.agent.scale
                    fromOpacity = prevMatch.agent.opacity
                    if fromScale < 1 - 1e-4 || fromOpacity < 1 - 1e-4 {
                        if let prevTrack = prevMatch.track,
                           prevTrack.enterDuration > 0,
                           prevTrack.enterStart + prevTrack.enterDuration > now {
                            enterDur = (prevTrack.enterStart + prevTrack.enterDuration) - now
                        } else {
                            enterDur = Self.enterDuration * max(0.05, 1 - fromOpacity)
                        }
                        recordEnd(now + enterDur)
                    } else {
                        enterDur = 0
                    }
                    if let hs = prevMatch.track?.highlightStart, now < hs + Self.highlightDuration {
                        highlightStart = hs
                        recordEnd(hs + Self.highlightDuration)
                    }
                    if let ss = prevMatch.track?.shakeStart, now < ss + Self.shakeDuration {
                        shakeStart = ss
                        recordEnd(ss + Self.shakeDuration)
                    }
                } else if let dep = prevDepartingByNodeID[agent.node.id]
                    ?? agent.node.sessionID.flatMap({ prevDepartingBySessionID[$0] }) {
                    // Resuming a pebble that was mid-departure.
                    fromFrame = dep.frame
                    moveDur = Self.rectsEqual(fromFrame, agent.frame) ? 0 : Self.moveDuration
                    fromScale = dep.scale
                    fromOpacity = dep.opacity
                    enterDur = Self.enterDuration
                    recordEnd(now + max(moveDur, enterDur))
                } else if let prevAnchor = prevLayout?.anchors[agent.node.id]
                    ?? agent.node.sessionID.flatMap({ prevLayout?.sessionAnchors[$0] }) {
                    // Promoted from overflow or collapsed disclosure into a visible slot.
                    fromFrame = Self.centeredRect(at: CGPoint(x: prevAnchor.midX, y: prevAnchor.midY), size: agent.frame.size)
                    moveDur = Self.rectsEqual(fromFrame, agent.frame) ? 0 : Self.moveDuration
                    fromScale = Self.enterInitialScale
                    fromOpacity = 0
                    enterDur = Self.enterDuration
                    recordEnd(now + max(moveDur, enterDur))
                } else {
                    // Newly appeared pebble.
                    let startCenter: CGPoint
                    if !agent.isLead {
                        startCenter = fallbackLeadCenter ?? clusterOriginCenter
                    } else {
                        startCenter = CGPoint(x: agent.frame.midX, y: agent.frame.midY)
                    }
                    fromFrame = Self.centeredRect(at: startCenter, size: agent.frame.size)
                    moveDur = Self.rectsEqual(fromFrame, agent.frame) ? 0 : Self.enterDuration
                    fromScale = Self.enterInitialScale
                    fromOpacity = 0
                    enterDur = Self.enterDuration
                    highlightStart = now
                    recordEnd(now + Self.highlightDuration)
                }

                if let sid = agent.node.sessionID {
                    if newlyFailed.contains(sid) {
                        shakeStart = now
                        recordEnd(now + Self.shakeDuration)
                    } else if !failedSessionIDs.contains(sid) {
                        shakeStart = nil
                    }
                }

                nextAgents.append(AgentTrack(
                    target: agent,
                    fromFrame: fromFrame,
                    moveStart: now,
                    moveDuration: moveDur,
                    fromScale: fromScale,
                    fromOpacity: fromOpacity,
                    enterStart: now,
                    enterDuration: enterDur,
                    highlightStart: highlightStart,
                    shakeStart: shakeStart
                ))
            }

            nextClusterTracks.append(ClusterTrack(
                target: cluster,
                fromFrame: fromClusterFrame,
                moveStart: now,
                moveDuration: clusterMoveDur,
                fromOpacity: fromClusterOpacity,
                fadeStart: now,
                fadeDuration: clusterFadeDur,
                highlightStart: clusterHighlightStart,
                agents: nextAgents
            ))
        }

        let nextClusterByID = Dictionary(
            next.clusters.map { ($0.id, $0) },
            uniquingKeysWith: { a, _ in a }
        )

        var nextDeparting: [DepartingTrack] = []

        // Keep still-active departing pebbles from previous transitions if they didn't reappear.
        let nextVisibleNodeIDs = Set(next.clusters.flatMap { $0.agents.map(\.node.id) })
        let nextVisibleSessionIDs = Set(next.clusters.flatMap { $0.agents.compactMap(\.node.sessionID) })
        for prevDep in departingTracks {
            let remaining = (prevDep.startTime + prevDep.duration) - now
            guard remaining > 1e-4 else { continue }
            if nextVisibleNodeIDs.contains(prevDep.node.id) { continue }
            if let sid = prevDep.node.sessionID, nextVisibleSessionIDs.contains(sid) { continue }
            guard let snapDep = prevDepartingByNodeID[prevDep.node.id] else { continue }

            let nextAnchor = next.anchors[prevDep.node.id]
                ?? prevDep.node.sessionID.flatMap { next.sessionAnchors[$0] }
            let movedToOverflow = nextAnchor != nil
            let toFrame = nextAnchor.map {
                Self.centeredRect(at: CGPoint(x: $0.midX, y: $0.midY), size: snapDep.frame.size)
            } ?? snapDep.frame
            let followID: String? = nextClusterByID[prevDep.clusterID] != nil ? prevDep.clusterID : nil
            nextDeparting.append(DepartingTrack(
                node: prevDep.node,
                isLead: prevDep.isLead,
                clusterID: prevDep.clusterID,
                followClusterID: followID,
                fromFrame: snapDep.frame,
                toFrame: toFrame,
                fromScale: snapDep.scale,
                fromOpacity: snapDep.opacity,
                startTime: now,
                duration: remaining,
                movedToOverflow: movedToOverflow
            ))
            recordEnd(now + remaining)
        }

        // Newly departing pebbles: were visible in `current`, absent from visible agents in `next`.
        for cluster in current.clusters {
            for agent in cluster.agents {
                if matchedPrevNodeIDs.contains(agent.node.id) { continue }
                if let sid = agent.node.sessionID, matchedPrevSessionIDs.contains(sid) { continue }

                let nextAnchor = next.anchors[agent.node.id]
                    ?? agent.node.sessionID.flatMap { next.sessionAnchors[$0] }
                let nextCluster = nextClusterByID[cluster.id]

                if let nextAnchor {
                    let targetRect = Self.centeredRect(
                        at: CGPoint(x: nextAnchor.midX, y: nextAnchor.midY),
                        size: agent.frame.size
                    )
                    let dur = Self.overflowExitDuration
                    nextDeparting.append(DepartingTrack(
                        node: agent.node,
                        isLead: agent.isLead,
                        clusterID: cluster.id,
                        followClusterID: nextCluster != nil ? cluster.id : nil,
                        fromFrame: agent.frame,
                        toFrame: targetRect,
                        fromScale: agent.scale,
                        fromOpacity: agent.opacity,
                        startTime: now,
                        duration: dur,
                        movedToOverflow: true
                    ))
                    recordEnd(now + dur)
                } else {
                    // Removed pebble: shrink/fade in place (or rigidly with its cluster if still present).
                    let targetFrame: CGRect
                    if let nextCluster {
                        let dx = nextCluster.frame.minX - cluster.frame.minX
                        let dy = nextCluster.frame.minY - cluster.frame.minY
                        targetFrame = agent.frame.offsetBy(dx: dx, dy: dy)
                    } else {
                        targetFrame = agent.frame
                    }
                    let dur = Self.removeExitDuration
                    nextDeparting.append(DepartingTrack(
                        node: agent.node,
                        isLead: agent.isLead,
                        clusterID: cluster.id,
                        followClusterID: nil,
                        fromFrame: agent.frame,
                        toFrame: targetFrame,
                        fromScale: agent.scale,
                        fromOpacity: agent.opacity,
                        startTime: now,
                        duration: dur,
                        movedToOverflow: false
                    ))
                    recordEnd(now + dur)
                }
            }
        }

        targetLayout = next
        clusterTracks = nextClusterTracks
        departingTracks = nextDeparting
        endTime = maxEnd
    }

    /// Evaluates interpolated world-space geometry at timestamp `time`.
    public func snapshot(at time: Double) -> Snapshot {
        var clusterDeltas: [String: CGVector] = [:]
        if !departingTracks.isEmpty {
            clusterDeltas.reserveCapacity(clusterTracks.count)
        }

        var clusters: [ClusterSnapshot] = []
        clusters.reserveCapacity(clusterTracks.count)

        for track in clusterTracks {
            let target = track.target
            let frame: CGRect
            if track.moveDuration > 0, time < track.moveStart + track.moveDuration {
                let p = Self.easeOutCubic((time - track.moveStart) / track.moveDuration)
                frame = Self.lerp(track.fromFrame, target.frame, t: p)
            } else {
                frame = target.frame
            }

            let dx = frame.minX - target.frame.minX
            let dy = frame.minY - target.frame.minY
            let bottomDy = frame.maxY - target.frame.maxY
            if !departingTracks.isEmpty {
                clusterDeltas[target.id] = CGVector(dx: dx, dy: dy)
            }

            let opacity: Double
            if track.fadeDuration > 0, time < track.fadeStart + track.fadeDuration {
                let p = Self.easeOutCubic((time - track.fadeStart) / track.fadeDuration)
                opacity = Self.lerp(track.fromOpacity, 1.0, t: p)
            } else {
                opacity = 1.0
            }

            let highlightProgress: Double?
            if let hs = track.highlightStart, time >= hs, time < hs + Self.highlightDuration {
                highlightProgress = (time - hs) / Self.highlightDuration
            } else {
                highlightProgress = nil
            }

            var cullFrame = frame
            var agents: [AgentSnapshot] = []
            agents.reserveCapacity(track.agents.count)

            for aTrack in track.agents {
                let aTarget = aTrack.target
                let aFrame: CGRect
                if aTrack.moveDuration > 0, time < aTrack.moveStart + aTrack.moveDuration {
                    let p = Self.easeOutCubic((time - aTrack.moveStart) / aTrack.moveDuration)
                    aFrame = Self.lerp(aTrack.fromFrame, aTarget.frame, t: p)
                } else {
                    aFrame = aTarget.frame
                }

                let adx = aFrame.minX - aTarget.frame.minX
                let ady = aFrame.minY - aTarget.frame.minY
                let disclosure = aTarget.disclosure?.offsetBy(dx: adx, dy: ady)

                let scale: Double
                let aOpacity: Double
                if aTrack.enterDuration > 0, time < aTrack.enterStart + aTrack.enterDuration {
                    let p = Self.easeOutCubic((time - aTrack.enterStart) / aTrack.enterDuration)
                    scale = Self.lerp(aTrack.fromScale, 1.0, t: p)
                    aOpacity = Self.lerp(aTrack.fromOpacity, 1.0, t: p)
                } else {
                    scale = 1.0
                    aOpacity = 1.0
                }

                let aHighlight: Double?
                if let hs = aTrack.highlightStart, time >= hs, time < hs + Self.highlightDuration {
                    aHighlight = (time - hs) / Self.highlightDuration
                } else {
                    aHighlight = nil
                }

                let shake: Double?
                if let ss = aTrack.shakeStart, time >= ss, time < ss + Self.shakeDuration {
                    shake = (time - ss) / Self.shakeDuration
                } else {
                    shake = nil
                }

                if !cullFrame.contains(aFrame) {
                    cullFrame = cullFrame.union(aFrame)
                }

                agents.append(AgentSnapshot(
                    node: aTarget.node,
                    frame: aFrame,
                    isLead: aTarget.isLead,
                    disclosure: disclosure,
                    scale: scale,
                    opacity: aOpacity,
                    highlightProgress: aHighlight,
                    shake: shake
                ))
            }

            clusters.append(ClusterSnapshot(
                id: target.id,
                project: target.project,
                frame: frame,
                cullFrame: cullFrame,
                title: target.title.offsetBy(dx: dx, dy: dy),
                metadata: target.metadata.offsetBy(dx: dx, dy: bottomDy),
                agents: agents,
                overflow: target.overflow?.offsetBy(dx: dx, dy: dy),
                overflowCount: target.overflowCount,
                opacity: opacity,
                highlightProgress: highlightProgress
            ))
        }

        var departing: [DepartingPebble] = []
        if !departingTracks.isEmpty {
            departing.reserveCapacity(departingTracks.count)
            for dTrack in departingTracks {
                guard time < dTrack.startTime + dTrack.duration else { continue }
                let elapsed = max(0, time - dTrack.startTime)
                let p = Self.easeOutCubic(elapsed / dTrack.duration)
                var effectiveTo = dTrack.toFrame
                if let followID = dTrack.followClusterID, let delta = clusterDeltas[followID] {
                    effectiveTo = effectiveTo.offsetBy(dx: delta.dx, dy: delta.dy)
                }
                let frame = Self.lerp(dTrack.fromFrame, effectiveTo, t: p)
                let scale = Self.lerp(dTrack.fromScale, Self.exitFinalScale, t: p)
                let opacity = Self.lerp(dTrack.fromOpacity, 0.0, t: p)
                departing.append(DepartingPebble(
                    node: dTrack.node,
                    isLead: dTrack.isLead,
                    clusterID: dTrack.clusterID,
                    frame: frame,
                    scale: scale,
                    opacity: opacity,
                    movedToOverflow: dTrack.movedToOverflow
                ))
            }
        }

        return Snapshot(clusters: clusters, departing: departing)
    }

    private mutating func snap(to layout: EpicMapGeometry.Layout) {
        targetLayout = layout
        clusterTracks = layout.clusters.map { cluster in
            ClusterTrack(
                target: cluster,
                fromFrame: cluster.frame,
                moveStart: 0,
                moveDuration: 0,
                fromOpacity: 1,
                fadeStart: 0,
                fadeDuration: 0,
                highlightStart: nil,
                agents: cluster.agents.map { agent in
                    AgentTrack(
                        target: agent,
                        fromFrame: agent.frame,
                        moveStart: 0,
                        moveDuration: 0,
                        fromScale: 1,
                        fromOpacity: 1,
                        enterStart: 0,
                        enterDuration: 0,
                        highlightStart: nil,
                        shakeStart: nil
                    )
                }
            )
        }
        departingTracks = []
        endTime = nil
    }

    private static func lerp(_ a: Double, _ b: Double, t: Double) -> Double {
        a + (b - a) * t
    }

    private static func lerp(_ a: CGRect, _ b: CGRect, t: Double) -> CGRect {
        CGRect(
            x: lerp(a.origin.x, b.origin.x, t: t),
            y: lerp(a.origin.y, b.origin.y, t: t),
            width: lerp(a.size.width, b.size.width, t: t),
            height: lerp(a.size.height, b.size.height, t: t)
        )
    }

    private static func centeredRect(at center: CGPoint, size: CGSize) -> CGRect {
        CGRect(
            x: center.x - size.width / 2,
            y: center.y - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    private static func rectsEqual(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.origin.x - b.origin.x) < 1e-4
            && abs(a.origin.y - b.origin.y) < 1e-4
            && abs(a.size.width - b.size.width) < 1e-4
            && abs(a.size.height - b.size.height) < 1e-4
    }
}
