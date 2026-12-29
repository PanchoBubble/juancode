import { WebSocket } from "ws";
import { sessionActivity } from "./native-events.ts";
import { nativeWsUrl, queuedState, queueMessages, sessionsSnapshot } from "./oracle.ts";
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

/** Whether `sessionId` currently has any pending message in its daemon steering queue.
 *  Resolves false on timeout, error, or a core without `queue` capability. */
export function hasQueuedMessages(sessionId: string): Promise<boolean> {
  return new Promise((resolve) => {
    const socket = new WebSocket(nativeWsUrl());
    const finish = (pending: boolean) => {
      clearTimeout(timer);
      socket.removeAllListeners();
      socket.on("error", () => {});
      socket.close();
      resolve(pending);
    };
    const timer = setTimeout(() => finish(false), 3000);
    socket.on("error", () => finish(false));
    socket.on("close", () => finish(false));
    socket.on("message", (data) => {
      let frame: Record<string, unknown>;
      try {
        frame = JSON.parse(data.toString()) as Record<string, unknown>;
      } catch {
        return;
      }
      if (frame.type === "serverInfo") {
        if (!Array.isArray(frame.capabilities) || !frame.capabilities.includes("queue")) {
          finish(false);
          return;
        }
        socket.send(JSON.stringify({ type: "subscribeQueue", sessionId }));
      } else if (
        frame.type === "queue" &&
        frame.sessionId === sessionId &&
        Array.isArray(frame.items)
      ) {
        finish(frame.items.length > 0);
      } else if (frame.type === "error" && frame.sessionId === sessionId) {
        finish(false);
      }
    });
  });
}

/** Queue messages to a session and say what happens to them next. Throws only when the
 *  daemon did not confirm. */
export async function queueForSession(
  sessionId: string,
  texts: string[],
): Promise<{ queued: number; state: string }> {
  const ids = await queueMessages(sessionId, texts);
  const list = await sessionsSnapshot().then(parseSessionList, () => undefined);
  const session = list && (list.find((s) => s.id === sessionId) ?? null);
  return { queued: ids.length, state: queuedState(session, sessionActivity(sessionId)) };
}
