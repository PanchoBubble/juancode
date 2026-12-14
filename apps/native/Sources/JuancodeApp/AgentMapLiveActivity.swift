import SwiftUI
import JuancodeCore
import JuancodeWire

// Live work is never hidden behind focus (designs/agents-at-work-v3-fable.fig, 'Overview' and
// 'Mid Zoom & Live Activity'): the LIVE NOW strip under the top bar, a cue under every live
// pebble, and a question pill beside every waiting one.

/// Fable v3's warm palette for live work.
enum AgentMapLiveStyle {
    static let ask = AgentMapStyle.color(.needsYou)  // #F0965E
    static let work = AgentMapStyle.color(.working)  // #E8C254
    static let askCore = AgentMapStyle.needsCore  // #3A2719
    static let askText = Color(red: 1.0, green: 0.8510, blue: 0.7608)  // #FFD9C2
}

/// The latest tool of each session the map shows. The daemon pushes a session's recent rows as
/// they move (`toolRecords`, juancode-m3mt.21); a session nothing was pushed for yet is read once.
/// Only a core that does not push is polled, on the old slow cadence.
@MainActor @Observable final class AgentMapLiveActions {
    /// Each session's recent rows, as the last push or read gave them.
    private(set) var records: [String: [MapCurrentAction.Record]] = [:]
    /// When the rows last moved: the clock the cues' elapsed times read.
    private(set) var readAt = Date()
    static let cadenceMs = 2500
    /// Reads per round, one at a time, so neither the main actor nor the daemon queues up.
    static let maxReads = 12

    /// The session's latest tool; `live`: it is working right now.
    func action(_ id: String, live: Bool) -> MapCurrentAction? {
        records[id].flatMap { MapCurrentAction.from($0, live: live) }
    }

    /// A push or a read answered: keep it only when it moved, so an equal push redraws nothing.
    func apply(_ id: String, _ rows: [MapCurrentAction.Record]) {
        guard records[id] != rows else { return }
        records[id] = rows
        readAt = Date()
    }

    /// Forget every row: a map that stops following pushes must not trust what it kept.
    func reset() { if !records.isEmpty { records = [:] } }

    /// Runs until cancelled (`.task(id:)`). With `pushed`, reads each planned session once
    /// and only if nothing was pushed for it; otherwise reads them all every `cadenceMs`.
    func poll(_ plan: Plan, pushed: Bool, read: (String) async throws -> [MapCurrentAction.Record]) async {
        guard !plan.ids.isEmpty else { return }
        // A pan changes the plan often: only a plan that holds still for a moment reads.
        await Nap.ms(300)
        while !Task.isCancelled {
            for id in plan.ids.prefix(Self.maxReads) where !pushed || records[id] == nil {
                guard let rows = try? await read(id) else { continue }
                if Task.isCancelled { return }
                apply(id, rows)
            }
            if pushed { return }
            // The clock is observed: a round that moved nothing advances it only for a running timer.
            if records.values.contains(where: { $0.contains { $0.atMs != nil } }) { readAt = Date() }
            await Nap.ms(Self.cadenceMs)
        }
    }

    struct Plan: Equatable {
        var ids: [String]
    }

    /// What to read: every live pebble on screen, then the strip's working chips. A new plan
    /// (a pan, a state change) restarts the poll; an empty one stops it.
    static func plan(_ map: AgentMap, onScreen: (String) -> Bool) -> Plan {
        let live = map.sessions.filter { $0.status.state == .working || $0.status.state == .starting }
        let seen = live.filter { onScreen($0.id) }.map(\.id)
        let strip = live.prefix(AgentMapLiveStrip.maxWorking).map(\.id).filter { !seen.contains($0) }
        return Plan(ids: seen + strip)
    }
}

/// The first line of a session's open question, nil when it only waits in its terminal.
@MainActor func agentMapQuestionSnippet(_ s: MapSession, model: AppModel) -> (text: String, at: Int)? {
    AgentMapQuestion.resolve(for: s, handoffs: model.assistantQuestions, proseQuestions: model.proseQuestions)
        .first.flatMap { q in
            q.text.split(separator: "\n").first.map { (String($0).trimmingCharacters(in: .whitespaces), q.askedAt) }
        }
}

/// The LIVE NOW strip directly under the map's top bar: Needs you first with its question,
/// then working sessions with their live tool; a chip travels to and selects its pebble.
struct AgentMapLiveStrip: View {
    nonisolated static let height: CGFloat = 34
    static let maxWorking = 6
    @Environment(AppModel.self) private var model
    let map: AgentMap
    let live: AgentMapLiveActions
    let travel: (String) -> Void
    /// Needs you outside the focus lens (juancode-tsoj.5), in map order; empty without a lens.
    var outsideFocus: [String] = []

    var body: some View {
        let asks = MapAttention.requests(map)
        let working = map.sessions.filter { $0.status.state == .working || $0.status.state == .starting }
        let now = live.readAt
        HStack(spacing: 10) {
            Text("LIVE NOW").font(.system(size: 10, weight: .bold)).tracking(0.8)
                .foregroundStyle(AgentMapStyle.labelDim).fixedSize()
            if let first = outsideFocus.first {
                // Fable: #F0965E @ 0.12 fill, @ 0.69 1 pt border, full-strength text.
                Button { travel(first) } label: {
                    Text("\(outsideFocus.count) need\(outsideFocus.count == 1 ? "s" : "") you outside focus")
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(AgentMapLiveStyle.ask)
                        .padding(.horizontal, 9).frame(height: 22)
                        .background(Capsule().fill(AgentMapLiveStyle.ask.opacity(0.12)))
                        .overlay(Capsule().strokeBorder(AgentMapLiveStyle.ask.opacity(0.69), lineWidth: 1))
                }
                .buttonStyle(.plain).clickCursor().fixedSize()
                .help("Go to the first session asking for you outside the focus")
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if asks.isEmpty && working.isEmpty {
                        Text("Nothing running").font(.system(size: 11)).foregroundStyle(AgentMapStyle.labelDim)
                    }
                    ForEach(asks) { s in
                        let q = agentMapQuestionSnippet(s, model: model)
                        chip(s, cue: "? " + (q?.text ?? "waits in its terminal"),
                             age: q.map { MapLiveCue.elapsed(sinceMs: $0.at, now: now) }, tint: AgentMapLiveStyle.ask,
                             ask: true)
                    }
                    ForEach(working.prefix(Self.maxWorking)) { s in
                        let a = live.action(s.id, live: s.status.state == .working)
                        chip(s, cue: MapLiveCue.text(s, action: a.map { var a = $0; a.atMs = nil; return a }, updatedAtMs: nil, now: now) ?? "",
                             age: a?.atMs.map { MapLiveCue.elapsed(sinceMs: $0, now: now) }, tint: AgentMapLiveStyle.work,
                             ask: false)
                    }
                    if working.count > Self.maxWorking {
                        Text("+\(working.count - Self.maxWorking) working")
                            .font(.system(size: 11, weight: .semibold)).foregroundStyle(AgentMapLiveStyle.work)
                            .padding(.horizontal, 9).frame(height: 22)
                            .background(Capsule().fill(Color.white.opacity(0.043)))
                            .overlay(Capsule().strokeBorder(AgentMapLiveStyle.work.opacity(0.333)))
                    }
                }
                .padding(.vertical, 1)
            }
        }
        .padding(.horizontal, 16).frame(height: Self.height)
        .background(AgentMapStyle.canvas.opacity(0.92))
        .overlay(alignment: .bottom) { Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Live now")
    }

    private func chip(_ s: MapSession, cue: String, age: String?, tint: Color, ask: Bool) -> some View {
        Button { travel(s.id) } label: {
            HStack(spacing: 6) {
                Circle().fill(ask ? AgentMapLiveStyle.askCore : AgentMapStyle.core)
                    .overlay(Circle().strokeBorder(tint, lineWidth: 1.5))
                    .frame(width: 10, height: 10)
                Text([s.role?.capitalized, s.title].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
                    .lineLimit(1).frame(maxWidth: 160, alignment: .leading).fixedSize(horizontal: true, vertical: false)
                if !cue.isEmpty {
                    Text(cue).font(.system(size: 11)).foregroundStyle(tint).lineLimit(1)
                        .frame(maxWidth: 220, alignment: .leading).fixedSize(horizontal: true, vertical: false)
                }
                if let age {
                    Text(age).font(.system(size: 10.5).monospacedDigit()).foregroundStyle(AgentMapStyle.labelDim)
                }
            }
            .padding(.horizontal, 9).frame(height: 22)
            .background(Capsule().fill(ask ? tint.opacity(0.122) : Color.white.opacity(0.043)))
            .overlay(Capsule().strokeBorder(tint.opacity(ask ? 0.69 : 0.333)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).clickCursor()
        .help("Go to \(s.title)")
        .accessibilityLabel("\(s.title), \(ask ? "needs you" : "working"), \(cue)\(age.map { ", \($0)" } ?? "")")
    }
}

/// The top bar's "All | Live only": Live only hides groups with nothing live, never Needs
/// you or an unacknowledged failure (`MapLiveCue.keeps`).
struct AgentMapLiveOnlyToggle: View {
    @Binding var liveOnly: Bool

    var body: some View {
        HStack(spacing: 0) {
            segment("All", on: !liveOnly) { liveOnly = false }
            segment("Live only", on: liveOnly) { liveOnly = true }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.white.opacity(0.1)))
        .fixedSize()
    }

    private func segment(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 11.5, weight: on ? .semibold : .regular))
                .foregroundStyle(on ? AgentMapStyle.label : AgentMapStyle.labelDim)
                .padding(.horizontal, 9).frame(height: 22)
                .background(RoundedRectangle(cornerRadius: 5).fill(on ? Color.white.opacity(0.1) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).clickCursor()
        .help(title == "All" ? "Every group on the map" : "Only groups with live work, a request or a failure")
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// On the map, with no hover or selection: a micro-pill cue under every live pebble, a detail
/// line up close (>= 100%), and a "? question" pill beside every waiting pebble that selects it.
struct AgentMapLiveCues: View {
    @Environment(AppModel.self) private var model
    let pebbles: [AgentMapScene.Pebble]
    let camera: AgentMapCamera
    let viewport: CGRect
    let size: CGSize
    let selected: String?
    let live: AgentMapLiveActions
    let select: (String) -> Void

    var body: some View {
        let now = live.readAt
        let close = camera.zoom >= 1
        let labelled = camera.zoom >= AgentMapCamera.labelZoom
        // Project only pebbles near the viewport once instead of O(P²) across the whole map.
        let near = viewport.insetBy(dx: -240, dy: -60)
        let projected: [(pebble: AgentMapScene.Pebble, center: CGPoint, radius: Double)] = pebbles.compactMap { p in
            let c = camera.toScreen(p.center)
            guard near.contains(c) else { return nil }
            return (p, c, p.screenDiameter(camera) / 2)
        }
        let visible = projected.filter { viewport.contains($0.center) }
        let needMeta = close || visible.contains { $0.pebble.session.status.state == .stalled }
        let metas: [String: SessionMeta] = needMeta
            ? Dictionary(model.sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            : [:]
        ZStack(alignment: .topLeading) {
            ForEach(visible, id: \.pebble.session.id) { item in
                let p = item.pebble, s = p.session, c = item.center, r = item.radius
                if s.status.state == .needsYou {
                    if s.id != selected { questionPill(s).offset(x: c.x + r + 8, y: c.y - 11) }
                } else if s.status.state != .idle || close,
                          // Overview rings show working state; pills would cover project and dispatch labels.
                          s.status.state != .working || labelled,
                          let cue = MapLiveCue.text(s, action: live.action(s.id, live: s.status.state == .working), updatedAtMs: metas[s.id]?.updatedAt, now: now),
                          Self.roomForCue(cue, id: s.id, center: c, radius: r, among: projected, labelled: labelled) {
                    VStack(spacing: 2) {
                        cuePill(cue, state: s.status.state)
                        if close, s.status.state == .working || s.status.state == .starting,
                           let detail = Self.detail(metas[s.id]) {
                            Text(detail).font(.system(size: 9.5).monospacedDigit()).foregroundStyle(AgentMapStyle.labelDim)
                                .lineLimit(1).fixedSize()
                                .shadow(color: AgentMapStyle.canvas, radius: 2)
                        }
                    }
                    .fixedSize()
                    .position(x: c.x, y: c.y + r + (labelled ? 30 : 12))
                    .allowsHitTesting(false)
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    /// A cue pill under `p` only where it would not sit over another pebble: in a packed
    /// hollow at low zoom the neighbours are too close for one.
    static func roomForCue(_ cue: String, under p: AgentMapScene.Pebble, among pebbles: [AgentMapScene.Pebble],
                           camera: AgentMapCamera, labelled: Bool) -> Bool {
        let c = camera.toScreen(p.center), r = p.screenDiameter(camera) / 2
        return roomForCue(cue, id: p.session.id, center: c, radius: r,
                          among: pebbles.map { ($0, camera.toScreen($0.center), $0.screenDiameter(camera) / 2) },
                          labelled: labelled)
    }

    private static func roomForCue(_ cue: String, id: String, center c: CGPoint, radius r: Double,
                                   among others: [(pebble: AgentMapScene.Pebble, center: CGPoint, radius: Double)],
                                   labelled: Bool) -> Bool {
        // shortcut: the pill's width is estimated from its text (about 6 pt a character at 10 pt).
        let w = min(200, Double(cue.count) * 6 + 24), y = c.y + r + (labelled ? 30 : 12)
        let pill = CGRect(x: c.x - w / 2, y: y - 8.5, width: w, height: 17)
        return !others.contains { o in
            guard o.pebble.session.id != id else { return false }
            let oc = o.center, or = o.radius
            guard pill.insetBy(dx: -or, dy: -or).contains(oc) else { return false }
            let dx = min(max(oc.x, pill.minX), pill.maxX) - oc.x
            let dy = min(max(oc.y, pill.minY), pill.maxY) - oc.y
            return dx * dx + dy * dy < or * or
        }
    }

    /// "opus-4 · 42% · slot-39": model, context use and the checkout it works in.
    static func detail(_ m: SessionMeta?) -> String? {
        guard let m else { return nil }
        let parts = [m.usage?.model ?? m.pinnedModel,
                     m.usage?.contextFraction.map { "\(Int((min(max($0, 0), 1) * 100).rounded()))%" },
                     (m.effectiveCwd as NSString).lastPathComponent]
        let shown = parts.compactMap { $0 }.filter { !$0.isEmpty }
        return shown.isEmpty ? nil : shown.joined(separator: " · ")
    }

    private func cuePill(_ text: String, state: MapState) -> some View {
        let tint = AgentMapStyle.color(state)
        return HStack(spacing: 4) {
            if state == .working { Image(systemName: "hammer.fill").font(.system(size: 8)) }
            Text(text).font(.system(size: 10, weight: .medium)).lineLimit(1)
        }
        .foregroundStyle(tint)
        .frame(maxWidth: 200)
        .padding(.horizontal, 6).frame(height: 17)
        // Neon's dark micro-pill under the tint: crisp over stems and rims without a heavy shadow.
        .background(Capsule().fill(tint.opacity(0.11)))
        .background(Capsule().fill(AgentMapStyle.canvas.opacity(0.85)))
        .fixedSize()
    }

    private func questionPill(_ s: MapSession) -> some View {
        let text = agentMapQuestionSnippet(s, model: model)?.text ?? "Waits in its terminal"
        return Button { select(s.id) } label: {
            HStack(spacing: 5) {
                Text("?").font(.system(size: 11, weight: .bold)).foregroundStyle(AgentMapLiveStyle.ask)
                Text(text).font(.system(size: 11, weight: .medium)).foregroundStyle(AgentMapLiveStyle.askText)
                    .lineLimit(1).frame(maxWidth: 200, alignment: .leading)
            }
            .padding(.horizontal, 8).frame(height: 22)
            .background(Capsule().fill(AgentMapLiveStyle.askCore))
            .overlay(Capsule().strokeBorder(AgentMapLiveStyle.ask, lineWidth: 1))
            .shadow(color: .black.opacity(0.5), radius: 8, y: 2)
            .contentShape(Capsule())
            .fixedSize()
        }
        .buttonStyle(.plain).clickCursor()
        .help("Answer \(s.title)'s question")
        .accessibilityLabel("\(s.title) asks: \(text)")
    }
}
