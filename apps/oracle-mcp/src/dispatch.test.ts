import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { AddressInfo } from "node:net";
import { WebSocketServer, type WebSocket as WsSocket } from "ws";
import { appendDispatch, dispatch } from "./dispatch.ts";
import { rolePrompt } from "./roles.ts";
import { RESULT_CONTRACT } from "./result-block.ts";
import { DispatchConflictError, type DispatchDeps } from "./dispatch.ts";
import { sessionNotifications } from "./session-notifications.ts";
import { consumeQueuedDispatch } from "./dispatch-results.ts";
import { legacyRequestFingerprint } from "./dispatch-guard.ts";
import {
  dispatchOriginChat,
  getDispatch,
  listDispatches,
  recordDispatch,
} from "./dispatch-registry.ts";

// `dispatch` is WS-first: a `create` with an ack over the native server's WS, and
// only when that's unreachable a durable `dispatch.jsonl` fallback. These tests
// stand up a throwaway WS server (pointed at via JUANCODE_API) for the ack paths
// and pin the mailbox line shape — the contract with the Swift `OracleDispatch`
// decoder and the ledger's `dispatchId` dedup.

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

describe("dispatch (WS-first with mailbox fallback)", () => {
  let dir: string;
  let wss: WebSocketServer | null = null;
  let received: Record<string, unknown>[];
  /** What the mock server's serverInfo advertises. */
  let capabilities: string[];
  const prevDir = process.env.JUANCODE_ORACLE_DIR;
  const prevApi = process.env.JUANCODE_API;

  /** Start a mock native WS server whose reply to a `create` is produced by `respond`. */
  const startServer = async (
    respond: (msg: Record<string, unknown>, sock: WsSocket) => void,
  ): Promise<void> => {
    wss = new WebSocketServer({ host: "127.0.0.1", port: 0, path: "/ws" });
    wss.on("connection", (sock: WsSocket) => {
      // Mirror the real server: serverInfo greets before anything else, and the
      // client must skip it while waiting for the create's outcome.
      sock.send(JSON.stringify({ type: "serverInfo", protocolVersion: 1, capabilities }));
      sock.on("message", (data) => {
        const msg = JSON.parse(data.toString()) as Record<string, unknown>;
        received.push(msg);
        respond(msg, sock);
      });
    });
    await new Promise<void>((resolve) => wss!.on("listening", () => resolve()));
    const { port } = wss!.address() as AddressInfo;
    process.env.JUANCODE_API = `http://127.0.0.1:${port}`;
  };

  beforeEach(() => {
    received = [];
    capabilities = [];
    dir = mkdtempSync(join(tmpdir(), "oracle-dispatch-test-"));
    process.env.JUANCODE_ORACLE_DIR = dir;
    process.env.JUANCODE_API = "http://127.0.0.1:1"; // nothing listening by default
  });

  afterEach(async () => {
    vi.unstubAllEnvs();
    if (prevDir === undefined) delete process.env.JUANCODE_ORACLE_DIR;
    else process.env.JUANCODE_ORACLE_DIR = prevDir;
    if (prevApi === undefined) delete process.env.JUANCODE_API;
    else process.env.JUANCODE_API = prevApi;
    rmSync(dir, { recursive: true, force: true });
    if (wss) await new Promise<void>((resolve) => wss!.close(() => resolve()));
    wss = null;
  });

  const mailboxLines = (): Record<string, unknown>[] => {
    const path = join(dir, "dispatch.jsonl");
    if (!existsSync(path)) return [];
    return readFileSync(path, "utf8")
      .split("\n")
      .filter(Boolean)
      .map((l) => JSON.parse(l) as Record<string, unknown>);
  };

  it("scopes simultaneous retry keys and ticket conflicts to their selected projects", async () => {
    const deps: DispatchDeps = { fetchSessions: async () => [] };
    const base = {
      prompt: "Work on ticket fixture-ab.1",
      ticket: "fixture-ab.1",
      idempotencyKey: "same-entry",
    };
    const [a, b] = await Promise.all([
      dispatch({ ...base, project: "/fixture/a" }, 100, deps),
      dispatch({ ...base, project: "/fixture/b" }, 100, deps),
    ]);
    expect(a.dispatchId).not.toBe(b.dispatchId);
    expect(mailboxLines()).toHaveLength(2);
    const retry = await dispatch({ ...base, project: "/fixture/a" }, 100, deps);
    expect(retry.dispatchId).toBe(a.dispatchId);
    expect(mailboxLines()).toHaveLength(2);
  });

  function checkoutRepo() {
    const git = (...args: string[]) =>
      execFileSync("git", ["-c", "core.hooksPath=/dev/null", ...args], {
        cwd: dir,
        encoding: "utf8",
      }).trim();
    git("init", "-b", "main");
    git(
      "-c",
      "commit.gpgsign=false",
      "-c",
      "user.name=Fixture",
      "-c",
      "user.email=fixture@example.test",
      "commit",
      "--allow-empty",
      "-m",
      "base",
    );
    return { git, base: git("rev-parse", "HEAD") };
  }

  it("carries exact checkout choices on WS and preserves the original project in the registry", async () => {
    const { base } = checkoutRepo();
    capabilities = ["workspaceCheckout"];
    await startServer((msg, sock) => {
      if (msg.type === "create")
        sock.send(JSON.stringify({ type: "created", session: { id: "explicit" } }));
    });
    const checkout = { mode: "new" as const, branch: "feature/exact", base };
    const out = await dispatch({
      project: dir,
      prompt: "explicit choice",
      provider: "codex",
      model: "custom",
      checkout,
    });
    expect(received[0]).toMatchObject({
      cwd: dir,
      provider: "codex",
      model: "custom",
      workspaceCheckout: checkout,
    });
    expect(await getDispatch(out.dispatchId)).toMatchObject({ project: dir, checkout });
    expect(mailboxLines()).toHaveLength(0);
  }, 20_000);

  it("persists explicit checkout in the mailbox and deduplicates an offline retry", async () => {
    const { base } = checkoutRepo();
    const checkout = { mode: "new" as const, branch: "feature/queued", base };
    const input = { project: dir, prompt: "queued choice", checkout, idempotencyKey: "explicit" };
    const out = await dispatch(input, 100);
    expect(mailboxLines()[0]).toMatchObject({ project: dir, checkout, dispatchId: out.dispatchId });
    expect((await dispatch(input, 100)).dispatchId).toBe(out.dispatchId);
    expect(mailboxLines()).toHaveLength(1);
  }, 20_000);

  it("rejects an old daemon before sending an explicit checkout or queuing a fallback", async () => {
    checkoutRepo();
    await startServer(() => {
      throw new Error("must not send create");
    });
    await expect(
      dispatch({ project: dir, prompt: "explicit choice", checkout: { mode: "current" } }, 1000),
    ).rejects.toThrow(/does not support explicit/);
    expect(received).toHaveLength(0);
    expect(mailboxLines()).toHaveLength(0);
  }, 20_000);

  it("returns the real sessionId when the app acks the create", async () => {
    await startServer((msg, sock) => {
      if (msg.type !== "create") return;
      sock.send(JSON.stringify({ type: "created", session: { id: "sess-42" } }));
    });

    const out = await dispatch({ project: "/abs/repo", prompt: "do the thing" });

    expect(out.started).toBe(true);
    expect(out.queued).toBe(false);
    expect(out.sessionId).toBe("sess-42");
    expect(out.message).toContain("sess-42");
    // WS delivery succeeded — nothing must land in the mailbox.
    expect(mailboxLines()).toEqual([]);
  });

  it("sends the create wire frame the native decoder expects", async () => {
    await startServer((msg, sock) => {
      if (msg.type !== "create") return;
      sock.send(JSON.stringify({ type: "created", session: { id: "s-1" } }));
    });

    await dispatch({ project: "/abs/repo", prompt: "seed it", provider: "codex", worktree: true });

    expect(received).toHaveLength(1);
    const frame = received[0]!;
    expect(frame.type).toBe("create");
    expect(frame.provider).toBe("codex");
    expect(frame.model).toBe("gpt-6.3-astra");
    expect(frame.cwd).toBe("/abs/repo");
    expect(frame.initialInput).toMatch(
      /^seed it\n\n[\s\S]*goes through the chain_ask tool[\s\S]*When you finish, end your final message with exactly this block[\s\S]*RESULT\nstatus:/,
    );
    expect(frame.skipPermissions).toBe(true);
    expect(frame.isolateWorktree).toBe(true);
    // No grid is sent: the app boots the CLI at the desktop's real terminal size,
    // so the dispatched turn isn't printed at a nominal width and stuck there.
    expect(frame.cols).toBeUndefined();
    expect(frame.rows).toBeUndefined();
    expect(String(frame.dispatchId)).toMatch(UUID_RE);
    expect(frame).not.toHaveProperty("fromSessionId");
    expect(frame).not.toHaveProperty("role");
  });

  it("sends a role and appends its template between the task and the RESULT contract", async () => {
    await startServer((msg, sock) => {
      if (msg.type !== "create") return;
      sock.send(JSON.stringify({ type: "created", session: { id: "s-1" } }));
    });

    await dispatch({ project: "/abs/repo", prompt: "verify juancode-x.1", role: "tester" });

    const frame = received[0]!;
    expect(frame.role).toBe("tester");
    expect(frame.initialInput).toMatch(
      /^verify juancode-x\.1\n\nYour role: tester\.[\s\S]*chain_ask[\s\S]*\n\nWhen you finish/,
    );
  });

  it("does not repeat pre-routing dispatches after an upgrade", async () => {
    const request = { project: "/abs/repo", prompt: "Fix spelling in README.md" };
    await recordDispatch({
      ...request,
      dispatchId: "old",
      provider: "claude",
      worktree: false,
      telegramChatId: null,
      outcome: "queued",
      sessionId: null,
      error: null,
      at: Date.now(),
      fingerprint: legacyRequestFingerprint(request),
    });
    expect((await dispatch(request)).duplicateOf).toBe("old");
    expect(mailboxLines()).toEqual([]);
  });

  it("persists automatic routing through queuing and duplicate retries", async () => {
    const request = { project: "/abs/repo", prompt: "juancode-1", taskType: "lookup" as const };
    // Keep this off the machine's own codex install and model list.
    vi.stubEnv("JUANCODE_CODEX_BIN", "/x/codex");
    vi.stubEnv("CODEX_HOME", dir);
    const first = await dispatch(request);
    expect(first.modelSelection).toMatchObject({
      provider: "codex",
      model: "gpt-6-luna",
      taskType: "lookup",
    });
    expect(mailboxLines()[0]).toMatchObject({ provider: "codex", model: "gpt-6-luna" });
    expect((await getDispatch(first.dispatchId))?.modelSelection).toEqual(first.modelSelection);
    const retry = await dispatch(request);
    expect(retry.state).toBe("duplicate");
    expect(retry.modelSelection).toEqual(first.modelSelection);
    expect(mailboxLines()).toHaveLength(1);
  });

  it("queues the role (with its template) and the dispatching session for a later start", async () => {
    await dispatch({
      project: "/abs/repo",
      prompt: "check it",
      role: "tester",
      ticket: "juancode-irrp",
      fromSessionId: "parent-1",
    });
    const [line] = mailboxLines();
    expect(line).toMatchObject({
      role: "tester",
      ticket: "juancode-irrp",
      fromSessionId: "parent-1",
    });
    expect(line!.prompt).toBe(`check it\n\n${rolePrompt("tester")}\n\n${RESULT_CONTRACT}`);
  });

  it("forwards an explicit model and omits the CLI-default override", async () => {
    await startServer((_msg, sock) => {
      sock.send(JSON.stringify({ type: "created", session: { id: "pinned" } }));
    });
    await dispatch({ project: "/abs/repo", prompt: "Fix typo", model: "opus" });
    await dispatch({ project: "/abs/repo", prompt: "Fix typo", model: "default" });
    expect(received[0]).toMatchObject({ provider: "claude", model: "opus" });
    expect(received[1]).not.toHaveProperty("model");
  });

  it("names the dispatching session to a core that advertises chainInherit", async () => {
    capabilities = ["chains", "chainInherit"];
    await startServer((msg, sock) => {
      if (msg.type !== "create") return;
      sock.send(JSON.stringify({ type: "created", session: { id: "s-1" } }));
    });

    const out = await dispatch({ project: "/abs/repo", prompt: "x", fromSessionId: "oracle-1" });

    expect(out.sessionId).toBe("s-1");
    expect(received).toHaveLength(1);
    expect(received[0]!.fromSessionId).toBe("oracle-1");
    expect(out.subscriptionId).toBeTruthy();
    expect(out.advice).toContain("no polling");
    expect(await sessionNotifications().list("oracle-1")).toEqual([
      expect.objectContaining({
        id: out.subscriptionId,
        targetType: "dispatch",
        targetId: out.dispatchId,
      }),
    ]);
  });

  it("keeps queued dispatches unsubscribed when alerts are disabled", async () => {
    const request = {
      project: "/abs/repo",
      prompt: "Queue without alerts",
      fromSessionId: "parent",
      subscribe: false,
    };
    const queued = await dispatch(request, 50);
    expect(queued.state).toBe("queued");
    expect(queued.subscriptionId).toBeUndefined();
    const duplicate = await dispatch(request, 50);
    expect(duplicate.state).toBe("duplicate");
    expect(duplicate.dispatchId).toBe(queued.dispatchId);
    expect(await sessionNotifications().list("parent")).toEqual([]);
    expect(mailboxLines()).toHaveLength(1);
  });

  it("can dispatch without alerts, deduplicate, subscribe later and unsubscribe", async () => {
    capabilities = ["chains", "chainInherit"];
    await startServer((msg, sock) => {
      if (msg.type === "create")
        sock.send(JSON.stringify({ type: "created", session: { id: "quiet-child" } }));
    });
    const request = {
      project: "/abs/repo",
      prompt: "Quiet dispatch",
      fromSessionId: "parent",
      subscribe: false,
    };
    const first = await dispatch(request);
    expect(first.subscriptionId).toBeUndefined();
    expect(received[0]!.fromSessionId).toBe("parent");
    expect(await sessionNotifications().list("parent")).toEqual([]);
    const quietRetry = await dispatch(request);
    expect(quietRetry.state).toBe("duplicate");
    expect(quietRetry.subscriptionId).toBeUndefined();
    expect(await sessionNotifications().list("parent")).toEqual([]);
    const watching = await dispatch({ ...request, subscribe: true });
    expect(watching.dispatchId).toBe(first.dispatchId);
    expect(watching.subscriptionId).toBeTruthy();
    expect(watching.advice).toContain("oracle_session_unsubscribe");
    await sessionNotifications().unsubscribe(watching.subscriptionId!);
    expect(await sessionNotifications().list("parent")).toEqual([]);
    expect(received).toHaveLength(1);
  });

  it("sends an orchestrator's epic to a core that advertises chainEpic, and only then", async () => {
    capabilities = ["chains", "chainEpic"];
    await startServer((msg, sock) => {
      if (msg.type !== "create") return;
      sock.send(JSON.stringify({ type: "created", session: { id: `s-${received.length}` } }));
    });
    const loop = { project: "/abs/repo", prompt: "drive it", role: "orchestrator" as const };
    await dispatch({ ...loop, ticket: "juancode-gxoe" });
    await dispatch({
      project: "/abs/repo",
      prompt: "work it",
      role: "implementer",
      ticket: "juancode-x1",
    });
    capabilities = ["chains"];
    await dispatch({ ...loop, prompt: "older core", ticket: "juancode-y2" });

    expect(received).toHaveLength(3);
    expect(received[0]!.epic).toBe("juancode-gxoe");
    expect(received[0]).not.toHaveProperty("ticket");
    expect(received[1]).not.toHaveProperty("epic");
    expect(received[1]!.ticket).toBe("juancode-x1");
    expect(received[2]).not.toHaveProperty("epic");
    expect(received[2]).not.toHaveProperty("ticket");
  });

  it("forwards a ticket parsed from the prompt on create and in the mailbox fallback", async () => {
    await startServer((msg, sock) => {
      if (msg.type !== "create") return;
      sock.send(JSON.stringify({ type: "created", session: { id: "s-1" } }));
    });
    await dispatch({
      project: "/abs/repo",
      prompt: "Implement bd ticket juancode-irrp end-to-end",
      role: "implementer",
    });
    expect(received[0]!.ticket).toBe("juancode-irrp");
  });

  it("leaves the source off for a core without chainInherit, and still dispatches", async () => {
    capabilities = ["chains"];
    await startServer((msg, sock) => {
      if (msg.type !== "create") return;
      sock.send(JSON.stringify({ type: "created", session: { id: "s-1" } }));
    });

    const out = await dispatch({ project: "/abs/repo", prompt: "x", fromSessionId: "oracle-1" });

    expect(out.sessionId).toBe("s-1");
    expect(received).toHaveLength(1);
    expect(received[0]).not.toHaveProperty("fromSessionId");
  });

  it("carries the source on the mailbox line when the dispatch is queued", async () => {
    const out = await dispatch({ project: "/abs/repo", prompt: "later", fromSessionId: "o-1" });

    expect(out.queued).toBe(true);
    expect(mailboxLines()).toEqual([
      {
        project: "/abs/repo",
        prompt: `later\n\n${RESULT_CONTRACT}`,
        model: "claude-sonnet-5-6",
        provider: "claude",
        worktree: false,
        dispatchId: out.dispatchId,
        fromSessionId: "o-1",
      },
    ]);
  });

  it("surfaces a server-side error verbatim and does NOT queue", async () => {
    await startServer((msg, sock) => {
      if (msg.type !== "create") return;
      sock.send(JSON.stringify({ type: "error", message: '"/nope" is not an existing directory' }));
    });

    await expect(dispatch({ project: "/nope", prompt: "x" })).rejects.toThrow(
      /not an existing directory/,
    );
    // A real rejection must not fall back to the mailbox — it would just fail again.
    expect(mailboxLines()).toEqual([]);
  });

  it("queues to the mailbox (same dispatchId) when the app is unreachable", async () => {
    // Default JUANCODE_API points at a dead port.
    const out = await dispatch({ project: "/abs/repo", prompt: "later", worktree: true });

    expect(out.started).toBe(false);
    expect(out.queued).toBe(true);
    expect(out.sessionId).toBeNull();
    expect(out.message).toMatch(/queued/i);
    // "queued" must not read as "nothing happened" — that misreading is what put
    // two agents on one destructive ticket (juancode-nwrb).
    expect(out.state).toBe("queued");
    expect(out.willStart).toBe(true);
    expect(out.queuedReason).toBe("unreachable");
    expect(out.advice).toMatch(/do NOT post this dispatch again/i);
    expect(out.duplicateOf).toBeNull();

    const lines = mailboxLines();
    expect(lines).toHaveLength(1);
    expect(lines[0]).toEqual({
      project: "/abs/repo",
      prompt: `later\n\n${RESULT_CONTRACT}`,
      model: "claude-sonnet-5-6",
      provider: "claude",
      worktree: true,
      dispatchId: out.dispatchId,
    });
    // The queued id is remembered so the results relay can confirm its start.
    expect(consumeQueuedDispatch(out.dispatchId)).toBe(true);
  });

  it("falls back to the mailbox when the app never acks (timeout)", async () => {
    await startServer(() => {
      /* accept the create, never reply */
    });

    const out = await dispatch({ project: "/abs/repo", prompt: "raced" }, 150);

    expect(out.queued).toBe(true);
    // The app answered the socket and then didn't ack: "loaded", not "down".
    expect(out.queuedReason).toBe("no-ack");
    expect(out.message).toMatch(/didn't ack/i);
    expect(out.willStart).toBe(true);
    const lines = mailboxLines();
    expect(lines).toHaveLength(1);
    // Same id on both paths — the native ledger dedupes if the create DID land.
    expect(lines[0]!.dispatchId).toBe(out.dispatchId);
  });

  it("records a Telegram-originated dispatch in the registry (chat mapping + args)", async () => {
    await startServer((msg, sock) => {
      if (msg.type !== "create") return;
      sock.send(JSON.stringify({ type: "created", session: { id: "sess-7" } }));
    });

    const out = await dispatch({
      project: "/abs/repo",
      prompt: "from telegram",
      telegramChatId: 555,
    });

    expect(await dispatchOriginChat(out.dispatchId)).toBe(555);
    expect(await getDispatch(out.dispatchId)).toMatchObject({
      project: "/abs/repo",
      prompt: "from telegram",
      provider: "claude",
      telegramChatId: 555,
      outcome: "started",
      sessionId: "sess-7",
    });
    // The chat id is sidecar-side correlation only — never on the create frame.
    expect(received[0]).not.toHaveProperty("telegramChatId");
  });

  it("records non-Telegram dispatches too, with a null origin", async () => {
    // App unreachable → queued; the registry still captures args + outcome.
    const out = await dispatch({ project: "/abs/repo", prompt: "later" });
    expect(await getDispatch(out.dispatchId)).toMatchObject({
      telegramChatId: null,
      outcome: "queued",
      sessionId: null,
    });
    expect(await dispatchOriginChat(out.dispatchId)).toBeNull();
  });

  it("records a rejection before rethrowing it", async () => {
    await startServer((msg, sock) => {
      if (msg.type !== "create") return;
      sock.send(JSON.stringify({ type: "error", message: "bad path" }));
    });
    await expect(dispatch({ project: "/nope", prompt: "x", telegramChatId: 9 })).rejects.toThrow(
      "bad path",
    );
    const recorded = (await listDispatches(1))[0]!;
    expect(recorded).toMatchObject({ outcome: "rejected", error: "bad path", telegramChatId: 9 });
  });

  it("appendDispatch writes one OracleDispatch JSON line + newline", async () => {
    await appendDispatch({ project: "/abs/repo", prompt: "do the thing" }, "id-1");
    await appendDispatch(
      { project: "/other", prompt: "isolated", provider: "codex", worktree: true },
      "id-2",
    );

    const lines = mailboxLines();
    expect(lines).toEqual([
      {
        project: "/abs/repo",
        prompt: `do the thing\n\n${RESULT_CONTRACT}`,
        provider: "claude",
        worktree: false,
        dispatchId: "id-1",
      },
      {
        project: "/other",
        prompt: `isolated\n\n${RESULT_CONTRACT}`,
        provider: "codex",
        worktree: true,
        dispatchId: "id-2",
      },
    ]);
  });
});

// The native ledger dedupes one `dispatchId`, and a retry mints a new one — so a
// caller that read "queued" as "nothing happened" and posted again got a SECOND
// agent on the same ticket (juancode-nwrb). These pin the two guards in front of
// the create: the request fingerprint and the bd ticket id.

describe("dispatch guards (one session per request, one session per ticket)", () => {
  let dir: string;
  let wss: WebSocketServer | null = null;
  let creates: Record<string, unknown>[];
  let sessions: Record<string, unknown>[];
  const prevDir = process.env.JUANCODE_ORACLE_DIR;
  const prevApi = process.env.JUANCODE_API;

  /** Sessions the fake native app reports — the guards' view of "what's live". */
  const deps: DispatchDeps = { fetchSessions: async () => sessions };

  const startServer = async (delayMs = 0): Promise<void> => {
    let n = 0;
    wss = new WebSocketServer({ host: "127.0.0.1", port: 0, path: "/ws" });
    wss.on("connection", (sock: WsSocket) => {
      sock.send(JSON.stringify({ type: "serverInfo", protocolVersion: 1, capabilities: [] }));
      sock.on("message", (data) => {
        const msg = JSON.parse(data.toString()) as Record<string, unknown>;
        if (msg.type !== "create") return;
        creates.push(msg);
        const id = `s-${++n}`;
        const reply = () => sock.send(JSON.stringify({ type: "created", session: { id } }));
        if (delayMs) setTimeout(reply, delayMs);
        else reply();
      });
    });
    await new Promise<void>((resolve) => wss!.on("listening", () => resolve()));
    const { port } = wss!.address() as AddressInfo;
    process.env.JUANCODE_API = `http://127.0.0.1:${port}`;
  };

  beforeEach(() => {
    creates = [];
    sessions = [];
    dir = mkdtempSync(join(tmpdir(), "oracle-guard-test-"));
    process.env.JUANCODE_ORACLE_DIR = dir;
    process.env.JUANCODE_API = "http://127.0.0.1:1";
  });

  afterEach(async () => {
    if (prevDir === undefined) delete process.env.JUANCODE_ORACLE_DIR;
    else process.env.JUANCODE_ORACLE_DIR = prevDir;
    if (prevApi === undefined) delete process.env.JUANCODE_API;
    else process.env.JUANCODE_API = prevApi;
    rmSync(dir, { recursive: true, force: true });
    if (wss) await new Promise<void>((resolve) => wss!.close(() => resolve()));
    wss = null;
  });

  const req = {
    project: "/abs/repo",
    prompt: "Implement bd ticket juancode-h1an.",
    worktree: true,
  };

  it("collapses a re-post of the same request onto the first dispatch", async () => {
    await startServer();

    const first = await dispatch(req, 2000, deps);
    const again = await dispatch(req, 2000, deps);

    expect(first.state).toBe("started");
    expect(again.state).toBe("duplicate");
    // The caller gets the id of the dispatch that actually exists, so tracking it
    // works — and no second session was created.
    expect(again.dispatchId).toBe(first.dispatchId);
    expect(again.duplicateOf).toBe(first.dispatchId);
    expect(again.sessionId).toBe("s-1");
    expect(again.message).toMatch(/not dispatched again/i);
    expect(creates).toHaveLength(1);
  });

  it("collapses a retry that lands while the first create is still unacked", async () => {
    // The real shape of the bug: the retry arrives inside the ack window, before
    // any registry row exists to compare against.
    await startServer(120);

    const [a, b] = await Promise.all([dispatch(req, 2000, deps), dispatch(req, 2000, deps)]);

    expect(creates).toHaveLength(1);
    const states = [a.state, b.state].sort();
    expect(states).toEqual(["duplicate", "started"]);
    expect(a.sessionId).toBe("s-1");
    expect(b.sessionId).toBe("s-1");
  });

  it("refuses a differently-worded dispatch of a ticket that already has a live session", async () => {
    await startServer();

    const first = await dispatch(req, 2000, deps);
    sessions = [{ id: "s-1", status: "running", dispatchId: first.dispatchId, cwd: "/abs/repo" }];

    const refusal = dispatch(
      { ...req, prompt: "Please work bd ticket juancode-h1an end-to-end, carefully." },
      2000,
      deps,
    );
    await expect(refusal).rejects.toThrow(/juancode-h1an already has a live agent session/);
    // Typed, so the HTTP route can answer 409 instead of 500 — a retrying caller
    // needs "you already have one", not "something broke".
    await expect(refusal).rejects.toBeInstanceOf(DispatchConflictError);
    expect(creates).toHaveLength(1);
  });

  it("lets the same ticket through once its session has exited", async () => {
    await startServer();

    const first = await dispatch(req, 2000, deps);
    sessions = [{ id: "s-1", status: "exited", dispatchId: first.dispatchId, cwd: "/abs/repo" }];

    const second = await dispatch({ ...req, prompt: "Redo bd ticket juancode-h1an." }, 2000, deps);
    expect(second.state).toBe("started");
    expect(second.sessionId).toBe("s-2");
  });

  it("force: true dispatches past both guards", async () => {
    await startServer();

    const first = await dispatch(req, 2000, deps);
    sessions = [{ id: "s-1", status: "running", dispatchId: first.dispatchId, cwd: "/abs/repo" }];

    const forced = await dispatch({ ...req, force: true }, 2000, deps);
    expect(forced.state).toBe("started");
    expect(forced.sessionId).toBe("s-2");
    expect(forced.dispatchId).not.toBe(first.dispatchId);
    expect(creates).toHaveLength(2);
  });

  it("refuses a second tester from the same orchestrator unless forced", async () => {
    await startServer();
    const tester = { ...req, role: "tester" as const, fromSessionId: "orch-1", subscribe: false };

    await dispatch({ ...tester, prompt: "Verify bd ticket juancode-aaaa." }, 2000, deps);
    const second = dispatch({ ...tester, prompt: "Verify bd ticket juancode-bbbb." }, 2000, deps);
    await expect(second).rejects.toThrow(/already ran a tester/);
    await expect(second).rejects.toBeInstanceOf(DispatchConflictError);

    const forced = await dispatch(
      { ...tester, prompt: "Verify bd ticket juancode-bbbb.", force: true },
      2000,
      deps,
    );
    expect(forced.state).toBe("started");
    expect(creates).toHaveLength(2);
  });

  it("dedupes on a caller-supplied key even when the prompt was edited", async () => {
    await startServer();

    const first = await dispatch({ ...req, idempotencyKey: "post-1" }, 2000, deps);
    const again = await dispatch(
      { ...req, prompt: "same work, reworded", idempotencyKey: "post-1" },
      2000,
      deps,
    );

    expect(again.state).toBe("duplicate");
    expect(again.dispatchId).toBe(first.dispatchId);
    expect(creates).toHaveLength(1);
  });

  it("records the ticket and fingerprint so a later process can guard on them", async () => {
    await startServer();
    const out = await dispatch(req, 2000, deps);
    const stored = await getDispatch(out.dispatchId);
    expect(stored).toMatchObject({ ticket: "juancode-h1an", idempotencyKey: null });
    expect(stored!.fingerprint).toMatch(/^req:[0-9a-f]{32}$/);
    expect(out.ticket).toBe("juancode-h1an");
  });

  it("queues a free-form dispatch with no ticket without inventing one", async () => {
    const out = await dispatch({ project: "/abs/repo", prompt: "tidy the README" }, 2000, deps);
    expect(out.ticket).toBeNull();
    expect(out.state).toBe("queued");
    expect(out.willStart).toBe(true);
  });
});
