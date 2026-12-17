// The toolbar's running-sessions badge: how many agents are alive right now, the
// list behind it with a kill for each one, and the global pause on top of that list.
//
// The pause used to be its own toolbar button next to this one, reading the same
// count off the same projection and drawing it in a second glyph. It is one control
// now: the number here is what a pause would sleep, and once the pause holds it is
// what a resume would bring back.
//
// It stands where the core pill used to (juancode). The pill was a permanent
// answer to a question asked about once a week — which core produced this window —
// so the count took the slot. Its colour still shows daemon health;
// Settings → Core keeps the full story.

import SwiftUI
import JuancodeClient
import JuancodeCore

struct RunningSessionsBadge: View {
    @Environment(AppModel.self) private var model
    @State private var showing = false
    /// The pause confirmation. It lives here rather than on the popover row so the
    /// dialog survives the popover closing underneath it.
    @State private var confirmingPause = false
    /// The popover's narrowing (juancode-npx3.4): a state filter and a title/project search
    /// over the same live set the badge counts. Pause all ignores both.
    @State private var filter: Filter = .all
    @State private var query = ""
    @AppStorage("sidebar.needsYou.collapsed") private var needsYouCollapsed = false

    enum Filter: String, CaseIterable { case all = "All", waiting = "Waiting", working = "Working", idle = "Idle" }

    /// Live agents, and how many are mid-turn. Both come off the model's
    /// projection: a toolbar body that filtered sessions itself would re-render on
    /// every activity edge in every session (juancode-2n0).
    ///
    /// "Running" means a live agent pty, which is the set the pause button sleeps —
    /// not the number of rows in the sidebar. Sleeping and exited rows count zero,
    /// editor panes and adopted external sessions never count, and Oracle's own
    /// hidden sessions do (they are tagged in the list so the number reconciles
    /// with what you can see).
    private var running: Int { model.runningSessionCount }
    private var busy: Int { model.busySessionCount }

    /// The global pause, folded in from the toolbar button that used to sit next to
    /// this one showing the same number in a second glyph. While it holds there is
    /// nothing running, so the badge speaks for the sleeping set instead: the count
    /// becomes what a resume would bring back, not a zero.
    private var paused: Bool { model.isGloballyPaused }
    private var pausedCount: Int { model.pausedSessionCount }

    /// What the badge counts: the live agents, or — under a global pause — the ones
    /// asleep waiting for the resume.
    private var badgeCount: Int { paused ? pausedCount : running }

    /// The core's own health still owns the colour when something is wrong with it —
    /// a stale daemon mirroring a two-hour-old core has to stay visible now that the
    /// pill is gone.
    private var coreDown: Bool { model.coreConnectionDown != nil }
    private var coreStale: Bool { model.coreSelection.daemonIsStale }

    private var tint: Color {
        if coreDown { return .red }
        if coreStale { return .yellow }
        return paused || busy > 0 ? .orange : .primary
    }

    /// Core health outranks the pause: a daemon that has gone stale or unreachable
    /// has to stay visible even while everything is asleep, so it keeps the glyph.
    private var glyph: String {
        if coreDown || coreStale { return "exclamationmark.triangle.fill" }
        if paused { return "pause.circle.fill" }
        return busy > 0 ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle"
    }

    private var badgeLabel: String {
        paused
            ? "\(pausedCount) paused session(s), all agents asleep"
            : "\(running) running session(s), \(busy) working"
    }

    private func open() {
        LocalAnalytics.track("toolbar.runningSessions")
        showing = true
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 3) {
                // Which Mac these sessions run on, whenever it is not this one (juancode-5gf0).
                if let host = model.coreSelection.remoteHost {
                    Image(systemName: "desktopcomputer")
                    Text(host.split(separator: ".").first.map(String.init) ?? host)
                        .font(.system(size: 11, weight: .semibold))
                }
                Image(systemName: glyph)
                Text("\(badgeCount)")
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
            }
            .accessibilityLabel(badgeLabel)
        }
        .foregroundStyle(tint)
        .help(helpText)
        .hintTarget(open)
        .clickCursor()
        .confirmationDialog("Pause \(running) running session(s)?",
                            isPresented: $confirmingPause, titleVisibility: .visible) {
            Button("Pause All") { model.pauseAllSessions() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Each agent is stopped and its memory freed. Resume reloads the "
                 + "conversation with --resume, so a turn that is mid-flight now is lost.")
        }
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                pauseRow
                Divider().padding(.vertical, 2)
                header
                let live = model.runningSessionMetas
                if live.isEmpty {
                    Text(paused ? "All asleep — resume brings them back." : "Nothing running.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .padding(.horizontal, 10).padding(.bottom, 8)
                } else {
                    filters(live)
                    let shown = live.filter { matches($0) }
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(shown, id: \.id) { meta in row(meta) }
                        }
                    }
                    .frame(maxHeight: 360)
                    if shown.isEmpty {
                        Text("No \(filter == .all ? "" : filter.rawValue.lowercased() + " ")sessions match.")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                    }
                    Divider().padding(.vertical, 2)
                    needsYouLink
                }
            }
            .frame(width: 360)
            .padding(.bottom, 6)
        }
    }

    /// The global pause, first thing in the popover.
    ///
    /// Pause is the per-session sleep applied to all of them, so it genuinely returns
    /// the RAM — the reason to reach for it is memory pressure or walking away. It
    /// asks first, because resume runs `--resume`, a reload rather than a
    /// continuation of the turn in flight. Resume itself is one click.
    ///
    /// With nothing to pause the row goes disabled rather than disappearing, so the
    /// popover keeps its shape whatever the app is doing.
    private var pauseRow: some View {
        Button {
            showing = false
            if paused {
                model.resumeAllSessions()
            } else {
                // One runloop turn after the popover closes: a confirmation raised in
                // the same update as the dismissal can be swallowed by it.
                DispatchQueue.main.async { confirmingPause = true }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: paused ? "play.circle.fill" : "pause.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(paused ? Color.orange : .secondary)
                    .frame(width: 18)
                Text(paused ? "Resume (\(pausedCount))" : "Pause all (\(running))")
                    .font(.system(size: 12, weight: .medium))
                Spacer(minLength: 8)
                if !paused, busy > 0 {
                    Text("\(busy) working")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 10).padding(.vertical, 7)
            .accessibilityLabel(paused
                                ? "Resume All, \(pausedCount) paused"
                                : "Pause All, \(running) running")
        }
        .buttonStyle(.plain)
        .disabled(!paused && running == 0)
        .clickCursor()
        .help(paused
              ? "Resume the \(pausedCount) session(s) the pause put to sleep"
              : "Pause all — sleep \(running) running session(s) "
                + "(\(busy) working right now) and free their memory")
    }

    /// Search plus All / Waiting / Working / Idle, each counted from `live`.
    private func filters(_ live: [SessionMeta]) -> some View {
        VStack(spacing: 6) {
            TextField("Find title or project…", text: $query)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
                // ⏎ opens the first match.
                .onSubmit { if let first = live.first(where: matches) { open(first.id) } }
            Picker("Show", selection: $filter) {
                ForEach(Filter.allCases, id: \.self) { f in
                    Text("\(f.rawValue) \(live.filter { inFilter($0, f) }.count)").tag(f)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
        .padding(.horizontal, 10).padding(.bottom, 6)
    }

    private func inFilter(_ meta: SessionMeta, _ f: Filter) -> Bool {
        switch (f, model.activity(meta.id)) {
        case (.all, _), (.waiting, .waitingInput), (.working, .busy), (.idle, .idle), (.idle, nil): return true
        default: return false
        }
    }

    private func matches(_ meta: SessionMeta) -> Bool {
        guard inFilter(meta, filter) else { return false }
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || meta.title.localizedCaseInsensitiveContains(q)
            || projectName(meta).localizedCaseInsensitiveContains(q)
    }

    private func projectName(_ meta: SessionMeta) -> String {
        model.isOracleSession(meta.id) ? "Assistant" : (model.repoRoot(forSession: meta) as NSString).lastPathComponent
    }

    /// Waiting here is every agent at a prompt; Needs you is where questions are
    /// answered. Opening it acknowledges nothing.
    private var needsYouLink: some View {
        HStack {
            Text("Waiting includes terminal prompts.")
                .font(.system(size: 10)).foregroundStyle(.secondary)
            Spacer()
            Button("Review in Needs you ›") {
                // shortcut: expands the panel at the top of the sidebar but does not scroll to it.
                needsYouCollapsed = false
                showing = false
            }
            .buttonStyle(.link).font(.system(size: 11))
            .clickCursor()
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
    }

    private func open(_ id: String) {
        // `revealSession`, not a bare selection: an Oracle row is never the
        // sidebar selection, so setting it would look like a dead click.
        model.revealSession(id)
        showing = false
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Running").font(.system(size: 12, weight: .semibold))
            Spacer(minLength: 12)
            Text(busy > 0 ? "\(busy) working" : "all resting")
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 4)
    }

    /// One live agent: click the row to go to it, click the stop button to kill its
    /// agent. Kill keeps the session, its scrollback and any worktree (see
    /// `AppModel.killSession`), so it is one click here exactly as it is in the
    /// session row's context menu — what it costs is the turn in flight.
    private func row(_ meta: SessionMeta) -> some View {
        let activity = model.activity(meta.id)
        return HStack(spacing: 8) {
            Button { open(meta.id) } label: {
                HStack(spacing: 8) {
                    Image(systemName: glyph(activity))
                        .font(.system(size: 11))
                        .foregroundStyle(colour(activity))
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 5) {
                            Text(meta.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                            // Oracle's sessions are hidden from the sidebar but counted
                            // here, so say which ones they are rather than leaving a
                            // number that doesn't add up against the rows on screen.
                            if model.isOracleSession(meta.id) {
                                Text("Assistant")
                                    .font(.system(size: 9, weight: .medium))
                                    .padding(.horizontal, 4).padding(.vertical, 1)
                                    .background(RoundedRectangle(cornerRadius: 3)
                                        .fill(Color.accentColor.opacity(0.18)))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        Text("\(projectName(meta)) · \(label(activity))")
                            .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .clickCursor()
            Button {
                model.killSession(meta.id)
            } label: {
                Image(systemName: "stop.circle").font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.red)
            .help("Kill this agent — the row, its scrollback and any worktree are kept, "
                  + "but a turn in flight is lost")
            .clickCursor()
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    private func glyph(_ activity: SessionActivity?) -> String {
        switch activity {
        case .busy: return "circle.fill"
        case .waitingInput: return "questionmark.circle.fill"
        case .idle, nil: return "circle"
        }
    }

    private func colour(_ activity: SessionActivity?) -> Color {
        switch activity {
        case .busy: return .orange
        case .waitingInput: return .yellow
        case .idle, nil: return .secondary
        }
    }

    private func label(_ activity: SessionActivity?) -> String {
        switch activity {
        case .busy: return "working"
        case .waitingInput: return "waiting on you"
        case .idle, nil: return "idle"
        }
    }

    private var helpText: String {
        var parts = [paused
                     ? "paused — \(pausedCount) session(s) asleep"
                     : "\(running) running session(s), \(busy) working"]
        if let down = model.coreConnectionDown { parts.append("core connection down: \(down)") }
        else if coreStale { parts.append("the daemon is stale") }
        return parts.joined(separator: " · ")
    }
}
