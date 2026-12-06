import { createHash } from "node:crypto";
import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import type { AssistantService } from "./assistant-service.ts";
import { memoryAreaSchema, memoryStatusSchema, type Memory } from "./assistant-types.ts";
import { fail, ok } from "./tool-result.ts";

type Area = z.infer<typeof memoryAreaSchema>;
type Status = z.infer<typeof memoryStatusSchema>;

/** What the agent sees: no evidence refs or provenance. */
function view(m: Memory) {
  return {
    id: m.id,
    area: m.area ?? null,
    subject: m.subject,
    value: m.value,
    status: m.status ?? (m.state === "uncertain" ? "tentative" : "observed"),
    quote: m.quote ?? null,
    observedAt: m.observedAt,
  };
}

function live(service: AssistantService, area?: Area) {
  return service.store
    .memories(service.assistantId)
    .filter((m) => m.status !== "archived" && (!area || m.area === area));
}

/** Upsert on area+subject so a repeat save patches the row; a forgotten key stays forgotten. */
export function memorySave(
  service: AssistantService,
  input: { area: Area; subject: string; value: string; quote?: string; status?: Status },
  now = new Date().toISOString(),
) {
  const subject = input.subject.trim().toLowerCase().replace(/\s+/g, " ");
  const id = `memory-agent-${createHash("sha256")
    .update(JSON.stringify([input.area, subject]))
    .digest("hex")
    .slice(0, 32)}`;
  // A patch without a quote keeps the owner's earlier words.
  const quote = input.quote ?? service.store.getMemory(id)?.quote;
  const status = input.status ?? (quote ? "stated" : "observed");
  const memory: Memory = {
    version: 1,
    id,
    assistantId: service.assistantId,
    kind: input.area === "preferences" ? "preference" : "fact",
    subject,
    predicate: input.area,
    value: input.value,
    scope: "agent",
    confidence: status === "tentative" ? 0.5 : 1,
    sourceRefs: [{ sourceKind: "chat", accountId: "agent", externalId: id, revision: now }],
    observedAt: now,
    state: status === "tentative" ? "uncertain" : "active",
    ownerOverride: false,
    area: input.area,
    status,
    ...(quote ? { quote } : {}),
  };
  // Forgotten stays forgotten unless the owner states it again (quote) — then restore the slot.
  const restored = service.store.memorySuppressed(memory);
  if (restored && !input.quote)
    throw new Error(
      "The owner asked to forget this; save it again only with their new words as quote",
    );
  // Evidence needs a source row; empty text gives passive extraction nothing to re-derive.
  const source = {
    ...memory.sourceRefs[0]!,
    version: 1 as const,
    threadId: "agent-memory",
    authorId: "agent",
    occurredAt: now,
    fetchedAt: now,
    uri: `juancode://assistant/memory/${id}`,
    text: "",
    ownerAuthored: !!quote,
  };
  if (restored) service.store.restoreMemory(memory, now, false, source);
  else {
    service.store.putSource(source);
    service.store.putMemory(memory);
  }
  return view(memory);
}

/** Lowercase words with simple plural stemming, so "flights" and "flight" meet and "art" never meets "party". */
export const stemWords = (text: string) =>
  (text.toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? []).map((w) =>
    w.length <= 3
      ? w
      : w
          .replace(/ies$/, "y")
          .replace(/([sxz]|[cs]h)es$/, "$1")
          .replace(/([^s])s$/, "$1"),
  );

/** Whole-word match over live memories, best first; subject/area hits outweigh value/quote hits. */
export function memoryFind(
  service: AssistantService,
  input: { query: string; area?: Area; limit?: number; minScore?: number },
) {
  const tokens = [...new Set(stemWords(input.query))];
  return live(service, input.area)
    .map((m) => {
      const head = new Set(stemWords(`${m.area ?? ""} ${m.subject}`));
      const body = new Set(stemWords(`${m.value} ${m.quote}`));
      const score = tokens.reduce((n, t) => n + (head.has(t) ? 3 : body.has(t) ? 1 : 0), 0);
      return { m, score };
    })
    .filter((r) => r.score > 0 && r.score >= (input.minScore ?? 1))
    .sort((a, b) => b.score - a.score)
    .slice(0, input.limit ?? 10)
    .map((r) => view(r.m));
}

export function memoryList(service: AssistantService, area?: Area) {
  return live(service, area).map(view);
}

export function memoryForget(service: AssistantService, id: string) {
  return service.memory.forget(id).scope;
}

export function registerMemoryTools(server: McpServer, service: AssistantService): void {
  const run = (fn: () => unknown) => {
    try {
      const out = fn();
      return ok(typeof out === "string" ? out : JSON.stringify(out));
    } catch (e) {
      return fail(e instanceof Error ? e.message : String(e));
    }
  };
  server.registerTool(
    "memory_save",
    {
      title: "Remember something about the owner",
      description:
        "Save or update one memory. Same area+subject updates the existing memory instead of adding a duplicate. When the owner said it, pass their words as quote (status defaults to stated). Use tentative for guesses, archived to retire a memory without forgetting it. A memory the owner asked to forget is refused.",
      inputSchema: {
        area: memoryAreaSchema,
        subject: z.string().min(1).max(200).describe("Short stable topic, e.g. 'flight time'"),
        value: z.string().min(1).max(2000),
        quote: z.string().max(2000).optional().describe("The owner's own words"),
        status: memoryStatusSchema.optional(),
      },
    },
    async (args) => run(() => memorySave(service, args)),
  );
  server.registerTool(
    "memory_find",
    {
      title: "Search memories",
      description: "Find the owner's memories matching words in query, best match first.",
      inputSchema: {
        query: z.string().min(1).max(500),
        area: memoryAreaSchema.optional(),
        limit: z.number().int().min(1).max(50).optional(),
      },
      annotations: { readOnlyHint: true },
    },
    async (args) => run(() => memoryFind(service, args)),
  );
  server.registerTool(
    "memory_list",
    {
      title: "List memories",
      description: "List the owner's live memories, optionally in one area.",
      inputSchema: { area: memoryAreaSchema.optional() },
      annotations: { readOnlyHint: true },
    },
    async ({ area }) => run(() => memoryList(service, area)),
  );
  server.registerTool(
    "memory_forget",
    {
      title: "Forget a memory",
      description:
        "Forget one memory by id when the owner asks. It is erased and cannot be saved again.",
      inputSchema: { id: z.string().min(1).max(128) },
      annotations: { destructiveHint: true },
    },
    async ({ id }) => run(() => memoryForget(service, id)),
  );
}
