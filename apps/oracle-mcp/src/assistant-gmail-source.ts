import { createHash } from "node:crypto";
import { z } from "zod";
import {
  rollingWindow,
  SourcePageSchema,
  sourceRetryAt,
  SourceRecordSchema,
  type Coverage,
  type ReadOnlySourceAdapter,
  type SourceRecord,
} from "./assistant-sources.ts";
import type { AssistantStore } from "./assistant-store.ts";

export const GMAIL_READONLY_SCOPE = "https://www.googleapis.com/auth/gmail.readonly";
const identifier = z.string().regex(/^[a-zA-Z0-9_-]{1,128}$/);
const historyId = z.string().regex(/^\d{1,32}$/);
// Consent bounds must be exact at Gmail internalDate / JavaScript millisecond precision.
const timestamp = z
  .string()
  .datetime()
  .refine((value) => !/\.\d{4,}Z$/.test(value), {
    message: "Gmail time bounds support at most millisecond precision",
  });
const configSchema = z
  .object({
    accountId: z.string().email().max(254),
    labelIds: z.array(identifier).min(1).max(20),
    excludedLabelIds: z.array(identifier).max(20).default([]),
    // Both or neither; without them every read uses the last week, whole UTC days.
    from: timestamp.optional(),
    to: timestamp.optional(),
    readAndAnalyze: z.literal(true),
    synthetic: z.boolean(),
  })
  .strict()
  .refine(
    (c) => Boolean(c.from) === Boolean(c.to) && (!c.from || Date.parse(c.from) < Date.parse(c.to!)),
    "Invalid Gmail time window",
  );
export type GmailSourceConfig = z.input<typeof configSchema>;

/** Supplied by an approved credential owner; this module never discovers or refreshes credentials. */
export interface ApprovedGmailCredential {
  accountId: string;
  accessToken: string;
  scopes: string[];
  expiresAt: string;
}
export interface GmailSourceAccess {
  store: AssistantStore;
  credential?: (signal: AbortSignal) => Promise<ApprovedGmailCredential | null>;
  fetch?: typeof fetch;
  now?: () => string;
}
export interface GmailSource extends ReadOnlySourceAdapter {
  readonly authorized: boolean;
  disconnect(): void;
}
const cursorSchema = z
  .object({
    v: z.literal(1),
    s: z.string(),
    m: z.enum(["scan", "reconcile", "history"]),
    h: historyId,
    p: z.string().max(180).optional(),
    // Reconciliation advances by stable message ID, never a mutable row offset.
    after: identifier.optional(),
  })
  .strict();
type Cursor = z.infer<typeof cursorSchema>;
const messageSchema = z.object({
  id: identifier,
  threadId: identifier,
  historyId,
  internalDate: z.string().regex(/^\d{1,16}$/),
  labelIds: z.array(identifier).max(100).default([]),
  snippet: z.string().max(16_384).default(""),
  payload: z
    .object({
      headers: z
        .array(z.object({ name: z.string(), value: z.string() }))
        .max(200)
        .default([]),
    })
    .optional(),
});
const refSchema = z.object({ id: identifier });
const listSchema = z.object({
  messages: z.array(refSchema).max(1).default([]),
  nextPageToken: z.string().max(180).optional(),
});
const historySchema = z.object({
  historyId,
  nextPageToken: z.string().max(180).optional(),
  history: z
    .array(
      z.object({
        id: historyId,
        messages: z.array(refSchema).max(100).default([]),
        messagesAdded: z
          .array(z.object({ message: refSchema }))
          .max(100)
          .default([]),
        messagesDeleted: z
          .array(z.object({ message: refSchema }))
          .max(100)
          .default([]),
        labelsAdded: z
          .array(z.object({ message: refSchema }))
          .max(100)
          .default([]),
        labelsRemoved: z
          .array(z.object({ message: refSchema }))
          .max(100)
          .default([]),
      }),
    )
    .max(1)
    .default([]),
});
class ReadFailure extends Error {
  constructor(
    readonly status: Coverage["status"],
    reason: string,
    readonly code = 0,
  ) {
    super(reason);
  }
}

/** A bounded GET-only REST lane. Each pass reads one provider page, never attachments or full bodies.
 * snippet is a minimal excerpt; coverage explicitly discloses that limitation. */
export function createGmailSource(
  input: GmailSourceConfig,
  access: GmailSourceAccess,
): GmailSource {
  const config = configSchema.parse(input);
  const now = access.now ?? (() => new Date().toISOString());
  const scope = `gmail:${createHash("sha256")
    .update(
      JSON.stringify([
        config.accountId.toLowerCase(),
        [...config.labelIds].sort(),
        [...config.excludedLabelIds].sort(),
        ...(config.from ? [config.from, config.to] : []),
      ]),
    )
    .digest("hex")}`;
  const controller = new AbortController();
  // Service persists this deadline atomically with the returned page across restarts.
  let retryAt = 0;
  const previous = () =>
    access.store
      .coverage()
      .find(
        (c) => c.sourceKind === "gmail" && c.accountId === config.accountId && c.scope === scope,
      );
  const latest = () => {
    const map = new Map<string, SourceRecord>();
    for (const record of access.store.sources()) {
      if (
        record.sourceKind === "gmail" &&
        record.accountId === config.accountId &&
        record.revision.startsWith(`${scope.slice(6, 22)}:`)
      ) {
        const { contentHash: _contentHash, ...evidence } = record;
        map.set(record.externalId, SourceRecordSchema.parse(evidence));
      }
    }
    return map;
  };
  const encode = (cursor: Cursor) => {
    const text = JSON.stringify(cursorSchema.parse(cursor));
    if (text.length > 256)
      throw new ReadFailure("partial", "Gmail cursor exceeds supported bound; checkpoint retained");
    return text;
  };
  const source: GmailSource = {
    sourceKind: "gmail",
    accountId: config.accountId,
    scope,
    includesRecord: (record) => record.revision.startsWith(`${scope.slice(6, 22)}:`),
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
          limit: z.number().int().min(1).max(100).default(50),
          maxBytes: z.number().int().min(65_536).max(262_144).default(262_144),
        })
        .parse(request);
      const signal = AbortSignal.any([
        controller.signal,
        AbortSignal.timeout(15_000),
        ...(request.signal ? [request.signal] : []),
      ]);
      const fetchedAt = now();
      const window =
        config.from && config.to
          ? { from: config.from, to: config.to }
          : rollingWindow(fetchedAt, 7, 1);
      const fromMs = Date.parse(window.from);
      const toMs = Date.parse(window.to);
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
          ...(retryAt > Date.parse(fetchedAt) && status !== "disabled"
            ? { retryAt: new Date(retryAt).toISOString() }
            : {}),
          coverage: {
            version: 1,
            sourceKind: "gmail",
            accountId: config.accountId,
            scope,
            status,
            lastSuccessAt:
              records.length || status === "fixture"
                ? fetchedAt
                : (previous()?.lastSuccessAt ?? null),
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
          "Gmail disconnected; reads and analysis disabled. Local retention/purge is managed by the assistant service.",
        );
      if (!access.credential || !access.fetch)
        return unchanged(
          "unavailable",
          "Gmail not configured; provide an owner-approved account, read-only credential access and REST transport after model-processing consent",
        );
      if (Date.parse(fetchedAt) < retryAt)
        return unchanged(
          "partial",
          "Gmail rate limited; Retry-After has not elapsed; checkpoint retained",
        );
      try {
        const credential = await access.credential(signal);
        signal.throwIfAborted();
        if (
          !credential ||
          credential.accountId.toLowerCase() !== config.accountId.toLowerCase() ||
          credential.scopes.length !== 1 ||
          credential.scopes[0] !== GMAIL_READONLY_SCOPE ||
          !credential.accessToken ||
          /[\r\n]/.test(credential.accessToken) ||
          !Number.isFinite(Date.parse(credential.expiresAt)) ||
          Date.parse(credential.expiresAt) <= Date.parse(fetchedAt)
        )
          throw new ReadFailure(
            "unauthorized",
            "Approved Gmail read-only credential missing, expired or mismatched; renew through its approved owner",
          );
        let wireBytes = 0;
        let calls = 0;
        const get = async (path: string, params: Record<string, string | string[]> = {}) => {
          signal.throwIfAborted();
          if (Date.parse(credential.expiresAt) <= Date.parse(now()))
            throw new ReadFailure(
              "unauthorized",
              "Approved Gmail credential expired during read; checkpoint retained",
            );
          if (++calls > 203)
            throw new ReadFailure("partial", "Gmail request budget reached; checkpoint retained");
          const url = new URL(
            `https://gmail.googleapis.com/gmail/v1/users/${encodeURIComponent(config.accountId)}/${path}`,
          );
          Object.entries(params).forEach(([key, value]) =>
            (Array.isArray(value) ? value : [value]).forEach((part) =>
              url.searchParams.append(key, part),
            ),
          );
          const response = await access.fetch!(url, {
            method: "GET",
            redirect: "error",
            signal,
            headers: { Authorization: `Bearer ${credential.accessToken}` },
          });
          signal.throwIfAborted();
          if (!response.ok) {
            await response.body?.cancel();
            if (response.status === 429 || response.status === 403) {
              retryAt = sourceRetryAt(response.headers.get("retry-after"), Date.parse(now()));
            }
            throw new ReadFailure(
              response.status === 401
                ? "unauthorized"
                : response.status === 403
                  ? "unavailable"
                  : "partial",
              response.status === 401
                ? "Gmail permission revoked; renew approved read-only access"
                : response.status === 403
                  ? "Gmail scope/policy or quota denied; check approved access and retry later"
                  : response.status === 429
                    ? "Gmail rate limited; honor Retry-After; checkpoint retained"
                    : "Gmail read failed; checkpoint retained",
              response.status,
            );
          }
          const reader = response.body?.getReader();
          if (!reader)
            throw new ReadFailure("partial", "Empty Gmail response; checkpoint retained");
          const chunks: Uint8Array[] = [];
          try {
            for (;;) {
              const part = await reader.read();
              signal.throwIfAborted();
              if (part.done) break;
              wireBytes += part.value.length;
              if (wireBytes > options.maxBytes)
                throw new ReadFailure("partial", "Gmail byte budget reached; checkpoint retained");
              chunks.push(part.value);
            }
          } finally {
            await reader.cancel();
          }
          return JSON.parse(Buffer.concat(chunks).toString("utf8")) as unknown;
        };
        let cursor: Cursor;
        if (options.cursor) {
          cursor = cursorSchema.parse(JSON.parse(options.cursor));
          if (cursor.s !== scope.slice(6, 22))
            throw new ReadFailure("partial", "Gmail cursor belongs to a different scope");
        } else {
          const profile = z
            .object({ emailAddress: z.string().email(), historyId })
            .parse(await get("profile"));
          if (profile.emailAddress.toLowerCase() !== config.accountId.toLowerCase())
            throw new ReadFailure("unauthorized", "Gmail profile does not match approved account");
          cursor = { v: 1, s: scope.slice(6, 22), m: "scan", h: profile.historyId };
        }
        const retained = latest();
        const records: SourceRecord[] = [];
        const readMessage = async (id: string, revision: string) => {
          const old = retained.get(id);
          const tombstone = () => {
            if (old && !old.deleted)
              records.push({
                ...old,
                text: "",
                deleted: true,
                fetchedAt,
                revision: `${scope.slice(6, 22)}:removed:${revision}`,
              });
          };
          try {
            const inScope = (message: z.infer<typeof messageSchema>) => {
              if (message.id !== id)
                throw new ReadFailure("partial", "Gmail message identity mismatch");
              const date = Number(message.internalDate);
              return (
                config.labelIds.every((label) => message.labelIds.includes(label)) &&
                !config.excludedLabelIds.some((label) => message.labelIds.includes(label)) &&
                date >= fromMs &&
                date < toMs
              );
            };
            // History is mailbox-wide: inspect only IDs/labels/date before requesting any excerpt.
            const metadata = messageSchema.parse(
              await get(`messages/${id}`, {
                format: "metadata",
                fields: "id,threadId,historyId,internalDate,labelIds",
              }),
            );
            if (!inScope(metadata)) {
              tombstone();
              return;
            }
            // Full format supplies snippet; the field mask excludes body, raw and attachments.
            const message = messageSchema.parse(
              await get(`messages/${id}`, {
                format: "full",
                fields: "id,threadId,historyId,internalDate,labelIds,snippet,payload(headers)",
              }),
            );
            if (!inScope(message)) {
              tombstone();
              return;
            }
            const date = new Date(Number(message.internalDate)).toISOString();
            const from =
              message.payload?.headers.find((h) => h.name.toLowerCase() === "from")?.value ?? "";
            const author =
              /^(?:[^<>]*<)?([^<>\s]+@[^<>\s]+)>?$/.exec(from.trim())?.[1]?.toLowerCase() ??
              "unknown";
            records.push(
              SourceRecordSchema.parse({
                version: 1,
                sourceKind: "gmail",
                accountId: config.accountId,
                externalId: id,
                revision: `${scope.slice(6, 22)}:${message.historyId}`,
                threadId: message.threadId,
                authorId: author,
                ownerAuthored: author === config.accountId.toLowerCase(),
                occurredAt: date,
                fetchedAt,
                uri: `https://mail.google.com/mail/u/?authuser=${encodeURIComponent(config.accountId)}#all/${message.threadId}`,
                text: message.snippet,
              }),
            );
          } catch (error) {
            if (error instanceof ReadFailure && error.code === 404) tombstone();
            else throw error;
          }
        };
        let reason =
          "Gmail scoped metadata/snippet excerpts only; full bodies and attachments excluded; evidence links require live validation";
        if (cursor.m === "scan") {
          let result: z.infer<typeof listSchema>;
          try {
            result = listSchema.parse(
              await get("messages", {
                maxResults: "1",
                labelIds: config.labelIds,
                // Provider seconds are a coarse superset; inScope enforces exact edges before excerpt/persist.
                q: `after:${Math.floor(fromMs / 1000) - 1} before:${Math.ceil(toMs / 1000)}`,
                ...(cursor.p ? { pageToken: cursor.p } : {}),
              }),
            );
          } catch (error) {
            if (error instanceof ReadFailure && [400, 404].includes(error.code)) {
              return page(
                [],
                null,
                "partial",
                "Gmail list cursor expired; restart bounded scan; retained evidence requires reconciliation",
              );
            }
            throw error;
          }
          for (const message of result.messages) await readMessage(message.id, cursor.h);
          cursor = result.nextPageToken
            ? { ...cursor, p: result.nextPageToken }
            : { v: 1, s: cursor.s, m: "reconcile", h: cursor.h };
          reason = "Bounded Gmail resync in progress; historical coverage incomplete";
        } else if (cursor.m === "reconcile") {
          const ids = [...retained.keys()]
            .sort()
            .filter((id) => !cursor.after || id > cursor.after);
          const id = ids[0];
          if (id) await readMessage(id, cursor.h);
          cursor = id ? { ...cursor, after: id } : { v: 1, s: cursor.s, m: "history", h: cursor.h };
          reason = "Bounded Gmail retained-evidence reconciliation; catch-up history still pending";
        } else {
          let result: z.infer<typeof historySchema>;
          try {
            result = historySchema.parse(
              await get("history", {
                maxResults: "1",
                startHistoryId: cursor.h,
                ...(cursor.p ? { pageToken: cursor.p } : {}),
              }),
            );
          } catch (error) {
            if (error instanceof ReadFailure && error.code === 404)
              return page(
                [],
                null,
                "partial",
                "Gmail history expired; restart bounded resync and reconcile retained evidence",
              );
            throw error;
          }
          const changed = new Set<string>();
          for (const entry of result.history) {
            entry.messages.forEach((m) => changed.add(m.id));
            for (const events of [
              entry.messagesAdded,
              entry.messagesDeleted,
              entry.labelsAdded,
              entry.labelsRemoved,
            ])
              events.forEach((e) => changed.add(e.message.id));
          }
          if (changed.size > 100)
            return page(
              [],
              null,
              "partial",
              "Gmail history change exceeds bounded page size; restart scoped resync and reconciliation",
            );
          if (changed.size > options.limit)
            throw new ReadFailure(
              "partial",
              "Gmail history entry exceeds record limit; retry with larger limit",
            );
          for (const id of changed) await readMessage(id, result.historyId);
          cursor = result.nextPageToken
            ? { ...cursor, p: result.nextPageToken }
            : { v: 1, s: cursor.s, m: "history", h: result.historyId };
          if (result.nextPageToken)
            reason = "Gmail history catch-up has more pages; scoped coverage incomplete";
        }
        signal.throwIfAborted();
        // No claim of full mailbox coverage: excerpts, resync races and synthetic transport stay visible.
        const output = page(
          records,
          encode(cursor),
          config.synthetic ? "fixture" : "partial",
          config.synthetic ? `Synthetic Gmail transport; ${reason}` : reason,
        );
        if (Buffer.byteLength(JSON.stringify(output)) > options.maxBytes)
          throw new ReadFailure(
            "partial",
            "Normalized Gmail page exceeds byte budget; checkpoint retained",
          );
        return output;
      } catch (error) {
        request.signal?.throwIfAborted();
        if (!source.authorized)
          return unchanged("disabled", "Gmail disconnected during read; no page imported");
        return unchanged(
          error instanceof ReadFailure ? error.status : "partial",
          error instanceof ReadFailure
            ? error.message
            : "Gmail transport, credential or response unavailable; checkpoint retained; no provider content logged",
        );
      }
    },
  };
  return source;
}

/** Service registry calls this per bounded poll, then AssistantMemory.runPending for analysis.
 * Store owns the atomic page transaction; adapter holds no speculative durable cursor. */
export async function ingestGmailPage(
  source: GmailSource,
  store: AssistantStore,
  signal?: AbortSignal,
) {
  const cursor = store.sourceCursor("gmail", source.accountId, source.scope);
  const page = await source.readPage({ cursor: cursor || undefined, signal });
  signal?.throwIfAborted();
  if (!source.authorized && page.records.length)
    throw new Error("Gmail disconnected before commit");
  store.ingest({ sources: page.records, coverage: page.coverage, cursor: page.nextCursor ?? "" });
  return page;
}
