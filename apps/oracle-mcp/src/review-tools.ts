import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import { resolveDispatchOrigin } from "./dispatch-origin.ts";
import { nativeApiBase } from "./oracle.ts";
import { ok, tool } from "./tool-result.ts";

const file = z
  .object({
    path: z.string().min(1).max(1024),
    text: z.string().max(400_000).optional(),
    before: z.string().max(400_000).optional(),
    after: z.string().max(400_000).optional(),
  })
  .strict();
const source = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("workingTree") }).strict(),
  z.object({ kind: z.literal("patch"), patch: z.string().min(1).max(900_000) }).strict(),
  z.object({ kind: z.literal("files"), files: z.array(file).min(1).max(100) }).strict(),
]);
const id = z.string().uuid();

interface Review {
  id: string;
  sessionId: string;
  title: string;
  files: { path: string }[];
  feedback: string | null;
}

async function reviewRequest<T>(path: string, body?: unknown): Promise<T> {
  const response = await fetch(`${nativeApiBase()}/api/reviews${path}`, {
    method: body === undefined ? "GET" : "POST",
    headers: { "Content-Type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body),
    signal: AbortSignal.timeout(30_000),
  });
  if (!response.ok) throw new Error(`Review API ${response.status}: ${await response.text()}`);
  return (await response.json()) as T;
}

const openReview = (reviewId: string) =>
  reviewRequest<{ opened: boolean }>(`/${reviewId}/open`, {});

export function registerReviewTools(server: McpServer): void {
  server.registerTool(
    "oracle_review_create",
    {
      title: "Ask the owner to review something",
      description:
        "Save a snapshot of a working tree, a patch or plain text and open it in juancode's review UI for the owner's inline comments. Returns at once: the feedback arrives later as a message in the asking session, or waits for it to be reopened if it has stopped. A snapshot never changes, so ask for a new review after editing. Plain text and before/after files need no git repository.",
      inputSchema: {
        sessionId: z
          .string()
          .min(1)
          .describe(
            "Your own session id, which the feedback goes to: $CLAUDE_CODE_SESSION_ID in a Claude Code shell, $CODEX_THREAD_ID in Codex, or a juancode session id",
          ),
        title: z.string().min(1).max(500),
        source: source.describe(
          "workingTree: that session's checkout vs HEAD. patch: a unified diff, with `diff --git` headers when it has several files. files: display names with `text`, or `before` and `after`",
        ),
      },
    },
    tool(async ({ sessionId, title, source }) => {
      const origin = await resolveDispatchOrigin(sessionId);
      const review = await reviewRequest<Review>("", { sessionId: origin, title, source });
      const opened = await openReview(review.id).then(
        (r) => r.opened,
        () => false,
      );
      return ok(
        JSON.stringify({
          id: review.id,
          opened,
          ...(opened ? {} : { notice: "Saved, not shown. Try oracle_review_open later." }),
        }),
      );
    }),
  );
  server.registerTool(
    "oracle_review_open",
    {
      title: "Open a saved review",
      description: "Show a review made with oracle_review_create in juancode again.",
      inputSchema: { id },
    },
    tool(async ({ id }) => ok(JSON.stringify({ id, opened: (await openReview(id)).opened }))),
  );
  server.registerTool(
    "oracle_review_read",
    {
      title: "Read a review's feedback",
      description:
        "The feedback the owner has submitted on a review so far (null: none yet), and the files it covers. Does not wait for them.",
      inputSchema: { id },
      annotations: { readOnlyHint: true },
    },
    tool(async ({ id }) => {
      const { sessionId, title, files, feedback } = await reviewRequest<Review>(`/${id}`);
      return ok(
        JSON.stringify({ id, sessionId, title, files: files.map((f) => f.path), feedback }),
      );
    }),
  );
}
