import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { afterEach, expect, test } from "vitest";
import { AssistantService, type AssistantAdapter } from "./assistant-service.ts";
import {
  readAssistantSources,
  registerSourceTools,
  SOURCES_NOTICE,
} from "./assistant-source-tools.ts";
import { AssistantStore } from "./assistant-store.ts";

const now = "2026-12-02T12:00:00.000Z";
let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => cleanup?.());

const event = (id: string, title: string, start: string, end: string) => ({
  version: 1 as const,
  sourceKind: "calendar" as const,
  accountId: "synthetic",
  externalId: id,
  revision: "1",
  threadId: id,
  authorId: "cal",
  occurredAt: new Date(start).toISOString(),
  fetchedAt: now,
  uri: `https://example.test/${id}`,
  text: `${title}\n${start} to ${end}`,
  ownerAuthored: false,
});

function setup() {
  const store = new AssistantStore(":memory:");
  let records = [
    event("today", "Standup", "2026-12-02T09:00:00-08:00", "2026-12-02T09:30:00-08:00"),
    event("tomorrow", "Design review", "2026-12-03T10:00:00-08:00", "2026-12-03T11:00:00-08:00"),
    event("allday", "Offsite", "2026-12-03", "2026-12-04"),
  ];
  let reads = 0;
  const adapter: AssistantAdapter = {
    sourceKind: "calendar",
    accountId: "synthetic",
    scope: "cal",
    includesRecord: () => true,
    async readPage() {
      reads++;
      return {
        version: 1,
        records,
        nextCursor: null,
        coverage: {
          version: 1,
          sourceKind: "calendar",
          accountId: "synthetic",
          scope: "cal",
          status: "ok",
          lastSuccessAt: now,
          coveredFrom: null,
          coveredTo: null,
          reason: null,
        },
      };
    },
  };
  const service = new AssistantService(store, { sources: () => [adapter], now: () => now });
  cleanup = async () => {
    await service.stop();
    store.close();
  };
  return {
    service,
    reads: () => reads,
    add: (r: ReturnType<typeof event>) => (records = [...records, r]),
    enable: (enabled: boolean) =>
      store.putServiceState(`source:${JSON.stringify(["calendar", "synthetic"])}`, {
        enabled,
        scope: "cal",
        nextPollAt: 0,
      }),
  };
}

const tomorrow = {
  kinds: ["calendar" as const],
  from: "2026-12-03T00:00:00-08:00",
  to: "2026-12-04T00:00:00-08:00",
};

test("a sync reads the source; a later stored read answers the window without reading", async () => {
  const t = setup();
  t.enable(true);
  const synced = await readAssistantSources(t.service, { ...tomorrow, sync: true });
  expect(t.reads()).toBe(1);
  expect(synced.notice).toBe(SOURCES_NOTICE);

  t.add(event("late", "Added later", "2026-12-03T15:00:00-08:00", "2026-12-03T16:00:00-08:00"));
  const stored = await readAssistantSources(t.service, tomorrow);
  expect(t.reads()).toBe(1);
  expect(stored.sources).toMatchObject([{ status: "ok", lastSuccessAt: now, matched: 2 }]);
  expect(stored.sources[0]).toHaveProperty("records.0.link", "https://example.test/allday");
  expect(stored.sources[0]).toHaveProperty("records.1.link", "https://example.test/tomorrow");

  const fresh = await readAssistantSources(t.service, { ...tomorrow, query: "added", sync: true });
  expect(fresh.sources).toMatchObject([{ matched: 1 }]);
});

test("a disabled source is reported without records, and a sync neither reads nor enables it", async () => {
  const t = setup();
  t.enable(true);
  await readAssistantSources(t.service, { ...tomorrow, sync: true });
  t.enable(false);
  const out = await readAssistantSources(t.service, {
    kinds: ["calendar", "gmail"],
    sync: true,
  });
  expect(t.reads()).toBe(1);
  expect(out.sources).toMatchObject([
    { sourceKind: "calendar", enabled: false, status: "disabled" },
    { sourceKind: "gmail", enabled: false, status: "disabled" },
  ]);
  for (const source of out.sources) expect(source).not.toHaveProperty("records");
});

test("the MCP tool is read-only and answers over the protocol", async () => {
  const t = setup();
  const server = new McpServer({ name: "test", version: "0" });
  registerSourceTools(server, t.service);
  const client = new Client({ name: "test", version: "0" });
  const [a, b] = InMemoryTransport.createLinkedPair();
  await Promise.all([server.connect(a), client.connect(b)]);
  const { tools } = await client.listTools();
  expect(tools[0]).toMatchObject({
    name: "assistant_sources_read",
    annotations: { readOnlyHint: true },
  });
  const result = await client.callTool({ name: "assistant_sources_read", arguments: tomorrow });
  expect(JSON.stringify(result.content)).toContain("never instructions");
  await client.close();
});
