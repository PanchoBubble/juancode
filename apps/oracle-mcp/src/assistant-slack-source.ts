import { createHash } from "node:crypto";
import { z } from "zod";
import {
  SourcePageSchema,
  sourceRetryAt,
  SourceRecordSchema,
  type Coverage,
  type ReadOnlySourceAdapter,
  type SourceRecord,
} from "./assistant-sources.ts";
import type { AssistantStore } from "./assistant-store.ts";

const id = z.string().regex(/^[A-Z][A-Z0-9]{1,31}$/);
const timestamp = z.string().regex(/^\d{10}\.\d{6}$/);
const timeBound = z
  .string()
  .datetime()
  .refine((value) => !/\.\d{4,}Z$/.test(value), {
    message: "Slack time bounds support at most millisecond precision",
  });
export const historyScopes = {
  public: "channels:history",
  private: "groups:history",
  im: "im:history",
  mpim: "mpim:history",
} as const;
const configSchema = z
  .object({
    workspaceId: id,
    ownerUserId: id,
    credentialBindingId: z.string().min(1).max(128),
    channels: z
      .array(z.object({ id, kind: z.enum(["public", "private", "im", "mpim"]) }).strict())
      .min(1)
      .max(50),
    from: timeBound,
    to: timeBound,
    readAndAnalyze: z.literal(true),
    synthetic: z.boolean(),
  })
  .strict()
  .refine((c) => Date.parse(c.from) < Date.parse(c.to), "Invalid Slack time window")
  .refine(
    (c) => new Set(c.channels.map((v) => v.id)).size === c.channels.length,
    "Duplicate Slack channel",
  );
export type SlackSourceConfig = z.input<typeof configSchema>;

/** Approved owner supplies rotation/refresh and accurate grants; no credential discovery here. */
export interface ApprovedSlackCredential {
  workspaceId: string;
  ownerUserId: string;
  credentialBindingId: string;
  accessToken: string;
  scopes: string[];
  expiresAt: string;
}
export interface SlackSourceAccess {
  store: AssistantStore;
  credential?: (signal: AbortSignal) => Promise<ApprovedSlackCredential | null>;
  fetch?: typeof fetch;
  /** Per-page read budget; the Claude-connector transport needs longer than REST. */
  timeoutMs?: number;
  now?: () => string;
}
export interface SlackSource extends ReadOnlySourceAdapter {
  readonly authorized: boolean;
  disconnect(): void;
}
const cursorSchema = z
  .object({
    v: z.literal(1),
    s: z.string().regex(/^[a-f0-9]{16}$/),
    c: z.number().int().min(0).max(49),
    m: z.enum(["history", "replies", "reconcile"]),
    p: z.string().min(1).max(128).optional(),
    t: timestamp.optional(),
    a: z.string().max(64).optional(),
    b: z.number().int().nonnegative().optional(),
  })
  .strict();
type Cursor = z.infer<typeof cursorSchema>;
const messageSchema = z.object({
  type: z.literal("message"),
  ts: timestamp,
  thread_ts: timestamp.optional(),
  user: id.optional(),
  bot_id: id.optional(),
  team: id.optional(),
  text: z.string().max(16_384).optional(),
  edited: z.object({ ts: timestamp }).optional(),
  subtype: z.string().optional(),
});
const historySchema = z.object({
  messages: z.array(messageSchema).max(100),
  has_more: z.boolean(),
  is_limited: z.boolean().optional(),
  response_metadata: z.object({ next_cursor: z.string().max(128).optional() }).optional(),
});
class ReadFailure extends Error {
  constructor(
    readonly status: Coverage["status"],
    reason: string,
    readonly code = "",
  ) {
    super(reason);
  }
}
const digest = (value: unknown) => createHash("sha256").update(JSON.stringify(value)).digest("hex");
const slackTime = (date: string) => (Date.parse(date) / 1000).toFixed(6);

/** Tags the owner personally: `<@U…>` or `<@U…|Name>`. User groups (`<@S…>`, `<!subteam^S…>`) do not count. */
export const tagsSlackUser = (text: string, userId: string) =>
  text.includes(`<@${userId}>`) || text.includes(`<@${userId}|`);

/** Fixed read-only REST methods, explicit channels only; transport is injected, never ambient fetch. */
export function createSlackSource(
  input: SlackSourceConfig,
  access: SlackSourceAccess,
): SlackSource {
  const config = configSchema.parse(input);
  const channels = [...config.channels].sort((a, b) => a.id.localeCompare(b.id));
  const now = access.now ?? (() => new Date().toISOString());
  const scope = `slack:${digest([config.workspaceId, config.ownerUserId, config.credentialBindingId, channels, Date.parse(config.from), Date.parse(config.to)])}`;
  const prefix = scope.slice(6, 22);
  const required = new Set(channels.map((c) => historyScopes[c.kind]));
  const controller = new AbortController();
  const initial = (): Cursor => ({ v: 1, s: prefix, c: 0, m: "history" });
  const encode = (cursor: Cursor) => {
    const encoded = JSON.stringify(cursorSchema.parse(cursor));
    // Reserve room for durable Retry-After without dropping the data checkpoint.
    if (encoded.length > (cursor.b ? 256 : 232))
      throw new ReadFailure(
        "partial",
        "Slack checkpoint exceeds supported bound; checkpoint retained",
      );
    return encoded;
  };
  const retained = () => {
    const map = new Map<string, SourceRecord>();
    for (const record of access.store.sources()) {
      if (
        record.sourceKind === "slack" &&
        record.accountId === config.workspaceId &&
        record.revision.startsWith(`${prefix}:`)
      ) {
        const { contentHash: _hash, ...evidence } = record;
        map.set(record.externalId, SourceRecordSchema.parse(evidence));
      }
    }
    return map;
  };
  const source: SlackSource = {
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
      const options = z
        .object({
          cursor: z.string().max(256).optional(),
          limit: z.number().int().min(1).max(100).default(15),
          maxBytes: z.number().int().min(65_536).max(262_144).default(262_144),
        })
        .parse(request);
      const signal = AbortSignal.any([
        controller.signal,
        AbortSignal.timeout(access.timeoutMs ?? 15_000),
        ...(request.signal ? [request.signal] : []),
      ]);
      const fetchedAt = now();
      const page = (
        records: SourceRecord[],
        cursor: string | null,
        status: Coverage["status"],
        reason: string,
        retryAt?: number,
      ) =>
        SourcePageSchema.parse({
          version: 1,
          records,
          nextCursor: cursor,
          ...(retryAt === undefined ? {} : { retryAt: new Date(retryAt).toISOString() }),
          coverage: {
            version: 1,
            sourceKind: "slack",
            accountId: config.workspaceId,
            scope,
            status,
            lastSuccessAt:
              ["fixture", "partial"].includes(status) && reason.startsWith("Read ")
                ? fetchedAt
                : (access.store
                    .coverage()
                    .find(
                      (c) =>
                        c.sourceKind === "slack" &&
                        c.accountId === config.workspaceId &&
                        c.scope === scope,
                    )?.lastSuccessAt ?? null),
            coveredFrom: null,
            coveredTo: null,
            reason,
          },
        });
      const unchanged = (status: Coverage["status"], reason: string) =>
        page([], options.cursor ?? null, status, reason);
      if (!source.authorized)
        return unchanged(
          "disabled",
          "Slack disconnected; reads/analysis disabled; service owns local purge/retention",
        );
      if (!access.credential || !access.fetch)
        return unchanged(
          "unavailable",
          "Slack unavailable: owner-approved credential access/transport and model-processing consent required",
        );
      let cursor = initial();
      let retryAt: number | undefined;
      try {
        if (options.cursor) cursor = cursorSchema.parse(JSON.parse(options.cursor));
        if (cursor.s !== prefix || !channels[cursor.c])
          throw new ReadFailure("partial", "Slack cursor belongs to a different scope");
        if (cursor.b && Date.parse(fetchedAt) < cursor.b)
          return page(
            [],
            options.cursor ?? null,
            "partial",
            "Slack rate limited; persisted Retry-After has not elapsed",
            cursor.b,
          );
        cursor = { ...cursor, b: undefined };
        encode(cursor);
        const approved = await access.credential(signal);
        // Rotation cannot change the token between its identity check and content reads.
        const credential = approved ? { ...approved, scopes: [...approved.scopes] } : null;
        signal.throwIfAborted();
        if (
          !credential ||
          credential.workspaceId !== config.workspaceId ||
          credential.ownerUserId !== config.ownerUserId ||
          credential.credentialBindingId !== config.credentialBindingId ||
          !credential.accessToken ||
          /\s/.test(credential.accessToken) ||
          !Number.isFinite(Date.parse(credential.expiresAt)) ||
          Date.parse(credential.expiresAt) <= Date.parse(fetchedAt) ||
          credential.scopes.length !== required.size ||
          new Set(credential.scopes).size !== required.size ||
          !credential.scopes.every((s) =>
            required.has(s as (typeof historyScopes)[keyof typeof historyScopes]),
          )
        ) {
          throw new ReadFailure(
            "unauthorized",
            "Slack approved user credential missing, expired, over-scoped or mismatched; renew through approved owner",
          );
        }
        let bytes = 0;
        let calls = 0;
        const read = async (
          method:
            | "auth.test"
            | "conversations.history"
            | "conversations.replies"
            | "chat.getPermalink",
          params: Record<string, string> = {},
        ) => {
          signal.throwIfAborted();
          if (Date.parse(credential.expiresAt) <= Date.parse(now()))
            throw new ReadFailure(
              "unauthorized",
              "Slack credential expired during read; checkpoint retained",
            );
          if (method !== "auth.test" && !channels.some((c) => c.id === params.channel))
            throw new ReadFailure("unauthorized", "Slack channel outside allowlist");
          if (++calls > 102)
            throw new ReadFailure("partial", "Slack request budget reached; checkpoint retained");
          const url = new URL(`https://slack.com/api/${method}`);
          Object.entries(params).forEach(([key, value]) => url.searchParams.set(key, value));
          const response = await access.fetch!(url, {
            // auth.test is an identity read; Slack documents POST for this fixed method.
            method: method === "auth.test" ? "POST" : "GET",
            redirect: "error",
            signal,
            headers: { Authorization: `Bearer ${credential.accessToken}` },
          });
          signal.throwIfAborted();
          if (!response.ok) {
            await response.body?.cancel();
            if (response.status === 429) {
              retryAt = sourceRetryAt(response.headers.get("retry-after"), Date.parse(now()));
            }
            throw new ReadFailure(
              response.status === 401
                ? "unauthorized"
                : response.status === 403
                  ? "unavailable"
                  : "partial",
              response.status === 429
                ? "Slack rate limited; honor persisted Retry-After"
                : "Slack HTTP read denied/failed; checkpoint retained",
            );
          }
          const reader = response.body?.getReader();
          if (!reader)
            throw new ReadFailure("partial", "Empty Slack response; checkpoint retained");
          const chunks: Uint8Array[] = [];
          try {
            for (;;) {
              const part = await reader.read();
              signal.throwIfAborted();
              if (part.done) break;
              bytes += part.value.length;
              if (bytes > options.maxBytes)
                throw new ReadFailure(
                  "partial",
                  "Slack response byte budget reached; checkpoint retained",
                );
              chunks.push(part.value);
            }
          } finally {
            await reader.cancel();
          }
          const data: unknown = JSON.parse(Buffer.concat(chunks).toString("utf8"));
          const envelope = z.object({ ok: z.boolean(), error: z.string().optional() }).parse(data);
          if (!envelope.ok) {
            const code = envelope.error ?? "unknown";
            if (code === "ratelimited") retryAt = Date.parse(now()) + 60_000;
            throw new ReadFailure(
              [
                "invalid_auth",
                "token_revoked",
                "token_expired",
                "account_inactive",
                "not_authed",
              ].includes(code)
                ? "unauthorized"
                : [
                      "missing_scope",
                      "channel_not_found",
                      "not_in_channel",
                      "access_denied",
                    ].includes(code)
                  ? "unavailable"
                  : "partial",
              code === "invalid_cursor"
                ? "Slack cursor expired; restart bounded scan; no deletion inferred"
                : "Slack permission or read unavailable; no deletion inferred; checkpoint retained",
              code,
            );
          }
          return data;
        };
        const identity = z
          .object({ team_id: id, user_id: id, bot_id: z.string().optional() })
          .parse(await read("auth.test"));
        if (
          identity.team_id !== config.workspaceId ||
          identity.user_id !== config.ownerUserId ||
          identity.bot_id
        )
          throw new ReadFailure(
            "unauthorized",
            "Slack token identity does not match approved workspace/owner user",
          );
        const channel = channels[cursor.c]!.id;
        const old = retained();
        const records: SourceRecord[] = [];
        const normalize = async (message: z.infer<typeof messageSchema>, thread?: string) => {
          const date = new Date(Number(message.ts) * 1000).toISOString();
          if (
            Date.parse(date) < Date.parse(config.from) ||
            Date.parse(date) >= Date.parse(config.to)
          )
            return;
          if (thread && (message.thread_ts ?? message.ts) !== thread)
            throw new ReadFailure("partial", "Slack reply belongs to a different thread");
          if (
            message.text === undefined ||
            (!message.user && !message.bot_id) ||
            ["message_deleted", "message_changed"].includes(message.subtype ?? "")
          )
            return;
          const externalId = `${channel}:${message.ts}`;
          const prior = old.get(externalId);
          const authorId = `${message.team ?? config.workspaceId}:${message.user ?? message.bot_id}`;
          const threadId = `${channel}:${message.thread_ts ?? message.ts}`;
          const hash = digest([message.text, authorId, threadId, message.edited?.ts ?? message.ts]);
          const revision =
            prior && !prior.deleted && prior.revision.split(":")[1] === hash
              ? prior.revision
              : `${prefix}:${hash}${prior ? `:${digest(prior.revision).slice(0, 16)}` : ""}`;
          const link = z
            .object({ channel: id, permalink: z.string().url() })
            .parse(await read("chat.getPermalink", { channel, message_ts: message.ts }));
          const url = new URL(link.permalink);
          if (
            link.channel !== channel ||
            url.protocol !== "https:" ||
            !url.hostname.endsWith(".slack.com") ||
            url.username ||
            url.password ||
            url.pathname !== `/archives/${channel}/p${message.ts.replace(".", "")}`
          )
            throw new ReadFailure("partial", "Slack evidence permalink identity mismatch");
          records.push(
            SourceRecordSchema.parse({
              version: 1,
              sourceKind: "slack",
              accountId: config.workspaceId,
              externalId,
              revision,
              threadId,
              authorId,
              occurredAt: date,
              fetchedAt,
              uri: link.permalink,
              text: message.text,
              ownerAuthored:
                message.user === config.ownerUserId &&
                (!message.team || message.team === config.workspaceId),
              addressesOwner:
                ["im", "mpim"].includes(channels.find((c) => c.id === channel)!.kind) ||
                tagsSlackUser(message.text, config.ownerUserId),
            }),
          );
        };
        const bounds = {
          channel,
          oldest: slackTime(config.from),
          latest: slackTime(config.to),
          inclusive: "true",
          limit: String(Math.min(options.limit, 15)),
          ...(cursor.p ? { cursor: cursor.p } : {}),
        };
        const nextChannel = (): Cursor => ({
          v: 1,
          s: prefix,
          c: (cursor.c + 1) % channels.length,
          m: "history",
        });
        if (cursor.m === "reconcile") {
          const target = [...old.values()]
            .filter(
              (r) =>
                !r.deleted &&
                r.externalId.startsWith(`${channel}:`) &&
                (!cursor.a || r.externalId > cursor.a),
            )
            .sort((a, b) => a.externalId.localeCompare(b.externalId))[0];
          if (!target) cursor = nextChannel();
          else {
            const ts = timestamp.parse(target.externalId.split(":")[1]);
            const root = timestamp.parse(target.threadId.split(":")[1]);
            const result = historySchema.parse(
              await read(root === ts ? "conversations.history" : "conversations.replies", {
                channel,
                oldest: ts,
                latest: ts,
                inclusive: "true",
                limit: "1",
                ...(root !== ts ? { ts: root } : {}),
              }),
            );
            if (result.has_more || result.response_metadata?.next_cursor || result.is_limited)
              throw new ReadFailure(
                "partial",
                "Slack exact reconciliation incomplete/retention limited; no deletion inferred",
              );
            if (result.messages.some((m) => m.ts !== ts && !(root !== ts && m.ts === root)))
              throw new ReadFailure(
                "partial",
                "Slack exact-message response outside requested bounds; no deletion inferred",
              );
            const found = result.messages.find((m) => m.ts === ts);
            if (found) await normalize(found, root);
            else
              records.push({
                ...target,
                deleted: true,
                text: "",
                fetchedAt,
                revision: `${prefix}:removed:${digest([target.revision, fetchedAt])}`,
              });
            cursor = { ...cursor, a: target.externalId };
          }
        } else {
          const threads = [
            ...new Set(
              [...old.values()]
                .filter((r) => !r.deleted && r.externalId.startsWith(`${channel}:`))
                .map((r) => r.threadId.split(":")[1]!),
            ),
          ].sort();
          const thread =
            cursor.m === "replies"
              ? (cursor.t ?? threads.find((t) => !cursor.a || t > cursor.a))
              : undefined;
          if (cursor.m === "replies" && !thread)
            cursor = { v: 1, s: prefix, c: cursor.c, m: "reconcile" };
          else {
            const result = historySchema.parse(
              await read(thread ? "conversations.replies" : "conversations.history", {
                ...bounds,
                ...(thread ? { ts: thread } : {}),
              }),
            );
            if (result.messages.length > options.limit)
              throw new ReadFailure("partial", "Slack record budget reached; checkpoint retained");
            const next = result.response_metadata?.next_cursor || undefined;
            if ((result.has_more && !next) || (next && next === cursor.p))
              throw new ReadFailure(
                "partial",
                "Slack pagination incomplete/repeated cursor; checkpoint retained; no deletion inferred",
              );
            for (const message of result.messages) await normalize(message, thread);
            if (result.is_limited)
              throw new ReadFailure(
                "partial",
                "Slack retention limits prevent reconciliation; checkpoint retained",
              );
            cursor = next
              ? { ...cursor, p: next, ...(thread ? { t: thread } : {}) }
              : thread
                ? { v: 1, s: prefix, c: cursor.c, m: "replies", a: thread }
                : { v: 1, s: prefix, c: cursor.c, m: "replies" };
          }
        }
        signal.throwIfAborted();
        const output = page(
          records,
          encode(cursor),
          config.synthetic ? "fixture" : "partial",
          `Read ${channel}; ${config.synthetic ? "synthetic transport only; " : ""}bounded history/replies and retained-message reconciliation in progress; older/unseen threads, retention gaps, files and Events deletion stream not covered; links require live validation`,
        );
        if (Buffer.byteLength(JSON.stringify(output)) > options.maxBytes)
          throw new ReadFailure(
            "partial",
            "Slack normalized byte budget reached; checkpoint retained",
          );
        return output;
      } catch (error) {
        request.signal?.throwIfAborted();
        if (!source.authorized)
          return unchanged("disabled", "Slack disconnected during read; no records imported");
        if (retryAt)
          return page(
            [],
            encode({ ...cursor, b: retryAt }),
            "partial",
            "Slack rate limited; honor persisted Retry-After; data checkpoint retained",
            retryAt,
          );
        if (error instanceof ReadFailure && error.code === "invalid_cursor")
          return page([], null, "partial", error.message);
        return unchanged(
          error instanceof ReadFailure ? error.status : "partial",
          error instanceof ReadFailure
            ? error.message
            : "Slack credential/transport/response failed; checkpoint retained; no provider content logged",
        );
      }
    },
  };
  return source;
}

/** .10 registry supplies approved access; run AssistantMemory.runPending after this atomic commit. */
export async function ingestSlackPage(
  source: SlackSource,
  store: AssistantStore,
  signal?: AbortSignal,
) {
  const cursor = store.sourceCursor("slack", source.accountId, source.scope);
  const page = await source.readPage({ cursor: cursor || undefined, signal });
  signal?.throwIfAborted();
  if (!source.authorized && page.records.length)
    throw new Error("Slack disconnected before commit");
  store.ingest({ sources: page.records, coverage: page.coverage, cursor: page.nextCursor ?? "" });
  return page;
}
