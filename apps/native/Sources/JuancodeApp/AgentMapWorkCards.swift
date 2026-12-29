import JuancodeCore
import JuancodeWire
import SwiftUI

// The small parts the Lanes list and its Past work page share (designs/list-view-split.fig).

/// The design's warm card inks; state colours stay in `AgentMapStyle`.
enum WorkStyle {
    static let muted = Color(white: 0.63)
    static let openRow = Color(red: 0.204, green: 0.165, blue: 0.145)

    static func childColor(_ status: ChainStatus) -> Color {
        switch status {
        case .working: AgentMapStyle.color(.working)
        case .idle: AgentMapStyle.color(.stalled)
        case .needsYou, .blocked: WorkspaceTheme.accent
        case .done, .stopped: Color(white: 0.48)
        }
    }

    static let cardFill = Color(red: 0.133, green: 0.125, blue: 0.137)
    static let cardEdge = Color(red: 0.204, green: 0.196, blue: 0.212)
    static let needsFill = Color(red: 0.173, green: 0.129, blue: 0.106)
    static let accentEdge = Color(red: 0.478, green: 0.310, blue: 0.208)
    static let selectedFill = Color(red: 0.204, green: 0.149, blue: 0.122)
}

struct WorkStatusIcon: View {
    let status: ChainStatus

    var body: some View {
        Group {
            switch status {
            case .needsYou, .blocked:
                Image(systemName: status == .needsYou ? "questionmark.circle.fill" : "exclamationmark.circle.fill")
                    .resizable().foregroundStyle(WorkspaceTheme.accent)
            case .working:
                Circle().strokeBorder(AgentMapStyle.color(.working).opacity(0.25), lineWidth: 4)
                    .overlay {
                        Circle().inset(by: 2).trim(from: 0, to: 0.3)
                            .stroke(AgentMapStyle.color(.working), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
            case .idle:
                Circle().strokeBorder(AgentMapStyle.color(.idle), lineWidth: 3).padding(3)
            case .done:
                Image(systemName: "checkmark").font(.system(size: 21, weight: .bold)).foregroundStyle(AgentMapStyle.color(.done))
            case .stopped:
                RoundedRectangle(cornerRadius: 3).fill(.gray).padding(4)
            }
        }.frame(width: 24, height: 24)
    }
}

struct WorkContextRing: View {
    let percent: Int
    var size: CGFloat = 20
    var showsPercent = true

    var body: some View {
        HStack(spacing: size / 2) {
            Circle().strokeBorder(.white.opacity(0.15), lineWidth: 3)
                .overlay {
                    Circle().inset(by: 1.5).trim(from: 0, to: CGFloat(min(max(percent, 0), 100)) / 100)
                        .stroke(percent >= 70 ? WorkspaceTheme.accent : WorkspaceTheme.secondary,
                                style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }.frame(width: size, height: size)
            if showsPercent { Text("\(percent)%") }
        }
        .fixedSize().foregroundStyle(WorkspaceTheme.secondary)
        .accessibilityElement(children: .ignore).accessibilityLabel("Context \(percent) percent used")
    }
}

struct WorkCard: ViewModifier {
    var selected = false

    func body(content: Content) -> some View {
        content
            .background(WorkStyle.cardFill, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8)
                .strokeBorder(selected ? WorkspaceTheme.accent : WorkStyle.cardEdge))
    }
}

struct WorkButtonStyle: ButtonStyle {
    enum Kind { case primary, accent, quiet }
    var kind = Kind.quiet
    var height = 24.0
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(kind == .primary ? AgentMapStyle.ink : kind == .accent ? WorkspaceTheme.accent : AgentMapStyle.label.opacity(0.8))
            .padding(.horizontal, 9).frame(height: height)
            .background(kind == .primary ? WorkspaceTheme.accent : kind == .accent ? WorkStyle.selectedFill : Color.white.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6)
                .strokeBorder(kind == .accent ? WorkStyle.accentEdge : Color.white.opacity(0.08)))
            .contentShape(Rectangle())
            .opacity(!isEnabled ? 0.45 : configuration.isPressed ? 0.7 : 1)
            .clickCursor()
    }
}

struct LeadTag: View {
    var body: some View {
        Text("LEAD").font(.system(size: 9, weight: .bold)).foregroundStyle(WorkspaceTheme.accent)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(WorkStyle.selectedFill, in: RoundedRectangle(cornerRadius: 3)).fixedSize()
    }
}

/// How full a session's context is: a short bar and its percent, warmer as it fills.
struct ContextUse: View {
    let percent: Int
    var lead = false

    private var color: Color {
        percent >= 85 ? WorkspaceTheme.accent : percent >= 70 ? AgentMapStyle.color(.working) : AgentMapStyle.color(.done)
    }

    var body: some View {
        HStack(spacing: 5) {
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.14))
                Capsule().fill(color).frame(width: 24 * Double(min(max(percent, 0), 100)) / 100)
            }.frame(width: 24, height: 4)
            Text("\(lead ? "lead " : "")\(percent)%").monospacedDigit()
                .foregroundStyle(percent >= 70 ? color : AgentMapStyle.labelDim)
        }
        .fixedSize()
        .help("Context used\(lead ? " in the lead session" : "")")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(lead ? "Lead context" : "Context") \(percent) percent used")
    }
}

/// "3 sessions · $9.76 · ▬ lead 52%".
struct WorkFactsLine: View {
    let facts: WorkFacts

    var body: some View {
        HStack(spacing: 5) {
            Text("\(facts.sessions) session\(facts.sessions == 1 ? "" : "s")")
            if let cost = SessionUsageFormat.cost(facts.cost) {
                Text("·")
                Text(cost).fontWeight(.semibold).foregroundStyle(AgentMapStyle.label.opacity(0.85)).help("Estimated spend, every session")
            }
            if let percent = facts.contextPercent {
                Text("·")
                ContextUse(percent: percent, lead: facts.sessions > 1)
            }
        }
        .lineLimit(1).fixedSize().foregroundStyle(AgentMapStyle.labelDim)
    }
}

struct CardPaneBadge: View {
    let card: DenseMapList.Card
    let panes: [String]

    var body: some View {
        if panes.count == 2, let side = panes.firstIndex(where: card.contains) {
            PaneBadge(first: side == 0)
        }
    }
}

// Catch Control-click before AppKit routes it to the context menu.
struct SecondaryClick: NSViewRepresentable {
    let controlOnly: Bool
    let action: (() -> Void)?

    init(id: String?, split: @escaping (String) -> Void) {
        controlOnly = true
        action = id.map { id in { split(id) } }
    }

    init(action: @escaping () -> Void) {
        controlOnly = false
        self.action = action
    }

    func makeNSView(context: Context) -> Catcher { Catcher() }
    func updateNSView(_ view: Catcher, context: Context) {
        view.action = action
        view.controlOnly = controlOnly
    }

    final class Catcher: NSView {
        var controlOnly = true
        var action: (() -> Void)?
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        /// Bounds too: an unclipped view's visibleRect can reach over its neighbours.
        func claims(_ windowPoint: NSPoint) -> Bool {
            visibleRect.intersection(bounds).contains(convert(windowPoint, from: nil))
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                let right = event.type == .rightMouseDown
                guard right || event.modifierFlags.contains(.control) else { return event }
                let point = event.locationInWindow, number = event.windowNumber
                let handled = MainActor.assumeIsolated {
                    guard let self, let action = self.action, !right || !self.controlOnly,
                          self.window?.windowNumber == number,
                          !self.isHiddenOrHasHiddenAncestor, self.claims(point) else { return false }
                    action()
                    return true
                }
                return handled ? nil : event
            }
        }
    }
}

extension View {
    func pastWorkSplit(_ id: String?, split: @escaping (String) -> Void, moveBack: (() -> Void)? = nil) -> some View {
        contextMenu {
            if let id { Button("Open in Split") { split(id) } }
            if let moveBack { Button("Move back to Active", action: moveBack) }
        }
        .overlay { SecondaryClick(id: id, split: split) }
    }
}

struct PaneBadge: View {
    let first: Bool
    var body: some View {
        Text(first ? "L" : "R").font(.system(size: 10, weight: .bold)).foregroundStyle(AgentMapStyle.ink)
            .frame(width: 18, height: 18).background(WorkspaceTheme.accent, in: RoundedRectangle(cornerRadius: 4))
            .help(first ? "Open in the left pane" : "Open in the right pane")
            .accessibilityLabel(first ? "Left pane" : "Right pane")
    }
}

/// How a finished piece of work ended, from what juancode knows: never a guess from its prose.
enum PastOutcome: Equatable {
    case done, idle, stopped, blocked
    case prOpen(number: Int, url: String)

    var label: String {
        switch self {
        case .done: "Done"
        case .idle: "Idle, still open"
        case .stopped: "Stopped"
        case .blocked: "Stopped, blocked"
        case let .prOpen(number, _): "PR #\(number) open"
        }
    }

    var isUnfinished: Bool { self != .done && self != .idle }
    var color: Color { AgentMapStyle.color(isUnfinished ? .working : self == .idle ? .idle : .done) }
}

struct PastOutcomeMark: View {
    let outcome: PastOutcome
    var body: some View {
        Image(systemName: outcome == .done ? "checkmark" : "circle")
            .font(.system(size: 9, weight: .bold)).foregroundStyle(outcome.color).frame(width: 12)
            .accessibilityHidden(true)
    }
}

struct PastOutcomeLabel: View {
    let outcome: PastOutcome
    var body: some View {
        HStack(spacing: 4) {
            PastOutcomeMark(outcome: outcome)
            Text(outcome.label).fontWeight(.semibold).foregroundStyle(outcome.color)
        }.lineLimit(1).fixedSize()
    }
}

struct PastWorkActions: View {
    let continueWork: () -> Void
    let add: () -> Void
    var body: some View {
        HStack(spacing: 6) {
            Button(action: continueWork) { Label("Continue", systemImage: "arrow.counterclockwise") }
                .buttonStyle(WorkButtonStyle(kind: .accent)).help("Reopen its session where it stopped")
            AddToWorkButton(add: add)
        }.fixedSize()
    }
}

struct AddToWorkButton: View {
    var title = "+ Add to it"
    let add: () -> Void
    var body: some View {
        Button(title, action: add).buttonStyle(WorkButtonStyle()).fixedSize().help("Give it something more to do")
    }
}

/// One finished card with what the page shows about it. Text from the reply is worked out only
/// for the entries on screen: there can be hundreds.
struct PastWorkEntry: Identifiable {
    let card: DenseMapList.Card
    let facts: WorkFacts
    let origin: String
    let project: String?
    let createdAt: Int
    let watched: Bool
    let updatedAt: Int
    /// The lead's final reply, else the newest one any of its sessions left.
    let reply: AttentionItem?
    let pr: TrackedPr?
    let status: ChainStatus?

    static func newestFirst(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.watched != rhs.watched { return lhs.watched }
        return (lhs.createdAt, lhs.id) > (rhs.createdAt, rhs.id)
    }

    var id: String { card.id }
    var lead: MapSession? { card.sessions.first { $0.id == card.terminalSessionId } ?? card.sessions.first }

    init(card: DenseMapList.Card, facts: WorkFacts, origin: String, project: String?,
         createdAt: Int, watched: Bool, updatedAt: Int,
         replies: [String: AttentionItem], prs: [String: TrackedPr], status: ChainStatus?) {
        self.card = card
        self.facts = facts
        self.origin = origin
        self.project = project
        self.createdAt = createdAt
        self.watched = watched
        self.updatedAt = updatedAt
        self.status = status
        func ids(_ s: MapSession) -> [String] { [s.id] + s.predecessors }
        let leadReply = (card.sessions.first { $0.id == card.terminalSessionId } ?? card.sessions.first)
            .flatMap { ids($0).lazy.compactMap { replies[$0] }.first }
        reply = leadReply ?? card.sessions.flatMap(ids).compactMap { replies[$0] }.max { $0.createdAt < $1.createdAt }
        pr = card.sessions.lazy.flatMap(ids).compactMap { prs[$0] }.first
    }

    /// Finished work is no longer in the map's groups, so its own project names it.
    var originLabel: String { origin.isEmpty ? project.map(MapProjects.name) ?? "Oracle" : origin }
    var report: WorkReport? { (reply?.result?.output).map(WorkReport.init) }
    var summary: String? { report?.did.first }

    var outcome: PastOutcome {
        if let pr { return .prOpen(number: pr.number, url: pr.url) }
        if status == .stopped { return .stopped }
        if let output = reply?.result?.output, WorkReport.endedBlocked(output) { return .blocked }
        return lead?.status.processGone == false ? .idle : .done
    }
}

/// Which finished work the Past work page has open, nil card for the newest.
struct PastWorkTarget: Equatable {
    var card: String?
    /// 'Add to it' was pressed: the composer takes the keyboard.
    var composing = false
}
