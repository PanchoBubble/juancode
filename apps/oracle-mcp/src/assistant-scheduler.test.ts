import { afterEach, describe, expect, it, vi } from "vitest";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { AssistantStore } from "./assistant-store.ts";
import {
  AssistantScheduler,
  assistantDailyDue,
  type GenerateScheduledBrief,
  type ScheduledBriefRequest,
} from "./assistant-scheduler.ts";
import type { AssistantSchedule, Brief } from "./assistant-types.ts";

const dirs: string[] = [];
const stores: AssistantStore[] = [];
afterEach(() => {
  for (const store of stores.splice(0)) store.close();
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});
function fixture(start = "2026-12-02T09:00:00Z") {
  const dir = mkdtempSync(join(tmpdir(), "assistant-scheduler-"));
  dirs.push(dir);
  const file = join(dir, "assistant.sqlite");
  const open = () => {
    const store = new AssistantStore(file);
    stores.push(store);
    return store;
  };
  const store = open();
  store.ensureAssistant("owner");
  let time = new Date(start);
  const requests: ScheduledBriefRequest[] = [];
  const brief = (r: ScheduledBriefRequest): Brief => ({
    version: 1,
    id: r.occurrenceId,
    assistantId: r.assistantId,
    localDate: r.localDate,
    timezone: r.timezone,
    generatedAt: time.toISOString(),
    coverage: [],
    itemIds: [],
  });
  const generate: GenerateScheduledBrief = async (r) => {
    requests.push(r);
    return { brief: brief(r) };
  };
  const runner = (s = store, callback = generate) =>
    new AssistantScheduler(s, "owner", callback, () => time);
  const scheduler = runner();
  const schedule: AssistantSchedule = {
    version: 1,
    id: "morning",
    assistantId: "owner",
    kind: "brief",
    timezone: "Europe/London",
    expression: "0 8 * * *",
    enabled: true,
  };
  const reminder = (dueAt = "2026-12-02T08:00:00.000Z") => {
    store.putItem({
      version: 1,
      id: "reminder-item",
      assistantId: "owner",
      kind: "reminder",
      state: "proposed",
      sourceRefs: [],
      whyNow: "Synthetic",
      dueAt,
    });
    scheduler.configure({
      ...schedule,
      id: "reminder",
      kind: "reminder",
      dueAt,
      itemId: "reminder-item",
    });
  };
  return {
    file,
    store,
    open,
    scheduler,
    runner,
    schedule,
    reminder,
    brief,
    requests,
    set: (at: string) => {
      time = new Date(at);
    },
  };
}

describe("assistant durable scheduler (synthetic only)", () => {
  it("does nothing without explicit configuration, supports disabled default and validates boundaries", async () => {
    const f = fixture();
    await f.scheduler.tick();
    expect(f.requests).toHaveLength(0);
    f.scheduler.configure({
      version: 1,
      id: "morning",
      assistantId: "owner",
      kind: "brief",
      timezone: "Europe/London",
    });
    await f.scheduler.tick();
    expect(f.scheduler.inspect()[0]).toMatchObject({ nextRun: null, occurrences: [] });
    expect(() => f.scheduler.configure({ ...f.schedule, timezone: "invalid" })).toThrow();
    expect(() => f.scheduler.configure({ ...f.schedule, expression: "*/5 * * * *" })).toThrow();
    expect(() => f.scheduler.configure({ ...f.schedule, assistantId: "other" })).toThrow();
    expect(() => f.scheduler.configure({ ...f.schedule, kind: "reminder" })).toThrow();
  });
  it("persists exactly one brief/outbox per local day through duplicate ticks and restart", async () => {
    const f = fixture();
    f.scheduler.configure(f.schedule);
    await f.scheduler.tick();
    await f.scheduler.tick();
    await f.runner(f.open()).tick();
    expect(f.requests).toHaveLength(1);
    expect(f.requests[0]).toMatchObject({ localDate: "2026-12-02", late: true });
    expect(f.scheduler.deliverableOutbox()).toHaveLength(1);
    const o = f.scheduler.inspect()[0]!.occurrences[0]!;
    expect(o).toMatchObject({
      state: "completed",
      attempts: 1,
      dueAt: "2026-12-02T08:00:00.000Z",
      job: { done: true },
    });
    expect(f.store.getBrief(o.id)?.id).toBe(o.id);
    expect(f.scheduler.inspect()[0]!.nextRun).toBe("2026-12-03T08:00:00.000Z");
  });
  it("coalesces multi-day sleep to latest due local date, never replays intervening days", async () => {
    const f = fixture();
    f.scheduler.configure(f.schedule);
    await f.scheduler.tick();
    f.set("2026-12-10T07:00:00Z");
    await f.scheduler.tick();
    expect(f.requests.map((r) => r.localDate)).toEqual(["2026-12-02", "2026-12-09"]);
    f.set("2026-12-10T08:00:00Z");
    await f.scheduler.tick();
    expect(f.requests[2]).toMatchObject({ localDate: "2026-12-10", late: false });
  });
  it("uses first fold instant, advances gap to first valid minute, handles non-hour DST and skipped days", () => {
    expect(assistantDailyDue("2026-03-08", "America/New_York", "30 2 * * *")).toBe(
      "2026-03-08T07:00:00.000Z",
    );
    expect(assistantDailyDue("2026-11-01", "America/New_York", "30 1 * * *")).toBe(
      "2026-11-01T05:30:00.000Z",
    );
    expect(assistantDailyDue("2026-10-04", "Australia/Lord_Howe", "15 2 * * *")).toBe(
      "2026-10-03T15:30:00.000Z",
    );
    expect(assistantDailyDue("2011-12-30", "Pacific/Apia")).toBeUndefined();
    expect(() => assistantDailyDue("2026-02-30", "UTC")).toThrow();
  });
  it("fold ticks and timezone edits cannot create a second brief for the same local date", async () => {
    const f = fixture("2026-11-01T05:30:00Z");
    f.scheduler.configure({
      ...f.schedule,
      timezone: "America/New_York",
      expression: "30 1 * * *",
    });
    await f.scheduler.tick();
    f.set("2026-11-01T06:30:00Z");
    await f.scheduler.tick();
    f.scheduler.configure({ ...f.schedule, timezone: "UTC", expression: "30 1 * * *" });
    await f.scheduler.tick();
    expect(f.requests).toHaveLength(1);
    f.set("2026-11-02T02:00:00Z");
    await f.scheduler.tick();
    expect(f.requests[1]).toMatchObject({ timezone: "UTC", localDate: "2026-11-02" });
  });
  it("defers during overnight quiet hours then catches up once", async () => {
    const f = fixture();
    f.scheduler.configure({ ...f.schedule, quietHours: { start: "22:00", end: "10:00" } });
    await f.scheduler.tick();
    await f.runner(f.open()).tick();
    expect(f.requests).toHaveLength(0);
    expect(f.scheduler.inspect()[0]!.nextRun).toBe("2026-12-02T10:00:00.000Z");
    expect(f.scheduler.inspect()[0]!.occurrences[0]!.state).toBe("deferred");
    f.set("2026-12-02T10:00:00Z");
    await f.scheduler.tick();
    expect(f.requests).toHaveLength(1);
    expect(f.requests[0]!.late).toBe(true);
    expect(f.scheduler.deliverableOutbox()).toHaveLength(1);
    f.set("2026-12-02T22:00:00Z");
    expect(f.scheduler.deliverableOutbox()).toHaveLength(0);
  });
  it("overdue reminders are model-free and deduplicate through restart", async () => {
    const f = fixture();
    f.reminder("2026-11-01T08:00:00.000Z");
    await f.scheduler.tick();
    await f.runner(f.open()).tick();
    expect(f.requests).toHaveLength(0);
    expect(f.scheduler.deliverableOutbox()).toHaveLength(1);
    expect(f.scheduler.inspect()[0]!.occurrences[0]).toMatchObject({
      state: "completed",
      late: true,
    });
  });
  it.each(["cancel", "done"] as const)(
    "%s fences stale queued reminders even after outbox lease",
    async (action) => {
      const f = fixture();
      f.reminder();
      await f.scheduler.tick();
      const job = f.store.leaseJob("outbox", "2026-12-02T09:00:00.000Z", 10000)!;
      f.scheduler.reminderAction("reminder", action);
      expect(f.scheduler.deliverableOutbox()).toEqual([]);
      expect(() =>
        f.store.completeJob(job.id, job.token, "2026-12-02T09:00:01.000Z", () => {}),
      ).toThrow();
      await f.scheduler.tick();
      expect(f.scheduler.deliverableOutbox()).toEqual([]);
      expect(f.store.getItem("reminder-item")?.state).toBe(
        action === "done" ? "completed" : "dismissed",
      );
    },
  );
  it("snoozes durably to a new due instant and fences stale queued work", async () => {
    const f = fixture();
    f.reminder();
    await f.scheduler.tick();
    f.scheduler.reminderAction("reminder", "snooze", "2026-12-03T12:00:00.000Z");
    await f.runner(f.open()).tick();
    expect(f.scheduler.deliverableOutbox()).toEqual([]);
    expect(f.scheduler.inspect()[0]!.nextRun).toBe("2026-12-03T12:00:00.000Z");
    f.set("2026-12-03T12:01:00Z");
    await f.runner(f.open()).tick();
    expect(f.scheduler.deliverableOutbox()).toHaveLength(1);
    expect(f.scheduler.inspect()[0]!.occurrences.map((o) => o.state)).toEqual([
      "cancelled",
      "completed",
    ]);
    expect(f.requests).toHaveLength(0);
  });
  it("direct item completion suppresses queued delivery", async () => {
    const f = fixture();
    f.reminder();
    await f.scheduler.tick();
    f.store.putItem({ ...f.store.getItem("reminder-item")!, state: "completed" });
    expect(f.scheduler.deliverableOutbox()).toEqual([]);
    await f.scheduler.tick();
    expect(f.store.leaseJob("outbox", "2026-12-02T09:00:00.000Z", 10000)).toBeUndefined();
  });
  it("bounds failures to three attempts with persisted backoff and no outbox", async () => {
    const f = fixture();
    f.scheduler.configure(f.schedule);
    let calls = 0;
    const runner = f.runner(f.open(), async () => {
      calls++;
      throw new Error("private content");
    });
    await runner.tick();
    await runner.tick();
    expect(calls).toBe(1);
    expect(runner.inspect()[0]!.occurrences[0]!.job?.retryAt).toBe("2026-12-02T09:02:00.000Z");
    f.set("2026-12-02T09:02:00Z");
    await runner.tick();
    f.set("2026-12-02T09:06:00Z");
    await runner.tick();
    f.set("2026-12-02T10:00:00Z");
    await runner.tick();
    expect(calls).toBe(3);
    expect(runner.inspect()[0]!.occurrences[0]).toMatchObject({
      attempts: 3,
      state: "failed",
      error: "Generation failed",
    });
    expect(runner.deliverableOutbox()).toEqual([]);
  });
  it("overlapping runners serialize generation and stale completion cannot commit", async () => {
    const f = fixture();
    f.scheduler.configure(f.schedule);
    let finish!: (value: Awaited<ReturnType<GenerateScheduledBrief>>) => void;
    let request!: ScheduledBriefRequest;
    const runner = f.runner(f.open(), (r) => {
      request = r;
      return new Promise((resolve) => {
        finish = resolve;
      });
    });
    f.scheduler.configure({ ...f.schedule, id: "second-morning" });
    const first = runner.tick();
    await f.runner(f.open()).tick();
    expect(f.requests).toHaveLength(0);
    f.set("2026-12-02T09:03:00Z");
    await f.runner(f.open()).tick();
    expect(f.requests).toHaveLength(1);
    finish({ brief: f.brief(request) });
    await first;
    expect(f.scheduler.deliverableOutbox()).toHaveLength(1);
    expect(f.store.getBrief(request.occurrenceId)?.generatedAt).toBe("2026-12-02T09:03:00.000Z");
  });
  it("crash after callback persistence reconciles by occurrence ID without another callback", async () => {
    const f = fixture();
    f.scheduler.configure(f.schedule);
    const runner = f.runner(f.open(), async (r) => {
      f.store.putBrief(f.brief(r));
      f.set("2026-12-02T09:03:00Z");
      throw new Error("process lost before completion");
    });
    await runner.tick();
    expect(f.scheduler.deliverableOutbox()).toEqual([]);
    await f.runner(f.open()).tick();
    expect(f.requests).toHaveLength(0);
    expect(f.scheduler.deliverableOutbox()).toHaveLength(1);
  });
  it("restart before claim preserves occurrence identity and recovers expired leases with bounded crash attempts", async () => {
    const f = fixture();
    f.scheduler.configure(f.schedule);
    // Quiet tick materializes a durable occurrence without claiming it.
    f.scheduler.configure({ ...f.schedule, quietHours: { start: "08:00", end: "10:00" } });
    await f.scheduler.tick();
    const id = f.scheduler.inspect()[0]!.occurrences[0]!.id;
    f.set("2026-12-02T10:00:00Z");
    await f.runner(f.open()).tick();
    expect(f.requests[0]!.occurrenceId).toBe(id);
    const g = fixture();
    g.scheduler.configure(g.schedule);
    const stuck = g.runner(g.open(), async () => {
      const current = stuck.inspect()[0]!.occurrences[0]!;
      g.set(new Date(Date.parse(current.job!.leaseUntil!) + 1000).toISOString());
      throw new Error("crash");
    });
    await stuck.tick();
    await stuck.tick();
    await stuck.tick();
    await stuck.tick();
    expect(stuck.inspect()[0]!.occurrences[0]).toMatchObject({ state: "failed", attempts: 3 });
  });
  it("marks old pending daily occurrences missed on wake rather than generating them", async () => {
    const f = fixture();
    f.scheduler.configure(f.schedule);
    const fail = f.runner(f.open(), async () => {
      throw new Error("offline");
    });
    await fail.tick();
    f.set("2026-12-09T09:00:00Z");
    await f.scheduler.tick();
    expect(f.requests.map((r) => r.localDate)).toEqual(["2026-12-09"]);
    expect(f.scheduler.inspect()[0]!.occurrences.map((o) => o.state)).toEqual([
      "missed",
      "completed",
    ]);
  });
  it("disable while generating fences in-flight completion and queued notification", async () => {
    const f = fixture();
    f.scheduler.configure(f.schedule);
    const runner = f.runner(f.open(), async (r) => {
      f.scheduler.configure({ ...f.schedule, enabled: false });
      return { brief: f.brief(r) };
    });
    await runner.tick();
    expect(f.scheduler.deliverableOutbox()).toEqual([]);
    expect(f.scheduler.inspect()[0]!.occurrences[0]!.state).toBe("cancelled");
  });
  it("invalid callback writes and outbox failures roll back brief/items and can retry", async () => {
    const f = fixture();
    f.scheduler.configure(f.schedule);
    const db = new DatabaseSync(f.file);
    db.exec(
      "CREATE TRIGGER synthetic_failure BEFORE INSERT ON outbox BEGIN SELECT RAISE(ABORT,'synthetic'); END",
    );
    await f.scheduler.tick();
    const o = f.scheduler.inspect()[0]!.occurrences[0]!;
    expect(f.store.getBrief(o.id)).toBeUndefined();
    expect(o.state).toBe("pending");
    db.exec("DROP TRIGGER synthetic_failure");
    db.close();
    f.set("2026-12-02T09:02:00Z");
    await f.scheduler.tick();
    expect(f.scheduler.deliverableOutbox()).toHaveLength(1);
    const g = fixture();
    g.scheduler.configure(g.schedule);
    await g.runner(g.open(), async (r) => ({ brief: { ...g.brief(r), id: "wrong" } })).tick();
    expect(g.store.getBrief("wrong")).toBeUndefined();
    expect(g.scheduler.deliverableOutbox()).toEqual([]);
  });
  it("aborts stalled generation before lease expiry and releases it for bounded retry", async () => {
    vi.useFakeTimers();
    try {
      const f = fixture();
      f.scheduler.configure(f.schedule);
      let signal!: AbortSignal;
      const runner = f.runner(f.open(), async (r) => {
        signal = r.signal;
        return new Promise(() => {});
      });
      const pending = runner.tick();
      await vi.advanceTimersByTimeAsync(100_000);
      await pending;
      expect(signal.aborted).toBe(true);
      expect(runner.inspect()[0]!.occurrences[0]).toMatchObject({ state: "pending", attempts: 1 });
      expect(runner.deliverableOutbox()).toEqual([]);
    } finally {
      vi.useRealTimers();
    }
  });
  it("does not publish a queue of old daily briefs after multi-day downtime", async () => {
    const f = fixture();
    f.scheduler.configure(f.schedule);
    await f.scheduler.tick();
    f.set("2026-12-08T09:00:00Z");
    expect(f.scheduler.deliverableOutbox()).toEqual([]);
    await f.scheduler.tick();
    expect(f.scheduler.deliverableOutbox()).toHaveLength(1);
    // The old brief completed; its open outbox job must not relabel it missed.
    expect(f.scheduler.inspect()[0]!.occurrences.map((o) => o.state)).toEqual([
      "completed",
      "completed",
    ]);
  });
  it("does not deliver a future reminder early or a directly rescheduled item's stale outbox", async () => {
    const f = fixture();
    f.reminder("2026-12-03T08:00:00.000Z");
    await f.scheduler.tick();
    expect(f.scheduler.inspect()[0]!.occurrences).toEqual([]);
    f.set("2026-12-03T08:00:00Z");
    await f.scheduler.tick();
    expect(f.scheduler.deliverableOutbox()).toHaveLength(1);
    f.store.putItem({
      ...f.store.getItem("reminder-item")!,
      state: "snoozed",
      dueAt: "2026-12-04T08:00:00.000Z",
    });
    expect(f.scheduler.deliverableOutbox()).toEqual([]);
  });
  it("quiet-hours next run remains in the future in the second DST fold", async () => {
    const f = fixture("2026-11-01T06:15:00Z");
    f.scheduler.configure({
      ...f.schedule,
      timezone: "America/New_York",
      expression: "0 0 * * *",
      quietHours: { start: "00:00", end: "01:30" },
    });
    await f.scheduler.tick();
    expect(f.scheduler.inspect()[0]!.nextRun).toBe("2026-11-01T06:30:00.000Z");
    f.set("2026-11-01T06:30:00Z");
    await f.scheduler.tick();
    expect(f.requests).toHaveLength(1);
  });
  it("normalizes UTC precision for reminder identity and rejects invalid snoozes atomically", async () => {
    const f = fixture();
    f.reminder("2026-12-02T08:00:00Z");
    await f.scheduler.tick();
    expect(f.scheduler.deliverableOutbox()).toHaveLength(1);
    expect(f.scheduler.inspect()[0]!.occurrences[0]!.key).toBe("2026-12-02T08:00:00.000Z");
    for (const dueAt of [undefined, "bad", "2026-12-01T12:00:00Z"])
      expect(() => f.scheduler.reminderAction("reminder", "snooze", dueAt)).toThrow();
    expect(f.scheduler.deliverableOutbox()).toHaveLength(1);
  });
});

describe("check schedules", () => {
  it("a due check starts one run, survives restart, skips overlap, stops when deleted", async () => {
    const dir = mkdtempSync(join(tmpdir(), "assistant-check-"));
    dirs.push(dir);
    const file = join(dir, "assistant.sqlite");
    const open = () => {
      const s = new AssistantStore(file);
      stores.push(s);
      return s;
    };
    let store = open();
    store.ensureAssistant("owner");
    let time = new Date("2026-12-02T09:05:00Z"); // a Wednesday
    const started: string[] = [];
    let running = false;
    const checks = {
      start: async (r: { occurrenceId: string }) => {
        started.push(r.occurrenceId);
        return { dispatchId: `d-${started.length}` };
      },
      running: async () => running,
    };
    const make = (s: AssistantStore) =>
      new AssistantScheduler(s, "owner", vi.fn(), () => time, checks);
    const check: AssistantSchedule = {
      version: 1,
      id: "check:pr",
      assistantId: "owner",
      kind: "check",
      timezone: "UTC",
      expression: "0 9 * * 1-5",
      enabled: true,
      title: "PR review",
      prompt: "Look at my open PRs",
    };
    expect(() => make(store).configure({ ...check, expression: "*/5 * * * *" })).toThrow(
      /15 minutes/,
    );
    make(store).configure(check);
    await make(store).tick();
    await make(store).tick();
    expect(started).toHaveLength(1);
    expect(store.schedulerDeliveries("owner")).toHaveLength(0); // a check leaves no card itself

    stores.splice(stores.indexOf(store), 1);
    store.close();
    store = open(); // sidecar restart
    await make(store).tick();
    expect(started).toHaveLength(1);
    expect(make(store).inspect()[0]!.nextRun).toBe("2026-12-03T09:00:00.000Z");

    running = true; // yesterday's run is still going
    time = new Date("2026-12-03T09:01:00Z");
    await make(store).tick();
    expect(started).toHaveLength(1);

    store.deleteSchedule("owner", check.id);
    running = false;
    time = new Date("2026-12-04T09:01:00Z");
    await make(store).tick();
    expect(started).toHaveLength(1);
    expect(make(store).inspect()).toHaveLength(0);
  });
});

describe("check nextRun lookahead", () => {
  it("a yearly cron has a next run", () => {
    const dir = mkdtempSync(join(tmpdir(), "assistant-check-"));
    dirs.push(dir);
    const store = new AssistantStore(join(dir, "assistant.sqlite"));
    stores.push(store);
    store.ensureAssistant("owner");
    const s = new AssistantScheduler(
      store,
      "owner",
      vi.fn(),
      () => new Date("2026-12-06T09:05:00Z"),
      { start: async () => ({ skipped: "n/a" }), running: async () => false },
    );
    s.configure({
      version: 1,
      id: "check:tax",
      assistantId: "owner",
      kind: "check",
      timezone: "UTC",
      expression: "0 9 15 3 *",
      enabled: true,
      title: "Tax deadline",
      prompt: "x",
    });
    expect(s.inspect()[0]!.nextRun).toBe("2027-03-15T09:00:00.000Z");
  });
});

describe("check detectors", () => {
  it("an unchanged url starts no run; a change starts one run with the diff", async () => {
    const dir = mkdtempSync(join(tmpdir(), "assistant-detect-"));
    dirs.push(dir);
    const store = new AssistantStore(join(dir, "assistant.sqlite"));
    stores.push(store);
    store.ensureAssistant("owner");
    let page =
      "<html><head><script>var t=1</script></head><body><p>price:  10</p><p>stock: yes</p></body></html>";
    const fetch = vi.fn(async () => new Response(page));
    vi.stubGlobal("fetch", fetch);
    try {
      let time = new Date("2026-12-01T09:01:00Z");
      const runs: { change?: string }[] = [];
      const checks = {
        start: async (r: { change?: string }) => {
          runs.push(r);
          return { dispatchId: `d-${runs.length}` };
        },
        running: async () => false,
      };
      const scheduler = new AssistantScheduler(store, "owner", vi.fn(), () => time, checks);
      const page_check: AssistantSchedule = {
        version: 1 as const,
        id: "check:page",
        assistantId: "owner",
        kind: "check",
        timezone: "UTC",
        expression: "0 9 * * *",
        enabled: true,
        title: "Price watch",
        prompt: "Tell me if the price dropped",
        detector: { type: "url" as const, url: "https://example.test/item" },
      };
      scheduler.configure(page_check);
      await scheduler.captureBaseline(page_check); // baseline at create: the first due time already diffs
      for (let day = 1; day <= 3; day++) {
        time = new Date(`2026-12-0${day}T09:01:00Z`);
        await scheduler.tick();
      }
      expect(fetch).toHaveBeenCalledTimes(4);
      expect(runs).toHaveLength(0);
      expect(store.schedulerOccurrences("check:page").map((o) => o.detector)).toEqual([
        "unchanged",
        "unchanged",
        "unchanged",
      ]);

      page = "<html><body><p>price: 8</p><p>stock: yes</p></body></html>";
      time = new Date("2026-12-04T09:01:00Z");
      await scheduler.tick();
      expect(runs).toHaveLength(1);
      expect(runs[0]!.change).toBe("- price: 10\n+ price: 8");

      time = new Date("2026-12-05T09:01:00Z"); // the new page is the new baseline
      await scheduler.tick();
      expect(runs).toHaveLength(1);
    } finally {
      vi.unstubAllGlobals();
    }
  });
});
