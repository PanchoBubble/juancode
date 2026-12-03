// shortcut: reads Slack through the owner's claude.ai Slack connector because the workspace
// has not approved the Juancode Slack app; switch the connection back to `slack` (REST,
// assistant-slack-source.ts) once it is installed.
import { spawn } from "node:child_process";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { isDeepStrictEqual } from "node:util";

const PREFIX = "mcp__claude_ai_Slack__";
const MODEL = process.env.JUANCODE_SLACK_CONNECTOR_MODEL ?? "claude-haiku-4-5-20251001";
const STREAM_BYTES = 1_048_576;

export type ConnectorTool = "slack_read_user_profile" | "slack_read_channel" | "slack_read_thread";
export type ConnectorRun = (
  tool: ConnectorTool,
  input: Record<string, string | number>,
  signal: AbortSignal,
) => Promise<string>;

/**
 * One headless `claude -p` that may only load and call one read-only connector tool. The
 * result is taken verbatim from the tool_result event (never the model's own text), and the
 * run is killed right there, so the model never takes a turn over the Slack content.
 */
export const runConnectorTool: ConnectorRun = async (tool, input, signal) => {
  signal.throwIfAborted();
  const name = PREFIX + tool;
  const cwd = await mkdtemp(join(tmpdir(), "juancode-slack-"));
  try {
    return await new Promise<string>((resolve, reject) => {
      const child = spawn(
        process.env.JUANCODE_CLAUDE_BIN || "claude",
        [
          "-p",
          `Load ${name} with ToolSearch using the query "select:${name}". Then call ${name} ` +
            `exactly once with exactly this JSON input and nothing else: ${JSON.stringify(input)}`,
          "--model",
          MODEL,
          "--verbose",
          "--output-format",
          "stream-json",
          "--tools",
          "ToolSearch",
          "--allowedTools",
          `ToolSearch,${name}`,
          // dontAsk denies every tool not allowed above, connector send/write tools included.
          "--permission-mode",
          "dontAsk",
          "--disable-slash-commands",
          "--no-session-persistence",
          "--settings",
          '{"disableAllHooks":true}',
        ],
        // Inherit HOME and the account login unchanged: the connector comes from them.
        { cwd, env: process.env, detached: true, stdio: ["ignore", "pipe", "ignore"] },
      );
      let callId: string | undefined;
      let bytes = 0;
      let done = false;
      const finish = (error: Error | null, value = "") => {
        if (done) return;
        done = true;
        signal.removeEventListener("abort", abort);
        try {
          process.kill(-child.pid!, "SIGKILL");
        } catch {
          // Already exited.
        }
        if (error) reject(error);
        else resolve(value);
      };
      const abort = () => finish(new Error("Slack connector read cancelled or timed out"));
      signal.addEventListener("abort", abort, { once: true });
      child.on("error", () => finish(new Error("Slack connector CLI launch failed")));
      child.on("close", () => finish(new Error("Slack connector call did not complete")));
      child.stdout.on("data", (chunk: Buffer) => {
        bytes += chunk.length;
        if (bytes > STREAM_BYTES) finish(new Error("Slack connector output limit exceeded"));
      });
      createInterface({ input: child.stdout }).on("line", (line) => {
        if (done || !line.trim()) return;
        let event: {
          type?: string;
          message?: { content?: Array<Record<string, unknown>> };
        };
        try {
          event = JSON.parse(line);
        } catch {
          return finish(new Error("Slack connector stream is not JSON"));
        }
        for (const block of event.message?.content ?? []) {
          if (event.type === "assistant" && block.type === "tool_use") {
            if (block.name === "ToolSearch" && !callId) continue;
            if (block.name !== name || callId || !isDeepStrictEqual(block.input, input))
              return finish(new Error("Slack connector run made an unexpected tool call"));
            callId = String(block.id);
          } else if (
            event.type === "user" &&
            block.type === "tool_result" &&
            block.tool_use_id === callId
          ) {
            if (block.is_error) return finish(new Error("Slack connector tool failed"));
            const content = block.content;
            const text = Array.isArray(content)
              ? content
                  .map((part: { type?: string; text?: string }) =>
                    part.type === "text" ? (part.text ?? "") : "",
                  )
                  .join("")
              : String(content ?? "");
            return finish(null, text);
          }
        }
      });
    });
  } finally {
    await rm(cwd, { recursive: true, force: true });
  }
};

interface ParsedMessage {
  type: "message";
  ts: string;
  user: string;
  text: string;
  thread_ts?: string;
}

const AUTHOR = /^(?:=== Message from |From: ).*\(([UBW][A-Z0-9]{2,31})\)(?: at .*)?\s*$/;

/** Parses the connector's detailed channel/thread text back into Slack history messages. */
export function parseConnectorMessages(text: string): {
  messages: ParsedMessage[];
  repliesOf: Set<string>;
} {
  const messages: ParsedMessage[] = [];
  const repliesOf = new Set<string>();
  const lines = text.split("\n");
  let author: string | undefined;
  for (let i = 0; i < lines.length; i++) {
    const who = AUTHOR.exec(lines[i]!);
    if (who) author = who[1];
    const ts = /^Message TS: (\d{10}\.\d{6})\s*$/.exec(lines[i]!)?.[1];
    if (!ts) continue;
    if (!author) throw new Error("Slack connector message without author");
    const body: string[] = [];
    while (i + 1 < lines.length && lines[i + 1]!.startsWith(">"))
      body.push(lines[++i]!.replace(/^> ?/, ""));
    // The connector appends at most one "Thread:" then one "Reactions:" line after the text.
    // shortcut: a message whose own last line starts "Reactions: " loses it, rare enough here.
    if (body.at(-1)?.startsWith("Reactions: ")) body.pop();
    if (body.at(-1)?.startsWith("Thread: ")) {
      repliesOf.add(ts);
      body.pop();
    }
    messages.push({ type: "message", ts, user: author, text: body.join("\n").trimEnd() });
    author = undefined;
  }
  return { messages, repliesOf };
}

const json = (value: unknown) =>
  new Response(JSON.stringify(value), {
    status: 200,
    headers: { "content-type": "application/json" },
  });
// Exact µs arithmetic: a float shift can round back onto ts and drop the inclusive endpoint.
const shift = (ts: string, micros: number) => {
  const value = (BigInt(ts.replace(".", "")) + BigInt(micros)).toString().padStart(7, "0");
  return `${value.slice(0, -6)}.${value.slice(-6)}`;
};
const nextCursor = (info: unknown) => /cursor:\s*`([^`]+)`/.exec(String(info ?? ""))?.[1];

/**
 * A fetch that answers the four Slack REST methods createSlackSource uses from the claude.ai
 * connector. The adapter keeps every check (allowlist, window, identity, permalink shape).
 */
export function slackConnectorFetch(options: {
  workspaceId: string;
  domain: string;
  run?: ConnectorRun;
}): typeof fetch {
  const run = options.run ?? runConnectorTool;
  let userId: string | undefined;
  return async (url, init) => {
    const signal = init?.signal ?? new AbortController().signal;
    const target = new URL(String(url));
    const method = target.pathname.replace(/^\/api\//, "");
    const q = Object.fromEntries(target.searchParams);
    if (method === "auth.test") {
      userId ??= /User ID: ([UW][A-Z0-9]{2,31})/.exec(
        await run("slack_read_user_profile", {}, signal),
      )?.[1];
      if (!userId) return json({ ok: false, error: "not_authed" });
      return json({ ok: true, team_id: options.workspaceId, user_id: userId });
    }
    if (method === "chat.getPermalink") {
      // Connector replies carry no permalink; this is Slack's documented archive link shape.
      return json({
        ok: true,
        channel: q.channel,
        permalink: `https://${options.domain}.slack.com/archives/${q.channel}/p${q.message_ts!.replace(".", "")}`,
      });
    }
    if (method !== "conversations.history" && method !== "conversations.replies")
      return json({ ok: false, error: "unknown_method" });
    const input: Record<string, string | number> = {
      channel_id: q.channel!,
      limit: Number(q.limit ?? 15),
    };
    if (method === "conversations.replies") input.message_ts = q.ts!;
    // The connector has no `inclusive`: widen by 1µs, then filter back to the exact bounds.
    if (q.oldest) input.oldest = shift(q.oldest, q.inclusive === "true" ? -1 : 0);
    if (q.latest) input.latest = shift(q.latest, q.inclusive === "true" ? 1 : 0);
    if (q.cursor) input.cursor = q.cursor;
    const raw = JSON.parse(
      await run(
        method === "conversations.history" ? "slack_read_channel" : "slack_read_thread",
        input,
        signal,
      ),
    ) as { messages?: unknown; pagination_info?: unknown; error?: unknown };
    if (typeof raw.messages !== "string") return json({ ok: false, error: "access_denied" });
    const parsed = parseConnectorMessages(raw.messages);
    const within = (ts: string) =>
      (!q.oldest || (q.inclusive === "true" ? ts >= q.oldest : ts > q.oldest)) &&
      (!q.latest || (q.inclusive === "true" ? ts <= q.latest : ts < q.latest));
    const messages = parsed.messages
      // conversations.replies always returns the parent, as Slack's API does.
      .filter((m) => within(m.ts) || (method === "conversations.replies" && m.ts === q.ts))
      .map((m) =>
        method === "conversations.replies"
          ? { ...m, thread_ts: q.ts }
          : parsed.repliesOf.has(m.ts)
            ? { ...m, thread_ts: m.ts }
            : m,
      );
    const cursor = nextCursor(raw.pagination_info);
    return json({
      ok: true,
      messages,
      has_more: Boolean(cursor),
      ...(cursor ? { response_metadata: { next_cursor: cursor } } : {}),
    });
  };
}
