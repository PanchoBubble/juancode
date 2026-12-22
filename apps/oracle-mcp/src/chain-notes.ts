// Chain notes (juancode-cmew follow-up): a running log per chain, so what you ask
// for while a swarm works is not lost and the agents can keep a summary you can read.
// Each chain gets an append-only JSONL file the native app reads directly and also
// appends your own notes to. Agents post and read through the HTTP API or the
// chain_note / chain_notes MCP tools.
//
// Nothing is ever deleted from the file: removing a note in the app appends
// {"at":…,"author":"you","op":"remove","note":"<noteKey>"} and undo appends the same line
// with "restore". Readers apply them in file order. Builds that predate this skip both
// lines (they have no text). JuancodeCore/ChainNotes.swift reads and writes the same format.
//
// shortcut: notes live in a sidecar-owned file, not in the daemon's chain book, so
// only clients on this machine see them; move them into the daemon (beside
// handoffs) if a remote client needs them.

import { createHash } from "node:crypto";
import { appendFile, mkdir, readFile } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";
import type { Chain } from "./native-events.ts";
import { readBook, type ChainDeps } from "./chains.ts";
import { resolveDispatchOrigin } from "./dispatch-origin.ts";

// "context" is the chain's shared context (what a new member reads first); "handoff" is
// what one session leaves the next. Older files hold only note|summary.
export const CHAIN_NOTE_KINDS = ["note", "summary", "context", "handoff"] as const;
export type ChainNoteKind = (typeof CHAIN_NOTE_KINDS)[number];

export const ATTACHMENT_KINDS = ["file", "ticket", "pr", "url", "image"] as const;
export interface ChainNoteAttachment {
  kind: (typeof ATTACHMENT_KINDS)[number];
  /** A path, ticket id, PR number or URL. */
  ref: string;
}

export interface ChainNote {
  at: number;
  /** "you" for the human, else the juancode session id that wrote it. */
  author: string;
  /** The writer's session title, when known. */
  authorName?: string;
  kind: ChainNoteKind;
  text: string;
  attachments?: ChainNoteAttachment[];
}

export const MAX_NOTE_CHARS = 8000;
const SAFE_ID = /^[A-Za-z0-9._-]+$/;

export function chainNotesDir(): string {
  return process.env.JUANCODE_CHAIN_NOTES_DIR || join(homedir(), ".juancode", "chain-notes");
}

/** The chain's file. The id comes from the daemon's book, but it still names a
 *  path, so anything that could climb out of the directory is refused. */
export function chainNotesPath(chainId: string, dir = chainNotesDir()): string {
  if (!SAFE_ID.test(chainId) || chainId.startsWith(".")) {
    throw new Error(`Unusable chain id "${chainId}".`);
  }
  return join(dir, `${chainId}.jsonl`);
}

export const chainKey = (c: Chain): string => c.id ?? c.slug;

export interface NoteTarget {
  /** A chain's id, slug or name. */
  chain?: string;
  /** Or a session in it: a juancode id, unique prefix, or the CLI's own session id. */
  fromSessionId?: string;
}

/** Which chain a note is for, and the writing session when one was named. */
export async function resolveNoteChain(
  deps: ChainDeps,
  target: NoteTarget,
  origin: typeof resolveDispatchOrigin = resolveDispatchOrigin,
): Promise<{ chain: Chain; sessionId: string | null }> {
  const book = await readBook(deps);
  const named = target.chain?.trim();
  const from = target.fromSessionId?.trim();
  // An empty fromSessionId must not fall back to "the busy Oracle" guess.
  const sessionId = from ? await origin(from, { sessions: deps.sessions }) : null;
  if (named) {
    const lower = named.toLowerCase();
    const chain =
      book.find((c) => c.id === named || c.slug === named) ??
      book.find((c) => (c.name ?? "").toLowerCase() === lower);
    if (!chain) throw new Error(`No chain "${named}".`);
    return { chain, sessionId };
  }
  if (!sessionId) throw new Error("Name the chain, or the session writing (fromSessionId).");
  const chain = book.find((c) =>
    c.members.some((m) => m.kind === "session" && m.ref === sessionId),
  );
  if (!chain) throw new Error(`Session ${sessionId.slice(0, 8)} is not in a chain.`);
  return { chain, sessionId };
}

export async function appendChainNote(
  chainId: string,
  note: Omit<ChainNote, "at"> & { at?: number },
  dir = chainNotesDir(),
): Promise<ChainNote> {
  const text = note.text.trim();
  if (!text) throw new Error("The note is empty.");
  if (text.length > MAX_NOTE_CHARS)
    throw new Error(`Notes are at most ${MAX_NOTE_CHARS} characters.`);
  const full: ChainNote = { ...note, text, at: note.at ?? Date.now() };
  await mkdir(dir, { recursive: true });
  // One write of one line with O_APPEND, so the app's own appends cannot interleave.
  await appendFile(chainNotesPath(chainId, dir), JSON.stringify(full) + "\n", "utf8");
  return full;
}

/** A note's id, derived from its content because lines carry none.
 *  Must match `ChainNote.id` in JuancodeCore/ChainNotes.swift. */
export const noteKey = (n: ChainNote): string =>
  createHash("sha256").update([n.at, n.author, n.kind, n.text].join("\n")).digest("hex");

/** Oldest first, without removed notes. A torn or foreign line is skipped, never fatal. */
export async function readChainNotes(chainId: string, dir = chainNotesDir()): Promise<ChainNote[]> {
  let raw: string;
  try {
    raw = await readFile(chainNotesPath(chainId, dir), "utf8");
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code === "ENOENT") return [];
    throw err;
  }
  const out: ChainNote[] = [];
  const removed = new Set<string>();
  for (const line of raw.split("\n")) {
    if (!line.trim()) continue;
    try {
      const n = JSON.parse(line) as ChainNote & { op?: string; note?: string };
      if (typeof n.text === "string" && typeof n.at === "number") out.push(n);
      else if (n.op === "remove" && n.note) removed.add(n.note);
      else if (n.op === "restore" && n.note) removed.delete(n.note);
    } catch {
      // skip
    }
  }
  return removed.size === 0 ? out : out.filter((n) => !removed.has(noteKey(n)));
}

/** The latest summary and the last `limit` other notes: what both bodies of GET show.
 *  With `kind`, only the last `limit` notes of that kind and no separate summary. */
function pickNotes(notes: ChainNote[], limit: number, kind?: ChainNoteKind) {
  if (kind) return { summary: null, tail: notes.filter((n) => n.kind === kind).slice(-limit) };
  return {
    summary: [...notes].reverse().find((n) => n.kind === "summary") ?? null,
    tail: notes.filter((n) => n.kind !== "summary").slice(-limit),
  };
}

/** The notes as an agent reads them: the latest summary, then the last `limit` notes. */
export function chainNotesText(
  chain: Chain,
  notes: ChainNote[],
  limit = 40,
  kind?: ChainNoteKind,
): string {
  const name = chain.name ?? chain.slug;
  const { summary, tail } = pickNotes(notes, limit, kind);
  if (!summary && tail.length === 0) return `No ${kind ? `${kind} ` : ""}notes on "${name}" yet.`;
  const who = (n: ChainNote) =>
    n.author === "you" ? "you" : (n.authorName ?? n.author.slice(0, 8));
  const stamp = (n: ChainNote) => new Date(n.at).toISOString().slice(0, 16).replace("T", " ");
  const tag = (n: ChainNote) => (n.kind === "note" ? "" : ` ${n.kind}`);
  const attached = (n: ChainNote) =>
    n.attachments?.length
      ? `\n  attached: ${n.attachments.map((a) => `${a.kind} ${a.ref}`).join(", ")}`
      : "";
  const parts = [`Notes on "${name}"${kind ? ` (${kind})` : ""}`];
  if (summary) parts.push(`Summary (${who(summary)}, ${stamp(summary)}):\n${summary.text}`);
  if (tail.length > 0)
    parts.push(
      tail.map((n) => `- [${stamp(n)} ${who(n)}${tag(n)}] ${n.text}${attached(n)}`).join("\n"),
    );
  return parts.join("\n\n");
}

/** Post a note: resolve the chain, stamp the writer, append. */
export async function postChainNote(
  deps: ChainDeps,
  input: NoteTarget & {
    text: string;
    kind?: ChainNoteKind;
    asHuman?: boolean;
    attachments?: ChainNoteAttachment[];
  },
  dir = chainNotesDir(),
): Promise<{ chain: Chain; note: ChainNote }> {
  const { chain, sessionId } = await resolveNoteChain(deps, input);
  const kind: ChainNoteKind = CHAIN_NOTE_KINDS.includes(input.kind!) ? input.kind! : "note";
  const attachments = (input.attachments ?? [])
    .filter((a) => ATTACHMENT_KINDS.includes(a?.kind) && typeof a.ref === "string" && a.ref.trim())
    .map((a) => ({ kind: a.kind, ref: a.ref.trim() }));
  let author = "you";
  let authorName: string | undefined;
  if (sessionId && !input.asHuman) {
    author = sessionId;
    const s = (await deps.sessions().catch(() => [])).find((x) => x.id === sessionId);
    if (s?.title) authorName = s.title;
  }
  const note = await appendChainNote(
    chainKey(chain),
    {
      author,
      kind,
      text: input.text,
      ...(authorName ? { authorName } : {}),
      ...(attachments.length ? { attachments } : {}),
    },
    dir,
  );
  return { chain, note };
}

/** Read a chain's notes as text, for agents. */
export async function chainNotesFor(
  deps: ChainDeps,
  target: NoteTarget,
  limit?: number,
  dir = chainNotesDir(),
  kind?: ChainNoteKind,
): Promise<string> {
  const { chain } = await resolveNoteChain(deps, target);
  return chainNotesText(chain, await readChainNotes(chainKey(chain), dir), limit, kind);
}

/** The chain's name and brief as text, for agents. */
export async function chainBriefFor(deps: ChainDeps, target: NoteTarget): Promise<string> {
  const { chain } = await resolveNoteChain(deps, target);
  const name = chain.name ?? chain.slug;
  return chain.brief ? `${name}\n\n${chain.brief}` : `${name}\n\n(no brief set)`;
}

/** The same notes as JSON, for scripts: {chain, name, summary, notes[]}. */
export async function chainNotesJson(
  deps: ChainDeps,
  target: NoteTarget,
  limit = 40,
  dir = chainNotesDir(),
  kind?: ChainNoteKind,
) {
  const { chain } = await resolveNoteChain(deps, target);
  const { summary, tail } = pickNotes(await readChainNotes(chainKey(chain), dir), limit, kind);
  return { chain: chainKey(chain), name: chain.name ?? chain.slug, summary, notes: tail };
}
