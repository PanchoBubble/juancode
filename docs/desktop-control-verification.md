# Desktop control simulated integration

Base combined implementation: origin/main
`5ddd69443aa2ecc7b871f10df80dad742046810e`. The integration change containing this
report adds tests and documentation only; its landed commit is discoverable with
`git log origin/main -- apps/oracle-mcp/src/desktop-control.integration.test.ts`.

The suite launches the actual opt-in stdio entrypoint through the installed MCP
SDK, initializes/lists/calls tools, and connects to the real Swift IPC, identity,
grant, AX and capture backends with test-only process/window/capture/input sources.
No HOME/CODEX_HOME override, desktop action, sidecar restart or Rust change.

Commands from the repository root:

```sh
swift build --package-path apps/native
swift test --package-path apps/native --filter DesktopControl
JUANCODE_DESKTOP_HARNESS="$PWD/apps/native/.build/out/Products/Debug/JuancodeDesktopTests.xctest" pnpm --filter @juancode/oracle-mcp exec vitest run src/desktop-control.integration.test.ts src/desktop-control-client.test.ts
pnpm check
# On a loaded machine, retain the full test set with bounded concurrency:
pnpm test --maxWorkers=2
```

## Automated matrix

| Path through actual stdio and native service | Assertion |
| --- | --- |
| Observe before local approval | ungranted, zero inputs |
| Another authenticated synthetic Claude session on the same socket | wrong_session, zero inputs |
| Observe without image, optional selected-window synthetic PNG | opaque observation, PNG content |
| New observation replaces previous handles | stale_target, zero inputs |
| Observe → press → replay | exactly one fake input; replay stale_target |
| AX clock advances 30 seconds after observation | stale_target, zero inputs |
| Revoke before press | rejection, zero inputs |
| Permission/focus/window exit/exact window replacement before press | rejection, zero inputs |
| PID birth reuse/unknown process lifetime/session exit before press | rejection, zero inputs |
| App/service stop before press | rejection, zero inputs |
| Capture permission loss/window replacement before screenshot | rejection, zero inputs, zero captures |
| Held capture then revoke, AX permission loss, focus loss, window exit/replacement, PID reuse, unknown lifetime, capture permission loss, session exit, app/service stop | no image published, zero inputs, retained press rejected after late callback release |
| Normal MCP cancellation during held capture | client abort, no later input or usable target |
| HTTP entrypoint exposure | static negative assertion on actual index.ts; no desktop import/registration |

Fixtures independently model permission, focus, window membership and exact window
number. Replacement changes the current window, never the retained selected
identity. Process sources model separate authenticated sessions, CLI birth reuse,
unreadable identity and removal of live sessions. App/service exit invokes actual
IPC shutdown; it does not terminate the XCTest process. TTL uses the existing AX
clock injection, not a failed keepalive press or a disconnected idle socket.
Every rejection scenario checks zero fake inputs; success/replay checks one.
Each harness is bounded, EOF-cleaned, awaited, and its private directory removed.

## Verification results

Swift build passed. Rebuilt DesktopControl tests: 34 passed, one opt-in harness
skip. Explicit inherited-FD integration runs enable the skipped pipe harness.
Explicit matrix/client run: 48/48 passed (28 matrix cases plus 20 client/smoke cases).
Root lint/typecheck passed. Full tests passed with two workers (Oracle 1132
passed, 29 opt-in skips; wire 85 passed, eight skips). Default-worker attempts
and baseline checks are detailed below.
The ordinary root suite skips the opt-in native matrix without its bundle variable.

During initial root checks, unchanged baseline nod-mcp.test.ts failed its `bd where`
fixture command in "bounds output and kills a timed-out reader subprocess".
The test and implementation had no diff against baseline `5ddd6944`; its isolated
rerun passed (one passed, fourteen filtered), and the next full run passed all
15 nod tests. That full run hit an unrelated assistant-context 5-second timeout
while native integration/build also ran. A subsequent default-worker root run
passed nod and assistant-context but timed out in the unchanged dispatch-queue
mailbox test at five seconds. No unrelated test or timeout was changed.
The full test set was rerun with two workers to reduce contention.

First slice supports uniquely provable daemon-direct signed Claude `--session-id`
or `--resume UUID` callers. Fresh Codex, wrappers, duplicates and unreadable or
remote identity fail closed. Fake identity tests do not prove production binding:
the protocol document records prerequisite harmless kernel credential/signed Claude
inspection. No upstream implementation was copied; reviewed reference is OpenSky
`f4297133d033dbf7a9b4f78dccafbbd81d03b69b` (MIT, Saad Kamal and Opensky
contributors). No copied code requiring notice insertion is present here.

REMAINING, unperformed: interactive Accessibility/Screen Recording permission
prompts, picker and exact local approval, real AX observation/press, real SCK,
Retina/scaling, selected-window privacy and live revoke. Automated fixtures do not
prove these product behaviors. Parent closure belongs to the orchestrator.
