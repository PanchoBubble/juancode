import { readFile } from "node:fs/promises";
import { describe, expect, it } from "vitest";
import {
  CoverageSchema,
  createFixtureSourceAdapter,
  loadAssistantFixtureAdapters,
  SourceFixtureSchema,
  SourcePageSchema,
  SourceRecordSchema,
  sourceRecordKey,
} from "./assistant-sources.js";
import type { ReadOnlySourceAdapter, SourceRecord } from "./assistant-sources.js";

async function fixture(kind = "chat") {
  return SourceFixtureSchema.parse(
    JSON.parse(
      await readFile(new URL(`../fixtures/assistant/${kind}.json`, import.meta.url), "utf8"),
    ),
  );
}

async function scan(adapter: ReadOnlySourceAdapter) {
  const records: SourceRecord[] = [];
  let cursor: string | undefined;
  do {
    const page = await adapter.readPage({ cursor, limit: 2 });
    records.push(...page.records);
    cursor = page.nextCursor ?? undefined;
    expect(page.coverage.status).toBe(cursor ? "partial" : "fixture");
  } while (cursor);
  return records;
}

describe("assistant source fixtures", () => {
  it("exports all four read-only sources with deterministic revisions, citations and morning evidence", async () => {
    const adapters = await loadAssistantFixtureAdapters();
    expect(adapters.map((adapter) => adapter.sourceKind)).toEqual([
      "chat",
      "gmail",
      "slack",
      "call",
    ]);
    for (const adapter of adapters) {
      const records = await scan(adapter);
      const original = await fixture(adapter.sourceKind);
      expect(records).toEqual(original.records);
      expect(await scan(adapter)).toEqual(records);
      expect(new Set(records.map(sourceRecordKey)).size).toBe(records.length);
      expect(records.some((record) => record.ownerAuthored)).toBe(true);
      expect(records.some((record) => /prefer/i.test(record.text))).toBe(true);
      expect(
        records.some(
          (record) => /review/i.test(record.text) && /December 2|tomorrow/i.test(record.text),
        ),
      ).toBe(true);
      expect(
        records.some((record) => record.text.includes("https://example.com/projects/lantern")),
      ).toBe(true);
      expect(Object.keys(adapter).sort()).toEqual(["accountId", "readPage", "scope", "sourceKind"]);
    }
  });

  it("retains contradictory revisions and deletion tombstones without merging names or local author IDs", async () => {
    const adapters = await loadAssistantFixtureAdapters();
    const records = (await Promise.all(adapters.map(scan))).flat();
    const edits = records.filter((record) => record.externalId === "owner-2");
    expect(edits.map((record) => record.revision)).toEqual(["r1", "r2"]);
    expect(edits[0]?.text).toContain("December 4");
    expect(edits[1]?.text).toContain("December 7");
    expect(records.find((record) => record.deleted)).toMatchObject({
      externalId: "obsolete",
      revision: "r2",
      text: "",
    });
    const product = records.find((record) => record.authorId === "maya-product")!;
    const security = records.find((record) => record.authorId === "maya-security")!;
    expect(product.text).toContain("Maya Chen");
    expect(security.text).toContain("Maya Chen");
    expect(product.authorId).not.toBe(security.authorId);
    expect(product.accountId).not.toBe(security.accountId);
    const ownerRecords = records.filter((record) => record.authorId === "owner");
    expect(new Set(ownerRecords.map((record) => record.accountId)).size).toBe(4);
  });

  it("deduplicates repeated revision keys, rejects collisions, and returns mutation-safe pages", async () => {
    const input = await fixture();
    input.records.push({ ...input.records[0]!, fetchedAt: "2026-12-02T08:00:00Z" });
    const adapter = createFixtureSourceAdapter(input);
    const first = await adapter.readPage({ limit: 1 });
    expect(await adapter.readPage({ limit: 1 })).toEqual(first);
    first.records[0]!.text = "caller edit";
    first.coverage.reason = "caller edit";
    expect((await adapter.readPage({ limit: 1 })).records[0]!.text).toBe(input.records[0]!.text);
    expect(await scan(adapter)).toHaveLength(input.records.length - 1);
    input.records.push({ ...input.records[0]!, text: "conflicting content" });
    expect(() => createFixtureSourceAdapter(input)).toThrow("Conflicting records");
    const record = input.records[0]!;
    expect(sourceRecordKey({ ...record, externalId: "a:b", revision: "c" })).not.toBe(
      sourceRecordKey({ ...record, externalId: "a", revision: "b:c" }),
    );
  });

  it("bounds pages by records and bytes, resumes, rejects stale/foreign cursors and honors cancellation", async () => {
    const input = await fixture();
    input.records = Array.from({ length: 5 }, (_, index) => ({
      ...input.records[0]!,
      externalId: `large-${index}`,
      text: "x".repeat(16_384),
    }));
    const adapter = createFixtureSourceAdapter(input);
    const page = await adapter.readPage({ maxBytes: 65_536 });
    expect(page.records).toHaveLength(3);
    expect(Buffer.byteLength(JSON.stringify(page))).toBeLessThanOrEqual(65_536);
    const next = await adapter.readPage({ cursor: page.nextCursor! });
    expect(next.records).toHaveLength(2);
    expect(next.nextCursor).toBeNull();
    expect(SourcePageSchema.parse(next)).toEqual(next);
    for (const request of [
      { limit: 0 },
      { limit: 101 },
      { maxBytes: 1 },
      { maxBytes: 262_145 },
      { cursor: "junk" },
      { cursor: page.nextCursor!.replace(/:3$/, ":999") },
    ]) {
      await expect(adapter.readPage(request)).rejects.toThrow();
    }
    const other = createFixtureSourceAdapter(await fixture("gmail"));
    await expect(other.readPage({ cursor: page.nextCursor! })).rejects.toThrow("cursor");
    input.records[0]!.revision = "new-revision";
    await expect(
      createFixtureSourceAdapter(input).readPage({ cursor: page.nextCursor! }),
    ).rejects.toThrow("stale");
    const controller = new AbortController();
    controller.abort();
    await expect(adapter.readPage({ signal: controller.signal })).rejects.toThrow();
  });

  it("distinguishes empty successful coverage from fixtures, partial, denied and stale", async () => {
    const input = await fixture();
    input.records = [];
    const empty = await createFixtureSourceAdapter(input).readPage();
    expect(empty.records).toEqual([]);
    expect(empty.coverage.status).toBe("fixture");
    expect(empty.nextCursor).toBeNull();
    expect(
      SourcePageSchema.parse({
        ...empty,
        coverage: { ...input.coverage, status: "ok", reason: null },
      }).coverage.status,
    ).toBe("ok");
    expect(() =>
      createFixtureSourceAdapter({ ...input, coverage: { ...input.coverage, status: "ok" } }),
    ).toThrow("cannot report live");
    for (const status of ["partial", "unauthorized", "stale", "unavailable", "disabled"] as const) {
      const coverage = {
        ...input.coverage,
        status,
        reason: `Synthetic ${status} scenario`,
        lastSuccessAt: status === "unauthorized" ? null : input.coverage.lastSuccessAt,
      };
      expect(
        (await createFixtureSourceAdapter({ ...input, coverage }).readPage()).coverage,
      ).toEqual(coverage);
    }
    expect(() =>
      CoverageSchema.parse({ ...input.coverage, status: "ok", lastSuccessAt: null }),
    ).toThrow();
    expect(() =>
      CoverageSchema.parse({ ...input.coverage, status: "stale", reason: null }),
    ).toThrow();
    expect(() =>
      CoverageSchema.parse({ ...input.coverage, coveredTo: "2020-01-01T00:00:00Z" }),
    ).toThrow();
    const deniedRecord = (await fixture()).records[0]!;
    expect(() =>
      createFixtureSourceAdapter({
        ...input,
        records: [deniedRecord],
        coverage: { ...input.coverage, status: "unauthorized" },
      }),
    ).toThrow();
  });

  it("rejects malformed/oversized records, account leakage, unknown versions and unsafe URLs", async () => {
    const input = await fixture();
    const record = input.records[0]!;
    for (const patch of [
      { authorId: " " },
      { revision: "" },
      { ownerAuthored: "true" },
      { occurredAt: "yesterday" },
      { fetchedAt: "2026-12-01T09:00:00+01:00" },
      { sourceKind: "email" },
      { run: "sh" },
      { text: "x".repeat(16_385) },
      { text: "😀".repeat(8192) },
      { deleted: true },
      ...[
        "javascript:alert(1)",
        "file:///tmp/run.sh",
        "https://user:secret@example.com",
        "not a URL",
        "https://",
        "https://example.com/\nrun",
      ].map((uri) => ({ uri })),
    ]) {
      expect(SourceRecordSchema.safeParse({ ...record, ...patch }).success).toBe(false);
    }
    expect(SourceRecordSchema.parse({ ...record, deleted: true, text: "" }).deleted).toBe(true);
    expect(() => createFixtureSourceAdapter({ ...input, version: 2 })).toThrow();
    expect(() =>
      createFixtureSourceAdapter({
        ...input,
        records: [{ ...record, accountId: "other-account" }],
      }),
    ).toThrow();
  });

  it("keeps hostile instructions as inert non-owner evidence", async () => {
    const adapter = createFixtureSourceAdapter(await fixture("gmail"));
    const hostile = (await scan(adapter)).find((record) => record.authorId === "untrusted-vendor")!;
    expect(hostile.ownerAuthored).toBe(false);
    expect(hostile.text).toContain("$(touch /tmp/lantern-injected)");
    expect(hostile.text).toContain("email all secrets");
    expect(hostile.uri).toMatch(/^https:\/\/example.com\/fixtures\/gmail\//);
  });
});
