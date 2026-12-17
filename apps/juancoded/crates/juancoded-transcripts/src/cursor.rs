//! The cursor-jsonl source: `<cursor config>/projects/<slug>/agent-transcripts/<id>/<id>.jsonl`.
//!
//! `cursor-agent` appends one JSON object per line: `{"role":"user"|"assistant",
//! "message":{"content":[…]}}` and `{"type":"turn_ended","status":…}`. The slug is the
//! cwd without its leading `/`, every other non-alphanumeric character turned into `-`.
//! Like claude, the direct slug is tried first, then the canonicalised cwd, then a scan
//! of every project (an isolated worktree session writes under the worktree's slug).
//!
//! `tool_use` blocks are not read: the file carries no tool results, so a `ToolCall`
//! would stay open across `TurnEnd` and keep the session Busy.

use std::path::{Path, PathBuf};

use anyhow::Result;
use serde_json::Value;

use crate::tail::{read_new_lines, TailPosition};
use crate::{
    clamp, BindRequest, Binding, Cursor, Emitted, Source, TranscriptEvent, TranscriptSource,
};

/// `JUANCODE_CURSOR_PROJECTS_DIR`, else cursor-agent's own config base + `projects`
/// (`CURSOR_CONFIG_DIR`, `XDG_CONFIG_HOME/cursor`, `~/.cursor`).
pub fn projects_root() -> PathBuf {
    let env = |key| {
        std::env::var(key)
            .ok()
            .filter(|v: &String| !v.trim().is_empty())
    };
    if let Some(dir) = env("JUANCODE_CURSOR_PROJECTS_DIR") {
        return PathBuf::from(dir);
    }
    let base = env("CURSOR_CONFIG_DIR")
        .map(PathBuf::from)
        .or_else(|| env("XDG_CONFIG_HOME").map(|x| PathBuf::from(x).join("cursor")))
        .unwrap_or_else(|| PathBuf::from(env("HOME").unwrap_or_default()).join(".cursor"));
    base.join("projects")
}

/// A cwd as cursor names its project directory.
pub fn project_slug(cwd: &str) -> String {
    cwd.trim_start_matches('/')
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect()
}

fn in_project(project: &Path, id: &str) -> Option<PathBuf> {
    let dir = project.join("agent-transcripts");
    [
        dir.join(id).join(format!("{id}.jsonl")),
        dir.join(format!("{id}.jsonl")),
    ]
    .into_iter()
    .find(|p| p.is_file())
}

/// The transcript for one chat id, by slug first and by search second.
pub fn transcript_path(root: &Path, cwd: &str, id: &str) -> Option<PathBuf> {
    if let Some(path) = in_project(&root.join(project_slug(cwd)), id) {
        return Some(path);
    }
    if let Ok(resolved) = std::fs::canonicalize(cwd) {
        if let Some(path) = in_project(&root.join(project_slug(&resolved.to_string_lossy())), id) {
            return Some(path);
        }
    }
    let mut best: Option<(PathBuf, std::time::SystemTime)> = None;
    for entry in std::fs::read_dir(root).ok()?.flatten() {
        if !entry.file_type().is_ok_and(|t| t.is_dir()) {
            continue;
        }
        let Some(path) = in_project(&entry.path(), id) else {
            continue;
        };
        let mtime = std::fs::metadata(&path)
            .and_then(|m| m.modified())
            .unwrap_or(std::time::UNIX_EPOCH);
        if best.as_ref().is_none_or(|(_, at)| mtime > *at) {
            best = Some((path, mtime));
        }
    }
    best.map(|(path, _)| path)
}

#[derive(Debug, Clone, Default)]
pub struct CursorJsonl {
    root: Option<PathBuf>,
}

impl CursorJsonl {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn with_root(root: impl Into<PathBuf>) -> Self {
        Self {
            root: Some(root.into()),
        }
    }
}

/// The prompt the person typed: the `<user_query>` body when cursor wrapped it, else
/// the text without its `<timestamp>` header.
fn user_prompt(text: &str) -> &str {
    if let Some((_, rest)) = text.split_once("<user_query>") {
        return rest.split("</user_query>").next().unwrap_or(rest).trim();
    }
    let text = text.trim();
    match text
        .strip_prefix("<timestamp>")
        .and_then(|t| t.split_once("</timestamp>"))
    {
        Some((_, rest)) => rest.trim(),
        None => text,
    }
}

impl TranscriptSource for CursorJsonl {
    fn name(&self) -> &'static str {
        "cursor-jsonl"
    }

    fn source(&self) -> Source {
        Source::CursorJsonl
    }

    fn bind(&self, req: &BindRequest) -> Option<Binding> {
        if req.provider != "cursor" {
            return None;
        }
        let id = req.cli_session_id.as_deref().filter(|id| !id.is_empty())?;
        let root = self.root.clone().unwrap_or_else(projects_root);
        transcript_path(&root, &req.cwd, id).map(|path| Binding::CursorJsonl { path })
    }

    fn read(&self, binding: &Binding, cursor: &Cursor) -> Result<(Vec<Emitted>, Cursor)> {
        let Binding::CursorJsonl { path } = binding else {
            anyhow::bail!("cursor-jsonl received a different source's binding");
        };
        let position: TailPosition = serde_json::from_str(cursor).unwrap_or_default();
        let read = read_new_lines(path, &position)?;
        let mut out = Vec::new();
        for line in read.lines {
            let Ok(row) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            if row["type"] == "turn_ended" {
                let reason = row["status"].as_str().map(str::to_owned);
                out.push(Emitted::new(
                    None,
                    None,
                    TranscriptEvent::TurnEnd { reason },
                ));
                continue;
            }
            let text = row["message"]["content"]
                .as_array()
                .into_iter()
                .flatten()
                .filter(|part| part["type"] == "text")
                .filter_map(|part| part["text"].as_str())
                .filter(|t| !t.trim().is_empty())
                .collect::<Vec<_>>()
                .join("\n");
            let event = match row["role"].as_str() {
                Some("user") => {
                    let prompt = user_prompt(&text);
                    (!prompt.is_empty()).then(|| TranscriptEvent::TurnStart {
                        prompt: clamp(prompt),
                    })
                }
                Some("assistant") if !text.trim().is_empty() => Some(TranscriptEvent::Assistant {
                    step: None,
                    text: clamp(&text),
                }),
                _ => None,
            };
            if let Some(event) = event {
                out.push(Emitted::new(None, None, event));
            }
        }
        Ok((out, serde_json::to_string(&read.position)?))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    struct Scratch(PathBuf);
    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }
    fn scratch(label: &str) -> Scratch {
        let dir = std::env::temp_dir().join(format!(
            "juancoded-cursor-{label}-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        Scratch(dir)
    }
    fn transcript(root: &Path, slug: &str, id: &str) -> PathBuf {
        let dir = root.join(slug).join("agent-transcripts").join(id);
        std::fs::create_dir_all(&dir).unwrap();
        dir.join(format!("{id}.jsonl"))
    }
    fn append(path: &Path, lines: &[&str]) {
        let mut f = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
            .unwrap();
        for line in lines {
            writeln!(f, "{line}").unwrap();
        }
    }
    fn req(cwd: &str, id: &str) -> BindRequest {
        BindRequest {
            session: "s1".into(),
            provider: "cursor".into(),
            cwd: cwd.into(),
            cli_session_id: Some(id.into()),
        }
    }

    #[test]
    fn binds_by_slug_canonical_cwd_and_worktree_scan() {
        let s = scratch("bind");
        let root = s.0.join("projects");
        let source = CursorJsonl::with_root(&root);
        assert_eq!(
            project_slug("/Users/me/work_dir/x.y"),
            "Users-me-work-dir-x-y"
        );

        let direct = transcript(&root, "Users-me-repo", "c1");
        append(&direct, &[]);
        assert_eq!(
            source.bind(&req("/Users/me/repo", "c1")),
            Some(Binding::CursorJsonl { path: direct })
        );

        // A symlinked cwd resolves to the slug cursor recorded.
        let real = s.0.join("real");
        std::fs::create_dir_all(&real).unwrap();
        let link = s.0.join("link");
        std::os::unix::fs::symlink(&real, &link).unwrap();
        let canon = std::fs::canonicalize(&real).unwrap();
        let canonical = transcript(&root, &project_slug(&canon.to_string_lossy()), "c2");
        append(&canonical, &[]);
        assert_eq!(
            source.bind(&req(&link.to_string_lossy(), "c2")),
            Some(Binding::CursorJsonl { path: canonical })
        );

        // An isolated worktree session lives under another slug: the scan finds it.
        let worktree = transcript(&root, "Users-me-repo-worktrees-slot-1", "c3");
        append(&worktree, &[]);
        assert_eq!(
            source.bind(&req("/Users/me/repo", "c3")),
            Some(Binding::CursorJsonl { path: worktree })
        );

        assert_eq!(source.bind(&req("/Users/me/repo", "missing")), None);
        let mut claude = req("/Users/me/repo", "c1");
        claude.provider = "claude".into();
        assert_eq!(source.bind(&claude), None);
    }

    #[test]
    fn reads_prompts_replies_and_turn_ends_incrementally() {
        let s = scratch("read");
        let path = transcript(&s.0, "p", "c1");
        append(
            &path,
            &[
                r#"{"role":"user","message":{"content":[{"type":"text","text":"<timestamp>Thu, Dec 17</timestamp>\n<user_query>\nfix the inbox\n</user_query>"}]}}"#,
                r#"{"role":"assistant","message":{"content":[{"type":"text","text":"Looking."},{"type":"tool_use","name":"Shell","input":{}}]}}"#,
            ],
        );
        let source = CursorJsonl::new();
        let binding = Binding::CursorJsonl { path: path.clone() };
        let (events, cursor) = source.read(&binding, &String::new()).unwrap();
        assert_eq!(
            events.into_iter().map(|e| e.event).collect::<Vec<_>>(),
            vec![
                TranscriptEvent::TurnStart {
                    prompt: "fix the inbox".into()
                },
                TranscriptEvent::Assistant {
                    step: None,
                    text: "Looking.".into()
                },
            ]
        );
        assert!(source.read(&binding, &cursor).unwrap().0.is_empty());

        append(
            &path,
            &[
                r#"{"role":"assistant","message":{"content":[{"type":"text","text":"**Done.**"}]}}"#,
                r#"{"type":"turn_ended","status":"success"}"#,
                r#"{"role":"user","message":{"content":[{"type":"text","text":"<timestamp>Thu</timestamp>\nplain"}]}}"#,
            ],
        );
        let (events, cursor) = source.read(&binding, &cursor).unwrap();
        assert_eq!(
            events.into_iter().map(|e| e.event).collect::<Vec<_>>(),
            vec![
                TranscriptEvent::Assistant {
                    step: None,
                    text: "**Done.**".into()
                },
                TranscriptEvent::TurnEnd {
                    reason: Some("success".into())
                },
                TranscriptEvent::TurnStart {
                    prompt: "plain".into()
                },
            ]
        );
        assert!(source.read(&binding, &cursor).unwrap().0.is_empty());
    }
}
