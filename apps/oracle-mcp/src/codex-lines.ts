// Parsing for Codex's rollouts (~/.codex/sessions/YYYY/MM/DD/rollout-<time>-<id>.jsonl),
// the sibling of `transcript-lines.ts`. Prose and tool calls are `response_item` lines;
// `item_completed` events mirror them and are skipped. Reasoning and compaction summaries
// are encrypted, so there is nothing in them to index.

import { MAX_ENTRY_CHARS, type TranscriptEntry } from "./transcript-lines.ts";

const MAX_TOOL_INPUT_CHARS = 600;

/** Context Codex sends as the user on every session: the same text each time. */
const INJECTED = /^\s*(# AGENTS\.md instructions|<environment_context>)/;

function parse(
  line: string,
): { type?: unknown; ts: string; payload: Record<string, unknown> } | undefined {
  try {
    const raw = JSON.parse(line) as Record<string, unknown> | null;
    const payload = raw?.payload;
    if (!raw || !payload || typeof payload !== "object") return undefined;
    return {
      type: raw.type,
      ts: typeof raw.timestamp === "string" ? raw.timestamp : "",
      payload: payload as Record<string, unknown>,
    };
  } catch {
    return undefined;
  }
}

function textOf(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content
    .map((part) => (part as { text?: unknown } | null)?.text)
    .filter((text): text is string => typeof text === "string" && !INJECTED.test(text))
    .join("\n");
}

/** Where a rollout ran, from its first line. */
export function parseRolloutMeta(line: string): { project: string; branch: string } {
  const payload = parse(line)?.payload;
  const branch = (payload?.git as { branch?: unknown } | null | undefined)?.branch;
  return {
    project: typeof payload?.cwd === "string" ? payload.cwd : "",
    branch: typeof branch === "string" ? branch : "",
  };
}

/** Map one rollout line to its role and text, or undefined if it carries no prose. */
export function parseRolloutLine(
  line: string,
): Pick<TranscriptEntry, "ts" | "role" | "text"> | undefined {
  // Most of a rollout is telemetry: skip it before paying for JSON.parse.
  if (!line.includes('"response_item"')) return undefined;
  const row = parse(line);
  if (row?.type !== "response_item") return undefined;
  const p = row.payload;
  let role: TranscriptEntry["role"];
  let text: string;
  switch (p.type) {
    case "message":
      if (p.role !== "user" && p.role !== "assistant") return undefined;
      role = p.role;
      text = textOf(p.content);
      break;
    case "custom_tool_call":
    case "function_call":
      role = "assistant";
      text = `[${String(p.name)}] ${String(p.input ?? p.arguments ?? "").slice(0, MAX_TOOL_INPUT_CHARS)}`;
      break;
    case "custom_tool_call_output":
    case "function_call_output":
      // As in Claude's transcripts, what a tool answered counts as the user's side.
      role = "user";
      text = textOf(p.output);
      break;
    default:
      return undefined;
  }
  text = text.trim().slice(0, MAX_ENTRY_CHARS);
  return text ? { ts: row.ts, role, text } : undefined;
}
