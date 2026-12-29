// The canvas's side of the room: joins the sidecar over a WebSocket and rejoins when it returns.
import { shallowRef } from "vue";
import {
  createActionRegistry,
  openCollabRoom,
  RELAY_SERVER_PEER,
  type CollabRoom,
  type RoomEditor,
} from "@open-pencil/collab";
import type { Editor } from "@open-pencil/core";
import { decodeFrame, encodeFrame } from "../shared/frame.ts";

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

export function joinSidecar(editor: Editor, onDocument: () => void) {
  const status = shallowRef<"connecting" | "saved" | "saving" | "offline" | "save failed">(
    "connecting",
  );
  let room: CollabRoom | null = null;
  let epoch: string | null = null;
  let socket: WebSocket | null = null;
  let stopped = false;
  let shown = false;
  let hooks = { join: (_: string) => {}, leave: (_: string) => {} };
  const actions = () =>
    createActionRegistry((ns, data) => {
      if (socket?.readyState === WebSocket.OPEN) socket.send(encodeFrame(ns, data));
    });
  let registry = actions();

  /** A room of its own Yjs history. After a sidecar restart the old history does not fit the new
   *  room, so the editor keeps its document and follows the new one (`holdsDocument`). */
  function open() {
    room?.dispose();
    registry = actions();
    const mine = registry;
    room = openCollabRoom({
      roomId: "doc",
      editor: roomEditor(editor),
      holdsDocument: shown,
      joinRoom: () => ({
        makeAction: mine.makeAction,
        onPeerJoin: (h) => void (hooks.join = h),
        onPeerLeave: (h) => void (hooks.leave = h),
        signalingConnected: () => true,
        discoveryMs: 0,
        media: null,
        leave: async () => mine.clear(),
      }),
    });
    const check = () => {
      if (shown || !room?.hasDocument()) return;
      shown = true;
      onDocument();
    };
    room.onChange(check);
  }

  function connect() {
    if (stopped) return;
    const ws = (socket = new WebSocket(`ws://${location.host}/room`));
    ws.binaryType = "arraybuffer";
    ws.onmessage = ({ data }) => {
      if (typeof data === "string") {
        const m = JSON.parse(data);
        if (m.epoch) {
          if (m.epoch !== epoch && epoch !== null) open();
          epoch = m.epoch;
          status.value = "saved";
          hooks.join(RELAY_SERVER_PEER);
          editor.setReadOnly(false);
        } else if (m.saveError) status.value = "save failed";
        else status.value = m.saved ? "saved" : "saving";
        return;
      }
      const f = decodeFrame(new Uint8Array(data));
      registry.deliver(f.ns, f.data, RELAY_SERVER_PEER);
    };
    ws.onclose = () => {
      if (status.value !== "offline") hooks.leave(RELAY_SERVER_PEER);
      status.value = "offline";
      // Edits made against a room that is gone could overwrite newer agent work: hold them.
      editor.setReadOnly(true);
      setTimeout(connect, 500);
    };
  }
  open();
  connect();
  return {
    status,
    room: () => room,
    stop: () => ((stopped = true), socket?.close(), room?.dispose()),
  };
}
