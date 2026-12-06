import { createHash } from "node:crypto";
import type { AssistantStore } from "./assistant-store.ts";
import { parseCron } from "./cron.ts";
import {
  scheduleSchema,
  type AssistantSchedule,
  type Occurrence,
  type Brief,
  type AssistantItem,
} from "./assistant-types.ts";

const MINUTE = 60_000;
const MAX_ATTEMPTS = 3;
const LEASE_MS = 120_000;
const identity = (schedule: string, key: string) =>
  createHash("sha256")
    .update(JSON.stringify([schedule, key]))
    .digest("hex");
const terminal = (o: Occurrence) =>
  ["completed", "cancelled", "missed", "failed"].includes(o.state ?? "pending");
function local(at: number, zone: string) {
  const parts = new Intl.DateTimeFormat("en-CA", {
    timeZone: zone,
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
    hourCycle: "h23",
  }).formatToParts(at);
  const part = (name: string) => parts.find((p) => p.type === name)!.value;
  return {
    date: `${part("year")}-${part("month")}-${part("day")}`,
    time: `${part("hour")}:${part("minute")}`,
  };
}
function day(date: string, delta: number) {
  return new Date(Date.parse(date + "T12:00:00Z") + delta * 86_400_000).toISOString().slice(0, 10);
}
function dailyTime(expression: string): string {
  const fields = parseCron(expression);
  if (
    fields.minute.size !== 1 ||
    fields.hour.size !== 1 ||
    expression.trim().split(/\s+/).slice(2).join(" ") !== "* * *"
  )
    throw new Error("Assistant briefs require a daily hour/minute cron expression");
  return `${String([...fields.hour][0]).padStart(2, "0")}:${String([...fields.minute][0]).padStart(2, "0")}`;
}
/** First fold instant; a missing wall minute advances to the first valid minute that day. */
export function assistantDailyDue(
  date: string,
  timezone: string,
  expression = "0 8 * * *",
): string | undefined {
  const target = dailyTime(expression);
  const formatter = new Intl.DateTimeFormat("en-CA", {
    timeZone: timezone,
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
    hourCycle: "h23",
  });
  const base = Date.parse(date + "T00:00:00Z");
  if (!Number.isFinite(base) || new Date(base).toISOString().slice(0, 10) !== date)
    throw new Error("Invalid local date");
  for (let at = base - 18 * 60 * MINUTE; at <= base + 42 * 60 * MINUTE; at += MINUTE) {
    const parts = formatter.formatToParts(at);
    const p = (name: string) => parts.find((v) => v.type === name)!.value;
    if (
      `${p("year")}-${p("month")}-${p("day")}` === date &&
      `${p("hour")}:${p("minute")}` >= target
    )
      return new Date(at).toISOString();
  }
  return undefined;
}

/** Local wall-clock window [start, end); a window that wraps midnight is supported. */
export function inQuietHours(
  hours: AssistantSchedule["quietHours"],
  timezone: string,
  at: number,
): boolean {
  if (!hours || hours.start === hours.end) return false;
  const time = local(at, timezone).time;
  return hours.start < hours.end
    ? time >= hours.start && time < hours.end
    : time >= hours.start || time < hours.end;
}

export interface ScheduledBriefRequest {
  /** Stable Brief.id and idempotency key. Reconcile an existing result using this ID on retry. */
  occurrenceId: string;
  assistantId: string;
  localDate: string;
  timezone: string;
  dueAt: string;
  late: boolean;
  /** Generation must forward cancellation to its bounded, tool-free runner. */
  signal: AbortSignal;
}
/** Pure generation or idempotent persistence only; never dispatch/send. Returned writes commit with the outbox. */
export type GenerateScheduledBrief = (
  request: ScheduledBriefRequest,
) => Promise<{ brief: Brief; items?: AssistantItem[] }>;

/** Explicitly configured only. Caller invokes tick on launch/wake/timer; this module starts no timer or host. */
export class AssistantScheduler {
  constructor(
    private store: AssistantStore,
    private assistantId: string,
    private generate: GenerateScheduledBrief,
    private clock: () => Date = () => new Date(),
  ) {}

  configure(
    input: Omit<AssistantSchedule, "expression" | "enabled"> &
      Partial<Pick<AssistantSchedule, "expression" | "enabled">>,
  ): void {
    const schedule = scheduleSchema.parse({ expression: "0 8 * * *", enabled: false, ...input });
    if (schedule.assistantId !== this.assistantId) throw new Error("Wrong assistant");
    if (schedule.dueAt) schedule.dueAt = new Date(schedule.dueAt).toISOString();
    if (schedule.kind === "brief") dailyTime(schedule.expression);
    else if (
      !schedule.dueAt ||
      !schedule.itemId ||
      this.store.getItem(schedule.itemId)?.assistantId !== this.assistantId ||
      this.store.getItem(schedule.itemId)?.kind !== "reminder"
    )
      throw new Error("Reminder requires dueAt and an owned reminder item");
    this.store.transaction(() => {
      const old = this.store.schedules(this.assistantId).find((s) => s.id === schedule.id);
      if (old && JSON.stringify(old) !== JSON.stringify(schedule))
        for (const o of this.store.schedulerOccurrences(schedule.id))
          if (!terminal(o) || !schedule.enabled) this.store.schedulerStop(o, "cancelled");
      this.store.putSchedule(schedule);
    });
  }

  /** Snooze identity includes the new UTC due instant, so stale queued work stays fenced. */
  reminderAction(scheduleId: string, action: "snooze" | "cancel" | "done", dueAt?: string): void {
    if (!["snooze", "cancel", "done"].includes(action)) throw new Error("Invalid reminder action");
    this.store.transaction(() => {
      const schedule = this.store.schedules(this.assistantId).find((s) => s.id === scheduleId);
      if (!schedule || schedule.kind !== "reminder") throw new Error("Unknown reminder schedule");
      if (
        action === "snooze" &&
        (!dueAt ||
          !Number.isFinite(Date.parse(dueAt)) ||
          Date.parse(dueAt) <= this.clock().getTime() ||
          Date.parse(dueAt) === Date.parse(schedule.dueAt!))
      )
        throw new Error("Snooze requires a new future dueAt");
      const item = this.store.getItem(schedule.itemId!)!;
      for (const o of this.store.schedulerOccurrences(schedule.id))
        this.store.schedulerStop(o, "cancelled");
      this.configure({ ...schedule, enabled: action === "snooze", ...(dueAt ? { dueAt } : {}) });
      this.store.putItem({
        ...item,
        state: action === "snooze" ? "snoozed" : action === "done" ? "completed" : "dismissed",
        dueAt: dueAt ?? item.dueAt,
      });
    });
  }

  private quiet(schedule: AssistantSchedule, at: number) {
    return inQuietHours(schedule.quietHours, schedule.timezone, at);
  }
  private eligible(schedule: AssistantSchedule, occurrence?: Occurrence) {
    if (!schedule.enabled) return false;
    if (schedule.kind === "reminder") {
      const item = this.store.getItem(schedule.itemId!);
      return (
        !!item &&
        item.dueAt !== null &&
        Date.parse(item.dueAt) === Date.parse(schedule.dueAt!) &&
        !["completed", "dismissed", "failed"].includes(item.state) &&
        (!occurrence || schedule.dueAt === occurrence.dueAt)
      );
    }
    return !occurrence || occurrence.timezone === schedule.timezone;
  }
  private latest(schedule: AssistantSchedule, now: number) {
    const today = local(now, schedule.timezone).date;
    for (let offset = 0; offset >= -2; offset--) {
      const key = day(today, offset);
      const dueAt = assistantDailyDue(key, schedule.timezone, schedule.expression);
      if (dueAt && Date.parse(dueAt) <= now) return { key, dueAt };
    }
  }
  private reconcile(now: number) {
    this.store.transaction(() => {
      const queued = new Set(
        this.store.schedulerDeliveries(this.assistantId).map((e) => e.occurrenceId),
      );
      for (const schedule of this.store.schedules(this.assistantId)) {
        const latest =
          schedule.kind === "brief"
            ? this.latest(schedule, now)
            : schedule.dueAt
              ? { key: schedule.dueAt, dueAt: schedule.dueAt }
              : undefined;
        for (const o of this.store.schedulerOccurrences(schedule.id)) {
          if (!this.eligible(schedule, o)) this.store.schedulerStop(o, "cancelled");
          else if (latest && o.key !== latest.key && (!terminal(o) || queued.has(o.id)))
            this.store.schedulerStop(o, "missed");
          else if (!terminal(o)) {
            if (o.state !== "running" || this.quiet(schedule, now))
              this.store.schedulerUpdate({
                ...o,
                state: this.quiet(schedule, now) ? "deferred" : "pending",
                late: now >= Date.parse(o.dueAt) + MINUTE,
              });
          }
        }
        if (!latest || !this.eligible(schedule) || Date.parse(latest.dueAt) > now) continue;
        const id = identity(schedule.id, latest.key);
        this.store.putOccurrence({
          version: 1,
          id,
          scheduleId: schedule.id,
          ...latest,
          timezone: schedule.timezone,
          state: this.quiet(schedule, now) ? "deferred" : "pending",
          attempts: 0,
          late: now >= Date.parse(latest.dueAt) + MINUTE,
        });
      }
    });
  }

  async tick(): Promise<void> {
    const now = this.clock().getTime();
    this.reconcile(now);
    const job = this.store.schedulerClaim(
      this.assistantId,
      new Date(now).toISOString(),
      LEASE_MS,
      MAX_ATTEMPTS,
    );
    if (!job) return;
    const occurrence = this.store.getOccurrence(job.targetId)!;
    const schedule = this.store
      .schedules(this.assistantId)
      .find((s) => s.id === occurrence.scheduleId)!;
    try {
      let result: Awaited<ReturnType<GenerateScheduledBrief>> | undefined;
      if (schedule.kind === "brief" && !this.store.getBrief(occurrence.id)) {
        const controller = new AbortController();
        let timeout: ReturnType<typeof setTimeout> | undefined;
        try {
          result = await Promise.race([
            this.generate({
              occurrenceId: occurrence.id,
              assistantId: this.assistantId,
              localDate: occurrence.key,
              timezone: occurrence.timezone!,
              dueAt: occurrence.dueAt,
              late: occurrence.late ?? false,
              signal: controller.signal,
            }),
            new Promise<never>((_, reject) => {
              timeout = setTimeout(() => {
                controller.abort();
                reject(new Error("Generation timeout"));
              }, 60_000);
            }),
          ]);
        } finally {
          clearTimeout(timeout);
        }
      }
      this.store.completeJob(job.id, job.token, this.clock().toISOString(), () => {
        const current = this.store.schedules(this.assistantId).find((s) => s.id === schedule.id)!;
        if (!this.eligible(current, occurrence)) {
          this.store.schedulerStop(occurrence, "cancelled");
          return;
        }
        if (
          current.kind === "brief" &&
          this.latest(current, this.clock().getTime())?.key !== occurrence.key
        ) {
          this.store.schedulerStop(occurrence, "missed");
          return;
        }
        if (this.quiet(current, this.clock().getTime())) throw new Error("Quiet hours");
        if (result) {
          if (
            result.brief.id !== occurrence.id ||
            result.brief.assistantId !== this.assistantId ||
            result.brief.localDate !== occurrence.key ||
            result.brief.timezone !== occurrence.timezone
          )
            throw new Error("Brief does not match occurrence");
          for (const item of result.items ?? []) {
            if (item.assistantId !== this.assistantId) throw new Error("Wrong item assistant");
            this.store.putItem(item);
          }
          this.store.putBrief(result.brief);
        }
        this.store.putOutbox({
          version: 1,
          id: occurrence.id,
          occurrenceId: occurrence.id,
          key: occurrence.id,
          text: schedule.kind === "brief" ? "Your morning brief is ready." : "You have a reminder.",
        });
        this.store.schedulerUpdate({
          ...occurrence,
          state: "completed",
          late: this.clock().getTime() >= Date.parse(occurrence.dueAt) + MINUTE,
        });
      });
    } catch {
      // A reclaimed/cancelled lease must never be retried by its stale owner.
      try {
        this.store.schedulerRetry(
          job,
          this.clock().toISOString(),
          new Date(this.clock().getTime() + MINUTE * 2 ** (occurrence.attempts ?? 1)).toISOString(),
          MAX_ATTEMPTS,
        );
      } catch {
        /* lease lost */
      }
    }
  }

  inspect() {
    const now = this.clock().getTime();
    return this.store.schedules(this.assistantId).map((schedule) => {
      const occurrences = this.store
        .schedulerOccurrences(schedule.id)
        .map((o) => ({ ...o, job: this.store.schedulerJobStatus(o.id) }));
      let nextRun: string | null = null;
      if (this.eligible(schedule)) {
        if (schedule.kind === "reminder")
          nextRun = occurrences.some((o) => o.key === schedule.dueAt && terminal(o))
            ? null
            : schedule.dueAt!;
        else {
          const latest = this.latest(schedule, now);
          if (latest && !occurrences.some((o) => o.key === latest.key && terminal(o)))
            nextRun = latest.dueAt;
          else
            for (let offset = 0; offset <= 2; offset++) {
              const due = assistantDailyDue(
                day(local(now, schedule.timezone).date, offset),
                schedule.timezone,
                schedule.expression,
              );
              if (due && Date.parse(due) > now) {
                nextRun = due;
                break;
              }
            }
        }
      }
      if (nextRun) {
        const pending = occurrences.find((o) => !terminal(o) && o.dueAt === nextRun);
        const at = Math.max(
          now,
          Date.parse(nextRun),
          Date.parse(pending?.job?.retryAt ?? nextRun),
          Date.parse(pending?.job?.leaseUntil ?? nextRun),
        );
        if (this.quiet(schedule, at)) {
          const wall = local(at, schedule.timezone);
          const quiet = schedule.quietHours!;
          const endDate =
            quiet.start > quiet.end && wall.time >= quiet.start ? day(wall.date, 1) : wall.date;
          const [hour, minute] = quiet.end.split(":").map(Number);
          nextRun =
            assistantDailyDue(endDate, schedule.timezone, `${minute} ${hour} * * *`) ?? nextRun;
          // In the second fold, the first quiet-hours end may already be in the past.
          if (Date.parse(nextRun) < at) {
            let end = at;
            for (let minutes = 0; this.quiet(schedule, end) && minutes < 48 * 60; minutes++)
              end = (Math.floor(end / MINUTE) + 1) * MINUTE;
            nextRun = new Date(end).toISOString();
          }
        } else nextRun = new Date(at).toISOString();
      }
      return { schedule, nextRun, occurrences };
    });
  }
  /** .11 must recheck this at delivery time, including after leasing queued outbox work. */
  deliverableOutbox(includeQuiet = false) {
    const now = this.clock().getTime();
    return this.store.schedulerDeliveries(this.assistantId).filter((entry) => {
      const occurrence = this.store.getOccurrence(entry.occurrenceId)!;
      const schedule = this.store
        .schedules(this.assistantId)
        .find((s) => s.id === occurrence.scheduleId)!;
      return (
        occurrence.state === "completed" &&
        this.eligible(schedule, occurrence) &&
        (schedule.kind !== "brief" || this.latest(schedule, now)?.key === occurrence.key) &&
        (includeQuiet || !this.quiet(schedule, now))
      );
    });
  }
}
