import { describe, expect, it, vi } from "vitest";
import {
  AutoHandoff,
  autoHandoffFraction,
  compactCommand,
  rotationMode,
  type RotationMode,
  type RotationRecord,
} from "./auto-handoff.ts";
import type { SessionActivityEvent } from "./native-events.ts";
import type { HandoffSource } from "./session-handoff.ts";

const sample = {
  sessionId: "old",
  totalTokens: 1_000_000,
  contextTokens: 160_000,
  contextWindow: 200_000,
};
function fixture(provider = "claude", cwd = "/repo", mode: RotationMode = "handoff") {
  const listeners: ((ev: SessionActivityEvent) => void)[] = [];
  const source: HandoffSource = {
    id: "old",
    title: "Task",
    provider,
    cwd,
    skipPermissions: false,
    status: "running",
  };
  const deps = {
    mode,
    log: vi.fn((_record: RotationRecord) => undefined),
    activity: vi.fn<() => "busy" | "idle" | "waiting_input">(() => "busy"),
    source: vi.fn(async () => source),
    handoff: vi.fn(async (_id: string) => ({ successorId: "new" })),
    report: vi.fn(),
    assistantDir: () => "/home/.juancode/oracle",
    subscribe: (l: (ev: SessionActivityEvent) => void) => {
      listeners.push(l);
      return () => listeners.splice(listeners.indexOf(l), 1);
    },
    queue: vi.fn(async (_id: string, _text: string) => undefined),
  };
  const emit = (state: SessionActivityEvent["state"]) => {
    deps.activity.mockReturnValue(state);
    for (const l of [...listeners]) l({ sessionId: "old", state, notify: false });
  };
  return { deps, emit, listeners, controller: new AutoHandoff(0.8, deps) };
}

describe("automatic context handoff", () => {
  it.each(["claude", "codex"])(
    "hands off %s once despite concurrent usage events",
    async (provider) => {
      const { deps, controller } = fixture(provider);
      await Promise.all([controller.sample(sample), controller.sample(sample)]);
      await controller.sample(sample);
      expect(deps.handoff).toHaveBeenCalledExactlyOnceWith("old");
      await controller.sample({ ...sample, sessionId: "successor" });
      expect(deps.handoff).toHaveBeenCalledWith("successor");
    },
  );

  it.each(["claude", "codex", "opencode"])(
    "compacts a %s Assistant chat in place once its turn idles, never mid-turn",
    async (provider) => {
      const { deps, emit, listeners, controller } = fixture(provider, "/home/.juancode/oracle/");
      const pending = controller.sample(sample);
      await controller.sample(sample);
      await vi.waitFor(() => expect(listeners).toHaveLength(1));
      emit("waiting_input");
      expect(deps.queue).not.toHaveBeenCalled();
      emit("idle");
      await pending;
      expect(deps.queue).toHaveBeenCalledExactlyOnceWith("old", compactCommand(provider, "old"));
      expect(deps.handoff).not.toHaveBeenCalled();

      // Over again without dropping under: no second attempt. Under, then over: one more.
      emit("busy");
      await controller.sample(sample);
      await controller.sample({ ...sample, contextTokens: 30_000 });
      const again = controller.sample(sample);
      await vi.waitFor(() => expect(listeners).toHaveLength(1));
      emit("idle");
      await again;
      expect(deps.queue).toHaveBeenCalledTimes(2);
    },
  );

  it("publishes an Assistant chat's compaction: queued, running, done, then cleared or failed", async () => {
    const { deps, emit, listeners, controller } = fixture("claude", "/home/.juancode/oracle");
    const state = () => controller.compactionStates().old;
    const pending = controller.sample(sample);
    await vi.waitFor(() => expect(listeners).toHaveLength(1));
    expect(state()).toMatchObject({ state: "queued", percent: 80 });
    emit("idle");
    await pending;
    expect(state()?.state).toBe("running");
    emit("busy");
    emit("idle");
    expect(state()).toMatchObject({ state: "done", percent: 80 });
    expect(listeners).toHaveLength(0);

    // The next turn is still over the line: failed, and one more try after it.
    deps.activity.mockReturnValue("busy");
    await controller.sample({ ...sample, contextTokens: 190_000 });
    expect(state()).toMatchObject({ state: "failed", percent: 95 });
    const retry = controller.sample(sample);
    await vi.waitFor(() => expect(listeners).toHaveLength(1));
    emit("idle");
    await retry;
    expect(deps.queue).toHaveBeenCalledTimes(2);

    // Back under the line: the real % takes over again.
    await controller.sample({ ...sample, contextTokens: 30_000 });
    expect(state()).toBeUndefined();
    expect(listeners).toHaveLength(0);
  });

  it("marks the compaction failed when /compact cannot be queued", async () => {
    const { deps, emit, listeners, controller } = fixture("claude", "/home/.juancode/oracle");
    deps.queue.mockRejectedValue(new Error("app down"));
    const pending = controller.sample(sample);
    await vi.waitFor(() => expect(listeners).toHaveLength(1));
    emit("idle");
    await pending;
    expect(controller.compactionStates().old?.state).toBe("failed");
  });

  it("by default compacts a Claude worker in place and logs what it recovered", async () => {
    const { deps, emit, listeners, controller } = fixture("claude", "/repo", rotationMode({}));
    const pending = controller.sample(sample);
    await vi.waitFor(() => expect(listeners).toHaveLength(1));
    emit("idle");
    await pending;
    expect(deps.handoff).not.toHaveBeenCalled();
    const command = deps.queue.mock.calls[0]![1];
    expect(command).toMatch(/^\/compact .*oracle_session_search \(hits from this session, old,/);
    expect(command).not.toContain("\n");
    await controller.sample({ ...sample, contextTokens: 30_000 });
    expect(deps.log.mock.calls.map(([r]) => [r.event, r.before, r.after])).toEqual([
      ["sent", 160_000, undefined],
      ["done", 160_000, 30_000],
    ]);
  });

  it("does not compact again when the CLI compacted itself before the turn ended", async () => {
    const { deps, emit, listeners, controller } = fixture("claude", "/repo", "compact");
    const pending = controller.sample(sample);
    await vi.waitFor(() => expect(listeners).toHaveLength(1));
    await controller.sample({ ...sample, contextTokens: 30_000 });
    await pending;
    emit("idle");
    expect(deps.queue).not.toHaveBeenCalled();
    expect(deps.log).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({ event: "overtaken", after: 30_000 }),
    );
  });

  it("compacts a Codex worker in place too, with the bare command it accepts", async () => {
    const { deps, emit, listeners, controller } = fixture("codex", "/repo", rotationMode({}));
    const pending = controller.sample(sample);
    await vi.waitFor(() => expect(listeners).toHaveLength(1));
    emit("idle");
    await pending;
    expect(deps.queue).toHaveBeenCalledExactlyOnceWith("old", "/compact");
    expect(deps.handoff).not.toHaveBeenCalled();
  });

  it.each(["claude", "codex"])("hands a %s worker off once rolled back", async (provider) => {
    const mode = rotationMode({ JUANCODE_CONTEXT_ROTATION: "handoff" });
    const { deps, controller } = fixture(provider, "/repo", mode);
    await controller.sample(sample);
    expect(deps.handoff).toHaveBeenCalledOnce();
    expect(deps.queue).not.toHaveBeenCalled();
  });

  it("does not rotate idle or waiting sessions, but can rotate when work resumes", async () => {
    const { deps, controller } = fixture();
    deps.activity.mockReturnValue("idle");
    await controller.sample(sample);
    deps.activity.mockReturnValue("waiting_input");
    await controller.sample(sample);
    expect(deps.source).not.toHaveBeenCalled();
    deps.activity.mockReturnValue("busy");
    await controller.sample(sample);
    expect(deps.handoff).toHaveBeenCalledOnce();
  });

  it("uses current context, requires valid window telemetry, and supports disabling", async () => {
    const { deps, controller } = fixture();
    for (const reading of [
      { ...sample, contextTokens: 20 },
      { sessionId: "old", totalTokens: 1_000_000 },
      { ...sample, contextWindow: 0 },
      { ...sample, contextWindow: NaN },
      { ...sample, contextTokens: Infinity },
    ])
      await controller.sample(reading);
    await new AutoHandoff(0, deps).sample(sample);
    expect(deps.source).not.toHaveBeenCalled();
  });

  it("does not start unsupported providers or stopped sessions", async () => {
    const { deps, controller } = fixture("opencode");
    await controller.sample(sample);
    expect(deps.handoff).not.toHaveBeenCalled();
    const stopped = fixture();
    stopped.deps.source.mockResolvedValue({ ...(await stopped.deps.source()), status: "exited" });
    await stopped.controller.sample(sample);
    expect(stopped.deps.handoff).not.toHaveBeenCalled();
  });

  it("reports failure without retrying a potentially queued note", async () => {
    const { deps, controller } = fixture();
    deps.handoff.mockRejectedValue(new Error("no note"));
    await controller.sample(sample);
    await controller.sample({ ...sample, contextTokens: 180_000 });
    expect(deps.handoff).toHaveBeenCalledOnce();
    expect(deps.report).toHaveBeenLastCalledWith(expect.stringContaining("no note"));
  });

  it("reads the configured threshold", () => {
    expect(autoHandoffFraction({})).toBe(0.8);
    expect(autoHandoffFraction({ JUANCODE_AUTO_HANDOFF_PERCENT: "0" })).toBe(0);
    expect(autoHandoffFraction({ JUANCODE_AUTO_HANDOFF_PERCENT: "70" })).toBe(0.7);
    for (const value of ["garbage", "100", "-1", "Infinity"])
      expect(autoHandoffFraction({ JUANCODE_AUTO_HANDOFF_PERCENT: value })).toBe(0.8);
  });
});
