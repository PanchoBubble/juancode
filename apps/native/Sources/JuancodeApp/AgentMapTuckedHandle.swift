import JuancodeCore
import SwiftUI

// The tucked-session edge tab (designs/agents-at-work-v3-fable.fig, 'Tucked Session & Panel
// Motion', with Neon's hover peek): a notch on the map's trailing edge, or on the leading seam
// of an open side panel, that resumes a session tucked by a canvas click. The newest tucked
// session gets the full notch, up to two earlier ones a slim tab each.

/// What a tucked session's panel remembers for its resume.
struct AgentMapTuckedPanel: Equatable, Sendable {
    var tab: AgentMapSessionPanel.Tab
    var width: AgentMapPanelWidth
}

typealias AgentMapTucks = AgentMapTuckState<AgentMapTuckedPanel>

/// Fable v3's warm tab tints by state.
enum AgentMapTuckStyle {
    struct Tint {
        var fill: Color
        var accent: Color
    }

    static let working = Tint(fill: Color(red: 0.1647, green: 0.1490, blue: 0.0941),
                              accent: Color(red: 232 / 255, green: 194 / 255, blue: 84 / 255))
    static let needsYou = Tint(fill: Color(red: 0.2000, green: 0.1412, blue: 0.1020),
                               accent: Color(red: 240 / 255, green: 150 / 255, blue: 94 / 255))
    static let failed = Tint(fill: Color(red: 44 / 255, green: 24 / 255, blue: 26 / 255),
                             accent: Color(red: 230 / 255, green: 112 / 255, blue: 121 / 255))
    static let done = Tint(fill: Color(red: 24 / 255, green: 35 / 255, blue: 27 / 255),
                           accent: Color(red: 123 / 255, green: 201 / 255, blue: 125 / 255))
    static let borderOpacity = 0.69

    static func tint(_ s: MapState) -> Tint {
        switch s {
        case .needsYou: needsYou
        case .failed: failed
        case .done, .exited: done
        default: working
        }
    }

    /// The live cue under the title: the latest tool when it is known, else the state's word.
    static func cue(_ s: MapSession, tool: String?) -> String {
        switch s.status.state {
        case .needsYou: "asks you"
        case .failed: s.exitCode.map { "exit \($0)" } ?? "failed"
        case .done: "finished"
        case .exited: s.exitCode.map { "exit \($0)" } ?? "exited"
        default: tool ?? AgentMapStyle.name(s.status.state).lowercased()
        }
    }
}

struct AgentMapTuckedHandle: View {
    static let animationInterval: TimeInterval = 1.0 / 24

    static func shouldAnimate(state: MapState, reduceMotion: Bool, scenePhase: ScenePhase, covered: Bool) -> Bool {
        !reduceMotion && scenePhase == .active && !covered && PebbleMotion.loops(state)
    }

    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    /// Newest first; only those on the map now.
    let sessions: [MapSession]
    /// The width the panel will open at, for the 40% pull.
    let pullWidth: Double
    /// True when an opaque overlay completely covers the handle so its clock stops.
    var covered: Bool = false
    let tool: (String) -> String?
    let resume: (String) -> Void
    let dismiss: (String) -> Void
    /// Rings the hovered tab's pebble on the map; nil when the pointer leaves.
    let hover: (String?) -> Void

    @State private var hovering: String?
    @State private var pull = 0.0
    @State private var handingOff: MapSession?

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if let primary = sessions.first {
                row(primary) { notch(primary) }
            }
            ForEach(sessions.dropFirst().prefix(2), id: \.id) { s in
                row(s) { slim(s) }
            }
        }
        .background {
            // ⌘1…⌘3 resume the stacked tabs from the map.
            ForEach(Array(sessions.prefix(3).enumerated()), id: \.element.id) { i, s in
                Button("Resume \(s.title)") { resume(s.id) }
                    .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
                    .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
            }
        }
        .confirmationDialog("Hand off “\(handingOff?.title ?? "")” to a fresh session?",
                            isPresented: Binding(get: { handingOff != nil }, set: { if !$0 { handingOff = nil } }),
                            titleVisibility: .visible) {
            Button("Hand Off") { handingOff.map { model.handOffSession($0.id) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It writes a short note first, which can take up to 15 minutes. The new session "
                 + "starts in the same checkout with the note, then this one goes to sleep.")
        }
    }

    /// A tab with its hover peek to the left; the pair is one hover region so the peek stays reachable.
    private func row(_ s: MapSession, @ViewBuilder tab: () -> some View) -> some View {
        HStack(alignment: .center, spacing: 8) {
            if hovering == s.id { peek(s).transition(.opacity) }
            tab()
                // A tab whose session asks for you leans out of the edge.
                .offset(x: s.status.state == .needsYou ? -6 : 0)
                .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.5), value: s.status.state)
                .contextMenu { menu(s) }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(s.title), \(s.provider.rawValue), \(AgentMapStyle.name(s.status.state)), tucked. Press Return to resume.")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { resume(s.id) }
        }
        .onHover { inside in
            hovering = inside ? s.id : (hovering == s.id ? nil : hovering)
            hover(hovering)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
    }

    private func notch(_ s: MapSession) -> some View {
        let tint = AgentMapTuckStyle.tint(s.status.state)
        return VStack(spacing: 6) {
            Image(systemName: "chevron.left.2").font(.system(size: 10, weight: .bold)).foregroundStyle(tint.accent)
            pebble(s, diameter: 26).frame(width: 34, height: 34)
            Text(s.title).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
                .lineLimit(2).multilineTextAlignment(.center)
            Text(AgentMapTuckStyle.cue(s, tool: tool(s.id))).font(.system(size: 9.5)).foregroundStyle(tint.accent)
                .lineLimit(1)
        }
        .padding(.horizontal, 6).padding(.vertical, 10)
        .frame(width: 72, height: 132)
        .background(tabShape.fill(tint.fill))
        .overlay(tabShape.strokeBorder(tint.accent.opacity(AgentMapTuckStyle.borderOpacity), lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 20, x: -6)
        .contentShape(tabShape)
        .offset(x: -pull)
        .onTapGesture { resume(s.id) }
        .gesture(DragGesture(minimumDistance: 4)
            .onChanged { pull = max(0, -$0.translation.width) }
            .onEnded { v in
                let opens = AgentMapTucks.dragShouldOpen(dragDistance: -v.translation.width, panelWidth: pullWidth)
                if opens { pull = 0; resume(s.id) } else {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.8)) { pull = 0 }
                }
            })
        .clickCursor()
        .help("Resume \(s.title) (Return, ⌘1); drag left to pull it open")
    }

    private func slim(_ s: MapSession) -> some View {
        let tint = AgentMapTuckStyle.tint(s.status.state)
        return Button { resume(s.id) } label: {
            pebble(s, diameter: 14).frame(width: 18, height: 18)
                .frame(width: 26, height: 44)
                .background(tabShape.fill(tint.fill))
                .overlay(tabShape.strokeBorder(tint.accent.opacity(AgentMapTuckStyle.borderOpacity), lineWidth: 1))
        }
        .buttonStyle(.plain).clickCursor()
        .help("Resume \(s.title)")
    }

    /// The peek card: full title, live cue, Pull open and the dismiss.
    private func peek(_ s: MapSession) -> some View {
        let tint = AgentMapTuckStyle.tint(s.status.state)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Text(s.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(AgentMapStyle.label)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                MapCloseButton(glyph: 9, side: 20) { dismiss(s.id) }
                    .foregroundStyle(AgentMapStyle.labelDim).clickCursor()
                    .help("Close: take it off the edge").accessibilityLabel("Close \(s.title)")
            }
            Text([s.provider.rawValue, AgentMapTuckStyle.cue(s, tool: tool(s.id))].joined(separator: " · "))
                .font(.system(size: 10.5)).foregroundStyle(tint.accent).lineLimit(1)
            Button { resume(s.id) } label: {
                Text("Pull open").font(.system(size: 11, weight: .semibold)).foregroundStyle(AgentMapStyle.ink)
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(tint.accent))
            }
            .buttonStyle(.plain).clickCursor()
        }
        .padding(10)
        .frame(width: 220, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(tint.fill))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(tint.accent.opacity(AgentMapTuckStyle.borderOpacity)))
        .shadow(color: .black.opacity(0.5), radius: 20, x: -6)
    }

    @ViewBuilder private func menu(_ s: MapSession) -> some View {
        Button("Resume") { resume(s.id) }
        if model.splitTarget(for: s.id) != nil {
            Button("Open in Split") { model.openInSplit(s.id) }
        }
        if TerminalBackend.shared.useGhostty, model.liveSession(s.id) != nil,
           !model.sessionPopOuts.poppedOut.contains(s.id) {
            Button("Pop Out") {
                let id = s.id, title = s.title
                model.sessionPopOuts.popOut(id) { SessionPopOuts.window(for: id, title: title, model: model) }
            }
        }
        if model.sessions.first(where: { $0.id == s.id })?.kind == .agent, model.isLive(s.id) {
            Button("Hand Off…") { handingOff = s }.disabled(model.handoffsInFlight.contains(s.id))
        }
        Divider()
        Button("Close") { dismiss(s.id) }
    }

    /// The live pebble: loops at 24 fps while visible and active, and pauses completely when
    /// Reduce Motion is on, the window is inactive, covered, or the state does not loop.
    @ViewBuilder private func pebble(_ s: MapSession, diameter: Double) -> some View {
        let markImage = diameter >= PebbleArt.markTier
            ? ProviderIcon.templateImage(for: s.provider)
                .map { Image(nsImage: $0).renderingMode(.template).interpolation(.high) }
            : nil
        if Self.shouldAnimate(state: s.status.state, reduceMotion: reduceMotion, scenePhase: scenePhase, covered: covered) {
            TimelineView(.animation(minimumInterval: Self.animationInterval)) { t in
                pebbleCanvas(s, diameter: diameter, time: t.date.timeIntervalSinceReferenceDate, markImage: markImage)
            }
        } else {
            pebbleCanvas(s, diameter: diameter, time: nil, markImage: markImage)
        }
    }

    private func pebbleCanvas(_ s: MapSession, diameter: Double, time: Double?, markImage: Image?) -> some View {
        Canvas { ctx, size in
            var marks: [ProviderId: GraphicsContext.ResolvedImage] = [:]
            if let markImage {
                var resolved = ctx.resolve(markImage)
                resolved.shading = .color(AgentMapStyle.providerInk)
                marks[s.provider] = resolved
            }
            PebbleArt.draw(&ctx, status: s.status, provider: s.provider,
                           at: CGPoint(x: size.width / 2, y: size.height / 2), diameter: diameter,
                           time: time, marks: marks)
        }
    }

    private var tabShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(topLeadingRadius: 10, bottomLeadingRadius: 10, bottomTrailingRadius: 0, topTrailingRadius: 0)
    }
}
