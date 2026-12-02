import { afterEach, expect, it, vi } from "vitest";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { AssistantStore } from "./assistant-store.ts";
import { AssistantMemory, threadKey } from "./assistant-memory.ts";
import { createFakeAssistantGenerator } from "./assistant-runner.ts";
import {
  createSlackSource,
  ingestSlackPage,
  type SlackSourceConfig,
  type ApprovedSlackCredential,
} from "./assistant-slack-source.ts";

const instant = "2026-12-02T08:00:00.000Z";
const ts = (date: string) => (Date.parse(date) / 1000).toFixed(6);
const root = ts(instant);
const reply = ts("2026-12-02T08:01:00Z");
const config: SlackSourceConfig = {
  workspaceId: "T123",
  ownerUserId: "U123",
  credentialBindingId: "approved-installation",
  channels: [{ id: "C123", kind: "public" }],
  from: "2026-12-01T00:00:00Z",
  to: "2026-12-03T00:00:00Z",
  readAndAnalyze: true,
  synthetic: true,
};
const credential: ApprovedSlackCredential = {
  workspaceId: config.workspaceId,
  ownerUserId: config.ownerUserId,
  credentialBindingId: config.credentialBindingId,
  accessToken: "synthetic-secret",
  scopes: ["channels:history"],
  expiresAt: "2026-12-04T00:00:00Z",
};
const stores: AssistantStore[] = [];
const dirs: string[] = [];
afterEach(() => {
  vi.restoreAllMocks();
  stores.splice(0).forEach((s) => s.close());
  dirs.splice(0).forEach((d) => rmSync(d, { recursive: true, force: true }));
});
function storeAt(path = ":memory:") {
  const store = new AssistantStore(path);
  stores.push(store);
  return store;
}
const message = (time = root, extra = {}) => ({
  type: "message",
  ts: time,
  user: "U123",
  text: "I will review the synthetic launch.",
  ...extra,
});
const result = (messages: unknown[] = [], extra = {}) => ({
  ok: true,
  messages,
  has_more: false,
  ...extra,
});
function harness(store = storeAt(), changes: Partial<SlackSourceConfig> = {}) {
  let time = instant;
  let grant: ApprovedSlackCredential | null = { ...credential };
  let handler: (url: URL) => unknown = (url) =>
    result([
      message(
        url.searchParams.get("oldest") === url.searchParams.get("latest")
          ? url.searchParams.get("oldest")!
          : root,
      ),
    ]);
  const transport = vi.fn(async (input: Parameters<typeof fetch>[0], init?: RequestInit) => {
    const url = new URL(String(input));
    expect(url.origin).toBe("https://slack.com");
    expect(url.pathname).toMatch(
      /^\/api\/(auth.test|conversations.history|conversations.replies|chat.getPermalink)$/,
    );
    expect(init?.method).toBe(url.pathname.endsWith("auth.test") ? "POST" : "GET");
    expect(init?.redirect).toBe("error");
    expect(url.toString()).not.toContain("synthetic-secret");
    const output = handler(url);
    if (output instanceof Response) return output;
    if (
      url.pathname.endsWith("auth.test") &&
      !(output && typeof output === "object" && ("team_id" in output || "error" in output))
    )
      return new Response(JSON.stringify({ ok: true, team_id: "T123", user_id: "U123" }));
    if (
      url.pathname.endsWith("getPermalink") &&
      !(output && typeof output === "object" && ("permalink" in output || "error" in output))
    ) {
      const channel = url.searchParams.get("channel")!;
      return new Response(
        JSON.stringify({
          ok: true,
          channel,
          permalink: `https://synthetic.slack.com/archives/${channel}/p${url.searchParams.get("message_ts")!.replace(".", "")}`,
        }),
      );
    }
    return new Response(JSON.stringify(output));
  });
  const access = {
    store,
    fetch: transport as typeof fetch,
    credential: vi.fn(async () => grant),
    now: () => time,
  };
  let source = createSlackSource({ ...config, ...changes }, access);
  return {
    store,
    access,
    transport,
    get source() {
      return source;
    },
    setTime(value: string) {
      time = value;
    },
    setGrant(value: typeof grant) {
      grant = value;
    },
    setHandler(fn: typeof handler) {
      handler = fn;
    },
    restart() {
      source = createSlackSource({ ...config, ...changes }, access);
    },
    poll() {
      return ingestSlackPage(source, store);
    },
  };
}
async function mode(h: ReturnType<typeof harness>, desired: string) {
  for (let i = 0; i < 30; i++) {
    const cursor = h.store.sourceCursor("slack", "T123", h.source.scope);
    if (cursor && JSON.parse(cursor).m === desired) return;
    await h.poll();
  }
  throw new Error("Synthetic cursor failed to progress");
}

it("requires explicit consent, channels and window; absent injection is unavailable", async () => {
  const store = storeAt();
  for (const changes of [
    { readAndAnalyze: false },
    { channels: [] },
    { from: config.to },
    { workspaceId: "../write" },
    { channels: [config.channels[0], config.channels[0]] },
  ])
    expect(() => createSlackSource({ ...config, ...changes } as never, { store })).toThrow();
  const source = createSlackSource(config, { store });
  const page = await ingestSlackPage(source, store);
  expect(page.coverage.status).toBe("unavailable");
  expect(page.coverage.lastSuccessAt).toBeNull();
  expect(page.records).toEqual([]);
  expect(Object.keys(source).sort()).toEqual([
    "accountId",
    "authorized",
    "disconnect",
    "includesRecord",
    "readPage",
    "scope",
    "sourceKind",
  ]);
});

it("binds every poll to approved workspace, user, installation, expiry and exact read grants before content reads", async () => {
  for (const grant of [
    null,
    { ...credential, workspaceId: "T999" },
    { ...credential, ownerUserId: "U999" },
    { ...credential, credentialBindingId: "other" },
    { ...credential, expiresAt: instant },
    { ...credential, scopes: ["channels:history", "chat:write"] },
    { ...credential, scopes: [] },
    { ...credential, accessToken: "secret\nheader" },
  ]) {
    const h = harness();
    h.setGrant(grant);
    expect((await h.poll()).coverage.status).toBe("unauthorized");
    expect(h.transport).not.toHaveBeenCalled();
  }
  for (const identity of [
    { team_id: "T999", user_id: "U123" },
    { team_id: "T123", user_id: "U999" },
    { team_id: "T123", user_id: "U123", bot_id: "B123" },
  ]) {
    const h = harness();
    h.setHandler(() => ({ ok: true, ...identity }));
    expect((await h.poll()).coverage.status).toBe("unauthorized");
    expect(h.transport).toHaveBeenCalledTimes(1);
  }
});

it("persists bounded history pages and resumes replies across SQLite restart without speculative checkpoints", async () => {
  const dir = mkdtempSync(join(tmpdir(), "ia9j14-synthetic-"));
  dirs.push(dir);
  const path = join(dir, "assistant.sqlite");
  const h = harness(storeAt(path));
  h.setHandler((url) =>
    result(
      [message()],
      url.searchParams.has("cursor")
        ? {}
        : { has_more: true, response_metadata: { next_cursor: "history-next" } },
    ),
  );
  const first = await h.poll();
  expect(first.coverage.status).toBe("fixture");
  expect(first.records[0]).toMatchObject({
    accountId: "T123",
    externalId: `C123:${root}`,
    threadId: `C123:${root}`,
    authorId: "T123:U123",
    ownerAuthored: true,
    occurredAt: instant,
  });
  expect(first.records[0]!.uri).toBe(
    `https://synthetic.slack.com/archives/C123/p${root.replace(".", "")}`,
  );
  await h.source.readPage({ cursor: first.nextCursor! });
  expect(h.store.sourceCursor("slack", "T123", h.source.scope)).toBe(first.nextCursor);
  h.store.close();
  stores.splice(stores.indexOf(h.store), 1);
  const reopened = harness(storeAt(path));
  reopened.setHandler((url) => {
    if (url.pathname.endsWith("history")) {
      expect(url.searchParams.get("cursor")).toBe("history-next");
      return result([message()]);
    }
    if (url.pathname.endsWith("replies")) {
      expect(url.searchParams.get("ts")).toBe(root);
      return result([message(), message(reply, { user: "U456", thread_ts: root })]);
    }
    return result();
  });
  await reopened.poll();
  expect(reopened.store.sources()).toHaveLength(1);
  const followup = await reopened.poll();
  expect(followup.records[1]).toMatchObject({
    externalId: `C123:${reply}`,
    threadId: `C123:${root}`,
    authorId: "T123:U456",
    ownerAuthored: false,
  });
  expect(reopened.store.sources()).toHaveLength(2);
  for (const [url] of reopened.transport.mock.calls) {
    const u = new URL(String(url));
    if (!u.pathname.endsWith("auth.test")) expect(u.searchParams.get("channel")).toBe("C123");
  }
});

it("enforces numeric [from,to) boundaries including non-millisecond instants and never merges same-name users", async () => {
  const h = harness();
  h.setHandler(() =>
    result([
      message(ts(config.from), { user: "U111", username: "Alex" }),
      message(root, { user: "U222", username: "Alex" }),
      message(ts(config.to)),
      message(ts("2026-11-30T23:59:59Z")),
    ]),
  );
  const page = await h.poll();
  expect(page.records.map((r) => r.authorId)).toEqual(["T123:U111", "T123:U222"]);
  expect(page.records[0]!.occurredAt).toBe("2026-12-01T00:00:00.000Z");
  expect(
    h.transport.mock.calls.filter(([url]) => String(url).includes("getPermalink")),
  ).toHaveLength(2);
});

it("resumes replies pagination and rechecks retained old threads for new replies and edits", async () => {
  const h = harness();
  await h.poll();
  h.setHandler((url) => {
    if (url.pathname.endsWith("replies"))
      return url.searchParams.has("cursor")
        ? result([message(reply, { thread_ts: root, text: "Thread follow-up" })])
        : result([message()], {
            has_more: true,
            response_metadata: { next_cursor: "replies-next" },
          });
    return result([message()]);
  });
  const first = await h.poll();
  expect(JSON.parse(first.nextCursor!).t).toBe(root);
  h.restart();
  expect((await h.poll()).records[0]!.text).toBe("Thread follow-up");
  h.setTime("2026-12-02T09:00:00Z");
  await mode(h, "reconcile");
  h.setHandler((url) =>
    result([
      message(url.searchParams.get("oldest")!, {
        text: "Edited older evidence",
        edited: { ts: ts("2026-12-02T08:30:00Z") },
        ...(url.pathname.endsWith("replies") ? { thread_ts: root } : {}),
      }),
    ]),
  );
  const edit = await h.poll();
  expect(edit.records[0]!.text).toBe("Edited older evidence");
  expect(edit.records[0]!.revision).not.toBe(first.records[0]!.revision);
});

it("does not infer deletions from partial pages, permission errors, retention limits or missing threads", async () => {
  for (const response of [
    result([], { has_more: true, response_metadata: { next_cursor: "more" } }),
    result([], { is_limited: true }),
    { ok: false, error: "channel_not_found" },
    { ok: false, error: "thread_not_found" },
    { ok: false, error: "missing_scope" },
  ]) {
    const h = harness();
    await mode(h, "reconcile");
    const saved = h.store.sourceCursor("slack", "T123", h.source.scope);
    h.setHandler((url) =>
      url.pathname.endsWith("auth.test")
        ? { ok: true, team_id: "T123", user_id: "U123" }
        : response,
    );
    const page = await h.poll();
    expect(page.records).toEqual([]);
    expect(page.nextCursor).toBe(saved);
    expect(page.coverage.status).not.toBe("fixture");
    expect(h.store.sources().every((r) => !r.deleted)).toBe(true);
  }
});

it("reconciles exact complete absence into tombstones, including replies, and supports reappearance", async () => {
  const h = harness();
  await h.poll();
  h.setHandler(() => result([message(), message(reply, { thread_ts: root })]));
  await h.poll();
  await mode(h, "reconcile");
  h.setTime("2026-12-02T09:00:00Z");
  h.setHandler((url) => {
    if (url.pathname.endsWith("auth.test")) return { ok: true, team_id: "T123", user_id: "U123" };
    expect(url.searchParams.get("oldest")).toBe(url.searchParams.get("latest"));
    expect(url.searchParams.get("inclusive")).toBe("true");
    expect(url.searchParams.get("limit")).toBe("1");
    return result();
  });
  expect((await h.poll()).records[0]).toMatchObject({
    externalId: `C123:${root}`,
    deleted: true,
    text: "",
  });
  const deletedReply = await h.poll();
  expect(deletedReply.records[0]).toMatchObject({
    externalId: `C123:${reply}`,
    deleted: true,
    text: "",
  });
  const targeted = h.transport.mock.calls
    .map(([url]) => new URL(String(url)))
    .find((url) => url.pathname.endsWith("replies") && url.searchParams.get("oldest") === reply)!;
  expect(targeted.searchParams.get("ts")).toBe(root);
  h.setTime("2026-12-02T10:00:00Z");
  h.setHandler(() => result([message()]));
  await mode(h, "history");
  const reappeared = await h.poll();
  expect(reappeared.records[0]!.revision).not.toBe(h.store.sources()[0]!.revision);
  expect(h.store.sources().at(-1)!.deleted).not.toBe(true);
});

it("retains checkpoints on partial failure, malformed/repeated pages and byte/record overflows", async () => {
  const h = harness();
  h.setHandler((url) =>
    url.pathname.endsWith("getPermalink")
      ? new Response("private provider text", { status: 503 })
      : result([message()]),
  );
  expect((await h.poll()).records).toEqual([]);
  expect(h.store.sources()).toEqual([]);
  h.setHandler(() =>
    result([message()], { has_more: true, response_metadata: { next_cursor: "repeat" } }),
  );
  const first = await h.poll();
  expect((await h.poll()).nextCursor).toBe(first.nextCursor);
  expect((await h.poll()).coverage.reason).toContain("repeated cursor");
  h.setHandler(() => new Response("x".repeat(65_537)));
  expect((await h.source.readPage({ maxBytes: 65_536 })).coverage.reason).toContain("byte budget");
  h.setHandler(() => result([message(), message(reply)]));
  expect((await h.source.readPage({ limit: 1 })).coverage.reason).toContain("record budget");
  h.setHandler(() => ({ ok: true, messages: [] }));
  expect((await h.poll()).records).toEqual([]);
});

it("rejects cross-scope cursors, thread contamination, hostile links and overbroad grants", async () => {
  const h = harness();
  const first = await h.poll();
  const other = harness(undefined, { channels: [{ id: "C999", kind: "public" }] });
  expect((await other.source.readPage({ cursor: first.nextCursor! })).coverage.reason).toContain(
    "different scope",
  );
  expect(other.transport).not.toHaveBeenCalled();
  h.setHandler(() => result([message(reply, { thread_ts: reply })]));
  expect((await h.poll()).records).toEqual([]);
  const links = harness();
  for (const permalink of [
    "https://evil.test/archives/C123/p123",
    `https://synthetic.slack.com/archives/C999/p${root.replace(".", "")}`,
    `https://user:secret@synthetic.slack.com/archives/C123/p${root.replace(".", "")}`,
  ]) {
    links.setHandler((url) =>
      url.pathname.endsWith("getPermalink")
        ? { ok: true, channel: "C123", permalink }
        : result([message()]),
    );
    expect((await links.poll()).records).toEqual([]);
  }
});

it("persists Retry-After across restart without sleeping, polling early or importing half a page", async () => {
  const h = harness();
  h.setHandler((url) =>
    url.pathname.endsWith("getPermalink")
      ? new Response(null, { status: 429, headers: { "Retry-After": "120" } })
      : result([message()]),
  );
  const limited = await h.poll();
  expect(limited.coverage.reason).toContain("Retry-After");
  expect(limited.records).toEqual([]);
  h.restart();
  const calls = h.transport.mock.calls.length;
  await h.poll();
  expect(h.transport).toHaveBeenCalledTimes(calls);
  expect(h.access.credential).toHaveBeenCalledTimes(1);
  h.setTime("2026-12-02T08:02:01Z");
  h.setHandler(() => result([message()]));
  expect((await h.poll()).records).toHaveLength(1);
});

it("separates empty partial coverage, private denial, revocation and expired provider cursors", async () => {
  const h = harness(undefined, { synthetic: false });
  h.setHandler(() => result());
  const empty = await h.poll();
  expect(empty.coverage.status).toBe("partial");
  expect(empty.coverage.lastSuccessAt).toBe(instant);
  expect(empty.coverage.coveredTo).toBeNull();
  expect(empty.coverage.reason).toContain("older/unseen");
  for (const [error, status] of [
    ["channel_not_found", "unavailable"],
    ["missing_scope", "unavailable"],
    ["token_revoked", "unauthorized"],
    ["invalid_auth", "unauthorized"],
  ]) {
    h.setHandler(() => ({ ok: false, error }));
    const page = await h.poll();
    expect(page.coverage.status).toBe(status);
    expect(page.records).toEqual([]);
  }
  h.setHandler(() => ({ ok: false, error: "invalid_cursor" }));
  expect((await h.poll()).nextCursor).toBeNull();
  h.access.credential.mockRejectedValueOnce(new Error("synthetic-secret"));
  expect(JSON.stringify(await h.poll())).not.toContain("synthetic-secret");
});

it("disconnect aborts credential/content reads, prevents commit and never resumes without new consent", async () => {
  const h = harness();
  h.access.credential.mockImplementationOnce(async () => {
    h.source.disconnect();
    return credential;
  });
  expect((await h.poll()).coverage.status).toBe("disabled");
  expect(h.transport).not.toHaveBeenCalled();
  await h.poll();
  expect(h.access.credential).toHaveBeenCalledTimes(1);
  const active = harness();
  active.transport.mockImplementationOnce(async (_url, init) => {
    active.source.disconnect();
    expect(init?.signal?.aborted).toBe(true);
    return new Response("{}");
  });
  expect((await active.poll()).records).toEqual([]);
  const cancel = new AbortController();
  cancel.abort();
  await expect(active.source.readPage({ signal: cancel.signal })).rejects.toThrow();
  const expiring = harness();
  expiring.setHandler(() => {
    expiring.setTime(credential.expiresAt);
    return result();
  });
  expect((await expiring.poll()).coverage.status).toBe("unauthorized");
  expect(expiring.transport).toHaveBeenCalledTimes(1);
});

it("rolls back sources, coverage and checkpoint on SQLite failure then retries after restart", async () => {
  const h = harness();
  const fail = vi.spyOn(h.store, "putCoverage").mockImplementationOnce(() => {
    throw new Error("synthetic SQLite failure");
  });
  await expect(h.poll()).rejects.toThrow("SQLite failure");
  expect(h.store.sources()).toEqual([]);
  expect(h.store.coverage()).toEqual([]);
  expect(h.store.sourceCursor("slack", "T123", h.source.scope)).toBeUndefined();
  fail.mockRestore();
  h.restart();
  await h.poll();
  expect(h.store.sources()).toHaveLength(1);
});

it("feeds automatic memory with source-local actor/thread IDs and purges locally on disconnect", async () => {
  const h = harness();
  const first = await h.poll();
  const source = first.records[0]!;
  const generate = createFakeAssistantGenerator({
    version: 1,
    claims: [
      {
        kind: "commitment",
        subject: JSON.stringify(["slack", "T123", "T123:U123"]),
        predicate: "review",
        value: "synthetic launch",
        scope: "synthetic-work",
        confidence: 0.9,
        quote: source.text,
      },
    ],
  });
  const memory = new AssistantMemory(h.store, {
    assistantId: "synthetic-assistant",
    generate,
    threadScopes: { [threadKey(source)]: "synthetic-work" },
    now: () => instant,
  });
  await memory.runPending();
  expect(h.store.memories("synthetic-assistant")).toHaveLength(1);
  expect(h.store.memories("synthetic-assistant")[0]!.sourceRefs[0]).toMatchObject({
    sourceKind: "slack",
    accountId: "T123",
    externalId: `C123:${root}`,
  });
  expect(threadKey(source)).not.toBe(threadKey({ ...source, sourceKind: "gmail" }));
  h.source.disconnect();
  await h.poll();
  memory.disconnect("slack", "T123");
  const calls = h.transport.mock.calls.length;
  await h.poll();
  expect(h.transport).toHaveBeenCalledTimes(calls);
  expect(h.store.sources().every((r) => !r.text)).toBe(true);
  expect(h.store.coverage().every((c) => c.status === "disabled")).toBe(true);
});

it("reads only explicitly selected conversation types with minimum grants and cycles selected channels", async () => {
  const h = harness(undefined, {
    channels: [
      { id: "C123", kind: "private" },
      { id: "D456", kind: "im" },
    ],
  });
  h.setGrant({ ...credential, scopes: ["groups:history", "im:history"] });
  for (let i = 0; i < 6; i++) await h.poll();
  const reads = h.transport.mock.calls
    .map(([url]) => new URL(String(url)))
    .filter((url) => !url.pathname.endsWith("auth.test"));
  expect(new Set(reads.map((url) => url.searchParams.get("channel")))).toEqual(
    new Set(["C123", "D456"]),
  );
  const duplicate = harness(undefined, {
    channels: [
      { id: "C123", kind: "private" },
      { id: "D456", kind: "im" },
    ],
  });
  duplicate.setGrant({ ...credential, scopes: ["groups:history", "groups:history"] });
  expect((await duplicate.poll()).coverage.status).toBe("unauthorized");
  expect(duplicate.transport).not.toHaveBeenCalled();
});

it("imports an empty-text edit and refuses unrelated exact-message responses as deletion evidence", async () => {
  const h = harness();
  await mode(h, "reconcile");
  h.setTime("2026-12-02T09:00:00Z");
  h.setHandler(() => result([message(reply)]));
  const unrelated = await h.poll();
  expect(unrelated.records).toEqual([]);
  expect(unrelated.coverage.reason).toContain("outside requested bounds");
  h.setHandler(() => result([message(root, { text: "", edited: { ts: reply } })]));
  expect((await h.poll()).records[0]).toMatchObject({ text: "", externalId: `C123:${root}` });
});

it("joins trusted canonical work with Gmail evidence without collapsing source or actor namespaces", async () => {
  const h = harness();
  const page = await h.poll();
  const slack = page.records[0]!;
  const gmail = {
    ...slack,
    sourceKind: "gmail" as const,
    accountId: "owner@example.test",
    externalId: "synthetic-mail",
    threadId: "synthetic-mail-thread",
    authorId: "owner@example.test",
    revision: "1",
    uri: "https://mail.google.com/mail/u/0/#all/synthetic",
  };
  h.store.ingest({
    sources: [gmail],
    coverage: {
      ...page.coverage,
      sourceKind: "gmail",
      accountId: gmail.accountId,
      scope: "synthetic-mail-scope",
    },
    cursor: "",
  });
  const memory = new AssistantMemory(h.store, {
    assistantId: "synthetic-assistant",
    now: () => instant,
    threadScopes: { [threadKey(slack)]: "canonical-work", [threadKey(gmail)]: "canonical-work" },
    generate: createFakeAssistantGenerator({
      version: 1,
      claims: [
        {
          kind: "commitment",
          subject: "owner:synthetic-assistant",
          predicate: "review",
          value: "synthetic launch",
          scope: "canonical-work",
          confidence: 0.9,
          quote: slack.text,
        },
      ],
    }),
  });
  await memory.runPending();
  const memories = h.store.memories("synthetic-assistant");
  expect(memories).toHaveLength(1);
  expect(memories[0]!.sourceRefs.map((r) => r.sourceKind).sort()).toEqual(["gmail", "slack"]);
  expect(new Set(h.store.sources().map((r) => r.authorId)).size).toBe(2);
});

it("pins a credential snapshot across identity/content reads and ignores attempted request scope expansion", async () => {
  const h = harness();
  const rotating = { ...credential };
  h.setGrant(rotating);
  h.setHandler((url) => {
    if (url.pathname.endsWith("auth.test")) rotating.accessToken = "replacement-token";
    return result([message()]);
  });
  const page = await h.source.readPage({
    channel: "C999",
    method: "chat.postMessage",
    workspaceId: "T999",
  } as never);
  expect(page.records).toHaveLength(1);
  for (const [input, init] of h.transport.mock.calls) {
    expect((init?.headers as Record<string, string>).Authorization).toBe("Bearer synthetic-secret");
    const url = new URL(String(input));
    if (!url.pathname.endsWith("auth.test")) expect(url.searchParams.get("channel")).toBe("C123");
  }
});

it("rejects submillisecond consent bounds instead of rounding outside the selected window", () => {
  for (const changes of [
    { from: "2026-12-01T00:00:00.0001Z" },
    { to: "2026-12-03T00:00:00.0001Z" },
  ]) {
    expect(() => createSlackSource({ ...config, ...changes }, { store: storeAt() })).toThrow(
      "millisecond",
    );
  }
});

it.each([
  ["2", 2000],
  ["Wed, 02 Dec 2026 08:00:05 GMT", 5000],
  ["9999999999999999999999999999999999999999", 86_400_000],
  ["0", 1000],
  ["Tue, 01 Dec 2026 08:00:00 GMT", 1000],
  ["invalid", 60_000],
  [null, 60_000],
])("exposes bounded Retry-After %s as a trusted instant", async (header, delay) => {
  const h = harness();
  h.setHandler(
    () =>
      new Response(null, {
        status: 429,
        headers: header === null ? {} : { "retry-after": header },
      }),
  );
  const page = await h.poll();
  const retryAt = new Date(Date.parse(instant) + delay).toISOString();
  expect(page.retryAt).toBe(retryAt);
  expect(page.records).toEqual([]);
  const calls = h.transport.mock.calls.length;
  h.setTime(new Date(Date.parse(retryAt) - 1).toISOString());
  expect((await h.poll()).retryAt).toBe(retryAt);
  expect(h.transport).toHaveBeenCalledTimes(calls);
});
