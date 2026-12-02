import { createHash } from "node:crypto";
import { constants } from "node:fs";
import { open } from "node:fs/promises";
import { isAbsolute } from "node:path";
import { pathToFileURL } from "node:url";
import { z } from "zod";
import {
  CoverageSchema,
  SourcePageSchema,
  SourceRecordSchema,
  type Coverage,
  type ReadOnlySourceAdapter,
  type SourceReadRequest,
} from "./assistant-sources.ts";
import type { AssistantMemory } from "./assistant-memory.ts";

export const MAX_CALL_IMPORT_BYTES = 12_000;
const label = z.string().trim().min(1).max(256);
const instant = z.string().datetime();
const selectionSchema = z
  .object({
    selectedPath: z.string().max(2048).refine(isAbsolute),
    accountId: label,
    documentId: label,
    format: z.enum(["notes", "transcript"]),
    readAndAnalyze: z.literal(true),
    synthetic: z.boolean(),
    // Trusted owner selection metadata, never inferred from filenames or attendance.
    meetingId: label.optional(),
    occurredAt: instant.optional(),
    authorId: label.optional(),
    ownerAuthored: z.boolean().default(false),
  })
  .strict();
export type CallImportSelection = z.input<typeof selectionSchema>;
const transcriptSchema = z
  .object({
    meetingId: label,
    occurredAt: instant.optional(),
    participants: z.array(z.object({ id: label, name: label }).strict()).max(50),
    turns: z
      .array(
        z
          .object({
            speakerId: label.optional(),
            timestamp: z
              .string()
              .regex(/^\d{2,3}:[0-5]\d:[0-5]\d(?:\.\d{1,3})?$/)
              .optional(),
            text: z.string().trim().min(1).max(MAX_CALL_IMPORT_BYTES),
          })
          .strict(),
      )
      .min(1)
      .max(100),
  })
  .strict();
const hash = (value: string) => createHash("sha256").update(value).digest("hex");

export interface AuthorizedCallSource extends ReadOnlySourceAdapter {
  readonly authorized: boolean;
  revoke(): void;
}

/** Only call after deliberate owner selection and read/model-processing consent.
 * No directory traversal, provider discovery, grant persistence or background file watching. */
export function createAuthorizedCallSource(input: CallImportSelection): AuthorizedCallSource {
  const selection = selectionSchema.parse(input);
  let revoked = false;
  let lastSuccessAt: string | null = null;
  const scope = `document:${selection.documentId}`;
  const coverage = (status: Coverage["status"], reason: string): Coverage =>
    CoverageSchema.parse({
      version: 1,
      sourceKind: "call",
      accountId: selection.accountId,
      scope,
      status,
      lastSuccessAt,
      coveredFrom: null,
      coveredTo: null,
      reason,
    });
  return {
    sourceKind: "call",
    accountId: selection.accountId,
    scope,
    get authorized() {
      return !revoked;
    },
    revoke() {
      revoked = true;
    },
    async readPage(request: SourceReadRequest = {}) {
      request.signal?.throwIfAborted();
      if (request.cursor !== undefined)
        throw new Error("Local imports have no continuation cursor");
      if (
        request.limit !== undefined &&
        (!Number.isInteger(request.limit) || request.limit < 1 || request.limit > 100)
      )
        throw new Error("Invalid import limit");
      if (
        request.maxBytes !== undefined &&
        (!Number.isInteger(request.maxBytes) ||
          request.maxBytes < 65_536 ||
          request.maxBytes > 262_144)
      )
        throw new Error("Invalid import byte budget");
      const empty = (status: Coverage["status"], reason: string) =>
        SourcePageSchema.parse({
          version: 1,
          records: [],
          coverage: coverage(status, reason),
          nextCursor: null,
        });
      if (revoked)
        return empty("unauthorized", "Selected document access revoked; reselect to import");
      // O_NONBLOCK prevents a selected FIFO/device from hanging before regular-file validation.
      const file = await open(
        selection.selectedPath,
        constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK,
      ).catch(() => null);
      if (!file)
        return empty(
          "unauthorized",
          "Selected document cannot be opened; reselect to authorize access",
        );
      try {
        const before = await file.stat();
        if (!before.isFile())
          return empty(
            "unavailable",
            "Selection must be a regular document, not a symlink, directory or device",
          );
        if (before.size > MAX_CALL_IMPORT_BYTES)
          return empty("partial", "Selected document exceeds 12000 bytes; no content imported");
        const bytes = Buffer.alloc(MAX_CALL_IMPORT_BYTES + 1);
        let length = 0;
        while (length < bytes.length) {
          request.signal?.throwIfAborted();
          if (revoked) return empty("unauthorized", "Selected document access revoked during read");
          const read = await file.read(bytes, length, bytes.length - length, null);
          if (!read.bytesRead) break;
          length += read.bytesRead;
        }
        request.signal?.throwIfAborted();
        if (revoked) return empty("unauthorized", "Selected document access revoked during read");
        const after = await file.stat();
        if (revoked) return empty("unauthorized", "Selected document access revoked during read");
        if (length > MAX_CALL_IMPORT_BYTES)
          return empty("partial", "Selected document exceeds 12000 bytes; no content imported");
        if (
          before.size !== after.size ||
          before.mtimeMs !== after.mtimeMs ||
          before.ctimeMs !== after.ctimeMs
        )
          return empty("stale", "Selected document changed during read; retry deliberate import");
        let content: string;
        try {
          content = new TextDecoder("utf-8", { fatal: true }).decode(bytes.subarray(0, length));
        } catch {
          return empty("unavailable", "Selected document must contain UTF-8 text");
        }
        if (!content.trim() || content.includes("\0"))
          return empty("unavailable", "Selected document is empty or contains binary text");
        const fetchedAt = new Date().toISOString();
        let meetingId = selection.meetingId ?? selection.documentId;
        let occurredAt = selection.occurredAt;
        let body: string;
        let authorId = selection.authorId ?? "unknown";
        if (selection.format === "transcript") {
          const parsed = transcriptSchema.safeParse(
            (() => {
              try {
                return JSON.parse(content);
              } catch {
                return null;
              }
            })(),
          );
          if (!parsed.success)
            return empty(
              "unavailable",
              "Transcript must match the documented meeting/participants/turns JSON format",
            );
          const transcript = parsed.data;
          meetingId = selection.meetingId ?? transcript.meetingId;
          occurredAt ??= transcript.occurredAt;
          // A document containing multiple speakers cannot assert owner authorship.
          const speakers = new Set(transcript.turns.map((turn) => turn.speakerId));
          const soleSpeaker = [...speakers][0];
          authorId =
            speakers.size === 1 &&
            soleSpeaker &&
            transcript.participants.some((p) => p.id === soleSpeaker)
              ? soleSpeaker
              : "unknown";
          body =
            `Participants: ${JSON.stringify(transcript.participants)}\n` +
            transcript.turns
              .map(
                (turn, i) =>
                  `Turn ${i + 1} [${turn.timestamp ?? "time unknown"}] ${turn.speakerId && transcript.participants.some((p) => p.id === turn.speakerId) ? turn.speakerId : "speaker unknown"}: ${turn.text}`,
              )
              .join("\n");
        } else {
          body = content
            .split(/\r?\n/)
            .map((line, i) => `L${i + 1}: ${line}`)
            .join("\n");
        }
        const text = `Meeting: ${meetingId}\nDate: ${occurredAt ?? "unknown; import time is not meeting time"}\nAuthor: ${authorId}\n${body}`;
        const uri = pathToFileURL(selection.selectedPath);
        uri.hash = selection.format === "notes" ? "L1" : "turn=1";
        const record = SourceRecordSchema.safeParse({
          version: 1,
          sourceKind: "call",
          accountId: selection.accountId,
          externalId: selection.documentId,
          revision: hash(JSON.stringify([text, uri.href, selection.ownerAuthored])),
          threadId: meetingId,
          authorId,
          occurredAt: occurredAt ?? fetchedAt,
          fetchedAt,
          uri: uri.href,
          text,
          ownerAuthored:
            selection.format === "notes" &&
            selection.ownerAuthored &&
            !!selection.authorId &&
            !!occurredAt,
        });
        if (!record.success)
          return empty("partial", "Normalized document exceeds source bounds; no content imported");
        lastSuccessAt = fetchedAt;
        const page = SourcePageSchema.parse({
          version: 1,
          records: [record.data],
          nextCursor: null,
          coverage: coverage(
            selection.synthetic ? "fixture" : "partial",
            selection.synthetic
              ? "Deliberately selected synthetic document; no live source scanned"
              : "Only the selected document imported; no provider or directory scanned. Unknown metadata remains uncertain; file reopening supports document only, not editor offsets.",
          ),
        });
        if (Buffer.byteLength(JSON.stringify(page)) > (request.maxBytes ?? 262_144))
          return empty("partial", "Normalized document exceeds requested page budget");
        return page;
      } catch {
        request.signal?.throwIfAborted();
        return empty(
          revoked ? "unauthorized" : "stale",
          "Selected document read failed; no content imported; reselect or retry",
        );
      } finally {
        await file.close();
      }
    },
  };
}

/** Persists records, coverage and extraction queue atomically before automatic memory analysis. */
export async function importAuthorizedCallSource(
  source: AuthorizedCallSource,
  memory: AssistantMemory,
  signal?: AbortSignal,
) {
  const page = await source.readPage({ signal });
  signal?.throwIfAborted();
  if (!source.authorized && page.records.length)
    throw new Error("Selected document access revoked before import");
  await memory.ingest({ sources: page.records, coverage: page.coverage, cursor: "" });
  return page;
}

/** Provider availability is explicit; never equate deliberate document import with a provider scan. */
export function unavailableCallProvider(accountId: string, provider: string): Coverage {
  return CoverageSchema.parse({
    version: 1,
    sourceKind: "call",
    accountId,
    scope: provider,
    status: "unavailable",
    lastSuccessAt: null,
    coveredFrom: null,
    coveredTo: null,
    reason: `${provider} transcript access is unavailable; deliberately select an authorized local document to import`,
  });
}
