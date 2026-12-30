# Program status provider compatibility

Which of the CLIs juancode launches report their own status with
[Program Status Protocol revision 0.4](https://www.superlogical.com/rex/docs/build/program-status)
(OSC 7501), from which version, and what was actually checked. First audited 2026-11-06;
every row rechecked **2026-12-30**. 0.4 was still the latest revision on that date.

This covers the interactive terminal UIs that juancode runs directly in a PTY, not
print/SDK modes, web or desktop interfaces, or a CLI nested inside another multiplexer.
"Compatible" means the CLI emits records the existing parser accepts. It does not mean
the reports fully describe the work still running.

## Matrix

"Verified locally" is a real start/exit run on this host. "Source only" was read in the
vendor's docs, changelog or tagged source and was not exercised here.

| Provider    | Supported since                                                                  | Installed / latest on 2026-12-30 | Verified locally on 2026-12-30                                                                                                 |
| ----------- | -------------------------------------------------------------------------------- | -------------------------------- | ------------------------------------------------------------------------------------------------------------------------------ |
| Claude Code | 2.1.295 ([docs][claude-docs], [changelog][claude-log])                           | 2.1.358 / 2.1.358                | Feature query, `idle`; `blocked` + `kind=permission` at the folder trust prompt. BEL, `app=claude-code`.                       |
| Codex       | 0.163.0 ([#52725][codex-first])                                                  | 0.180.0 / 0.180.0                | `idle`, then `clear` on exit. ST, `app=codex`. No query is sent.                                                               |
| OpenCode    | 2.1.0 ([#55172][oc-first]); absent from every 2.0.x tag and 1.19.6               | 2.2.1 / 2.7.0                    | Feature query, `idle`. ST, `app=opencode`. **2.7.0 itself: source only.**                                                      |
| Kimi Code   | 2.4.0 ([#4347][kimi-first], [changelog][kimi-log]); absent from the 2.3.0 tag    | 2.5.2 / 2.12.0                   | Feature query; `blocked` + `kind=permission` at workspace trust. ST, `app=kimi-code`. **2.12.0: source only.**                 |
| Antigravity | 1.4.0 ([changelog][agy-log])                                                     | 1.6.2 / 1.6.6                    | Feature query; `blocked` + `kind=auth`, `blocked` + `kind=permission`, `idle`. BEL, `app=antigravity`. **1.6.6: source only.** |
| Cursor      | **Unknown.** No emitter found in the 2026.12.15 build; no vendor statement found | 2026.12.15 / not checked         | Not run, see below.                                                                                                            |

Antigravity is hidden from the provider pickers; existing sessions still work.

### Coverage and limits (source only)

- **Claude Code.** Reports working, waiting on you, and done. Since 2.1.326 it also lists
  background commands, monitors and MCP tasks, stays `working` while waiting on them, and
  reports for attached background sessions. Inside tmux it probes tmux, not the outer
  terminal, and `allow-passthrough` does not change that.
  `CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1` turns off both probing and reporting.
- **Codex.** 0.163.0 has `idle`, `working` and `blocked`; `done`, `error` and blocking
  kinds arrived in 0.164.0 ([#54114][codex-done]). Since 0.166.0 it stays silent on VTE
  older than 0.54 ([#57612][codex-vte]). Since 0.174.0 startup dialogs get child records
  such as `startup/trust` ([#64384][codex-startup]). See the [0.180.0 emitter][codex-src].
- **OpenCode.** A root summary plus one record per session, with titles, messages and
  blocking kinds. `done` and `error` exist only since 2.6.0 ([#71422][oc-done],
  [2.7.0 source][oc-src]). The installed 2.2.1 never sends them, so completion there comes
  only from juancode's inferred activity.
- **Kimi Code.** The root record covers all five states and blocking kinds. Subagents get
  child records, except under tmux, screen, Zellij or Herdr; the root is still reported
  there. See the 2.12.0 [controller][kimi-src] and [encoder][kimi-enc].
- **Antigravity.** Covers `idle`, `working`, `blocked`, `done` and `error`. Since 1.5.10 it
  stays `working` while waiting for background subagents or tasks. `AGY_CLI_OSC7501=off`
  disables reports; `AGY_CLI_OSC7501_MESSAGES=brief` drops the details.
- **Cursor.** The only `7501` matches in the 2026.12.15 bundle's main script are unrelated
  number tables. It was not started: no environment switch for its updater was found, and
  an update could have replaced the installed command. On this host `cursor-agent` on PATH
  is a symlink to xAI's Grok Build 2.0.31, so a `cursor` session runs Grok, not Cursor.
  Grok Build is not a juancode provider and was not checked.

No provider needs a juancode-installed hook, a shadow configuration directory, or an
environment or config override for any of this.

## What the local checks did and did not establish

On macOS, each CLI was started in a fresh pseudo-terminal, once in an empty directory and
once in a juancode worktree, with the user's own provider configuration. No prompt was
sent and no dialog was accepted. The harness answered the 7501 query with the fixed `?`
reply, sent only Ctrl-C after 10 seconds, and reaped the process group. Claude and Kimi did
not exit on Ctrl-C in that window and were terminated, so their exit reports are unknown.

Differences from a real juancode launch: updaters were disabled through each CLI's
environment switch, variables from the surrounding Claude, Rex and juancode session were
removed, and Codex ran with `--no-daemon` and OpenCode with `--standalone`. Provider config
files and installed binaries were identical before and after.

```text
Claude 2.1.358      ESC ] 7501 ; ? BEL
  worktree          ESC ] 7501 ; state=idle:app=claude-code BEL
  empty directory   ESC ] 7501 ; state=blocked:app=claude-code:kind=permission:msg=… BEL
Codex 0.180.0       ESC ] 7501 ; state=idle:app=codex ST
                    ESC ] 7501 ; state=clear ST
OpenCode 2.2.1      ESC ] 7501 ; ? ST
                    ESC ] 7501 ; state=idle:app=opencode ST
Kimi 2.5.2          ESC ] 7501 ; ? ST
                    ESC ] 7501 ; state=blocked:app=kimi-code:kind=permission:msg=… ST
Antigravity 1.6.2   ESC ] 7501 ; ? BEL
                    ESC ] 7501 ; state=blocked:kind=auth:app=antigravity:msg=… BEL
                    ESC ] 7501 ; state=blocked:kind=permission:app=antigravity:msg=… BEL
                    ESC ] 7501 ; state=idle:app=antigravity BEL
```

The captured bytes were fed through the parser in
`crates/juancoded-vt/src/program_status.rs`: every query was answered and every report
became the expected record. No compatibility failure was demonstrated, so the parser was
not changed. The bare `?` reply stays valid: revision 0.4 defines it as exactly the five
states and three kinds the parser accepts.

Not exercised locally: `working`, `done` and `error` during a real turn, questions, tool
permission prompts, child records and long text. (The 2026-11-06 run did see `working`
during startup from Claude 2.1.319 and Codex 0.167.0.) Versions older than those listed are
unknown unless a row says otherwise. Recheck after provider upgrades.

## Provenance, availability and authority

Explicit program reports and inferred agent activity are different evidence, and the
interface keeps them apart:

- **Status line.** Explicit reports are prefixed **Program**; hovering names the source
  session or pane (`ProgramStatusBadge.swift`).
- **Explain Status.** The sidebar session menu shows the activity juancode inferred, the
  source and rule behind it (transcript, screen or lifecycle) and its age. Reports sit
  below, under "Program-reported (never changes activity)". The same data is at
  `GET /api/sessions/:id/activity`, as `evidence` and `programStatus`.
- **Attention inbox.** Program-only items carry `source:"program"`, and native and Telegram
  label them as program reports. Agent and program evidence can share an item, but neither
  can erase the other.

No report ("No current explicit report" in Explain Status) means only that there is no
current record: the CLI may be too old, disabled, starting up, cleared, or in an
unsupported launch mode. It does not mean the agent is idle.

Every report is untrusted display and attention metadata. It never approves an action,
writes input, releases a queue, or overrides inferred activity. Queue readiness needs its
own evidence model, tracked in juancode-3nj (agent input blockers versus prompt delivery
readiness).

That boundary also covers incomplete upstream reports. Before 2.1.326 Claude Code could
report `done` while background subagents or shells were still running
([#107672][claude-bg], closed as a duplicate); its changelog describes the change, which was
not verified here. A `done` record is something the program said, not proof that all of the
session's work has finished.

[claude-docs]: https://code.claude.com/docs/en/terminal-config#see-session-status-in-your-terminal
[claude-log]: https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md
[claude-bg]: https://github.com/anthropics/claude-code/issues/107672
[codex-first]: https://github.com/openai/codex/pull/52725
[codex-done]: https://github.com/openai/codex/pull/54114
[codex-vte]: https://github.com/openai/codex/pull/57612
[codex-startup]: https://github.com/openai/codex/pull/64384
[codex-src]: https://github.com/openai/codex/blob/rust-v0.180.0/codex-rs/tui/src/terminal_program_status.rs
[oc-first]: https://github.com/anomalyco/opencode/pull/55172
[oc-done]: https://github.com/anomalyco/opencode/pull/71422
[oc-src]: https://github.com/anomalyco/opencode/blob/v2.7.0/packages/tui/src/context/program-status.ts
[kimi-first]: https://github.com/MoonshotAI/kimi-code/pull/4347
[kimi-log]: https://moonshotai.github.io/kimi-code/en/release-notes/changelog.html
[kimi-src]: https://github.com/MoonshotAI/kimi-code/blob/%40moonshot-ai/kimi-code%402.12.0/apps/kimi-code/src/tui/controllers/program-status.ts
[kimi-enc]: https://github.com/MoonshotAI/kimi-code/blob/%40moonshot-ai/kimi-code%402.12.0/packages/pi-tui/src/program-status.ts
[agy-log]: https://github.com/google-antigravity/antigravity-cli/blob/main/CHANGELOG.md
