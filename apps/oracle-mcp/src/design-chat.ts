// The design chat (juancode-r9e3.4, .6; docs/live-design-editing.md "Centrepiece"): one log
// per design doc of the owner's turns, the agent's replies and its edits. A pin is a draft
// here until Send makes it a plain core comment + region entry, so OpenPencil and
// design_comments keep working and agents never see half-written direction.
//
// Log: ~/.juancode/design-chat/<sha1 of abs path>.jsonl, append-only; a changed entry is
// appended again with the same id and the last copy wins. Not in git: it holds session ids.

import { createHash } from "node:crypto";
import { appendFile, mkdir, readFile, stat } from "node:fs/promises";
import { homedir, userInfo } from "node:os";
import { dirname, join, resolve } from "node:path";
import { onDesignEvent, publishDesignEvent, type DesignEvent } from "./design-events.ts";
import {
  addFrameComments,
  answerComments,
  callDesignTool,
  frameName,
  layersInFrame,
  listDocComments,
  listFrames,
  type Region,
} from "./design.ts";

export type PinState = "draft" | "open" | "addressed" | "question";

export type ChatPin = {
  key: string;
  frameId: string;
  /** The frame's name when the pin was dropped: an agent that rebuilds the frame gives it
   *  a new id, and Send finds it again by this name. */
  frameName?: string;
  region: Region;
  nodeIds: string[];
  text: string;
  commentId?: string;
  /** A follow-up on an earlier pin: Send replies on its thread and reopens it, no new comment. */
  quote?: boolean;
};

export type OwnerEntry = {
  kind: "owner";
  id: string;
  turn?: number;
  at: number;
  text: string;
  to?: string;
  state: "draft" | "sending" | "delivered" | "failed";
  reason?: string;
  pins: ChatPin[];
};

export type AgentEntry = {
  kind: "agent";
  id: string;
  turn: number;
  at: number;
  sessionId?: string;
  text: string;
  pins: { commentId: string; status: "addressed" | "question"; note?: string }[];
};

export type EditEntry = {
  kind: "edit";
  id: string;
  turn?: number;
  at: number;
  sessionId: string;
  frames: string[];
  nodes: DesignEvent["nodes"];
  tool: string;
  summary: string;
  pins: string[];
  /** Linked by touched layers, not by the agent naming the pin. */
  likely?: boolean;
  count: number;
};

export type ChatEntry = OwnerEntry | AgentEntry | EditEntry;

export class ChatError extends Error {}

const chatDir = () =>
  process.env.JUANCODE_DESIGN_CHAT_DIR || join(homedir(), ".juancode", "design-chat");
const logFile = (abs: string) =>
  join(chatDir(), `${createHash("sha1").update(abs).digest("hex")}.jsonl`);

/** Per-doc op chain for the log, so two Sends of one draft cannot both create comments. */
const locks = new Map<string, Promise<unknown>>();
function locked<T>(abs: string, op: () => Promise<T>): Promise<T> {
  const run = (locks.get(abs) ?? Promise.resolve()).then(op, op);
  locks.set(
    abs,
    run.catch(() => undefined),
  );
  return run;
}

async function readLog(abs: string): Promise<ChatEntry[]> {
  let raw = "";
  try {
    raw = await readFile(logFile(abs), "utf8");
  } catch {
    return [];
  }
  const byId = new Map<string, ChatEntry>();
  for (const line of raw.split("\n")) {
    if (!line.trim()) continue;
    try {
      const e = JSON.parse(line) as ChatEntry;
      // Take the position of the first send. Delivery updates and retries keep it.
      if (e.kind === "owner" && e.state !== "draft") {
        const previous = byId.get(e.id);
        if (previous?.kind === "owner" && previous.state === "draft") byId.delete(e.id);
      }
      byId.set(e.id, e);
    } catch {
      // a torn last line from a crash: skip it
    }
  }
  return [...byId.values()];
}

async function write(abs: string, e: ChatEntry): Promise<void> {
  await mkdir(chatDir(), { recursive: true });
  await appendFile(logFile(abs), JSON.stringify(e) + "\n");
}

const newId = () => `${Date.now().toString(36)}${Math.random().toString(36).slice(2, 8)}`;
const chatEvent = (abs: string) =>
  publishDesignEvent({ kind: "chat", path: abs, frames: [], nodes: [], at: Date.now() });

/** The log with each owner pin's derived state. */
export type OwnerView = Omit<OwnerEntry, "pins"> & { pins: (ChatPin & { state: PinState })[] };
export type ChatView = OwnerView | AgentEntry | EditEntry;

/** The first agent edit's session in the doc's log. Reads the log only, never opens the .fig
 *  (getChat's pin states cost a full parse), and parses just the first edit line: logs reach
 *  tens of MB and the Designs list calls this per doc on the event loop. */
export async function lastEditSession(path: string): Promise<string | undefined> {
  const file = logFile(resolve(path));
  let raw = "";
  let size: number;
  try {
    size = (await stat(file)).size;
    const hit = editSessionCache.get(file);
    if (hit?.size === size) return hit.session; // append-only: same size, same answer
    raw = await readFile(file, "utf8");
  } catch {
    return undefined;
  }
  const session = firstEditSession(raw);
  editSessionCache.set(file, { size, session });
  return session;
}

const editSessionCache = new Map<string, { size: number; session: string | undefined }>();

function firstEditSession(raw: string): string | undefined {
  const mark = '"kind":"edit"';
  for (let at = raw.indexOf(mark); at >= 0; at = raw.indexOf(mark, at + 1)) {
    const start = raw.lastIndexOf("\n", at) + 1;
    const end = raw.indexOf("\n", at);
    try {
      const e = JSON.parse(raw.slice(start, end < 0 ? undefined : end)) as ChatEntry;
      if (e.kind === "edit" && e.sessionId) return e.sessionId;
    } catch {
      // a torn line, or the mark inside another field: keep looking
    }
  }
  return undefined;
}

export async function getChat(path: string): Promise<ChatView[]> {
  const abs = resolve(path);
  const entries = await readLog(abs);
  const sent = entries.some((e) => e.kind === "owner" && e.state !== "draft");
  const comments = sent ? await listDocComments(abs).catch(() => []) : [];
  const resolved = new Map(comments.map((c) => [c.id, c.resolved]));
  // The agent's last word on each pin; a later follow-up from the owner clears it.
  const said = new Map<string, string>();
  for (const e of entries) {
    if (e.kind === "agent") for (const p of e.pins) said.set(p.commentId, p.status);
    if (e.kind === "owner" && e.state !== "draft")
      for (const p of e.pins) if (p.quote && p.commentId) said.delete(p.commentId);
  }
  const stateOf = (e: OwnerEntry, p: ChatPin): PinState => {
    if (e.state === "draft" || !p.commentId) return "draft";
    if (resolved.get(p.commentId)) return "addressed";
    return said.get(p.commentId) === "question" ? "question" : "open";
  };
  return entries.map((e) =>
    e.kind === "owner" ? { ...e, pins: e.pins.map((p) => ({ ...p, state: stateOf(e, p) })) } : e,
  );
}

export type DraftInput = {
  id?: string;
  text: string;
  to?: string;
  pins: {
    key: string;
    frameId: string;
    region: Region;
    text: string;
    commentId?: string;
    nodeIds?: string[];
  }[];
};

/** Upserts the doc's draft: its pins (layers under each computed here) and free text.
 *  Never touches the .fig. A pin with a commentId quotes an earlier sent pin. */
export async function saveDraft(path: string, input: DraftInput): Promise<OwnerEntry> {
  const abs = resolve(path);
  return locked(abs, async () => {
    const entries = await readLog(abs);
    const draft = entries.find(
      (e): e is OwnerEntry =>
        e.kind === "owner" && e.state === "draft" && (!input.id || e.id === input.id),
    );
    if (input.id && !draft) throw new ChatError(`no draft ${input.id}`);
    const sentPins = new Map(
      entries.flatMap((e) =>
        e.kind === "owner" && e.state !== "draft"
          ? e.pins.flatMap((p) => (p.commentId ? [[p.commentId, p] as const] : []))
          : [],
      ),
    );
    const known = new Map(draft?.pins.map((p) => [p.key, p]));
    const pins: ChatPin[] = [];
    for (const p of input.pins) {
      if (p.commentId) {
        const orig = sentPins.get(p.commentId);
        if (!orig) throw new ChatError(`no sent pin ${p.commentId}`);
        pins.push({ ...orig, key: p.key, text: p.text, quote: true });
        continue;
      }
      const prev = known.get(p.key);
      const same =
        prev &&
        prev.frameId === p.frameId &&
        JSON.stringify(prev.region) === JSON.stringify(p.region);
      const nodeIds = p.nodeIds?.length
        ? p.nodeIds
        : same
          ? prev.nodeIds
          : await layersInFrame(abs, p.frameId, p.region);
      const name = (same && prev.frameName) || (await frameName(abs, p.frameId));
      pins.push({
        key: p.key,
        frameId: p.frameId,
        ...(name && { frameName: name }),
        region: p.region,
        nodeIds,
        text: p.text,
      });
    }
    const entry: OwnerEntry = {
      kind: "owner",
      id: draft?.id ?? newId(),
      at: Date.now(),
      text: input.text,
      ...((input.to ?? draft?.to) && { to: input.to ?? draft?.to }),
      state: "draft",
      pins,
    };
    await write(abs, entry);
    chatEvent(abs);
    return entry;
  });
}

/** Sends a draft as one turn: in one op, a core comment + region per new pin (one save),
 *  a reply + reopen per quoted pin, then the turn number and `sending`. Sending an entry
 *  already sent (Retry) creates nothing and returns the same prompt. */
export async function sendTurn(
  path: string,
  draftId: string,
  to: string,
): Promise<{ entry: OwnerEntry; prompt: string }> {
  const abs = resolve(path);
  return locked(abs, async () => {
    const entries = await readLog(abs);
    const e = entries.find((x): x is OwnerEntry => x.kind === "owner" && x.id === draftId);
    if (!e) throw new ChatError(`no message ${draftId}`);
    if (e.state !== "draft") {
      const retry: OwnerEntry = { ...e, to, state: "sending", at: Date.now() };
      delete retry.reason;
      await write(abs, retry);
      chatEvent(abs);
      return { entry: retry, prompt: await turnPrompt(abs, retry) };
    }
    if (!e.text.trim() && e.pins.length === 0) throw new ChatError("nothing to send");
    const live = await reanchor(abs, e.pins);
    const fresh = live.filter((p) => !p.quote);
    const made = fresh.length
      ? await addFrameComments(
          abs,
          fresh.map((p) => ({
            frameId: p.frameId,
            region: p.region,
            text: p.text || e.text || "(pin)",
            nodeIds: p.nodeIds,
          })),
        )
      : [];
    const quoted = e.pins.filter((p) => p.quote && p.commentId);
    if (quoted.length)
      await answerComments(
        abs,
        quoted.map((p) => ({
          id: p.commentId!,
          reply: p.text || undefined,
          author: userInfo().username,
          resolved: false,
        })),
      );
    let i = 0;
    const pins = live.map((p) => (p.quote ? p : { ...p, commentId: made[i++]!.id }));
    const turn = Math.max(0, ...entries.map((x) => ("turn" in x && x.turn) || 0)) + 1;
    const sent: OwnerEntry = { ...e, pins, turn, to, state: "sending", at: Date.now() };
    await write(abs, sent);
    chatEvent(abs);
    return { entry: sent, prompt: await turnPrompt(abs, sent) };
  });
}

/** Draft pins whose frame an agent rebuilt (new id, same name) moved onto the rebuilt frame;
 *  a pin whose frame is gone for good fails the send with a message the owner can act on. */
async function reanchor(abs: string, pins: ChatPin[]): Promise<ChatPin[]> {
  let byName: Map<string, string[]> | undefined;
  const out: ChatPin[] = [];
  for (const [i, p] of pins.entries()) {
    if (p.quote || (await frameName(abs, p.frameId)) !== null) {
      out.push(p);
      continue;
    }
    byName ??= (await listFrames(abs))
      .flatMap((pg) => pg.frames)
      .reduce(
        (m, f) => m.set(f.name, [...(m.get(f.name) ?? []), f.id]),
        new Map<string, string[]>(),
      );
    const ids = p.frameName ? (byName.get(p.frameName) ?? []) : [];
    if (ids.length !== 1)
      throw new ChatError(
        `pin ${i + 1}'s frame${p.frameName ? ` "${p.frameName}"` : ""} is no longer in the doc: remove the pin and drop it again`,
      );
    const frameId = ids[0]!;
    out.push({ ...p, frameId, nodeIds: await layersInFrame(abs, frameId, p.region) });
  }
  return out;
}

/** The app's report of the pty delivery. A failure keeps the comments and the message. */
export async function markDelivery(
  path: string,
  turn: number,
  ok: boolean,
  reason?: string,
): Promise<OwnerEntry> {
  const abs = resolve(path);
  return locked(abs, async () => {
    const e = (await readLog(abs)).find(
      (x): x is OwnerEntry => x.kind === "owner" && x.turn === turn,
    );
    if (!e) throw new ChatError(`no turn ${turn}`);
    const next: OwnerEntry = { ...e, state: ok ? "delivered" : "failed" };
    if (ok) delete next.reason;
    else next.reason = reason || "not delivered";
    await write(abs, next);
    chatEvent(abs);
    return next;
  });
}

const fmt = (v: number) => String(Math.round(v));

/** Inlined get_jsx stays under this many characters in total; past it the agent reads it itself. */
const INLINE_JSX_CAP = 4096;

/** get_jsx of each pinned layer (the pinned frame when a pin has none), or null when it is
 *  not all short enough to be worth inlining, so a small fix needs no read at all. */
async function pinnedJsx(abs: string, pins: ChatPin[]): Promise<string | null> {
  const ids = [...new Set(pins.flatMap((p) => (p.nodeIds.length ? p.nodeIds : [p.frameId])))];
  const parts: string[] = [];
  let size = 0;
  for (const id of ids) {
    const r = (await callDesignTool(abs, "get_jsx", { id }).catch(() => null)) as {
      jsx?: string;
    } | null;
    if (!r?.jsx) return null;
    size += r.jsx.length;
    if (size > INLINE_JSX_CAP) return null;
    parts.push(`${id}:\n${r.jsx}`);
  }
  return parts.length ? parts.join("\n") : null;
}

/** What the agent gets for a turn (docs/live-design-editing.md, data flow step 4). */
export async function turnPrompt(abs: string, e: OwnerEntry): Promise<string> {
  // An architecture diagram has no pins or design tools: the agent edits its text files.
  if (abs.endsWith(".c4"))
    return [
      `Architecture chat turn ${e.turn} on ${abs}, from the owner in the juancode Architecture tab.`,
      "",
      e.text.trim(),
      "",
      `The diagram is the LikeC4 source in ${dirname(abs)} (its .c4 files). Edit those with your file tools, in that folder even if you work in another checkout: it is what the owner sees. Follow the juancode-architecture skill (change titles, never ids).`,
      `After editing, run architecture_check {path: "${abs}", fromSessionId: "${e.to}"} and fix the errors it reports.`,
      `Then call design_chat_reply once: {path: "${abs}", turn: ${e.turn}, fromSessionId: "${e.to}", text: your answer or what you changed}.`,
    ].join("\n");
  const lines = [
    `Design chat turn ${e.turn} on ${abs}, from the owner in the juancode Designs panel.`,
    "",
  ];
  for (const [i, p] of e.pins.entries()) {
    const r = p.region;
    const place =
      r.width === 0 && r.height === 0
        ? `pin at ${fmt(r.x)}, ${fmt(r.y)}`
        : `region ${fmt(r.x)}, ${fmt(r.y)} ${fmt(r.width)} × ${fmt(r.height)}`;
    const name = (await frameName(abs, p.frameId).catch(() => null)) ?? "?";
    const what = p.quote ? `follow-up on comment ${p.commentId}` : `comment ${p.commentId}`;
    const layers = p.nodeIds.length ? `, layers ${p.nodeIds.join(", ")}` : "";
    lines.push(`[P${i + 1}] ${what}, frame "${name}" (${p.frameId}), ${place}${layers}: ${p.text}`);
  }
  if (e.text.trim()) lines.push(...(e.pins.length ? [""] : []), e.text.trim());
  const jsx = await pinnedJsx(abs, e.pins);
  lines.push(
    "",
    jsx
      ? `Current get_jsx of the pinned layers (no need to read them again):\n${jsx}`
      : e.pins.length
        ? "Start with design_call get_jsx on the pinned frame or layer ids above."
        : "Start with design_call get_page_tree to find the frame, then get_jsx on it.",
    "Edit with render (replace_id), batch_update or set_text; do not call design_tools without a name (the full list is ~25 KB).",
    `Make each change with design_call (path ${abs}, fromSessionId set to ${e.to}, and pins: ["<comment id>"] naming the pin(s) the call addresses), so the owner sees each edit live and linked to its pin.`,
    `Then call design_chat_reply once: {path: "${abs}", turn: ${e.turn}, fromSessionId: "${e.to}", text: what you changed, pins: [{id: "<comment id>", status: "addressed" or "question", note}]}. Use "question" with the question as note when the owner must decide; do not resolve those comments yourself.`,
  );
  return lines.join("\n");
}

/** Appends the agent's reply to a turn: per addressed pin a reply (its note) and a resolve,
 *  per question pin a reply, all in one save. Unknown turn or pin ids are refused. */
export async function replyTurn(
  path: string,
  input: {
    turn: number;
    text: string;
    pins: { id: string; status: "addressed" | "question"; note?: string }[];
    sessionId?: string;
  },
): Promise<AgentEntry> {
  const abs = resolve(path);
  return locked(abs, async () => {
    const entries = await readLog(abs);
    const owner = entries.find(
      (x): x is OwnerEntry => x.kind === "owner" && x.turn === input.turn && x.state !== "draft",
    );
    if (!owner) throw new ChatError(`no turn ${input.turn} in the chat of ${abs}`);
    const pins = input.pins.map((p) => {
      const byKey = /^P(\d+)$/i.exec(p.id);
      const pin = byKey
        ? owner.pins[Number(byKey[1]) - 1]
        : owner.pins.find((x) => x.commentId === p.id);
      if (!pin?.commentId) throw new ChatError(`no pin ${p.id} in turn ${input.turn}`);
      return { commentId: pin.commentId, status: p.status, ...(p.note && { note: p.note }) };
    });
    if (pins.length)
      await answerComments(
        abs,
        pins.map((p) => ({
          id: p.commentId,
          reply: p.note,
          author: "agent",
          ...(p.status === "addressed" && { resolved: true }),
        })),
      );
    const entry: AgentEntry = {
      kind: "agent",
      id: newId(),
      turn: input.turn,
      at: Date.now(),
      ...(input.sessionId && { sessionId: input.sessionId }),
      text: input.text,
      pins,
    };
    await write(abs, entry);
    chatEvent(abs);
    return entry;
  });
}

/** Whether a core comment is a sent chat pin: its replies come through the chat, so
 *  design_call's per-thread owner ping skips it. */
export async function isChatPin(path: string, commentId: string): Promise<boolean> {
  return (await readLog(resolve(path))).some(
    (e) => e.kind === "owner" && e.pins.some((p) => p.commentId === commentId),
  );
}

/** Turns an agent's edit event into an edit entry of the doc's chat, coalescing a run of
 *  edits by one session within one turn. Docs without a sent turn get no chat. */
export async function recordEdit(ev: DesignEvent): Promise<void> {
  if (ev.kind !== "edit" || !ev.sessionId) return;
  const sessionId = ev.sessionId;
  const abs = ev.path;
  await locked(abs, async () => {
    const entries = await readLog(abs);
    const turns = entries.filter((e): e is OwnerEntry => e.kind === "owner" && e.state !== "draft");
    if (!turns.length) return;
    const turnOwner = turns.filter((t) => t.to === sessionId).at(-1) ?? turns.at(-1)!;
    let pins = ev.pins ?? [];
    let likely = false;
    if (!pins.length) {
      const touched = new Set(ev.nodes.map((n) => n.id));
      pins = turnOwner.pins.flatMap((p) =>
        p.commentId && p.nodeIds.some((id) => touched.has(id)) ? [p.commentId] : [],
      );
      likely = pins.length > 0;
    }
    const last = entries.findLast((e) => e.kind !== "owner" || e.state !== "draft");
    const summary = ev.summary ?? ev.tool ?? "edit";
    const entry: EditEntry =
      last?.kind === "edit" && last.sessionId === sessionId && last.turn === turnOwner.turn
        ? {
            ...last,
            at: ev.at,
            frames: [...new Set([...last.frames, ...ev.frames])],
            nodes: [...new Map([...last.nodes, ...ev.nodes].map((n) => [n.id, n])).values()].slice(
              -50,
            ),
            tool: ev.tool ?? last.tool,
            summary,
            pins: [...new Set([...last.pins, ...pins])],
            // Likely only while no edit of the run named its pins itself.
            likely:
              !ev.pins?.length && (last.likely || !last.pins.length) && (likely || !!last.likely),
            count: last.count + 1,
          }
        : {
            kind: "edit",
            id: newId(),
            ...(turnOwner.turn !== undefined && { turn: turnOwner.turn }),
            at: ev.at,
            sessionId,
            frames: ev.frames,
            nodes: ev.nodes,
            tool: ev.tool ?? "edit",
            summary,
            pins,
            ...(likely && { likely }),
            count: 1,
          };
    if (!entry.likely) delete entry.likely;
    await write(abs, entry);
    chatEvent(abs);
  });
}

/** Records agents' edits into the chat logs until the returned stop is called. */
export function watchDesignEdits(): () => void {
  return onDesignEvent((e) => void recordEdit(e).catch(() => {}));
}
