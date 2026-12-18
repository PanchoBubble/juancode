// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Juancode",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "JuancodeWire", targets: ["JuancodeWire"]),
        .library(name: "JuancodeCore", targets: ["JuancodeCore"]),
        .library(name: "JuancodePersistence", targets: ["JuancodePersistence"]),
        .library(name: "JuancodeServices", targets: ["JuancodeServices"]),
        .library(name: "JuancodeServer", targets: ["JuancodeServer"]),
        .library(name: "JuancodeDesktop", targets: ["JuancodeDesktop"]),
        .library(name: "JuancodeClient", targets: ["JuancodeClient"]),
        .executable(name: "juancode-smoke", targets: ["Smoke"]),
        // Headless runner — answers port 4280 without the GUI, relaying to the
        // `juancoded` daemon so the oracle sidecar is not blind while the desktop app
        // is closed (juancode-eko6).
        .executable(name: "juancode-serve", targets: ["Serve"]),
        // The native SwiftUI app (juancode-u34.4): the local shell AND the host of the
        // relay. Run with `swift run juancode`.
        .executable(name: "juancode", targets: ["JuancodeApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-cmark", from: "0.4.0"),
        // Pinned by revision: upstream deleted its 0.25.x tags (juancode-2gqu), and
        // Package.resolved is gitignored, so a fresh worktree could not resolve. This is
        // the "Bump core library to 0.25.5" commit on main.
        .package(url: "https://github.com/tree-sitter/swift-tree-sitter",
                 revision: "08ef81eb8620617b55b08868126707ad72bf754f"),
        // Upstream PR #342: the 0.25.0 manifest omits scanner.c when SPM evaluates
        // it outside the grammar directory, causing undefined scanner symbols.
        // Pin the manifest fix until it is released in a tagged version.
        .package(url: "https://github.com/tree-sitter/tree-sitter-python",
                 revision: "9651b37ae5ee2b9e2fa757d3c6a9a5299b90d105"),
        // SQLite persistence (juancode-u34.5). Mirrors db.ts (better-sqlite3).
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
        // Embedded HTTP + WebSocket server (juancode-u34.3). Mirrors express + ws.
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.0.0"),
        .package(url: "https://github.com/hummingbird-project/hummingbird-websocket.git", from: "2.0.0"),
        // shortcut: local override of swift-websocket 1.6.2 with its close timer patched off
        // Task.sleep (aborts in swift_task_dealloc under Swift 6.4.2, see WebSocketHandler.swift
        // "juancode patch"). Drop vendor/swift-websocket once the toolchain moves past 6.4.2.
        .package(path: "vendor/swift-websocket"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.0.0"),
        // Native terminal emulator view for the SwiftUI shell (juancode-u34.4).
        //
        // 1.14 or newer is required, not just preferred: the GPU path in 1.13 placed
        // glyphs on CoreText's shaped advances instead of the terminal's cell grid, so
        // rows drifted left of the cursor as you typed (~3 cells by column 80).
        // Upstream 13732b7 fixed it, first released in 1.14.0.
        // The view integration uses the v2 API (including terminalDimensions),
        // introduced in the 1.99 releases; 1.15 cannot compile these call sites.
        // Pin until the 1.99.2 PowerlineRenderer array-concatenation compile
        // regression on Swift 6.2.3 is fixed upstream.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.99.1"),
        // GhosttyKit (libghostty): GPU-rendered alternative live surface, selectable
        // in Settings → Terminal. Host-driven via InMemoryTerminalSession so we keep
        // owning the pty/byte stream.
        //
        // 1.3.0 or newer is required: 1.2.x wrote to the surface synchronously on the
        // calling thread, which deadlocked the main thread on a Zig futex when several
        // panes attached at once (juancode-d89, filed as libghostty-spm#28). Their
        // PR #29 moved those writes onto a per-session serial queue.
        //
        // VENDORED, not fetched (juancode-o9h2): `vendor/libghostty-spm` is upstream
        // 1.3.2 verbatim plus two fixes. PR #29 moved the wedging write off the main
        // thread but left `InMemoryTerminalSurfaceAccess` draining it with an
        // unbounded `NSCondition.wait()` — and that drain runs on the MAIN thread from
        // a view's deinit, so a write wedged inside libghostty froze the whole app
        // permanently (twice: 3 and 6 Aug 2026). The patch bounds the drain and leaks
        // the surface instead of freeing it under a live C call. Every patched site is
        // marked `juancode patch`. Drop the vendoring and go back to the remote
        // package once this is fixed upstream.
        //
        // A second patch (juancode-m3bp) lets one controller serve many surfaces:
        // upstream kept a single wakeup handler per controller and skipped the app
        // tick while that one surface was occluded. The app shares one controller
        // across every pane, so no pane close frees a ghostty app.
        .package(path: "vendor/libghostty-spm"),
        // GitHub-flavored markdown rendering for PR-panel comment bodies
        // (juancode-lqw). Handles headings, task lists, code fences, links; HTML
        // blocks (<details> etc.) render as their inner text.
        .package(url: "https://github.com/gonzalezreal/swift-markdown-ui.git", from: "2.4.0"),
    ],
    targets: [
        // The wire message types and the client connection, Foundation only, so the
        // iOS app (juancode-3aq8) can link them. Nothing here may import a Mac-only
        // module; `JuancodeCore` re-exports it.
        .target(name: "JuancodeWire"),
        // The native core that replaces node-pty + the server's session layer
        // (juancode-u34.2). The embedded server and the GRDB store are *consumers*
        // of this core. SwiftTerm is the one exception: the headless VT engine
        // (juancode-a2h — parse once in the core, views are projections) runs a real
        // SwiftTerm `Terminal` with no view, so the core links SwiftTerm directly.
        .target(
            name: "JuancodeCore",
            dependencies: ["JuancodeWire", .product(name: "SwiftTerm", package: "SwiftTerm")]
        ),
        // SQLite persistence (juancode-u34.5): GRDB-backed PersistentStore mirroring
        // db.ts — sessions (metadata + scrollback), diff comments, cached reviews,
        // and an FTS5 search index. The only target that depends on GRDB.
        .target(
            name: "JuancodePersistence",
            dependencies: ["JuancodeCore", .product(name: "GRDB", package: "GRDB.swift")]
        ),
        // Auxiliary services (juancode-u34.6): 1:1 Swift `Process` ports of the
        // server's shell-out+parse modules (git, gh, beads, status, review, commit,
        // session title/usage, recovery) plus the ephemeral editor/terminal ptys.
        // Foundation + JuancodeCore only — no server/UI deps.
        //
        // `ls Sources/JuancodeServices` is the answer to "what is left to port", and
        // every file here carries a disposition in its own header naming the ticket
        // that deletes it. Nothing desktop-local lives here any more — that is
        // `JuancodeDesktop`, below.
        //
        // juancode-a2s7 got it to 9 files; juancode-idza took out the two that were
        // not port questions at all. `ProcessRunner.swift` and the DTO half of
        // `TrackedPr.swift` went to `JuancodeCore`, which is the only target both
        // `JuancodeClient` and `JuancodeDesktop` can reach — `JuancodeDesktop` was the
        // obvious home for `ProcessRunner` until `JuancodeClient/AppBuildStamp.swift`
        // started calling it (e8b70ee), and `JuancodeClient` may not depend on
        // `JuancodeDesktop`. juancode-nqpm then took the six files that existed to serve
        // the Swift core (`Git`, `WorktreeDeps`, `GhPoll`, `PrTrackClassifier`,
        // `LiveEnvironment`, `ReviveSession`) out with it.
        //
        // What is left is `OracleMailbox.swift` and `ResumeGrid.swift`: leftovers that
        // belong in `JuancodeDesktop`, waiting on juancode-idza's follow-up to move
        // them. Then this target is empty and goes.
        .target(
            name: "JuancodeServices",
            dependencies: ["JuancodeCore"]
        ),
        // Desktop-local logic (juancode-rr6m): the non-UI half of features that only
        // ever run where the SwiftUI app runs — MCP/auth health, bd reads, Linear issue
        // tracking, AI settings patching, recurring tasks, session/prompt templates,
        // and (juancode-a2s7) the Oracle control dir, the terminal-panel tab model, the
        // diff renderers, the port/process reapers and the cost budget.
        //
        // Its own target rather than a corner of `JuancodeServices` because the epic's
        // "no permanent forks" rule needs `ls Sources/JuancodeServices` to be an honest
        // answer to "what is left to port". Nothing here has a Rust counterpart and
        // nothing here is meant to get one, so it must not be reachable from a core
        // path: `JuancodeApp` is the ONLY target allowed to depend on this. Adding it
        // to `JuancodeServer` or `JuancodeClient` is the mistake this target exists to
        // make impossible.
        //
        // Not `Sources/JuancodeApp`, which is an executable target with no test target
        // of its own — moving these there would have dropped 857 lines of tests.
        .target(
            name: "JuancodeDesktop",
            dependencies: [
                "JuancodeCore", "JuancodeServices",
                .product(name: "SwiftTreeSitter", package: "swift-tree-sitter"),
                .product(name: "TreeSitterPython", package: "tree-sitter-python"),
            ]
        ),
        // The `:4280` relay (juancode-u34.3, juancode-bse5): a Hummingbird app that
        // forwards /ws verbatim to the `juancoded` daemon and answers the REST session
        // reads the daemon does not serve, out of the desktop's mirror. `WireProtocol`,
        // the Swift side of the wire, moved to `JuancodeWire` (juancode-3aq8.2).
        //
        // It used to be a whole second server over an in-process registry; juancode-nqpm
        // deleted that, and the `JuancodeServices` / `JuancodePersistence` dependencies
        // went with it — the relay is handed its reads as closures by whoever boots it,
        // so it needs neither the store nor the shell-outs.
        .target(
            name: "JuancodeServer",
            dependencies: [
                "JuancodeCore",
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HummingbirdWebSocket", package: "hummingbird-websocket"),
                .product(name: "NIOCore", package: "swift-nio"),
            ]
        ),
        // The seam the SwiftUI app talks to the core through: `CoreClient` (modelled on
        // the wire message set) plus `RustCoreClient`, which fronts the `juancoded`
        // daemon over a socket and keeps the desktop-side mirror of its rows. Its own
        // target so the boundary is compiler-enforced — `JuancodeApp` holds a
        // `CoreClient` and cannot reach past it at anything concrete.
        .target(
            name: "JuancodeClient",
            dependencies: ["JuancodeCore", "JuancodeServices", "JuancodePersistence", "JuancodeServer"]
        ),
        // Headless dev smoke: spawns the REAL claude/codex through the core to
        // prove the whole stack (registry → session → forkpty) end-to-end.
        .executableTarget(
            name: "Smoke",
            dependencies: ["JuancodeCore"]
        ),
        // `JuancodeClient` as well as the server: the runner fronts the daemon with the
        // same `CoreProxyServer` relay the shell boots, and that needs `RustCoreClient`.
        .executableTarget(
            name: "Serve",
            dependencies: ["JuancodeServer", "JuancodeClient"]
        ),
        // SwiftUI shell (juancode-u34.4): NavigationSplitView sidebar + SwiftTerm
        // session view (an in-process subscriber to the registry — no WS hop) +
        // new-session flow. Reaches the core only through JuancodeClient, which also
        // boots the embedded server so remote clients still work.
        .executableTarget(
            name: "JuancodeApp",
            dependencies: [
                "JuancodeCore", "JuancodeServices", "JuancodePersistence", "JuancodeClient",
                "JuancodeDesktop",
                .product(name: "SwiftTerm", package: "SwiftTerm"),
                // SPIKE: GhosttyKit (libghostty) GPU-rendered terminal, the default
                // live surface; JUANCODE_SWIFTTERM=1 falls back to SwiftTerm for
                // A/B comparison. See GhosttyLive.swift.
                .product(name: "GhosttyTerminal", package: "libghostty-spm"),
                .product(name: "MarkdownUI", package: "swift-markdown-ui"),
                .product(name: "cmark-gfm", package: "swift-cmark"),
                .product(name: "cmark-gfm-extensions", package: "swift-cmark"),
            ],
            resources: [.process("Resources")]
        ),
        .testTarget(name: "JuancodeAppTests", dependencies: ["JuancodeApp"]),
        .testTarget(
            name: "JuancodeCoreTests",
            dependencies: ["JuancodeCore", .product(name: "SwiftTerm", package: "SwiftTerm")]
        ),
        .testTarget(
            name: "JuancodePersistenceTests",
            dependencies: ["JuancodePersistence"]
        ),
        .testTarget(
            name: "JuancodeServicesTests",
            dependencies: ["JuancodeServices"]
        ),
        .testTarget(
            name: "JuancodeDesktopTests",
            dependencies: ["JuancodeDesktop"]
        ),
        .testTarget(
            name: "JuancodeClientTests",
            dependencies: [
                "JuancodeClient", "JuancodePersistence",
                // A stand-in daemon over a real socket, so the frames the client
                // sends are asserted as frames rather than as mocked method calls.
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HummingbirdTesting", package: "hummingbird"),
            ]
        ),
        .testTarget(
            name: "JuancodeServerTests",
            dependencies: [
                "JuancodeServer", "JuancodePersistence",
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HummingbirdTesting", package: "hummingbird"),
                .product(name: "NIOCore", package: "swift-nio"),
            ]
        ),
    ]
)
