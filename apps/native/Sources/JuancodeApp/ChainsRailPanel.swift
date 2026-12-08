import SwiftUI
import JuancodeCore

// The right panel's Chains tab (state A, docs/design/right-panel/): one card per chain,
// ordered by the attention model (`chainsPanel`): what needs you, then the running
// chains collapsed to one line, then "N inactive chains · Show". A click opens the
// chain view; close and reopen sit on hover and in the context menu. The writes go
// through AppModel's chain passthroughs and the list follows the daemon's broadcast,
// so a close shows up here when the book says so, never optimistically.

struct ChainsRailPanel: View {
    @Environment(AppModel.self) private var model
    @AppStorage("chains.rail.showInactive") private var showInactive = false

    var body: some View {
        let panel = chainsPanel(model.chains, live: model.rightPanelLive)
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if !model.supportsChains {
                        note("This core doesn't keep chains.")
                    } else if panel.needsYou.isEmpty && panel.running.isEmpty {
                        note(panel.inactive.isEmpty
                             ? "No chains yet. Tag sessions, PRs and tickets into one to group related work."
                             : "No active chains.")
                    }
                    if !panel.needsYou.isEmpty {
                        header("Needs you", panel.needsYou.count)
                        ForEach(panel.needsYou) { ChainRailRow(row: $0, expanded: true) }
                    }
                    if !panel.running.isEmpty {
                        header("Running", panel.running.count)
                        ForEach(panel.running) { ChainRailRow(row: $0) }
                    }
                    if !panel.inactive.isEmpty {
                        inactiveToggle(count: panel.inactive.count)
                        if showInactive {
                            ForEach(panel.inactive) { ChainRailRow(row: $0) }
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            if model.supportsChains {
                HStack {
                    Button("Start loop…", systemImage: "arrow.triangle.2.circlepath") { model.startLoop() }
                        .buttonStyle(.bordered).controlSize(.small).font(.system(size: 11))
                        .help("Start an orchestrator on a goal; it gets its own chain")
                        .clickCursor()
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
        }
    }

    private func header(_ title: String, _ count: Int) -> some View {
        Text("\(title) · \(count)")
            .font(.system(size: 9, weight: .semibold))
            .textCase(.uppercase).tracking(0.5)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 3)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12).padding(.vertical, 6)
    }

    private func inactiveToggle(count: Int) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "archivebox").font(.system(size: 10))
            Text(count == 1 ? "1 inactive chain" : "\(count) inactive chains")
            Spacer(minLength: 0)
            Button(showInactive ? "Hide" : "Show") {
                withAnimation(.snappy(duration: 0.2)) { showInactive.toggle() }
            }
            .buttonStyle(.borderless)
            .help(showInactive ? "Hide closed chains" : "Show closed chains, to reopen one")
            .clickCursor()
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 3)
    }
}

/// One chain. Expanded (it needs you): tag and name, epic chip, progress bar with its
/// caption, and the Plan › Build › Test strip. Otherwise one line with a mini bar and
/// n/m. Open on click, close or reopen on hover and from the context menu; also a drop
/// target for tagging items into it.
private struct ChainRailRow: View {
    @Environment(AppModel.self) private var model
    let row: ChainPanelRow
    var expanded = false
    @State private var hovering = false
    @State private var targeted = false

    private var chain: Chain { row.chain }

    var body: some View {
        let open = model.chainView?.slug == chain.slug
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                // The row is the click target; the badge only labels it.
                ChainBadge(chain: chain, opens: false, size: 10)
                Spacer(minLength: 0)
                if expanded {
                    let asks = row.questions.count + row.failingPrs.count
                    Text("\(asks)")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .frame(minWidth: 14, minHeight: 14)
                        .background(Circle().fill(Color.orange))
                        .help(askHelp)
                } else {
                    ChainProgressBar(progress: row.progress).frame(width: 40, height: 3)
                    Text("\(row.progress.done)/\(row.progress.total)")
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                // Always laid out, only shown on hover: inserting it grew the row and
                // shifted every row under it.
                stateButton
                    .opacity(hovering ? 1 : 0)
                    .allowsHitTesting(hovering)
            }
            if expanded {
                ChainProgressBar(progress: row.progress).frame(height: 4)
                HStack(spacing: 6) {
                    Text(row.progress.caption)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if let epic = chain.epic { epicChip(epic) }
                }
                if row.plan.total + row.build.total + row.test.total > 0 { stages }
            }
        }
        .padding(.horizontal, 8).padding(.vertical, expanded ? 8 : 5)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(open ? Color.appSelection : Color.appHairline(hovering || expanded ? 0.1 : 0)))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
            .strokeBorder(Color.accentColor, lineWidth: 1.5)
            .opacity(targeted ? 1 : 0))
        .opacity(chain.isActive ? 1 : 0.6)
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
        .onTapGesture { model.openChain(slug: chain.slug) }
        .onHover { hovering = $0 }
        .clickCursor()
        .help(chain.isActive ? "Open chain \(chain.name)" : "Open chain \(chain.name) (closed)")
        .contextMenu {
            Button("Open Chain") { model.openChain(slug: chain.slug) }
            Button("Show Details…") { model.showChainDetail(slug: chain.slug) }
            if chain.isActive {
                Button("Close Chain") { close() }
            } else {
                Button("Reopen Chain") { reopen() }
            }
        }
        .dropDestination(for: String.self) { items, _ in
            targeted = false
            return ChainDrop.accept(items, into: chain, model: model)
        } isTargeted: { targeted = $0 && chain.isActive }
    }

    private var askHelp: String {
        var parts: [String] = []
        if !row.questions.isEmpty { parts.append(row.questions.count == 1 ? "1 open question" : "\(row.questions.count) open questions") }
        if !row.failingPrs.isEmpty { parts.append(row.failingPrs.count == 1 ? "1 PR failing CI" : "\(row.failingPrs.count) PRs failing CI") }
        return parts.joined(separator: " · ")
    }

    /// The epic's short id ("i2hv" for "juancode-i2hv"); the full id in the tooltip.
    private func epicChip(_ epic: String) -> some View {
        Text(epic.split(separator: "-").last.map(String.init) ?? epic)
            .font(.system(size: 9, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Capsule().fill(Color.appHairline(0.12)))
            .help("Epic \(epic)")
    }

    private var stages: some View {
        HStack(spacing: 4) {
            stage("Plan", "checklist", row.plan)
            Image(systemName: "chevron.right").font(.system(size: 7)).foregroundStyle(.tertiary)
            stage("Build", "hammer", row.build)
            Image(systemName: "chevron.right").font(.system(size: 7)).foregroundStyle(.tertiary)
            stage("Test", "flask", row.test)
        }
    }

    private func stage(_ title: String, _ icon: String, _ s: RoleStage) -> some View {
        let finished = s.total > 0 && s.done == s.total
        return HStack(spacing: 3) {
            Image(systemName: finished ? "checkmark" : icon).font(.system(size: 9))
            Text(title)
            if s.total > 0 && !finished { Text("\(s.total)").foregroundStyle(.secondary) }
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(finished ? Color.green : s.total > 0 ? Color.primary : Color.secondary)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 4).fill(Color.appHairline(0.08)))
        .help(s.total == 0 ? "No \(title.lowercased()) sessions" : "\(s.done) of \(s.total) done")
    }

    private var stateButton: some View {
        Button {
            chain.isActive ? close() : reopen()
        } label: {
            Image(systemName: chain.isActive ? "xmark" : "arrow.uturn.backward")
                .font(.system(size: 9, weight: .semibold))
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(chain.isActive ? "Close chain — it keeps its members and can be reopened"
                             : "Reopen chain")
        .clickCursor()
    }

    private func close() {
        // Closing the chain on screen leaves its view, like any other way out of it.
        if model.chainView?.slug == chain.slug { model.exitChain() }
        Task { await model.closeChain(chain.slug) }
    }

    private func reopen() {
        Task { await model.reopenChain(chain.slug) }
    }
}

/// Done green, working dark green, waiting on you blue, not started grey, each segment
/// as wide as its share of the chain's worker sessions.
private struct ChainProgressBar: View {
    let progress: ChainProgress

    var body: some View {
        let parts: [(Int, Color)] = [
            (progress.done, .green), (progress.working, Color.green.opacity(0.45)),
            (progress.waiting, .blue), (progress.notStarted, Color.appHairline(0.25)),
        ]
        GeometryReader { geo in
            HStack(spacing: 1) {
                if progress.total == 0 {
                    Capsule().fill(Color.appHairline(0.25))
                }
                ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                    if part.0 > 0 {
                        Capsule().fill(part.1)
                            .frame(width: max(0, geo.size.width * CGFloat(part.0) / CGFloat(max(progress.total, 1)) - 1))
                    }
                }
            }
        }
    }
}

/// What dropping onto a chain row tags into it. The app's drags carry plain strings;
/// today a sidebar session row (its session id) is the one that names a taggable item.
/// Other kinds (PR rows, tickets) can learn to drop here by teaching this one place.
enum ChainDrop {
    @MainActor
    static func accept(_ items: [String], into chain: Chain, model: AppModel) -> Bool {
        guard chain.isActive else { return false }
        let ids = items.filter { id in
            model.sessions.contains { $0.id == id }
                && !chain.contains(ChainMemberRef(kind: .session, ref: id))
        }
        guard !ids.isEmpty else { return false }
        Task {
            for id in ids { await model.setChain(chain.slug, for: .session, ref: id) }
        }
        return true
    }
}

extension AppModel {
    /// What the right panel's attention model reads from live state (juancode-gxoe.4).
    var rightPanelLive: RightPanelLive {
        RightPanelLive(
            handoffs: chainHandoffs.handoffs,
            sessions: Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }),
            activity: activities,
            prChecks: tracked.mapValues(\.snapshot.checks))
    }

    /// What in `chain`, or any chain nested under it, is waiting on you: sessions at a
    /// prompt, tracked PRs with an open decision.
    func chainAttention(_ chain: Chain) -> ChainAttention {
        ChainAttention(chains.subtree(of: chain.slug, surfaced: false),
                       waiting: { activity($0) == .waitingInput },
                       deciding: { tracked[$0].map { !$0.notifications.isEmpty } ?? false })
    }
}
