import JuancodeWire
import SwiftUI

/// PR state, CI and unresolved threads in one mark (juancode-v255): the PR icon (bright
/// when ready, grey when draft, purple when merged) inside a ring split by checks, green
/// for the passed share and red (failing) or amber (running, breathing) for the rest,
/// with an orange thread count at its top right.
struct PrStatusGlyph: View {
    let pr: PullRequest
    var merged = false

    var body: some View {
        ZStack {
            if !merged { ring }
            Image(systemName: merged ? "arrow.triangle.merge" : "arrow.triangle.pull")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(merged ? Color.purple : pr.draft ? Color.secondary : Color.primary)
        }
        .frame(width: 18, height: 18)
        .overlay(alignment: .topTrailing) {
            if !merged, pr.unresolvedComments > 0 { badge }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .help(label)
    }

    /// The share of checks not passed takes the rolled-up colour: the wire has no
    /// separate failed and running counts.
    private var ring: some View {
        let line: CGFloat = 1.8
        let passed = pr.checkCount > 0 ? Double(pr.passedCount) / Double(pr.checkCount)
            : pr.checks == .passing ? 1 : 0
        let rest: Color? = switch pr.checks {
        case .failing: .red
        case .pending: WorkspaceTheme.inProgress
        case .passing, .none: nil
        }
        // A lone failing/running check still gets a quarter of the ring, so it reads at a glance.
        let shown = rest != nil && passed < 1 ? min(passed, 0.75) : passed
        let gap = shown > 0 && shown < 1 ? 0.025 : 0
        return ZStack {
            if pr.checks == .none && pr.checkCount == 0 {
                Circle().stroke(Color.secondary.opacity(0.35), lineWidth: line)
            } else {
                if shown > 0 {
                    // Faded green unless every check passed, so all-green stands out.
                    Circle().trim(from: 0, to: max(shown - gap, 0.02))
                        .stroke(Color.green.opacity(shown < 1 ? 0.4 : 1), lineWidth: line)
                }
                if let rest, shown < 1 {
                    AgentWorkMotion(working: pr.checks == .pending) { phase in
                        Circle().trim(from: shown + gap, to: 1).stroke(rest, lineWidth: line)
                            .opacity(phase.map { 0.675 + 0.325 * cos($0 * 2 * .pi) } ?? 1)
                    }
                }
            }
        }
        .rotationEffect(.degrees(-90))
        .padding(line / 2)
    }

    private var badge: some View {
        Text(verbatim: pr.unresolvedComments > 99 ? "99+" : "\(pr.unresolvedComments)")
            .font(.system(size: 8, weight: .bold).monospacedDigit())
            .foregroundStyle(Color.black.opacity(0.85))
            .padding(.horizontal, 3)
            .frame(minWidth: 11, minHeight: 11)
            .background(Capsule().fill(WorkspaceTheme.accent))
            .background(Capsule().stroke(Color.appPanel, lineWidth: 2.5))
            .fixedSize()
            .offset(x: 7, y: -4)
    }

    private var label: String {
        let state = merged ? "Merged" : pr.draft ? "Draft" : "Ready"
        guard !merged else { return state }
        let ci = pr.checkCount > 0 ? "CI \(pr.passedCount)/\(pr.checkCount) passed"
            : pr.checks == .none ? "No CI" : "CI \(pr.checks.rawValue)"
        let threads = pr.unresolvedComments
        return "\(state) · \(ci)" + (threads > 0 ? " · \(threads) unresolved thread\(threads == 1 ? "" : "s")" : "")
    }
}
