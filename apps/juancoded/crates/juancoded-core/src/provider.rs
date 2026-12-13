//! Provider specs and binary resolution — a port of `JuancodeCore/Providers.swift`.
//!
//! The prime directive lives here. The only args we pass are a session-id pin
//! (where the CLI supports one) and an opt-in skip-permissions flag — every CLI here
//! has a flag for that, so the env overlay is always empty and the child inherits
//! `environ` verbatim.

use std::collections::HashMap;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use crate::model::ProviderId;
use crate::preset::Preset;

/// Per-session knobs that influence the spawned CLI's argv.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SpawnOptions {
    /// "Accept all" mode — no permission/approval prompts.
    pub skip_permissions: bool,
    /// Pin the CLI to a model. `None` = the CLI's own default. Model *names*
    /// differ per CLI; we forward whatever was asked for and let it validate.
    pub model: Option<String>,
    /// A per-spawn instruction set, already resolved by `PresetStore`. `None` = none.
    /// One name, one mechanism per provider — see [`Preset`] for why each provider
    /// takes a different half of it.
    pub preset: Option<Preset>,
}

/// Where a provider's resumable conversation id comes from.
///
/// Only Claude lets us name it, so only Claude is resumable the moment it starts.
/// The others write theirs into their own state and we go and read it, which is
/// why the variants name the file rather than just saying "later".
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IdSource {
    /// `--session-id <ours>`: the CLI adopts our UUID, so there is nothing to find.
    Pinned,
    /// Codex writes `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl` at startup, and
    /// its first line carries the id and the cwd.
    CodexRollout,
    /// opencode writes a `session` row into its own SQLite, on the first message and
    /// not at spawn, so this one can be minutes away.
    OpencodeDb,
    /// kimi records every conversation in `$KIMI_CODE_HOME/sessions/<workdirKey>/<id>/`
    /// and mirrors `{sessionId, sessionDir, workDir}` lines into its own
    /// `session_index.jsonl`, which is what we read.
    KimiIndex,
    /// agy keeps its conversations under `~/.gemini/antigravity/` (a `brain/<id>/`
    /// directory per conversation plus a SQLite index). Nothing reads that store yet,
    /// so an agy session starts and stays unresumable by id after a restart.
    AntigravityStore,
    /// Cursor writes `~/.cursor/chats/<md5(cwd)>/<id>/meta.json` (with `cwd`,
    /// `createdAtMs`, `isSubagent`) when a chat starts, and resumes with `--resume <id>`.
    CursorStore,
}

/// Pure description of how to launch/resume a provider. No binary resolution here
/// (that's `resolve_provider_bin`) so specs stay cheap and testable.
pub struct ProviderSpec {
    pub id: ProviderId,
    pub label: &'static str,
    /// Where the resumable id comes from, and therefore when it is known.
    pub id_source: IdSource,
    /// Whether the program reads bracketed-paste markers.
    pub bracketed_paste: bool,
    pub start_args: fn(&str, &SpawnOptions) -> Vec<String>,
    pub resume_args: fn(&str, &SpawnOptions) -> Vec<String>,
    /// Entries to overlay on the inherited environment. Empty for every provider
    /// that has a flag — an empty overlay means the child inherits `environ`
    /// verbatim, which is the point.
    pub spawn_env: fn(&SpawnOptions) -> HashMap<String, String>,
}

impl ProviderSpec {
    /// True when the CLI adopts our session id at spawn, so the session is
    /// resumable immediately and there is no discovery to run.
    pub fn pins_session_id(&self) -> bool {
        self.id_source == IdSource::Pinned
    }
}

fn claude_perm_args(skip: bool) -> Vec<String> {
    // Deliberately NOT passing `--allow-dangerously-skip-permissions` for
    // non-bypass sessions: on real Claude builds it activates bypass and forces an
    // interactive prompt, which breaks plain resume. Bypass is strictly opt-in.
    if skip {
        vec!["--dangerously-skip-permissions".into()]
    } else {
        vec![]
    }
}

fn model_args(model: &Option<String>) -> Vec<String> {
    match model {
        Some(m) if !m.is_empty() => vec!["--model".into(), m.clone()],
        _ => vec![],
    }
}

/// claude's `--append-system-prompt <body>`: the one true append of the four, and
/// the only mechanism where juancode supplies the prose. Empty when no preset, or when
/// a body somehow did not resolve — `PresetStore::resolve` refuses for claude before we
/// ever get here, so the `None` branch is belt, not a silent drop.
fn claude_preset_args(preset: &Option<Preset>) -> Vec<String> {
    match preset.as_ref().and_then(|p| p.body.as_deref()) {
        Some(body) if !body.is_empty() => {
            vec!["--append-system-prompt".to_string(), body.to_string()]
        }
        _ => vec![],
    }
}

/// codex's `--profile <name>`, which layers `$CODEX_HOME/<name>.config.toml` on the
/// user's base config. We forward the name and let codex validate it, exactly as with
/// `--model`: the file is the user's to write, and inventing one for them is the
/// shadow-config move the prime directive forbids.
fn codex_preset_args(preset: &Option<Preset>) -> Vec<String> {
    match preset.as_ref().map(|p| p.name.as_str()) {
        Some(name) if !name.is_empty() => vec!["--profile".to_string(), name.to_string()],
        _ => vec![],
    }
}

/// opencode's `--agent <name>`, naming an agent defined in the user's own config.
/// Note this SELECTS rather than appends: unlike claude's flag it replaces the agent's
/// prompt wholesale, which is opencode's model of the concept and not something we can
/// paper over.
fn opencode_preset_args(preset: &Option<Preset>) -> Vec<String> {
    match preset.as_ref().map(|p| p.name.as_str()) {
        Some(name) if !name.is_empty() => vec!["--agent".to_string(), name.to_string()],
        _ => vec![],
    }
}

fn no_env(_: &SpawnOptions) -> HashMap<String, String> {
    HashMap::new()
}

pub const CLAUDE: ProviderSpec = ProviderSpec {
    id: ProviderId::Claude,
    label: "Claude Code",
    id_source: IdSource::Pinned,
    bracketed_paste: true,
    // Pin the CLI session id to our own UUID so `--resume` revives this exact
    // conversation with no discovery step.
    start_args: |juancode_id, opts| {
        let mut a = vec!["--session-id".to_string(), juancode_id.to_string()];
        a.extend(claude_perm_args(opts.skip_permissions));
        a.extend(model_args(&opts.model));
        a.extend(claude_preset_args(&opts.preset));
        a
    },
    // The preset rides on resume too: the mechanisms are per-invocation flags, so
    // a resumed session without it would quietly lose its instruction set halfway
    // through. (kimi's `--agent` can't combine with `--session`, so its resume is
    // the one exception — see KIMI.)
    resume_args: |cli_session_id, opts| {
        let mut a = vec!["--resume".to_string(), cli_session_id.to_string()];
        a.extend(claude_perm_args(opts.skip_permissions));
        a.extend(model_args(&opts.model));
        a.extend(claude_preset_args(&opts.preset));
        a
    },
    spawn_env: no_env,
};

pub const CODEX: ProviderSpec = ProviderSpec {
    id: ProviderId::Codex,
    label: "Codex",
    id_source: IdSource::CodexRollout,
    bracketed_paste: true,
    // Codex has no flag to pin a session id, so it starts clean; the id is
    // discovered from its rollout file and resumed with `codex resume <id>`.
    start_args: |_, opts| {
        let mut a = Vec::new();
        if opts.skip_permissions {
            a.push("--dangerously-bypass-approvals-and-sandbox".to_string());
        }
        a.extend(model_args(&opts.model));
        a.extend(codex_preset_args(&opts.preset));
        a
    },
    resume_args: |cli_session_id, opts| {
        let mut a = vec!["resume".to_string()];
        if opts.skip_permissions {
            a.push("--dangerously-bypass-approvals-and-sandbox".to_string());
        }
        a.extend(model_args(&opts.model));
        a.extend(codex_preset_args(&opts.preset));
        a.push(cli_session_id.to_string());
        a
    },
    spawn_env: no_env,
};

pub const OPENCODE: ProviderSpec = ProviderSpec {
    id: ProviderId::Opencode,
    label: "opencode",
    id_source: IdSource::OpencodeDb,
    bracketed_paste: true,
    // `--session <id>` continues an EXISTING conversation only — there is no flag
    // to pin a new one — so a fresh session starts clean and the id is read out of
    // opencode's own database.
    start_args: |_, opts| {
        let mut a = opencode_perm_args(opts.skip_permissions);
        a.extend(model_args(&opts.model));
        a.extend(opencode_preset_args(&opts.preset));
        a
    },
    resume_args: |cli_session_id, opts| {
        let mut a = vec!["--session".to_string(), cli_session_id.to_string()];
        a.extend(opencode_perm_args(opts.skip_permissions));
        a.extend(model_args(&opts.model));
        a.extend(opencode_preset_args(&opts.preset));
        a
    },
    // opencode's documented auto-approve flag is `--auto` (top level and on `run`).
    // An earlier attempt pinned permissions to the env var this CLI's config layer
    // reads — the one sanctioned env entry in this file — but the flag made that
    // indirection unnecessary: `spawn_env` is no_env for every provider now.
    spawn_env: no_env,
};

/// opencode's `--auto` ("auto-approve permissions that are not explicitly denied").
/// This is the CLI's own spelling of the mode the session asked for; there is no
/// `--dangerously-skip-permissions` on opencode, that flag is Claude's alone.
fn opencode_perm_args(skip: bool) -> Vec<String> {
    if skip {
        vec!["--auto".into()]
    } else {
        vec![]
    }
}

/// kimi's `--auto`, its "Never Ask mode": everything runs and is decided
/// automatically, only plans in plan mode wait for review. Stronger than `-y/--yolo`
/// ("Ask When Needed"), which still asks about risky actions — the mode a session
/// that opted out of prompts wants is this one.
fn kimi_perm_args(skip: bool) -> Vec<String> {
    if skip {
        vec!["--auto".into()]
    } else {
        vec![]
    }
}

pub const KIMI: ProviderSpec = ProviderSpec {
    id: ProviderId::Kimi,
    label: "Kimi Code",
    id_source: IdSource::KimiIndex,
    bracketed_paste: true,
    // kimi, like codex and opencode, mints its own session id: `--session` on start
    // RESUMES rather than names, so a fresh session starts clean and the id is read
    // out of kimi's own session store once it writes one.
    start_args: |_, opts| {
        let mut a = kimi_perm_args(opts.skip_permissions);
        a.extend(model_args(&opts.model));
        a.extend(kimi_preset_args_start(opts.preset.as_ref()));
        a
    },
    // `-S <id>` is kimi's resume. The preset does NOT ride on this one: kimi's help
    // says `--agent` cannot combine with `--session`/`--continue`, and the session's
    // mode/model still can, so only the preset is dropped.
    resume_args: |cli_session_id, opts| {
        let mut a = vec!["--session".to_string(), cli_session_id.to_string()];
        a.extend(kimi_perm_args(opts.skip_permissions));
        a.extend(model_args(&opts.model));
        a
    },
    spawn_env: no_env,
};

/// kimi's `--agent <name>`, naming an agent defined in the user's own config — the
/// select-not-append mechanism, like opencode's same flag. Only used on START: see
/// the resume note on [`KIMI`].
fn kimi_preset_args_start(preset: Option<&Preset>) -> Vec<String> {
    match preset.map(|p| p.name.as_str()) {
        Some(name) if !name.is_empty() => vec!["--agent".to_string(), name.to_string()],
        _ => vec![],
    }
}

/// agy's `--dangerously-skip-permissions`, which auto-approves every tool request.
/// (`--mode auto` is a different thing: the agent's own execution mode, not a
/// prompt bypass.)
fn antigravity_perm_args(skip: bool) -> Vec<String> {
    if skip {
        vec!["--dangerously-skip-permissions".into()]
    } else {
        vec![]
    }
}

/// agy's `--agent <name>`, naming an agent from the user's own config (`agy agents`
/// lists them) — select-not-append, like opencode's and kimi's flag. START only: agy
/// documents no combination of `--agent` with `--conversation`, so a resume does not
/// send it rather than risk an argv the CLI refuses.
fn antigravity_preset_args_start(preset: Option<&Preset>) -> Vec<String> {
    match preset.map(|p| p.name.as_str()) {
        Some(name) if !name.is_empty() => vec!["--agent".to_string(), name.to_string()],
        _ => vec![],
    }
}

pub const ANTIGRAVITY: ProviderSpec = ProviderSpec {
    id: ProviderId::Antigravity,
    label: "Antigravity",
    id_source: IdSource::AntigravityStore,
    bracketed_paste: true,
    // agy has no flag to pin a conversation id (`--conversation` RESUMES one), so a
    // fresh session starts clean and the id has to be read out of agy's own store.
    start_args: |_, opts| {
        let mut a = antigravity_perm_args(opts.skip_permissions);
        a.extend(model_args(&opts.model));
        a.extend(antigravity_preset_args_start(opts.preset.as_ref()));
        a
    },
    resume_args: |cli_session_id, opts| {
        let mut a = vec!["--conversation".to_string(), cli_session_id.to_string()];
        a.extend(antigravity_perm_args(opts.skip_permissions));
        a.extend(model_args(&opts.model));
        a
    },
    spawn_env: no_env,
};

fn cursor_args(opts: &SpawnOptions) -> Vec<String> {
    // Always trust: a fresh worktree otherwise stops at the Workspace Trust dialog and eats the prompt.
    let mut args: Vec<String> = vec!["--trust".into()];
    if opts.skip_permissions {
        args.extend(["--force", "--sandbox", "disabled"].map(String::from));
    }
    args.extend(model_args(&opts.model));
    args
}

pub const CURSOR: ProviderSpec = ProviderSpec {
    id: ProviderId::Cursor,
    label: "Cursor",
    id_source: IdSource::CursorStore,
    bracketed_paste: true,
    start_args: |_, opts| cursor_args(opts),
    resume_args: |id, opts| {
        let mut args = vec!["--resume".into(), id.to_string()];
        args.extend(cursor_args(opts));
        args
    },
    spawn_env: no_env,
};

pub struct Providers;

impl Providers {
    pub fn spec(id: ProviderId) -> &'static ProviderSpec {
        match id {
            ProviderId::Claude => &CLAUDE,
            ProviderId::Codex => &CODEX,
            ProviderId::Opencode => &OPENCODE,
            ProviderId::Kimi => &KIMI,
            ProviderId::Antigravity => &ANTIGRAVITY,
            ProviderId::Cursor => &CURSOR,
        }
    }
}

/// The env var that says where a provider's CLI lives, for the ones that have one.
fn bin_override_key(provider: &str) -> Option<&'static str> {
    match provider {
        "claude" => Some("JUANCODE_CLAUDE_BIN"),
        "codex" => Some("JUANCODE_CODEX_BIN"),
        "opencode" => Some("JUANCODE_OPENCODE_BIN"),
        "kimi" => Some("JUANCODE_KIMI_BIN"),
        "antigravity" => Some("JUANCODE_ANTIGRAVITY_BIN"),
        "cursor" => Some("JUANCODE_CURSOR_BIN"),
        _ => None,
    }
}

/// The command a provider's CLI is run as. Every provider's is its own id except
/// antigravity, whose binary is `agy`.
pub fn bin_command(provider: &str) -> &str {
    match provider {
        "antigravity" => "agy",
        "cursor" => "cursor-agent",
        other => other,
    }
}

/// What `JUANCODE_<PROVIDER>_BIN` says, if it says anything.
pub fn bin_override(provider: &str) -> Option<String> {
    bin_override_key(provider)
        .and_then(|key| std::env::var(key).ok())
        .filter(|value| !value.is_empty())
}

/// Where a provider's CLI is, override included. **The one answer to that question.**
///
/// Both callers go through here rather than through `resolve_bin` with an override
/// they each remember to pass: one of them used to forget, and a forgotten override
/// means the conformance suite's fake agent is quietly ignored in favour of the real
/// `claude`. Folding the override into the lookup makes forgetting it unwritable.
pub fn resolve_provider_bin(provider: &str) -> Option<String> {
    resolve_bin(bin_command(provider), bin_override(provider).as_deref())
}

/// Resolve a command to the SAME absolute path the user's interactive terminal would.
///
/// A GUI/daemon process often has a different (or stripped) PATH than the login
/// shell, so we ask the login shell to resolve the command. Faithful environment is
/// the whole point — we never inject a shadow HOME/PATH to get there.
///
/// Returns `None` when every probe came up empty, so a caller can refuse the spawn
/// instead of handing the user a dead pane.
///
/// Prefer [`resolve_provider_bin`] for a provider CLI; this is the lower level, for
/// a command that has no override of its own.
pub fn resolve_bin(cmd: &str, override_path: Option<&str>) -> Option<String> {
    // An explicit override short-circuits before the cache, so a test can point a
    // binary at a stub on any call. It is taken as given rather than verified: a
    // typo'd override that silently resolved to the real CLI instead would be a
    // far worse answer than a spawn that fails and says which path it tried.
    if let Some(path) = override_path.filter(|p| !p.is_empty()) {
        return Some(path.to_string());
    }
    // Already a path: there is nothing to search.
    if cmd.contains('/') {
        return Some(cmd.to_string());
    }
    if let Some(hit) = cache().hit(cmd) {
        return Some(hit);
    }
    // A recent probe already came up empty. Report the miss again rather than paying
    // the shell round-trips; the cooldown expires, so a CLI installed while the
    // daemon runs still resolves.
    if cache().in_miss_cooldown(cmd) {
        return None;
    }

    // Probes, cheapest first. Each one alone is enough on some setup:
    //  1. the inherited PATH, no subprocess. A terminal-launched daemon already has
    //     the user's full PATH, so this hits instantly.
    //  2. `$SHELL -lc`: login but not interactive, so /etc/zprofile (path_helper,
    //     /etc/paths.d, where Homebrew registers itself) and .zprofile/.zshenv
    //     apply. Milliseconds on a normal setup.
    //  3. the well-known install dirs, no subprocess. Covers a Homebrew or local
    //     install even when the shell probes are unavailable or slow.
    //  4. `$SHELL -lic`: interactive, the only shell that sees a PATH built in
    //     .zshrc. Last because it pays for the user's whole interactive rc, 6s+ with
    //     a plugin-heavy zsh, which is what used to wedge the Swift path (juancode-z0c6).
    let found = lookup_in_path(cmd)
        .or_else(|| lookup_via_shell(cmd, false, Duration::from_secs(5)))
        .or_else(|| lookup_in_well_known_dirs(cmd))
        .or_else(|| lookup_via_shell(cmd, true, Duration::from_secs(20)));
    match found {
        Some(hit) => {
            cache().remember(cmd, &hit);
            Some(hit)
        }
        None => {
            // Remember the miss only for the cooldown: a probe comes up empty for
            // reasons that have nothing to do with the binary, and caching that for
            // good would wedge every later call until restart.
            cache().note_miss(cmd);
            None
        }
    }
}

/// Where a Mac keeps user-installed CLIs, in the order a login shell puts them on
/// PATH. Kept in step with `wellKnownBinDirs` in Providers.swift.
fn well_known_bin_dirs() -> Vec<String> {
    let home = std::env::var("HOME").unwrap_or_default();
    vec![
        "/opt/homebrew/bin".into(),
        "/opt/homebrew/sbin".into(),
        "/usr/local/bin".into(),
        format!("{home}/.local/bin"),
        format!("{home}/.bun/bin"),
        format!("{home}/.cargo/bin"),
        format!("{home}/go/bin"),
        format!("{home}/.volta/bin"),
        format!("{home}/.npm-global/bin"),
        format!("{home}/.opencode/bin"),
        format!("{home}/.kimi-code/bin"),
        "/opt/local/bin".into(),
    ]
}

#[cfg(unix)]
fn is_executable(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(path)
        .map(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
        .unwrap_or(false)
}

#[cfg(not(unix))]
fn is_executable(path: &Path) -> bool {
    path.is_file()
}

fn lookup_in_dirs(cmd: &str, dirs: impl IntoIterator<Item = String>) -> Option<String> {
    dirs.into_iter()
        .map(|dir| format!("{dir}/{cmd}"))
        .find(|full| is_executable(Path::new(full)))
}

fn lookup_in_path(cmd: &str) -> Option<String> {
    let path = std::env::var("PATH").ok()?;
    lookup_in_dirs(
        cmd,
        path.split(':')
            .filter(|d| !d.is_empty())
            .map(|d| d.to_string())
            .collect::<Vec<_>>(),
    )
}

fn lookup_in_well_known_dirs(cmd: &str) -> Option<String> {
    lookup_in_dirs(cmd, well_known_bin_dirs())
}

/// Ask the user's shell where `cmd` is, bounded by `timeout`. `interactive` adds
/// `-i`, which is what makes a PATH built in `.zshrc` visible, and what makes the
/// probe cost the user's whole interactive rc, so callers try the plain form first.
fn lookup_via_shell(cmd: &str, interactive: bool, timeout: Duration) -> Option<String> {
    let shell = std::env::var("SHELL").unwrap_or_else(|_| "/bin/zsh".into());
    let flag = if interactive { "-lic" } else { "-lc" };
    let mut child = Command::new(&shell)
        .args([flag, &format!("command -v {cmd} 2>/dev/null")])
        // A non-tty stdin, so an interactive shell does not start its line editor
        // and reach for the terminal.
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    let deadline = Instant::now() + timeout;
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) if Instant::now() < deadline => std::thread::sleep(POLL_EVERY),
            // Out of time, or the wait itself failed: this probe is over, and the
            // ladder has cheaper rungs left.
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    }
    let out = child.wait_with_output().ok()?;
    String::from_utf8_lossy(&out.stdout)
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .next_back()
        .filter(|l| l.starts_with('/'))
        .map(str::to_string)
}

const POLL_EVERY: Duration = Duration::from_millis(25);
/// How long a failed lookup is remembered. Long enough to stop a fan-out of spawns
/// each paying the shell probes, short enough that installing the CLI while the
/// daemon runs is noticed.
const MISS_TTL: Duration = Duration::from_secs(60);

/// Process-lifetime memo of the no-override resolutions (juancode-8fp).
///
/// Hits are kept for good, since PATH and the login shell do not change under us, and
/// misses only for [`MISS_TTL`]. The Swift original needs a guard against a
/// backwards clock jump pinning the cooldown on forever; `Instant` is monotonic, so
/// here that bug cannot be written.
#[derive(Default)]
struct BinCache {
    inner: Mutex<CacheState>,
}

#[derive(Default)]
struct CacheState {
    hits: HashMap<String, String>,
    misses: HashMap<String, Instant>,
}

impl BinCache {
    fn state(&self) -> std::sync::MutexGuard<'_, CacheState> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn hit(&self, cmd: &str) -> Option<String> {
        self.state().hits.get(cmd).cloned()
    }

    fn remember(&self, cmd: &str, path: &str) {
        let mut state = self.state();
        state.hits.insert(cmd.to_string(), path.to_string());
        state.misses.remove(cmd);
    }

    fn note_miss(&self, cmd: &str) {
        self.state().misses.insert(cmd.to_string(), Instant::now());
    }

    fn in_miss_cooldown(&self, cmd: &str) -> bool {
        let mut state = self.state();
        match state.misses.get(cmd) {
            Some(at) if at.elapsed() < MISS_TTL => true,
            Some(_) => {
                state.misses.remove(cmd);
                false
            }
            None => false,
        }
    }
}

/// The editor command string, from the one precedence every editor path shares:
/// `JUANCODE_EDITOR` (the documented knob) wins, then the unix `$VISUAL`/`$EDITOR`
/// convention, then nvim. Blank counts as unset, so an exported-but-empty `EDITOR`
/// does not shadow the default. Mirrors `editorCommandString` in Providers.swift.
///
/// The environment is a parameter rather than read here, because the precedence is
/// the only thing worth testing about this and `std::env::set_var` in a test would
/// be racing every other test in the binary.
pub fn editor_command_string(env: &dyn Fn(&str) -> Option<String>) -> String {
    for key in ["JUANCODE_EDITOR", "VISUAL", "EDITOR"] {
        if let Some(value) = env(key) {
            let value = value.trim();
            if !value.is_empty() {
                return value.to_string();
            }
        }
    }
    "nvim".to_string()
}

/// Resolve the editor command into an absolute binary plus its leading args.
///
/// Split naively on whitespace — enough for the single-binary case and for a flag
/// like `"code -w"` — and the binary goes through [`resolve_bin`], so a daemon
/// launched with a stripped PATH still finds an editor the user's terminal would.
/// `None` when nothing resolves: a caller refuses the spawn rather than handing back
/// a dead pane.
pub fn resolve_editor_command() -> Option<(String, Vec<String>)> {
    let raw = editor_command_string(&|key| std::env::var(key).ok());
    let mut parts = raw.split_whitespace().map(String::from);
    let cmd = parts.next().unwrap_or_else(|| "nvim".to_string());
    Some((resolve_bin(&cmd, None)?, parts.collect()))
}

/// The interactive shell an `openTerminal` spawns: `$SHELL`, or zsh, launched `-i`
/// so it sources the user's rc files. Mirrors `shellCommand()` in EphemeralPty.swift.
pub fn shell_command(env: &dyn Fn(&str) -> Option<String>) -> (String, Vec<String>) {
    let shell = env("SHELL").unwrap_or_default();
    let shell = shell.trim();
    let shell = if shell.is_empty() { "/bin/zsh" } else { shell };
    (shell.to_string(), vec!["-i".to_string()])
}

fn cache() -> &'static BinCache {
    static CACHE: OnceLock<BinCache> = OnceLock::new();
    CACHE.get_or_init(BinCache::default)
}

#[cfg(test)]
mod editor_and_shell {
    use super::*;

    fn env<'a>(pairs: &'a [(&'a str, &'a str)]) -> impl Fn(&str) -> Option<String> + 'a {
        move |key| {
            pairs
                .iter()
                .find(|(k, _)| *k == key)
                .map(|(_, v)| v.to_string())
        }
    }

    /// One precedence, shared by every editor path: the documented knob, then the unix
    /// convention, then nvim.
    #[test]
    fn the_editor_precedence_is_juancode_then_visual_then_editor() {
        assert_eq!(
            editor_command_string(&env(&[
                ("JUANCODE_EDITOR", "hx"),
                ("VISUAL", "vim"),
                ("EDITOR", "vi")
            ])),
            "hx"
        );
        assert_eq!(
            editor_command_string(&env(&[("VISUAL", "vim"), ("EDITOR", "vi")])),
            "vim"
        );
        assert_eq!(editor_command_string(&env(&[("EDITOR", "vi")])), "vi");
        assert_eq!(editor_command_string(&env(&[])), "nvim");
    }

    /// An exported-but-empty `EDITOR` is the common shape of "unset", and it must not
    /// shadow the default with a spawn of nothing.
    #[test]
    fn a_blank_setting_counts_as_unset() {
        assert_eq!(
            editor_command_string(&env(&[("JUANCODE_EDITOR", "   "), ("VISUAL", "vim")])),
            "vim"
        );
        assert_eq!(editor_command_string(&env(&[("EDITOR", "")])), "nvim");
    }

    /// `-i` is the whole point: the shell an `openTerminal` gives the user has to be
    /// the one their rc files configure, not a bare non-interactive one.
    #[test]
    fn the_shell_is_the_users_own_launched_interactive() {
        assert_eq!(
            shell_command(&env(&[("SHELL", "/bin/bash")])),
            ("/bin/bash".to_string(), vec!["-i".to_string()])
        );
        assert_eq!(
            shell_command(&env(&[])),
            ("/bin/zsh".to_string(), vec!["-i".to_string()])
        );
        assert_eq!(
            shell_command(&env(&[("SHELL", "  ")])),
            ("/bin/zsh".to_string(), vec!["-i".to_string()])
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::preset::Preset;

    #[test]
    fn claude_pins_the_session_id_and_keeps_bypass_opt_in() {
        let opts = SpawnOptions::default();
        assert_eq!(
            (CLAUDE.start_args)("abc", &opts),
            vec!["--session-id".to_string(), "abc".to_string()]
        );
        let bypass = SpawnOptions {
            skip_permissions: true,
            ..Default::default()
        };
        assert_eq!(
            (CLAUDE.start_args)("abc", &bypass),
            vec![
                "--session-id".to_string(),
                "abc".to_string(),
                "--dangerously-skip-permissions".to_string()
            ]
        );
    }

    #[test]
    fn claude_resume_forwards_a_pinned_model() {
        let opts = SpawnOptions {
            model: Some("opus".into()),
            ..Default::default()
        };
        assert_eq!(
            (CLAUDE.resume_args)("sid", &opts),
            vec![
                "--resume".to_string(),
                "sid".to_string(),
                "--model".to_string(),
                "opus".to_string()
            ]
        );
    }

    #[test]
    fn one_preset_name_becomes_three_different_flag_shapes() {
        // The body is claude's alone; the other three get the name, because they are
        // each selecting a definition the user already wrote.
        let opts = SpawnOptions {
            preset: Some(Preset {
                name: "review".into(),
                body: Some("BODY".into()),
            }),
            ..Default::default()
        };
        assert_eq!(
            (CLAUDE.start_args)("abc", &opts),
            vec![
                "--session-id".to_string(),
                "abc".to_string(),
                "--append-system-prompt".to_string(),
                "BODY".to_string()
            ]
        );
        assert_eq!(
            (CODEX.start_args)("abc", &opts),
            vec!["--profile".to_string(), "review".to_string()]
        );
        assert_eq!(
            (OPENCODE.start_args)("abc", &opts),
            vec!["--agent".to_string(), "review".to_string()]
        );
        assert_eq!(
            (KIMI.start_args)("abc", &opts),
            vec!["--agent".to_string(), "review".to_string()]
        );
    }

    #[test]
    fn a_preset_rides_on_resume_too_where_the_cli_allows_it() {
        // These mechanisms are per-invocation flags, so a resume without them is
        // a session that quietly lost its instruction set halfway through. The
        // exception is kimi, whose `--agent` cannot combine with `--session` — so
        // for that one the resume drops the preset rather than an invalid argv.
        let opts = SpawnOptions {
            preset: Some(Preset {
                name: "review".into(),
                body: Some("BODY".into()),
            }),
            ..Default::default()
        };
        assert_eq!(
            (CLAUDE.resume_args)("sid", &opts),
            vec![
                "--resume".to_string(),
                "sid".to_string(),
                "--append-system-prompt".to_string(),
                "BODY".to_string()
            ]
        );
        assert_eq!(
            (CODEX.resume_args)("sid", &opts),
            vec![
                "resume".to_string(),
                "--profile".to_string(),
                "review".to_string(),
                "sid".to_string()
            ]
        );
        assert_eq!(
            (OPENCODE.resume_args)("sid", &opts),
            vec![
                "--session".to_string(),
                "sid".to_string(),
                "--agent".to_string(),
                "review".to_string()
            ]
        );
        assert_eq!(
            (KIMI.resume_args)("sid", &opts),
            vec!["--session".to_string(), "sid".to_string()]
        );
    }

    #[test]
    fn no_preset_means_no_flag_on_any_of_the_four() {
        let plain = SpawnOptions::default();
        for args in [
            (CLAUDE.start_args)("abc", &plain),
            (CODEX.start_args)("abc", &plain),
            (OPENCODE.start_args)("abc", &plain),
            (KIMI.start_args)("abc", &plain),
            (ANTIGRAVITY.start_args)("abc", &plain),
            (CLAUDE.resume_args)("sid", &plain),
            (CODEX.resume_args)("sid", &plain),
            (OPENCODE.resume_args)("sid", &plain),
            (KIMI.resume_args)("sid", &plain),
            (ANTIGRAVITY.resume_args)("sid", &plain),
        ] {
            for flag in ["--append-system-prompt", "--profile", "--agent"] {
                assert!(!args.iter().any(|a| a == flag), "{args:?} carries {flag}");
            }
        }
    }

    #[test]
    fn opencode_and_kimi_auto_approve_through_their_own_flags() {
        // Every CLI here has a real flag for the mode; the env indirection opencode
        // once needed is gone (`--auto` exists since juancode-qbu's predecessor).
        let bypass = SpawnOptions {
            skip_permissions: true,
            ..Default::default()
        };
        assert_eq!(
            (OPENCODE.start_args)("abc", &bypass),
            vec!["--auto".to_string()]
        );
        assert_eq!(
            (KIMI.start_args)("abc", &bypass),
            vec!["--auto".to_string()]
        );
        // On resume too: opencode keeps `--agent` there, kimi keeps only mode+model.
        assert_eq!(
            (OPENCODE.resume_args)("sid", &bypass),
            vec![
                "--session".to_string(),
                "sid".to_string(),
                "--auto".to_string()
            ]
        );
        assert_eq!(
            (KIMI.resume_args)("sid", &bypass),
            vec![
                "--session".to_string(),
                "sid".to_string(),
                "--auto".to_string()
            ]
        );

        // And without the opt-in none of it is asked for, the other providers
        // included. kimi's Ask-When-Needed `-y` is deliberately NOT what we send:
        // a session that asked to skip prompts wants Never Ask.
        let plain = SpawnOptions::default();
        for args in [
            (OPENCODE.start_args)("abc", &plain),
            (KIMI.start_args)("abc", &plain),
            (OPENCODE.resume_args)("sid", &plain),
            (KIMI.resume_args)("sid", &plain),
        ] {
            for flag in ["--auto", "--yolo", "-y"] {
                assert!(!args.iter().any(|a| a == flag), "{args:?} carries {flag}");
            }
        }
    }

    #[test]
    fn antigravity_resumes_by_conversation_and_bypasses_through_its_own_flag() {
        let plain = SpawnOptions::default();
        assert!((ANTIGRAVITY.start_args)("abc", &plain).is_empty());
        assert_eq!(
            (ANTIGRAVITY.resume_args)("cid", &plain),
            vec!["--conversation".to_string(), "cid".to_string()]
        );

        let opts = SpawnOptions {
            skip_permissions: true,
            model: Some("m".into()),
            preset: Some(Preset {
                name: "review".into(),
                body: None,
            }),
        };
        // The preset selects an agent on START only; agy documents no `--agent` with
        // `--conversation`, so the resume drops it rather than send an argv it may refuse.
        assert_eq!(
            (ANTIGRAVITY.start_args)("abc", &opts),
            vec![
                "--dangerously-skip-permissions".to_string(),
                "--model".to_string(),
                "m".to_string(),
                "--agent".to_string(),
                "review".to_string()
            ]
        );
        assert_eq!(
            (ANTIGRAVITY.resume_args)("cid", &opts),
            vec![
                "--conversation".to_string(),
                "cid".to_string(),
                "--dangerously-skip-permissions".to_string(),
                "--model".to_string(),
                "m".to_string()
            ]
        );
    }

    #[test]
    fn antigravity_runs_the_agy_binary_but_overrides_by_its_own_name() {
        assert_eq!(bin_command("antigravity"), "agy");
        assert_eq!(bin_command("claude"), "claude");
        assert_eq!(
            ProviderId::parse("antigravity"),
            Some(ProviderId::Antigravity)
        );
        assert_eq!(ProviderId::Antigravity.as_str(), "antigravity");
    }

    #[test]
    fn cursor_launch_contract() {
        let spec = Providers::spec(ProviderId::Cursor);
        assert_eq!(ProviderId::parse("cursor"), Some(ProviderId::Cursor));
        assert_eq!(ProviderId::Cursor.as_str(), "cursor");
        assert_eq!(bin_command("cursor"), "cursor-agent");
        assert_eq!(bin_override_key("cursor"), Some("JUANCODE_CURSOR_BIN"));
        assert!(!spec.pins_session_id());
        assert_eq!(
            (spec.start_args)("not-a-cursor-id", &SpawnOptions::default()),
            ["--trust"]
        );
        let opts = SpawnOptions {
            skip_permissions: true,
            model: Some("chosen-model".into()),
            ..Default::default()
        };
        assert_eq!(
            (spec.start_args)("ours", &opts),
            [
                "--trust",
                "--force",
                "--sandbox",
                "disabled",
                "--model",
                "chosen-model"
            ]
        );
        assert_eq!(
            (spec.resume_args)("chat-id", &opts),
            [
                "--resume",
                "chat-id",
                "--trust",
                "--force",
                "--sandbox",
                "disabled",
                "--model",
                "chosen-model"
            ]
        );
    }

    #[test]
    fn codex_resume_puts_the_id_last() {
        let opts = SpawnOptions::default();
        assert_eq!(
            (CODEX.resume_args)("sid", &opts),
            vec!["resume".to_string(), "sid".to_string()]
        );
    }

    #[test]
    fn no_provider_overlays_the_environment_any_more() {
        // Every CLI here expresses skip-permissions through its own flag, so
        // `spawn_env` is the empty overlay for all of them and the child inherits
        // `environ` verbatim. opencode's OPENCODE_PERMISSION entry is gone: `--auto`
        // is the documented flag and the indirection was only ever a workaround.
        for provider in [&CLAUDE, &CODEX, &OPENCODE, &KIMI, &ANTIGRAVITY, &CURSOR] {
            let plain = SpawnOptions::default();
            let bypass = SpawnOptions {
                skip_permissions: true,
                ..Default::default()
            };
            assert!((provider.spawn_env)(&plain).is_empty());
            assert!((provider.spawn_env)(&bypass).is_empty());
        }
    }

    #[test]
    fn an_override_wins_outright_and_is_not_second_guessed() {
        assert_eq!(
            resolve_bin("claude", Some("/bin/echo")).as_deref(),
            Some("/bin/echo")
        );
        // Even one that does not exist: the spawn then fails naming the path that was
        // asked for, which is a better answer than silently running the real CLI.
        assert_eq!(
            resolve_bin("claude", Some("/nope/does-not-exist")).as_deref(),
            Some("/nope/does-not-exist")
        );
        // An empty override counts as unset, so an exported-but-blank var cannot
        // shadow a working resolution.
        assert_eq!(resolve_bin("sh", Some("")), resolve_bin("sh", None));
    }

    #[test]
    fn a_command_resolves_off_the_inherited_path_without_a_shell() {
        // `sh` is on PATH everywhere this builds, so the first rung answers and the
        // expensive shell probes are never reached.
        let found = resolve_bin("sh", None).expect("sh is somewhere");
        assert!(found.starts_with('/'), "{found} is not absolute");
        assert!(found.ends_with("/sh"), "{found} is not sh");
    }

    #[test]
    fn a_resolution_is_memoized_and_a_miss_is_only_remembered_for_a_while() {
        let cache = BinCache::default();
        assert!(cache.hit("claude").is_none());
        cache.remember("claude", "/opt/homebrew/bin/claude");
        assert_eq!(
            cache.hit("claude").as_deref(),
            Some("/opt/homebrew/bin/claude")
        );

        cache.note_miss("codex");
        assert!(cache.in_miss_cooldown("codex"));
        // A hit clears the miss, so a CLI installed mid-run stops being reported
        // absent the moment it is found.
        cache.remember("codex", "/usr/local/bin/codex");
        assert!(!cache.in_miss_cooldown("codex"));
    }

    #[test]
    fn the_provider_override_env_vars_are_the_swift_ones() {
        for (provider, key) in [
            ("claude", "JUANCODE_CLAUDE_BIN"),
            ("codex", "JUANCODE_CODEX_BIN"),
            ("opencode", "JUANCODE_OPENCODE_BIN"),
            ("kimi", "JUANCODE_KIMI_BIN"),
            ("antigravity", "JUANCODE_ANTIGRAVITY_BIN"),
        ] {
            assert_eq!(bin_override_key(provider), Some(key));
        }
        // Anything else has no override, so a bare command name never picks one up
        // from a provider's variable by accident.
        assert_eq!(bin_override_key("gh"), None);
    }

    #[test]
    fn only_claude_is_resumable_the_moment_it_starts() {
        assert!(CLAUDE.pins_session_id());
        assert!(!CODEX.pins_session_id());
        assert!(!OPENCODE.pins_session_id());
        assert!(!KIMI.pins_session_id());
        assert!(!ANTIGRAVITY.pins_session_id());
        assert_eq!(CODEX.id_source, IdSource::CodexRollout);
        assert_eq!(OPENCODE.id_source, IdSource::OpencodeDb);
        assert_eq!(KIMI.id_source, IdSource::KimiIndex);
    }
}
