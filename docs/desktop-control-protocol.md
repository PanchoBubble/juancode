# Local desktop control protocol v1

Frozen Swift lane contract for the separate opt-in stdio MCP executable. This is
not the HTTP MCP sidecar. No TCP, relay, HTTP, remote-core or desktop route exists.
The native app will install a listener only as part of the local consent feature;
this transport library does not start itself. Without a local grant handler all
valid observe/press operations return `ungranted`.

## Transport and limits

Connect with Node `net.connect` to
`~/.juancode/desktop-control/native.sock`, AF_UNIX SOCK_STREAM. Native creates a
0700 directory and 0600 socket, rejects symlink ancestors, foreign ownership,
unsafe writable home/control directories, existing socket paths and UTF-8 socket
paths longer than 103 bytes. It never removes another listener's socket. If a
crash leaves a socket, the owner must remove it locally while the app is stopped;
reconnect never steals ownership. Home/config/environment are inherited normally.

Frames are UTF-8 JSON objects followed by LF (no binary frames). Maximum JSON
request is 1,048,576 bytes, maximum JSON response is 8,388,608 bytes; LF is excluded.
Native bounds buffered output to one response limit plus LF and disconnects a
client exceeding it. Up to 16 connections, 32 ancestry entries, 4095 daemon children,
262,144 bytes of OS argument data and 4096 arguments are inspected. Incomplete
reads/writes are supported. Credential/framing/size failures close the connection
without echoing attacker input. A structurally valid operation can return a stable
error. Idle or pending connections expire after 30 seconds without a new valid
request; lifetimes are also checked every 250 ms. Every operation and response
rechecks identity, irrespective of this timer. Native performs no sensitive logging.

Only one observe/press is in flight per connection. A cancel frame is accepted
while it is pending. A second observe/press before completion is a protocol violation
and closes the connection. IDs and targets are nonempty strings, at most 256 UTF-8
bytes, without ASCII control characters. Unknown keys, JSON null optionals, wrong
types, unknown versions/operations and op-inappropriate keys fail closed. No supplied
session IDs, PIDs, windows, coordinates, keys, text or commands are accepted.

## Request fixtures

```json
{"v":1,"id":"request-a","op":"observe"}
{"v":1,"id":"request-b","op":"observe","includeScreenshot":true}
{"v":1,"id":"request-c","op":"press","target":"native-random-target"}
{"v":1,"id":"cancel-a","op":"cancel","cancelId":"request-b"}
```

`includeScreenshot` is optional only for observe (default false). Press requires
`target`; cancel requires `cancelId`. Cancel IDs identify the current pending
request, and the cancel frame's own ID must differ. A valid cancel synchronously
invalidates work/targets, cancels the handler task, sends `cancelled` for the pending
request and then success for the cancel frame. A nonmatching cancel returns
`invalid_request`. Disconnect, revoke, session/daemon exit, app exit, permission loss
or failed identity revalidation invalidate pending work and all targets. Late handler
results are discarded using a per-operation native token, even if an ID is reused.

## Response fixtures

```json
{"v":1,"id":"request-a","ok":true,"observation":{"id":"native-random-observation","targets":[{"target":"native-random-target","role":"AXButton","label":"Save"}],"truncated":false}}
{"v":1,"id":"request-b","ok":true,"observation":{"id":"native-random-observation","targets":[],"truncated":false},"image":{"mimeType":"image/png","base64":"iVBORw0KGgo="}}
{"v":1,"id":"request-c","ok":true}
{"v":1,"id":"request-a","ok":false,"error":{"code":"ungranted","message":"ungranted"}}
{"v":1,"id":"request-b","ok":false,"error":{"code":"cancelled","message":"cancelled"}}
{"v":1,"id":"cancel-a","ok":true}
```

Success omits `error`; failure omits observation/image. Image is optional and only
contains selected-window PNG, never a full-display fallback. The base64 above is a
shape fixture, not a complete PNG. Stable codes are `denied`, `ungranted`,
`wrong_session`, `revoked`, `stale_target`, `unavailable`, `cancelled`,
`invalid_request`. Messages are generic and must not include process args, AX
content or screenshots.

Targets/observations are opaque native random handles scoped to connection, bound
session, grant generation and observation, with exactly 30 seconds maximum TTL.
Observe replaces old targets. A press attempt consumes its handle before AXPress,
even if AX fails; no replay/retry. Retain AX identities; never rebuild selectors or
retarget by label. No grant, screenshot, AX content or handles are persisted.
The grant/AX/capture lanes implement these rules and explicit backend-specific
node/depth/string/time/image bounds within the transport caps.

## Trusted binding and integration hooks

`DesktopControlIdentity` is constructed with an **already connected local daemon
AF_UNIX socket**, its authoritative `DaemonIdentity`, the locally configured expected daemon
executable, a live connected-state closure and a closure returning authoritative
live native `SessionMeta`. The app currently uses WebSocket/TCP for its main
connection. Open the daemon's existing Unix listener (normally
`~/.juancode/juancoded.sock`) as a separate identity-proof connection, retain that
FD, and require its kernel PID to match the main connection's daemon metadata.
Never substitute the desktop-control socket or a loopback address for this proof.
Close the proof FD on disconnect/shutdown and create a fresh verifier on reconnect.
The daemon already supports this socket; no Rust change is necessary.
Do not construct it from HTTP identity, saved sessions,
remote metadata, busy inference or MCP arguments. Capture a new verifier on each
daemon reconnect; a connection closure must become false when that exact connection
ends, even if another connection is later established. Missing metadata fails closed.
`startedAt` is the daemon's boot timestamp, not its kernel birth time: it must follow
kernel birth; the exact kernel birth and executable code hash are captured separately
and compared on every operation. The expected executable must come from local daemon
configuration, never from this IPC caller.

Native reads kernel effective peer UID, LOCAL_PEERPID and LOCAL_PEERTOKEN. Effective
UID must equal the app's. Security.framework resolves the audit token (including PID
version) to a live process, preventing a recycled PID from inheriting an old socket.
OS `proc_pidinfo`, `proc_pidpath`, Security.framework code hash and `KERN_PROCARGS2`
provide process birth, parent, executable identity and bounded argv; environment
strings are not read or used. Full ancestry and daemon root snapshots are reread
before accepting the sample and on every request/response. A changed parent, birth,
image/hash, argument pin or dead audit identity denies the connection.

The ancestor immediately below the verified daemon must be a real signed Claude
executable: Apple anchored Developer ID, identifier `com.anthropic.claude-code`,
Anthropic team `Q6L2SF6YDW`. Exactly one `--session-id UUID` or `--resume UUID` must
match exactly one live, non-dormant native Claude agent session. UUID comparison is
case insensitive. Duplicate direct children with that pin deny, including a child
that merely spoofs argv. Alternative continuation/fork flags and equals-form session pins are rejected.
Unknown direct wrappers, unpinned/fresh Codex, other
providers, unreadable processes and remote daemons deny. A user installing an
unsigned/wrapped Claude fails closed; there is no bearer fallback. Arbitrary
malicious same-user process inspection, injection or tampering is outside OS account
isolation: this is a local session binding, not a sandbox against the account owner.

`DesktopControlIPC(identity:handler:invalidate:)` exposes:

- `DesktopControlOperation`: validated request, authenticated context (native session
  ID, connection UUID, kernel peer token, exact daemon/CLI/ancestor snapshots), and
  `revalidate()` which checks operation lifetime, task cancellation and live identity
  (including from detached backend work). Completion also ends that operation lifetime.
- The async handler: install only with the local grant owner. Serialize grant
  transitions and input, and call `operation.revalidate()` **inside that boundary
  immediately before input**, as well as checking grant generation, exact window
  identity/birth, focus and permissions before returning observations/actions.
- The synchronous `invalidate` hook: cancel/invalidate pending backend work and all
  retained targets for that context before returning. It runs on the IPC serial
  queue; do not reenter IPC `stop`/`revoke` from this callback. Backend work must honor
  cancellation; the transport cannot roll back a side effect a handler already made.
- `revoke()` invalidates and closes all clients synchronously; `stop()` also closes
  the listener and removes only its owned socket. The app owner must call stop on
  shutdown. No automatic focus restoration or regrant on reconnect/restart.

The next Swift lane owns local consent/one global desktop owner. No AX operations,
UI, screenshot capture, MCP registration or shell/general execution are implemented
by this transport. Oracle mirrors these DTOs only in the separate stdio executable:
`desktop_observe({includeScreenshot?})`, `desktop_press({target})`; MCP cancellation
maps to the transport-only cancel frame. There is no grant MCP tool.

## Verification boundary

Automated tests simulate process/session changes and pending handler invalidation,
and use bounded harmless real helpers for AF_UNIX credentials. Installed signed
Claude processes were inspected via native process APIs without desktop input;
both daemon-direct `--session-id UUID` and `--resume UUID` forms resolved, with
kernel birth identities and Anthropic signed code hashes. No upstream code was copied.

REMAINING interactive checks: local permission prompts, exact-window picker, real
AX observation/AXPress, selected-window ScreenCaptureKit and live revoke during
backend work. Those belong to dependent lanes and are not claimed passed here.

## Local consent (Swift grant lane)

The app's Desktop Control → Local consent and revoke menu is always available.
The user explicitly enables the listener, requests Accessibility permission if
needed, refreshes verified connections/windows, then approves the exact native
session ID + connection UUID and window (application/title/CG number). There is
one app-global panel/owner. Revoke is always enabled; replacing an owner requires
revoke and a new connection/approval. No persisted grant, automatic startup or
regrant. Closing the panel does not silently transfer ownership. App termination
stops the listener and proof FD. Main daemon disconnect permanently ends the
captured connection epoch; enabling again requires explicit local action.

Window selection retains an AX element and process snapshot. A unique on-screen,
layer-zero CG window must match its PID and exact AX bounds; ambiguous matches
are excluded. Title is only a label. Process birth/executable, membership in AX
windows, AX/CG identity and Accessibility permission are rechecked. Operation
validation additionally requires the selected application/window to be focused;
there is no automatic focus restoration. Moving/resizing a selected window
invalidates this conservative identity proof; select and approve again.

`DesktopControlGrant` owns connection/session/generation and the serialization lock.
`DesktopControlBackend.prepare` may only prepare bounded cancellable work, never
input. Its returned synchronous `commit` runs after lifetime, grant, window/focus
and permission revalidation under the same lock as revoke. Backend commit must
remain bounded and recheck any backend-specific retained AX identity immediately
before input. `cancel` must synchronously invalidate retained targets and signal
pending work without waiting for that work or reentering the grant/IPC locks.
A backend owns opaque UUID observation/target handles scoped to context connection,
full bound session, supplied grant generation and observation, expires them after
30 seconds, clears them on new observe/cancel, consumes a press attempt before
input, and never reconstructs selectors from labels. Later AX/SCK lanes implement
these rules; the shipped default backend returns `unavailable` and cannot input.

### Test-only native harness

No production route or executable is added. Launch through XCTest, passing an
inherited readable pipe FD in `JUANCODE_TEST_CONTROL_FD` and an inherited writable
result pipe FD in `JUANCODE_TEST_RESULT_FD`:

```sh
swift test --package-path apps/native --filter DesktopControlHarness/testPipeHarness
```

The harness skips without both descriptors. A parent launcher must preserve these
FDs across exec (clear FD_CLOEXEC). The first JSON result line names a temporary
0700 fixture directory under the real account home (from getpwuid, with symlinks
resolved), containing the AF_UNIX socket. It never overrides HOME/CODEX_HOME. Only this XCTest uses synthetic process/session identity;
production always uses kernel/daemon authentication. Connect one stdio transport
client, then send LF-delimited pipe commands `approve`, `count`, `revoke`,
`permission-loss`, `window-exit`, `session-exit`, `app-exit`, `quit`.
`approve` requires exactly one authenticated fixture connection. Every result has
fake input `count`; commands never touch the desktop. Lifetime is bounded to
60 seconds/100 commands/4096 buffered bytes, with socket and directory cleanup.
The harness uses the real opaque-handle AX backend with retained fake nodes and
counts press commits (no actual AX). The capture extension below adds synthetic PNGs. The helper fixtures are
in `apps/native/Tests/JuancodeDesktopTests/DesktopControlHarness.swift` only.

REMAINING interactive checks: Accessibility prompt, local picker and approval,
visible owner/revoke, focus changes and real AX/ScreenCaptureKit. No desktop action
or permission prompt was performed during automated implementation.

## Selected-window screenshot bounds

`observe` with `includeScreenshot:true` prepares AX targets and captures exactly one
PNG using `SCScreenshotManager` and `SCContentFilter(desktopIndependentWindow:)`.
The retained consent AX/CG identity must match exactly one SC window by CG window
number, owning PID and exact bounds; the existing window validator independently
rechecks process birth/executable, retained AX membership, unique CG correspondence,
focus and Accessibility permission. Missing/ambiguous/replaced windows fail closed;
titles are never selectors. No display filter, fallback, stream, input, persistence
or sensitive logging is used.

Screen Recording permission is checked independently using preflight only, before
capture and return. An agent never triggers an OS permission prompt. Missing capture
permission returns `denied`; unsupported/unavailable capture, deadline, malformed or
oversized image returns `unavailable`. Other grant/lifetime errors retain v1 codes.
The PNG is at most 1024 pixels on either edge (aspect ratio preserved, no upscale),
at most 1,048,576 pixels and 3,145,728 bytes before base64. Dimensions are checked
before PNG encoding and again before response. Nonfinite/zero/negative or >32768
point source dimensions and SC content lists over 4096 windows fail closed. The capture preparation deadline is 2 seconds
from entry, including AX preparation, content lookup, screenshot, PNG encoding and
final commit. AX preparation retains its separate 2-second/message bounds.

Capture initiation is synchronously authorized under the same grant lock as revoke,
checking generation, pending-operation token, peer/session lifetime, window/focus
and permissions immediately before enqueueing the one-shot OS request. Revoke that
wins this boundary prevents initiation, even before a backend cancellation waiter
is registered. A completion gate orders initiation with cancellation/deadline and
releases the async waiter without waiting for an OS callback. ScreenCaptureKit has
no cancellation API for a one-shot screenshot already submitted; late callbacks
are discarded and cannot publish images/targets. Grant and permission validation
runs again at response commit. Reconnect never restores a grant.

The test-only pipe harness now composes the real AX/capture backends with retained
fake window/node and fake screenshot sources. `includeScreenshot:true` returns a
valid synthetic 1x1 PNG; no owner desktop is read. Additional pipe commands:
`capture-hold` (hold the next callback), `capture-release` (release a held callback),
`capture-permission-loss`, `window-replacement`, `pid-reuse`, and `focus-loss`.
`count` reports `captures` (fake capture initiations) beside `count` (fake inputs).
This supports cancellation/revoke/timeout checks over the real native Unix socket.

REMAINING interactive verification: real ScreenCaptureKit and OS Screen Recording
prompts, Retina/scaling and selected-window privacy, local picker/focus, real AX,
and revoke during OS work. Automated results do not claim these passed.

### Actual Oracle stdio harness smoke

From the repository root, build the XCTest bundle and run the opt-in regression:

```sh
swift test --package-path apps/native --filter DesktopControl
JUANCODE_DESKTOP_HARNESS="$PWD/apps/native/.build/out/Products/Debug/JuancodeDesktopTests.xctest" pnpm --filter @juancode/oracle-mcp exec vitest run src/desktop-control-client.test.ts
```

The launcher executes `/usr/bin/xcrun xctest -XCTest
JuancodeDesktopTests.DesktopControlHarness/testPipeHarness <bundle>` with control
FD 3 and result FD 4 inherited. Read the first result's `socket`, then launch
`tsx apps/oracle-mcp/src/desktop-control-main.ts --socket <socket>` through the
normal MCP SDK StdioClientTransport. This argument only selects an endpoint:
absolute path/length, ownership, modes, symlink and ancestor checks still apply,
as does native peer authentication. With no argument the production endpoint is
unchanged. No identity argument or environment override is supported.

Close the MCP client and control pipe on every exit; EOF runs Swift teardown.
The harness also bounds its own lifetime. The regression asserts initialize/list,
ungranted, approve, PNG observation, one fake press, replay rejection and socket
and fixture-directory removal. This is synthetic identity/AX/capture evidence,
not proof of production caller identity or interactive desktop permissions.

### Simulated integration matrix fixture controls

The integration suite in `apps/oracle-mcp/src/desktop-control.integration.test.ts`
uses the same FD3/FD4 XCTest launcher and actual stdio entrypoint as the smoke.
Build first, then run with `JUANCODE_DESKTOP_HARNESS` as above, replacing the test
filename with `src/desktop-control.integration.test.ts`.

Test-only identity sources assign the first kernel socket peer to synthetic Claude
session `fixture` and the next distinct peer to session `other`; both pass the
real identity algorithm against separate synthetic direct-child process pins.
Only `fixture` receives local simulated approval. This allows an authenticated
second stdio client to exercise `wrong_session` without accepting a supplied
session ID. `session-exit` removes authoritative live sessions;
`lifetime-unknown` makes process reads throw; `pid-reuse` changes CLI birth.
`service-exit` stops IPC just like app shutdown. No production identity seam changes.

The selected window retains immutable capture identity 42. `window-replacement`
changes the independently modeled current window number to 43; validation rejects
it rather than selecting it. `window-exit`, `permission-loss` and `focus-loss`
change separate window-lifetime, Accessibility and focus facts. These commands
leave IPC running so operation/commit validation itself must reject. Capture
permission remains independent (`capture-permission-loss`). Tests hold capture,
mutate each fact, release callbacks and verify zero input/no image publication.
These are simulations, not proof of real OS window/focus/permission behavior.

`expire-targets` advances only the injected AX monotonic clock by 30 seconds;
production defaults remain unchanged. This tests TTL independently of the IPC
idle timeout, without issuing a failed press that would invalidate all targets.
