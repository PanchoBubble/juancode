import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { AddressInfo } from "node:net";
import { WebSocketServer, type WebSocket as WsSocket } from "ws";
import {
  ScreenMirror,
  applyChainFrame,
  applyHandoffFrame,
  chainForSession,
  chains,
  createChain,
  onChains,
  parseChain,
  setChainMember,
  subscribeChains,
  trackedPrs,
  supportsChains,
  heavyCancel,
  heavyMoveToFrontPriority,
  heavyQueue,
  heavySetPriority,
  heavySetSlots,
  onHeavyQueue,
  onPauseState,
  onSessionEvent,
  onSessionExit,
  onNativeConnection,
  onSessionScreen,
  parseHeavyQueue,
  parsePauseState,
  parseScreenFrame,
  parseStuckEvent,
  parseUsageSample,
  pauseAllSessions,
  pausedSessions,
  startActivityListener,
  stopActivityListener,
  subscribeHeavyQueue,
  supportsGlobalPause,
  supportsHeavyQueue,
  type ScreenFrame,
  type SessionActivityEvent,
} from "./native-events.ts";

function frame(over: Partial<ScreenFrame> = {}): ScreenFrame {
  return {
    sessionId: "s-1",
    reset: true,
    cols: 10,
    rows: 3,
    cursorX: 0,
    cursorY: 0,
    cursorVisible: true,
    alt: false,
    lines: [],
    ...over,
  };
}

describe("parseScreenFrame", () => {
  it("parses a full screen frame", () => {
    const parsed = parseScreenFrame({
      type: "screen",
      sessionId: "s-1",
      reset: true,
      cols: 80,
      rows: 24,
      cursorX: 3,
      cursorY: 5,
      cursorVisible: true,
      alt: false,
      lines: [{ row: 0, segs: [{ text: "hi", fg: 2, st: 1 }] }],
    });
    expect(parsed).not.toBeNull();
    expect(parsed?.sessionId).toBe("s-1");
    expect(parsed?.reset).toBe(true);
    expect(parsed?.cols).toBe(80);
    expect(parsed?.lines).toEqual([{ row: 0, segs: [{ text: "hi", fg: 2, st: 1 }] }]);
  });

  it("rejects non-screen and malformed frames", () => {
    expect(parseScreenFrame({ type: "output", sessionId: "s-1", data: "x" })).toBeNull();
    expect(parseScreenFrame({ type: "screen", sessionId: "s-1" })).toBeNull();
    expect(
      parseScreenFrame({ type: "screen", sessionId: "", cols: 1, rows: 1, lines: [] }),
    ).toBeNull();
    expect(
      parseScreenFrame({
        type: "screen",
        sessionId: "s-1",
        cols: 1,
        rows: 1,
        lines: [{ segs: "no" }],
      }),
    ).toBeNull();
  });
});

describe("ScreenMirror", () => {
  it("applies a snapshot then patches only listed rows", () => {
    const m = new ScreenMirror();
    m.apply(
      frame({
        lines: [
          { row: 0, segs: [{ text: "one" }] },
          { row: 1, segs: [{ text: "two" }] },
          { row: 2, segs: [] },
        ],
      }),
    );
    expect(m.text()).toBe("one\ntwo");
    m.apply(frame({ reset: false, lines: [{ row: 1, segs: [{ text: "TWO", st: 1 }] }] }));
    expect(m.lineText(0)).toBe("one");
    expect(m.lineText(1)).toBe("TWO");
    expect(m.line(1)).toEqual([{ text: "TWO", st: 1 }]);
  });

  it("a reset replaces the whole grid, dropping stale rows", () => {
    const m = new ScreenMirror();
    m.apply(frame({ lines: [{ row: 2, segs: [{ text: "stale" }] }] }));
    m.apply(frame({ lines: [{ row: 0, segs: [{ text: "fresh" }] }] }));
    expect(m.text()).toBe("fresh");
  });

  it("a geometry change resets even without the flag", () => {
    const m = new ScreenMirror();
    m.apply(frame({ lines: [{ row: 0, segs: [{ text: "wide" }] }] }));
    m.apply(frame({ reset: false, rows: 5, cols: 20, lines: [] }));
    expect(m.rows).toBe(5);
    expect(m.text()).toBe("");
  });

  it("ignores out-of-range rows and tracks cursor state", () => {
    const m = new ScreenMirror();
    m.apply(
      frame({
        reset: false,
        cursorX: 4,
        cursorY: 2,
        cursorVisible: false,
        lines: [{ row: 99, segs: [{ text: "x" }] }],
      }),
    );
    expect(m.text()).toBe("");
    expect(m.cursorX).toBe(4);
    expect(m.cursorY).toBe(2);
    expect(m.cursorVisible).toBe(false);
  });
});

// The live WS path: the shared native-events socket must (a) keep fanning out
// `activity` unchanged and (b) send `subscribeScreen`/`unsubscribeScreen` and
// route `screen` frames to per-session listeners.
describe("screen stream over the shared native WS", () => {
  let wss: WebSocketServer;
  let server: WsSocket | null = null;
  let received: Record<string, unknown>[];
  const prev = process.env.JUANCODE_API;

  beforeEach(async () => {
    server = null;
    received = [];
    wss = new WebSocketServer({ host: "127.0.0.1", port: 0 });
    wss.on("connection", (sock) => {
      server = sock;
      sock.on("message", (data) => received.push(JSON.parse(data.toString())));
    });
    await new Promise<void>((resolve) => wss.on("listening", () => resolve()));
    process.env.JUANCODE_API = `http://127.0.0.1:${(wss.address() as AddressInfo).port}`;
  });

  afterEach(async () => {
    stopActivityListener();
    for (const client of wss.clients) client.terminate();
    await new Promise<void>((resolve) => wss.close(() => resolve()));
    if (prev === undefined) delete process.env.JUANCODE_API;
    else process.env.JUANCODE_API = prev;
  });

  const until = async (cond: () => boolean) => {
    const deadline = Date.now() + 2000;
    while (!cond() && Date.now() < deadline) await new Promise((r) => setTimeout(r, 10));
    expect(cond()).toBe(true);
  };

  it("fans out exit metadata and connection recovery signals with removable listeners", async () => {
    server = null;
    const exits: { sessionId: string; dispatchId?: string }[] = [];
    let connections = 0;
    const offExit = onSessionExit((event) => exits.push(event));
    const offConnection = onNativeConnection(() => {
      connections++;
    });
    try {
      startActivityListener();
      await until(() => connections === 1 && server !== null);
      server!.send(
        JSON.stringify({
          type: "sessionMeta",
          session: { id: "child", status: "exited", dispatchId: "dispatch-1" },
        }),
      );
      server!.send(JSON.stringify({ type: "exit", sessionId: "child", exitCode: 0 }));
      await until(() => exits.length === 2);
      expect(exits).toEqual([
        { sessionId: "child", dispatchId: "dispatch-1", state: "exited", notify: true },
        { sessionId: "child", state: "exited", notify: true },
      ]);
      offExit();
      const activity: SessionActivityEvent[] = [];
      const offActivity = onSessionEvent((event) => activity.push(event));
      server!.send(JSON.stringify({ type: "exit", sessionId: "child" }));
      server!.send(
        JSON.stringify({ type: "activity", sessionId: "child", state: "idle", notify: false }),
      );
      await until(() => activity.length === 1);
      offActivity();
      expect(exits).toHaveLength(2);
    } finally {
      offExit();
      offConnection();
    }
  });

  it("subscribes, receives frames, and keeps activity fan-out intact", async () => {
    const activity: SessionActivityEvent[] = [];
    const frames: ScreenFrame[] = [];
    onSessionEvent((ev) => activity.push(ev));
    startActivityListener();
    await until(() => server !== null);

    // Prove the client socket is fully open (it can receive) before subscribing.
    server!.send(
      JSON.stringify({ type: "activity", sessionId: "s-1", state: "busy", notify: false }),
    );
    await until(() => activity.length === 1);

    const unsub = onSessionScreen("s-1", (f) => frames.push(f));
    await until(() => received.some((m) => m.type === "subscribeScreen"));
    expect(received.at(-1)).toEqual({ type: "subscribeScreen", sessionId: "s-1" });

    server!.send(
      JSON.stringify({
        type: "screen",
        sessionId: "s-1",
        reset: true,
        cols: 4,
        rows: 2,
        cursorX: 0,
        cursorY: 0,
        cursorVisible: true,
        alt: false,
        lines: [{ row: 0, segs: [{ text: "ok" }] }],
      }),
    );
    await until(() => frames.length === 1);
    const mirror = new ScreenMirror();
    mirror.apply(frames[0]!);
    expect(mirror.text()).toBe("ok");

    // Frames for other sessions don't reach this listener.
    server!.send(
      JSON.stringify({
        type: "screen",
        sessionId: "other",
        reset: true,
        cols: 1,
        rows: 1,
        lines: [],
      }),
    );
    // Activity keeps flowing alongside the screen stream.
    server!.send(
      JSON.stringify({ type: "activity", sessionId: "s-1", state: "idle", notify: true }),
    );
    await until(() => activity.length === 2);
    expect(frames.length).toBe(1);
    expect(activity[1]).toEqual({ sessionId: "s-1", state: "idle", notify: true });

    // A settle-edge broadcast carries the change rollup through; a malformed one
    // is dropped rather than thrown.
    server!.send(
      JSON.stringify({
        type: "activity",
        sessionId: "s-1",
        state: "idle",
        notify: true,
        changes: { files: 3, additions: 120, deletions: 44 },
      }),
    );
    server!.send(
      JSON.stringify({
        type: "activity",
        sessionId: "s-1",
        state: "busy",
        notify: false,
        changes: { files: "x" },
      }),
    );
    await until(() => activity.length === 4);
    expect(activity[2]).toEqual({
      sessionId: "s-1",
      state: "idle",
      notify: true,
      changes: { files: 3, additions: 120, deletions: 44 },
    });
    expect(activity[3]).toEqual({ sessionId: "s-1", state: "busy", notify: false });

    // A dispatch-correlated broadcast surfaces the dispatchId; a non-string one
    // is dropped like any other malformed optional.
    server!.send(
      JSON.stringify({
        type: "activity",
        sessionId: "s-1",
        state: "idle",
        notify: true,
        dispatchId: "d-7",
      }),
    );
    server!.send(
      JSON.stringify({
        type: "activity",
        sessionId: "s-1",
        state: "busy",
        notify: false,
        dispatchId: 42,
      }),
    );
    await until(() => activity.length === 6);
    expect(activity[4]).toEqual({
      sessionId: "s-1",
      state: "idle",
      notify: true,
      dispatchId: "d-7",
    });
    expect(activity[5]).toEqual({ sessionId: "s-1", state: "busy", notify: false });

    unsub();
    await until(() => received.some((m) => m.type === "unsubscribeScreen"));
  });
});

describe("parseStuckEvent", () => {
  const frame = {
    type: "stuck",
    sessionId: "aaaa",
    kind: "repeat",
    tool: "Bash",
    run: 5,
    quietMs: 0,
    advice: "called `Bash` 5 times in a row",
    dispatchId: "d1",
  };

  it("reads a repeat advisory whole", () => {
    expect(parseStuckEvent(frame)).toEqual({
      sessionId: "aaaa",
      kind: "repeat",
      tool: "Bash",
      run: 5,
      quietMs: 0,
      advice: "called `Bash` 5 times in a row",
      dispatchId: "d1",
    });
  });

  it("reads a stall advisory, which carries no tool", () => {
    const ev = parseStuckEvent({
      type: "stuck",
      sessionId: "aaaa",
      kind: "stall",
      run: 0,
      quietMs: 660000,
      advice: "wedged",
    });
    expect(ev).toEqual({
      sessionId: "aaaa",
      kind: "stall",
      run: 0,
      quietMs: 660000,
      advice: "wedged",
    });
  });

  it("drops anything that is not one", () => {
    expect(parseStuckEvent({ ...frame, type: "activity" })).toBeNull();
    expect(parseStuckEvent({ ...frame, kind: "wedged" })).toBeNull();
    expect(parseStuckEvent({ ...frame, sessionId: "" })).toBeNull();
    expect(parseStuckEvent({ ...frame, advice: 7 })).toBeNull();
  });
});

describe("parsePauseState", () => {
  it("reads the set, and drops anything that is not one", () => {
    expect(parsePauseState({ type: "pauseState", paused: ["a", "b"] })).toEqual(["a", "b"]);
    expect(parsePauseState({ type: "pauseState", paused: [] })).toEqual([]);
    expect(parsePauseState({ type: "activity", paused: ["a"] })).toBeNull();
    expect(parsePauseState({ type: "pauseState" })).toBeNull();
  });

  it("keeps only the ids, so one junk entry does not poison the set", () => {
    expect(parsePauseState({ type: "pauseState", paused: ["a", 7, null, "b"] })).toEqual([
      "a",
      "b",
    ]);
  });
});

// The endpoint owns the paused set and publishes it; this module mirrors the last
// frame it was sent and never keeps a tally of its own.
describe("global pause over the shared native WS", () => {
  let wss: WebSocketServer;
  let server: WsSocket | null = null;
  let received: Record<string, unknown>[];
  const prev = process.env.JUANCODE_API;

  beforeEach(async () => {
    received = [];
    server = null;
    wss = new WebSocketServer({ host: "127.0.0.1", port: 0 });
    wss.on("connection", (sock) => {
      server = sock;
      sock.on("message", (data) => received.push(JSON.parse(data.toString())));
    });
    await new Promise<void>((resolve) => wss.on("listening", () => resolve()));
    process.env.JUANCODE_API = `http://127.0.0.1:${(wss.address() as AddressInfo).port}`;
  });

  afterEach(async () => {
    stopActivityListener();
    await new Promise<void>((resolve) => wss.close(() => resolve()));
    if (prev === undefined) delete process.env.JUANCODE_API;
    else process.env.JUANCODE_API = prev;
  });

  const until = async (cond: () => boolean) => {
    const deadline = Date.now() + 2000;
    while (!cond() && Date.now() < deadline) await new Promise((r) => setTimeout(r, 10));
    expect(cond()).toBe(true);
  };

  it("fails closed before the handshake, then follows what the endpoint publishes", async () => {
    const seen: string[][] = [];
    onPauseState((p) => seen.push(p));
    // Nothing sent, nothing claimed: a client that guessed here would offer a button
    // on a core with no frame behind it.
    expect(supportsGlobalPause()).toBe(false);
    expect(pauseAllSessions()).toBe(false);

    startActivityListener();
    await until(() => server !== null);
    server!.send(
      JSON.stringify({ type: "serverInfo", protocolVersion: 1, capabilities: ["globalPause"] }),
    );
    await until(() => supportsGlobalPause());

    server!.send(JSON.stringify({ type: "pauseState", paused: ["s1", "s2"] }));
    await until(() => (pausedSessions() ?? []).length === 2);
    expect(seen.at(-1)).toEqual(["s1", "s2"]);

    expect(pauseAllSessions()).toBe(true);
    await until(() => received.some((m) => m.type === "pauseAll"));
  });

  it("says nothing about a core that does not advertise the capability", async () => {
    startActivityListener();
    await until(() => server !== null);
    server!.send(
      JSON.stringify({ type: "serverInfo", protocolVersion: 1, capabilities: ["screen"] }),
    );
    // Give the frame a beat to land before asserting on the absence of an effect.
    await new Promise((r) => setTimeout(r, 50));
    expect(supportsGlobalPause()).toBe(false);
    expect(pauseAllSessions()).toBe(false);
    expect(received.some((m) => m.type === "pauseAll")).toBe(false);
  });
});

describe("parseUsageSample", () => {
  const meta = (usage: Record<string, unknown> | null, extra: Record<string, unknown> = {}) => ({
    type: "sessionMeta",
    sessionId: "s1",
    session: { id: "s1", title: "t", usage, ...extra },
  });

  it("lifts tokens, cost and context off a sessionMeta frame", () => {
    const sample = parseUsageSample(
      meta({
        inputTokens: 10,
        outputTokens: 20,
        cacheReadTokens: 150_000,
        cacheWriteTokens: 0,
        totalTokens: 150_030,
        costUsd: 1.25,
        contextTokens: 160_000,
        contextWindow: 200_000,
      }),
    )!;
    expect(sample.sessionId).toBe("s1");
    expect(sample.totalTokens).toBe(150_030);
    expect(sample.costUsd).toBe(1.25);
    expect(sample.contextFraction).toBeCloseTo(0.8);
  });

  it("leaves the fraction absent when either half is missing", () => {
    const noWindow = parseUsageSample(meta({ totalTokens: 5, contextTokens: 4 }))!;
    expect(noWindow.contextFraction).toBeUndefined();
    const zeroWindow = parseUsageSample(
      meta({ totalTokens: 5, contextTokens: 4, contextWindow: 0 }),
    )!;
    expect(zeroWindow.contextWindow).toBeUndefined();
    expect(zeroWindow.contextFraction).toBeUndefined();
  });

  it("carries the dispatch id so an alert can reach its chat", () => {
    const sample = parseUsageSample(meta({ totalTokens: 1 }, { dispatchId: "d1" }))!;
    expect(sample.dispatchId).toBe("d1");
  });

  it("drops frames that are not a sessionMeta carrying usage", () => {
    expect(parseUsageSample({ type: "activity", sessionId: "s1" })).toBeNull();
    expect(parseUsageSample(meta(null))).toBeNull();
    expect(parseUsageSample(meta({ inputTokens: 3 }))).toBeNull();
    expect(
      parseUsageSample({ type: "sessionMeta", session: { usage: { totalTokens: 1 } } }),
    ).toBeNull();
  });
});

// The registry belongs to the core; this module mirrors the last `heavyQueue` frame
// and never reads a directory of its own.
describe("heavy queue over the shared native WS", () => {
  let wss: WebSocketServer;
  let server: WsSocket | null = null;
  let received: Record<string, unknown>[];
  const prev = process.env.JUANCODE_API;

  beforeEach(async () => {
    received = [];
    server = null;
    wss = new WebSocketServer({ host: "127.0.0.1", port: 0 });
    wss.on("connection", (sock) => {
      server = sock;
      sock.on("message", (data) => received.push(JSON.parse(data.toString())));
    });
    await new Promise<void>((resolve) => wss.on("listening", () => resolve()));
    process.env.JUANCODE_API = `http://127.0.0.1:${(wss.address() as AddressInfo).port}`;
  });

  afterEach(async () => {
    stopActivityListener();
    await new Promise<void>((resolve) => wss.close(() => resolve()));
    if (prev === undefined) delete process.env.JUANCODE_API;
    else process.env.JUANCODE_API = prev;
  });

  const until = async (cond: () => boolean) => {
    const deadline = Date.now() + 2000;
    while (!cond() && Date.now() < deadline) await new Promise((r) => setTimeout(r, 10));
    expect(cond()).toBe(true);
  };

  const snapshot = {
    type: "heavyQueue",
    slots: 1,
    workerCap: 4,
    running: [{ pid: 1, prio: 0, since: 10, slot: 1, cmd: "cargo build", cwd: "/repo/a" }],
    waiting: [{ pid: 2, prio: 0, since: 20, slot: 0, cmd: "cargo build", cwd: "/repo/b" }],
  };

  it("fails closed before the handshake, then mirrors what the core publishes", async () => {
    const seen: number[][] = [];
    onHeavyQueue((q) => seen.push(q.waiting.map((j) => j.pid)));
    // Nothing sent, nothing claimed: a phone that guessed here would draw a queue
    // on a core with no frame behind it.
    expect(supportsHeavyQueue()).toBe(false);
    expect(subscribeHeavyQueue()).toBe(false);
    expect(heavySetSlots(2)).toBe(false);

    startActivityListener();
    await until(() => server !== null);
    server!.send(
      JSON.stringify({ type: "serverInfo", protocolVersion: 1, capabilities: ["heavyQueue"] }),
    );
    await until(() => supportsHeavyQueue());

    expect(subscribeHeavyQueue()).toBe(true);
    await until(() => received.some((m) => m.type === "heavyQueueSubscribe"));
    // Idempotent per connection: the core answers one subscribe with the whole queue.
    expect(subscribeHeavyQueue()).toBe(true);
    expect(received.filter((m) => m.type === "heavyQueueSubscribe")).toHaveLength(1);

    server!.send(JSON.stringify(snapshot));
    await until(() => heavyQueue() !== null);
    expect(seen.at(-1)).toEqual([2]);
    expect(heavyQueue()?.running.map((j) => j.pid)).toEqual([1]);
    expect(heavyQueue()?.slots).toBe(1);

    expect(heavySetPriority(2, 5)).toBe(true);
    await until(() => received.some((m) => m.type === "heavySetPriority" && m.prio === 5));
    expect(heavyCancel(2)).toBe(true);
    await until(() => received.some((m) => m.type === "heavyCancel" && m.pid === 2));
  });

  it("sends nothing to a core that does not advertise the capability", async () => {
    startActivityListener();
    await until(() => server !== null);
    server!.send(
      JSON.stringify({ type: "serverInfo", protocolVersion: 1, capabilities: ["screen"] }),
    );
    await new Promise((r) => setTimeout(r, 50));
    expect(supportsHeavyQueue()).toBe(false);
    expect(heavyCancel(2)).toBe(false);
    expect(received.some((m) => String(m.type).startsWith("heavy"))).toBe(false);
  });
});

describe("parseHeavyQueue", () => {
  it("drops a frame that is not one, and a row with no pid", () => {
    expect(parseHeavyQueue({ type: "queue", slots: 1 })).toBeNull();
    expect(parseHeavyQueue({ type: "heavyQueue" })).toBeNull();
    const queue = parseHeavyQueue({
      type: "heavyQueue",
      slots: 2,
      running: [],
      // The pid is the id, the registry filename and the thing a cancel names, so a
      // row without one is not addressable and is not a job.
      waiting: [{ prio: 1 }, { pid: 7, prio: 3, since: 5, slot: 0, cmd: "c", cwd: "/w" }],
    });
    expect(queue?.waiting.map((j) => j.pid)).toEqual([7]);
    // An absent workerCap is the wrapper's own default rather than zero: a client
    // that drew 0 would be reporting a cap nothing applies.
    expect(queue?.workerCap).toBe(4);
    expect(queue?.waiting[0]?.child).toBeUndefined();
  });

  it("turns 'run this next' into one better than the best queued priority", () => {
    expect(heavyMoveToFrontPriority({ slots: 1, workerCap: 4, running: [], waiting: [] })).toBe(1);
    expect(
      heavyMoveToFrontPriority({
        slots: 1,
        workerCap: 4,
        running: [],
        waiting: [
          { pid: 1, prio: 4, since: 1, slot: 0, cmd: "c", cwd: "/w" },
          { pid: 2, prio: 0, since: 2, slot: 0, cmd: "c", cwd: "/w" },
        ],
      }),
    ).toBe(5);
  });
});

// The book belongs to the core; this module mirrors it from whole frames and sends
// every write correlated on a requestId.
describe("chains over the shared native WS", () => {
  let wss: WebSocketServer;
  let server: WsSocket | null = null;
  let received: Record<string, unknown>[];
  const prev = process.env.JUANCODE_API;

  beforeEach(async () => {
    received = [];
    server = null;
    wss = new WebSocketServer({ host: "127.0.0.1", port: 0 });
    wss.on("connection", (sock) => {
      server = sock;
      sock.on("message", (data) => received.push(JSON.parse(data.toString())));
    });
    await new Promise<void>((resolve) => wss.on("listening", () => resolve()));
    process.env.JUANCODE_API = `http://127.0.0.1:${(wss.address() as AddressInfo).port}`;
  });

  afterEach(async () => {
    stopActivityListener();
    await new Promise<void>((resolve) => wss.close(() => resolve()));
    if (prev === undefined) delete process.env.JUANCODE_API;
    else process.env.JUANCODE_API = prev;
  });

  const until = async (cond: () => boolean) => {
    const deadline = Date.now() + 2000;
    while (!cond() && Date.now() < deadline) await new Promise((r) => setTimeout(r, 10));
    expect(cond()).toBe(true);
  };

  it("subscribes to trackedPrs on the handshake, once per socket, before any poll asks", async () => {
    const hello = JSON.stringify({
      type: "serverInfo",
      protocolVersion: 1,
      capabilities: ["trackedPrs"],
    });
    const subs = () => received.filter((m) => m.type === "subscribeTrackedPrs").length;
    startActivityListener();
    await until(() => server !== null);
    server!.send(hello);
    await until(() => subs() === 1);
    // The first reader finds the list already requested and does not ask again.
    expect(trackedPrs()).toBeNull();
    expect(subs()).toBe(1);
    server!.send(JSON.stringify({ type: "trackedPrs", tracked: [] }));
    await until(() => trackedPrs() !== null);

    // A reconnect drops the list and the subscription; the next handshake renews both.
    const first = server;
    server!.close();
    await until(() => server !== first && server !== null);
    server!.send(hello);
    await until(() => subs() === 2);
    expect(trackedPrs()).toBeNull();
  });

  it("fails closed before the handshake, then mirrors the book and correlates writes", async () => {
    const seen: string[][] = [];
    onChains((book) => seen.push(book.map((c) => c.slug)));
    expect(supportsChains()).toBe(false);
    expect(subscribeChains()).toBe(false);
    expect(await createChain("a")).toEqual({ ok: false, op: "create", error: "chain-unavailable" });

    startActivityListener();
    await until(() => server !== null);
    server!.send(
      JSON.stringify({ type: "serverInfo", protocolVersion: 1, capabilities: ["chains"] }),
    );
    // A watcher is registered, so the handshake itself sends the subscribe.
    await until(() => received.some((m) => m.type === "subscribeChains"));
    expect(subscribeChains()).toBe(true);
    expect(received.filter((m) => m.type === "subscribeChains")).toHaveLength(1);
    // A daemon without `chainHandoffs` is never asked for them.
    expect(received.some((m) => m.type === "subscribeHandoffs")).toBe(false);

    server!.send(JSON.stringify({ type: "chains", chains: [] }));
    await until(() => chains() !== null);

    const pending = setChainMember({ kind: "session", ref: "s-1", slug: "auth" });
    await until(() => received.some((m) => m.type === "setChainMember"));
    const sent = received.find((m) => m.type === "setChainMember")!;
    expect(sent).toMatchObject({ kind: "session", ref: "s-1", slug: "auth" });
    // An answer for somebody else's request settles nothing.
    server!.send(
      JSON.stringify({ type: "chainResult", requestId: "other", op: "setMember", ok: true }),
    );
    server!.send(
      JSON.stringify({
        type: "chainResult",
        requestId: sent.requestId,
        op: "setMember",
        slug: "auth",
        ok: false,
        error: "chain-not-found",
      }),
    );
    expect(await pending).toEqual({
      ok: false,
      op: "setMember",
      slug: "auth",
      error: "chain-not-found",
    });

    server!.send(
      JSON.stringify({
        type: "chain",
        chain: {
          slug: "auth",
          state: "active",
          createdAt: 1,
          closedAt: null,
          members: [{ kind: "session", ref: "s-1", addedAt: 2 }],
        },
      }),
    );
    await until(() => chainForSession("s-1")?.slug === "auth");
    server!.send(JSON.stringify({ type: "chainRemoved", slug: "auth" }));
    await until(() => chainForSession("s-1") === null);
    expect(seen.at(-1)).toEqual([]);
  });
});

describe("applyHandoffFrame", () => {
  const record = (id: string, state = "pending") => ({
    id,
    chainSlug: "auth",
    source: { kind: "session", sessionId: "s-1" },
    target: { kind: "human" },
    summary: "Pick one",
    createdAt: 1,
    updatedAt: 1,
    state,
    delivery: "sent",
  });

  it("replaces on the whole history, upserts one record, and drops malformed ones", () => {
    let book = applyHandoffFrame(null, {
      type: "handoffs",
      handoffs: [record("h1"), { id: "bad", target: { kind: "robot" } }],
    });
    expect(book?.map((h) => h.id)).toEqual(["h1"]);
    book = applyHandoffFrame(book, { type: "handoff", handoff: record("h2") });
    book = applyHandoffFrame(book, {
      type: "handoff",
      handoff: { ...record("h1", "closed"), closureReason: "yes", delivery: "not_sent" },
    });
    expect(book?.map((h) => [h.id, h.state, h.closureReason, h.delivery])).toEqual([
      ["h1", "closed", "yes", "not_sent"],
      ["h2", "pending", undefined, "sent"],
    ]);
    const uncertain = applyHandoffFrame(book, {
      type: "handoff",
      handoff: { ...record("h1", "closed"), delivery: "submitting" },
    });
    expect(uncertain?.find((h) => h.id === "h1")?.delivery).toBe("submitting");
    expect(applyHandoffFrame(book, { type: "chains", chains: [] })).toBeNull();
  });
});

describe("applyChainFrame", () => {
  const chain = (slug: string, refs: string[] = []) => ({
    slug,
    state: "active",
    createdAt: 1,
    closedAt: null,
    members: refs.map((ref) => ({ kind: "session", ref, addedAt: 1 })),
  });

  it("converges on the last whole frame for each slug, whatever the order", () => {
    let book = applyChainFrame(null, { type: "chain", chain: chain("a", ["s-1"]) });
    book = applyChainFrame(book, { type: "chains", chains: [chain("a", ["s-1"]), chain("b")] });
    // A move: the chain it joined, then the chain it left, each whole.
    book = applyChainFrame(book, { type: "chain", chain: chain("b", ["s-1"]) });
    book = applyChainFrame(book, { type: "chain", chain: chain("a") });
    expect(book?.map((c) => [c.slug, c.members.map((m) => m.ref)])).toEqual([
      ["a", []],
      ["b", ["s-1"]],
    ]);
    book = applyChainFrame(book, { type: "chainRemoved", slug: "a" });
    expect(book?.map((c) => c.slug)).toEqual(["b"]);
    expect(applyChainFrame(book, { type: "heavyQueue" })).toBeNull();
  });

  it("drops a member of a kind it does not know rather than the whole chain", () => {
    const parsed = parseChain({
      slug: "a",
      state: "inactive",
      closedAt: 5,
      members: [
        { kind: "jira", ref: "X-1" },
        { kind: "beads", ref: "juancode-dbo.1", title: "Chains core" },
      ],
    });
    expect(parsed).toEqual({
      slug: "a",
      state: "inactive",
      createdAt: 0,
      closedAt: 5,
      members: [{ kind: "beads", ref: "juancode-dbo.1", title: "Chains core", addedAt: 0 }],
    });
    expect(parseChain({ state: "active" })).toBeNull();
  });

  it("reads a chain's name, brief and pinnedAt, and leaves them off for an old daemon", () => {
    expect(
      parseChain({ slug: "a", name: "A", brief: "why", pinnedAt: 7, members: [] }),
    ).toMatchObject({ name: "A", brief: "why", pinnedAt: 7 });
    const old = parseChain({ slug: "a", members: [] });
    expect(old).not.toHaveProperty("brief");
    expect(old).not.toHaveProperty("pinnedAt");
  });

  it("keeps a nested chain's parent and leaves a top-level chain without one", () => {
    expect(parseChain({ slug: "child", parent: "epic", members: [] })?.parent).toBe("epic");
    expect(parseChain({ slug: "top", members: [] })).not.toHaveProperty("parent");
  });

  it("reads a session member's ticket when present and omits it otherwise", () => {
    const parsed = parseChain({
      slug: "loop",
      members: [
        { kind: "session", ref: "s-1", role: "implementer", ticket: "juancode-irrp", addedAt: 1 },
        { kind: "session", ref: "s-2", addedAt: 2 },
      ],
    });
    expect(parsed?.members[0]?.ticket).toBe("juancode-irrp");
    expect(parsed?.members[1]).not.toHaveProperty("ticket");
  });
});
