import XCTest
import JuancodeCore
import JuancodePersistence
@testable import JuancodeClient

/// `RustCoreClient` against a REAL `juancoded`, because a mock cannot tell us
/// whether the frames we send are the frames it expects.
///
/// Opt-in, and skipped otherwise: it needs a daemon, and a daemon spawns ptys. Run
/// it by hand against one booted on its own port and its own data dir, never
/// against :4280 or :4281 (a developer's live app and sidecar own those, and
/// driving them would create and kill real sessions):
///
///     cargo build -p juancoded
///     JUANCODED_PORT=4291 \
///     JUANCODED_SOCKET=/tmp/juancoded-live.sock \
///     JUANCODED_DATA_DIR=/tmp/juancoded-live \
///     JUANCODE_CLAUDE_BIN=apps/wire-conformance/fixtures/fake-agent.sh \
///     ./apps/juancoded/target/debug/juancoded &
///
///     JUANCODE_RUST_LIVE_URL=http://127.0.0.1:4291 \
///     swift test --filter RustCoreLiveTests
///
/// The provider binary is the conformance suite's fake agent, so no real CLI is
/// launched: it reads one command per line and prints exactly what was asked for.
final class RustCoreLiveTests: XCTestCase {
    private var core: RustCoreClient!
    private var mirrorPath: String!

    override func setUpWithError() throws {
        guard let url = ProcessInfo.processInfo.environment["JUANCODE_RUST_LIVE_URL"],
              !url.isEmpty else {
            throw XCTSkip("set JUANCODE_RUST_LIVE_URL to a booted juancoded to run these")
        }
        mirrorPath = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("juancode-rust-live-\(UUID().uuidString).db")
        core = try RustCoreClient.connect(baseURL: url, mirrorPath: mirrorPath, timeout: 5)
    }

    override func tearDownWithError() throws {
        core?.shutdown()
        core = nil
        guard let mirrorPath else { return }
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: mirrorPath + suffix)
        }
    }

    /// The handshake is the whole basis of the gating, so read it from the real core
    /// and print it: this is the number the report quotes.
    func testHandshakeReportsTheDaemonsCapabilities() {
        XCTAssertEqual(core.info.protocolVersion, 1)
        XCTAssertTrue(core.isConnected)
        print("juancoded capabilities: \(core.info.capabilities.sorted().joined(separator: ", "))")
        print("juancoded missing: \(core.missingCapabilities.map(\.rawValue).joined(separator: ", "))")
        for required: CoreCapability in [.inputAck, .resizeAck, .screen] {
            XCTAssertTrue(core.supports(required), required.rawValue)
        }
    }

    /// A capability the daemon does not advertise throws instead of no-oping, and
    /// the error says which capability and what it costs.
    func testMissingCapabilitiesThrowRatherThanPretend() {
        if !core.supports(.editor) {
            XCTAssertThrowsError(try core.openEditorPty(cwd: "/tmp", file: "/tmp/x", line: nil, cols: 80, rows: 24)) {
                XCTAssertEqual(($0 as? CoreCapabilityError)?.capability, .editor)
            }
        }
        if !core.supports(.terminal) {
            XCTAssertThrowsError(try core.openTerminalPty(cwd: "/tmp", cols: 80, rows: 24)) {
                XCTAssertEqual(($0 as? CoreCapabilityError)?.capability, .terminal)
            }
        }
        if !core.supports(.restartFresh) {
            // The frame exists in the spec now, so this is a capability the daemon
            // has yet to implement rather than an operation with nowhere to go.
            let dead = SessionMeta.adopting(provider: .claude, cliSessionId: UUID().uuidString,
                                            cwd: "/tmp", startMs: 0)
            XCTAssertThrowsError(try core.restartFresh(dead, cols: 80, rows: 24)) {
                XCTAssertEqual(($0 as? CoreCapabilityError)?.capability, .restartFresh)
            }
        }
        if !core.supports(.queue) {
            XCTAssertTrue(core.queuedMessages("anything").isEmpty)
            XCTAssertFalse(core.dequeueMessage("anything", messageId: "m"))
        }
        if !core.supports(.trackedPrs) {
            let empty = expectation(description: "an empty watch list")
            let core = core!
            Task {
                _ = await core.subscribeTrackedPrs { event in
                    if case .trackedPrs(let list) = event, list.isEmpty { empty.fulfill() }
                }
            }
            wait(for: [empty], timeout: 5)
        }
    }

    /// Reactivating a session the daemon has never heard of has to fail with the
    /// core's own message, not hang and not silently answer a handle.
    func testResumingAnUnknownSessionFails() {
        let ghost = SessionMeta(id: "not-a-session-\(UUID().uuidString)", provider: .claude,
                               cwd: "/tmp", title: "ghost", status: .exited, exitCode: 0,
                               createdAt: nowMs(), updatedAt: nowMs(), cliSessionId: nil,
                               skipPermissions: false, worktreePath: nil, usage: nil)
        XCTAssertThrowsError(try core.resume(ghost, cols: 80, rows: 24, priorScrollback: [])) { error in
            print("resume of an unknown session: \(error.localizedDescription)")
        }
    }

    /// The end-to-end path the whole ticket is about: create a session in the
    /// daemon, get a `LiveSession` back, drive its pty with `input`, see its bytes
    /// arrive as `output`, resize it, watch its activity, and kill it.
    ///
    /// Needs a provider binary the daemon can spawn; with the conformance fake
    /// agent that is deterministic and costs nothing.
    func testCreateDriveResizeAndKillAgainstTheDaemon() throws {
        let session = try core.create(provider: .claude, cwd: NSTemporaryDirectory(),
                                      cols: 100, rows: 30,
                                      opts: SpawnOptions(skipPermissions: true, model: nil),
                                      worktree: nil, dispatchId: nil,
                                      initialInput: nil, onSeedFailure: nil)
        XCTAssertTrue(session.isRunning)
        XCTAssertEqual(session.meta.provider, .claude)
        // The row reached the desktop mirror, which is what the sidebar reads.
        XCTAssertEqual(core.session(session.id)?.id, session.id)
        // `contains` rather than an equality: on a `sessionList` core the mirror is
        // backfilled from the daemon's whole history on the handshake, and this
        // daemon is shared with every test above.
        XCTAssertTrue(core.sessions().contains { $0.id == session.id })
        XCTAssertEqual(core.liveSessions().count, 1)

        let echoed = expectation(description: "the pty echoed our input back")
        let cancel = session.subscribeOutput(replay: false) { bytes in
            if String(decoding: bytes, as: UTF8.self).contains("juancode-52e8-2") { echoed.fulfill() }
        }
        session.write("ECHO juancode-52e8-2\r")
        wait(for: [echoed], timeout: 10)
        cancel()

        // A resize is arbitrated by the daemon and acked; the applied grid is what
        // the pty actually runs at.
        XCTAssertTrue(session.resizeLocal(cols: 90, rows: 25))
        let acked = expectation(description: "the resize was acked")
        Task { [session] in
            for _ in 0..<50 {
                if session.appliedGrid() != nil { acked.fulfill(); return }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        wait(for: [acked], timeout: 10)
        XCTAssertEqual(session.appliedGrid()?.cols, 90)
        XCTAssertEqual(session.appliedGrid()?.rows, 25)

        let exited = expectation(description: "the session exited")
        _ = session.onExit { _ in exited.fulfill() }
        session.kill()
        wait(for: [exited], timeout: 10)
        XCTAssertFalse(session.isRunning)
        // The exit edge is what makes a finished session searchable in the mirror.
        XCTAssertEqual(core.session(session.id)?.status, .exited)
        XCTAssertNotNil(core.storedScrollback(session.id))
    }

    /// The bottom terminal panel, end to end against the daemon: a shell the desktop
    /// does not own, driven over the frames a session uses, with the pty handed back
    /// before the daemon has forked anything.
    ///
    /// The grid and the marker are written IMMEDIATELY, before `terminalReady` can
    /// possibly have landed, because that is what a pane does — the held-then-flushed
    /// path is the normal one here, not an edge case.
    func testAShellPaneIsOpenedDrivenAndKilledAgainstTheDaemon() throws {
        try XCTSkipUnless(core.supports(.terminal), "this daemon has no terminal capability")
        let pty = try core.openTerminalPty(cwd: NSTemporaryDirectory(), cols: 80, rows: 24)
        let marker = "juancode-vbs4-\(UUID().uuidString.prefix(8))"

        // The pty's own echo is the proof both directions work: the bytes reached a
        // real tty in the daemon and came back under the id it named.
        let echoed = expectation(description: "the pty sent our marker back")
        let cancel = pty.onOutput(replay: false) { bytes in
            if String(decoding: bytes, as: UTF8.self).contains(marker) { echoed.fulfill() }
        }
        XCTAssertTrue(pty.resize(cols: 100, rows: 30))
        pty.write("echo \(marker)\r")
        wait(for: [echoed], timeout: 15)
        cancel()

        let exited = expectation(description: "the shell exited")
        pty.onExit { _ in exited.fulfill() }
        pty.kill()
        wait(for: [exited], timeout: 15)
    }

    /// A second client attaching to the same session is what grid arbitration is
    /// for, and on a `gridOwner` core the app can name who holds it.
    func testGridOwnershipIsVisibleWhenTheCoreAdvertisesIt() throws {
        try XCTSkipUnless(core.supports(.gridOwner), "this daemon has no gridOwner capability")
        let session = try core.create(provider: .claude, cwd: NSTemporaryDirectory(),
                                      cols: 100, rows: 30,
                                      opts: SpawnOptions(skipPermissions: true, model: nil),
                                      worktree: nil, dispatchId: nil,
                                      initialInput: nil, onSeedFailure: nil)
        defer { session.kill() }
        XCTAssertTrue(session.resizeLocal(cols: 95, rows: 28))
        let owned = expectation(description: "the grid names an owner")
        Task { [session] in
            for _ in 0..<50 {
                if session.gridOwner() != nil { owned.fulfill(); return }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        wait(for: [owned], timeout: 10)
        print("grid owner after our resize: \(session.gridOwner() ?? "nil")")
    }

    /// The dispatch path, end to end: a prompt handed to `create` is delivered by
    /// the DAEMON — pasted, confirmed on screen, then submitted with its own Enter.
    ///
    /// The fake agent only acts on a line it has been given in full, so the title it
    /// sets is proof of both halves: that the text arrived, and that an Enter
    /// followed it. This is the regression the whole change is about — the client
    /// used to leave `initialInput` off the frame and paste from the app instead,
    /// which typed the prompt into a still-booting TUI and never submitted it.
    func testAPromptOnTheCreateIsDeliveredAndSubmittedByTheDaemon() throws {
        try XCTSkipUnless(core.supports(.sessionMeta), "this daemon has no sessionMeta capability")
        let seedFailed = expectation(description: "no seed failure was reported")
        seedFailed.isInverted = true
        let session = try core.create(provider: .claude, cwd: NSTemporaryDirectory(),
                                      cols: 100, rows: 30,
                                      opts: SpawnOptions(skipPermissions: true, model: nil),
                                      worktree: nil, dispatchId: nil,
                                      initialInput: "TITLE seeded-by-the-core",
                                      onSeedFailure: { _, reason in
                                          XCTFail("the seed was not delivered: \(reason)")
                                          seedFailed.fulfill()
                                      })
        defer { session.kill() }
        let ran = expectation(description: "the seeded line was submitted, not just typed")
        _ = session.onMetaChange { meta in
            if meta.title.contains("seeded-by-the-core") { ran.fulfill() }
        }
        wait(for: [ran], timeout: 60)
        wait(for: [seedFailed], timeout: 1)
    }

    /// juancode-75c5, as the client sees it: a second client, connecting after the
    /// session exists, starts with it already in its mirror.
    ///
    /// This is the whole bug. Every other frame that carries a row — `created`,
    /// `attached`, `sessionMeta`, `exit` — only ever reaches a client that was
    /// already connected, so before `listSessions` a fresh launch started with an
    /// empty sidebar and filled in as sessions were touched.
    func testAFreshClientsMirrorIsBackfilledFromTheCore() throws {
        try XCTSkipUnless(core.info.has(RustCoreClient.sessionListCapability),
                          "this daemon has no sessionList capability")
        let session = try core.create(provider: .claude, cwd: NSTemporaryDirectory(),
                                      cols: 80, rows: 24,
                                      opts: SpawnOptions(skipPermissions: true, model: nil),
                                      worktree: nil, dispatchId: nil,
                                      initialInput: nil, onSeedFailure: nil)
        defer { session.kill() }

        let secondMirror = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("juancode-rust-backfill-\(UUID().uuidString).db")
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: secondMirror + suffix)
            }
        }
        let fresh = try RustCoreClient.connect(
            baseURL: core.baseURL, mirrorPath: secondMirror, timeout: 5)
        defer { fresh.shutdown() }

        // No waiting: on an EMPTY mirror `connect` does not return until the snapshot
        // has been applied, so a first launch's sidebar is right on the first read.
        XCTAssertTrue(fresh.sessions().contains { $0.id == session.id },
                      "a client that never saw the create still knows the session: "
                      + "\(fresh.sessions().count) rows")
        XCTAssertEqual(fresh.session(session.id)?.cwd, core.session(session.id)?.cwd)
        // Rows, not handles: several hundred sessions of history must not announce
        // themselves as newly created panes.
        XCTAssertTrue(fresh.liveSessions().isEmpty,
                      "the backfill makes no handles: \(fresh.liveSessions().count)")
        let attached = expectation(description: "existing PTY attached without another activity event")
        let stopCreated = fresh.onSessionCreated { joined in
            if joined.id == session.id { attached.fulfill() }
        }
        defer { stopCreated() }
        fresh.attachRunningSession(session.id)
        wait(for: [attached], timeout: 5)
        let joined = try XCTUnwrap(fresh.liveSession(session.id))
        XCTAssertEqual(joined.id, session.id)
        let echoed = expectation(description: "joined PTY delivers input to the original session")
        let stopOutput = session.subscribeOutput(replay: false) { bytes in
            if String(decoding: bytes, as: UTF8.self).contains("joined-existing-pty") { echoed.fulfill() }
        }
        defer { stopOutput() }
        joined.write("ECHO joined-existing-pty\r")
        wait(for: [echoed], timeout: 5)
        fresh.attachRunningSession(session.id)
        XCTAssertEqual(fresh.liveSessions().count, 1)
        print("backfilled mirror: \(fresh.sessions().count) sessions; joined original PTY")
    }

    /// juancode-zzwl.8: a mirror that already has rows boots without waiting for the
    /// daemon's list, and `onBackfill` says when the list has landed in it.
    func testAPopulatedMirrorBootsAtOnceAndBackfillsAfter() throws {
        let session = try core.create(provider: .claude, cwd: NSTemporaryDirectory(),
                                      cols: 80, rows: 24,
                                      opts: SpawnOptions(skipPermissions: true, model: nil),
                                      worktree: nil, dispatchId: nil,
                                      initialInput: nil, onSeedFailure: nil)
        defer { session.kill() }

        let mirrorPath = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("juancode-rust-warm-\(UUID().uuidString).db")
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: mirrorPath + suffix)
            }
        }
        // A row the daemon has never heard of: the backfill must drop it.
        let stale = SessionMeta(id: "stale-\(UUID().uuidString)", provider: .claude,
                                cwd: "/tmp", title: "stale", status: .exited, exitCode: 0,
                                createdAt: 1, updatedAt: 1, cliSessionId: nil,
                                skipPermissions: false, worktreePath: nil, usage: nil)
        try GRDBStore(path: mirrorPath).insert(stale)

        let warm = try RustCoreClient.connect(baseURL: core.baseURL, mirrorPath: mirrorPath, timeout: 5)
        defer { warm.shutdown() }
        let landed = expectation(description: "backfill")
        landed.assertForOverFulfill = false
        warm.onBackfill { landed.fulfill() }
        wait(for: [landed], timeout: 5)

        XCTAssertTrue(warm.sessions().contains { $0.id == session.id })
        XCTAssertNil(warm.session(stale.id), "a row the core does not have is dropped")
    }

    /// juancode-lxe3: a delete that reaches the daemon, so the session does not come
    /// back the next time anything asks the core what it holds.
    func testDeletingASessionForgetsItInTheCoreAndNotJustLocally() throws {
        try XCTSkipUnless(core.info.has(RustCoreClient.sessionDeleteCapability),
                          "this daemon has no sessionDelete capability")
        let session = try core.create(provider: .claude, cwd: NSTemporaryDirectory(),
                                      cols: 80, rows: 24,
                                      opts: SpawnOptions(skipPermissions: true, model: nil),
                                      worktree: nil, dispatchId: nil,
                                      initialInput: nil, onSeedFailure: nil)
        let id = session.id
        let core = core!
        core.deleteSession(id)

        // Locally it is gone at once, which is what the caller needs: `AppModel`
        // refreshes the sidebar on the next statement after this.
        XCTAssertNil(core.session(id), "the row goes without waiting for the round trip")
        XCTAssertNil(core.liveSession(id), "and so does the handle")

        // The half that used to be missing: ask the core itself, over a connection
        // with no memory of this session. Polled rather than asked once, because the
        // local drop is optimistic and the frame is still in flight.
        var mirrors: [String] = []
        defer {
            for path in mirrors {
                for suffix in ["", "-wal", "-shm"] {
                    try? FileManager.default.removeItem(atPath: path + suffix)
                }
            }
        }
        var stillThere = true
        for attempt in 0..<15 {
            let path = (NSTemporaryDirectory() as NSString)
                .appendingPathComponent("juancode-rust-deleted-\(UUID().uuidString).db")
            mirrors.append(path)
            let fresh = try RustCoreClient.connect(
                baseURL: core.baseURL, mirrorPath: path, timeout: 5)
            stillThere = fresh.sessions().contains { $0.id == id }
            fresh.shutdown()
            if !stillThere {
                print("the core had forgotten the session on attempt \(attempt + 1)")
                break
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTAssertFalse(stillThere, "the daemon kept a row the client asked it to delete")
    }

    func testExternalDeletionNotifiesMirrorObserversAfterRemovingRowAndHandle() throws {
        let session = try core.create(provider: .claude, cwd: NSTemporaryDirectory(),
                                      cols: 80, rows: 24,
                                      opts: SpawnOptions(skipPermissions: true, model: nil),
                                      worktree: nil, dispatchId: nil,
                                      initialInput: nil, onSeedFailure: nil)
        defer { core.deleteSession(session.id) }
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("juancode-external-delete-\(UUID().uuidString).db")
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: path + suffix)
            }
        }
        let other = try RustCoreClient.connect(baseURL: core.baseURL, mirrorPath: path, timeout: 5)
        defer { other.shutdown() }
        XCTAssertNotNil(other.session(session.id))
        let removed = expectation(description: "observer sees deletion without another snapshot or PTY event")
        let observed = core!
        let cancel = observed.onBackfill {
            if observed.session(session.id) == nil {
                XCTAssertNil(observed.liveSession(session.id))
                XCTAssertFalse(observed.sessions().contains { $0.id == session.id })
                removed.fulfill()
            }
        }
        defer { cancel() }
        other.deleteSession(session.id)
        wait(for: [removed], timeout: 5)
    }

    /// On a `sessionMeta` core, a title the CLI sets for itself reaches the app
    /// without re-attaching — the frame that stops a sidebar row being frozen.
    func testSessionMetaFrameCarriesTheCliTitle() throws {
        try XCTSkipUnless(core.supports(.sessionMeta), "this daemon has no sessionMeta capability")
        let session = try core.create(provider: .claude, cwd: NSTemporaryDirectory(),
                                      cols: 100, rows: 30,
                                      opts: SpawnOptions(skipPermissions: true, model: nil),
                                      worktree: nil, dispatchId: nil,
                                      initialInput: nil, onSeedFailure: nil)
        defer { session.kill() }
        let renamed = expectation(description: "the CLI's own title arrived")
        _ = session.onMetaChange { meta in
            if meta.title.contains("named-by-the-cli") { renamed.fulfill() }
        }
        session.write("TITLE named-by-the-cli\r")
        wait(for: [renamed], timeout: 10)
        XCTAssertTrue(core.session(session.id)?.title.contains("named-by-the-cli") == true,
                      "the mirror row follows the frame")
    }
}
