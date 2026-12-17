use std::sync::Arc;

use juancoded_transcripts::cursor::CursorJsonl;
use juancoded_transcripts::TranscriptSource;

use crate::plugin::{Context, Plugin};
use crate::services::transcripts::TranscriptsService;

/// Registers the cursor-jsonl source with the `transcripts` hub.
///
/// Reads prompts, replies and turn ends from cursor-agent's agent-transcripts jsonl.
pub struct TranscriptCursor;

impl Plugin for TranscriptCursor {
    fn name(&self) -> &'static str {
        "transcript-cursor"
    }

    fn inject(&self) -> &'static [&'static str] {
        &["transcripts"]
    }

    fn apply(&self, ctx: &Context) -> anyhow::Result<()> {
        // A projects directory in the config is for a test fixture or a second cursor
        // install; with none, the source resolves it the way cursor-agent does.
        let source: Arc<dyn TranscriptSource> =
            match ctx.config().get("root").and_then(|v| v.as_str()) {
                Some(root) if !root.is_empty() => Arc::new(CursorJsonl::with_root(root)),
                _ => Arc::new(CursorJsonl::new()),
            };
        let transcripts = ctx.resolve::<TranscriptsService>()?;
        ctx.track(transcripts.register_source(source)?);
        Ok(())
    }
}
