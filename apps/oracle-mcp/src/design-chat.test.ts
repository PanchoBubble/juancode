import express from "express";
import { copyFile, mkdir, mkdtemp, readFile, rm } from "node:fs/promises";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import {
  getChat,
  lastEditSession,
  markDelivery,
  recordEdit,
  replyTurn,
  saveDraft,
  sendTurn,
  watchDesignEdits,
  type EditEntry,
  type OwnerEntry,
} from "./design-chat.ts";
import { onDesignEvent, registerDesignEventRoute, type DesignEvent } from "./design-events.ts";
import {
  callDesignTool,
  closeAllDesignDocs,
  listDocComments,
  listFrameComments,
  listFrames,
  openDocCount,
} from "./design.ts";

// fixtures/design-card.fig: one page, one 200x120 "Card" frame holding a "Hello" text.
const FIXTURE = fileURLToPath(new URL("../fixtures/design-card.fig", import.meta.url));

describe("design change events and the design chat", { timeout: 60_000 }, () => {
  let dir: string;
  let fig: string;
  let card: string;
  let textId: string;
  const events: DesignEvent[] = [];
  let stopEvents: () => void;
  let stopEdits: () => void;

  beforeAll(async () => {
    dir = await mkdtemp(join(tmpdir(), "design-chat-test-"));
    await mkdir(join(dir, "designs"), { recursive: true });
    fig = join(dir, "designs", "card.fig");
    await copyFile(FIXTURE, fig);
    process.env.JUANCODE_DESIGN_CHAT_DIR = join(dir, "chat");
    card = (await listFrames(fig))[0]!.frames[0]!.id;
    const found = (await callDesignTool(fig, "find_nodes", { type: "TEXT" })) as {
      nodes: { id: string }[];
    };
    textId = found.nodes[0]!.id;
    stopEvents = onDesignEvent((e) => void events.push(e));
    stopEdits = watchDesignEdits();
  });
  afterAll(async () => {
    stopEvents();
    stopEdits();
    delete process.env.JUANCODE_DESIGN_CHAT_DIR;
    closeAllDesignDocs();
    await rm(dir, { recursive: true, force: true });
  });

  it("an edit reaches an SSE client as one event naming its session, frame and layer", async () => {
    const app = express();
    registerDesignEventRoute(app);
    const server = app.listen(0);
    const port = (server.address() as AddressInfo).port;
    const ac = new AbortController();
    try {
      const res = await fetch(`http://127.0.0.1:${port}/api/designs/events?project=${dir}`, {
        signal: ac.signal,
      });
      const reader = res.body!.getReader();
      const got: DesignEvent[] = [];
      const reading = (async () => {
        let buf = "";
        for (;;) {
          const { value, done } = await reader.read();
          if (done) return;
          buf += new TextDecoder().decode(value);
          for (const m of buf.matchAll(/^data: (.*)$/gm)) got.push(JSON.parse(m[1]!));
          buf = buf.slice(buf.lastIndexOf("\n\n") + 2);
        }
      })().catch(() => {});
      await new Promise((r) => setTimeout(r, 50));
      const before = got.length; // the replayed last event, if any
      await callDesignTool(fig, "get_node", { id: textId }); // read-only: nothing
      await expect(callDesignTool(fig, "set_text", { id: 42 })).rejects.toThrow(); // failed: nothing
      await callDesignTool(fig, "set_text", { id: textId, text: "Live" }, { sessionId: "s-1" });
      await new Promise((r) => setTimeout(r, 100));
      const fresh = got.slice(before);
      expect(fresh).toHaveLength(1);
      expect(fresh[0]).toMatchObject({
        kind: "edit",
        path: fig,
        sessionId: "s-1",
        tool: "set_text",
        frames: [card],
        nodes: [expect.objectContaining({ id: textId, frameId: card })],
      });
      ac.abort();
      await reading;
    } finally {
      server.close();
    }
  });

  it("a read-only call by a session publishes one throttled activity event; without one, none", async () => {
    const from = events.length;
    await callDesignTool(fig, "get_node", { id: textId });
    expect(events.slice(from)).toHaveLength(0);
    await callDesignTool(fig, "get_node", { id: textId }, { sessionId: "s-1" });
    await callDesignTool(fig, "get_node", { id: textId }, { sessionId: "s-1" }); // throttled
    const fresh = events.slice(from);
    expect(fresh).toHaveLength(1);
    expect(fresh[0]).toMatchObject({
      kind: "activity",
      path: fig,
      sessionId: "s-1",
      tool: "get_node",
    });
    expect(fresh[0]!.mtimeMs).toBeUndefined();
  });

  it("a draft never reaches the .fig; Send makes every pin a comment in one save, exactly once", async () => {
    const figBefore = await readFile(fig);
    const draft = await saveDraft(fig, {
      text: "Keep the row height.",
      to: "s-1",
      pins: [
        {
          key: "a",
          frameId: card,
          region: { x: 0, y: 0, width: 200, height: 120 },
          text: "Bigger",
        },
        { key: "b", frameId: card, region: { x: 10, y: 10, width: 0, height: 0 }, text: "Bold" },
        {
          key: "c",
          frameId: card,
          region: { x: 190, y: 110, width: 0, height: 0 },
          text: "Corner",
        },
      ],
    });
    expect(draft.pins[0]!.nodeIds).toContain(textId);
    expect(await readFile(fig)).toEqual(figBefore);
    expect(await listFrameComments(fig, card)).toEqual([]); // agents cannot see drafts
    expect(
      (await getChat(fig)).flatMap((e) => (e.kind === "owner" ? e.pins.map((p) => p.state) : [])),
    ).toEqual(["draft", "draft", "draft"]);

    const saves = events.length;
    const [one, two] = await Promise.all([
      sendTurn(fig, draft.id, "s-1"),
      sendTurn(fig, draft.id, "s-1"), // a double click: the same turn, no new comments
    ]);
    const commentEvents = events.slice(saves).filter((e) => e.kind === "comment");
    expect(commentEvents).toHaveLength(1); // one save for the three pins
    expect((await listFrameComments(fig, card)).map((c) => c.text)).toEqual([
      "Bigger",
      "Bold",
      "Corner",
    ]);
    expect(one.entry.turn).toBe(1);
    expect(two.prompt).toBe(one.prompt);
    for (const p of one.entry.pins) expect(one.prompt).toContain(`comment ${p.commentId}`);
    expect(one.prompt).toContain("design_chat_reply");
    expect(one.prompt).toContain("do not call design_tools without a name");
    expect(one.prompt).toContain("replace_id");
    expect(one.prompt).toContain("no need to read them again"); // short fixture: JSX inlined
    expect(one.prompt).toContain("<Text");
    expect(one.prompt).toContain("Keep the row height.");

    // Not delivered: the message and its pins stay; Retry creates no comments.
    await markDelivery(fig, 1, false, "session exited");
    const failed = (await getChat(fig)).find((e) => e.kind === "owner") as OwnerEntry;
    expect(failed).toMatchObject({ state: "failed", reason: "session exited" });
    expect(failed.pins).toHaveLength(3);
    const retry = await sendTurn(fig, draft.id, "s-1");
    expect(retry.prompt).toBe(one.prompt);
    expect(await listFrameComments(fig, card)).toHaveLength(3);
    await markDelivery(fig, 1, true);
  });

  it("an agent's edits land in the chat linked to the pins; its reply resolves or asks", async () => {
    const turn = (await getChat(fig)).find((e) => e.kind === "owner") as OwnerEntry;
    const [a, b, c] = turn.pins.map((p) => p.commentId!);
    // Edits arrive through the event bus, as design_call's would.
    await callDesignTool(
      fig,
      "set_text",
      { id: textId, text: "Bold" },
      { sessionId: "s-1", pins: [b!] },
    );
    // Start typing while the agent is still answering the preceding turn.
    const typing = await saveDraft(fig, { text: "Thinking", pins: [] });
    await callDesignTool(
      fig,
      "set_fill",
      { id: textId, color: "#000000" },
      { sessionId: "s-1", pins: [a!] },
    );
    await new Promise((r) => setTimeout(r, 50));
    let edits = (await getChat(fig)).filter((e): e is EditEntry => e.kind === "edit");
    expect(edits).toHaveLength(1); // one run by one session in one turn
    expect(edits[0]).toMatchObject({ sessionId: "s-1", turn: 1, frames: [card], count: 2 });
    expect(edits[0]!.pins.sort()).toEqual([a, b].sort());

    // Without pins, an edit touching a pin's layers is linked as likely.
    await recordEdit({
      kind: "edit",
      path: fig,
      frames: [card],
      nodes: [{ id: textId, frameId: card, x: 0, y: 0, width: 1, height: 1 }],
      sessionId: "s-2",
      tool: "set_text",
      at: Date.now(),
    });
    edits = (await getChat(fig)).filter((e): e is EditEntry => e.kind === "edit");
    expect(edits.at(-1)).toMatchObject({ sessionId: "s-2", likely: true, pins: [a] });

    await expect(replyTurn(fig, { turn: 9, text: "x", pins: [] })).rejects.toThrow(/no turn/);
    await expect(
      replyTurn(fig, { turn: 1, text: "x", pins: [{ id: "nope", status: "addressed" }] }),
    ).rejects.toThrow(/no pin/);

    const answer = await replyTurn(fig, {
      turn: 1,
      text: "Done, one question.",
      sessionId: "s-1",
      pins: [
        { id: a!, status: "addressed", note: "Bigger now" },
        { id: "P2", status: "addressed" },
        { id: c!, status: "question", note: "Which corner?" },
      ],
    });
    const comments = await listDocComments(fig);
    const byId = new Map(comments.map((x) => [x.id, x]));
    expect(byId.get(a!)).toMatchObject({ resolved: true, replies: [{ text: "Bigger now" }] });
    expect(byId.get(c!)).toMatchObject({ resolved: false, replies: [{ text: "Which corner?" }] });
    const states = () =>
      getChat(fig).then((es) =>
        es.flatMap((e) => (e.kind === "owner" ? [e] : []))[0]!.pins.map((p) => p.state),
      );
    expect(await states()).toEqual(["addressed", "addressed", "question"]);

    // The owner reopens a resolved one: open again.
    await callDesignTool(fig, "resolve_comment", { id: a!, resolved: false });
    expect(await states()).toEqual(["open", "addressed", "question"]);

    // Answering the question quotes the pin: a reply on its thread, no new comment.
    const followUp = await saveDraft(fig, {
      id: typing.id,
      text: "",
      pins: [
        {
          key: "q",
          frameId: card,
          region: { x: 0, y: 0, width: 0, height: 0 },
          text: "Bottom right",
          commentId: c!,
        },
      ],
    });
    const sent = await sendTurn(fig, followUp.id, "s-1");
    expect(sent.entry.turn).toBe(2);
    expect((await getChat(fig)).slice(-2).map((e) => e.id)).toEqual([answer.id, typing.id]);
    expect(sent.prompt).toContain(`follow-up on comment ${c}`);
    expect(await listFrameComments(fig, card)).toHaveLength(3);
    expect(
      (await listDocComments(fig)).find((x) => x.id === c)!.replies.map((r) => r.text),
    ).toEqual(["Which corner?", "Bottom right"]);
    expect(await states()).toEqual(["open", "addressed", "open"]);
  });

  it("a pin sent from a selection keeps the selected layers, in the chat and its thread", async () => {
    const region = { x: 0, y: 0, width: 200, height: 120 }; // over the text, which is not picked
    const draft = await saveDraft(fig, {
      text: "",
      pins: [{ key: "a", frameId: card, region, text: "This", nodeIds: [card] }],
    });
    expect(draft.pins[0]!.nodeIds).toEqual([card]);
    await sendTurn(fig, draft.id, "s-1");
    const thread = (await listFrameComments(fig, card)).find((c) => c.text === "This");
    expect(thread!.nodeIds).toEqual([card]);
  });

  it("the turn after a handoff names the new session to sign as", async () => {
    const draft = await saveDraft(fig, { text: "Again", pins: [] });
    const { prompt } = await sendTurn(fig, draft.id, "s-successor");
    expect(prompt).toContain("fromSessionId set to s-successor");
    expect(prompt).toContain('fromSessionId: "s-successor"');
  });

  it("the chat survives a sidecar restart", async () => {
    const before = await getChat(fig);
    closeAllDesignDocs(); // a fresh sidecar: nothing in memory but the files
    expect(await getChat(fig)).toEqual(before);
  });

  it("a turn's prompt inlines the pinned JSX only while it is short", async () => {
    const pin = { frameId: card, region: { x: 10, y: 10, width: 0, height: 0 }, text: "Tweak" };
    const send = async (key: string) =>
      (
        await sendTurn(
          fig,
          (await saveDraft(fig, { text: "", to: "s-1", pins: [{ key, ...pin }] })).id,
          "s-1",
        )
      ).prompt;
    await callDesignTool(fig, "set_text", { id: textId, text: "x".repeat(5000) });
    const long = await send("long");
    expect(long).not.toContain("xxxxx");
    expect(long).toContain("Start with design_call get_jsx");
    expect(long).toContain("do not call design_tools without a name");
    await callDesignTool(fig, "set_text", { id: textId, text: "Short" });
    expect(await send("short")).toContain("no need to read them again");
  });

  it("Send moves a draft pin onto its frame rebuilt under a new id, found by name", async () => {
    const draft = await saveDraft(fig, {
      text: "",
      pins: [
        { key: "r", frameId: card, region: { x: 5, y: 5, width: 0, height: 0 }, text: "Here" },
      ],
    });
    // An agent rebuilds the frame: same name, new id, the old one gone.
    const { clones } = (await callDesignTool(fig, "clone_nodes", { ids: [card] })) as {
      clones: { id: string }[];
    };
    const rebuilt = clones[0]!.id;
    await callDesignTool(fig, "delete_nodes", { ids: [card] });

    const sent = await sendTurn(fig, draft.id, "s-1");
    expect(sent.entry.pins[0]!.frameId).toBe(rebuilt);
    expect(await listFrameComments(fig, rebuilt)).toHaveLength(1);

    // A frame gone for good fails with a message the owner can act on.
    const orphan = await saveDraft(fig, {
      text: "",
      pins: [
        { key: "o", frameId: rebuilt, region: { x: 0, y: 0, width: 0, height: 0 }, text: "?" },
      ],
    });
    await callDesignTool(fig, "delete_nodes", { ids: [rebuilt] });
    await expect(sendTurn(fig, orphan.id, "s-1")).rejects.toThrow(/drop it again/);
  });

  it("reads the edit session for the Designs list without opening the .fig", async () => {
    // fig has sent turns by now, so getChat would parse it for the pin states.
    closeAllDesignDocs();
    expect(await lastEditSession(fig)).toBe("s-1");
    expect(openDocCount()).toBe(0);
    expect(await lastEditSession(join(dir, "designs", "never-edited.fig"))).toBeUndefined();
  });
});
