import { WebSocket } from "ws";
import { sessionActivity } from "./native-events.ts";
import { nativeWsUrl, queuedState, queueMessages, sessionsSnapshot } from "./oracle.ts";
import { awaitReply } from "./telegram-observe.ts";
import { parseSessionList } from "./telegram-format.ts";

/** Confirm acceptance from a queue snapshot, rather than treating a socket write
 * as success. IDs embedded in the text let a retry reuse a still-queued item.
 * A crash after acceptance but before the outbox update can redeliver; consumers
 * must treat a repeated notification ID as the same event. */
export function deliverSessionNotification(sessionId: string, text: string): Promise<void> {
  return new Promise((resolve, reject) => {
    const socket = new WebSocket(nativeWsUrl());
    let sent = false;
    const finish = (error?: Error) => {
      clearTimeout(timer);
      socket.removeAllListeners();
      socket.on("error", () => {});
      socket.close();
      if (error) reject(error);
      else resolve();
    };
    const timer = setTimeout(
      () => finish(new Error("Notification queue acknowledgement timed out")),
      5000,
    );
    socket.on("error", (e) => finish(e));
    socket.on("close", () =>
      finish(new Error("Notification connection closed before acknowledgement")),
    );
    socket.on("message", (data) => {
      let frame: Record<string, unknown>;
      try {
        frame = JSON.parse(data.toString()) as Record<string, unknown>;
      } catch {
        return;
      }
      if (frame.type === "serverInfo") {
        if (!Array.isArray(frame.capabilities) || !frame.capabilities.includes("queue")) {
          finish(new Error("Native server does not support the session queue"));
          return;
        }
        socket.send(JSON.stringify({ type: "subscribeQueue", sessionId }));
      } else if (frame.type === "error" && frame.sessionId === sessionId) {
        finish(new Error(String(frame.message)));
      } else if (
        frame.type === "queue" &&
        frame.sessionId === sessionId &&
        Array.isArray(frame.items)
      ) {
        if (frame.items.some((item: { text?: string }) => item.text === text)) {
          finish();
          return;
        }
        if (!sent) {
          sent = true;
          socket.send(JSON.stringify({ type: "queueMessage", sessionId, text }));
        }
      }
    });
  });
}

/** Take still-queued notifications back out of `sessionId`'s steering queue, so a
 * result that went stale (unsubscribed, its source deleted, superseded by a newer
 * turn) is not typed later. Best effort: an item the pump already claimed answers
 * queue-item-not-found and stays. Resolves with the notification ids it dequeued. */
export function withdrawSessionNotifications(
  sessionId: string,
  notificationIds: string[],
): Promise<string[]> {
  const wanted = new Set(notificationIds);
  return new Promise((resolve, reject) => {
    if (!wanted.size) return resolve([]);
    const socket = new WebSocket(nativeWsUrl());
    let removing: Map<string, string> | null = null;
    let refused = false;
    const finish = (error?: Error) => {
      clearTimeout(timer);
      socket.removeAllListeners();
      socket.on("error", () => {});
      socket.close();
      if (error) reject(error);
      // A refusal names no item, so after one nothing can be claimed as withdrawn.
      else resolve(removing && !refused ? [...removing.values()] : []);
    };
    const timer = setTimeout(() => finish(), 5000);
    socket.on("error", (e) => finish(e));
    socket.on("close", () => finish());
    socket.on("message", (data) => {
      let frame: Record<string, unknown>;
      try {
        frame = JSON.parse(data.toString()) as Record<string, unknown>;
      } catch {
        return;
      }
      if (frame.type === "serverInfo") {
        socket.send(JSON.stringify({ type: "subscribeQueue", sessionId }));
      } else if (
        frame.type === "queue" &&
        frame.sessionId === sessionId &&
        Array.isArray(frame.items)
      ) {
        const items = frame.items as { id?: string; text?: string }[];
        if (removing) {
          // Done once none of ours is left; a claimed one stays and times out.
          if (!items.some((i) => i.id && removing!.has(i.id))) finish();
          return;
        }
        removing = new Map();
        for (const item of items) {
          const id = /^\[Session notification ([0-9a-f-]{36})\]/.exec(item.text ?? "")?.[1];
          if (item.id && id && wanted.has(id)) removing.set(item.id, id);
        }
        if (!removing.size) return finish();
        for (const messageId of removing.keys())
          socket.send(JSON.stringify({ type: "dequeueMessage", sessionId, messageId }));
      } else if (frame.type === "error" && frame.sessionId === sessionId && removing) {
        // queue-item-not-found: the pump claimed one first, so it was typed.
        refused = true;
      }
    });
  });
}

/** The ids still in `sessionId`'s daemon steering queue, or null when that can't be read
 *  (timeout, error, or a core without the `queue` capability). */
export function queuedIds(sessionId: string): Promise<Set<string> | null> {
  return new Promise((resolve) => {
    const socket = new WebSocket(nativeWsUrl());
    const finish = (ids: Set<string> | null) => {
      clearTimeout(timer);
      socket.removeAllListeners();
      socket.on("error", () => {});
      socket.close();
      resolve(ids);
    };
    const timer = setTimeout(() => finish(null), 3000);
    socket.on("error", () => finish(null));
    socket.on("close", () => finish(null));
    socket.on("message", (data) => {
      let frame: Record<string, unknown>;
      try {
        frame = JSON.parse(data.toString()) as Record<string, unknown>;
      } catch {
        return;
      }
      if (frame.type === "serverInfo") {
        if (!Array.isArray(frame.capabilities) || !frame.capabilities.includes("queue")) {
          finish(null);
          return;
        }
        socket.send(JSON.stringify({ type: "subscribeQueue", sessionId }));
      } else if (
        frame.type === "queue" &&
        frame.sessionId === sessionId &&
        Array.isArray(frame.items)
      ) {
        finish(new Set(frame.items.map((i: { id?: string }) => String(i.id))));
      } else if (frame.type === "error" && frame.sessionId === sessionId) {
        finish(null);
      }
    });
  });
}

/** Whether `sessionId` currently has any pending message in its daemon steering queue.
 *  Resolves false when the queue can't be read. */
export async function hasQueuedMessages(sessionId: string): Promise<boolean> {
  return !!(await queuedIds(sessionId))?.size;
}

/** Queue messages to a session and say what happens to them next. With a chat id, that
 *  chat is owed the answer to each. Throws only when the daemon did not confirm. */
export async function queueForSession(
  sessionId: string,
  texts: string[],
  telegramChatId?: number,
): Promise<{ queued: number; ids: string[]; state: string; warning?: string }> {
  const at = Date.now(); // before the message can reach the transcript
  const ids = await queueMessages(sessionId, texts);
  let warning: string | undefined;
  if (telegramChatId !== undefined) {
    try {
      const sent = texts.map((t) => t.trim()).filter(Boolean);
      for (const [i, id] of ids.entries())
        await awaitReply(telegramChatId, sessionId, id, at, sent[i]);
    } catch (e) {
      // The messages are queued: failing the call now would invite a second send.
      warning = `Queued, but the answer will not be sent to chat ${telegramChatId}: ${e instanceof Error ? e.message : String(e)}`;
    }
  }
  const list = await sessionsSnapshot().then(parseSessionList, () => undefined);
  const session = list && (list.find((s) => s.id === sessionId) ?? null);
  return {
    queued: ids.length,
    ids,
    state: queuedState(session, sessionActivity(sessionId)),
    ...(warning ? { warning } : {}),
  };
}
