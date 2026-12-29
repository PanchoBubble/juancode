import { createHash } from "node:crypto";
import { z } from "zod";
import {
  rollingWindow,
  SourcePageSchema,
  sourceRetryAt,
  type Coverage,
  type ReadOnlySourceAdapter,
  type SourceRecord,
} from "./assistant-sources.ts";
import type { AssistantStore } from "./assistant-store.ts";

export const CALENDAR_READONLY_SCOPE = "https://www.googleapis.com/auth/calendar.events.readonly";
export const calendarSelectionSchema = z
  .object({
    accountId: z.string().email().max(254),
    calendarId: z
      .string()
      .min(1)
      .max(254)
      .regex(/^(?=.*[A-Za-z0-9])[A-Za-z0-9_@.+#-]+$/)
      .refine((id) => id !== "primary"),
    // Legacy fixed window: ignored by the connected source; without it every read uses
    // yesterday .. a week ahead at read time.
    from: z.string().datetime().optional(),
    to: z.string().datetime().optional(),
  })
  .strict()
  .refine(
    (s) => Boolean(s.from) === Boolean(s.to) && (!s.from || Date.parse(s.from) < Date.parse(s.to!)),
  );

const eventDate = z
  .object({
    date: z.string().date().optional(),
    dateTime: z.string().datetime({ offset: true }).optional(),
  })
  .refine((date) => Boolean(date.date) !== Boolean(date.dateTime));
const event = z.object({
  id: z.string().min(1).max(256),
  summary: z.string().max(2048).default("Untitled event"),
  description: z.string().max(32_768).default(""),
  htmlLink: z.string().max(2048).optional(),
  start: eventDate,
  end: eventDate,
  updated: z.string().datetime(),
  status: z.enum(["confirmed", "tentative"]).default("confirmed"),
});
const calendarPage = z.object({
  timeZone: z.string().max(64).default("UTC"),
  items: z.array(event).max(50).default([]),
  nextPageToken: z.string().min(1).max(2048).optional(),
});

export async function boundedSourceJson(response: Response, maxBytes: number): Promise<unknown> {
  const reader = response.body?.getReader();
  if (!reader) throw new Error("Empty provider response");
  const chunks: Uint8Array[] = [];
  let size = 0;
  try {
    for (;;) {
      const chunk = await reader.read();
      if (chunk.done) break;
      size += chunk.value.length;
      if (size > maxBytes) throw new Error("Provider response exceeded its byte limit");
      chunks.push(chunk.value);
    }
    return JSON.parse(Buffer.concat(chunks).toString("utf8")) as unknown;
  } finally {
    await reader.cancel();
  }
}

// Diagnostics only: Zod issue paths/codes or the error class, never provider payloads or tokens.
export function sourceErrorSummary(error: unknown): string {
  if (error instanceof z.ZodError)
    return error.issues
      .slice(0, 5)
      .map((issue) => `${issue.path.join(".") || "(root)"}:${issue.code}`)
      .join(", ");
  // JSON.parse messages quote the body, so only our own errors keep their message.
  if (error instanceof SyntaxError) return "invalid JSON";
  return error instanceof Error && error.name === "Error"
    ? error.message
    : error instanceof Error
      ? error.name
      : "unknown error";
}

type Credential = { accessToken: string; scopes: string[]; expiresAt: string };
const hash = (value: unknown) => createHash("sha256").update(JSON.stringify(value)).digest("hex");
const calendarUrl = "https://calendar.google.com/calendar/";
const eventLink = (link: string | undefined) => {
  if (!link) return calendarUrl;
  const url = URL.parse(link);
  return url?.origin === "https://calendar.google.com" && !url.username && !url.password
    ? url.href
    : calendarUrl;
};
const dateLabel = (date: z.infer<typeof eventDate>) => date.dateTime ?? date.date!;

/** Overlap with [from, to). An all-day date starts at midnight in the calendar's timezone, not UTC,
 * so dates are compared with the window edges' local dates. */
function inWindow(start: string, end: string, from: string, to: string, timeZone: string) {
  if (start.includes("T"))
    return Date.parse(start) < Date.parse(to) && Date.parse(end) > Date.parse(from);
  // en-CA formats as YYYY-MM-DD, so the strings compare as dates.
  const day = new Intl.DateTimeFormat("en-CA", {
    timeZone,
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
  });
  return start <= day.format(Date.parse(to) - 1) && end > day.format(Date.parse(from));
}

/** The owner's calendar is slim (a handful of meetings a day), so a long look-ahead is cheap. */
const CALENDAR_DAYS_AHEAD = 90;

export function createCalendarSource(
  input: z.input<typeof calendarSelectionSchema>,
  access: {
    store: AssistantStore;
    credential(signal: AbortSignal): Promise<Credential | null>;
    fetch?: typeof fetch;
    now?: () => string;
  },
): ReadOnlySourceAdapter {
  const selection = calendarSelectionSchema.parse(input);
  const sourceKind = "calendar" as const;
  const { accountId, calendarId } = selection;
  const scope = "calendar:" + hash(selection);
  const prefix = scope.slice(0, 25) + ":";
  const now = access.now ?? (() => new Date().toISOString());

  return {
    sourceKind,
    accountId,
    scope,
    includesRecord: (record) => record.externalId.startsWith(prefix),
    async readPage(request = {}) {
      const fetchedAt = now();
      const { from, to } =
        selection.from && selection.to
          ? { from: selection.from, to: selection.to }
          : rollingWindow(fetchedAt, 1, CALENDAR_DAYS_AHEAD);
      const signal = AbortSignal.any([
        AbortSignal.timeout(15_000),
        ...(request.signal ? [request.signal] : []),
      ]);
      const previous = access.store.coverage().find((row) => row.scope === scope);
      const coverage = (status: Coverage["status"], reason: string | null): Coverage => ({
        version: 1,
        sourceKind,
        accountId,
        scope,
        status,
        reason,
        lastSuccessAt: status === "ok" ? fetchedAt : (previous?.lastSuccessAt ?? null),
        coveredFrom: status === "ok" ? from : (previous?.coveredFrom ?? null),
        coveredTo: status === "ok" ? to : (previous?.coveredTo ?? null),
      });
      const failed = (status: Coverage["status"], reason: string, retryAt?: string) =>
        SourcePageSchema.parse({
          version: 1,
          records: [],
          coverage: coverage(status, reason),
          nextCursor: null,
          retryAt,
        });
      try {
        const credential = await access.credential(signal);
        signal.throwIfAborted();
        if (
          !credential ||
          credential.scopes.length !== 1 ||
          credential.scopes[0] !== CALENDAR_READONLY_SCOPE ||
          !credential.accessToken ||
          /\s/.test(credential.accessToken) ||
          !(Date.parse(credential.expiresAt) > Date.parse(fetchedAt))
        ) {
          return failed(
            "unauthorized",
            "Approved read-only Calendar credential is missing or expired",
          );
        }
        const limit = Math.min(50, request.limit ?? 50);
        const url = new URL(
          `https://www.googleapis.com/calendar/v3/calendars/${encodeURIComponent(calendarId)}/events`,
        );
        url.search = new URLSearchParams({
          timeMin: from,
          timeMax: to,
          singleEvents: "true",
          orderBy: "startTime",
          showDeleted: "false",
          maxResults: String(limit),
          ...(request.cursor ? { pageToken: request.cursor } : {}),
          fields:
            "timeZone,nextPageToken,items(id,summary,description,htmlLink,start,end,updated,status)",
        }).toString();
        const response = await (access.fetch ?? fetch)(url, {
          method: "GET",
          redirect: "error",
          signal,
          headers: { Authorization: `Bearer ${credential.accessToken}` },
        });
        if (!response.ok) {
          await response.body?.cancel();
          console.warn(`[assistant] Calendar read failed: HTTP ${response.status}`);
          if (response.status === 429)
            return failed(
              "partial",
              "Calendar rate limited",
              new Date(
                sourceRetryAt(response.headers.get("retry-after"), Date.parse(fetchedAt)),
              ).toISOString(),
            );
          return failed(
            response.status === 401 ? "unauthorized" : "unavailable",
            "Calendar read failed",
          );
        }
        const result = calendarPage.parse(
          await boundedSourceJson(response, request.maxBytes ?? 262_144),
        );
        // The window is the consent boundary: an event outside it is never stored.
        const records: SourceRecord[] = result.items.flatMap((item) => {
          const externalId = prefix + item.id;
          const start = dateLabel(item.start);
          const end = dateLabel(item.end);
          if (!inWindow(start, end, from, to, result.timeZone)) return [];
          return {
            version: 1,
            sourceKind,
            accountId,
            externalId,
            threadId: externalId,
            revision: item.updated + ":" + hash(item),
            authorId: calendarId,
            occurredAt: new Date(start).toISOString(),
            fetchedAt,
            uri: eventLink(item.htmlLink),
            text: `${item.summary}\n${start} to ${end}\n${item.description.slice(0, 1000)}`.trim(),
            ownerAuthored: false,
          };
        });
        if (new Set(records.map((record) => record.externalId)).size !== records.length)
          throw new Error("Duplicate Calendar event");
        // A sweep spans pages (and ticks): remember every event seen so only events Google no
        // longer returns are tombstoned, and only once the last page has been read.
        const seenKey = "calendar-seen:" + scope;
        const seen = new Set([
          ...(request.cursor
            ? (access.store.serviceState(seenKey, z.array(z.string())) ?? [])
            : []),
          ...records.map((record) => record.externalId),
        ]);
        access.store.putServiceState(seenKey, result.nextPageToken ? [...seen] : []);
        const retained = new Map<string, SourceRecord>();
        if (!result.nextPageToken) {
          for (const record of access.store.sources()) {
            if (
              record.sourceKind === sourceKind &&
              record.accountId === accountId &&
              record.externalId.startsWith(prefix) &&
              !seen.has(record.externalId)
            )
              retained.set(record.externalId, record);
          }
        }
        // At most 100 records per page: stale events beyond that are tombstoned on later polls.
        const stale = [...retained.values()].filter((prior) => !prior.deleted);
        const tombstones = stale.slice(0, Math.max(0, 100 - records.length));
        for (const prior of tombstones) {
          const { contentHash: _contentHash, ...record } = prior as SourceRecord & {
            contentHash?: string;
          };
          records.push({
            ...record,
            revision: fetchedAt + ":removed",
            fetchedAt,
            deleted: true,
            text: "",
          });
        }
        const page = SourcePageSchema.parse({
          version: 1,
          records,
          coverage: result.nextPageToken
            ? coverage("partial", "Calendar window read in progress")
            : tombstones.length < stale.length
              ? coverage("partial", "Calendar reconciliation in progress")
              : coverage("ok", null),
          nextCursor: result.nextPageToken ?? null,
        });
        if (Buffer.byteLength(JSON.stringify(page)) > (request.maxBytes ?? 262_144))
          return failed("partial", "Calendar evidence exceeded its byte limit");
        return page;
      } catch (error) {
        request.signal?.throwIfAborted();
        console.warn(`[assistant] Calendar read failed: ${sourceErrorSummary(error)}`);
        return failed("unavailable", "Calendar response unavailable or invalid");
      }
    },
  };
}
