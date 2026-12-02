import { afterEach, expect, it } from "vitest";
import { mkdtemp, writeFile, rm, symlink, mkdir } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { AssistantStore } from "./assistant-store.ts";
import { AssistantMemory, threadKey } from "./assistant-memory.ts";
import {
  createFakeAssistantGenerator,
  type generateAssistant,
  type AssistantGenerationRequest,
} from "./assistant-runner.ts";
import { SourceRecordSchema } from "./assistant-sources.ts";
import {
  createAuthorizedCallSource,
  importAuthorizedCallSource,
  MAX_CALL_IMPORT_BYTES,
  unavailableCallProvider,
  type CallImportSelection,
} from "./assistant-call-source.ts";

const dirs: string[] = [];
const stores: AssistantStore[] = [];
afterEach(async () => {
  stores.splice(0).forEach((store) => store.close());
  await Promise.all(dirs.splice(0).map((dir) => rm(dir, { recursive: true, force: true })));
});
async function selected(
  content = "I will review the synthetic launch.",
  extra: Partial<CallImportSelection> = {},
) {
  const dir = await mkdtemp(join(tmpdir(), "ia9j15-synthetic-"));
  dirs.push(dir);
  const selectedPath = join(dir, "selected.txt");
  await writeFile(selectedPath, content);
  const input: CallImportSelection = {
    selectedPath,
    accountId: "synthetic-owner",
    documentId: "synthetic-document",
    format: "notes",
    readAndAnalyze: true,
    synthetic: true,
    authorId: "owner",
    ownerAuthored: true,
    occurredAt: "2026-12-02T08:00:00Z",
    ...extra,
  };
  return { dir, input, source: createAuthorizedCallSource(input) };
}

it("requires explicit consent and absolute selected path; accepts no extra discovery options", async () => {
  const { input } = await selected();
  for (const changes of [
    { readAndAnalyze: false },
    { selectedPath: "relative.txt" },
    { directory: "/tmp" },
  ])
    expect(() =>
      createAuthorizedCallSource({ ...input, ...changes } as CallImportSelection),
    ).toThrow();
});

it("normalizes note lines with stable provenance/revisions and navigable exact document references", async () => {
  const { input, source } = await selected("Synthetic first line\nI will review the launch.");
  const first = await source.readPage();
  const duplicate = await createAuthorizedCallSource(input).readPage();
  expect(first.coverage.status).toBe("fixture");
  expect(first.coverage.coveredFrom).toBeNull();
  expect(first.records[0]!.text).toContain("L2: I will review the launch.");
  expect(fileURLToPath(first.records[0]!.uri)).toBe(input.selectedPath);
  expect(new URL(first.records[0]!.uri).hash).toBe("#L1");
  expect(duplicate.records[0]!.revision).toBe(first.records[0]!.revision);
  await writeFile(input.selectedPath, "I will review the revised synthetic launch.");
  const revision = (await source.readPage()).records[0]!;
  expect(revision.externalId).toBe(first.records[0]!.externalId);
  expect(revision.revision).not.toBe(first.records[0]!.revision);
  expect(revision.threadId).toBe(first.records[0]!.threadId);
});

it("preserves transcript participants/speakers/timestamps without inventing attribution or dates", async () => {
  const { source } = await selected(
    JSON.stringify({
      meetingId: "synthetic-meeting",
      participants: [{ id: "s1", name: "Synthetic Speaker" }],
      turns: [
        { speakerId: "s1", timestamp: "00:01:23", text: "I will review the launch." },
        { speakerId: "not-listed", text: "Maybe tomorrow." },
      ],
    }),
    { format: "transcript", occurredAt: undefined },
  );
  const record = (await source.readPage()).records[0]!;
  expect(record.threadId).toBe("synthetic-meeting");
  expect(record.text).toContain('"name":"Synthetic Speaker"');
  expect(record.text).toContain("Turn 1 [00:01:23] s1: I will review the launch.");
  expect(record.text).toContain("Turn 2 [time unknown] speaker unknown: Maybe tomorrow.");
  expect(record.text).toContain("Date: unknown");
  expect(record.authorId).toBe("unknown");
  expect(record.ownerAuthored).toBe(false);
});

it("bounds reads and rejects oversize, invalid UTF8, binary, malformed transcripts and nonregular files", async () => {
  const { input, dir, source } = await selected();
  for (const content of [
    Buffer.alloc(MAX_CALL_IMPORT_BYTES + 1, 65),
    Buffer.from([0xff]),
    Buffer.from([65, 0]),
  ]) {
    await writeFile(input.selectedPath, content);
    const page = await source.readPage();
    expect(page.records).toEqual([]);
    expect(["partial", "unavailable"]).toContain(page.coverage.status);
  }
  await writeFile(input.selectedPath, "not transcript JSON");
  expect(
    (await createAuthorizedCallSource({ ...input, format: "transcript" }).readPage()).coverage
      .status,
  ).toBe("unavailable");
  const directory = join(dir, "selected-directory");
  await mkdir(directory);
  expect(
    (await createAuthorizedCallSource({ ...input, selectedPath: directory }).readPage()).records,
  ).toEqual([]);
  const link = join(dir, "selected-link.txt");
  await symlink(input.selectedPath, link);
  expect(
    (await createAuthorizedCallSource({ ...input, selectedPath: link }).readPage()).coverage.status,
  ).toBe("unauthorized");
});

it("persists idempotent imports, automatic attributed commitments, revision reconciliation and revoked coverage across restart", async () => {
  const { source, input, dir } = await selected();
  const path = join(dir, "synthetic.sqlite");
  let store = new AssistantStore(path);
  stores.push(store);
  let calls = 0;
  const generate: typeof generateAssistant = async (request, schema) => {
    calls++;
    const record = (request as AssistantGenerationRequest).evidence[0]!;
    const revised = record.text.includes("revised");
    return createFakeAssistantGenerator({
      version: 1,
      claims: [
        {
          kind: "commitment",
          subject: "owner:synthetic",
          predicate: "review_launch",
          scope: threadKey(record),
          value: revised ? "revised launch" : "launch",
          quote: revised
            ? "I will review the revised synthetic launch."
            : "I will review the synthetic launch.",
          confidence: 0.95,
          status: "pending",
        },
      ],
    })(request, schema);
  };
  const worker = () => new AssistantMemory(store, { assistantId: "synthetic", generate });
  await importAuthorizedCallSource(source, worker());
  await importAuthorizedCallSource(source, worker());
  expect(calls).toBe(1);
  expect(store.sources()).toHaveLength(1);
  expect(store.memories("synthetic")[0]!.state).toBe("active");
  await new Promise((resolve) => setTimeout(resolve, 5));
  await writeFile(input.selectedPath, "I will review the revised synthetic launch.");
  await importAuthorizedCallSource(source, worker());
  expect(store.sources()).toHaveLength(2);
  expect(store.memories("synthetic", true).find((m) => m.value === "launch")!.state).toBe(
    "superseded",
  );
  expect(
    store.memories("synthetic").find((m) => m.value === "revised launch")!.provenance![0]!.sourceRef
      .revision,
  ).toBe(store.sources()[1]!.revision);
  source.revoke();
  await importAuthorizedCallSource(source, worker());
  store.close();
  stores.pop();
  store = new AssistantStore(path);
  stores.push(store);
  expect(store.coverage()[0]!.status).toBe("unauthorized");
  expect(store.sources()).toHaveLength(2);
  expect(calls).toBe(2);
});

it("keeps ambiguous plain-note commitments uncertain and live import coverage explicitly partial", async () => {
  const { source } = await selected("I will review the synthetic launch.", {
    synthetic: false,
    authorId: undefined,
    occurredAt: undefined,
  });
  const store = new AssistantStore(":memory:");
  stores.push(store);
  const memory = new AssistantMemory(store, {
    assistantId: "synthetic",
    generate: async (request, schema) => {
      const record = (request as AssistantGenerationRequest).evidence[0]!;
      return createFakeAssistantGenerator({
        version: 1,
        claims: [
          {
            kind: "commitment",
            subject: "owner:synthetic",
            predicate: "review_launch",
            value: "launch",
            scope: threadKey(record),
            confidence: 0.99,
            quote: "I will review the synthetic launch.",
          },
        ],
      })(request, schema);
    },
  });
  const page = await importAuthorizedCallSource(source, memory);
  // This is a temporary synthetic sample exercising the nonfixture branch, not a live acceptance claim.
  expect(page.coverage.status).toBe("partial");
  expect(page.coverage.reason).toContain("no provider or directory scanned");
  expect(store.memories("synthetic")[0]!.state).toBe("uncertain");
});

it("honors cancellation, missing/revoked authorization and names unavailable providers", async () => {
  const { source, input } = await selected();
  await expect(source.readPage({ signal: AbortSignal.abort() })).rejects.toThrow();
  await expect(source.readPage({ cursor: "invented" })).rejects.toThrow();
  await expect(source.readPage({ maxBytes: 1 })).rejects.toThrow();
  const inFlight = source.readPage();
  source.revoke();
  expect((await inFlight).records).toEqual([]);
  expect((await source.readPage()).coverage.status).toBe("unauthorized");
  await rm(input.selectedPath);
  expect((await createAuthorizedCallSource(input).readPage()).coverage.status).toBe("unauthorized");
  expect(unavailableCallProvider("synthetic", "Zoom").reason).toContain(
    "Zoom transcript access is unavailable",
  );
});

it("permits local call links only and rejects remote file hosts, credentials and unsafe schemes", async () => {
  const { source } = await selected();
  const record = (await source.readPage()).records[0]!;
  for (const uri of [
    "file://remote/tmp/note.txt",
    "https://user:pass@example.com/",
    "javascript:alert(1)",
    "not-a-url",
  ])
    expect(SourceRecordSchema.safeParse({ ...record, uri }).success).toBe(false);
  expect(SourceRecordSchema.safeParse({ ...record, sourceKind: "gmail" }).success).toBe(false);
  expect(
    SourceRecordSchema.safeParse({
      ...record,
      sourceKind: "gmail",
      uri: record.uri.replace("file:", "FILE:"),
    }).success,
  ).toBe(false);
});

it("automatically persists a transcript commitment with its explicit single-speaker identity, keeping reported speech uncertain", async () => {
  const { source } = await selected(
    JSON.stringify({
      meetingId: "synthetic-meeting",
      occurredAt: "2026-12-02T07:00:00Z",
      participants: [{ id: "speaker-1", name: "Synthetic Speaker" }],
      turns: [{ speakerId: "speaker-1", timestamp: "00:01:00", text: "I will review the launch." }],
    }),
    { format: "transcript" },
  );
  const store = new AssistantStore(":memory:");
  stores.push(store);
  const memory = new AssistantMemory(store, {
    assistantId: "synthetic",
    generate: async (request, schema) => {
      const record = (request as AssistantGenerationRequest).evidence[0]!;
      return createFakeAssistantGenerator({
        version: 1,
        claims: [
          {
            kind: "commitment",
            subject: JSON.stringify(["call", "synthetic-owner", "speaker-1"]),
            predicate: "review_launch",
            value: "launch",
            scope: threadKey(record),
            confidence: 0.99,
            quote: "I will review the launch.",
          },
        ],
      })(request, schema);
    },
  });
  await importAuthorizedCallSource(source, memory);
  const commitment = store.memories("synthetic")[0]!;
  expect(commitment.state).toBe("uncertain");
  expect(commitment.provenance![0]!.actor).toBe(
    JSON.stringify(["call", "synthetic-owner", "speaker-1"]),
  );
  expect(commitment.sourceRefs[0]!.externalId).toBe("synthetic-document");
});
