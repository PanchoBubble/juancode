import { createHash } from "node:crypto";
import { z } from "zod";
import type { AssistantStore } from "./assistant-store.ts";
import { inQuietHours, type AssistantScheduler } from "./assistant-scheduler.ts";

export const notificationActionSchema = z.enum([
  "read",
  "unread",
  "submitted",
  "inbox",
  "open",
  "review",
  "snooze",
  "done",
  "dismiss",
]);
export type NotificationAction = z.infer<typeof notificationActionSchema>;
const receiptSchema = z.object({
  id: z.string(),
  itemId: z.string().nullable(),
  revision: z.string(),
  state: z.enum(["pending", "submitted", "inbox"]),
  read: z.boolean().optional(),
});

const hhmm = z.string().regex(/^([01]\d|2[0-3]):[0-5]\d$/);
/** The one global quiet-hours setting (service state key `quietHours`). */
export const QUIET_HOURS_KEY = "quietHours";
export const quietHoursSchema = z.object({ start: hhmm, end: hhmm, timezone: z.string() }).strict();

/** Global quiet hours; until they are set, the brief schedule's quiet hours stand in. */
export function ownerQuietNow(store: AssistantStore, assistantId: string, now: number): boolean {
  const global = store.serviceState(QUIET_HOURS_KEY, quietHoursSchema.nullable());
  if (global) return inQuietHours(global, global.timezone, now);
  const schedule = store.schedules(assistantId).find((s) => s.quietHours);
  return !!schedule && inQuietHours(schedule.quietHours, schedule.timezone, now);
}

/** notify_owner bookkeeping, one entry per matter card (keyed by item id). */
export const MATTERS_KEY = "notifyMatters";
export const matterStateSchema = z.object({
  hash: z.string(),
  lastNudgeAt: z.number().nullable(),
  /** A Telegram nudge held back by quiet hours or a failed send; delivered by flush(). */
  pending: z.string().nullable(),
  /** The native banner for the latest nudge; `high` bypasses quiet hours. */
  banner: z
    .object({ id: z.string(), high: z.boolean(), silent: z.boolean().optional() })
    .nullable()
    .optional(),
});
export type MatterState = z.infer<typeof matterStateSchema>;
export const mattersSchema = z.record(z.string(), matterStateSchema);

const revision = (item: unknown) => createHash("sha256").update(JSON.stringify(item)).digest("hex");

// shortcut: legacy cards lack channel metadata; match generated titles until old matters are retired.
export function isDesignNotification(item: {
  id: string;
  kind: string;
  sourceRefs: unknown[];
  title?: string;
  whyNow: string;
}): boolean {
  return (
    item.id.startsWith("matter:") &&
    item.kind === "suggestion" &&
    item.sourceRefs.length === 0 &&
    /^Design .+ (?:was updated|has a question for you|needs your review)$/.test(
      item.title ?? item.whyNow,
    )
  );
}

/** The scheduler commits item + outbox first; receipt is committed before any native send.
 * OS acceptance is not proof of display. Retried sends reuse the same OS identifier. */
export class AssistantNotifications {
  constructor(
    private store: AssistantStore,
    private scheduler: AssistantScheduler,
    private assistantId = "owner",
    private clock: () => number = Date.now,
  ) {}

  pending(): Array<
    z.infer<typeof receiptSchema> & { deliverable: boolean; title?: string; body?: string }
  > {
    const deliverable = new Set(this.scheduler.deliverableOutbox().map((entry) => entry.id));
    return this.store.transaction(() => [
      ...this.scheduler
        .deliverableOutbox(true)
        .map((entry) => {
          const occurrence = this.store.getOccurrence(entry.occurrenceId)!;
          const schedule = this.store
            .schedules("owner")
            .find((s) => s.id === occurrence.scheduleId)!;
          const item = schedule.itemId ? this.store.getItem(schedule.itemId) : undefined;
          const key = `notification:${entry.id}`;
          let receipt = this.store.serviceState(key, receiptSchema);
          if (!receipt) {
            receipt = {
              id: entry.id,
              itemId: item?.id ?? null,
              revision: revision(item ?? occurrence),
              state: "pending",
              read: false,
            };
            this.store.putServiceState(key, receipt);
          }
          // Changed/dismissed work cannot be acted on through an old banner.
          if (receipt.revision !== revision(item ?? occurrence)) return undefined;
          return { ...receipt, deliverable: !receipt.read && deliverable.has(receipt.id) };
        })
        .filter((entry) => entry !== undefined),
      ...this.matterBanners(),
    ]);
  }

  /** notify_owner nudges: the same receipt lifecycle, with the card's own title and body. */
  private matterBanners() {
    const quiet = ownerQuietNow(this.store, this.assistantId, this.clock());
    const matters = this.store.serviceState(MATTERS_KEY, mattersSchema) ?? {};
    return Object.entries(matters).flatMap(([itemId, matter]) => {
      const item = matter.banner && this.store.getItem(itemId);
      if (!matter.banner || !item || isDesignNotification(item)) return [];
      const key = `notification:${matter.banner.id}`;
      let receipt = this.store.serviceState(key, receiptSchema);
      if (!receipt) {
        if (item.state !== "proposed") return []; // Closed before any banner went out.
        receipt = {
          id: matter.banner.id,
          itemId,
          revision: revision(item),
          state: "pending",
          read: false,
        };
        this.store.putServiceState(key, receipt);
      }
      if (receipt.revision !== revision(item)) return [];
      return [
        {
          ...receipt,
          deliverable: !receipt.read && !matter.banner.silent && (matter.banner.high || !quiet),
          title: item.title,
          body: item.body,
        },
      ];
    });
  }

  markRead(ids: Set<string>) {
    for (const { id, itemId, revision, state, read } of this.pending()) {
      if (!read && ids.has(id))
        this.store.putServiceState(`notification:${id}`, {
          id,
          itemId,
          revision,
          state,
          read: true,
        });
    }
  }

  markItemRead(itemId: string) {
    for (const receipt of this.pending().filter((r) => r.itemId === itemId))
      this.act(receipt.id, "read", () => {});
  }

  act(id: string, action: NotificationAction, apply: (itemId: string) => void) {
    const receipt = this.store.serviceState(`notification:${id}`, receiptSchema);
    if (!receipt) return; // An OS banner may outlive a reset of the local assistant store.
    const current = this.pending().find((entry) => entry.id === id);
    if (!current) return; // Stale OS action is a durable no-op, never resurrection.
    if (action === "read" || action === "unread") {
      this.store.putServiceState(`notification:${id}`, { ...receipt, read: action === "read" });
    } else if (action === "submitted" || action === "inbox") {
      this.store.putServiceState(`notification:${id}`, { ...receipt, state: action });
    } else {
      this.store.putServiceState(`notification:${id}`, { ...receipt, read: true });
      if (receipt.itemId) apply(receipt.itemId);
    }
  }
}
