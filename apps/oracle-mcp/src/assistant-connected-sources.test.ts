import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, afterEach, expect, it, vi } from "vitest";
import { AssistantStore } from "./assistant-store.ts";
import { createHash } from "node:crypto";
import { AssistantService } from "./assistant-service.ts";
import { authorizeGoogle, googleAccount } from "./assistant-connect.ts";
import { createConnectedSources, loadConnectedSources } from "./assistant-connected-sources.ts";
import { createCalendarSource, CALENDAR_READONLY_SCOPE } from "./assistant-calendar-source.ts";

const dir = mkdtempSync(join(tmpdir(), "juancode-connections-"));
const store = new AssistantStore(":memory:");
const selection = {
  accountId: "owner@example.test",
  calendarId: "owner@example.test",
  from: "2026-12-01T00:00:00.000Z",
  to: "2026-12-20T00:00:00.000Z",
};
const event = {
  id: "fixture-event",
  summary: "Plan the test",
  description: "Synthetic calendar evidence",
  htmlLink: "https://example.test/untrusted",
  start: { dateTime: "2026-12-03T10:00:00Z" },
  end: { dateTime: "2026-12-03T11:00:00Z" },
  updated: "2026-12-02T00:00:00Z",
};
const grant = { clientId: "fixture", clientSecret: "test-only", refreshToken: "test-only" };

afterEach(() => vi.restoreAllMocks());
afterAll(() => {
  store.close();
  rmSync(dir, { recursive: true, force: true });
});

it("shows unconfigured Calendar without creating stored Calendar state", async () => {
  const db = new AssistantStore(":memory:");
  const service = new AssistantService(db);
  try {
    expect(service.snapshot().coverage).toContainEqual(
      expect.objectContaining({
        sourceKind: "calendar",
        status: "unavailable",
      }),
    );
    expect(db.coverage().some((row) => row.sourceKind === "calendar")).toBe(false);
  } finally {
    await service.stop();
    db.close();
  }
});

it("registers local settings without connecting or enabling analysis", async () => {
  const fetch = vi.fn<typeof globalThis.fetch>();
  const service = new AssistantService(store, {
    sources: (db) =>
      createConnectedSources({ version: 1, calendar: { ...selection, grant } }, db, fetch),
  });
  try {
    expect(service.snapshot().coverage).toContainEqual(
      expect.objectContaining({
        sourceKind: "calendar",
        accountId: selection.accountId,
        status: "disabled",
      }),
    );
    expect(fetch).not.toHaveBeenCalled();
  } finally {
    await service.stop();
  }
  const path = join(dir, "connections.json");
  writeFileSync(path, JSON.stringify({ version: 1, calendar: { ...selection, grant } }), {
    mode: 0o644,
  });
  vi.spyOn(console, "warn").mockImplementation(() => {});
  expect(loadConnectedSources(store, path)).toEqual([]);
});

it("only requests explicitly selected Calendar evidence with an exactly scoped token", async () => {
  const token = vi.fn().mockResolvedValue({
    accessToken: "test-only",
    scopes: [CALENDAR_READONLY_SCOPE],
    expiresAt: "2027-01-01T00:00:00.000Z",
  });
  const fetch = vi.fn<typeof globalThis.fetch>();
  fetch.mockResolvedValueOnce(Response.json({ items: [event] }));
  const source = createCalendarSource(selection, {
    store,
    credential: token,
    fetch,
    now: () => "2026-12-02T12:00:00.000Z",
  });
  const result = await source.readPage();
  expect(result.coverage.status).toBe("ok");
  expect(result.records[0]).toMatchObject({
    sourceKind: "calendar",
    text: expect.stringContaining("Plan the test"),
    uri: "https://calendar.google.com/calendar/",
  });
  const [url, request] = fetch.mock.calls[0]!;
  expect(String(url)).toContain("/calendars/owner%40example.test/events?");
  expect(String(url)).toContain("timeMin=2026-12-01");
  expect(request).toMatchObject({ method: "GET", redirect: "error" });
  token.mockResolvedValue({
    accessToken: "test-only",
    scopes: ["broad"],
    expiresAt: "2027-01-01T00:00:00.000Z",
  });
  expect((await source.readPage()).coverage.status).toBe("unauthorized");
  expect(fetch).toHaveBeenCalledTimes(1);
});

it("uses a single Google read-only grant and binds the OAuth callback to PKCE state", async () => {
  const exchange = vi.fn<typeof globalThis.fetch>();
  let browserFlow: Promise<void> | undefined;
  exchange.mockResolvedValue(
    Response.json({
      scope: CALENDAR_READONLY_SCOPE,
      refresh_token: "fixture-refresh-token",
      access_token: "fixture-access-token",
    }),
  );
  const result = await authorizeGoogle(
    {
      client_id: "fixture.apps.googleusercontent.com",
      client_secret: "fixture",
    },
    CALENDAR_READONLY_SCOPE,
    selection.accountId,
    (url) => {
      expect(url.origin).toBe("https://accounts.google.com");
      expect(url.searchParams.get("scope")).toBe(CALENDAR_READONLY_SCOPE);
      const redirect = new URL(url.searchParams.get("redirect_uri")!);
      redirect.searchParams.set("code", "fixture-code");
      redirect.searchParams.set("state", "wrong-state");
      browserFlow = fetch(redirect).then(async (wrong) => {
        expect(wrong.status).toBe(400);
        await wrong.text();
        redirect.searchParams.set("state", url.searchParams.get("state")!);
        expect((await fetch(redirect)).ok).toBe(true);
        const body = exchange.mock.calls[0]?.[1]?.body as URLSearchParams | undefined;
        expect(
          createHash("sha256")
            .update(body?.get("code_verifier") ?? "")
            .digest("base64url"),
        ).toBe(url.searchParams.get("code_challenge"));
      });
    },
    exchange,
  );
  await browserFlow;
  expect(result.refreshToken).toBe("fixture-refresh-token");
  expect(exchange).toHaveBeenCalledTimes(1);
  expect(String(exchange.mock.calls[0]![0])).toBe("https://oauth2.googleapis.com/token");
});

it("reads the consenting Google account from the granted read-only API", async () => {
  const fetch = vi
    .spyOn(globalThis, "fetch")
    .mockResolvedValueOnce(Response.json({ emailAddress: "owner@example.com" }))
    .mockResolvedValueOnce(Response.json({ summary: "owner@example.com" }))
    .mockResolvedValueOnce(new Response(null, { status: 403 }));
  try {
    await expect(googleAccount("gmail", "fixture")).resolves.toBe("owner@example.com");
    await expect(googleAccount("calendar", "fixture")).resolves.toBe("owner@example.com");
    await expect(googleAccount("gmail", "fixture")).rejects.toThrow();
    expect(String(fetch.mock.calls[1]![0])).toContain("/calendars/primary/events");
  } finally {
    fetch.mockRestore();
  }
});

it("does not read Slack messages with an over-scoped installed token", async () => {
  const fetch = vi
    .fn<typeof globalThis.fetch>()
    .mockResolvedValue(
      Response.json(
        { ok: true, team_id: "T123", user_id: "U123" },
        { headers: { "x-oauth-scopes": "identify,channels:history,chat:write" } },
      ),
    );
  const [source] = createConnectedSources(
    {
      version: 1,
      slack: {
        workspaceId: "T123",
        ownerUserId: "U123",
        credentialBindingId: "fixture",
        channels: [{ id: "C123", kind: "public" }],
        from: selection.from,
        to: selection.to,
        accessToken: "test-only",
        scopes: ["channels:history"],
        expiresAt: new Date(Date.now() + 60_000).toISOString(),
      },
    },
    store,
    fetch,
  );
  const page = await source!.readPage();
  expect(page.coverage.status).toBe("unauthorized");
  expect(page.records).toEqual([]);
  expect(fetch).toHaveBeenCalledTimes(1);
  expect(String(fetch.mock.calls[0]![0])).toBe("https://slack.com/api/auth.test");
});

it("loads the Slack connector as a search source, ignoring an older file's channel list", () => {
  const [source] = createConnectedSources(
    {
      version: 1,
      slackConnector: {
        workspaceId: "T123",
        ownerUserId: "U123",
        domain: "acme",
        channels: [{ id: "C123", kind: "public" }],
        from: selection.from,
        to: selection.to,
      },
    },
    store,
  );
  expect(source).toMatchObject({ sourceKind: "slack", accountId: "T123" });
  // No connector call at load: reads happen only on poll.
  expect(source!.scope).toMatch(/^slack:[a-f0-9]{64}$/);
});

it("reads Calendar for today even when the stored window has lapsed", async () => {
  const fetch = vi.fn<typeof globalThis.fetch>().mockResolvedValue(Response.json({ items: [] }));
  const [source] = createConnectedSources(
    {
      version: 1,
      calendar: { ...selection, from: "2026-11-26T09:51:59Z", to: "2026-12-10T09:51:59Z", grant },
    },
    store,
    fetch,
  );
  const now = new Date();
  const token = Response.json({
    access_token: "test-only",
    token_type: "Bearer",
    expires_in: 3600,
    scope: CALENDAR_READONLY_SCOPE,
  });
  fetch.mockResolvedValueOnce(token);
  expect((await source!.readPage()).coverage.status).toBe("ok");
  const url = new URL(String(fetch.mock.calls[1]![0]));
  expect(Date.parse(url.searchParams.get("timeMin")!)).toBeLessThanOrEqual(now.getTime());
  expect(Date.parse(url.searchParams.get("timeMax")!)).toBeGreaterThan(now.getTime());
});

it("tombstones more than 100 stale Calendar events across bounded polls", async () => {
  const db = new AssistantStore(":memory:");
  try {
    const fetch = vi.fn<typeof globalThis.fetch>(async () => Response.json({ items: [] }));
    const source = createCalendarSource(selection, {
      store: db,
      fetch,
      credential: async () => ({
        accessToken: "test-only",
        scopes: [CALENDAR_READONLY_SCOPE],
        expiresAt: "2027-01-01T00:00:00.000Z",
      }),
      now: () => "2026-12-02T12:00:00.000Z",
    });
    const prefix = source.scope.slice(0, 25) + ":";
    for (let i = 0; i < 130; i++) {
      db.putSource({
        version: 1,
        sourceKind: "calendar",
        accountId: selection.accountId,
        externalId: `${prefix}stale-${i}`,
        threadId: `${prefix}stale-${i}`,
        revision: "2026-11-01T00:00:00Z:old",
        authorId: selection.calendarId,
        occurredAt: "2026-11-02T10:00:00.000Z",
        fetchedAt: "2026-11-01T00:00:00.000Z",
        uri: "https://calendar.google.com/calendar/",
        text: "Old event",
        ownerAuthored: false,
      });
    }
    // Each revision is its own row; the newest one per event decides whether it is live.
    const live = () =>
      [...new Map(db.sources().map((record) => [record.externalId, record])).values()].filter(
        (record) => !record.deleted,
      ).length;
    const first = await source.readPage();
    expect(first.coverage).toMatchObject({
      status: "partial",
      reason: "Calendar reconciliation in progress",
    });
    expect(first.records).toHaveLength(100);
    db.ingest({ sources: first.records, coverage: first.coverage, cursor: "" });
    expect(live()).toBe(30);
    const second = await source.readPage();
    expect(second.coverage.status).toBe("ok");
    db.ingest({ sources: second.records, coverage: second.coverage, cursor: "" });
    expect(live()).toBe(0);
  } finally {
    db.close();
  }
});

it("reads Calendar 90 days ahead and stores every page of a multi-page window", async () => {
  const db = new AssistantStore(":memory:");
  try {
    const now = "2026-12-17T12:00:00.000Z";
    const events = Array.from({ length: 120 }, (_, i) => ({
      ...event,
      id: `evt-${i}`,
      start: { dateTime: "2026-12-18T10:00:00Z" },
      end: { dateTime: "2026-12-18T11:00:00Z" },
    }));
    const fetch = vi.fn<typeof globalThis.fetch>(async (url) => {
      const token = new URL(String(url)).searchParams.get("pageToken");
      const start = token ? Number(token) : 0;
      const items = events.slice(start, start + 50);
      return Response.json({
        items,
        ...(start + 50 < events.length ? { nextPageToken: String(start + 50) } : {}),
      });
    });
    const source = createCalendarSource(
      { accountId: selection.accountId, calendarId: selection.calendarId },
      {
        store: db,
        fetch,
        credential: async () => ({
          accessToken: "test-only",
          scopes: [CALENDAR_READONLY_SCOPE],
          expiresAt: "2027-01-01T00:00:00.000Z",
        }),
        now: () => now,
      },
    );
    const statuses: string[] = [];
    for (let pass = 0; pass < 3; pass++) {
      const page = await source.readPage({
        cursor: db.sourceCursor("calendar", selection.accountId, source.scope),
      });
      db.ingest({ sources: page.records, coverage: page.coverage, cursor: page.nextCursor ?? "" });
      statuses.push(page.coverage.status);
    }
    expect(statuses).toEqual(["partial", "partial", "ok"]);
    const url = new URL(String(fetch.mock.calls[0]![0]));
    expect(url.searchParams.get("timeMin")).toBe("2026-12-16T00:00:00.000Z");
    expect(url.searchParams.get("timeMax")).toBe("2027-03-18T00:00:00.000Z"); // today + 91 days
    expect(db.sources().filter((record) => !record.deleted)).toHaveLength(120);
    expect(db.coverage()[0]).toMatchObject({
      status: "ok",
      coveredFrom: "2026-12-16T00:00:00.000Z",
      coveredTo: "2027-03-18T00:00:00.000Z",
    });
  } finally {
    db.close();
  }
});

it("logs Google token and Calendar failures without tokens or response bodies", async () => {
  const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
  const fetch = vi.fn<typeof globalThis.fetch>();
  const [source] = createConnectedSources(
    { version: 1, calendar: { ...selection, grant } },
    store,
    fetch,
  );
  fetch.mockResolvedValueOnce(
    Response.json(
      { error: "invalid_grant", error_description: "Token has been revoked secret-detail" },
      { status: 400 },
    ),
  );
  expect((await source!.readPage()).coverage.status).toBe("unauthorized");
  fetch.mockResolvedValueOnce(
    Response.json({
      access_token: "fresh-token-secret",
      token_type: "Bearer",
      expires_in: 3600,
      scope: CALENDAR_READONLY_SCOPE,
    }),
  );
  fetch.mockResolvedValueOnce(Response.json({ items: [{ id: "x", summary: "Private meeting" }] }));
  expect((await source!.readPage()).coverage.status).toBe("unavailable");
  const logged = warn.mock.calls.map((call) => call.join(" "));
  expect(logged[0]).toBe("[assistant] Google token refresh failed: HTTP 400 (invalid_grant)");
  expect(logged[1]).toMatch(/^\[assistant\] Calendar read failed: items\.0\.\w+:invalid_type/);
  for (const line of logged)
    expect(line).not.toMatch(/secret|test-only|Private meeting|Bearer|revoked/);
});

it("leaves out an out-of-window event and keeps all-day events at the window edge", async () => {
  const db = new AssistantStore(":memory:");
  try {
    const allDay = (id: string, start: string, end: string) => ({
      ...event,
      id,
      start: { date: start },
      end: { date: end },
    });
    const fetch = vi.fn<typeof globalThis.fetch>(async (url) =>
      new URL(String(url)).searchParams.get("pageToken")
        ? Response.json({
            timeZone: "Europe/London",
            items: [allDay("page-two", "2027-01-05", "2027-01-06")],
          })
        : Response.json({
            timeZone: "Europe/London",
            nextPageToken: "2",
            items: [
              // London is on summer time: 30 March starts at 23:00Z on the 29th, before `to`.
              allDay("last-day", "2027-03-30", "2027-03-31"),
              allDay("too-late", "2027-03-31", "2027-04-01"),
              allDay("ended", "2026-12-27", "2026-12-28"),
              allDay("first-day", "2026-12-28", "2026-12-29"),
              {
                ...event,
                id: "outside",
                start: { dateTime: "2027-04-02T10:00:00Z" },
                end: { dateTime: "2027-04-02T11:00:00Z" },
              },
            ],
          }),
    );
    const source = createCalendarSource(
      { accountId: selection.accountId, calendarId: selection.calendarId },
      {
        store: db,
        fetch,
        credential: async () => ({
          accessToken: "test-only",
          scopes: [CALENDAR_READONLY_SCOPE],
          expiresAt: "2027-01-01T00:00:00.000Z",
        }),
        now: () => "2026-12-29T12:00:00.000Z", // window: 2026-12-28 .. 2027-03-30T00:00Z
      },
    );
    const first = await source.readPage();
    expect(first.nextCursor).toBe("2");
    const second = await source.readPage({ cursor: first.nextCursor! });
    expect(second.coverage.status).toBe("ok");
    expect(
      [...first.records, ...second.records].map((r) => r.externalId.split(":").at(-1)),
    ).toEqual(["last-day", "first-day", "page-two"]);
    expect(new URL(String(fetch.mock.calls[0]![0])).searchParams.get("fields")).toContain(
      "timeZone",
    );
  } finally {
    db.close();
  }
});
