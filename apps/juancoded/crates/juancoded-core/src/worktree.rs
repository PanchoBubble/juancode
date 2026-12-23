//! Isolating a session in a fresh git worktree.
//!
//! A port of the `createWorktree` half of `Git.swift`, and the reason the `create`
//! frame's `isolateWorktree` means anything at all. Juan runs several agents against
//! one checkout at a time; the worktree is the only thing that stops them writing
//! over each other, so a core that cannot make one has to SAY so rather than quietly
//! spawn in the shared tree (juancode-yiho).
//!
//! Layout matches the Swift core exactly, because both cores are pointed at the same
//! checkouts and a session started under one has to be recognisable to the other:
//! sibling `<repo>-worktrees/<name>` directory, branch `juancode/<name>`.
//!
//! A worktree outlives the session that made it, because the work in it usually
//! outlives the agent. So nothing on a timer removes one, and neither does an exit:
//! `remove` below is only ever reached from the session-DELETE path, which is the
//! Swift core's rule too (`DELETE /api/sessions/:id` reads `worktreePath` and calls
//! `removeWorktree`). `SessionMeta::worktree_path` is what the reaper reads
//! (juancode-oe30).

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use crate::pr::BranchWorktree;

pub mod pool;

/// An explicit checkout choice. `cwd` remains the original project on create.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(tag = "mode", rename_all = "camelCase", deny_unknown_fields)]
pub enum WorkspaceCheckout {
    Current {
        branch: Option<String>,
    },
    Existing {
        path: String,
        branch: Option<String>,
    },
    New {
        branch: Option<String>,
        base: Option<String>,
    },
}

impl WorkspaceCheckout {
    /// Inspect only: selecting an existing tree must never switch its branch.
    pub fn directory(&self, project: &str) -> Result<String, WorktreeError> {
        let (path, branch) = match self {
            Self::Current { branch } => (project, branch),
            Self::Existing { path, branch } => (path.as_str(), branch),
            Self::New { .. } => return Ok(project.to_owned()),
        };
        let common = |cwd: &str| -> Option<PathBuf> {
            let dir = git(cwd, &["rev-parse", "--git-common-dir"])?;
            std::fs::canonicalize(Path::new(cwd).join(dir.trim())).ok()
        };
        if !Path::new(path).is_absolute()
            || common(project).is_none()
            || common(project) != common(path)
        {
            return Err(WorktreeError(
                "Checkout does not belong to the selected project".into(),
            ));
        }
        if let Some(branch) = branch {
            if git(path, &["symbolic-ref", "--short", "HEAD"])
                .as_deref()
                .map(str::trim)
                != Some(branch.as_str())
            {
                return Err(WorktreeError(
                    "Checkout branch changed; inspect before starting".into(),
                ));
            }
        }
        Ok(path.to_owned())
    }
}

/// A worktree this core made, and the branch checked out in it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CreatedWorktree {
    /// Absolute path to the new worktree's root: the session's real cwd.
    pub path: String,
    /// The branch created for it, `juancode/<name>`.
    pub branch: String,
}

/// Why isolation could not be given, worded for a human: this text reaches the
/// dispatcher and, through it, whoever asked for the agent.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorktreeError(pub String);

impl std::fmt::Display for WorktreeError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for WorktreeError {}

/// Create `<repo>-worktrees/<name>` off `repo_cwd` on a new `juancode/<name>` branch.
///
/// Every failure is an `Err` and never a silent fall back to `repo_cwd`: a session
/// that was asked to be isolated and is not is indistinguishable, from the outside,
/// from one that is.
pub fn create(repo_cwd: &str, name: &str) -> Result<CreatedWorktree, WorktreeError> {
    create_timed(repo_cwd, name).map(|(created, _)| created)
}

/// Whether `name` is safe to spell a directory and a branch with.
///
/// The name arrives over the wire now (`create.worktreeName`), and it is pasted into
/// two things that read a path: `<repo>-worktrees/<name>` and `juancode/<name>`. A
/// name carrying a separator or a `..` would put the tree, and the agent, somewhere
/// the client never named — so an unsafe one is refused rather than sanitised into a
/// different tree than the one that was asked for.
fn safe_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 64
        && !name.starts_with(['-', '.'])
        && name
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
}

/// How long each step of [`create`] took, in milliseconds.
///
/// Session start is the one latency a person watches end to end, and the steps below
/// are wildly uneven — a no-op `git fetch` against a remote costs an order of
/// magnitude more than the checkout it exists to date-stamp. Measuring them
/// separately is what stops the next person optimising the cheap one.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct CreateStages {
    /// `rev-parse`: is this a work tree, and where is its root.
    pub repo_root_ms: f64,
    /// Resolving the base branch, including the `git fetch` that refreshes it.
    pub base_ref_ms: f64,
    /// `git worktree add` itself: the branch and the checkout.
    pub worktree_add_ms: f64,
    /// Symlinking the source checkout's `node_modules` into the new tree.
    pub link_modules_ms: f64,
    /// Whether a pooled tree was taken instead of a new one cut ([`pool`]).
    pub reused_slot: bool,
}

/// [`create`], with the cost of each step alongside the result.
pub fn create_timed(
    repo_cwd: &str,
    name: &str,
) -> Result<(CreatedWorktree, CreateStages), WorktreeError> {
    if !safe_name(name) {
        return Err(WorktreeError(format!(
            "\"{name}\" is not a usable worktree name: letters, digits, -, _ and . only."
        )));
    }
    let mut stages = CreateStages::default();
    let step = std::time::Instant::now();
    let root = repo_root(repo_cwd).ok_or_else(|| {
        WorktreeError("Not a git repository — can't isolate this session in a worktree.".into())
    })?;
    stages.repo_root_ms = step.elapsed().as_secs_f64() * 1000.0;
    let branch = format!("juancode/{name}");
    let worktrees_dir = siblings_dir(&root);
    // Best effort, exactly as the Swift core does it: `git worktree add` reports the
    // real problem better than a mkdir error would.
    let _ = std::fs::create_dir_all(&worktrees_dir);
    let dir = worktrees_dir.join(name);
    // `--no-track` so a branch cut from `origin/main` does not take main as its
    // upstream, which would aim a later `git push` at main.
    let mut args = vec![
        "worktree".to_string(),
        "add".to_string(),
        "--no-track".to_string(),
        "-b".to_string(),
        branch.clone(),
        dir.to_string_lossy().to_string(),
    ];
    let step = std::time::Instant::now();
    let base = base_ref(repo_cwd);
    stages.base_ref_ms = step.elapsed().as_secs_f64() * 1000.0;
    if let Some(base) = base {
        args.push(base);
    }
    let step = std::time::Instant::now();
    let out = Command::new("git")
        .args(&args)
        .current_dir(repo_cwd)
        .output()
        .map_err(|e| WorktreeError(format!("Failed to create worktree: {e}")))?;
    if !out.status.success() {
        let why = String::from_utf8_lossy(&out.stderr).trim().to_string();
        let why = if why.is_empty() {
            String::from_utf8_lossy(&out.stdout).trim().to_string()
        } else {
            why
        };
        return Err(WorktreeError(format!("Failed to create worktree: {why}")));
    }
    stages.worktree_add_ms = step.elapsed().as_secs_f64() * 1000.0;
    let path = dir.to_string_lossy().to_string();
    let step = std::time::Instant::now();
    link_node_modules(&root, &path);
    stages.link_modules_ms = step.elapsed().as_secs_f64() * 1000.0;
    Ok((CreatedWorktree { path, branch }, stages))
}

/// Create `<repo>-worktrees/<name>` with an **existing** branch checked out, for
/// working a branch somebody else pushed — a PR's head branch.
///
/// A port of `createWorktree(_:_:checkingOut:)`. Unlike [`create`], which starts a
/// fresh `juancode/<name>` branch, this has to cope with a branch that may not be
/// local yet and may already be checked out. In order: fetch it if it is unknown,
/// check it out normally, fall back to tracking `origin/<branch>`, and finally fall
/// back to a **detached** checkout at its head — git allows one worktree per branch,
/// so a branch already open elsewhere can only be read detached. `branch` in the
/// result is `None` in that last case, so the caller can tell the agent it has no
/// branch to commit onto rather than let it discover that mid-fix.
pub fn create_on_branch(
    repo_cwd: &str,
    name: &str,
    branch: &str,
) -> Result<BranchWorktree, WorktreeError> {
    let root = repo_root(repo_cwd).ok_or_else(|| {
        WorktreeError("Not a git repository — can't isolate this session in a worktree.".into())
    })?;
    let worktrees_dir = siblings_dir(&root);
    let _ = std::fs::create_dir_all(&worktrees_dir);
    // A previous tracking run may have left `<name>` behind — worktrees outlive the
    // session that made them — and `git worktree add` refuses an existing directory.
    let mut dir = worktrees_dir.join(name);
    let mut suffix = 2;
    while dir.exists() {
        dir = worktrees_dir.join(format!("{name}-{suffix}"));
        suffix += 1;
    }
    let dir = dir.to_string_lossy().to_string();

    let have_local = fetch_if_missing(repo_cwd, branch);

    if have_local && worktree_add(repo_cwd, &["worktree", "add", &dir, branch]) {
        link_node_modules(&root, &dir);
        return Ok(BranchWorktree {
            path: dir,
            branch: Some(branch.to_string()),
        });
    }
    let remote = format!("origin/{branch}");
    if !have_local
        && worktree_add(
            repo_cwd,
            &["worktree", "add", "--track", "-b", branch, &dir, &remote],
        )
    {
        link_node_modules(&root, &dir);
        return Ok(BranchWorktree {
            path: dir,
            branch: Some(branch.to_string()),
        });
    }
    // Already checked out elsewhere, or the branch resolves but cannot be attached:
    // detached at whichever ref does resolve.
    for r#ref in [branch, remote.as_str()] {
        if worktree_add(repo_cwd, &["worktree", "add", "--detach", &dir, r#ref]) {
            link_node_modules(&root, &dir);
            return Ok(BranchWorktree {
                path: dir,
                branch: None,
            });
        }
    }
    Err(WorktreeError(format!(
        "Couldn't create a worktree for branch {branch}."
    )))
}

/// Whether `branch` is local; when it is not, `git fetch origin <branch>` so a
/// checkout can track it.
///
/// A PR branch pushed by somebody else may not exist locally at all. Best-effort:
/// being offline must not stop the worktree being made, since the detached fallback
/// still has whatever remote-tracking ref is already here.
pub fn fetch_if_missing(repo_cwd: &str, branch: &str) -> bool {
    let local = format!("refs/heads/{branch}");
    let have_local = git(repo_cwd, &["rev-parse", "--verify", "--quiet", &local])
        .is_some_and(|out| !out.trim().is_empty());
    if !have_local {
        let _ = Command::new("git")
            .args(["fetch", "origin", branch])
            .current_dir(repo_cwd)
            .output();
    }
    have_local
}

fn worktree_add(repo_cwd: &str, args: &[&str]) -> bool {
    Command::new("git")
        .args(args)
        .current_dir(repo_cwd)
        .output()
        .map(|o| o.status.success())
        .unwrap_or(false)
}

/// Remove a worktree `create` made, and its directory. The branch is left alone, so
/// committed work survives being forgotten.
///
/// A port of `removeWorktree` in `Git.swift`, including both things that are not
/// obvious. It runs from the repo's MAIN worktree, because git refuses to remove the
/// worktree you are standing in, and it `--force`s past uncommitted changes, because
/// the only caller is a session being deleted and a refusal there would leave a tree
/// nothing else will ever come back for.
///
/// A path that is already gone is `Ok`: the two states a caller cares about are "the
/// tree is there" and "the tree is not", and a delete that fails because someone
/// removed the directory by hand would report a leak that does not exist. The
/// administrative entry git keeps for a missing worktree is pruned on the way past.
pub fn remove(worktree_path: &str) -> Result<(), WorktreeError> {
    let dir = Path::new(worktree_path);
    if !dir.exists() {
        // `git worktree list` still names it until something prunes it, and a stale
        // entry blocks a later `worktree add` at the same path. The prune has to run
        // somewhere that still exists, and the missing tree is not it, so this is the
        // one place that inverts the layout `create` chose rather than asking git.
        if let Some(root) = repo_of_worktree(worktree_path) {
            let _ = Command::new("git")
                .args(["worktree", "prune"])
                .current_dir(&root)
                .output();
        }
        return Ok(());
    }
    if trash(dir) {
        return Ok(());
    }
    // Falling back to the tree itself is what the Swift core does. `worktree remove`
    // run from inside the target refuses, which is an honest error rather than a
    // silent no-op, so the fallback cannot turn a leak into a reported success.
    let from = main_worktree(worktree_path).unwrap_or_else(|| worktree_path.to_string());
    let out = Command::new("git")
        .args(["worktree", "remove", "--force", worktree_path])
        .current_dir(&from)
        .output()
        .map_err(|e| WorktreeError(format!("Failed to remove worktree: {e}")))?;
    if !out.status.success() {
        let why = String::from_utf8_lossy(&out.stderr).trim().to_string();
        let why = if why.is_empty() {
            String::from_utf8_lossy(&out.stdout).trim().to_string()
        } else {
            why
        };
        return Err(WorktreeError(format!("Failed to remove worktree: {why}")));
    }
    Ok(())
}

/// Where removed trees wait for the trash thread, inside each `<repo>-worktrees`.
const TRASH_DIR: &str = ".juancode-trash";

/// Trash dirs waiting for the trash thread, and whether it is running.
static TRASH: Mutex<(Vec<PathBuf>, bool)> = Mutex::new((Vec::new(), false));

/// Remove a linked tree without walking it in the caller: rename it into the trash
/// dir beside it (same volume, so O(1)), drop its git admin entry, and leave its files
/// to the trash thread. `git worktree remove` deleted every file in the foreground,
/// p50 4 s and up to 35 s per session delete (juancode-zzwl.1).
///
/// `false` leaves the tree untouched for `git worktree remove` to handle: anything
/// not under a `-worktrees` dir, a main checkout (its `.git` is a directory), a
/// locked tree, or one whose admin entry does not point back at it.
fn trash(tree: &Path) -> bool {
    let (Some(parent), Some(name)) = (tree.parent(), tree.file_name()) else {
        return false;
    };
    if !parent
        .file_name()
        .is_some_and(|n| n.to_string_lossy().ends_with("-worktrees"))
    {
        return false;
    }
    let Some(admin) = admin_dir(tree) else {
        return false;
    };
    let points_back = std::fs::read_to_string(admin.join("gitdir"))
        .ok()
        .and_then(|p| std::fs::canonicalize(p.trim()).ok())
        .is_some_and(|p| std::fs::canonicalize(tree.join(".git")).is_ok_and(|q| q == p));
    let in_worktrees = admin
        .parent()
        .and_then(|p| p.file_name())
        .is_some_and(|n| n == "worktrees");
    if !points_back || !in_worktrees || admin.join("locked").exists() {
        return false;
    }
    let bin = parent.join(TRASH_DIR);
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let target = bin.join(format!("{}-{nanos}", name.to_string_lossy()));
    // Twice: the trash thread removes an emptied bin, and may do so between the two.
    let moved = (0..2).any(|_| {
        let _ = std::fs::create_dir_all(&bin);
        std::fs::rename(tree, &target).is_ok()
    });
    if !moved {
        return false;
    }
    // What `git worktree remove` deletes besides the tree. If this fails, git prunes
    // the entry itself once it sees the tree is gone.
    let _ = std::fs::remove_dir_all(&admin);
    empty_trash(bin);
    true
}

/// Delete everything in `bin` on the one trash thread, starting it if it is idle. One
/// thread, so a burst of deletes is a queue rather than a disk storm.
fn empty_trash(bin: PathBuf) {
    let mut queue = TRASH.lock().unwrap_or_else(|e| e.into_inner());
    if !queue.0.contains(&bin) {
        queue.0.push(bin);
    }
    if queue.1 {
        return;
    }
    queue.1 = true;
    drop(queue);
    let spawned = std::thread::Builder::new()
        .name("worktree-trash".into())
        .spawn(|| loop {
            let bin = {
                let mut queue = TRASH.lock().unwrap_or_else(|e| e.into_inner());
                let Some(bin) = queue.0.pop() else {
                    queue.1 = false;
                    return;
                };
                bin
            };
            for entry in std::fs::read_dir(&bin).into_iter().flatten().flatten() {
                // Not following symlinks: a tree's node_modules links into the repo.
                if std::fs::remove_dir_all(entry.path()).is_err() {
                    let _ = std::fs::remove_file(entry.path());
                }
            }
            let _ = std::fs::remove_dir(&bin);
        });
    if spawned.is_err() {
        TRASH.lock().unwrap_or_else(|e| e.into_inner()).1 = false;
    }
}

/// Finish deletes a daemon that died mid-delete left in `worktrees_dir`'s trash.
/// Called at boot for every `-worktrees` dir a session row points into.
pub fn sweep_trash(worktrees_dir: &Path) {
    let bin = worktrees_dir.join(TRASH_DIR);
    if bin.is_dir() {
        empty_trash(bin);
    }
}

/// The tree's git admin dir, read from its `.git` file so no git has to run.
fn admin_dir(tree: &Path) -> Option<PathBuf> {
    let pointer = std::fs::read_to_string(tree.join(".git")).ok()?;
    let dir = pointer.trim().strip_prefix("gitdir:")?.trim();
    let dir = PathBuf::from(dir);
    dir.is_dir().then_some(dir)
}

/// The repo a `<parent>/<repo>-worktrees/<name>` path belongs to: `<parent>/<repo>`.
/// The inverse of [`siblings_dir`], and only ever a fallback for a tree that is
/// already gone — while it exists, git itself is asked.
fn repo_of_worktree(worktree_path: &str) -> Option<String> {
    let dir = Path::new(worktree_path).parent()?;
    let name = dir.file_name()?.to_string_lossy().to_string();
    let repo = name.strip_suffix("-worktrees")?;
    let root = dir.parent()?.join(repo);
    root.is_dir().then(|| root.to_string_lossy().to_string())
}

/// The main worktree of the repo `cwd` belongs to: the first entry `git worktree
/// list --porcelain` prints, which is the one holding the real `.git` directory.
fn main_worktree(cwd: &str) -> Option<String> {
    let listing = git(cwd, &["worktree", "list", "--porcelain"])?;
    let first = listing
        .lines()
        .find_map(|line| line.strip_prefix("worktree "))?;
    let first = first.trim();
    if first.is_empty() {
        return None;
    }
    Some(first.to_string())
}

/// How long a create is willing to wait for the base-branch refresh before it
/// branches off the ref it already has.
///
/// A `git fetch` that has nothing to fetch still costs a full SSH handshake to the
/// forge — measured at 2.85-2.98s against github.com on this machine, which was 67% of
/// the entire cost of starting an isolated session and the single thing that made a
/// worktree session feel slower than an ordinary one. The budget is set so a fetch
/// that IS cheap (a local or on-LAN remote) is still waited for, and a handshake to
/// the internet is not.
///
/// It is an upper bound, not the budget itself: see [`budget_for`], which is allowed to
/// drop it to nothing on a machine where the premise behind it does not hold.
const FETCH_BUDGET: Duration = Duration::from_millis(250);

/// The cheapest `git` invocation this process has run, in microseconds, or `u64::MAX`
/// before it has run one.
///
/// Taken from the cheap git this module runs anyway — `rev-parse`, `worktree list` —
/// so the figure costs nothing to keep and a create never spawns a probe to get it.
/// The minimum rather than an average on purpose: what is wanted is the machine's
/// structural cost for starting a git at all, not how busy it happens to be.
static GIT_FLOOR_US: AtomicU64 = AtomicU64::new(u64::MAX);

fn note_git_cost(took: Duration) {
    let us = u64::try_from(took.as_micros()).unwrap_or(u64::MAX);
    GIT_FLOOR_US.fetch_min(us, Ordering::Relaxed);
}

/// What one `git` process costs here before it does any work, once anything has
/// measured it.
fn git_process_cost() -> Option<Duration> {
    match GIT_FLOOR_US.load(Ordering::Relaxed) {
        u64::MAX => None,
        us => Some(Duration::from_micros(us)),
    }
}

/// The budget to actually use, given what a git process costs on this machine.
///
/// [`FETCH_BUDGET`] is a wall-clock constant resting on a premise that is not true
/// everywhere: that a local fetch is cheap and a forge handshake is not. Measured on
/// this Mac on 2026-09-19, where an EndpointSecurity agent authorises every exec:
/// `git --version` 518-921ms, `git fetch` against a bare repo on the same disk
/// 1.90-2.21s, `git fetch` to github 2.85-2.98s. Local and remote are the same order
/// of magnitude there, and both are an order above the budget, so no constant can
/// separate them and waiting 250ms buys exactly nothing — it is 250ms of delay in
/// front of a person, every create.
///
/// So the budget is keyed off the measured cost instead of assumed: a fetch is at
/// minimum two git processes, the `fetch` and the `upload-pack`/`fetch-pack` it talks
/// to, so if two of them cannot finish inside the budget then no fetch can, and the
/// honest wait is none at all. The fetch is still started and still lands for the next
/// create, which is the fallback this whole refresh is built around. On a machine
/// without an exec authoriser — 5-10ms a process, and CI is one — nothing changes.
fn budget_for(cost: Option<Duration>) -> Duration {
    match cost {
        Some(cost) if cost * 2 > FETCH_BUDGET => Duration::ZERO,
        _ => FETCH_BUDGET,
    }
}

/// [`budget_for`] against what this process has measured, or a budget a test pinned.
fn fetch_budget() -> Duration {
    #[cfg(test)]
    if let Some(pinned) = pinned_budget() {
        return pinned;
    }
    budget_for(git_process_cost())
}

#[cfg(test)]
thread_local! {
    /// A budget pinned for one test, so a test about the SEQUENCING of the refresh is
    /// not also a measurement of how fast git runs where the test happens to run.
    ///
    /// Thread-local because `refresh_base` runs inline on its caller's thread and
    /// cargo gives each test its own, so a pin can never reach a test beside it.
    static PINNED_BUDGET: std::cell::Cell<Option<Duration>> =
        const { std::cell::Cell::new(None) };
}

#[cfg(test)]
fn pinned_budget() -> Option<Duration> {
    PINNED_BUDGET.with(|pinned| pinned.get())
}

#[cfg(test)]
fn pin_fetch_budget(budget: Duration) {
    PINNED_BUDGET.with(|pinned| pinned.set(Some(budget)));
}

/// How long a completed fetch counts as current for.
///
/// The case this exists for is a burst: "dispatch five agents" used to pay the
/// handshake five times over, serially, for five refreshes of the same branch.
const FETCH_TTL: Duration = Duration::from_secs(60);

/// The ref a fresh session worktree branches from: the repo's default branch as
/// `origin` has it. Mirrors `worktreeBaseRef` in the Swift core, including the
/// fallbacks: the local branch when there is no remote, and `None` (branch off HEAD,
/// the old behaviour) when the repo has no default branch at all.
///
/// The refresh that keeps a new agent off a stale base is NOT waited out. It is
/// started, given [`fetch_budget`], and then left to finish on its own while the
/// worktree is created off the ref we already have — so the cost a person waits
/// through is the checkout, and the fetch it used to hide behind lands in time for
/// the next session instead. Staleness is bounded by how recently a session was
/// started in this repo, which in practice is minutes at worst and is the same
/// window a `git pull` in the main checkout leaves open anyway.
fn base_ref(repo_cwd: &str) -> Option<String> {
    let base = default_base_branch(repo_cwd)?;
    let short = base.strip_prefix("origin/").unwrap_or(&base).to_string();
    let fetched = refresh_base(repo_cwd, &short);
    // A local-only `main` can become `origin/main` once the fetch has run.
    if fetched && !base.starts_with("origin/") {
        let remote = format!("origin/{short}");
        if git(repo_cwd, &["rev-parse", "--verify", "--quiet", &remote])
            .is_some_and(|out| !out.trim().is_empty())
        {
            return Some(remote);
        }
    }
    Some(base)
}

/// Bring `origin/<branch>` up to date, waiting at most [`fetch_budget`] for it.
///
/// `true` only when the fetch finished, successfully, inside the budget — the one
/// case where the caller may conclude something about refs it did not have before.
/// A fetch still running when the budget expires is deliberately left alone rather
/// than killed: it is the thing that makes the NEXT create current, and a reaper
/// thread waits on it so nothing is left for `launchd` to inherit.
fn refresh_base(repo_cwd: &str, branch: &str) -> bool {
    let key = format!("{repo_cwd}\u{0}{branch}");
    if fetch_clock().is_current(&key) {
        return false;
    }
    // A remote that hangs rather than answering — no route to the forge — would
    // otherwise leave one stuck `git fetch` per create, and a person starting a
    // batch of sessions offline would pile up a dozen of them.
    if !fetch_clock().begin(&key) {
        return false;
    }
    let Ok(mut child) = Command::new("git")
        .args(["fetch", "origin", branch])
        .current_dir(repo_cwd)
        // Inherited pipes would be a place for git's progress output to block on.
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
    else {
        fetch_clock().settle(&key, false);
        return false;
    };
    let started = Instant::now();
    // The last fetch here outlived the budget, so this one will too: waiting would
    // delay the create and learn nothing.
    let budget = if fetch_clock().is_slow(&key) {
        Duration::ZERO
    } else {
        fetch_budget()
    };
    let deadline = started + budget;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                fetch_clock().settle(&key, status.success());
                return status.success();
            }
            // Unwaitable: nothing to reap and nothing to conclude.
            Err(_) => {
                fetch_clock().settle(&key, false);
                return false;
            }
            Ok(None) => {}
        }
        if Instant::now() >= deadline {
            break;
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    // Bounded by git's own exit, and the only reason the thread exists: an
    // unwaited child stays a zombie for the life of the daemon.
    std::thread::spawn(move || {
        let ok = child.wait().map(|s| s.success()).unwrap_or(false);
        fetch_clock().note_speed(&key, started.elapsed());
        fetch_clock().settle(&key, ok);
    });
    false
}

/// When each `<repo>/<branch>` pair was last fetched, and which fetches are still in
/// the air, so a burst of creates in one repo pays for one refresh rather than one
/// each.
#[derive(Default)]
struct FetchClock {
    state: Mutex<FetchState>,
}

#[derive(Default)]
struct FetchState {
    last: HashMap<String, Instant>,
    in_flight: HashSet<String>,
    /// Remotes whose last fetch took longer than [`FETCH_BUDGET`].
    slow: HashSet<String>,
}

impl FetchClock {
    fn is_current(&self, key: &str) -> bool {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state
            .last
            .get(key)
            .is_some_and(|at| at.elapsed() < FETCH_TTL)
    }

    /// Claim the right to fetch this key. `false` when one is already running.
    fn begin(&self, key: &str) -> bool {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.in_flight.insert(key.to_string())
    }

    fn is_slow(&self, key: &str) -> bool {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.slow.contains(key)
    }

    fn note_speed(&self, key: &str, took: Duration) {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if took > FETCH_BUDGET {
            state.slow.insert(key.to_string());
        } else {
            state.slow.remove(key);
        }
    }

    fn settle(&self, key: &str, ok: bool) {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.in_flight.remove(key);
        if ok {
            state.last.insert(key.to_string(), Instant::now());
        }
    }
}

fn fetch_clock() -> &'static FetchClock {
    static CLOCK: OnceLock<FetchClock> = OnceLock::new();
    CLOCK.get_or_init(FetchClock::default)
}

/// The repo's default branch: `origin/HEAD` when the remote has published one, else
/// the first of main/master/develop that exists as a remote or local ref. Same order
/// as `defaultBaseBranch` in the Swift core, so both cores pick the same base.
pub fn default_base_branch(cwd: &str) -> Option<String> {
    if let Some(head) = git(cwd, &["rev-parse", "--abbrev-ref", "origin/HEAD"]) {
        let head = head.trim();
        if !head.is_empty() && head != "origin/HEAD" {
            return Some(head.to_string());
        }
    }
    for name in ["main", "master", "develop"] {
        for r#ref in [format!("origin/{name}"), name.to_string()] {
            if git(cwd, &["rev-parse", "--verify", "--quiet", &r#ref])
                .is_some_and(|out| !out.trim().is_empty())
            {
                return Some(r#ref);
            }
        }
    }
    None
}

/// The top level of the work tree `cwd` sits in, or `None` when it is not one (or
/// git is absent).
fn repo_root(cwd: &str) -> Option<String> {
    // Fails outside a work tree, so it answers both questions in one exec.
    let root = git(cwd, &["rev-parse", "--show-toplevel"])?;
    let root = root.trim();
    if root.is_empty() {
        return None;
    }
    Some(root.to_string())
}

/// `<parent>/<repo>-worktrees`, the sibling directory every juancode worktree lives in.
fn siblings_dir(root: &str) -> PathBuf {
    let root = Path::new(root);
    let base = root
        .file_name()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "repo".to_string());
    let parent = root.parent().unwrap_or(Path::new("/"));
    parent.join(format!("{base}-worktrees"))
}

fn git(cwd: &str, args: &[&str]) -> Option<String> {
    let started = Instant::now();
    let out = Command::new("git").args(args).current_dir(cwd).output();
    note_git_cost(started.elapsed());
    let out = out.ok()?;
    if !out.status.success() {
        return None;
    }
    String::from_utf8(out.stdout).ok()
}

/// Every linked worktree of the repo `cwd` belongs to, main one first.
///
/// Parses `git worktree list --porcelain`: blank-line-separated blocks of `key value`
/// lines, which is the format git documents as stable. `[]` for a cwd that is not a
/// repo, because a caller drawing a worktree rail has nothing to say about one.
pub fn list(cwd: &str) -> Vec<crate::git::Worktree> {
    let Some(out) = git(cwd, &["worktree", "list", "--porcelain"]) else {
        return Vec::new();
    };
    let mut trees: Vec<crate::git::Worktree> = Vec::new();
    let mut path = String::new();
    let mut branch: Option<String> = None;
    let mut head: Option<String> = None;
    let mut locked_reason: Option<String> = None;
    let flush = |path: &mut String,
                 branch: &mut Option<String>,
                 head: &mut Option<String>,
                 locked: &mut Option<String>,
                 trees: &mut Vec<crate::git::Worktree>| {
        if !path.is_empty() {
            trees.push(crate::git::Worktree {
                path: std::mem::take(path),
                branch: branch.take(),
                head: head.take(),
                main: trees.is_empty(),
                locked_reason: locked.take(),
            });
        }
        *path = String::new();
        *branch = None;
        *head = None;
        *locked = None;
    };
    for line in out.lines() {
        if line.trim().is_empty() {
            flush(
                &mut path,
                &mut branch,
                &mut head,
                &mut locked_reason,
                &mut trees,
            );
        } else if let Some(v) = line.strip_prefix("worktree ") {
            path = v.trim().to_string();
        } else if let Some(v) = line.strip_prefix("HEAD ") {
            head = Some(v.trim().to_string());
        } else if let Some(v) = line.strip_prefix("branch ") {
            let b = v.trim();
            branch = Some(b.strip_prefix("refs/heads/").unwrap_or(b).to_string());
        } else if let Some(v) = line.strip_prefix("locked") {
            // `locked` alone means locked with no reason given; `locked <why>` carries
            // one, and the reason is the whole basis of `detect_agent_worktree`.
            locked_reason = Some(v.trim().to_string());
        }
    }
    flush(
        &mut path,
        &mut branch,
        &mut head,
        &mut locked_reason,
        &mut trees,
    );
    trees
}

/// Adopt an existing worktree directory, reporting the branch checked out in it.
///
/// Worktrees outlive the session that made them, so a replacement agent for the same
/// job can stand in the one its predecessor used rather than cut a second copy.
/// `None` when `path` is not a usable work tree, so the caller falls back to creating.
/// `branch` is `None` on a detached HEAD, matching [`create_on_branch`].
pub fn adopt(path: &str) -> Option<BranchWorktree> {
    if !Path::new(path).exists() {
        return None;
    }
    let inside = git(path, &["rev-parse", "--is-inside-work-tree"])?;
    if inside.trim() != "true" {
        return None;
    }
    let head = git(path, &["rev-parse", "--abbrev-ref", "HEAD"])
        .map(|h| h.trim().to_string())
        .filter(|h| !h.is_empty() && h != "HEAD");
    Some(BranchWorktree {
        path: path.to_string(),
        branch: head,
    })
}

/// The worktree the agent process `child_pid` cut for ITSELF from inside its pty.
///
/// Claude Code's own EnterWorktree makes a tree under `<repo>/.claude/worktrees/<name>`
/// and locks it with a reason naming its pid — "claude session <name> (pid 123 …)".
/// Matching on the pid is what keeps the mapping exact when several sessions share one
/// repo; matching on the name would tie two agents working the same ticket together.
/// The LAST match wins, because an agent that hopped worktrees leaves the earlier ones
/// locked too.
///
/// What this must NOT be used for is writing `SessionMeta::worktree_path`. That field
/// is what the session-delete reap removes, and a tree Claude manages is not ours to
/// remove: pointing the reaper at one would delete work the agent is still in.
pub fn detect_agent_worktree(cwd: &str, child_pid: i32) -> Option<String> {
    let trees = list(cwd);
    if trees.len() <= 1 {
        return None;
    }
    let needle = format!("pid {child_pid}");
    trees
        .into_iter()
        .skip(1)
        .filter(|t| {
            t.locked_reason
                .as_deref()
                .is_some_and(|r| pid_word_match(r, &needle))
        })
        .next_back()
        .map(|t| t.path)
}

/// `\bpid <n>\b` without a regex engine: the match has to be the whole number, or
/// pid 123 would claim the tree locked by pid 1234.
fn pid_word_match(reason: &str, needle: &str) -> bool {
    let bytes = reason.as_bytes();
    let mut from = 0;
    while let Some(at) = reason[from..].find(needle) {
        let start = from + at;
        let end = start + needle.len();
        let before_ok = start == 0 || !bytes[start - 1].is_ascii_alphanumeric();
        let after_ok = end == bytes.len() || !bytes[end].is_ascii_alphanumeric();
        if before_ok && after_ok {
            return true;
        }
        from = start + 1;
    }
    false
}

/// How deep to look for a package's `node_modules`. Two levels covers a pnpm
/// workspace's `apps/*` / `packages/*` without walking a whole checkout.
const MAX_SCAN_DEPTH: usize = 2;

/// Symlink the source checkout's `node_modules` directories into a fresh worktree,
/// returning the repo-relative paths that were linked.
///
/// A port of `WorktreeDeps.swift`. Without it an isolated session in a JS repo cannot
/// run the project's own checks until somebody installs, which for a dispatched agent
/// means it cannot finish. Never clobbers anything the checkout already has, and a
/// failure to link one path is not a failure to isolate.
pub fn link_node_modules(source_root: &str, worktree_path: &str) -> Vec<String> {
    let mut linked = Vec::new();
    let paths = node_modules_paths(source_root);
    if !paths.is_empty() {
        exclude_node_modules_links(worktree_path);
    }
    for rel in paths {
        let source = Path::new(source_root).join(&rel);
        let dest = Path::new(worktree_path).join(&rel);
        let Some(parent) = dest.parent() else {
            continue;
        };
        // The package does not exist on this branch: nothing to install into.
        if !parent.is_dir() {
            continue;
        }
        // `symlink_metadata`, not `metadata`: a leftover broken link is still taken.
        if dest.symlink_metadata().is_ok() {
            continue;
        }
        if std::os::unix::fs::symlink(&source, &dest).is_ok() {
            linked.push(rel);
        }
    }
    linked
}

/// A `.gitignore` `node_modules/` matches only directories, so the links above showed
/// as untracked. Every slot then read as dirty: the pool never reclaimed or parked
/// one and cut a new slot per session instead. The bare pattern, in the repo's
/// shared `info/exclude`, covers links and directories in every worktree.
fn exclude_node_modules_links(worktree_path: &str) {
    let Some(common) = git(
        worktree_path,
        &["rev-parse", "--path-format=absolute", "--git-common-dir"],
    ) else {
        return;
    };
    let exclude = Path::new(common.trim()).join("info").join("exclude");
    let current = std::fs::read_to_string(&exclude).unwrap_or_default();
    if current.lines().any(|l| l.trim() == "node_modules") {
        return;
    }
    let _ = std::fs::create_dir_all(exclude.parent().unwrap_or(Path::new(".")));
    let sep = if current.is_empty() || current.ends_with('\n') {
        ""
    } else {
        "\n"
    };
    let _ = std::fs::write(&exclude, format!("{current}{sep}node_modules\n"));
}

/// Repo-relative paths of the `node_modules` directories under `root`, to
/// `MAX_SCAN_DEPTH`. Skips dot-directories and never descends into one it found.
fn node_modules_paths(root: &str) -> Vec<String> {
    let mut found = Vec::new();
    let mut frontier = vec![(String::new(), 0usize)];
    while let Some((rel, depth)) = frontier.pop() {
        let modules = if rel.is_empty() {
            "node_modules".to_string()
        } else {
            format!("{rel}/node_modules")
        };
        if Path::new(root).join(&modules).is_dir() {
            found.push(modules);
        }
        if depth >= MAX_SCAN_DEPTH {
            continue;
        }
        let abs = if rel.is_empty() {
            PathBuf::from(root)
        } else {
            Path::new(root).join(&rel)
        };
        let Ok(entries) = std::fs::read_dir(&abs) else {
            continue;
        };
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().to_string();
            if name.starts_with('.') || name == "node_modules" {
                continue;
            }
            if !entry.path().is_dir() {
                continue;
            }
            let child = if rel.is_empty() {
                name
            } else {
                format!("{rel}/{name}")
            };
            frontier.push((child, depth + 1));
        }
    }
    found
}

#[cfg(test)]
mod tests {
    use super::*;

    pub(super) fn run(cwd: &Path, args: &[&str]) {
        let status = Command::new("git")
            // Hermetic fixtures: a global `commit.gpgsign` would sign these test
            // commits with a key this process does not have (juancode gate fix).
            .arg("-c")
            .arg("commit.gpgsign=false")
            .args(args)
            .current_dir(cwd)
            .env("GIT_AUTHOR_NAME", "test")
            .env("GIT_AUTHOR_EMAIL", "test@localhost")
            .env("GIT_COMMITTER_NAME", "test")
            .env("GIT_COMMITTER_EMAIL", "test@localhost")
            .status()
            .expect("git");
        assert!(status.success(), "git {args:?}");
    }

    /// A scratch directory of its own per test: `create` writes a SIBLING of the repo
    /// it is given, so two tests sharing one parent would collide on the worktrees dir.
    fn scratch(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("juancoded-wt-{tag}-{}", std::process::id()));
        std::fs::remove_dir_all(&dir).ok();
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// A repo at `<scratch>/repo` with one commit, so `worktree add` has a HEAD.
    pub(super) fn repo(tag: &str) -> (PathBuf, PathBuf) {
        let parent = scratch(tag);
        let root = parent.join("repo");
        std::fs::create_dir_all(&root).unwrap();
        run(&root, &["init", "--quiet", "--initial-branch=main"]);
        std::fs::write(root.join("committed.txt"), "base\n").unwrap();
        run(&root, &["add", "committed.txt"]);
        run(&root, &["commit", "--quiet", "-m", "base"]);
        (parent, root)
    }

    #[test]
    fn a_worktree_lands_beside_the_repo_on_its_own_branch() {
        let (parent, root) = repo("made");
        let made = create(root.to_str().unwrap(), "abc12345").expect("a worktree");
        assert_eq!(made.branch, "juancode/abc12345");
        // Suffix rather than equality: the path comes from `--show-toplevel`, which
        // resolves symlinks (on macOS `/var` is one), so the prefix is not the
        // literal string the test handed in.
        assert!(
            made.path.ends_with("/repo-worktrees/abc12345"),
            "{}",
            made.path
        );
        assert!(parent.join("repo-worktrees").join("abc12345").is_dir());
        assert!(Path::new(&made.path).join("committed.txt").is_file());
        // The point of the whole feature: a different tree from the one asked about.
        assert_ne!(made.path, root.to_string_lossy());
        std::fs::remove_dir_all(&parent).ok();
    }

    /// The name is a client's now (`create.worktreeName`), and it is spelled into a
    /// path and a branch. One that walks out of `<repo>-worktrees` is refused before
    /// git is asked anything, so the tree can never land where nobody named.
    #[test]
    fn a_name_that_is_really_a_path_is_refused_before_git_runs() {
        let (parent, root) = repo("badname");
        for name in ["../escape", "a/b", "", "-rf", ".git", "x\u{0}y"] {
            let err = create(root.to_str().unwrap(), name)
                .expect_err(&format!("{name:?} should not name a worktree"));
            assert!(
                err.0.contains("not a usable worktree name"),
                "{name:?}: {err}"
            );
        }
        // And nothing was created on the way to those refusals.
        assert!(!parent.join("repo-worktrees").exists());
        assert!(create(root.to_str().unwrap(), "a1b2c3-a").is_ok());
        std::fs::remove_dir_all(&parent).ok();
    }

    /// The PR case: an existing branch, checked out attached when it is free.
    #[test]
    fn a_pr_worktree_checks_out_the_branch_it_was_given() {
        let (parent, root) = repo("prbranch");
        run(&root, &["branch", "feature"]);
        let made = create_on_branch(root.to_str().unwrap(), "pr-7", "feature").expect("a worktree");
        assert_eq!(made.branch.as_deref(), Some("feature"));
        assert!(made.path.ends_with("/repo-worktrees/pr-7"), "{}", made.path);
        assert_eq!(
            git(&made.path, &["rev-parse", "--abbrev-ref", "HEAD"])
                .expect("rev-parse")
                .trim(),
            "feature"
        );
        std::fs::remove_dir_all(&parent).ok();
    }

    /// A branch already checked out elsewhere is the common case for the repo's OWN
    /// default branch, and git allows one worktree per branch. Detached at its head is
    /// still a usable tree, and `branch: None` is what tells the agent it has to make
    /// its own branch before it can push.
    #[test]
    fn a_branch_open_elsewhere_falls_back_to_a_detached_tree() {
        let (parent, root) = repo("prdetached");
        let made = create_on_branch(root.to_str().unwrap(), "pr-9", "main").expect("a worktree");
        assert_eq!(
            made.branch, None,
            "main is checked out in the repo itself, so this one cannot attach"
        );
        assert_eq!(
            git(&made.path, &["rev-parse", "HEAD"])
                .expect("rev-parse")
                .trim(),
            sha(&root, "main"),
            "detached, but at the branch's head rather than at nothing"
        );
        // A second run for the same PR does not fight the directory the first left.
        let again = create_on_branch(root.to_str().unwrap(), "pr-9", "main").expect("a worktree");
        assert!(
            again.path.ends_with("/repo-worktrees/pr-9-2"),
            "{}",
            again.path
        );
        std::fs::remove_dir_all(&parent).ok();
    }

    /// Reading a ref that is not HEAD, for the base-branch tests.
    fn sha(cwd: &Path, r#ref: &str) -> String {
        git(cwd.to_str().unwrap(), &["rev-parse", r#ref])
            .expect("rev-parse")
            .trim()
            .to_string()
    }

    /// The point of basing off the default branch: an agent dispatched while the main
    /// checkout sits on a feature branch must not inherit that branch's work.
    #[test]
    fn a_worktree_starts_at_the_default_branch_not_the_checked_out_head() {
        let (parent, root) = repo("basemain");
        let main = sha(&root, "main");
        run(&root, &["checkout", "-q", "-b", "feature/wip"]);
        std::fs::write(root.join("wip.txt"), "half done\n").unwrap();
        run(&root, &["add", "wip.txt"]);
        run(&root, &["commit", "--quiet", "-m", "wip"]);

        let made = create(root.to_str().unwrap(), "basemain").expect("a worktree");
        let at = sha(Path::new(&made.path), "HEAD");
        assert_eq!(at, main, "the worktree must start at main");
        assert!(!Path::new(&made.path).join("wip.txt").exists());
        std::fs::remove_dir_all(&parent).ok();
    }

    /// A repo with a bare remote beside it, the remote one commit ahead of the local
    /// `main`, for the base-branch tests. Returns the sha only `origin` has.
    fn repo_behind_its_remote(tag: &str) -> (PathBuf, PathBuf, String) {
        let (parent, root) = repo(tag);
        let remote = parent.join("remote.git");
        run(&parent, &["init", "--bare", "--quiet", "remote.git"]);
        run(
            &root,
            &["remote", "add", "origin", remote.to_str().unwrap()],
        );
        run(&root, &["push", "--quiet", "-u", "origin", "main"]);

        // Someone else lands on main; this checkout has not fetched it.
        let other = parent.join("other");
        run(
            &parent,
            &["clone", "--quiet", remote.to_str().unwrap(), "other"],
        );
        std::fs::write(other.join("theirs.txt"), "landed\n").unwrap();
        run(&other, &["add", "theirs.txt"]);
        run(&other, &["commit", "--quiet", "-m", "theirs"]);
        run(&other, &["push", "--quiet", "origin", "main"]);
        let landed = sha(&other, "HEAD");
        assert_ne!(landed, sha(&root, "main"), "local main must be behind");
        (parent, root, landed)
    }

    /// A fetch is two git processes at best, so a budget less than two of them is a
    /// wait that cannot ever end in a fetch — and on a machine where that is true, the
    /// honest budget is none. The numbers here are the two machines this has to be
    /// right on: an ordinary one, and one whose EDR charges ~0.7s for every exec.
    #[test]
    fn a_budget_no_fetch_could_finish_inside_is_not_waited_out() {
        assert_eq!(
            budget_for(None),
            FETCH_BUDGET,
            "nothing measured yet is not a reason to skip the wait"
        );
        assert_eq!(budget_for(Some(Duration::from_millis(8))), FETCH_BUDGET);
        assert_eq!(budget_for(Some(FETCH_BUDGET / 2)), FETCH_BUDGET);
        assert_eq!(
            budget_for(Some(FETCH_BUDGET / 2 + Duration::from_millis(1))),
            Duration::ZERO
        );
        assert_eq!(budget_for(Some(Duration::from_millis(740))), Duration::ZERO);
    }

    /// The cost is measured off the git this module runs anyway, so by the time a
    /// create reaches the refresh there is a figure to key the budget off.
    #[test]
    fn running_git_at_all_is_what_measures_what_git_costs() {
        let (parent, root) = repo("gitcost");
        assert!(default_base_branch(root.to_str().unwrap()).is_some());
        let cost = git_process_cost().expect("a git has run, so one has been timed");
        assert!(
            cost > Duration::ZERO && cost < Duration::from_secs(30),
            "{cost:?} is not a plausible cost for one git process"
        );
        std::fs::remove_dir_all(&parent).ok();
    }

    /// With a remote, the base is what origin has NOW: fetched before branching, so a
    /// worktree is never cut from a local `main` that is days behind. The new branch
    /// must also have no upstream, or a later push would aim at main.
    ///
    /// The budget is pinned wide open, because what is asserted here is the SEQUENCING
    /// — fetch, then branch off what it brought — and not whether a fetch fits inside
    /// 250ms on the machine running the test. It does not on this one: a `git fetch`
    /// against a bare repo on the same disk was measured at 1.90-2.21s on 2026-09-19,
    /// which is what made this test fail for a reason that was never the code. The
    /// case where the budget is too small for a fetch has a test of its own below.
    #[test]
    fn the_base_is_fetched_from_origin_before_branching() {
        pin_fetch_budget(Duration::from_secs(60));
        let (parent, root, landed) = repo_behind_its_remote("fetched");
        let made = create(root.to_str().unwrap(), "fetched1").expect("a worktree");
        let wt = Path::new(&made.path);
        assert_eq!(
            sha(wt, "HEAD"),
            landed,
            "must start at a freshly fetched origin/main"
        );
        assert!(
            git(made.path.as_str(), &["rev-parse", "--abbrev-ref", "@{u}"]).is_none(),
            "the session branch must not track origin/main"
        );
        std::fs::remove_dir_all(&parent).ok();
    }

    /// Waiting on a remote that outlived the budget last time only delays the create.
    #[test]
    fn a_remote_known_to_be_slow_is_not_waited_for() {
        let (parent, root) = repo("slow-remote-known");
        let cwd = root.to_str().unwrap();
        run(&root, &["remote", "add", "origin", cwd]);
        pin_fetch_budget(Duration::from_secs(60));
        fetch_clock().note_speed(&format!("{cwd}\u{0}main"), FETCH_BUDGET * 2);
        assert!(!refresh_base(cwd, "main"), "it returned before the fetch");
        fetch_clock().note_speed(&format!("{cwd}\u{0}main"), Duration::ZERO);
        assert!(!fetch_clock().is_slow(&format!("{cwd}\u{0}main")));
        std::fs::remove_dir_all(&parent).ok();
    }

    /// The other half, and the one that is true on a machine where a fetch costs more
    /// than any budget a person would sit through: the create does not wait, it
    /// branches off the ref it already had — and the fetch it started still lands, so
    /// the NEXT create in that repo is current. That fallback is the entire reason the
    /// wait is allowed to be short, so it is worth a test of its own rather than being
    /// the thing a red clock-based test quietly asserts.
    #[test]
    fn a_fetch_too_dear_to_wait_for_still_lands_for_the_next_create() {
        pin_fetch_budget(Duration::ZERO);
        let (parent, root, landed) = repo_behind_its_remote("toodear");
        let stale = sha(&root, "main");

        let made = create(root.to_str().unwrap(), "toodear1").expect("a worktree");
        assert_eq!(
            sha(Path::new(&made.path), "HEAD"),
            stale,
            "nothing was waited for, so this one branches off what the checkout had"
        );

        // Started, not skipped: the ref moves on its own, without another create.
        // Waited on by CONTENT — a machine that charges 0.7s an exec would make any
        // fixed sleep here a measurement of the machine again.
        let deadline = Instant::now() + Duration::from_secs(60);
        while sha(&root, "origin/main") != landed && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(
            sha(&root, "origin/main"),
            landed,
            "the abandoned fetch is still the thing that makes the next create current"
        );

        let next = create(root.to_str().unwrap(), "toodear2").expect("a worktree");
        assert_eq!(
            sha(Path::new(&next.path), "HEAD"),
            landed,
            "and the next create branches off what it brought"
        );
        std::fs::remove_dir_all(&parent).ok();
    }

    /// The refresh is best effort, and a forge that is slow to answer must not be
    /// something a person waits through. The remote here takes five seconds to say
    /// anything at all, and the refresh must give up long before that.
    ///
    /// The clock is read around `refresh_base`, which is the code that owns it, and not
    /// around `create`. `create` runs two dozen git processes for reasons that have
    /// nothing to do with the remote, and on a machine that charges ~0.7s for each it
    /// took 13.2s here on 2026-09-19 with the fetch abandoned correctly — so a bound on
    /// `create`'s wall clock was measuring the machine, and it is the only thing that
    /// ever made this test red.
    #[test]
    fn a_slow_remote_does_not_hold_up_the_worktree() {
        pin_fetch_budget(FETCH_BUDGET);
        let (parent, root) = repo("slowfetch");
        let remote = parent.join("remote.git");
        run(&parent, &["init", "--bare", "--quiet", "remote.git"]);
        run(
            &root,
            &["remote", "add", "origin", remote.to_str().unwrap()],
        );
        run(&root, &["push", "--quiet", "-u", "origin", "main"]);
        let base = sha(&root, "origin/main");
        // `ext::` runs the command as the transport, so this is a remote that hangs
        // for five seconds and then fails — no network, and no dependence on how a
        // machine behaves when a host is unreachable.
        run(&root, &["remote", "set-url", "origin", "ext::sleep 5"]);

        let start = Instant::now();
        let fetched = refresh_base(root.to_str().unwrap(), "main");
        let waited = start.elapsed();
        assert!(
            !fetched,
            "a remote that has not answered has fetched nothing"
        );
        assert!(
            waited < Duration::from_secs(4),
            "the refresh waited {waited:?} on a remote that answers in 5s"
        );

        // And the create it fronts branches off the ref it already had. The fetch is
        // in flight from the call above, so this one does not start a second.
        let made = create(root.to_str().unwrap(), "slow1").expect("a worktree");
        assert_eq!(
            sha(Path::new(&made.path), "HEAD"),
            base,
            "must start at the origin/main we already had"
        );
        std::fs::remove_dir_all(&parent).ok();
    }

    #[test]
    fn a_directory_that_is_not_a_repo_is_refused_rather_than_run_in() {
        let dir = scratch("plain");
        let err =
            create(dir.to_str().unwrap(), "abc12345").expect_err("a plain directory is refusable");
        assert!(err.0.contains("Not a git repository"), "{}", err.0);
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn a_branch_that_already_exists_is_an_error_not_a_shared_tree() {
        let (parent, root) = repo("taken");
        run(&root, &["branch", "juancode/taken"]);
        let err =
            create(root.to_str().unwrap(), "taken").expect_err("the branch is already claimed");
        assert!(err.0.starts_with("Failed to create worktree"), "{}", err.0);
        std::fs::remove_dir_all(&parent).ok();
    }

    #[test]
    fn removing_a_worktree_takes_the_directory_and_leaves_the_branch() {
        let (parent, root) = repo("reaped");
        let made = create(root.to_str().unwrap(), "reaped01").expect("a worktree");
        assert!(Path::new(&made.path).is_dir());

        remove(&made.path).expect("the tree is removable");
        assert!(
            !Path::new(&made.path).exists(),
            "the directory is what a `pnpm loose` sweep finds: {}",
            made.path
        );
        // Committed work outlives the session, which is the whole reason the branch
        // is spared: reaping the tree must not be a way to lose a commit.
        assert!(
            git(
                root.to_str().unwrap(),
                &["rev-parse", "--verify", "--quiet", &made.branch]
            )
            .is_some_and(|out| !out.trim().is_empty()),
            "the branch must survive"
        );
        std::fs::remove_dir_all(&parent).ok();
    }

    /// juancode-zzwl.1: removal renames the tree into the trash and deletes it in the
    /// background. git must forget it at once (a later `worktree add` at the same path
    /// works), the trash must empty itself, and a leftover from a daemon that died
    /// mid-delete is swept.
    #[test]
    fn a_removed_tree_goes_through_the_trash_and_git_forgets_it() {
        let (parent, root) = repo("trash");
        let repo_path = root.to_str().unwrap();
        let made = create(repo_path, "trash001").expect("a worktree");
        let bin = Path::new(&made.path).parent().unwrap().join(TRASH_DIR);
        std::fs::create_dir_all(Path::new(&made.path).join("target/deep")).unwrap();
        std::fs::write(Path::new(&made.path).join("target/deep/cache"), "x").unwrap();

        remove(&made.path).expect("removable");
        assert!(!Path::new(&made.path).exists());
        let listed = git(repo_path, &["worktree", "list", "--porcelain"]).unwrap();
        assert!(!listed.contains("trash001"), "git still lists it: {listed}");
        // The same path is free for a new tree right away.
        run(
            &root,
            &["worktree", "add", "--quiet", &made.path, "-b", "again"],
        );
        assert!(Path::new(&made.path).join("committed.txt").is_file());

        let leftover = bin.join("crashed-1");
        std::fs::create_dir_all(leftover.join("sub")).unwrap();
        sweep_trash(bin.parent().unwrap());
        let deadline = Instant::now() + Duration::from_secs(10);
        while bin.exists() {
            assert!(Instant::now() < deadline, "the trash never emptied");
            std::thread::sleep(Duration::from_millis(20));
        }
        std::fs::remove_dir_all(&parent).ok();
    }

    /// The `--force`: an agent that was killed mid-edit leaves a dirty tree, and a
    /// removal that refused there would leak exactly the trees this exists to reap.
    #[test]
    fn a_dirty_worktree_is_still_reaped() {
        let (parent, root) = repo("dirty");
        let made = create(root.to_str().unwrap(), "dirty001").expect("a worktree");
        std::fs::write(Path::new(&made.path).join("committed.txt"), "half done\n").unwrap();
        std::fs::write(Path::new(&made.path).join("untracked.txt"), "new\n").unwrap();

        remove(&made.path).expect("uncommitted changes are not a reason to keep it");
        assert!(!Path::new(&made.path).exists());
        std::fs::remove_dir_all(&parent).ok();
    }

    /// The 27 rows on this machine whose tree somebody already removed by hand. A
    /// delete that failed on them would report a leak that is not there.
    #[test]
    fn a_tree_that_is_already_gone_is_not_an_error() {
        let (parent, root) = repo("vanished");
        let made = create(root.to_str().unwrap(), "vanish01").expect("a worktree");
        std::fs::remove_dir_all(&made.path).unwrap();

        remove(&made.path).expect("already gone is the state the caller wanted");
        // And the administrative entry went with it, so the path is reusable.
        let listing = git(root.to_str().unwrap(), &["worktree", "list", "--porcelain"]).unwrap();
        assert!(!listing.contains(&made.path), "{listing}");
        std::fs::remove_dir_all(&parent).ok();
    }

    #[test]
    fn node_modules_are_linked_in_so_the_isolated_session_can_run_the_checks() {
        let (parent, root) = repo("deps");
        std::fs::create_dir_all(root.join("node_modules")).unwrap();
        std::fs::create_dir_all(root.join("apps/oracle-mcp/node_modules")).unwrap();
        std::fs::write(root.join("apps/oracle-mcp/keep.txt"), "x\n").unwrap();
        run(&root, &["add", "apps/oracle-mcp/keep.txt"]);
        run(&root, &["commit", "--quiet", "-m", "packages"]);

        let made = create(root.to_str().unwrap(), "deps1234").expect("a worktree");
        let wt = Path::new(&made.path);
        assert!(wt.join("node_modules").symlink_metadata().is_ok());
        assert!(wt
            .join("apps/oracle-mcp/node_modules")
            .symlink_metadata()
            .is_ok());
        // A link that shows as untracked makes the slot dirty, and the pool never
        // parks or reclaims a dirty slot.
        let status = git(&made.path, &["status", "--porcelain"]).unwrap();
        assert!(status.trim().is_empty(), "{status}");
        std::fs::remove_dir_all(&parent).ok();
    }
}
