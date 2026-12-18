import { createHash } from "node:crypto";
import type { AssistantStore } from "./assistant-store.ts";
import { cronMatches, parseCron } from "./cron.ts";
import {
  boundedDiff,
  DETECTOR_FAILURE_LIMIT,
  detectorSchema,
  detectorStateKey,
  detectorStateSchema,
  digest,
  observe,
  snapshotOf,
  type DetectorState,
} from "./assistant-detect.ts";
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
// Above the plan's own cap (ASSISTANT_RUN_LIMITS.maxTimeoutMs), with room before the lease expires.
const BRIEF_TIMEOUT_MS = 100_000;
const identity = (schedule: string, key: string) =>
  createHash("sha256")
    .update(JSON.stringify([schedule, key]))
    .digest("hex");
const terminal = (o: Occurrence) =>
  ["completed", "cancelled", "missed", "failed"].includes(o.state ?? "pending");
// Building an Intl.DateTimeFormat costs far more than formatting with one.
const formatters = new Map<string, Intl.DateTimeFormat>();
const dailyDue = new Map<string, string | undefined>();
function wallFormatter(zone: string) {
  let formatter = formatters.get(zone);
  if (!formatter)
    formatters.set(
      zone,
      (formatter = new Intl.DateTimeFormat("en-CA", {
        timeZone: zone,
        year: "numeric",
        month: "2-digit",
        day: "2-digit",
        hour: "2-digit",
        minute: "2-digit",
        hourCycle: "h23",
      })),
    );
  return formatter;
}
function local(at: number, zone: string) {
  const parts = wallFormatter(zone).formatToParts(at);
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
const pad = (n: number) => String(n).padStart(2, "0");
/** A process-local Date carrying `zone`'s wall clock at `at`, for cronMatches. */
function wallClock(at: number, zone: string): Date {
  const { date, time } = local(at, zone);
  return new Date(`${date}T${time}:00`);
}
/** The UTC instant of a wall minute in `zone` (a DST gap moves it to the first valid minute). */
function wallDue(wall: Date, zone: string) {
  const date = `${wall.getFullYear()}-${pad(wall.getMonth() + 1)}-${pad(wall.getDate())}`;
  const dueAt = assistantDailyDue(date, zone, `${wall.getMinutes()} ${wall.getHours()} * * *`);
  return dueAt && { key: `${date}T${pad(wall.getHours())}:${pad(wall.getMinutes())}`, dueAt };
}
const CHECK_LOOKBACK_MIN = 8 * 1440;
const CHECK_LOOKAHEAD_MIN = 367 * 1440; // a yearly cron (not Feb 29) has a nextRun
export const CHECK_MIN_INTERVAL_MIN = 15;
/** The most recent (back = true) or next cron minute of a check, as {key, dueAt}. */
function cronOccurrence(expression: string, zone: string, now: number, back: boolean) {
  const fields = parseCron(expression);
  const step = back ? -MINUTE : MINUTE;
  let wall = wallClock(now, zone);
  if (!back) wall = new Date(wall.getTime() + MINUTE);
  for (let i = 0; i < (back ? CHECK_LOOKBACK_MIN : CHECK_LOOKAHEAD_MIN); i++) {
    if (cronMatches(fields, wall)) {
      const due = wallDue(wall, zone);
      if (due && (back ? Date.parse(due.dueAt) <= now : Date.parse(due.dueAt) > now)) return due;
    }
    wall = new Date(wall.getTime() + step);
  }
}
/** Throws unless a check's cron fires at least CHECK_MIN_INTERVAL_MIN apart over a week. */
function checkInterval(expression: string, now: number) {
  const fields = parseCron(expression);
  let last: number | undefined;
  for (let i = 0, at = now; i < 8 * 1440; i++, at += MINUTE) {
    if (!cronMatches(fields, new Date(at))) continue;
    if (last !== undefined && at - last < CHECK_MIN_INTERVAL_MIN * MINUTE)
      throw new Error(`Checks run at most every ${CHECK_MIN_INTERVAL_MIN} minutes`);
    last = at;
  }
}

/** First fold instant; a missing wall minute advances to the first valid minute that day. */
export function assistantDailyDue(
  date: string,
  timezone: string,
  expression = "0 8 * * *",
): string | undefined {
  const target = dailyTime(expression);
  const base = Date.parse(date + "T00:00:00Z");
  if (!Number.isFinite(base) || new Date(base).toISOString().slice(0, 10) !== date)
    throw new Error("Invalid local date");
  // The scan below formats up to 3,600 minutes; snapshots ask for the same few days every poll.
  const key = `${date} ${timezone} ${target}`;
  if (dailyDue.has(key)) return dailyDue.get(key);
  const formatter = wallFormatter(timezone);
  let due: string | undefined;
  for (let at = base - 18 * 60 * MINUTE; at <= base + 42 * 60 * MINUTE; at += MINUTE) {
    const parts = formatter.formatToParts(at);
    const p = (name: string) => parts.find((v) => v.type === name)!.value;
    if (
      `${p("year")}-${p("month")}-${p("day")}` === date &&
      `${p("hour")}:${p("minute")}` >= target
    ) {
      due = new Date(at).toISOString();
      break;
    }
  }
  if (dailyDue.size >= 4096) dailyDue.clear();
  dailyDue.set(key, due);
  return due;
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

/** The written brief as one assistant message in the brief chat, keyed by the brief's id so a
 * retry or a second tick posts nothing new (juancode-a4u7.9). */
export function postBriefMessage(store: AssistantStore, brief: Brief, conversationId: string) {
  const id = "brief:" + brief.id;
  if (!brief.text || store.messages(conversationId).some((m) => m.id === id)) return;
  store.appendMessage({
    version: 1,
    id,
    conversationId,
    role: "assistant",
    text: brief.text,
    createdAt: brief.generatedAt,
  });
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

export interface CheckRunRequest {
  /** Stable per occurrence: the dispatch idempotency key. */
  occurrenceId: string;
  scheduleId: string;
  title: string;
  prompt: string;
  model?: string;
  late: boolean;
  /** Set when the check's detector saw a change: bounded removed/added lines. */
  change?: string;
}
type CheckOutcome =
  | { dispatchId: string }
  | { skipped: string; detector?: "failed" }
  | { quiet: "baseline" | "unchanged" };
/** Starts background check runs; injected so tests and the scheduler never open a WS themselves. */
export interface CheckRunner {
  /** Start one run. `skipped` (e.g. the triggers kill switch) completes the occurrence without a run. */
  start(request: CheckRunRequest): Promise<{ dispatchId: string } | { skipped: string }>;
  /** Is the run behind this dispatch id still going? */
  running(dispatchId: string): Promise<boolean>;
  /** Tells the owner a check's detector keeps failing (notify_owner's path). */
  notify?(input: { matterKey: string; title: string; body: string }): Promise<unknown>;
}

/** Explicitly configured only. Caller invokes tick on launch/wake/timer; this module starts no timer or host. */
export class AssistantScheduler {
  constructor(
    private store: AssistantStore,
    private assistantId: string,
    private generate: GenerateScheduledBrief,
    private clock: () => Date = () => new Date(),
    private checks?: CheckRunner,
    /** The brief chat a scheduled brief is posted into. */
    private briefConversationId?: string,
  ) {}

  configure(
    input: Omit<AssistantSchedule, "expression" | "enabled"> &
      Partial<Pick<AssistantSchedule, "expression" | "enabled">>,
  ): void {
    const schedule = scheduleSchema.parse({ expression: "0 8 * * *", enabled: false, ...input });
    if (schedule.assistantId !== this.assistantId) throw new Error("Wrong assistant");
    if (schedule.dueAt) schedule.dueAt = new Date(schedule.dueAt).toISOString();
    if (schedule.kind === "brief") dailyTime(schedule.expression);
    else if (schedule.kind === "check") {
      if (!schedule.title || !schedule.prompt) throw new Error("A check needs a title and prompt");
      // dueAt makes a one-shot check; otherwise expression is its cron.
      if (!schedule.dueAt) checkInterval(schedule.expression, this.clock().getTime());
    } else if (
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
  /** The occurrence a schedule owes at `now`: missed ones coalesce into this one. */
  private due(schedule: AssistantSchedule, now: number) {
    if (schedule.kind === "brief") return this.latest(schedule, now);
    if (schedule.dueAt) return { key: schedule.dueAt, dueAt: schedule.dueAt };
    if (schedule.kind === "check")
      return cronOccurrence(schedule.expression, schedule.timezone, now, true);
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
      for (const schedule of this.store.schedules(this.assistantId)) {
        const latest = this.due(schedule, now);
        for (const o of this.store.schedulerOccurrences(schedule.id)) {
          if (!this.eligible(schedule, o)) this.store.schedulerStop(o, "cancelled");
          // A completed brief stays completed: its outbox job is never closed, and a stale
          // delivery is already filtered by deliverableOutbox.
          else if (latest && o.key !== latest.key && !terminal(o))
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
              }, BRIEF_TIMEOUT_MS);
            }),
          ]);
        } finally {
          clearTimeout(timeout);
        }
      }
      const check =
        schedule.kind === "check" ? await this.runCheck(schedule, occurrence) : undefined;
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
        if (check && "skipped" in check) {
          const o = { ...occurrence, error: check.skipped };
          this.store.schedulerStop(
            check.detector ? { ...o, detector: check.detector } : o,
            "missed",
          );
          return;
        }
        // A started check is past the point of no return; quiet hours only gate unstarted work.
        if (current.kind !== "check" && this.quiet(current, this.clock().getTime()))
          throw new Error("Quiet hours");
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
          if (this.briefConversationId)
            postBriefMessage(this.store, result.brief, this.briefConversationId);
        }
        // A check reports through notify_owner itself; a quiet run leaves nothing behind.
        if (schedule.kind !== "check")
          this.store.putOutbox({
            version: 1,
            id: occurrence.id,
            occurrenceId: occurrence.id,
            key: occurrence.id,
            text:
              schedule.kind === "brief" ? "Your morning brief is ready." : "You have a reminder.",
          });
        this.store.schedulerUpdate({
          ...this.store.getOccurrence(occurrence.id)!,
          ...(check && "quiet" in check ? { detector: check.quiet } : {}),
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

  /** Start the check's run once per occurrence; a retry reuses the run it already started. */
  private async runCheck(
    schedule: AssistantSchedule,
    occurrence: Occurrence,
  ): Promise<CheckOutcome> {
    const current = this.store.getOccurrence(occurrence.id)!;
    if (current.dispatchId) return { dispatchId: current.dispatchId };
    if (!this.checks) throw new Error("No check runner configured");
    const previous = this.store
      .schedulerOccurrences(schedule.id)
      .filter((o) => o.id !== occurrence.id && o.dispatchId)
      .at(-1);
    if (previous?.dispatchId && (await this.checks.running(previous.dispatchId)))
      return { skipped: "Previous run of this check is still running" };
    let seen: { state: DetectorState; change: string } | undefined;
    if (schedule.detector) {
      const detected = await this.detect(schedule);
      if (!("state" in detected)) return detected;
      seen = detected;
    }
    const started = await this.checks.start({
      occurrenceId: occurrence.id,
      scheduleId: schedule.id,
      title: schedule.title!,
      prompt: schedule.prompt!,
      ...(schedule.model ? { model: schedule.model } : {}),
      late: occurrence.late ?? false,
      ...(seen ? { change: seen.change } : {}),
    });
    if ("dispatchId" in started)
      this.store.transaction(() => {
        this.store.schedulerUpdate({
          ...this.store.getOccurrence(occurrence.id)!,
          dispatchId: started.dispatchId,
          ...(seen ? { detector: "changed" as const } : {}),
        });
        // The new baseline lands only with a started run, so a skipped run sees the change again.
        if (seen) this.store.putServiceState(detectorStateKey(schedule.id), seen.state);
      });
    return started;
  }

  /** Record the baseline now (schedule_create/update) so the first due time can already diff. Best effort. */
  async captureBaseline(schedule: AssistantSchedule): Promise<void> {
    const parsed = detectorSchema.safeParse(schedule.detector);
    if (!parsed.success) return;
    const config = JSON.stringify(parsed.data);
    const key = detectorStateKey(schedule.id);
    const old = this.store.serviceState(key, detectorStateSchema);
    if (old?.config === config && old.hash) return;
    try {
      const text = await observe(parsed.data, this.store);
      this.store.putServiceState(key, {
        config,
        hash: digest(text),
        snapshot: snapshotOf(text),
        failures: 0,
      });
    } catch {
      // the first due time records the failure or the baseline
    }
  }

  /** Run the detector: quiet when nothing changed, the new state + diff when it did. */
  private async detect(
    schedule: AssistantSchedule,
  ): Promise<CheckOutcome | { state: DetectorState; change: string }> {
    const key = detectorStateKey(schedule.id);
    const parsed = detectorSchema.safeParse(schedule.detector);
    // Parsed config keeps the schema's key order, so it compares stably.
    const config = JSON.stringify(parsed.data ?? schedule.detector);
    const old = this.store.serviceState(key, detectorStateSchema);
    const prior = old?.config === config ? old : undefined;
    let text: string;
    try {
      if (!parsed.success) throw new Error(`Invalid detector: ${parsed.error.message}`);
      text = await observe(parsed.data, this.store);
    } catch (e) {
      const error = e instanceof Error ? e.message : String(e);
      const failures = (prior?.failures ?? 0) + 1;
      this.store.putServiceState(key, { ...prior, config, failures });
      if (failures >= DETECTOR_FAILURE_LIMIT) {
        this.store.putSchedule({ ...schedule, enabled: false });
        await this.checks
          ?.notify?.({
            matterKey: `check:${schedule.id}`,
            title: `Check paused: ${schedule.title}`,
            body: `Its change detector failed ${failures} times in a row, so the check is paused. Last error: ${error}`,
          })
          .catch(() => {});
      }
      return { skipped: `Detector failed: ${error}`, detector: "failed" };
    }
    const state: DetectorState = {
      config,
      hash: digest(text),
      snapshot: snapshotOf(text),
      failures: 0,
    };
    if (prior?.hash === state.hash || !prior?.hash) {
      this.store.putServiceState(key, state);
      return { quiet: prior?.hash ? "unchanged" : "baseline" };
    }
    return { state, change: boundedDiff(prior.snapshot ?? "", state.snapshot!) };
  }

  inspect() {
    const now = this.clock().getTime();
    return this.store.schedules(this.assistantId).map((schedule) => {
      const occurrences = this.store
        .schedulerOccurrences(schedule.id)
        .map((o) => ({ ...o, job: this.store.schedulerJobStatus(o.id) }));
      let nextRun: string | null = null;
      if (this.eligible(schedule)) {
        if (schedule.kind !== "brief" && schedule.dueAt)
          nextRun = occurrences.some((o) => o.key === schedule.dueAt && terminal(o))
            ? null
            : schedule.dueAt;
        else if (schedule.kind === "check") {
          const latest = this.due(schedule, now);
          nextRun =
            latest && !occurrences.some((o) => o.key === latest.key && terminal(o))
              ? latest.dueAt
              : (cronOccurrence(schedule.expression, schedule.timezone, now, false)?.dueAt ?? null);
        } else {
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
