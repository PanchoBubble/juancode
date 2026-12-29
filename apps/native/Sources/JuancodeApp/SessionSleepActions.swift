import Foundation
import JuancodeClient
import JuancodeCore

/// Sleeping a session on demand: kill the CLI process tree to free its RAM while
/// keeping the row, its scrollback and its resume id, so selecting it brings the
/// conversation back. This is what the core's idle reaper does on a timer —
/// exposed here so a machine under memory pressure doesn't have to wait out an
/// idle window (or hunt sessions down and kill them, which loses the dormant flag
/// the sidebar reads to tell "asleep" from "died").
///
/// Lives in its own file rather than in `AppModel` proper: it is a self-contained
/// action pair, and keeping it separate keeps the 4000-line model from growing
/// another section.
extension AppModel {
    /// Put one session to sleep. No-op when it isn't live.
    func sleepSession(_ id: String) {
        guard let session = core.liveSession(id), session.isRunning else { return }
        session.markDormant(reason: .manual, audit: [:])
        killSession(id)
    }

    /// Sleep every idle session in `cwd`'s project — the "I need my RAM back now"
    /// button. Busy sessions, the selected one, and anything waiting on input are
    /// left alone; `nil` sweeps every project.
    @discardableResult
    func sleepIdleSessions(inProject cwd: String? = nil) -> Int {
        let targets = sessions.filter { meta in
            guard cwd == nil || meta.cwd == cwd else { return false }
            guard meta.id != mapPanelSessionId, isLive(meta.id) else { return false }
            return core.liveSession(meta.id)?.activity == .idle
        }
        for meta in targets { sleepSession(meta.id) }
        return targets.count
    }
}

// MARK: - Global pause / play

/// Pausing everything at once: the toolbar's pause button sleeps every live agent,
/// and play brings back exactly that set.
///
/// Built on `sleepSession` rather than freezing the processes, so the RAM comes
/// back — the reason to hit pause is usually that the Mac is under pressure or you
/// are walking away, and a frozen CLI still holds its ~300MB. The trade is that an
/// in-flight turn is lost: play runs `--resume`, which reloads the conversation
/// rather than continuing mid-thought.
extension AppModel {
    /// Sleep every live agent session and remember the set for play.
    ///
    /// Editor panes are left alone (nothing to resume — see `GlobalPause.Candidate`),
    /// and so is anything already asleep, which stays the user's own sleep rather
    /// than becoming the pause's to wake.
    @discardableResult
    func pauseAllSessions() -> Int {
        cancelGlobalResume()
        let targets = GlobalPause.targets(pauseCandidates())
        guard !targets.isEmpty else { return 0 }
        // Recorded before a single pty dies: a session killed before the record
        // landed is one nothing remembers pausing, and it puts `pauseState` ahead of
        // the exits on the wire instead of racing them. Union, not assignment, so
        // pausing again after a partial play (some rows woken by hand) does not drop
        // the ones still asleep from the set.
        core.globalPause.record(targets)
        for id in targets { sleepSession(id) }
        core.logSessionEvent("globalPause", sessionId: "-", project: "-",
                             fields: ["count": "\(targets.count)"])
        refresh()
        return targets.count
    }

    /// Bring back everything the pause put to sleep, then clear the paused state.
    ///
    /// Revivals run over the same bounded lanes as the launch sweep: each one is a
    /// real CLI process, so firing forty at once is the RAM spike and pty burst that
    /// bound exists to avoid, while a single lane leaves the last row dead a minute in.
    func resumeAllSessions() {
        cancelGlobalResume()
        // Read and clear in one step: the button must read "paused" for exactly as
        // long as the pause is in effect, a revival that fails leaves a sleeping row
        // the user can click rather than a pause that never lifts, and a `pauseAll`
        // racing in from the phone must not have its set half-consumed by this play.
        let recorded = core.globalPause.take()
        let ordered = GlobalPause.revivals(paused: recorded,
                                           present: pauseCandidates(),
                                           focus: mapPanelSessionId)
        guard !ordered.isEmpty else { refresh(); return }
        core.logSessionEvent("globalResume", sessionId: "-", project: "-",
                             fields: ["count": "\(ordered.count)"])
        globalResumeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Unstructured tasks rather than a task group: a group child can't be
            // expressed as `@MainActor` here, the same constraint the launch sweep
            // hits. They are awaited below, so cancelling the parent still lands.
            self.globalResumeLanes = GlobalPause.lanes(ordered, lanes: GlobalResume.lanes).map { lane in
                Task { @MainActor [weak self] in
                    for id in lane {
                        guard !Task.isCancelled, let self else { return }
                        await self.reactivate(id, quiet: true,
                                              settleMs: AppModel.ResumeGrace.settleMs)
                        await Nap.ms(GlobalResume.gapMs)
                    }
                }
            }
            for lane in self.globalResumeLanes { await lane.value }
            self.globalResumeLanes = []
            self.refresh()
        }
    }

    /// Pause if anything is running, play if a pause is in effect — the single
    /// toolbar button.
    func toggleGlobalPause() {
        if isGloballyPaused { resumeAllSessions() } else { pauseAllSessions() }
    }

    /// Stop a play that is still working through its lanes, so a pause landing
    /// mid-play doesn't race half-spawned ptys back to life.
    func cancelGlobalResume() {
        globalResumeTask?.cancel()
        globalResumeTask = nil
        for lane in globalResumeLanes { lane.cancel() }
        globalResumeLanes = []
    }

    /// Every sidebar session as the pause planner sees it. External (adopted) rows
    /// are excluded: their pty belongs to a terminal we don't own, so sleeping one
    /// kills a process the user started elsewhere.
    func pauseCandidates() -> [GlobalPause.Candidate] {
        sessions.filter { !isExternal($0.id) }.map { meta in
            .init(id: meta.id, isLive: isLive(meta.id), isAgent: !isEditorSession(meta.id))
        }
    }

    /// How many sessions a play would bring back right now — the button's badge.
    var pausedSessionCount: Int { pausedSessionIds.count }

    /// How many live agents a pause would sleep right now, and how many of those are
    /// mid-turn. Projected in `syncSidebarOrder`, not recomputed per view pass.
    var runningSessionCount: Int { runningTally.live }
    var busySessionCount: Int { runningTally.busy }

    /// The live agents the toolbar's running badge lists, working ones first.
    ///
    /// Exactly the set `pauseAllSessions` would sleep — same `pauseCandidates` and
    /// the same `GlobalPause.targets` filter — so the number on the badge, the rows
    /// behind it and what the pause button acts on can never disagree. Which means:
    /// every live agent pty this core owns, INCLUDING Oracle's own sidebar-hidden
    /// sessions (tagged as such in the list, since they are real processes holding
    /// real RAM), and excluding editor panes (nvim — no conversation to stop),
    /// adopted external sessions (their pty belongs to a terminal we don't own), and
    /// every row that is asleep or exited. It is not "all open rows": a sidebar full
    /// of sleeping sessions counts zero.
    ///
    /// Recomputed per view pass, unlike the badge's own count — the popover is open
    /// or it isn't, so there is no re-render cost to hoist.
    var runningSessionMetas: [SessionMeta] {
        let running = Set(GlobalPause.targets(pauseCandidates()))
        let rows = sessions.filter { running.contains($0.id) }
        let ordered = RunningSessions.order(rows.map { .init(id: $0.id, activity: activity($0.id)) })
        let byId = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        return ordered.compactMap { byId[$0.id] }
    }
}

/// The desktop's pause, as the thing a remote `pauseAll` runs.
///
/// The whole point of installing this on `core.globalPause` is that there is one
/// pause per launch. With the app up, a phone hitting pause sleeps exactly what the
/// toolbar button sleeps — the sidebar's rule about editor panes and not-yet-adopted
/// external rows included — because it is the same method, not a second one that
/// happens to agree today.
final class DesktopGlobalPause: GlobalPauseDriver, @unchecked Sendable {
    private weak var model: AppModel?

    init(model: AppModel) { self.model = model }

    @discardableResult
    func pauseAll() async -> Int {
        await MainActor.run { model?.pauseAllSessions() ?? 0 }
    }

    func resumeAll() async {
        await MainActor.run { model?.resumeAllSessions() }
    }
}
