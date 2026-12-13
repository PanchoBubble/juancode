import SwiftUI
import JuancodeCore

/// The sidebar's NEEDS YOU rail while the map is open (juancode-l4im.31, frame 'Overview'):
/// pinned under the session list so hundreds of sessions never scroll it away, one card per
/// pebble that needs you (the map's beacons, so the counts agree). A card travels the map to
/// its pebble and selects it, which opens the request; it highlights while that pebble is
/// selected (juancode-l4im.15).
struct AgentMapNeedsYouRail: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let map = model.agentMap
        let asks = MapAttention.requests(map)
        let nav = MapNavigation(map)
        // Every request stays listed whatever the project filter; a hidden one says so (juancode-l4im.27).
        let hidden = MapProjects.hidden(model.agentMapProjectGroups(map), showing: model.agentMapProject)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("NEEDS YOU").font(.system(size: 10, weight: .semibold)).tracking(1)
                    .foregroundStyle(SidebarStyle.textFaint)
                Spacer()
                Text("\(asks.count)").font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(asks.isEmpty ? SidebarStyle.textFaint : AgentMapStyle.color(.needsYou))
            }
            .padding(.horizontal, 4)
            if asks.isEmpty {
                Text("Nothing needs you").font(.system(size: 11.5)).foregroundStyle(SidebarStyle.textDim)
                    .padding(.horizontal, 4).padding(.bottom, 2)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(asks) {
                            card($0, chain: nav.chains[$0.id]?.last ?? nav.dispatcher(of: $0.id).flatMap { nav.titles[$0] },
                                 hidden: hidden.contains($0.id))
                        }
                    }
                }
                .scrollIndicators(.never)
                // Three cards and a peek of the fourth; the rest scroll.
                .frame(maxHeight: asks.count > 3 ? 190 : nil)
                .fixedSize(horizontal: false, vertical: asks.count <= 3)
            }
        }
        .padding(.horizontal, SidebarStyle.margin - 4).padding(.top, 10).padding(.bottom, 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Needs you, \(asks.count)")
    }

    private func card(_ s: MapSession, chain: String?, hidden: Bool) -> some View {
        let on = model.agentMapSelection.contains(s.id)
        let amber = AgentMapStyle.color(.needsYou)
        let detail = [chain ?? "Unchained", s.status.processGone ? "exited" : nil, age(s).map { shortAge($0) },
                      hidden ? "filtered out" : nil]
            .compactMap { $0 }.joined(separator: " · ")
        return Button { _ = model.focusAgentMap(s.id) } label: {
            HStack(spacing: 9) {
                Canvas { ctx, size in
                    PebbleArt.draw(&ctx, status: MapStatus(state: .needsYou, processGone: false, terminal: s.status.terminal),
                                   at: CGPoint(x: size.width / 2, y: size.height / 2), diameter: 15, pulse: nil)
                }
                .frame(width: 18, height: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(s.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(SidebarStyle.textStrong)
                        .lineLimit(1).truncationMode(.tail)
                    Text(detail).font(.system(size: 11)).foregroundStyle(SidebarStyle.textDim).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).padding(.vertical, 7)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 6).fill(on ? amber.opacity(0.14) : Color.appHairline(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(on ? amber : Color.appHairline(0.1), lineWidth: on ? 1.2 : 1))
        }
        .buttonStyle(.plain).clickCursor()
        .help(hidden ? "Hidden by the project filter: travel there to Reveal it" : s.status.terminal ? "Waiting in the terminal: travel there" : "Travel to the question on the map")
        .accessibilityLabel("\(s.title), \(detail)")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// When the request opened: its question, else the session's last change (ms epoch).
    private func age(_ s: MapSession) -> Int? {
        let ids = Set([s.id] + s.predecessors)
        if let q = model.assistantQuestions.filter({ $0.source.sessionId.map(ids.contains) == true }).map(\.createdAt).min() { return q }
        if let p = model.sessionProseQuestions.first(where: { ids.contains($0.session.id) }) { return p.question.at }
        return model.sessions.first { $0.id == s.id }?.updatedAt
    }
}
