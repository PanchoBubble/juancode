import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import { z } from "zod";
import { sourceKindSchema } from "./assistant-types.ts";

const id = z
  .string()
  .min(1)
  .max(512)
  .refine((value) => value.trim().length > 0, "Empty identifier");
const instant = z.string().datetime();
const sourceKind = sourceKindSchema;
const sourceUri = z
  .string()
  .max(2048)
  .url()
  .refine((value) => {
    try {
      const url = new URL(value);
      return (
        (url.protocol === "https:" ||
          url.protocol === "juancode:" ||
          (url.protocol === "file:" && !url.host && url.pathname.startsWith("/"))) &&
        !url.username &&
        !url.password &&
        !/\s/.test(value)
      );
    } catch {
      return false;
    }
  }, "Source links must be credential-free HTTPS, juancode or local file URLs");

// Source text is untrusted evidence; adapters have no execution or send capability.
export const SourceRecordSchema = z
  .object({
    version: z.literal(1),
    sourceKind,
    accountId: id,
    externalId: id,
    revision: id,
    threadId: id,
    authorId: id,
    occurredAt: instant,
    fetchedAt: instant,
    uri: sourceUri,
    text: z.string().max(16_384),
    ownerAuthored: z.boolean(),
    /** Slack: a DM or group DM, or a message that tags the owner personally (not a user group). */
    addressesOwner: z.boolean().optional(),
    deleted: z.boolean().optional(),
  })
  .strict()
  .superRefine((record, context) => {
    if (Buffer.byteLength(JSON.stringify(record)) > 32_768) {
      context.addIssue({ code: "custom", message: "Source record exceeds 32 KiB" });
    }
    if (/^file:/i.test(record.uri) && record.sourceKind !== "call") {
      context.addIssue({ code: "custom", message: "Only call imports may reference local files" });
    }
    if (/^juancode:/i.test(record.uri) && record.sourceKind !== "beads") {
      context.addIssue({ code: "custom", message: "Only beads tickets may use juancode links" });
    }
    if (record.deleted && record.text !== "") {
      context.addIssue({ code: "custom", message: "Deleted records must have empty text" });
    }
  });
export type SourceRecord = z.infer<typeof SourceRecordSchema>;

export const CoverageSchema = z
  .object({
    version: z.literal(1),
    sourceKind,
    accountId: id,
    scope: id,
    status: z.enum([
      "fixture",
      "ok",
      "partial",
      "stale",
      "unavailable",
      "unauthorized",
      "disabled",
    ]),
    lastSuccessAt: instant.nullable(),
    coveredFrom: instant.nullable(),
    coveredTo: instant.nullable(),
    reason: z.string().min(1).max(2048).nullable(),
  })
  .strict()
  .superRefine((coverage, context) => {
    if (coverage.coveredFrom && coverage.coveredTo && coverage.coveredFrom > coverage.coveredTo) {
      context.addIssue({ code: "custom", message: "Coverage interval is reversed" });
    }
    if (["fixture", "ok"].includes(coverage.status) && !coverage.lastSuccessAt) {
      context.addIssue({ code: "custom", message: "Successful coverage requires lastSuccessAt" });
    }
    if (!["fixture", "ok"].includes(coverage.status) && !coverage.reason) {
      context.addIssue({ code: "custom", message: "Incomplete coverage requires a reason" });
    }
  });
export type Coverage = z.infer<typeof CoverageSchema>;

export const SourcePageSchema = z
  .object({
    version: z.literal(1),
    records: z.array(SourceRecordSchema).max(100),
    coverage: CoverageSchema,
    nextCursor: z.string().max(256).nullable(),
    // Trusted adapter scheduling metadata, never source/model content.
    retryAt: instant.optional(),
  })
  .strict();
export type SourcePage = z.infer<typeof SourcePageSchema>;

/** Provider delay bounded to the adapters' existing 1s–24h policy. */
export function sourceRetryAt(header: string | null, now: number): number {
  const value = header?.trim();
  const delay =
    value && /^\d+$/.test(value) ? Number(value) * 1000 : value ? Date.parse(value) - now : NaN;
  return now + Math.max(1000, Math.min(86_400_000, Number.isNaN(delay) ? 60_000 : delay));
}

export interface SourceReadRequest {
  cursor?: string;
  limit?: number;
  maxBytes?: number;
  signal?: AbortSignal;
}

/** Cursors resume within the same source snapshot; consumers upsert by sourceRecordKey. */
export interface ReadOnlySourceAdapter {
  readonly sourceKind: SourceRecord["sourceKind"];
  readonly accountId: string;
  readonly scope: string;
  includesRecord?(record: SourceRecord): boolean;
  readPage(request?: SourceReadRequest): Promise<SourcePage>;
}

/** Tuple encoding avoids collisions from separators inside provider IDs. */
export function sourceRecordKey(record: SourceRecord): string {
  return JSON.stringify([record.sourceKind, record.accountId, record.externalId, record.revision]);
}

export const SourceFixtureSchema = z
  .object({
    version: z.literal(1),
    coverage: CoverageSchema,
    records: z.array(SourceRecordSchema).max(1000),
  })
  .strict()
  .superRefine((fixture, context) => {
    if (
      ["unauthorized", "unavailable", "disabled"].includes(fixture.coverage.status) &&
      fixture.records.length
    ) {
      context.addIssue({ code: "custom", message: "Unavailable sources cannot return records" });
    }
    for (const record of fixture.records) {
      if (
        record.sourceKind !== fixture.coverage.sourceKind ||
        record.accountId !== fixture.coverage.accountId
      ) {
        context.addIssue({
          code: "custom",
          message: "Record does not belong to fixture account/source",
        });
      }
    }
  });

const requestSchema = z.object({
  cursor: z.string().max(256).optional(),
  limit: z.number().int().min(1).max(100).default(50),
  // Includes the page envelope; every valid record plus metadata fits.
  maxBytes: z.number().int().min(65_536).max(262_144).default(262_144),
});

/** Synthetic snapshots only: never reports live-account coverage, even for an empty fixture. */
export function createFixtureSourceAdapter(input: unknown): ReadOnlySourceAdapter {
  const fixture = SourceFixtureSchema.parse(input);
  if (fixture.coverage.status === "ok") {
    throw new Error("Fixture adapters cannot report live successful coverage");
  }
  const byKey = new Map<string, SourceRecord>();
  for (const record of fixture.records) {
    const key = sourceRecordKey(record);
    const previous = byKey.get(key);
    // Fetch time is observation metadata, not a new provider revision.
    if (
      previous &&
      JSON.stringify(previous) !== JSON.stringify({ ...record, fetchedAt: previous.fetchedAt })
    ) {
      throw new Error("Conflicting records share a source revision key");
    }
    if (!previous) byKey.set(key, record);
  }
  const records = [...byKey.values()];
  const snapshot = createHash("sha256").update(JSON.stringify(fixture)).digest("hex");
  return {
    sourceKind: fixture.coverage.sourceKind,
    accountId: fixture.coverage.accountId,
    scope: fixture.coverage.scope,
    async readPage(request = {}) {
      request.signal?.throwIfAborted();
      const options = requestSchema.parse(request);
      let start = 0;
      if (options.cursor !== undefined) {
        const match = /^([a-f0-9]{64}):(0|[1-9][0-9]*)$/.exec(options.cursor);
        if (!match || match[1] !== snapshot) throw new Error("Invalid or stale source cursor");
        start = Number(match[2]);
        if (!Number.isSafeInteger(start) || start > records.length)
          throw new Error("Invalid source cursor offset");
      }
      const partialCoverage: Coverage = {
        ...fixture.coverage,
        status: "partial",
        reason: "Synthetic fixture scan has more pages",
      };
      const page: SourceRecord[] = [];
      // Reserve both possible envelopes, including commas and the longest cursor.
      let bytes = Math.max(
        ...[fixture.coverage, partialCoverage].map((coverage) =>
          Buffer.byteLength(
            JSON.stringify({
              version: 1,
              records: [],
              coverage,
              nextCursor: `${snapshot}:${records.length}`,
            }),
          ),
        ),
      );
      for (const record of records.slice(start, start + options.limit)) {
        request.signal?.throwIfAborted();
        const size = Buffer.byteLength(JSON.stringify(record)) + (page.length ? 1 : 0);
        if (bytes + size > options.maxBytes) break;
        page.push(record);
        bytes += size;
      }
      const end = start + page.length;
      const nextCursor = end < records.length ? `${snapshot}:${end}` : null;
      const coverage: Coverage =
        nextCursor && ["fixture", "partial"].includes(fixture.coverage.status)
          ? partialCoverage
          : fixture.coverage;
      // Return a validated copy so callers cannot mutate the adapter's next page.
      return SourcePageSchema.parse({ version: 1, records: page, coverage, nextCursor });
    },
  };
}

export async function loadAssistantFixtureAdapters(): Promise<ReadOnlySourceAdapter[]> {
  return Promise.all(
    (["chat", "gmail", "slack", "call"] as const).map(async (kind) => {
      const content = await readFile(
        new URL(`../fixtures/assistant/${kind}.json`, import.meta.url),
        "utf8",
      );
      return createFixtureSourceAdapter(JSON.parse(content));
    }),
  );
}

/** Whole-UTC-day window around `now`, so it is stable all day (cursors and scope hashes survive). */
export function rollingWindow(now: string, pastDays: number, futureDays: number) {
  const day = 86_400_000;
  const start = Math.floor(Date.parse(now) / day) * day;
  return {
    from: new Date(start - pastDays * day).toISOString(),
    to: new Date(start + (futureDays + 1) * day).toISOString(),
  };
}
