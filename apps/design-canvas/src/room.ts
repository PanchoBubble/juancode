// The canvas's side of a design room (apps/oracle-mcp/src/design-room.ts): joins over the sidecar's
// WebSocket and rejoins when it returns.
import { ref, shallowRef } from "vue";
import {
  createActionRegistry,
  openCollabRoom,
  RELAY_SERVER_PEER,
  type CollabRoom,
  type RoomEditor,
} from "@open-pencil/collab";
import type { Editor } from "@open-pencil/core";
import {
  decodeFrame,
  encodeFrame,
  ROOM_RESTARTED,
  type AgentCursor,
  type RoomMessage,
} from "../../oracle-mcp/src/design-room-frame.ts";

export type RoomStatus = "opening" | "saved" | "saving" | "offline" | "not saved" | "unavailable";

const RETRY_MS = 500;
/** The doc itself could not be opened: asking again soon will not help. */
const RETRY_FAILED_MS = 3000;

function roomEditor(editor: Editor): RoomEditor {
  return {
    get graph() {
      return editor.graph;
    },
    isReadOnly: () => false,
    onEditorEvent: editor.onEditorEvent,
    requestRender: () => editor.requestRender(),
    refreshVariables: (scope) => editor.refreshVariables(scope),
    refreshDocumentSettings: () => editor.refreshDocumentSettings(),
    adoptChanges: (apply) => apply(),
    get currentPageId() {
      return editor.state.currentPageId;
    },
    switchPage: (id) => editor.switchPage(id),
    get documentName() {
      return editor.state.documentName;
    },
    setDocumentName: (name) => void (editor.state.documentName = name),
    onDocumentRenamed: () => () => {},
  };
}

/** `onDocument` runs once, when the doc is first on the canvas. */
export function joinRoom(editor: Editor, path: string, onDocument: () => void) {
  const status = shallowRef<RoomStatus>("opening");
  /** Why the last save, or opening the doc, failed. */
  const problem = ref("");
  /** Edits that did not reach the file, and why; stays until the owner dismisses it. */
  const lost = ref("");
  /** The agents at work; undefined with a sidecar too old to say. */
  const cursors = shallowRef<AgentCursor[]>();
  let room: CollabRoom | null = null;
  let epoch: string | null = null;
  let socket: WebSocket | null = null;
  let retry: ReturnType<typeof setTimeout> | undefined;
  let stopped = false;
  let shown = false;
  /** The last thing heard before the socket dropped was "not saved yet". */
  let unsavedAtDrop = false;
  const peer = { join: (_: string) => {}, leave: (_: string) => {} };
  let actions: ReturnType<typeof createActionRegistry>;

  // Until the room is joined, and while it is away, an edit could overwrite newer agent work.
  editor.setReadOnly(true);

  /** A room with a Yjs history of its own. The old one does not fit a new epoch, so the editor keeps
   *  its document and follows the new room's (`holdsDocument`). */
  function openRoom() {
    room?.dispose();
    const mine = (actions = createActionRegistry((ns, data) => {
      if (socket?.readyState === WebSocket.OPEN) socket.send(encodeFrame(ns, data));
    }));
    room = openCollabRoom({
      roomId: "doc",
      editor: roomEditor(editor),
      holdsDocument: shown,
      joinRoom: () => ({
        makeAction: mine.makeAction,
        onPeerJoin: (h) => void (peer.join = h),
        onPeerLeave: (h) => void (peer.leave = h),
        signalingConnected: () => true,
        discoveryMs: 0,
        media: null,
        leave: async () => mine.clear(),
      }),
    });
    room.onChange(() => {
      if (shown || !room?.hasDocument()) return;
      shown = true;
      onDocument();
    });
  }

  function hear(m: RoomMessage) {
    if (m.cursors) cursors.value = m.cursors;
    if (m.editsLost) lost.value = m.editsLost;
    if (m.error) {
      problem.value = m.error;
      status.value = "unavailable";
      return;
    }
    if (m.epoch) {
      if (m.epoch !== epoch) {
        if (unsavedAtDrop && !lost.value)
          lost.value = "the sidecar stopped before saving your last change";
        openRoom();
      }
      unsavedAtDrop = false;
      epoch = m.epoch;
      socket?.send(JSON.stringify({ join: m.epoch }));
      peer.join(RELAY_SERVER_PEER);
      editor.setReadOnly(false);
    }
    problem.value = m.saveError ?? "";
    status.value = m.saveError ? "not saved" : m.saved === false ? "saving" : "saved";
  }

  function connect() {
    const url = new URL(`/api/designs/room?${new URLSearchParams({ path })}`, location.href);
    url.protocol = url.protocol === "https:" ? "wss:" : "ws:";
    const ws = (socket = new WebSocket(url));
    ws.binaryType = "arraybuffer";
    ws.onmessage = ({ data }) => {
      if (typeof data === "string") return hear(JSON.parse(data) as RoomMessage);
      const f = decodeFrame(new Uint8Array(data as ArrayBuffer));
      actions.deliver(f.ns, f.data, RELAY_SERVER_PEER);
    };
    ws.onclose = ({ code }) => {
      if (stopped) return;
      const failed = status.value === "unavailable";
      // 1006 is a crash. A normal stop saves first, and a room that ends says what it lost.
      if (code === 1006 && (status.value === "saving" || status.value === "not saved"))
        unsavedAtDrop = true;
      peer.leave(RELAY_SERVER_PEER);
      editor.setReadOnly(true);
      if (cursors.value) cursors.value = [];
      if (!failed && code !== ROOM_RESTARTED) status.value = "offline";
      retry = setTimeout(
        connect,
        failed ? RETRY_FAILED_MS : code === ROOM_RESTARTED ? 0 : RETRY_MS,
      );
    };
  }

  connect();
  return {
    status,
    problem,
    lost,
    cursors,
    async leave() {
      editor.setReadOnly(true); // ends a text edit or a drag, which sends it
      await new Promise((r) => setTimeout(r)); // the room sends after the current task
      while (socket?.readyState === WebSocket.OPEN && socket.bufferedAmount > 0)
        await new Promise((r) => setTimeout(r, 10));
      this.stop();
    },
    stop() {
      stopped = true;
      clearTimeout(retry);
      socket?.close();
      room?.dispose();
    },
  };
}
