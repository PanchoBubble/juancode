// The watching agent's badge in a tracked PR row's watcher slot, and the floating
// details it opens on hover, click or keyboard focus (juancode-y9po.1,
// designs/pr-tracking.fig "Proposed"). Fixed size, so the row never reflows.

import JuancodeCore
import SwiftUI

/// What the watching session is doing, from the session list, its activity and the
/// tracked PR's pending notifications.
enum PrWatcherState {
    case starting, needsInput, working, idle, sleeping, unavailable

    var label: String {
        switch self {
        case .starting: "Starting"
        case .needsInput: "Needs input"
        case .working: "Working"
        case .idle: "Idle"
        case .sleeping: "Sleeping"
        case .unavailable: "Session gone"
        }
    }

    var tint: Color {
        switch self {
        case .needsInput: .orange
        case .working, .starting: .blue
        case .idle, .sleeping, .unavailable: .secondary
        }
    }

    /// Whether the session can be opened or asked as it is.
    var reachable: Bool { self != .unavailable && self != .starting }
}

extension AppModel {
    func prWatcherState(_ t: TrackedPr) -> PrWatcherState {
        if isTrackPending(t) { return .starting }
        guard let meta = sessions.first(where: { $0.id == t.sessionId }) else { return .unavailable }
        if meta.status == .exited { return meta.dormant ? .sleeping : .unavailable }
        if !t.notifications.isEmpty || activity(meta.id) == .waitingInput { return .needsInput }
        return activity(meta.id) == .busy ? .working : .idle
    }
}

struct PrWatcherBadge: View {
    @Environment(AppModel.self) private var model
    let tracked: TrackedPr
    let pr: PullRequest
    let act: (PrRowAction) -> Void
    @State private var open = false
    @State private var overBadge = false
    @State private var overPopover = false
    @FocusState private var focused: Bool

    private var state: PrWatcherState { model.prWatcherState(tracked) }
    private var watcher: SessionMeta? { model.sessions.first { $0.id == tracked.sessionId } }
    private var providerName: String { watcher.map { Providers.spec(for: $0.provider).label } ?? "Watching agent" }

    var body: some View {
        Button { open.toggle() } label: { glyph }
            .buttonStyle(.plain).clickCursor()
            .focused($focused)
            .onChange(of: focused) { _, on in if on { open = true } }
            .onHover { overBadge = $0; hoverChanged() }
            .accessibilityLabel("\(providerName), \(state.label)")
            .accessibilityHint("Shows the watching agent's status and actions")
            .popover(isPresented: $open, arrowEdge: .bottom) {
                details.onHover { overPopover = $0; hoverChanged() }
            }
    }

    /// 16 pt whatever the state: a question mark when it needs you, a dot otherwise.
    private var glyph: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4).fill(state.tint.opacity(state == .needsInput || state == .working ? 0.22 : 0.1))
            switch state {
            case .needsInput: Text("?").font(.system(size: 10, weight: .bold)).foregroundStyle(.orange)
            case .working, .starting: Circle().fill(Color.blue).frame(width: 7, height: 7)
            case .idle, .sleeping: Circle().strokeBorder(Color.secondary, lineWidth: 1.2).frame(width: 7, height: 7)
            case .unavailable: Image(systemName: "circle.slash").font(.system(size: 8)).foregroundStyle(.secondary)
            }
        }
        .frame(width: 16, height: 16)
        .contentShape(Rectangle())
    }

    /// Opens after a short rest on the badge; closes once the pointer has left both the
    /// badge and the popover for a moment, so moving into the buttons keeps it open.
    private func hoverChanged() {
        let inside = overBadge || overPopover
        Task {
            try? await Task.sleep(for: .milliseconds(inside ? 250 : 400))
            guard (overBadge || overPopover) == inside else { return }
            if inside, overBadge { open = true }
            if !inside, !focused { open = false }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if let w = watcher { ProviderIcon(provider: w.provider, size: 12, tint: w.provider.brandColor) }
                Text(providerName).font(.system(size: 12, weight: .semibold))
                Text(state.label).font(.system(size: 12, weight: .medium)).foregroundStyle(state.tint)
                Spacer(minLength: 12)
                ci.font(.system(size: 11))
            }
            if state == .needsInput {
                Text(verbatim: tracked.notifications.last.map { "“\($0.message)”" } ?? "The agent is waiting at a prompt.")
                    .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            } else if state == .unavailable {
                Text("The watching session is closed. Use New Session on #\(pr.number) or track it again to start one.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                Button("Open agent") { close(); model.openTrackingSession(tracked) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!state.reachable)
                Button("Ask agent") { close(); DispatchQueue.main.async { act(.session) } }
                    .disabled(!state.reachable)
                Button("Review") { close(); act(.review) }
            }
            .controlSize(.small)
        }
        .padding(10)
        .frame(width: 300, alignment: .leading)
    }

    private func close() { open = false; overBadge = false; overPopover = false }

    @ViewBuilder private var ci: some View {
        switch pr.checks {
        case .failing: Text("CI failed").foregroundStyle(.red)
        case .pending: Text("CI running").foregroundStyle(.orange)
        case .passing: Text("CI passed").foregroundStyle(.green)
        case .none: Text("No CI").foregroundStyle(.secondary)
        }
    }
}
