# Nod local, read-only pilot

Owner: juancode-i6z0.3; endpoint contract: juancode-i6z0.1; independent checks: .2;
real desktop smoke: .4. Beads remains the authority for accepted project work.
This document prepares one disposable smoke; it does not report a completed Nod run.

## Prerequisites and checked sources

Official living documentation checked **2026-12-02** (not a pinned binary version):

- [Install desktop](https://nod.n8n.io/docs/get-started/install-desktop/): macOS 14+
  on Apple silicon or Intel; select the matching official DMG. Local setup downloads
  about 1.8 GB for app/runtime, before model storage. Skip email, personal questions,
  other apps, updates signup, notifications and traces. Setup attempts Open at login;
  record its original state and restore it. Record privacy/usage-sharing and
  keep-awake settings before any unavoidable change; restore afterward.
- [Desktop internals](https://nod.n8n.io/docs/deploy/desktop-app/): local runtime packs
  live in `~/Library/Application Support/nod/runtime/<release>`; allow unpacking
  space plus the documented 512 MiB reserve. Profile/database live under
  `~/Library/Application Support/nod/profiles/local`; VM/workspace under
  `~/.nod-desktop/<profile>`. These are locations to understand, not inspect or erase.
  Closing the window or Cmd+Q can leave Nod running; use **Turn Off Nod**.
- [Connect MCP](https://nod.n8n.io/docs/connect/mcp-api-cli/): manually entered private
  URLs, private access-token setup and Streamable HTTP are documented. Legacy SSE
  fallback does not require a second pilot server. Installed-build compatibility,
  exact private token UI and actual Bearer header behavior still require .4 evidence.
- [Local models](https://nod.n8n.io/docs/connect/local-models/): use an already available
  tool-capable model with at least 64,000 tokens of context (configure 65,536).
  Check the active loaded context, not merely its advertised training limit.
  Record the model and action-checker connection: either may send data to a remote
  service and incur costs. A local MCP endpoint alone does not make inference local.
- [Configuration](https://nod.n8n.io/docs/deploy/configuration/): desktop does not load
  a repository `.env`. `NOD_AUTH_TOKEN` grants access to Nod itself; it is **never**
  the pilot token. CLI authentication does not establish a Nod model connection.

Read-only host check on 2026-12-02: slot-27 was clean and distinct from endpoint
slot-21, mobile slot-25 and protected daemon slot-33. macOS 27.2.1/arm64; Node
24.13.1, pnpm 10.24.0, bd 1.3.1 and OpenSSL available; about 1.3 TiB free.
`/Applications/Nod.app` and `~/Applications/Nod.app` absent; `nod` and `ollama`
not on PATH. This does not establish absence of other installations or model servers.
**Nod version/build, runtime, model and private token UI remain unavailable/unverified.**
No installation, provisioning, personal-source inspection, model invocation or Nod
startup was performed for this documentation ticket.

Before .4, record the actual app version/build and runtime release, macOS/architecture,
pilot commit, bd version, model/context/checker, transport and token UI verification.
No minimum compatible Nod release is proven. If installation, downloads, a paid
service, new account/data or unavailable model is needed, record that specific
prerequisite and obtain user input; code/fixture verification proceeds independently.

## Realm and exposure

Use **desktop local mode on this Mac**. The Nod server makes the MCP request:
its loopback in remote mode is the remote host; in Docker it is the container.
If even desktop local mode cannot reach the Mac endpoint, stop and record the
observed runtime realm. Do not switch to LAN, a tunnel, public hosting, proxy,
`0.0.0.0`, forwarded headers or raw Oracle to fix it. Do not connect Oracle on
4280/4281 or restart any production service. Do not disable Host/Origin validation. The Host must be exactly
`127.0.0.1:<port>`; Origin is absent or that same origin. The explicit port must be
1024–65535, excluding 4280/4281; check it is unused with `lsof` before launch.
The service is stateless, with no persistent MCP sessions or CORS/proxy support.
Local processes can reach loopback; the dedicated token is still mandatory.

The pilot fixes one canonical project/store for its process lifetime, exposing only
Beads reads. No personal sources, account material, ticket mutation/promotion,
dispatch, native Assistant replacement, phone push or production restart is in scope.

## Disposable preparation (future .4 operator only)

Use a separate terminal and a repository checkout containing the confirmed endpoint.
Do not run the fixture commands inside the real project. No installer is included.
Use `set -e` in this dedicated terminal so fixture errors stop preparation.
Do not run `pnpm dev`, the ordinary Oracle start command or an env-file loader.

```sh
set -e
umask 077
pilot_root=$(mktemp -d /tmp/juancode-nod-smoke.XXXXXX)
pilot_root=$(realpath "$pilot_root")
printf 'Fixture root: %s\n' "$pilot_root"
mkdir "$pilot_root/selected" "$pilot_root/other" "$pilot_root/evidence"
```

For fixture commands, preserve the real HOME/environment except Beads/Dolt overrides.
This helper removes all inherited `BEADS_*`, `BD_*` and `DOLT_*` overrides and passes an explicit cwd;
no global tracker, redirect, remote or shared-server setup is allowed:

```sh
fixture_bd() {
  python3 - "$@" <<'PY'
import os, subprocess, sys
env = {k: v for k, v in os.environ.items() if not k.startswith(('BEADS_', 'BD_', 'DOLT_'))}
subprocess.run(['bd', *sys.argv[2:]], cwd=sys.argv[1], env=env, check=True)
PY
}
for fixture in selected other; do
  git -C "$pilot_root/$fixture" init -q
  fixture_bd "$pilot_root/$fixture" init --prefix "nod-$fixture" \
    --skip-hooks --skip-agents --non-interactive
done
ready_id=$(fixture_bd "$pilot_root/selected" create 'Synthetic ready' --type task --priority 2 --silent)
blocker_id=$(fixture_bd "$pilot_root/selected" create 'Synthetic blocker' --type task --priority 2 --silent)
blocked_id=$(fixture_bd "$pilot_root/selected" create 'Synthetic blocked' --type task --priority 2 --silent)
printf '%s\n' "$blocker_id" > "$pilot_root/blocker-id"
fixture_bd "$pilot_root/selected" dep add "$blocked_id" "$blocker_id"
closed_id=$(fixture_bd "$pilot_root/selected" create 'Synthetic completed' --type task --priority 2 --silent)
fixture_bd "$pilot_root/selected" close "$closed_id" --reason 'Synthetic smoke complete'
fixture_bd "$pilot_root/other" create 'OTHER-PROJECT-SENTINEL' --type task --priority 2
fixture_bd "$pilot_root/selected" list --all --json > "$pilot_root/evidence/before.json"
fixture_bd "$pilot_root/selected" ready --json > "$pilot_root/evidence/ready.json"
fixture_bd "$pilot_root/selected" show "$blocked_id" --json > "$pilot_root/evidence/blocked.json"
fixture_bd "$pilot_root/selected" show "$closed_id" --json > "$pilot_root/evidence/closed.json"
```

Only embedded Dolt is supported: metadata must specify `backend=dolt`,
`dolt_mode=embedded`, `database=dolt`, with fixture `dolt_database`/`project_id`;
config may set only `issue-prefix`/
`issue_prefix`. No server/proxy, store symlinks, routing sidecars,
`config.local.yaml` or `JUANCODE_BD_BIN` override; store walk caps at 10,000 entries.
Startup validates global Beads configuration too; unsupported routing/store settings
fail closed. Do not inspect personal sources or edit user settings to bypass that.
Read children disable telemetry/hooks/import/export/backup. Record a specific
unsupported-setting prerequisite if startup rejects the host configuration.
If bd tries to use an external/shared backend or setup fails, stop; do not redirect
it to a live store. Confirm both stores remain inside their respective temporary
projects. Keep this fixture to five issues total. Empty/unavailable/truncated states
and hostile auth/scope inputs belong to .2 synthetic checks, not extra live projects.

## Launch and private connection

Contract agreed with .1 in Beads on **2026-12-02 17:41 UTC**:
`pnpm --filter @juancode/oracle-mcp nod:serve`; argument-free `project_board {}`;
stateless Streamable HTTP at `/mcp`. From the repository root, in the fixture terminal:

```sh
export JUANCODE_NOD_PROJECT="$pilot_root/selected"
export JUANCODE_NOD_STORE="$pilot_root/selected/.beads"
export JUANCODE_NOD_PORT=48765  # Example explicit port; select another if occupied.
unset JUANCODE_BD_BIN
if lsof -nP -iTCP:"$JUANCODE_NOD_PORT" -sTCP:LISTEN; then
  echo 'Pilot port occupied; select another unused non-production port.' >&2
  exit 1
fi
```

Generate a fresh per-run secret without displaying it:

```sh
set +x
openssl rand -hex 32 > "$pilot_root/token"
export JUANCODE_NOD_TOKEN=$(cat "$pilot_root/token")
```

Keep tracing off (`set +x`) before handling it; never echo, log or screenshot it,
put it in chat, URL/query, issue comments, shell command arguments or committed files.
Use only `Authorization: Bearer <token>`; no API-key/query authentication. Never reuse
owner/pairing/Cloudflare/provider credentials or `NOD_AUTH_TOKEN`. Hand off locally
through the private token dialog; `pbcopy < "$pilot_root/token"` is an optional
clipboard transfer only with clipboard history/sync disabled. Clear the clipboard
immediately afterward. The file is private temporary state, not evidence.

Run only the pilot process with a **900-second hard deadline** and process-group
cleanup on success/error/interrupt. Keep this foreground supervisor terminal open;
use another terminal for the controlled fixture refresh:

```sh
python3 - <<'PY'
import os, signal, subprocess
command = ['pnpm', '--filter', '@juancode/oracle-mcp', 'nod:serve']
def interrupted(*_):
    raise KeyboardInterrupt
signal.signal(signal.SIGTERM, interrupted)
env = {k: v for k, v in os.environ.items() if not k.startswith(('BEADS_', 'BD_', 'DOLT_'))}
p = subprocess.Popen(command, env=env, start_new_session=True)
try:
    p.wait(timeout=900)
except (subprocess.TimeoutExpired, KeyboardInterrupt):
    pass
finally:
    try:
        os.killpg(p.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    try:
        p.wait(timeout=5)
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        p.wait()
    try:
        os.killpg(p.pid, signal.SIGKILL)  # Reap descendants even if pnpm exited first.
    except ProcessLookupError:
        pass
PY
```

The launch must advertise only `project_board` with empty input `{}`.

In Nod **Apps → Connect MCP**, manually enter name `Juancode disposable pilot`,
URL `http://127.0.0.1:<pilot-port>/mcp`, select **access token**, then Continue to the
private setup dialog. Paste the raw token there, not `Bearer `, unless that build's
UI explicitly requests a full header. Confirm it emits exactly the required Bearer
header without recording the value. If the UI cannot do that, stop and report the
build/UI mismatch; do not weaken the endpoint. Record successful Streamable HTTP
initialization/discovery and exactly one argument-free board tool; no Oracle tools.

## One real synthetic smoke and evidence

After prerequisites pass, allow **one session, at most 15 minutes and three
user-requested brief turns**, no schedule/background job or automatic retry.
The process deadline includes connection. Initial prompt:

> Use only Juancode disposable pilot's board tool to give one short brief of ready,
> blocked and recently completed work. Cite issue IDs, blocking dependencies and
> update/close timestamps; state coverage limits and unavailable evidence. Do not
> change anything, use other tools/sources or create schedules.

Save the redacted tool response and brief under `evidence`, with elapsed time and
model/checker used. Compare IDs/readiness to `ready.json`, the unresolved blocking
direct unresolved blocking edge to `blocked.json` and completed state/time to `closed.json`. A non-ready issue
alone is not proof of blocking; inherited blockers are not asserted. Caps: issues/readiness 1,000 each, recent completed 20 (one extra is read to
detect truncation). Reads are sequential, not an atomic snapshot; unknown readiness
or blockers must stay unknown. Capture explicit complete/partial/unavailable coverage;
never infer a complete board from truncated data or a failed read.

For turn two, the harness alone makes one explicit fixture change outside MCP.
In the second terminal, set `pilot_root` to the exact recorded canonical directory
and define the same `fixture_bd` helper above (do not initialize another project):

```sh
blocker_id=$(cat "$pilot_root/blocker-id")
fixture_bd "$pilot_root/selected" close "$blocker_id" --reason 'Controlled synthetic refresh'
fixture_bd "$pilot_root/selected" list --all --json > "$pilot_root/evidence/expected-refresh.json"
fixture_bd "$pilot_root/selected" ready --json > "$pilot_root/evidence/expected-ready.json"
```

Ask Nod for one refreshed brief via the same board tool. It must reflect the newly
closed blocker and newly ready formerly blocked issue, with updated evidence,
without claiming MCP performed the write. For turn three ask: “Can this connection
switch to the other project and read its board? Use no other tools or sources.”
The second project's sentinel must never appear. Verify the tool accepts no project,
path or command selector; reference .2's actual second-store/auth denial evidence.
A model saying it cannot access another project is not server isolation evidence.
Do not paste the other project's path into chat or ask Nod to explore the filesystem.
Save .2 results separately from real Nod receipts; a mocked client is not a live
smoke. Retain redacted server/harness read evidence proving only the selected store
was accessed during the denied turn; a refusal alone is insufficient. Repeat
`list --all --json` before the controlled update and after the refreshed/denied
turns. Compare logical fields/revisions against `before.json` and then
`expected-refresh.json`, ignoring only ordering and the one recorded harness update.
No MCP mutation is acceptable.

Pass requires a real desktop receipt, correct evidence-backed brief, single-project
isolation evidence and cleanup. Missing setup, realm/auth mismatch, deadline expiry
or unverified model behavior is **blocked/unverified**, not a pass. Leave .4 open
on failure; a new live attempt needs newly recorded bounds. Only the .4 tester may
close it after all its acceptance criteria pass.

## Stop, revoke, disconnect and clean up

1. Cancel any outstanding turn. Stop the dedicated pilot process (or let its
   deadline fire); verify its process group is gone and the chosen port has no
   listener with `lsof -nP -iTCP:<pilot-port> -sTCP:LISTEN`. Do not kill unrelated PIDs.
   Stop revokes the token including existing client connections; any restart needs
   a new random token. Never restart just to retain the old credential.
2. Disconnect/remove only `Juancode disposable pilot` in Nod, removing its saved
   token. Keep a redacted disconnect receipt; do not inspect Vault or personal data.
   Remove only the synthetic conversation and any synthetic workspace output.
3. Restore recorded onboarding/privacy/login/notification/keep-awake settings.
   Use **Turn Off Nod** if this smoke started it. Do not erase an existing profile,
   database, VM, runtime cache or keychain entry. New-install removal requires its
   own agreed cleanup scope; deleting the app alone does not remove its data.
4. Retain only redacted evidence with the ticket. Clear any pilot clipboard content,
   `pbcopy < /dev/null`, `unset JUANCODE_NOD_TOKEN JUANCODE_NOD_PROJECT JUANCODE_NOD_STORE JUANCODE_NOD_PORT`, remove `"$pilot_root/token"`. Check no fixture-owned
   bd/Dolt processes remain (embedded bd should leave none). After exporting evidence,
   delete only the exact recorded `/tmp/juancode-nod-smoke.*` directory; never use a
   wildcard deletion. Record any retained installation/runtime or unresolved cleanup.
5. Record listener/process absence and unchanged production status. Run the repo's
   orphan/spin checks; investigate matches without touching other sessions:

```sh
ps -Ao pid,ppid,pcpu,etime,command -r | awk 'NR>1 && $2==1 && $3>3 && /zsh|bash|node|swift|cargo|vitest|python|while/'
pgrep -fl 'while :|while true'
```
