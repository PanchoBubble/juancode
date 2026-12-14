import JuancodeCore
import SwiftUI

// The map's docked chrome (designs/agents-at-work-v3-fable.fig, 'Overview' and 'Mid Zoom &
// Live Activity'): names are docked on rims, never floating; finished work folds onto a
// shelf chip on its hollow's bottom rim; projects are territories on the map.

extension AgentMapScene {
    /// A name docked on a rim: a chain's header on its ground's top edge, a nested chain's
    /// "↳" tab, or a dispatcher's name on its hollow's top rim.
    struct RimTab {
        enum Kind { case chain, subchain, hollow }
        var text: String
        /// World point on the rim the tab straddles.
        var at: CGPoint
        var kind: Kind
        var project: String?
        var chain: String?
        var working = 0
        var needsYou = 0
        /// A cross-repo chain's breakdown ("2 juancode · 1 relay-kit"), shown up close.
        var detail: String?
        /// A chain tab's rim (its hollow grown by the ground's pad), in world units: the tab
        /// slides along it when its spot at the top sits over a neighbouring ground.
        var rim: PebbleCircle? = nil
        /// A header card's second line (spec §9): its lead's `cellName` and provider mark.
        var lead: String? = nil
        var provider: ProviderId? = nil

        /// Chains and nested chains wear a two-line header card above their ground; hollows a pill.
        var isCard: Bool { kind != .hollow && lead != nil }
    }

    /// A hollow's finished-work shelf: "✓ N finished · Show".
    struct ShelfChip {
        /// The shelves it stands for (a lead's hollow holds its own and its chain's).
        var hosts: Set<MapShelf.Host>
        var sessions: [MapSession]
        var expanded: Bool
        /// World point on the hollow's bottom rim.
        var at: CGPoint
    }

    /// One project's frame while the map shows several.
    struct Territory: Identifiable {
        var project: String
        var rect: CGRect
        var sessions: Int
        var chains: Int
        var solo: Int
        var working: Int
        var needsYou: Int
        var id: String { project }
    }

    /// A project's frame around its groups' box: the chain-gap pad, plus the badge row on top.
    static func territoryRect(_ r: CGRect) -> CGRect {
        let pad = PebbleLayout.chainGap / 2, badgeRow = MapCompaction.badgeRow
        return CGRect(x: r.minX - pad, y: r.minY - pad - badgeRow, width: r.width + 2 * pad, height: r.height + 2 * pad + badgeRow)
    }

    /// Each project's top-level groups framed together, with room above for the badge; none
    /// when the map shows a single project.
    static func territories(layout: PebbleLayoutResult, chains: [String: MapChain], project: (String) -> String?,
                            groundRects: [String: CGRect], groups: [MapProjects.Group],
                            statuses: [String: MapState]) -> [Territory] {
        var rects: [String: CGRect] = [:]
        for p in layout.pebbles where p.parent == PebbleLayout.origin {
            guard let key = project(p.id) else { continue }
            let r = groundRects[p.id] ?? CGRect(x: p.center.x - p.diameter / 2, y: p.center.y - p.diameter / 2,
                                                width: p.diameter, height: p.diameter)
            rects[key] = (rects[key] ?? .null).union(r)
        }
        guard rects.count > 1 else { return [] }
        return rects.sorted { $0.key < $1.key }.map { key, r in
            let mine = groups.filter { $0.project == key }
            let ids = mine.flatMap(\.sessions)
            return Territory(project: key,
                             rect: territoryRect(r),
                             sessions: ids.count, chains: mine.filter(\.isChain).count, solo: mine.filter { !$0.isChain }.count,
                             working: ids.filter { statuses[$0] == .working }.count,
                             needsYou: ids.filter { statuses[$0] == .needsYou }.count)
        }
    }
}

/// Where the last draw put each shelf chip, for the tap (the same box as `MapTruncatedLabels`).
final class MapShelfRects {
    var chips: [(rect: CGRect, hosts: Set<MapShelf.Host>, expanded: Bool)] = []
    /// Chain rim tabs and project territory pills, for the focus lens's click and hover.
    var tabs: [(rect: CGRect, scope: MapFocusScope)] = []
    var territories: [(rect: CGRect, scope: MapFocusScope)] = []
    /// Each chain rim tab's "+ Task" (juancode-tsoj.6): opens the composer aimed at that chain.
    var addTasks: [(rect: CGRect, chain: String)] = []

    func addTask(_ p: CGPoint) -> String? { addTasks.last { $0.rect.contains(p) }?.chain }

    func scope(_ p: CGPoint) -> MapFocusScope? {
        tabs.last { $0.rect.contains(p) }?.scope ?? territories.last { $0.rect.contains(p) }?.scope
    }

    func hit(_ p: CGPoint) -> (hosts: Set<MapShelf.Host>, expanded: Bool)? {
        chips.last { $0.rect.contains(p) }.map { ($0.hosts, $0.expanded) }
    }
}

@MainActor
enum AgentMapChrome {
    /// v3 chrome: #29292B tab surface, #ECE9E3 title.
    static let tabSurface = Color(red: 41 / 255, green: 41 / 255, blue: 43 / 255)
    static let tabTitle = AgentMapStyle.leadRing
    /// Hollow names dock from mid zoom; chain headers at every zoom.
    static let hollowNameZoom = 0.45
    /// Shelf chips show their sessions' little pebbles from mid zoom.
    static let shelfDotsZoom = 0.3

    /// One piece of a docked pill, left to right.
    enum Piece {
        case text(String, Font, Color)
        /// Working: a filled dot.
        case dot(Color)
        /// Needs you: a 2 pt ring.
        case ring(Color)
        case pebble(MapSession)
        case gap(Double)
    }

    static func resolve(_ ctx: GraphicsContext, _ pieces: [Piece], height h: Double) -> [(Piece, GraphicsContext.ResolvedText?, Double)] {
        pieces.map { piece in
            switch piece {
            case let .text(t, font, color):
                let r = ctx.resolve(Text(t).font(font).foregroundColor(color))
                return (piece, r, r.measure(in: CGSize(width: 1000, height: 100)).width)
            case .dot, .ring: return (piece, nil, 7)
            case .pebble: return (piece, nil, h - 8)
            case let .gap(w): return (piece, nil, w)
            }
        }
    }

    /// About where a docked header spans, in screen points from its rim's top: its pill, centred,
    /// then "+ Task". Reserves fixed space for live count badges so status transitions (idle ↔
    /// working ↔ needsYou) never shift compacted chains; `drawDocked` measures the drawn pill.
    static func headerExtent(_ tab: AgentMapScene.RimTab) -> ClosedRange<Double> {
        func width(_ text: String, _ size: Double) -> Double {
            (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: .semibold)]).width
        }
        let name = tab.text.count > 34 ? String(tab.text.prefix(33)) + "…" : tab.text
        let counts = 48.0
        var w = 16 + width((tab.kind == .subchain ? "↳ " : "") + name, tab.kind == .chain ? 12 : 11) + counts
        if let lead = tab.lead { w = max(w, 16 + 14 + width(cardLine(lead), 11)) }
        let plus = tab.kind == .chain && tab.chain != nil ? 6 + 16 + width("+ Task", 11) : 0
        return -w / 2...(w / 2 + plus)
    }

    /// Header card (spec §9): 38 pt tall, radius 9, its bottom this far above the ground's top rim.
    static let cardHeight = 38.0, cardLift = 4.0

    static func cardLine(_ lead: String) -> String { lead.count > 40 ? String(lead.prefix(39)) + "…" : lead }

    /// Draws a header card: `top` (name and counts) over `bottom` (provider mark and cell name).
    @discardableResult
    static func drawCard(_ ctx: inout GraphicsContext, top: [(Piece, GraphicsContext.ResolvedText?, Double)],
                         bottom: GraphicsContext.ResolvedText, mark: GraphicsContext.ResolvedImage?,
                         width w: Double, center: CGPoint, edge: Color) -> CGRect {
        let rect = CGRect(x: center.x - w / 2, y: center.y - cardHeight / 2, width: w, height: cardHeight)
        let shape = Path(roundedRect: rect, cornerRadius: 9)
        ctx.fill(shape, with: .color(tabSurface))
        ctx.stroke(shape, with: .color(edge), lineWidth: 1)
        var x = rect.minX + 8
        let y1 = rect.minY + 12.5, y2 = rect.maxY - 11
        for (piece, text, width) in top {
            let mid = CGPoint(x: x + width / 2, y: y1)
            switch piece {
            case .text: ctx.draw(text!, at: CGPoint(x: x, y: y1), anchor: .leading)
            case let .dot(c):
                ctx.fill(Path(ellipseIn: CGRect(x: mid.x - 3, y: mid.y - 3, width: 6, height: 6)), with: .color(c))
            case let .ring(c):
                ctx.stroke(Path(ellipseIn: CGRect(x: mid.x - 2.75, y: mid.y - 2.75, width: 5.5, height: 5.5)), with: .color(c), lineWidth: 2)
            case .pebble, .gap: break
            }
            x += width
        }
        if let mark { ctx.draw(mark, in: CGRect(x: rect.minX + 8, y: y2 - 5, width: 10, height: 10)) }
        ctx.draw(bottom, at: CGPoint(x: rect.minX + 8 + 14, y: y2), anchor: .leading)
        return rect
    }

    /// Draws pre-resolved `pieces` in a capsule centred on `at` (or starting there, `leading`)
    /// and returns its rect. Callers that need the width first (`drawDocked`) resolve once.
    @discardableResult
    static func drawPill(_ ctx: inout GraphicsContext,
                         _ resolved: [(Piece, GraphicsContext.ResolvedText?, Double)], width w: Double,
                         at: CGPoint, height h: Double, edge: Color = .white.opacity(0.08),
                         leading: Bool = false) -> CGRect {
        let rect = CGRect(x: leading ? at.x : at.x - w / 2, y: at.y - h / 2, width: w, height: h)
        let shape = Path(roundedRect: rect, cornerRadius: h / 2)
        ctx.fill(shape, with: .color(tabSurface))
        ctx.stroke(shape, with: .color(edge), lineWidth: 1)
        var x = rect.minX + 8
        for (piece, text, width) in resolved {
            let mid = CGPoint(x: x + width / 2, y: at.y)
            switch piece {
            case .text:
                ctx.draw(text!, at: CGPoint(x: x, y: at.y), anchor: .leading)
            case let .dot(c):
                ctx.fill(Path(ellipseIn: CGRect(x: mid.x - 3, y: mid.y - 3, width: 6, height: 6)), with: .color(c))
            case let .ring(c):
                ctx.stroke(Path(ellipseIn: CGRect(x: mid.x - 2.75, y: mid.y - 2.75, width: 5.5, height: 5.5)), with: .color(c), lineWidth: 2)
            case let .pebble(s):
                PebbleArt.draw(&ctx, status: s.status, provider: s.provider, at: mid, diameter: width)
            case .gap:
                break
            }
            x += width
        }
        return rect
    }

    /// Draws `pieces` in a capsule centred on `at` (or starting there, `leading`) and returns its rect.
    @discardableResult
    static func pill(_ ctx: inout GraphicsContext, _ pieces: [Piece], at: CGPoint, height h: Double,
                     edge: Color = .white.opacity(0.08), leading: Bool = false) -> CGRect {
        let resolved = resolve(ctx, pieces, height: h)
        let w = resolved.reduce(16) { $0 + $1.2 }
        return drawPill(&ctx, resolved, width: w, at: at, height: h, edge: edge, leading: leading)
    }

    /// Compass SF Symbol pointing from the centre of `size` toward `point`.
    static func directionArrow(toward point: CGPoint, in size: CGSize) -> String {
        let arrows = ["arrow.right", "arrow.down.right", "arrow.down", "arrow.down.left",
                      "arrow.left", "arrow.up.left", "arrow.up", "arrow.up.right"]
        let i = Int((atan2(point.y - size.height / 2, point.x - size.width / 2) / (.pi / 4)).rounded())
        return arrows[(i % 8 + 8) % 8]
    }

    /// "● 3" in amber for Working, "◯ 1" in orange for Needs you; nothing for a zero.
    static func counts(working: Int, needsYou: Int, font: Font) -> [Piece] {
        var out: [Piece] = []
        let amber = AgentMapStyle.color(.working), orange = AgentMapStyle.color(.needsYou)
        if working > 0 { out += [.gap(7), .dot(amber), .gap(3), .text("\(working)", font, amber)] }
        if needsYou > 0 { out += [.gap(7), .ring(orange), .gap(3), .text("\(needsYou)", font, orange)] }
        return out
    }

    /// Project territories: a subtle rounded frame and the top-left badge. Behind the grounds.
    static func drawTerritories(_ ctx: inout GraphicsContext, scene: AgentMapScene, camera cam: AgentMapCamera, view: CGRect,
                                rects: MapShelfRects? = nil) {
        rects?.territories = []
        for t in scene.territories {
            let a = cam.toScreen(CGPoint(x: t.rect.minX, y: t.rect.minY))
            let r = CGRect(x: a.x, y: a.y, width: t.rect.width * cam.zoom, height: t.rect.height * cam.zoom)
            guard view.intersects(r) else { continue }
            let tint = AgentMapStyle.project(t.project)
            let frame = Path(roundedRect: r, cornerRadius: max(10, 28 * cam.zoom))
            ctx.fill(frame, with: .color(.white.opacity(0.015)))
            ctx.stroke(frame, with: .color(tint.opacity(0.22)), lineWidth: 1)
            let font = Font.system(size: 11.5, weight: .medium)
            let name = MapProjects.name(t.project)
            var full = "\(name) · \(t.sessions) session\(t.sessions == 1 ? "" : "s")"
            if t.chains > 0 { full += " · \(t.chains) chain\(t.chains == 1 ? "" : "s")" }
            if t.solo > 0 { full += " · \(t.solo) solo" }
            // The longest wording that fits inside the frame, so the badge never runs past a narrow one.
            func resolved(_ text: String) -> [(Piece, GraphicsContext.ResolvedText?, Double)] {
                resolve(ctx, [.dot(tint), .gap(5), .text(text, font, tabTitle)]
                    + counts(working: t.working, needsYou: t.needsYou, font: font), height: 22)
            }
            var pieces = resolved(full)
            for shorter in ["\(name) · \(t.sessions)", name] where pieces.reduce(16.0, { $0 + $1.2 }) > r.width - 20 {
                pieces = resolved(shorter)
            }
            let badge = drawPill(&ctx, pieces, width: pieces.reduce(16.0) { $0 + $1.2 }, at: CGPoint(x: r.minX + 10, y: r.minY + 16),
                                 height: 22, edge: tint.opacity(0.35), leading: true)
            rects?.territories.append((badge, .project(t.project)))
        }
    }

    /// Where a chain tab docks: the top of its rim, or, when the tab (`width` wide, centred)
    /// and the `trailing` points after it (its "+ Task") would cover another chain's ground,
    /// another chain's cell, or a card or pill already drawn, the nearest clear spot sideways along its top, so it never sits over
    /// a neighbouring hollow. Slides smoothly away from the blocker in 2 pt steps so tabs don't
    /// flip left↔right during zoom. Nil when no shift up to its own width is clear.
    static func slide(_ tab: AgentMapScene.RimTab, at: CGPoint, width w: Double, trailing: Double, height h: Double,
                      scene: AgentMapScene, camera cam: AgentMapCamera, taken: [CGRect], view: CGRect) -> CGPoint? {
        guard let rim = tab.rim else { return at }
        // Its own ground and those it nests in hold its hollow's centre; the rest are neighbours.
        let others = scene.grounds.compactMap(\.wall).filter { !$0.contains(rim.center) }
            + scene.cells.map(\.wall).filter { !$0.contains(rim.center) }
        // Within half a screen point of the drawn wall.
        let tolerance = 0.5 / cam.zoom
        func blockerMidX(at p: CGPoint) -> Double? {
            let box = CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w + trailing, height: h).insetBy(dx: -2, dy: -2)
            if let hit = taken.first(where: { $0.intersects(box) }) { return hit.midX }
            for pebble in scene.pebbles {
                let c = cam.toScreen(pebble.center), r = pebble.screenDiameter(cam) / 2 + 2
                let x = min(max(c.x, box.minX), box.maxX), y = min(max(c.y, box.minY), box.maxY)
                if hypot(x - c.x, y - c.y) < r { return c.x }
            }
            let a = cam.toWorld(box.origin)
            let worldRect = CGRect(x: a.x, y: a.y, width: box.width / cam.zoom, height: box.height / cam.zoom)
            for wall in others where wall.overlaps(worldRect, tolerance: tolerance) {
                return cam.toScreen(CGPoint(x: wall.bounds.midX, y: wall.bounds.midY)).x
            }
            return nil
        }
        guard let hitX = blockerMidX(at: at) else { return at }
        // Push away from the blocking obstacle first so small zoom changes keep the same side.
        let preferred = hitX >= at.x ? -1.0 : 1.0
        for dx in stride(from: 2.0, through: w + trailing, by: 2) {
            for sign in [preferred, -preferred] {
                let p = CGPoint(x: at.x + sign * dx, y: at.y)
                guard p.x - w / 2 >= view.minX, p.x + w / 2 + trailing <= view.maxX else { continue }
                if blockerMidX(at: p) == nil { return p }
            }
        }
        // At overview the chrome stays readable while cells shrink; use a clear row above them.
        for row in 1...12 {
            let y = at.y - Double(row) * (h + 4)
            guard y - h / 2 >= view.minY else { break }
            for dx in [0, -w / 2, w / 2, -w, w] {
                let x = min(max(at.x + dx, view.minX + w / 2 + 2), view.maxX - w / 2 - trailing - 2)
                let p = CGPoint(x: x, y: y)
                if blockerMidX(at: p) == nil { return p }
            }
        }
        return nil
    }

    /// Rim tabs and shelf chips, docked where their hollows are. Returns the screen rects they
    /// took, so session labels keep off them; records the shelf chips in `shelfRects` for the tap.
    static func drawDocked(_ ctx: inout GraphicsContext, scene: AgentMapScene, camera cam: AgentMapCamera, view: CGRect,
                           shelfRects: MapShelfRects?, selected: String? = nil) -> [CGRect] {
        let selectedChain = selected.flatMap { id in scene.pebbles.first { $0.session.id == id } }
            .flatMap { pebble in scene.cells.first { $0.wall.contains(pebble.center) }?.chain }
        var taken: [CGRect] = []
        shelfRects?.chips = []
        shelfRects?.tabs = []
        shelfRects?.addTasks = []
        var c = ctx
        c.addFilter(.shadow(color: AgentMapStyle.canvas.opacity(0.8), radius: 3))
        let plusPieces: [Piece] = [.text("+ Task", .system(size: 11, weight: .semibold), tabTitle.opacity(0.85))]
        let plusResolved = resolve(c, plusPieces, height: 20)
        let plusWidth = plusResolved.reduce(16) { $0 + $1.2 }
        // Include slightly off-edge tabs in `taken` so panning a neighbour past the viewport edge
        // does not abruptly snap an on-screen tab back to its default spot.
        let dockView = view.insetBy(dx: -240, dy: -40)
        var marks: [ProviderId: GraphicsContext.ResolvedImage]?
        // Root chains claim their spots before nested chains, which give way (juancode-qx6v).
        for tab in scene.rimTabs.filter({ $0.kind == .chain }) + scene.rimTabs.filter({ $0.kind != .chain }) {
            let at = cam.toScreen(tab.at)
            guard dockView.contains(at), tab.kind != .hollow || cam.zoom >= hollowNameZoom else { continue }
            let font = Font.system(size: tab.kind == .chain ? 12 : 11, weight: tab.kind == .hollow ? .medium : .semibold)
            let limit = cam.zoom < MapCompaction.freezeZoom ? 18 : 34
            let name = tab.text.count > limit ? String(tab.text.prefix(limit - 1)) + "…" : tab.text
            var pieces: [Piece] = [.text((tab.kind == .subchain ? "↳ " : "") + name, font,
                                         tab.kind == .hollow ? tabTitle.opacity(0.8) : tabTitle)]
            if let d = tab.detail, cam.zoom >= hollowNameZoom {
                pieces += [.gap(6), .text(d, .system(size: 10), tab.project.map { AgentMapStyle.project($0).opacity(0.85) } ?? AgentMapStyle.labelDim)]
            }
            pieces += counts(working: tab.working, needsYou: tab.needsYou, font: .system(size: 11, weight: .semibold).monospacedDigit())
            let resolved = resolve(c, pieces, height: 22)
            // A card sits above its rim; a pill straddles it. Below `freezeZoom` the camera shrinks the
            // layout that left room for cards, so a header falls back to its one-line pill.
            let card = tab.isCard && cam.zoom >= MapCompaction.freezeZoom - 1e-9
            let bottom = !card ? nil : tab.lead.map { c.resolve(Text(cardLine($0)).font(.system(size: 11)).foregroundColor(tabTitle.opacity(0.78))) }
            let h: Double = card ? cardHeight : tab.kind == .chain ? 22 : 19
            let w = max(resolved.reduce(16) { $0 + $1.2 },
                        card ? 16 + 14 + (bottom?.measure(in: CGSize(width: 1000, height: 100)).width ?? 0) : 0)
            let plusW = tab.kind == .chain && tab.chain != nil && tab.chain == selectedChain ? 6 + plusWidth : 0
            let center = CGPoint(x: min(max(at.x, view.minX + w / 2 + 2), view.maxX - w / 2 - plusW - 2),
                                 y: card ? at.y - cardLift - h / 2 : at.y)
            // A nested chain's header with no clear slot is hidden (juancode-qx6v): below 50% the
            // camera shrinks the layout, not the chrome; its parent's header still names the chain.
            guard let dock = slide(tab, at: center, width: w, trailing: plusW, height: h,
                                   scene: scene, camera: cam, taken: taken, view: view) ?? (tab.kind == .subchain ? nil : center)
            else { continue }
            let rect = CGRect(x: dock.x - w / 2, y: dock.y - h / 2, width: w, height: h)
            // "+ Task" lines up with a card's first line.
            let plusY = card ? rect.minY + 12.5 : dock.y
            let visible = view.intersects(rect) || (plusW > 0 && view.intersects(CGRect(x: rect.maxX + 6, y: plusY - 10, width: plusWidth, height: 20)))
            if visible {
                let edge = tab.project.map { AgentMapStyle.project($0).opacity(0.35) } ?? .white.opacity(card ? 0.1 : 0.08)
                if card, let bottom {
                    if marks == nil { marks = PebbleArt.resolveMarks(c) }
                    drawCard(&c, top: resolved, bottom: bottom, mark: tab.provider.flatMap { marks?[$0] },
                             width: w, center: dock, edge: edge)
                } else {
                    _ = drawPill(&c, resolved, width: w, at: dock, height: h, edge: edge)
                }
            }
            taken.append(rect)
            if visible, let slug = tab.chain { shelfRects?.tabs.append((rect, .chains([slug]))) }
            if tab.kind == .chain, let slug = tab.chain, slug == selectedChain {
                let plusRect = CGRect(x: rect.maxX + 6, y: plusY - 10, width: plusWidth, height: 20)
                if visible {
                    _ = drawPill(&c, plusResolved, width: plusWidth, at: CGPoint(x: rect.maxX + 6, y: plusY),
                                 height: 20, leading: true)
                    shelfRects?.addTasks.append((plusRect, slug))
                }
                taken.append(plusRect)
            }
        }
        for chip in scene.shelfChips {
            let at = cam.toScreen(chip.at)
            guard view.contains(at) else { continue }
            let font = Font.system(size: 10.5)
            var pieces: [Piece] = [.text("✓", .system(size: 10.5, weight: .bold), AgentMapStyle.color(.done)), .gap(4),
                                   .text("\(chip.sessions.count) finished", font, tabTitle.opacity(0.85))]
            if cam.zoom >= shelfDotsZoom {
                pieces.append(.gap(3))
                for s in chip.sessions.prefix(5) { pieces += [.gap(2), .pebble(s)] }
            }
            pieces += [.text(" · " + (chip.expanded ? "Hide" : "Show"), font, AgentMapStyle.labelDim)]
            let rect = pill(&c, pieces, at: at, height: 20)
            taken.append(rect)
            shelfRects?.chips.append((rect, chip.hosts, chip.expanded))
        }
        return taken
    }
}

/// A project territory panned out of view: one click travels back to it.
struct AgentMapProjectEdgeChip: View {
    let territory: AgentMapScene.Territory
    /// The territory's centre on screen, to point the arrow.
    let toward: CGPoint
    let size: CGSize
    let travel: () -> Void

    var body: some View {
        let tint = AgentMapStyle.project(territory.project)
        return Button(action: travel) {
            HStack(spacing: 6) {
                Circle().fill(tint).frame(width: 7, height: 7)
                Text(MapProjects.name(territory.project)).font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(AgentMapChrome.tabTitle).lineLimit(1)
                Text("\(territory.sessions)").font(.system(size: 11).monospacedDigit()).foregroundStyle(AgentMapStyle.labelDim)
                if territory.working > 0 {
                    Text("\(territory.working)").font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(AgentMapStyle.color(.working))
                }
                if territory.needsYou > 0 {
                    Text("\(territory.needsYou)").font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(AgentMapStyle.color(.needsYou))
                }
                Image(systemName: AgentMapChrome.directionArrow(toward: toward, in: size))
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(tint)
            }
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(Capsule().fill(AgentMapChrome.tabSurface))
            .overlay(Capsule().strokeBorder(tint.opacity(0.45)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).clickCursor()
        .help("Go to \(MapProjects.name(territory.project))")
        .accessibilityLabel("\(MapProjects.name(territory.project)), \(territory.sessions) sessions. Go to it")
    }
}
