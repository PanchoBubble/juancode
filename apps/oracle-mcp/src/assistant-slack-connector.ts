// shortcut: reads Slack through the owner's claude.ai Slack connector because the workspace
// has not approved the Juancode Slack app; switch the connection back to `slack` (REST,
// assistant-slack-source.ts) once it is installed.
import { spawn } from "node:child_process";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { isDeepStrictEqual } from "node:util";
import { createHash } from "node:crypto";
import { z } from "zod";
import {
  SourcePageSchema,
  SourceRecordSchema,
  type Coverage,
  type SourceRecord,
} from "./assistant-sources.ts";
import { tagsSlackUser } from "./assistant-slack-source.ts";

const PREFIX = "mcp__claude_ai_Slack__";
const MODEL = process.env.JUANCODE_SLACK_CONNECTOR_MODEL ?? "claude-haiku-4-5-20251001";
const STREAM_BYTES = 1_048_576;

export type ConnectorTool = "slack_read_user_profile" | "slack_search_public_and_private";
export type ConnectorRun = (
  tool: ConnectorTool,
  input: Record<string, string | number | boolean>,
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

/** Local midnight of the previous workday: Monday reaches back to Friday, weekends to Friday. */
export function previousWorkdayStart(now: Date): Date {
  const day = new Date(now);
  day.setHours(0, 0, 0, 0);
  do day.setDate(day.getDate() - 1);
  while (day.getDay() === 0 || day.getDay() === 6);
  return day;
}

export interface SearchHit {
  channel: string;
  /** A DM or group DM; a group DM's id starts with C, like a channel's. */
  direct: boolean;
  user: string;
  ts: string;
  threadTs?: string;
  text: string;
}

/** Parses the connector's detailed search text; a hit missing an id is skipped, not guessed. */
export function parseSearchHits(text: string): SearchHit[] {
  const hits: SearchHit[] = [];
  for (const block of text.split(/^### Result \d+ of \d+\s*$/m).slice(1)) {
    const field = (re: RegExp) => re.exec(block)?.[1];
    const channel = field(/^Channel: .*\(ID: ([CDG][A-Z0-9]{2,31})\)\s*$/m);
    const user = field(/^From: .*\(ID: ([UBW][A-Z0-9]{2,31})\)/m);
    const ts = field(/^Message_ts: (\d{10}\.\d{6})\s*$/m);
    if (!channel || !user || !ts) continue;
    const body = /^Text: *\n((?:>.*(?:\n|$))*)/m.exec(block)?.[1] ?? "";
    hits.push({
      channel,
      direct: channel.startsWith("D") || /^Channel: Group DM\b/m.test(block),
      user,
      ts,
      threadTs: field(/^Permalink: .*[?&]thread_ts=(\d{10}\.\d{6})/m),
      text: body
        .split("\n")
        .filter((line) => line.startsWith(">"))
        .map((line) => line.replace(/^> ?/, ""))
        .join("\n")
        .trimEnd(),
    });
  }
  return hits;
}

const cursorSchema = z
  .object({
    v: z.literal(2),
    s: z.string().regex(/^[a-f0-9]{16}$/),
    // Search lower bound (Unix seconds, inclusive), the search page cursor, the newest ts read.
    a: z.number().int().nonnegative(),
    p: z.string().min(1).max(128).optional(),
    w: z
      .string()
      .regex(/^\d{10}\.\d{6}$/)
      .optional(),
  })
  .strict();
type Cursor = z.infer<typeof cursorSchema>;
const digest = (value: unknown) => createHash("sha256").update(JSON.stringify(value)).digest("hex");
const day = (seconds: number) => new Date(seconds * 1000).toISOString().slice(0, 10);

// The connector's search cursor is base64 "CURRENT_PAGE:<n>" (checked live 2026-12-11), so
// later pages can be asked for before the earlier ones return. Each page's own next cursor still
// has to match, so a format change only costs the parallelism, never a page.
const FAN_OUT = 4;
const pageCursor = (n: number) => Buffer.from(`CURRENT_PAGE:${n}`).toString("base64");
function pageNumber(cursor: string): number | undefined {
  const n = Number(/^CURRENT_PAGE:(\d{1,6})$/.exec(Buffer.from(cursor, "base64").toString())?.[1]);
  return n > 0 && pageCursor(n) === cursor ? n : undefined;
}

export interface SlackSearchSource {
  readonly sourceKind: "slack";
  readonly accountId: string;
  readonly scope: string;
  readonly authorized: boolean;
  includesRecord(record: SourceRecord): boolean;
  readPage(request?: {
    cursor?: string;
    limit?: number;
    maxBytes?: number;
    signal?: AbortSignal;
  }): Promise<z.infer<typeof SourcePageSchema>>;
  disconnect(): void;
}

/**
 * Every Slack message the owner can see in their channels, DMs and group DMs (bots such as the
 * Linear app included) since the previous workday, through the connector's search: no channel
 * list. Shallow by design: threads and links are not opened here. Each page is one search call
 * sorted oldest first (up to four read at once); once caught up the cursor resumes after the newest message read.
 */
export function createSlackSearchSource(
  config: { workspaceId: string; ownerUserId: string; domain: string },
  access: { run?: ConnectorRun; now?: () => string; timeoutMs?: number } = {},
): SlackSearchSource {
  const run = access.run ?? runConnectorTool;
  const now = access.now ?? (() => new Date().toISOString());
  const scope = `slack:${digest([config.workspaceId, config.ownerUserId, "claude-connector", "search-since-workday"])}`;
  const prefix = scope.slice(6, 22);
  const controller = new AbortController();
  let userId: string | undefined;
  const source: SlackSearchSource = {
    sourceKind: "slack",
    accountId: config.workspaceId,
    scope,
    includesRecord: (record) => record.revision.startsWith(`${prefix}:`),
    get authorized() {
      return !controller.signal.aborted;
    },
    disconnect() {
      controller.abort();
    },
    async readPage(request = {}) {
      request.signal?.throwIfAborted();
      const fetchedAt = now();
      const start = Math.floor(previousWorkdayStart(new Date(fetchedAt)).getTime() / 1000);
      const page = (
        records: SourceRecord[],
        cursor: string | null,
        status: Coverage["status"],
        reason: string,
      ) =>
        SourcePageSchema.parse({
          version: 1,
          records,
          nextCursor: cursor,
          coverage: {
            version: 1,
            sourceKind: "slack",
            accountId: config.workspaceId,
            scope,
            status,
            lastSuccessAt: reason.startsWith("Read ") ? fetchedAt : null,
            coveredFrom: null,
            coveredTo: null,
            reason,
          },
        });
      if (!source.authorized)
        return page([], request.cursor ?? null, "disabled", "Slack disconnected; reads disabled");
      const signal = AbortSignal.any([
        controller.signal,
        AbortSignal.timeout(access.timeoutMs ?? 55_000),
        ...(request.signal ? [request.signal] : []),
      ]);
      let cursor: Cursor = { v: 2, s: prefix, a: start };
      try {
        const prior = request.cursor
          ? cursorSchema.safeParse(JSON.parse(request.cursor))
          : undefined;
        if (prior?.success && prior.data.s === prefix) cursor = prior.data;
        // The window moves on each day; an unfinished scan keeps its own bound.
        if (!cursor.p && cursor.a < start) cursor = { v: 2, s: prefix, a: start };
        userId ??= /User ID: ([UW][A-Z0-9]{2,31})/.exec(
          await run("slack_read_user_profile", {}, signal),
        )?.[1];
        if (userId !== config.ownerUserId)
          return page(
            [],
            request.cursor ?? null,
            "unauthorized",
            "Slack connector identity does not match the approved owner",
          );
        // Pages are read in parallel when the connector's cursor is a plain page number.
        const limit = request.limit ?? 20;
        const number = cursor.p ? pageNumber(cursor.p) : 1;
        const cursors = number
          ? Array.from({ length: Math.min(FAN_OUT, Math.ceil(limit / 20)) }, (_, i) =>
              i === 0 ? cursor.p : pageCursor(number + i),
            )
          : [cursor.p];
        const settled = await Promise.allSettled(
          cursors.map(async (at) => {
            const raw = JSON.parse(
              await run(
                "slack_search_public_and_private",
                {
                  // The date filter is day-granular and exclusive; `after` holds the exact bound.
                  filters: `after:${day(cursor.a - 2 * 86_400)}`,
                  after: String(cursor.a),
                  sort: "timestamp",
                  sort_dir: "asc",
                  content_types: "messages",
                  include_bots: true,
                  include_context: false,
                  only_my_channels: true,
                  limit: Math.min(limit, 20),
                  ...(at ? { cursor: at } : {}),
                },
                signal,
              ),
            ) as { results?: unknown; pagination_info?: unknown };
            if (typeof raw.results !== "string") return undefined;
            return {
              hits: parseSearchHits(raw.results),
              next: /cursor\s*`([^`]{1,128})`/.exec(String(raw.pagination_info ?? ""))?.[1],
            };
          }),
        );
        if (settled[0]!.status === "rejected") throw settled[0]!.reason;
        if (!settled[0]!.value)
          return page([], request.cursor ?? null, "unavailable", "Slack search unavailable");
        if (settled[0]!.value.next && settled[0]!.value.next === cursor.p)
          return page([], request.cursor ?? null, "partial", "Slack search repeated its cursor");
        // Keep only the chain the connector itself vouches for: each page's next cursor must be
        // the one the following page was read with; anything after a break is read again later.
        const pages: Array<{ hits: SearchHit[]; next?: string }> = [];
        for (const [i, result] of settled.entries()) {
          if (result.status === "rejected" || !result.value) break;
          if (i > 0 && pages[i - 1]!.next !== cursors[i]) break;
          pages.push(result.value);
          if (!result.value.next) break;
        }
        const build = (used: typeof pages) => {
          const records = used
            .flatMap((p) => p.hits)
            .filter((hit) => Number(hit.ts) >= cursor.a)
            .map((hit) => {
              const authorId = `${config.workspaceId}:${hit.user}`;
              const threadId = `${hit.channel}:${hit.threadTs ?? hit.ts}`;
              // Shallow evidence: a long bot post is clipped; the permalink leads to the rest.
              const text = hit.text.slice(0, 8000);
              return SourceRecordSchema.parse({
                version: 1,
                sourceKind: "slack",
                accountId: config.workspaceId,
                externalId: `${hit.channel}:${hit.ts}`,
                revision: `${prefix}:${digest([text, authorId, threadId, hit.ts])}`,
                threadId,
                authorId,
                occurredAt: new Date(Number(hit.ts) * 1000).toISOString(),
                fetchedAt,
                uri: `https://${config.domain}.slack.com/archives/${hit.channel}/p${hit.ts.replace(".", "")}`,
                text,
                ownerAuthored: hit.user === config.ownerUserId,
                addressesOwner: hit.direct || tagsSlackUser(hit.text, config.ownerUserId),
              });
            });
          const newest = records.reduce((w, r) => {
            const ts = r.externalId.split(":")[1]!;
            return !w || ts > w ? ts : w;
          }, cursor.w);
          const next = used.at(-1)!.next;
          // Caught up: the next scan starts at the newest second read (inclusive; upserts dedupe).
          const after: Cursor = next
            ? { ...cursor, p: next, ...(newest ? { w: newest } : {}) }
            : {
                v: 2,
                s: prefix,
                a: newest ? Math.max(cursor.a, Math.floor(Number(newest))) : cursor.a,
                ...(newest ? { w: newest } : {}),
              };
          return page(
            records,
            JSON.stringify(after),
            "partial",
            `Read Slack search since ${new Date(start * 1000).toISOString()} (channels, DMs, group DMs, bots); ${next ? "more pages pending" : "caught up"}; threads and links not opened`,
          );
        };
        // Over the byte budget, later pages are dropped first; they are read again next pass.
        const fits = (p: ReturnType<typeof build>) =>
          Buffer.byteLength(JSON.stringify(p)) <= (request.maxBytes ?? 262_144);
        let output = build(pages);
        while (!fits(output) && pages.length > 1) {
          pages.pop();
          output = build(pages);
        }
        if (!fits(output))
          return page([], request.cursor ?? null, "partial", "Slack page byte budget reached");
        return output;
      } catch (error) {
        request.signal?.throwIfAborted();
        if (!source.authorized)
          return page(
            [],
            request.cursor ?? null,
            "disabled",
            "Slack disconnected during read; no records imported",
          );
        return page(
          [],
          request.cursor ?? null,
          "partial",
          `Slack connector search failed; checkpoint retained (${error instanceof Error ? error.message : "unknown"})`,
        );
      }
    },
  };
  return source;
}
