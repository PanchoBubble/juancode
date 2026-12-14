import Foundation
import Testing
@testable import JuancodeCore

/// The organic cell wall math (juancode-m3mt.33): the LogSumExp field is exact for one member,
/// smooth and bounded for many, weights bud members in and out, and the extracted contour is
/// one closed, smooth loop lying on `F = 0`.
@Suite struct OrganicContourTests {
    private let world = OrganicSDF.Params.cellWorld

    /// Lead at the origin with `n` workers on the §9 seat spiral (D_o = 77, d = 44).
    private func cluster(_ n: Int, leadRadius: Double = 38.5, weight: (Int) -> Double = { _ in 1 }) -> OrganicSDF {
        let members = (1...max(n, 1)).prefix(n).map { k -> OrganicSDF.Member in
            let r = sqrt(pow(leadRadius + 32, 2) + 37.4 * 37.4 * Double(k - 1))
            let a = Double(k) * 137.5 * .pi / 180
            return .init(center: CGPoint(x: cos(a) * r, y: sin(a) * r), radius: 22, weight: weight(k))
        }
        return .cell(lead: .zero, leadRadius: leadRadius, members: members, params: world)
    }

    private func at(_ c: OrganicContour.Curve, from p0: CGPoint, _ t: Double) -> CGPoint {
        let u = 1 - t
        let a = u * u * u, b = 3 * u * u * t, d = 3 * u * t * t, e = t * t * t
        return CGPoint(x: a * p0.x + b * c.control1.x + d * c.control2.x + e * c.to.x,
                       y: a * p0.y + b * c.control1.y + d * c.control2.y + e * c.to.y)
    }

    @Test func oneDiscIsItsExactCircle() {
        let sdf = OrganicSDF(primitives: [.disc(CGPoint(x: 10, y: -5), radius: 30)], lambda: 12)
        #expect(abs(sdf.evaluate(CGPoint(x: 40, y: -5))) < 1e-9)
        #expect(abs(sdf.evaluate(CGPoint(x: 10, y: -5)) + 30) < 1e-9)
        #expect(abs(sdf.evaluate(CGPoint(x: 10, y: 75)) - 50) < 1e-9)
        let g = sdf.gradient(CGPoint(x: 10, y: 75))
        #expect(abs(g.dx) < 1e-9 && abs(g.dy - 1) < 1e-9)
    }

    @Test func capsuleDistanceAndGradient() {
        let sdf = OrganicSDF(primitives: [.capsule(.zero, CGPoint(x: 100, y: 0), radius: 10)], lambda: 12)
        #expect(abs(sdf.evaluate(CGPoint(x: 50, y: 25)) - 15) < 1e-9)
        #expect(abs(sdf.evaluate(CGPoint(x: 130, y: 0)) - 20) < 1e-9)
        let g = sdf.gradient(CGPoint(x: 50, y: -25))
        #expect(abs(g.dx) < 1e-9 && abs(g.dy + 1) < 1e-9)
    }

    @Test func smoothUnionNeverExceedsTheHardUnionAndInflatesBoundedly() {
        let sdf = cluster(21)
        for gx in stride(from: -300.0, through: 300, by: 25) { for gy in stride(from: -300.0, through: 300, by: 25) {
            let x = CGPoint(x: gx, y: gy)
            let f = sdf.evaluate(x)
            let hard = sdf.primitives.map { q -> Double in
                let ex = q.b.x - q.a.x, ey = q.b.y - q.a.y, ll = ex * ex + ey * ey
                let s = ll > 0 ? min(max(((x.x - q.a.x) * ex + (x.y - q.a.y) * ey) / ll, 0), 1) : 0
                return hypot(x.x - q.a.x - ex * s, x.y - q.a.y - ey * s) - q.radius
            }.min()!
            #expect(f <= hard + 1e-9)
            #expect(f >= hard - 12 * log(Double(sdf.primitives.count)) - 1e-9)
        } }
    }

    @Test func gradientMatchesFiniteDifferencesAndIsAtMostOne() {
        let sdf = cluster(8)
        for (x, y) in [(60.0, 40.0), (-90, 10), (120, -130), (5, 160), (-30, -70)] {
            let p = CGPoint(x: x, y: y), h = 1e-4
            let (_, g) = sdf.evaluateWithGradient(p)
            let fx = (sdf.evaluate(CGPoint(x: x + h, y: y)) - sdf.evaluate(CGPoint(x: x - h, y: y))) / (2 * h)
            let fy = (sdf.evaluate(CGPoint(x: x, y: y + h)) - sdf.evaluate(CGPoint(x: x, y: y - h))) / (2 * h)
            #expect(abs(g.dx - fx) < 1e-4 && abs(g.dy - fy) < 1e-4)
            #expect(hypot(g.dx, g.dy) <= 1 + 1e-9)
        }
    }

    @Test func weightBudsAMemberOutOfTheWallAndPermutationChangesNothing() {
        let tip = CGPoint(x: 160, y: 0)
        func field(_ w: Double) -> Double {
            OrganicSDF.cell(lead: .zero, leadRadius: 38.5, members: [.init(center: tip, radius: 22, weight: w)],
                            params: world).evaluate(tip)
        }
        let ramp = [0.0, 0.01, 0.1, 0.3, 0.6, 1].map(field)
        #expect(ramp[0] > 0 && ramp[1] > 0, "a newborn member starts outside its own wall")
        #expect(zip(ramp, ramp.dropFirst()).allSatisfy { $0 > $1 }, "the wall reaches out monotonically")
        #expect(ramp.last! < -37, "a full member is wrapped with its pad")

        let a = cluster(6)
        let b = OrganicSDF(primitives: a.primitives.reversed(), lambda: a.lambda)
        for p in [CGPoint(x: 50, y: 50), CGPoint(x: -120, y: 30), CGPoint(x: 0, y: -200)] {
            #expect(abs(a.evaluate(p) - b.evaluate(p)) < 1e-9)
        }
    }

    @Test func boundsHoldTheWholeInterior() {
        let sdf = cluster(21)
        let box = sdf.bounds
        for k in 0..<200 {
            let t = Double(k) / 200
            for p in [CGPoint(x: box.minX + t * box.width, y: box.minY), CGPoint(x: box.minX + t * box.width, y: box.maxY),
                      CGPoint(x: box.minX, y: box.minY + t * box.height), CGPoint(x: box.maxX, y: box.minY + t * box.height)] {
                #expect(sdf.evaluate(p) > 0)
            }
        }
    }

    @Test func circleContourIsClosedOnTheWallAndSmooth() {
        let sdf = OrganicSDF(primitives: [.disc(CGPoint(x: 7, y: 3), radius: 54.5)], lambda: 12)
        let c = OrganicContour.build(sdf, params: world)
        #expect(!c.isEmpty)
        #expect((12...48).contains(c.curves.count), "\(c.curves.count) segments")
        assertOnWallAndSmooth(c, sdf, curveTolerance: 0.25)
    }

    @Test func clusterContourHugsMembersAndStaysOneSmoothLoop() {
        for n in [1, 4, 11, 21] {
            let sdf = cluster(n)
            let c = OrganicContour.build(sdf, params: world)
            #expect(!c.isEmpty)
            assertOnWallAndSmooth(c, sdf, curveTolerance: 1.0)
            // Every member's padded disc sits inside the loop's bounds.
            for q in sdf.primitives where q.a == q.b {
                #expect(c.bounds.insetBy(dx: -1, dy: -1).contains(CGRect(x: q.a.x - q.radius, y: q.a.y - q.radius,
                                                                          width: 2 * q.radius, height: 2 * q.radius)))
            }
        }
    }

    @Test func farMemberStaysConnectedThroughItsNeck() {
        // A lone worker at the spiral's seat 13, its inner seats folded away.
        let tip = CGPoint(x: 0, y: 190)
        let sdf = OrganicSDF.cell(lead: .zero, leadRadius: 38.5, members: [.init(center: tip, radius: 22)], params: world)
        for k in 0...40 { #expect(sdf.evaluate(CGPoint(x: 0, y: 190 * Double(k) / 40)) < 0) }
        let c = OrganicContour.build(sdf, params: world)
        #expect(c.bounds.minY < -54 && c.bounds.maxY > 228)
        // The waist between lobes is concave: narrower than either disc.
        let waist = sdf.trace(from: CGPoint(x: 200, y: 110), direction: CGVector(dx: -1, dy: 0))!
        #expect(waist.x < 20 && waist.x > 8)
    }

    @Test func traceLandsOnTheWallWithoutOvershooting() {
        let sdf = cluster(11)
        for deg in stride(from: 0.0, to: 360, by: 15) {
            let a = deg * .pi / 180
            let origin = CGPoint(x: cos(a) * 1000, y: sin(a) * 1000)
            let hit = sdf.trace(from: origin, direction: CGVector(dx: -cos(a), dy: -sin(a)))!
            #expect(abs(sdf.evaluate(hit)) <= 0.011)
            // Nothing earlier on the ray is inside.
            let len = hypot(hit.x - origin.x, hit.y - origin.y)
            for k in 0..<100 {
                let t = Double(k) / 100 * (len - 0.05)
                #expect(sdf.evaluate(CGPoint(x: origin.x - cos(a) * t, y: origin.y - sin(a) * t)) > 0)
            }
        }
        #expect(sdf.trace(from: CGPoint(x: 1000, y: 1000), direction: CGVector(dx: 1, dy: 0)) == nil)
        #expect(sdf.trace(from: .zero, direction: CGVector(dx: 1, dy: 0)) == .zero)
    }

    @Test func dockSitsOnTheTopAndBottomRim() {
        let sdf = cluster(4)
        let c = OrganicContour.build(sdf, params: world)
        let top = c.dock(on: sdf, x: 0, top: true)!, bottom = c.dock(on: sdf, x: 0, top: false)!
        #expect(abs(sdf.evaluate(top)) < 0.02 && abs(sdf.evaluate(bottom)) < 0.02)
        #expect(top.y < 0 && bottom.y > 0)
    }

    @Test func emptyAndZeroWeightFieldsBuildNothing() {
        #expect(OrganicContour.build(OrganicSDF(primitives: [], lambda: 12), params: world).isEmpty)
        let ghost = OrganicSDF(primitives: [.disc(.zero, radius: 20, weight: 0)], lambda: 12)
        #expect(ghost.primitives.isEmpty && ghost.evaluate(.zero) == .infinity)
        #expect(OrganicContour.build(ghost, params: world).isEmpty)
    }

    @Test func blockCullingKeepsTheFieldExactAndBuildsAreRepeatable() {
        let sdf = cluster(21)
        for (cx, cy, r) in [(0.0, 0.0, 17.0), (150, -40, 34), (-210, 90, 68), (40, 230, 17)] {
            let centre = CGPoint(x: cx, y: cy), near = sdf.relevant(near: centre, radius: r)
            #expect(near.count < sdf.primitives.count || r > 17)
            for k in 0..<24 {
                let a = Double(k) * .pi / 12, s = Double(k % 4) / 3 * r
                let p = CGPoint(x: cx + cos(a) * s, y: cy + sin(a) * s)
                #expect(sdf.field(p, wantGradient: false, subset: near).value == sdf.evaluate(p))
            }
        }
        #expect(OrganicContour.build(sdf, params: world) == OrganicContour.build(sdf, params: world))
    }

    @Test func paramsBlendCompactToWorld() {
        let mid = OrganicSDF.Params.blend(.cellCompact, .cellWorld, 0.5)
        #expect(mid.pad == 12 && mid.lambda == 9 && mid.neck == 7.5)
        #expect(OrganicSDF.Params.blend(.cellCompact, .cellWorld, 2) == .cellWorld)
    }

    /// Vertices and curve midpoints on `F = 0`, positive area, and `G¹` joins between curves.
    private func assertOnWallAndSmooth(_ c: OrganicContour, _ sdf: OrganicSDF, curveTolerance: Double,
                                       sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(OrganicContour.shoelace(c.vertices) > 0, sourceLocation: sourceLocation)
        let n = c.curves.count
        for i in 0..<n {
            let p0 = c.vertices[i]
            #expect(abs(sdf.evaluate(p0)) < 0.05, "vertex \(i)", sourceLocation: sourceLocation)
            #expect(c.curves[i].to == c.vertices[(i + 1) % n], sourceLocation: sourceLocation)
            for t in [0.25, 0.5, 0.75] {
                #expect(abs(sdf.evaluate(at(c.curves[i], from: p0, t))) < curveTolerance, "curve \(i) at \(t)",
                        sourceLocation: sourceLocation)
            }
            // Incoming and outgoing tangents at the join point the same way.
            let j = c.curves[i].to, inn = c.curves[i].control2, out = c.curves[(i + 1) % n].control1
            let ax = j.x - inn.x, ay = j.y - inn.y, bx = out.x - j.x, by = out.y - j.y
            let cross = (ax * by - ay * bx) / max(hypot(ax, ay) * hypot(bx, by), 1e-12)
            #expect(abs(cross) < 1e-6 && ax * bx + ay * by > 0, "join \(i)", sourceLocation: sourceLocation)
        }
    }
}
