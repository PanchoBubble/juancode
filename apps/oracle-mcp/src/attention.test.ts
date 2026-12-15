import { describe, expect, it, vi } from "vitest";
import {
  AttentionMirror,
  actionableAttention,
  parseAttention,
  type AttentionItem,
} from "./attention.ts";
const item: AttentionItem = {
  id: "a",
  sessionId: "session-a",
  kind: "completion",
  createdAt: 1,
  updatedAt: 1,
  acknowledged: false,
  resolved: false,
};
describe("shared attention", () => {
  it("retains closed result identity and output across replacement snapshots", () => {
    const result = {
      session: { id: "closed", title: "Restore tabs", provider: "codex", cwd: "/project" },
      chainId: "chain",
      chainName: "Workspace",
      role: "orchestrator",
      ticket: "p-1.2",
      epic: "p-1",
      chainParent: "parent",
      chainMembers: [{ kind: "session", ref: "closed", addedAt: 1, ticket: "p-1.2" }],
      messages: [{ seq: 1, role: "assistant", text: "Final output" }],
      output: "Final output",
      closedAt: 3,
    };
    const legacy: Record<string, unknown> = { ...result };
    for (const field of ["ticket", "epic", "chainParent", "chainMembers"]) delete legacy[field];
    expect(parseAttention([{ ...item, result: legacy }])?.[0]?.result).toEqual(legacy);
    const saved = { ...item, resolved: true, result };
    expect(parseAttention([{ ...saved, result: { ...result, ticket: 42 } }])).toBeNull();
    expect(parseAttention([{ ...saved, result: { ...result, chainMembers: [null] } }])).toBeNull();
    expect(parseAttention([saved])).toEqual([saved]);
    expect(parseAttention([{ ...saved, acknowledged: true }])?.[0]?.result).toEqual(result);
    expect(parseAttention([{ ...saved, result: { ...result, messages: [null] } }])).toBeNull();
  });
  it("orders oldest first and keeps waiting actionable after acknowledgment", () => {
    expect(
      actionableAttention([
        { ...item, id: "z", createdAt: 3 },
        item,
        { ...item, id: "read", acknowledged: true },
        { ...item, id: "resolved", resolved: true },
        { ...item, id: "waiting", kind: "waiting", acknowledged: true, createdAt: 2 },
      ]).map((i) => i.id),
    ).toEqual(["a", "waiting", "z"]);
  });
  it("retains program provenance while older records keep their shape", () => {
    expect(parseAttention([item])).toEqual([item]);
    expect(parseAttention([{ ...item, source: "program" }])).toEqual([
      { ...item, source: "program" },
    ]);
    expect(parseAttention([{ ...item, source: "guessed-approval" }])).toEqual([item]);
  });
  it("validates full snapshots while tolerating future kinds", () => {
    expect(parseAttention([{ ...item, kind: "future" }])?.[0]?.kind).toBe("future");
    expect(parseAttention([item, { ...item, acknowledged: "false" }])).toBeNull();
    expect(parseAttention({})).toBeNull();
  });
  it("feature detects old daemons, replaces duplicates and resubscribes after reconnect", async () => {
    const send = vi.fn();
    const mirror = new AttentionMirror(send);
    mirror.handle({ type: "serverInfo", capabilities: [] });
    expect(send).not.toHaveBeenCalled();
    expect(await mirror.acknowledge("a")).toEqual({ ok: false, error: "attention-unavailable" });
    mirror.handle({ type: "serverInfo", capabilities: ["attention"] });
    expect(send).toHaveBeenLastCalledWith({ type: "subscribeAttention" });
    mirror.handle({ type: "attention", items: [item] });
    mirror.handle({ type: "attention", items: [item] });
    expect(mirror.items).toEqual([item]);
    const pending = mirror.acknowledge("a");
    const frame = send.mock.calls.at(-1)![0];
    expect(mirror.items?.[0]?.acknowledged).toBe(false);
    mirror.handle({ type: "attentionResult", requestId: frame.requestId, ok: true });
    expect(await pending).toEqual({ ok: true });
    mirror.reset();
    expect(mirror.items).toBeNull();
    mirror.handle({ type: "serverInfo", capabilities: ["attention"] });
    mirror.handle({ type: "attention", items: [{ ...item, acknowledged: true }] });
    expect(actionableAttention(mirror.items!)).toEqual([]);
    const lost = mirror.acknowledge("a");
    mirror.reset();
    expect(await lost).toEqual({ ok: false, error: "attention-connection-lost" });
  });
  it("times out unconfirmed writes and surfaces storage errors", async () => {
    vi.useFakeTimers();
    try {
      const send = vi.fn();
      const mirror = new AttentionMirror(send);
      mirror.handle({ type: "serverInfo", capabilities: ["attention"] });
      mirror.handle({ type: "attention", items: [item] });
      const timed = mirror.acknowledge("a");
      await vi.advanceTimersByTimeAsync(10_000);
      expect(await timed).toEqual({ ok: false, error: "attention-timeout" });
      const failed = mirror.acknowledge("a");
      mirror.handle({
        type: "attentionResult",
        requestId: send.mock.calls.at(-1)![0].requestId,
        ok: false,
        error: "disk failed",
      });
      expect(await failed).toEqual({ ok: false, error: "disk failed" });
      expect(mirror.items).toEqual([item]);
    } finally {
      vi.useRealTimers();
    }
  });
});
