import { describe, expect, it } from "vitest";

import type { Chain, HandoffInput, SessionActivityEvent } from "./native-events.ts";
import type { SessionMessage } from "./session-reads.ts";
import {
  extractHandoffNote,
  HANDOFF_BEGIN,
  HANDOFF_END,
  handOffSession,
  handoffInFlight,
  HandoffRefused,
  handoffReady,
  handoffRequestPrompt,
  parseHandoffSources,
  type HandoffDeps,
  type HandoffSource,
} from "./session-handoff.ts";

const NOTE = "Goal: ship X.\nNext: run the tests at src/a.ts:12.";

const SOURCE: HandoffSource = {
  id: "old-session",
  title: "Fix the thing",
  provider: "claude",
  cwd: "/repo",
  worktreePath: "/repo-worktrees/slot-01",
  skipPermissions: true,
  status: "running",
  kind: "agent",
};

type State = SessionActivityEvent["state"];

/** A fake world: one session whose agent answers the queued request with `reply`
 *  (or goes to `answerState` instead), and a core that records every write. */
function world(opts: {
  source?: HandoffSource | null;
  state?: State;
  reply?: string | null;
  answerState?: State;
  book?: Chain[];
  supported?: boolean;
  createFails?: boolean;
  /** What the transcript says the last turn ran on; `null` for a transcript that is silent. */
  transcriptModel?: string | null;
  /** The agent runs the ready curl after replying, as the request asks. */
  signalsReady?: boolean;
  /** Codex runs the callback as a tool call before emitting its final reply. */
  signalsBeforeReply?: boolean;
  /** The reply only lands after this many ms (a turn that outlasts the wait). */
  replyAfterMs?: number;
}) {
  let state: State = opts.state ?? "idle";
  const messages: SessionMessage[] = [
    { seq: 1, role: "user", text: "start" },
    // An old note from before the request must never be taken for the reply.
    { seq: 2, role: "assistant", text: `${HANDOFF_BEGIN}\nstale\n${HANDOFF_END}` },
  ];
  const listeners: ((ev: SessionActivityEvent) => void)[] = [];
  const queued: string[] = [];
  const creates: Record<string, unknown>[] = [];
  const chainsCreated: { id: string; name: string }[] = [];
  const members: { ref: string; slug: string }[] = [];
  const handoffs: HandoffInput[] = [];
  const slept: string[] = [];
  const followed: string[] = [];
  let ids = 0;

  const settle = (next: State) => {
    state = next;
    for (const l of listeners) l({ sessionId: SOURCE.id, state: next, notify: false });
  };

  const deps: HandoffDeps = {
    source: async () => (opts.source === undefined ? SOURCE : opts.source),
    supported: () => opts.supported ?? true,
    activity: () => state,
    subscribe: (l) => {
      listeners.push(l);
      return () => listeners.splice(listeners.indexOf(l), 1);
    },
    messages: async () => [...messages],
    model: async () =>
      opts.transcriptModel === null ? undefined : (opts.transcriptModel ?? "claude-opus-5-5"),
    queue: async (_id, text) => {
      queued.push(text);
      // The queue delivers on idle; the agent works, then settles.
      setTimeout(() => {
        messages.push({ seq: messages.length + 1, role: "user", text });
        settle("busy");
        if (opts.signalsBeforeReply) void handoffReady(SOURCE.id, deps).catch(() => {});
        setTimeout(() => {
          if (opts.reply !== null) {
            messages.push({
              seq: messages.length + 1,
              role: "assistant",
              text: opts.reply ?? `Here it is.\n${HANDOFF_BEGIN}\n${NOTE}\n${HANDOFF_END}`,
            });
          }
          settle(opts.answerState ?? "idle");
          if (opts.signalsReady) void handoffReady(SOURCE.id, deps).catch(() => {});
        }, opts.replyAfterMs ?? 5);
      }, 5);
    },
    create: async (frame) => {
      creates.push(frame);
      return opts.createFails
        ? { kind: "rejected", message: "bad path" }
        : { kind: "created", sessionId: "new-session" };
    },
    book: async () => opts.book ?? [],
    createChain: async (id, name) => {
      chainsCreated.push({ id, name });
      return { ok: true, op: "create", slug: id };
    },
    setMember: async (m) => {
      members.push({ ref: m.ref, slug: m.slug });
      return { ok: true, op: "setMember" };
    },
    createHandoff: async (h) => {
      handoffs.push(h);
      return { ok: true, op: "create", id: h.id };
    },
    sleep: (id) => {
      slept.push(id);
      return true;
    },
    follow: async (from, to) => {
      followed.push(`${from}->${to} (slept: ${slept.length})`);
      return ["follower"];
    },
    newId: () => `id-${++ids}`,
    recheckMs: 2,
  };
  return { deps, queued, creates, chainsCreated, members, handoffs, slept, followed };
}

describe("extractHandoffNote", () => {
  it("takes the text between the last pair of markers", () => {
    const text = `quoting ${HANDOFF_BEGIN} … ${HANDOFF_END}\n${HANDOFF_BEGIN}\n  the note \n${HANDOFF_END}\nbye`;
    expect(extractHandoffNote(text)).toBe("the note");
  });

  it("is null without both markers or with an empty note", () => {
    expect(extractHandoffNote("no markers")).toBeNull();
    expect(extractHandoffNote(`${HANDOFF_BEGIN} only the start`)).toBeNull();
    expect(extractHandoffNote(`${HANDOFF_BEGIN}\n  \n${HANDOFF_END}`)).toBeNull();
  });

  it("asks for a short note with the markers, on one line", () => {
    const prompt = handoffRequestPrompt("old-session");
    expect(prompt).toContain("/api/sessions/old-session/handoff/ready");
    expect(prompt).toContain(HANDOFF_BEGIN);
    expect(prompt).toContain(HANDOFF_END);
    expect(prompt).toContain("at most 60 lines");
    expect(prompt).not.toContain("\n");
  });
});

describe("handOffSession", () => {
  it("collects the note, spawns the successor with it, records the handoff and sleeps the old one", async () => {
    const w = world({});
    const outcome = await handOffSession("old", w.deps);

    expect(w.queued).toEqual([handoffRequestPrompt("old-session")]);
    expect(outcome.note).toBe(NOTE);
    expect(outcome.successorId).toBe("new-session");
    expect(outcome.warnings).toEqual([]);

    const [create] = w.creates;
    expect(create).toMatchObject({
      type: "create",
      provider: "claude",
      cwd: "/repo-worktrees/slot-01",
      skipPermissions: true,
      model: "claude-opus-5-5",
      // The daemon moves the dispatcher, chain role and worktree over (juancode-8yb5).
      successorOf: "old-session",
    });
    expect(create!.initialInput).toContain(NOTE);
    expect(create!.isolateWorktree).toBeUndefined();

    // No chain before: one is made for the old session, and both sessions join it.
    expect(w.chainsCreated).toEqual([{ id: "id-1", name: "Fix the thing (slot-01)" }]);
    expect(w.members).toEqual([
      { ref: "old-session", slug: "id-1" },
      { ref: "new-session", slug: "id-1" },
    ]);
    expect(w.handoffs).toEqual([
      {
        id: "id-2",
        chainSlug: "id-1",
        source: { kind: "session", sessionId: "old-session" },
        target: { kind: "session", sessionId: "new-session" },
        summary: NOTE,
      },
    ]);
    expect(w.slept).toEqual(["old-session"]);
    expect(outcome.slept).toBe(true);
    // Whoever followed the old session follows the successor, before the sleep's exit
    // could reach them (juancode-1fgy).
    expect(w.followed).toEqual(["old-session->new-session (slept: 0)"]);
  });

  it("reuses the chain the old session is already in", async () => {
    const book: Chain[] = [
      {
        slug: "auth",
        state: "active",
        createdAt: 0,
        closedAt: null,
        members: [{ kind: "session", ref: "old-session", addedAt: 0 }],
      },
    ];
    const w = world({ book });
    const outcome = await handOffSession("old", w.deps);
    expect(outcome.chainSlug).toBe("auth");
    expect(w.chainsCreated).toEqual([]);
    expect(w.members).toEqual([{ ref: "new-session", slug: "auth" }]);
    expect(w.handoffs[0]!.chainSlug).toBe("auth");
  });

  it("refuses, spawning nothing, when the agent signals ready without a note", async () => {
    const w = world({ reply: "I'd rather keep going.", signalsReady: true });
    await expect(handOffSession("old", w.deps)).rejects.toThrow(/without a handoff note/);
    expect(w.creates).toEqual([]);
    expect(w.handoffs).toEqual([]);
    expect(w.slept).toEqual([]);
  });

  it("refuses when the agent stops to ask for input instead", async () => {
    const w = world({ reply: null, answerState: "waiting_input" });
    await expect(handOffSession("old", w.deps)).rejects.toThrow(/ask for input/);
    expect(w.creates).toEqual([]);
    expect(w.slept).toEqual([]);
  });

  it("refuses up front when the session is already waiting for input", async () => {
    const w = world({ state: "waiting_input" });
    await expect(handOffSession("old", w.deps)).rejects.toThrow(/waiting for input/);
    expect(w.queued).toEqual([]);
  });

  it("refuses a session that is not running, or a core without handoffs", async () => {
    await expect(
      handOffSession("old", world({ source: { ...SOURCE, status: "exited" } }).deps),
    ).rejects.toThrow(/not running/);
    await expect(handOffSession("old", world({ supported: false }).deps)).rejects.toThrow(
      /does not record handoffs/,
    );
    await expect(handOffSession("old", world({ source: null }).deps)).rejects.toBeInstanceOf(
      HandoffRefused,
    );
  });

  it("leaves the old session running and returns the note when the spawn fails", async () => {
    const w = world({ createFails: true });
    await expect(handOffSession("old", w.deps)).rejects.toThrow(/bad path[\s\S]*Goal: ship X/);
    expect(w.handoffs).toEqual([]);
    expect(w.slept).toEqual([]);
  });

  it("times out when the request never gets an answer", async () => {
    const w = world({ state: "busy" });
    w.deps.queue = async () => {};
    await expect(handOffSession("old", w.deps, { timeoutMs: 20 })).rejects.toThrow(/Timed out/);
  });

  it("finishes on the agent's ready signal even while activity still reads busy", async () => {
    const w = world({ signalsReady: true, answerState: "busy" });
    const outcome = await handOffSession("old", w.deps);
    expect(outcome.successorId).toBe("new-session");
    expect(w.slept).toEqual(["old-session"]);
  });

  it("waits for Codex to publish its final note after an early ready signal", async () => {
    const w = world({
      source: { ...SOURCE, provider: "codex" },
      transcriptModel: "gpt-6.2-sol",
      signalsBeforeReply: true,
      replyAfterMs: 40,
    });
    const outcome = await handOffSession("old", w.deps, { timeoutMs: 1_000 });
    expect(outcome.successorId).toBe("new-session");
    expect(w.creates).toHaveLength(1);
    expect(w.creates[0]).toMatchObject({ provider: "codex", model: "gpt-6.2-sol" });
    expect(w.creates[0]!.initialInput).toContain(NOTE);
    expect(w.slept).toEqual(["old-session"]);
  });

  it("waits for the note when ready arrives after the original request times out", async () => {
    const w = world({ replyAfterMs: 80 });
    await expect(handOffSession("old", w.deps, { timeoutMs: 20 })).rejects.toThrow(/Timed out/);
    expect(w.creates).toEqual([]);
    expect(await handoffReady("old", w.deps)).toBe("signalled");
    const outcome = await handOffSession("old", w.deps);
    expect(outcome).toMatchObject({ successorId: "new-session", note: NOTE });
    expect(w.queued).toHaveLength(1);
    expect(w.creates).toHaveLength(1);
  });

  it("a late ready signal completes a handoff whose wait already gave up", async () => {
    const w = world({ replyAfterMs: 40 });
    await expect(handOffSession("old", w.deps, { timeoutMs: 20 })).rejects.toThrow(/Timed out/);
    expect(w.creates).toEqual([]);
    await new Promise((r) => setTimeout(r, 60));
    const outcome = await handoffReady("old", w.deps);
    expect(outcome).not.toBe("signalled");
    expect(w.creates).toHaveLength(1);
    expect(w.creates[0]!.initialInput).toContain(NOTE);
    expect(w.slept).toEqual(["old-session"]);
  });

  it("a late ready signal ignores a note from before the request", async () => {
    const w = world({ reply: "no note here", replyAfterMs: 40 });
    await expect(handOffSession("old", w.deps, { timeoutMs: 20 })).rejects.toThrow(/Timed out/);
    await new Promise((r) => setTimeout(r, 60));
    expect(await handoffReady("old", w.deps)).toBe("signalled");
    await expect(handOffSession("old", w.deps)).rejects.toThrow(/without a handoff note/);
    expect(w.creates).toEqual([]);
  });

  it("joins a handoff already in flight instead of asking twice", async () => {
    const w = world({});
    const [a, b] = await Promise.all([
      handOffSession("old", w.deps),
      handOffSession("old", w.deps),
    ]);
    expect(a).toBe(b);
    expect(w.queued).toHaveLength(1);
  });
});

describe("handOffSession with a chosen provider and model", () => {
  const source = { ...SOURCE, preset: "review", pinnedModel: "claude-opus-5-5" };

  it("starts that provider with that model and nothing of the old CLI's", async () => {
    const w = world({ source });
    await handOffSession("old", w.deps, { provider: "codex", model: "gpt-6-luna" });
    expect(w.creates[0]).toMatchObject({ provider: "codex", model: "gpt-6-luna" });
    expect(w.creates[0]).not.toHaveProperty("preset");
  });

  it("leaves the model to the CLI when only the provider changes", async () => {
    const w = world({ source });
    await handOffSession("old", w.deps, { provider: "codex" });
    expect(w.creates[0]).not.toHaveProperty("model");
  });

  it("takes a chosen model over the transcript's on the same provider", async () => {
    const w = world({ source });
    await handOffSession("old", w.deps, { model: "haiku" });
    expect(w.creates[0]).toMatchObject({ provider: "claude", model: "haiku", preset: "review" });
  });

  it("keeps the choice for a note that arrives after the wait gave up", async () => {
    const w = world({ source, replyAfterMs: 40 });
    await expect(
      handOffSession("old", w.deps, { provider: "codex", timeoutMs: 10 }),
    ).rejects.toThrow(HandoffRefused);
    await new Promise((r) => setTimeout(r, 60));
    await handoffReady("old", w.deps);
    expect(w.creates[0]).toMatchObject({ provider: "codex" });
  });

  it("refuses a different choice while one is running, instead of dropping it", async () => {
    const w = world({ source });
    const first = handOffSession("old", w.deps);
    await new Promise((r) => setTimeout(r, 1));
    expect(handoffInFlight(SOURCE.id)).toBe(true);
    await expect(handOffSession("old", w.deps, { provider: "codex" })).rejects.toThrow(
      "already running",
    );
    await first;
    expect(handoffInFlight(SOURCE.id)).toBe(false);
    expect(w.creates).toHaveLength(1);
  });
});

describe("handOffSession preset and pinned model", () => {
  it("starts the successor with the preset the old session was created with", async () => {
    const w = world({ source: { ...SOURCE, preset: "review" } });
    await handOffSession("old", w.deps);
    expect(w.creates[0]).toMatchObject({ preset: "review", model: "claude-opus-5-5" });
  });

  it("sends no preset for a session that had none", async () => {
    const w = world({});
    await handOffSession("old", w.deps);
    expect(w.creates[0]).not.toHaveProperty("preset");
  });

  it("falls back to the pinned model when the transcript names none", async () => {
    const w = world({
      source: { ...SOURCE, pinnedModel: "opus[1m]" },
      transcriptModel: null,
    });
    await handOffSession("old", w.deps);
    expect(w.creates[0]).toMatchObject({ model: "opus[1m]" });
  });

  it("prefers the transcript's model over the pin, since a /model switch moves off it", async () => {
    const w = world({ source: { ...SOURCE, pinnedModel: "opus" }, transcriptModel: "sonnet" });
    await handOffSession("old", w.deps);
    expect(w.creates[0]).toMatchObject({ model: "sonnet" });
  });

  it("sends no model when neither the transcript nor the row has one", async () => {
    const w = world({ transcriptModel: null });
    await handOffSession("old", w.deps);
    expect(w.creates[0]).not.toHaveProperty("model");
  });
});

describe("parseHandoffSources", () => {
  it("reads the fields a handoff needs off /api/sessions rows", () => {
    const [row] = parseHandoffSources([
      {
        id: "s1",
        title: "T",
        provider: "codex",
        cwd: "/r",
        worktreePath: "/w",
        skipPermissions: true,
        status: "running",
        kind: "agent",
        usage: { contextWindow: 1_000_000 },
      },
    ]);
    expect(row).toEqual({
      id: "s1",
      title: "T",
      provider: "codex",
      cwd: "/r",
      worktreePath: "/w",
      skipPermissions: true,
      status: "running",
      kind: "agent",
      contextWindow: 1_000_000,
    });
  });

  it("reads the preset and the pinned model off the row, and ignores empty ones", () => {
    const rows = parseHandoffSources([
      { id: "s1", cwd: "/r", preset: "review", pinnedModel: "opus[1m]" },
      { id: "s2", cwd: "/r", preset: "", pinnedModel: "" },
    ]);
    expect(rows[0]).toMatchObject({ preset: "review", pinnedModel: "opus[1m]" });
    expect(rows[1]).not.toHaveProperty("preset");
    expect(rows[1]).not.toHaveProperty("pinnedModel");
  });
});
