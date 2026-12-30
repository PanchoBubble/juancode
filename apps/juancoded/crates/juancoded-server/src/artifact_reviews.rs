//! Snapshots an agent asks the owner to review, and the feedback given on them
//! (juancode-geyo). A snapshot never changes, so its line anchors stay meaningful, and
//! its content is data: never evaluated, used as a path, or passed to a shell. Feedback
//! goes to the asking session through its durable message queue.
use crate::serve::CoreHandles;
use axum::{
    extract::{Path, State},
    http::StatusCode,
    routing::{get, post},
    Json, Router,
};
use juancoded_cordis::services::queue::{Content, QueueApi};
use juancoded_core::diff::{count_changes, parse_multi_file_diff, DiffFile, FileStatus};
use juancoded_state::SessionsApi;
use serde::{Deserialize, Serialize};
use std::{collections::HashSet, fs, path::PathBuf, sync::Mutex};
use uuid::Uuid;

const LIMIT: usize = 1_000_000;
/// Guards the read/modify/rename of a review, including concurrent retries.
static BOOK: Mutex<()> = Mutex::new(());
type Failure = (StatusCode, String);
fn bad(message: impl Into<String>) -> Failure {
    (StatusCode::BAD_REQUEST, message.into())
}
fn io(error: impl std::fmt::Display) -> Failure {
    (StatusCode::INTERNAL_SERVER_ERROR, error.to_string())
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ArtifactFile {
    pub path: String,
    pub text: Option<String>,
    pub before: Option<String>,
    pub after: Option<String>,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub enum Source {
    WorkingTree {},
    Patch { patch: String },
    Files { files: Vec<ArtifactFile> },
}
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Create {
    pub session_id: String,
    pub title: String,
    pub source: Source,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ArtifactReview {
    pub id: String,
    pub session_id: String,
    pub title: String,
    pub files: Vec<DiffFile>,
    pub created_at: u64,
    /// Everything the owner submitted; `None` until they do.
    pub feedback: Option<String>,
}

// shortcut: reviews are never pruned, add an age limit if the directory grows
#[derive(Clone)]
struct Store {
    root: PathBuf,
}
impl Store {
    fn live() -> Self {
        Self {
            root: juancoded_core::notify::daemon_data_dir().join("reviews"),
        }
    }
    fn path(&self, id: &str) -> Result<PathBuf, Failure> {
        Uuid::parse_str(id).map_err(|_| bad("Invalid review ID"))?;
        Ok(self.root.join(id).join("review.json"))
    }
    fn read(&self, id: &str) -> Result<ArtifactReview, Failure> {
        let path = self.path(id)?;
        let bytes = fs::read(path).map_err(|e| {
            if e.kind() == std::io::ErrorKind::NotFound {
                (StatusCode::NOT_FOUND, "Review not found".into())
            } else {
                io(e)
            }
        })?;
        serde_json::from_slice(&bytes).map_err(io)
    }
    fn save(&self, review: &ArtifactReview) -> Result<(), Failure> {
        let path = self.path(&review.id)?;
        fs::create_dir_all(path.parent().unwrap()).map_err(io)?;
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        fs::set_permissions(path.parent().unwrap(), fs::Permissions::from_mode(0o700))
            .map_err(io)?;
        let temp = path.with_extension("pending");
        let bytes = serde_json::to_vec(review).map_err(io)?;
        use std::io::Write;
        let mut f = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&temp)
            .map_err(io)?;
        f.write_all(&bytes).map_err(io)?;
        f.sync_all().map_err(io)?;
        fs::rename(temp, &path).map_err(io)?;
        fs::File::open(path.parent().unwrap())
            .and_then(|d| d.sync_all())
            .map_err(io)
    }
}

// Validate hunk counts before the permissive display parser sees a patch.
fn validate_patch(diff: &str) -> Result<(), Failure> {
    let mut remaining: Option<(usize, usize)> = None;
    let mut saw_hunk = false;
    let mut previous_end: Option<(usize, usize)> = None;
    for line in diff.split('\n') {
        if line.starts_with("@@ ") {
            if remaining.is_some_and(|r| r != (0, 0)) {
                return Err(bad("Incomplete patch hunk"));
            }
            let parts: Vec<_> = line.split_whitespace().collect();
            if parts.len() < 4 || parts[0] != "@@" || parts[3] != "@@" {
                return Err(bad("Malformed patch hunk"));
            }
            let range = |part: &str, prefix: char| -> Result<(usize, usize), Failure> {
                let range = part
                    .strip_prefix(prefix)
                    .ok_or_else(|| bad("Malformed patch range"))?;
                let mut pair = range.split(',');
                let start = pair
                    .next()
                    .unwrap_or("")
                    .parse::<usize>()
                    .map_err(|_| bad("Invalid patch line"))?;
                let count = pair
                    .next()
                    .unwrap_or("1")
                    .parse::<usize>()
                    .map_err(|_| bad("Invalid patch count"))?;
                if pair.next().is_some()
                    || start > 1_000_000_000
                    || count > LIMIT
                    || (start == 0 && count != 0)
                {
                    return Err(bad("Invalid patch range"));
                }
                Ok((start, count))
            };
            let (old_start, old_count) = range(parts[1], '-')?;
            let (new_start, new_count) = range(parts[2], '+')?;
            if previous_end.is_some_and(|(old, new)| old_start < old || new_start < new) {
                return Err(bad("Overlapping or unordered patch hunks"));
            }
            previous_end = Some((old_start + old_count, new_start + new_count));
            remaining = Some((old_count, new_count));
            saw_hunk = true;
        } else if let Some((old, new)) = remaining.as_mut() {
            if line.starts_with("\\ No newline at end of file") {
                continue;
            }
            if line.is_empty() && *old == 0 && *new == 0 {
                continue;
            }
            let (take_old, take_new) = match line.as_bytes().first() {
                Some(b' ') => (1, 1),
                Some(b'-') => (1, 0),
                Some(b'+') => (0, 1),
                _ => return Err(bad("Invalid patch hunk line")),
            };
            *old = old
                .checked_sub(take_old)
                .ok_or_else(|| bad("Patch old count mismatch"))?;
            *new = new
                .checked_sub(take_new)
                .ok_or_else(|| bad("Patch new count mismatch"))?;
        }
    }
    if !saw_hunk || remaining.is_some_and(|r| r != (0, 0)) {
        return Err(bad("Incomplete patch"));
    }
    Ok(())
}

fn lines(text: &str) -> Vec<&str> {
    text.split_terminator('\n').collect()
}
/// One hunk covering both files whole, with the lines they share at each end as context.
fn whole_file_diff(before: &str, after: &str) -> String {
    let (old, new) = (lines(before), lines(after));
    let head = old.iter().zip(&new).take_while(|(a, b)| a == b).count();
    let tail = old[head..]
        .iter()
        .rev()
        .zip(new[head..].iter().rev())
        .take_while(|(a, b)| a == b)
        .count();
    let mut out = format!(
        "@@ -{},{} +{},{} @@\n",
        old.len().min(1),
        old.len(),
        new.len().min(1),
        new.len()
    );
    let mut push = |mark: char, lines: &[&str]| {
        for line in lines {
            out.push(mark);
            out.push_str(line);
            out.push('\n');
        }
    };
    push(' ', &old[..head]);
    push('-', &old[head..old.len() - tail]);
    push('+', &new[head..new.len() - tail]);
    push(' ', &old[old.len() - tail..]);
    out
}
fn files(source: &Source, cwd: &str) -> Result<Vec<DiffFile>, Failure> {
    let result = match source {
        Source::WorkingTree {} => {
            let d = juancoded_core::git::diff(cwd);
            if d.truncated_files == Some(true) {
                return Err(bad(
                    "Working-tree snapshot has omitted files; narrow the review",
                ));
            }
            if !d.git {
                return Err(bad("Working-tree source requires a Git repository"));
            }
            d.files
        }
        Source::Patch { patch } => {
            // A standard single-file unified patch needs no Git-specific header.
            let normalized;
            let patch = if patch.lines().any(|l| l.starts_with("diff --git ")) {
                patch.as_str()
            } else {
                let mut headers = patch.lines();
                let old = headers
                    .next()
                    .and_then(|l| l.strip_prefix("--- "))
                    .ok_or_else(|| bad("Expected --- and +++ unified patch headers"))?;
                let new = headers
                    .next()
                    .and_then(|l| l.strip_prefix("+++ "))
                    .ok_or_else(|| bad("Expected +++ unified patch header"))?;
                let name = if new == "/dev/null" { old } else { new };
                let name = name.split('\t').next().unwrap_or(name);
                let name = name
                    .strip_prefix("a/")
                    .or_else(|| name.strip_prefix("b/"))
                    .unwrap_or(name);
                if name.chars().any(char::is_control) {
                    return Err(bad("Invalid patch display name"));
                }
                // Strip optional timestamp fields; they are metadata, not path names.
                let content = headers.collect::<Vec<_>>().join("\n");
                normalized = format!(
                    "diff --git a/{name} b/{name}\n--- {}\n+++ {}\n{content}",
                    old.split('\t').next().unwrap_or(old),
                    new.split('\t').next().unwrap_or(new)
                );
                normalized.as_str()
            };
            let result = parse_multi_file_diff(patch);
            if result.is_empty()
                || result
                    .iter()
                    .any(|f| !f.binary && !f.diff.contains("\n@@ "))
            {
                return Err(bad(
                    "Expected a unified patch with file headers and complete hunks",
                ));
            }
            if patch
                .lines()
                .filter(|l| l.starts_with("diff --git "))
                .count()
                != result.len()
            {
                return Err(bad("Each file must appear once in an artifact patch"));
            }
            for file in &result {
                if !file.binary {
                    validate_patch(&file.diff)?;
                }
            }
            result
        }
        Source::Files { files } => {
            let mut out = Vec::new();
            for file in files {
                if [&file.text, &file.before, &file.after]
                    .iter()
                    .filter_map(|v| v.as_deref())
                    .any(|v| v.contains('\0'))
                {
                    return Err(bad("Expected text, not binary content"));
                }
                let (before, after) = match (&file.text, &file.before, &file.after) {
                    (Some(text), None, None) => (text, text),
                    (None, Some(before), Some(after)) => (before, after),
                    _ => return Err(bad("Each file needs text OR both before and after")),
                };
                let diff = whole_file_diff(before, after);
                let (additions, deletions, _) = count_changes(&diff);
                out.push(DiffFile {
                    path: file.path.clone(),
                    old_path: None,
                    status: FileStatus::Modified,
                    additions,
                    deletions,
                    binary: false,
                    diff,
                    truncated: false,
                });
            }
            out
        }
    };
    if result.is_empty()
        || result.len() > 100
        || result.iter().any(|f| {
            f.path
                .split('/')
                .any(|part| part.is_empty() || part == "." || part == "..")
                || f.path.len() > 1024
                || f.path.chars().any(char::is_control)
                || f.truncated
                || f.diff.len() > 400_000
        })
    {
        return Err(bad(
            "Nothing to review, or too much: a review needs 1–100 complete files with valid display names (400 KB per file)",
        ));
    }
    let mut paths = HashSet::new();
    if result.iter().any(|f| !paths.insert(&f.path)) {
        return Err(bad("Duplicate file names"));
    }
    if result.iter().any(|a| {
        result
            .iter()
            .any(|b| b.path.starts_with(&(a.path.clone() + "/")))
    }) {
        return Err(bad("A file name cannot also be a directory"));
    }
    if serde_json::to_vec(&result).map_err(io)?.len() > LIMIT {
        return Err(bad("Review is too large"));
    }
    Ok(result)
}

pub fn routes() -> Router<CoreHandles> {
    Router::new()
        .route("/api/reviews", post(create))
        .route("/api/reviews/{id}", get(read))
        .route("/api/reviews/{id}/submit", post(submit))
}

async fn create(
    State(h): State<CoreHandles>,
    Json(body): Json<Create>,
) -> Result<Json<ArtifactReview>, Failure> {
    // Off the runtime: a working-tree snapshot runs git, and the store fsyncs.
    tokio::task::spawn_blocking(move || create_review(body, &*h.sessions, &Store::live()))
        .await
        .map_err(io)?
        .map(Json)
}
fn create_review(
    body: Create,
    sessions: &dyn SessionsApi,
    store: &Store,
) -> Result<ArtifactReview, Failure> {
    if body.title.trim().is_empty() || body.title.len() > 500 {
        return Err(bad("Title must be 1–500 bytes"));
    }
    if serde_json::to_vec(&body.source).map_err(io)?.len() > LIMIT {
        return Err(bad("Source exceeds 1 MB"));
    }
    let meta = sessions
        .meta(&body.session_id)
        .ok_or_else(|| bad("Originating session does not exist"))?;
    if meta.kind != juancoded_core::model::SessionKind::Agent {
        return Err(bad("Reviews must come from an agent session"));
    }
    let review = ArtifactReview {
        id: Uuid::new_v4().to_string(),
        files: files(&body.source, meta.effective_cwd())?,
        session_id: body.session_id,
        title: body.title,
        created_at: std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_err(io)?
            .as_secs(),
        feedback: None,
    };
    store.save(&review)?;
    Ok(review)
}

async fn read(Path(id): Path<String>) -> Result<Json<ArtifactReview>, Failure> {
    Ok(Json(Store::live().read(&id)?))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Feedback {
    text: String,
}
async fn submit(
    Path(id): Path<String>,
    State(h): State<CoreHandles>,
    Json(body): Json<Feedback>,
) -> Result<Json<ArtifactReview>, Failure> {
    let queue = h.queue.ok_or((
        StatusCode::SERVICE_UNAVAILABLE,
        "This core has no message queue".to_string(),
    ))?;
    submit_review(&id, &*h.sessions, &*queue, &body.text, &Store::live()).map(Json)
}
/// Record the feedback, then queue it on the asking session. The queue waits out a busy
/// or stopped agent and survives a daemon restart.
fn submit_review(
    id: &str,
    sessions: &dyn SessionsApi,
    queue: &dyn QueueApi,
    text: &str,
    store: &Store,
) -> Result<ArtifactReview, Failure> {
    let text = text.trim();
    if text.is_empty() || text.len() > LIMIT {
        return Err(bad("Feedback must be nonempty and at most 1 MB"));
    }
    let _guard = BOOK.lock().unwrap_or_else(|e| e.into_inner());
    let mut review = store.read(id)?;
    if sessions.meta(&review.session_id).is_none() {
        return Err((
            StatusCode::CONFLICT,
            "The session that asked for this review was deleted".into(),
        ));
    }
    let earlier = review.feedback.take().unwrap_or_default();
    // A retry after a lost response must not reach the agent twice.
    if earlier.ends_with(text) {
        review.feedback = Some(earlier);
        return Ok(review);
    }
    review.feedback = Some(format!("{earlier}\n\n{text}").trim_start().to_string());
    // Saved first: a full disk then sends nothing, and the owner's draft is kept.
    store.save(&review)?;
    queue.enqueue(&review.session_id, Content::text(text), "review");
    Ok(review)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::FakeChild;
    use juancoded_cordis::services::queue::SessionQueues;
    use std::sync::atomic::Ordering;

    struct Fixture(Store);
    impl Fixture {
        fn new() -> Self {
            Self(Store {
                root: std::env::temp_dir().join(format!("artifact-reviews-{}", Uuid::new_v4())),
            })
        }
        fn saved(&self, child: &FakeChild) -> ArtifactReview {
            let body = Create {
                session_id: "origin".into(),
                title: "Draft".into(),
                source: plain("first\n\tsecond\n"),
            };
            create_review(body, child, &self.0).unwrap()
        }
    }
    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0.root);
        }
    }
    fn plain(text: &str) -> Source {
        Source::Files {
            files: vec![ArtifactFile {
                path: "plan.md".into(),
                text: Some(text.into()),
                before: None,
                after: None,
            }],
        }
    }
    fn queued(queue: &dyn QueueApi) -> Vec<String> {
        let items = queue.snapshot("origin").items;
        items
            .iter()
            .filter_map(|i| i.content.as_text().map(str::to_string))
            .collect()
    }
    const PATCH: &str =
        "diff --git a/code.rs b/code.rs\n--- a/code.rs\n+++ b/code.rs\n@@ -1 +1 @@\n-old\n+new\n";

    #[test]
    fn plain_and_before_after_are_numbered_without_git_or_shells() {
        let result = files(&plain("# plan\n\t$(do not execute)\n"), "/does/not/exist").unwrap();
        assert_eq!(
            result[0].diff,
            "@@ -1,2 +1,2 @@\n # plan\n \t$(do not execute)\n"
        );
        let comparison = Source::Files {
            files: vec![ArtifactFile {
                path: "draft.txt".into(),
                text: None,
                before: Some("same\nold\nend\n".into()),
                after: Some("same\nnew\nmore\nend".into()),
            }],
        };
        let result = files(&comparison, "/does/not/exist").unwrap();
        assert_eq!((result[0].additions, result[0].deletions), (2, 1));
        assert_eq!(
            result[0].diff,
            "@@ -1,3 +1,4 @@\n same\n-old\n+new\n+more\n end\n"
        );
        validate_patch(&result[0].diff).unwrap();
        // A repeated line must not be counted at both ends.
        assert_eq!(
            whole_file_diff("a\n", "a\na\n"),
            "@@ -1,1 +1,2 @@\n a\n+a\n"
        );
        assert_eq!(
            files(
                &Source::Patch {
                    patch: PATCH.into()
                },
                ""
            )
            .unwrap()[0]
                .path,
            "code.rs"
        );
    }

    #[test]
    fn standard_unified_patch_needs_no_git_headers() {
        let patch = "--- draft.txt\n+++ draft.txt\n@@ -1 +1 @@\n-old\n+new\n";
        assert_eq!(
            files(
                &Source::Patch {
                    patch: patch.into()
                },
                ""
            )
            .unwrap()[0]
                .path,
            "draft.txt"
        );
    }

    #[test]
    fn malformed_oversized_and_ambiguous_inputs_are_rejected() {
        for patch in [
            "garbage".to_string(),
            PATCH.replace("@@ -1 +1 @@", "@@ -2,3 +1 @@"),
            PATCH.replace("@@ -1 +1 @@", "@@ broken @@"),
            format!("{PATCH}{PATCH}"),
        ] {
            assert!(files(&Source::Patch { patch }, "").is_err());
        }
        let overlapping = format!("{PATCH}@@ -1 +1 @@\n-old\n+new\n");
        assert!(files(&Source::Patch { patch: overlapping }, "").is_err());
        assert!(files(&plain(&"x".repeat(400_001)), "").is_err());
        assert!(files(&plain("binary\0data"), "").is_err());
        let Source::Files { files: mut fs } = plain("ok") else {
            unreachable!()
        };
        fs[0].before = Some("ambiguous".into());
        assert!(files(&Source::Files { files: fs }, "").is_err());
        assert!(serde_json::from_str::<Create>(
            r#"{"sessionId":"s","title":"x","source":{"kind":"workingTree","command":"evil"}}"#
        )
        .is_err());
    }

    #[test]
    fn feedback_for_a_stopped_agent_is_queued_once_and_survives_reopening() {
        let fixture = Fixture::new();
        let child = FakeChild::new(true);
        let queue = SessionQueues::new();
        let review = fixture.saved(&child);
        let other = fixture.saved(&child);
        assert_ne!(review.id, other.id);
        child.running.store(false, Ordering::Relaxed);

        let submit = |text: &str| submit_review(&review.id, &*child, &*queue, text, &fixture.0);
        submit("first pass").unwrap();
        submit("first pass").unwrap(); // the client lost the first answer
        submit("second pass").unwrap();
        assert_eq!(queued(&*queue), ["first pass", "second pass"]);
        assert!(submit("  ").is_err());

        let reopened = Store {
            root: fixture.0.root.clone(),
        };
        let restored = reopened.read(&review.id).unwrap();
        assert_eq!(
            restored.feedback.as_deref(),
            Some("first pass\n\nsecond pass")
        );
        assert_eq!(restored.files, review.files);
        assert_eq!(reopened.read(&other.id).unwrap().feedback, None);
        assert!(reopened.read("../escape").is_err());
    }

    #[tokio::test]
    async fn http_routes_reject_bad_ids_unknown_fields_and_unknown_recipients() {
        use axum::{body::Body, http::Request};
        use tower::ServiceExt;
        let app = routes().with_state(crate::testing::handles());
        let bad_id = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/reviews/not-a-uuid")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(bad_id.status(), StatusCode::BAD_REQUEST);
        let malformed = app.clone().oneshot(Request::builder().method("POST").uri("/api/reviews").header("content-type", "application/json").body(Body::from(r#"{"sessionId":"missing","title":"x","source":{"kind":"workingTree","command":"evil"}}"#)).unwrap()).await.unwrap();
        assert_eq!(malformed.status(), StatusCode::UNPROCESSABLE_ENTITY);
        let missing = app.oneshot(Request::builder().method("POST").uri("/api/reviews").header("content-type", "application/json").body(Body::from(r#"{"sessionId":"missing","title":"x","source":{"kind":"files","files":[{"path":"plan.md","text":"content"}]}}"#)).unwrap()).await.unwrap();
        assert_eq!(missing.status(), StatusCode::BAD_REQUEST);
    }
}
