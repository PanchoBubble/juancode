// The note_* MCP tools (juancode-29s.2): agents search, read, create and edit the owner's
// standalone notes. The daemon keeps them and refuses a write based on an old revision.
// Unrelated to chain_note / chain_notes, which append to and read one chain's log.

import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import {
  createNote,
  getNote,
  searchNotes,
  updateNote,
  type Note,
  type NoteFields,
  type NoteResult,
} from "./native-events.ts";
import { ok, tool, type ToolResult } from "./tool-result.ts";

const EXCERPT_CHARS = 200;

const ERROR_TEXT: Record<string, string> = {
  "note-not-found": "no note with that id; ids are exact, find them with note_search",
  "note-chain-not-found": "no chain with that id or slug",
  "note-store-failed": "the daemon could not read or save it",
  "notes-unavailable": "the daemon is not reachable or does not keep notes",
  "note-timeout":
    "the daemon did not answer in time, so a write may or may not have landed; check with note_search or note_get before retrying",
  "note-connection-lost":
    "the connection to the daemon dropped before it answered, so a write may or may not have landed; check with note_search or note_get before retrying",
};

/** Throw what a refusal means, the current note included when the edit was stale. */
function expectOk(result: NoteResult): NoteResult {
  if (result.ok) return result;
  const code = result.error ?? "unknown";
  if (code === "note-conflict") {
    throw new Error(
      `note-conflict: the note changed after the revision you read, and nothing was written. Reconcile your edit with currentNote, then update at its revision.\n${JSON.stringify({ currentNote: result.currentNote ?? null }, null, 2)}`,
    );
  }
  if (code === "note-invalid") {
    throw new Error(`note-invalid: ${result.field ?? "a field"} is not acceptable.`);
  }
  throw new Error(`${code}: ${ERROR_TEXT[code] ?? "the daemon refused it"}.`);
}

function one(result: NoteResult): Note {
  const { note } = expectOk(result);
  if (!note) throw new Error("The daemon answered without a note.");
  return note;
}

function hit({ body, ...note }: Note) {
  const text = body.replace(/\s+/g, " ").trim();
  return {
    ...note,
    excerpt: text.length > EXCERPT_CHARS ? `${text.slice(0, EXCERPT_CHARS)}…` : text,
  };
}

const json = (value: unknown): ToolResult => ok(JSON.stringify(value, null, 2));

const id = z.string().min(1).describe("The note's exact id, from note_search");
const date = z.string().regex(/^\d{4}-\d{2}-\d{2}$/, "YYYY-MM-DD");
const title = z.string().describe("At most 500 bytes; may be empty if body is not");
const body = z.string().describe("Plain text or Markdown, at most 1 MiB");
const context = {
  targetDate: date
    .nullable()
    .optional()
    .describe("A day the note is for, YYYY-MM-DD. Not a reminder; nothing is scheduled"),
  projectCwd: z
    .string()
    .nullable()
    .optional()
    .describe("Absolute path of the project it is about. Context only; grants nothing"),
  beadsIssueId: z.string().nullable().optional().describe("One related beads issue id"),
  chainId: z.string().nullable().optional().describe("The one chain it belongs to, by id or slug"),
};

export function registerNoteTools(server: McpServer): void {
  server.registerTool(
    "note_search",
    {
      title: "Search the user's notes",
      description:
        "Find standalone notes by text (case-insensitive, title and body), state, chain or target date, most recently changed first. Returns compact hits with exact ids, revisions and a body excerpt, plus the total. Search before creating a note. If several hits could be the one meant, tell them apart by id with note_get or ask the user; never guess. Not a chain's notes log: that is chain_notes.",
      inputSchema: {
        query: z.string().optional().describe("Omit to list everything the filters allow"),
        state: z
          .enum(["active", "archived", "trashed", "all"])
          .optional()
          .describe("active by default"),
        chainId: z.string().optional().describe("Only notes in this chain, by id or slug"),
        targetDateFrom: date.optional().describe("Inclusive"),
        targetDateTo: date.optional().describe("Inclusive"),
        limit: z.number().int().min(1).max(100).optional().describe("Default 20"),
        offset: z.number().int().min(0).optional(),
      },
      annotations: { readOnlyHint: true },
    },
    tool(async (args) => {
      const found = expectOk(await searchNotes({ ...args, limit: args.limit ?? 20 }));
      return json({ total: found.total ?? 0, notes: (found.notes ?? []).map(hit) });
    }),
  );

  server.registerTool(
    "note_get",
    {
      title: "Read one note",
      description:
        "One standalone note in full, by exact id. Its revision is what note_update needs.",
      inputSchema: { id },
      annotations: { readOnlyHint: true },
    },
    tool(async (args) => json(one(await getNote(args.id)))),
  );

  server.registerTool(
    "note_create",
    {
      title: "Create a note",
      description:
        "Create a standalone note the user sees among their notes. Run note_search first: titles are not deduplicated, so creating twice makes two notes; to change an existing one use note_update. To log progress or a decision on a chain, use chain_note instead.",
      inputSchema: { title: title.optional(), body: body.optional(), ...context },
    },
    tool(async (args) =>
      json(
        one(
          await createNote({
            title: args.title ?? "",
            body: args.body ?? "",
            targetDate: args.targetDate ?? null,
            projectCwd: args.projectCwd ?? null,
            beadsIssueId: args.beadsIssueId ?? null,
            chainId: args.chainId ?? null,
          }),
        ),
      ),
    ),
  );

  server.registerTool(
    "note_update",
    {
      title: "Edit a note",
      description:
        "Change a standalone note by exact id, at the revision you last read. Omitted fields keep their value; an explicit null clears one. body replaces the whole body. state archives, trashes or restores it. If the note changed since that revision, nothing is written and the current note comes back: merge your edit into it yourself, so the user's changes are never overwritten.",
      inputSchema: {
        id,
        revision: z
          .number()
          .int()
          .min(1)
          .describe("The revision your edit is based on, from note_get or note_search"),
        title: title.optional(),
        body: body.optional(),
        ...context,
        state: z.enum(["active", "archived", "trashed"]).optional(),
      },
    },
    tool(async ({ id, revision, ...patch }) => {
      const now = one(await getNote(id));
      const keep = <K extends keyof NoteFields>(
        key: K,
        given: NoteFields[K] | undefined,
      ): NoteFields[K] => (given === undefined ? now[key] : given);
      // Sent at the caller's revision even when `now` is newer: the daemon then refuses
      // it, so fields filled from a row the caller never saw cannot land.
      return json(
        one(
          await updateNote(id, revision, {
            title: keep("title", patch.title),
            body: keep("body", patch.body),
            targetDate: keep("targetDate", patch.targetDate),
            projectCwd: keep("projectCwd", patch.projectCwd),
            beadsIssueId: keep("beadsIssueId", patch.beadsIssueId),
            chainId: keep("chainId", patch.chainId),
            state: keep("state", patch.state),
          }),
        ),
      );
    }),
  );
}
