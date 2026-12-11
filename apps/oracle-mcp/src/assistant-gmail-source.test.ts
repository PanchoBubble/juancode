import { afterEach, expect, it, vi } from "vitest";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { AssistantStore } from "./assistant-store.ts";
import { AssistantMemory, threadKey } from "./assistant-memory.ts";
import { createFakeAssistantGenerator } from "./assistant-runner.ts";
import {
  createGmailSource,
  ingestGmailPage,
  GMAIL_READONLY_SCOPE,
  type GmailSourceConfig,
  type ApprovedGmailCredential,
} from "./assistant-gmail-source.ts";

const instant = "2026-12-02T08:00:00.000Z";
const config: GmailSourceConfig = {
  accountId: "owner@example.test",
  labelIds: ["INBOX"],
  excludedLabelIds: ["TRASH"],
  from: "2026-12-01T00:00:00.000Z",
  to: "2026-12-03T00:00:00.000Z",
  readAndAnalyze: true,
  synthetic: true,
};
const credential: ApprovedGmailCredential = {
  accountId: config.accountId,
  accessToken: "synthetic-secret",
  scopes: [GMAIL_READONLY_SCOPE],
  expiresAt: "2026-12-03T00:00:00Z",
};
const stores: AssistantStore[] = [];
const dirs: string[] = [];
afterEach(() => {
  vi.restoreAllMocks();
  stores.splice(0).forEach((store) => store.close());
  dirs.splice(0).forEach((dir) => rmSync(dir, { recursive: true, force: true }));
});
function storeAt(path = ":memory:") {
  const store = new AssistantStore(path);
  stores.push(store);
  return store;
}
function message(id: string, historyId = "11", extra = {}) {
  return {
    id,
    threadId: `thread_${id}`,
    historyId,
    internalDate: String(Date.parse(instant)),
    labelIds: ["INBOX"],
    snippet: "I will review the synthetic launch.",
    payload: { headers: [{ name: "From", value: "Sender <sender@example.test>" }] },
    ...extra,
  };
}
function harness(store = storeAt(), changes: Partial<GmailSourceConfig> = {}) {
  let time = instant;
  let grant: ApprovedGmailCredential | null = { ...credential };
  let handler: (url: URL) => unknown = (url) => {
    if (url.pathname.endsWith("/profile"))
      return { emailAddress: config.accountId, historyId: "10" };
    if (url.pathname.endsWith("/messages")) return { messages: [{ id: "a" }] };
    if (url.pathname.endsWith("/history")) return { historyId: "20" };
    return message(url.pathname.split("/").at(-1)!);
  };
  const transport = vi.fn(async (input: Parameters<typeof fetch>[0], init?: RequestInit) => {
    const url = new URL(String(input));
    expect(url.origin).toBe("https://gmail.googleapis.com");
    expect(url.pathname).toMatch(
      /^\/gmail\/v1\/users\/owner%40example.test\/(profile|history|messages(?:\/[a-zA-Z0-9_-]+)?)$/,
    );
    expect(init?.method).toBe("GET");
    expect(init?.redirect).toBe("error");
    const output = handler(url);
    if (output instanceof Response) return output;
    if (url.searchParams.get("format") === "metadata" && output && typeof output === "object") {
      const {
        snippet: _snippet,
        payload: _payload,
        ...metadata
      } = output as Record<string, unknown>;
      return new Response(JSON.stringify(metadata));
    }
    return new Response(JSON.stringify(output));
  });
  const access = {
    store,
    fetch: transport as typeof fetch,
    credential: vi.fn(async () => grant),
    now: () => time,
  };
  let source = createGmailSource({ ...config, ...changes }, access);
  return {
    store,
    access,
    transport,
    get source() {
      return source;
    },
    setHandler(fn: typeof handler) {
      handler = fn;
    },
    setGrant(value: typeof grant) {
      grant = value;
    },
    setTime(value: string) {
      time = value;
    },
    restart() {
      source = createGmailSource({ ...config, ...changes }, access);
    },
    poll() {
      return ingestGmailPage(source, store);
    },
  };
}
async function caughtUp(h: ReturnType<typeof harness>) {
  for (let i = 0; i < 8; i++) {
    const page = await h.poll();
    if (page.nextCursor && JSON.parse(page.nextCursor).m === "history") return;
  }
  throw new Error("synthetic scan did not complete");
}

it("requires consent/scope and explicitly reports missing configuration without discovering credentials", async () => {
  const store = storeAt();
  expect(() =>
    createGmailSource({ ...config, readAndAnalyze: false } as never, { store }),
  ).toThrow();
  expect(() => createGmailSource({ ...config, labelIds: [] }, { store })).toThrow();
  const source = createGmailSource(config, { store });
  const page = await ingestGmailPage(source, store);
  expect(page.coverage.status).toBe("unavailable");
  expect(page.coverage.coveredFrom).toBeNull();
  expect(page.coverage.reason).toContain("owner-approved");
  expect(store.sources()).toEqual([]);
});

it("resumes multi-page reads across SQLite reopen with provenance, duplicates and atomic checkpoints", async () => {
  const dir = mkdtempSync(join(tmpdir(), "ia9j13-synthetic-"));
  dirs.push(dir);
  const path = join(dir, "assistant.sqlite");
  const h = harness(storeAt(path));
  h.setHandler((url) => {
    if (url.pathname.endsWith("/profile"))
      return { emailAddress: config.accountId, historyId: "10" };
    if (url.pathname.endsWith("/messages")) {
      expect(url.searchParams.get("labelIds")).toBe("INBOX");
      expect(url.searchParams.get("q")).toMatch(/^after:\d+ before:\d+$/);
      expect(url.searchParams.get("maxResults")).toBe("1");
      return url.searchParams.has("pageToken")
        ? { messages: [{ id: "b" }] }
        : { messages: [{ id: "a" }], nextPageToken: "second" };
    }
    return message(url.pathname.split("/").at(-1)!);
  });
  const first = await h.poll();
  expect(first.coverage.status).toBe("fixture");
  expect(first.records[0]).toMatchObject({
    externalId: "a",
    threadId: "thread_a",
    authorId: "sender@example.test",
    ownerAuthored: false,
    occurredAt: instant,
  });
  const excerpts = h.transport.mock.calls.filter(
    ([url]) => new URL(String(url)).searchParams.get("format") === "full",
  );
  expect(excerpts).toHaveLength(1);
  expect(new URL(String(excerpts[0]![0])).searchParams.get("fields")).toBe(
    "id,threadId,historyId,internalDate,labelIds,snippet,payload(headers)",
  );
  expect(first.records[0]!.uri).toContain("authuser=owner%40example.test#all/thread_a");
  const saved = h.store.sourceCursor("gmail", config.accountId, h.source.scope)!;
  expect(saved).toBe(first.nextCursor);
  await h.source.readPage({ cursor: saved }); // speculative read must not advance durable state
  expect(h.store.sourceCursor("gmail", config.accountId, h.source.scope)).toBe(saved);
  h.store.close();
  stores.splice(stores.indexOf(h.store), 1);
  const reopened = harness(storeAt(path));
  reopened.setHandler((url) => {
    expect(url.pathname).not.toContain("profile");
    if (url.pathname.endsWith("/messages")) {
      expect(url.searchParams.get("pageToken")).toBe("second");
      return { messages: [{ id: "b" }] };
    }
    return message("b");
  });
  await reopened.poll();
  expect(reopened.store.sources().map((r) => r.externalId)).toEqual(["a", "b"]);
  await ingestGmailPage(reopened.source, reopened.store);
  expect(reopened.store.sources()).toHaveLength(2);
});

it("checks every label/time boundary before persistence and never requests full bodies/attachments", async () => {
  for (const extra of [
    { labelIds: ["OTHER"] },
    { labelIds: ["INBOX", "TRASH"] },
    { internalDate: String(Date.parse(config.from!) - 1) },
    { internalDate: String(Date.parse(config.to!)) },
  ]) {
    const h = harness();
    h.setHandler((url) =>
      url.pathname.endsWith("/profile")
        ? { emailAddress: config.accountId, historyId: "10" }
        : url.pathname.endsWith("/messages")
          ? { messages: [{ id: "a" }] }
          : message("a", "11", extra),
    );
    expect((await h.poll()).records).toEqual([]);
    expect(h.store.sources()).toEqual([]);
    const get = h.transport.mock.calls.find(([url]) => String(url).includes("messages/a"))!;
    expect(new URL(String(get[0])).searchParams.get("format")).toBe("metadata");
    expect(new URL(String(get[0])).searchParams.get("fields")).not.toContain("snippet");
    expect(
      h.transport.mock.calls.filter(([url]) => String(url).includes("messages/a")),
    ).toHaveLength(1);
  }
  const h = harness(undefined, { labelIds: ["INBOX", "IMPORTANT"] });
  expect((await h.poll()).records).toEqual([]);
  const listed = h.transport.mock.calls.find(([url]) =>
    new URL(String(url)).pathname.endsWith("/messages"),
  )!;
  expect(new URL(String(listed[0])).searchParams.getAll("labelIds")).toEqual([
    "INBOX",
    "IMPORTANT",
  ]);
});

it.each([
  ["2026-12-01T00:00Z", "2026-12-03T00:00Z"],
  ["2026-12-01T00:00:00Z", "2026-12-03T00:00:00Z"],
  ["2026-12-01T00:00:00.0Z", "2026-12-03T00:00:00.00Z"],
  ["2026-12-01T00:00:00.000Z", "2026-12-03T00:00:00Z"],
  ["2026-12-01T00:00:00.1Z", "2026-12-01T00:00:00.125Z"],
  ["2026-12-01T00:00:00.125Z", "2026-12-01T00:00:00.13Z"],
])(
  "enforces exact [from,to) edges and outward provider rounding for %s to %s",
  async (from, to) => {
    const lower = Date.parse(from);
    const upper = Date.parse(to);
    for (const date of [lower - 1, lower, upper - 1, upper]) {
      const h = harness(undefined, { from, to });
      h.setHandler((url) => {
        if (url.pathname.endsWith("/profile"))
          return { emailAddress: config.accountId, historyId: "10" };
        if (url.pathname.endsWith("/messages")) {
          // Strict second-resolution provider bounds must retain every valid edge.
          const query = url.searchParams.get("q")!;
          expect(query).toBe(
            `after:${Math.floor(lower / 1000) - 1} before:${Math.ceil(upper / 1000)}`,
          );
          const [after, before] = query.split(" ").map((part) => Number(part.split(":")[1]) * 1000);
          if (date >= lower && date < upper) {
            expect(date).toBeGreaterThan(after!);
            expect(date).toBeLessThan(before!);
          }
          // Return coarse-query false positives too, to exercise metadata filtering.
          return { messages: [{ id: "a" }] };
        }
        return message("a", "11", { internalDate: String(date) });
      });
      const expected = date >= lower && date < upper ? 1 : 0;
      expect((await h.poll()).records).toHaveLength(expected);
      expect(h.store.sources()).toHaveLength(expected);
      expect(
        h.transport.mock.calls.filter(
          ([url]) => new URL(String(url)).searchParams.get("format") === "full",
        ),
      ).toHaveLength(expected);
    }
  },
);

it("rechecks exact time edges after metadata before persisting an excerpt", async () => {
  const from = "2026-12-01T00:00:00Z";
  const to = "2026-12-03T00:00:00Z";
  for (const date of [Date.parse(from) - 1, Date.parse(from), Date.parse(to) - 1, Date.parse(to)]) {
    const h = harness(undefined, { from, to });
    h.setHandler((url) =>
      url.pathname.endsWith("/profile")
        ? { emailAddress: config.accountId, historyId: "10" }
        : url.pathname.endsWith("/messages")
          ? { messages: [{ id: "a" }] }
          : message("a", "11", {
              internalDate: String(
                url.searchParams.get("format") === "metadata" ? Date.parse(instant) : date,
              ),
            }),
    );
    const expected = date >= Date.parse(from) && date < Date.parse(to) ? 1 : 0;
    expect((await h.poll()).records).toHaveLength(expected);
    expect(h.store.sources()).toHaveLength(expected);
  }
});

it.each([
  ["2026-12-01T00:00:00Z", "2026-12-01T00:00:00.000Z"],
  ["2026-12-01T00:00:00.00Z", "2026-12-01T00:00:00.0Z"],
  ["2026-12-01T00:00:00Z", "2026-12-01T00:00:00.999Z"],
  ["2026-12-01T00:00:00.999Z", "2026-12-01T00:00:00Z"],
])("validates mixed-precision window ordering by instant: %s to %s", (from, to) => {
  const create = () => harness(undefined, { from, to });
  if (Date.parse(from) < Date.parse(to)) expect(create).not.toThrow();
  else expect(create).toThrow("Invalid Gmail time window");
});

it.each(["2026-12-01T00:00:00.0001Z", "2026-12-01T00:00:00.123456789Z"])(
  "rejects unsupported sub-millisecond consent bounds without rounding: %s",
  (value) => {
    expect(() => harness(undefined, { from: value })).toThrow();
    expect(() => harness(undefined, { to: value })).toThrow();
  },
);

it("detects revisions, owner attribution, label removal and deletion without losing a failed history page", async () => {
  const h = harness();
  await caughtUp(h);
  h.setHandler((url) =>
    url.pathname.endsWith("/history")
      ? {
          historyId: "30",
          history: [
            { id: "25", messagesAdded: [{ message: { id: "a" } }, { message: { id: "b" } }] },
          ],
        }
      : url.pathname.endsWith("/b")
        ? new Response("private provider body", { status: 503 })
        : message("a", "25", {
            payload: { headers: [{ name: "From", value: config.accountId }] },
            snippet: "Revised evidence",
          }),
  );
  const cursor = h.store.sourceCursor("gmail", config.accountId, h.source.scope);
  const failed = await h.poll();
  expect(failed.records).toEqual([]);
  expect(failed.coverage.status).toBe("partial");
  expect(JSON.stringify(failed)).not.toContain("private provider body");
  expect(h.store.sourceCursor("gmail", config.accountId, h.source.scope)).toBe(cursor);
  expect(h.store.sources()).toHaveLength(1);
  h.setHandler((url) =>
    url.pathname.endsWith("/history")
      ? {
          historyId: "30",
          history: [{ id: "25", messages: [{ id: "a" }] }],
        }
      : message("a", "25", {
          payload: { headers: [{ name: "From", value: config.accountId }] },
          snippet: "Revised evidence",
        }),
  );
  expect((await h.poll()).records[0]).toMatchObject({
    ownerAuthored: true,
    text: "Revised evidence",
  });
  expect(h.store.sources()).toHaveLength(2);
  h.setHandler((url) =>
    url.pathname.endsWith("/history")
      ? {
          historyId: "40",
          history: [{ id: "35", labelsRemoved: [{ message: { id: "a" } }] }],
        }
      : message("a", "35", { labelIds: [] }),
  );
  expect((await h.poll()).records[0]).toMatchObject({ externalId: "a", deleted: true, text: "" });
  // Re-add then delete, each with a distinct provider revision.
  h.setHandler((url) =>
    url.pathname.endsWith("/history")
      ? { historyId: "50", history: [{ id: "45", messages: [{ id: "a" }] }] }
      : message("a", "45"),
  );
  await h.poll();
  h.setHandler((url) =>
    url.pathname.endsWith("/history")
      ? { historyId: "60", history: [{ id: "55", messagesDeleted: [{ message: { id: "a" } }] }] }
      : new Response(null, { status: 404 }),
  );
  expect((await h.poll()).records[0]).toMatchObject({ deleted: true, text: "" });
});

it("expires history into bounded resync and reconciles retained deletions without inferring from missing list pages", async () => {
  const h = harness();
  await caughtUp(h);
  h.setHandler(() => new Response(null, { status: 404 }));
  const expired = await h.poll();
  expect(expired.coverage.reason).toContain("history expired");
  expect(expired.nextCursor).toBeNull();
  expect(h.store.sources()).toHaveLength(1);
  h.setHandler((url) =>
    url.pathname.endsWith("/profile")
      ? { emailAddress: config.accountId, historyId: "50" }
      : url.pathname.endsWith("/messages")
        ? {}
        : new Response(null, { status: 404 }),
  );
  expect((await h.poll()).records).toEqual([]);
  expect((await h.poll()).records[0]).toMatchObject({ externalId: "a", deleted: true });
});

it("rejects account mismatch, broad scopes, expired credentials and revocation; sanitizes credential errors", async () => {
  for (const grant of [
    null,
    { ...credential, accountId: "other@example.test" },
    { ...credential, expiresAt: instant },
    { ...credential, scopes: [GMAIL_READONLY_SCOPE, "gmail.send"] },
    { ...credential, scopes: [] },
  ]) {
    const h = harness();
    h.setGrant(grant);
    expect((await h.poll()).coverage.status).toBe("unauthorized");
    expect(h.transport).not.toHaveBeenCalled();
  }
  const h = harness();
  h.setHandler(() => new Response("private", { status: 401 }));
  expect((await h.poll()).coverage.status).toBe("unauthorized");
  h.access.credential.mockRejectedValueOnce(new Error("synthetic-secret"));
  expect(JSON.stringify(await h.poll())).not.toContain("synthetic-secret");
  h.setHandler(() => ({ emailAddress: "other@example.test", historyId: "10" }));
  expect((await h.poll()).coverage.status).toBe("unauthorized");
});

it("honors Retry-After without sleeping or advancing checkpoints and distinguishes policy denials", async () => {
  const h = harness();
  h.setHandler(() => new Response(null, { status: 429, headers: { "Retry-After": "120" } }));
  expect((await h.poll()).coverage.reason).toContain("rate limited");
  const calls = h.transport.mock.calls.length;
  await h.poll();
  expect(h.transport).toHaveBeenCalledTimes(calls);
  h.setTime("2026-12-02T08:02:01Z");
  h.setHandler(() => new Response(null, { status: 403 }));
  expect((await h.poll()).coverage.status).toBe("unavailable");
});

it("disconnect cancels outstanding reads and consent/cancellation prevent further network access", async () => {
  const h = harness();
  h.access.credential.mockImplementationOnce(async () => {
    h.source.disconnect();
    return credential;
  });
  expect((await h.poll()).coverage.status).toBe("disabled");
  expect(h.transport).not.toHaveBeenCalled();
  await h.poll();
  expect(h.transport).not.toHaveBeenCalled();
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
});

it("bounds response bytes, provider schemas and record budgets; rejects cross-scope cursors", async () => {
  const h = harness();
  h.setHandler(() => new Response("x".repeat(65_537)));
  expect((await h.source.readPage({ maxBytes: 65_536 })).coverage.reason).toContain("byte budget");
  h.setHandler(() => ({ messages: [{ id: "../../drafts" }] }));
  expect((await h.poll()).records).toEqual([]);
  const clean = harness();
  const first = await clean.poll();
  const other = harness(undefined, { labelIds: ["OTHER"] });
  expect((await other.source.readPage({ cursor: first.nextCursor! })).coverage.reason).toContain(
    "different scope",
  );
  await caughtUp(clean);
  clean.setHandler(() => ({
    historyId: "30",
    history: [{ id: "20", messages: [{ id: "a" }, { id: "b" }] }],
  }));
  const saved = clean.store.sourceCursor("gmail", config.accountId, clean.source.scope)!;
  expect((await clean.source.readPage({ cursor: saved, limit: 1 })).nextCursor).toBe(saved);
});

it("rolls back records and checkpoints on commit failure then retries the identical page", async () => {
  const h = harness();
  const fail = vi.spyOn(h.store, "putCoverage").mockImplementationOnce(() => {
    throw new Error("synthetic SQLite failure");
  });
  await expect(h.poll()).rejects.toThrow("SQLite failure");
  expect(h.store.sources()).toEqual([]);
  expect(h.store.sourceCursor("gmail", config.accountId, h.source.scope)).toBeUndefined();
  fail.mockRestore();
  h.restart();
  expect((await h.poll()).records).toHaveLength(1);
  expect(h.store.sources()).toHaveLength(1);
});

it("isolates scope reconciliation and hands committed evidence to automatic memory without source tools", async () => {
  const h = harness();
  const page = await h.poll();
  const other = harness(h.store, { labelIds: ["OTHER"] });
  await other.poll();
  const noOther = await other.poll();
  expect(noOther.records).toEqual([]); // other scope must not tombstone INBOX evidence
  const source = page.records[0]!;
  const generate = createFakeAssistantGenerator({
    version: 1,
    claims: [
      {
        kind: "commitment",
        subject: JSON.stringify(["gmail", config.accountId, "sender@example.test"]),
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
  expect(h.store.memories("synthetic-assistant")[0]!.sourceRefs[0]!.externalId).toBe("a");
  expect(h.store.coverage().every((c) => c.status !== "ok")).toBe(true);
  h.source.disconnect();
  await h.poll();
  const reads = h.transport.mock.calls.length;
  memory.disconnect("gmail", config.accountId);
  await h.poll();
  expect(h.transport).toHaveBeenCalledTimes(reads);
  expect(h.store.sources().every((r) => !r.text)).toBe(true);
  expect(h.store.coverage().every((c) => c.status === "disabled")).toBe(true);
});

it("resumes incremental history pages from the original history checkpoint until the final page", async () => {
  const h = harness();
  await caughtUp(h);
  h.setHandler((url) => {
    if (!url.pathname.endsWith("/history")) return message("a", "21");
    expect(url.searchParams.get("startHistoryId")).toBe("10");
    return url.searchParams.has("pageToken")
      ? { historyId: "40" }
      : {
          historyId: "30",
          history: [{ id: "20", messages: [{ id: "a" }] }],
          nextPageToken: "next_history",
        };
  });
  const first = await h.poll();
  expect(JSON.parse(first.nextCursor!).h).toBe("10");
  expect(JSON.parse(first.nextCursor!).p).toBe("next_history");
  h.restart();
  const last = await h.poll();
  expect(JSON.parse(last.nextCursor!).h).toBe("40");
  expect(JSON.parse(last.nextCursor!).p).toBeUndefined();
});

it("restarts expired list cursors, preserves empty live coverage as partial and rejects oversized cursors", async () => {
  const h = harness(undefined, { synthetic: false });
  const first = await h.poll();
  expect(first.coverage.status).toBe("partial");
  expect(first.coverage.coveredTo).toBeNull();
  const saved = JSON.parse(first.nextCursor!);
  saved.m = "scan";
  saved.p = "expired";
  h.setHandler(() => new Response(null, { status: 400 }));
  const expired = await h.source.readPage({ cursor: JSON.stringify(saved) });
  expect(expired.coverage.reason).toContain("list cursor expired");
  expect(expired.nextCursor).toBeNull();
  h.setHandler((url) =>
    url.pathname.endsWith("/profile")
      ? { emailAddress: config.accountId, historyId: "10" }
      : { messages: [], nextPageToken: '"'.repeat(100) },
  );
  const overflow = await h.source.readPage();
  expect(overflow.coverage.status).toBe("partial");
  expect(overflow.records).toEqual([]);
  expect(overflow.nextCursor).toBeNull();
});

it("stops between requests when the approved credential expires and resyncs oversized history changes", async () => {
  const expired = harness();
  expired.setHandler(() => {
    expired.setTime(credential.expiresAt);
    return { emailAddress: config.accountId, historyId: "10" };
  });
  expect((await expired.poll()).coverage.status).toBe("unauthorized");
  expect(expired.transport).toHaveBeenCalledTimes(1);
  const h = harness();
  await caughtUp(h);
  h.setHandler(() => ({
    historyId: "30",
    history: [
      {
        id: "20",
        messagesAdded: Array.from({ length: 100 }, (_, i) => ({ message: { id: `a${i}` } })),
        messagesDeleted: [{ message: { id: "b" } }],
      },
    ],
  }));
  const reset = await h.poll();
  expect(reset.nextCursor).toBeNull();
  expect(reset.coverage.reason).toContain("exceeds bounded page size");
  expect(h.store.sources()).toHaveLength(1);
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

it("without a stored window reads the last week at read time", async () => {
  const h = harness(storeAt(), { from: undefined, to: undefined });
  h.setTime("2027-03-10T12:00:00.000Z");
  h.setGrant({ ...credential, expiresAt: "2027-04-01T00:00:00Z" });
  await h.poll();
  const list = h.transport.mock.calls
    .map(([url]) => new URL(String(url)))
    .find((url) => url.pathname.endsWith("/messages"))!;
  const q = list.searchParams.get("q")!;
  expect(q).toContain(`after:${Date.parse("2027-03-03T00:00:00Z") / 1000 - 1}`);
  expect(q).toContain(`before:${Date.parse("2027-03-12T00:00:00Z") / 1000}`);
});
