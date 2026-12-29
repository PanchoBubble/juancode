// The phone console's chat: the Assistant's conversations, the same sessions as on the Mac
// and in Telegram (assistant-conversation.ts, juancode-krvn.16). Registered after the origin
// and auth checks like every other route.

import type { Express, Request, Response } from "express";
import {
  closeConversation,
  followAnswer,
  listConversations,
  NoConversation,
  openConversation,
  sendToConversation,
  waits,
  type ChatProvider,
} from "./assistant-conversation.ts";
import { hideSavedChat, savedChats } from "./chat-bindings.ts";
import { fetchMessages, type SessionMessage } from "./session-reads.ts";

/** How much of a conversation the console shows when it opens. */
const HISTORY = 400;

const fail = (res: Response, e: unknown) =>
  res
    .status(e instanceof NoConversation ? 404 : 502)
    .send(e instanceof Error ? e.message : String(e));

function turnRequest(req: Request) {
  const { text, sessionId, provider } = (req.body ?? {}) as Record<string, unknown>;
  if (typeof text !== "string" || !text.trim()) return null;
  return {
    text,
    id: typeof sessionId === "string" && sessionId ? sessionId : null,
    // Only a new conversation has a CLI to choose.
    provider: ["claude", "codex", "opencode"].includes(provider as string)
      ? (provider as ChatProvider)
      : undefined,
  };
}

/** Its messages, once the daemon has read a conversation it just took over. */
async function history(sessionId: string): Promise<SessionMessage[]> {
  for (let tries = 0; ; tries++) {
    const { messages } = await fetchMessages(sessionId, HISTORY);
    if (messages.length || tries >= 10) {
      return messages.filter((m) => m.role === "user" || m.role === "assistant");
    }
    await new Promise((r) => setTimeout(r, waits.poll));
  }
}

export function registerChatRoutes(app: Express): void {
  // The blocking turn, for a browser that can't read a stream.
  app.post("/api/chat", async (req, res) => {
    const turn = turnRequest(req);
    if (!turn) {
      res.status(400).send("text is required");
      return;
    }
    try {
      const sent = await sendToConversation(turn.id, turn.text, { provider: turn.provider });
      const parts = sent.note ? [sent.note] : [];
      const gone = new AbortController();
      res.on("close", () => gone.abort());
      let isError = false;
      try {
        await followAnswer(
          sent,
          { text: (t) => parts.push(t), notice: (t) => parts.push(t) },
          gone.signal,
        );
      } catch (e) {
        isError = true;
        parts.push(e instanceof Error ? e.message : String(e));
      }
      res.json({ reply: parts.join("\n\n"), isError, sessionId: sent.sessionId });
    } catch (e) {
      fail(res, e);
    }
  });

  // The same turn over Server-Sent Events: `accepted` once the conversation has the message
  // (from then on it must not be sent again), a `delta` per message of the answer, `notice`
  // for what holds it up, then `done` or `error`. Closing the stream never stops the turn.
  app.post("/api/chat/stream", async (req, res) => {
    const turn = turnRequest(req);
    if (!turn) {
      res.status(400).send("text is required");
      return;
    }
    res.writeHead(200, {
      "Content-Type": "text/event-stream; charset=utf-8",
      "Cache-Control": "no-cache, no-transform",
      Connection: "keep-alive",
      // Disable proxy buffering (nginx/cloudflared) so deltas reach the phone live.
      "X-Accel-Buffering": "no",
    });
    res.write(": open\n\n");
    const sse = (event: string, data: unknown) =>
      res.write(`event: ${event}\ndata: ${JSON.stringify(data)}\n\n`);
    // A long turn is silent between messages; the tunnel drops an idle stream.
    const heartbeat = setInterval(() => res.write(": hb\n\n"), 25_000);
    const gone = new AbortController();
    res.on("close", () => gone.abort());
    try {
      const sent = await sendToConversation(turn.id, turn.text, { provider: turn.provider });
      sse("accepted", { sessionId: sent.sessionId });
      if (sent.note) sse("notice", { text: sent.note });
      let first = true;
      const text = (t: string) => {
        sse("delta", { text: first ? t : `\n\n${t}` });
        first = false;
      };
      await followAnswer(sent, { text, notice: (t) => sse("notice", { text: t }) }, gone.signal);
      sse("done", { sessionId: sent.sessionId, isError: false });
    } catch (e) {
      sse("error", { message: e instanceof Error ? e.message : String(e) });
    } finally {
      clearInterval(heartbeat);
      res.end();
    }
  });

  app.get("/api/chat/sessions", async (_req, res) => {
    try {
      res.json(await listConversations());
    } catch (e) {
      fail(res, e);
    }
  });

  // Open one with its history. An id from before the change becomes a session here.
  app.post("/api/chat/sessions/open", async (req, res) => {
    const id = (req.body ?? {}).id;
    if (typeof id !== "string" || !id) {
      res.status(400).send("id is required");
      return;
    }
    try {
      const session = await openConversation(id);
      const messages = (await history(session.id)).map(({ role, text }) => ({ role, text }));
      res.json({ id: session.id, title: session.title, messages });
    } catch (e) {
      fail(res, e);
    }
  });

  // Takes it off the list. No conversation is deleted: a session is closed as on the Mac.
  app.post("/api/chat/sessions/delete", async (req, res) => {
    const id = (req.body ?? {}).id;
    if (typeof id !== "string" || !id) {
      res.status(400).send("id is required");
      return;
    }
    try {
      if ((await savedChats()).some((c) => c.id === id)) await hideSavedChat(id);
      else await closeConversation(id);
      res.json({ ok: true });
    } catch (e) {
      fail(res, e);
    }
  });
}
