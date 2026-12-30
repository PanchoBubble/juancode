// What travels on a design room's socket (juancode-wq6i.11). No Node imports: the canvas page uses it too.

/** Sidecar to canvas, as JSON text. */
export type RoomMessage = {
  /** First message: this room's history. Answer `{join: epoch}` to enter it. A new epoch means a new
   *  history: open a fresh room with `holdsDocument` before joining, never merge the old one in. */
  epoch?: string;
  /** Whether the file holds every edit so far. */
  saved?: boolean;
  /** Why the last save failed; the edits stay in memory and the save is retried. */
  saveError?: string;
  /** Unsaved edits were dropped, and why (the file changed on disk meanwhile). */
  editsLost?: string;
  /** Why the doc could not be opened; the socket closes. */
  error?: string;
  /** Every agent working on the doc now; it replaces the last list. Sent with the save state, which
   *  is all an older canvas reads from it. */
  cursors?: AgentCursor[];
};

/** An agent's presence on a doc (juancode-wq6i.22). Never part of the document. */
export type AgentCursor = {
  /** Its juancode session. */
  id: string;
  who: string;
  /** Stays the same while the cursor lives, and differs from the other cursors'. */
  color: number;
  /** The layers its last call was on. */
  at: string[];
  /** The layers it last changed; `seq` is new for each change. */
  edit?: { seq: number; ids: string[] };
};

/** Close code for "this room is over, connect again". */
export const ROOM_RESTARTED = 4000;

/** A room message: one byte of channel-name length, the name, the payload. */
export function encodeFrame(ns: string, data: Uint8Array): Uint8Array<ArrayBuffer> {
  const name = new TextEncoder().encode(ns);
  const out = new Uint8Array(1 + name.length + data.length);
  out[0] = name.length;
  out.set(name, 1);
  out.set(data, 1 + name.length);
  return out;
}

export function decodeFrame(raw: Uint8Array): { ns: string; data: Uint8Array } {
  const end = 1 + (raw[0] ?? 0);
  return { ns: new TextDecoder().decode(raw.subarray(1, end)), data: raw.slice(end) };
}
