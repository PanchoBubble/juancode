import { createHash } from "node:crypto";
import { z } from "zod";
import type { AssistantStore } from "./assistant-store.ts";
import type { AssistantScheduler } from "./assistant-scheduler.ts";

export const notificationActionSchema = z.enum([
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
});
const revision = (item: unknown) => createHash("sha256").update(JSON.stringify(item)).digest("hex");

/** The scheduler commits item + outbox first; receipt is committed before any native send.
 * OS acceptance is not proof of display. Retried sends reuse the same OS identifier. */
export class AssistantNotifications {
  constructor(
    private store: AssistantStore,
    private scheduler: AssistantScheduler,
  ) {}

  pending() {
    const deliverable = new Set(this.scheduler.deliverableOutbox().map((entry) => entry.id));
    return this.store.transaction(() =>
      this.scheduler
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
            };
            this.store.putServiceState(key, receipt);
          }
          // Changed/dismissed work cannot be acted on through an old banner.
          if (receipt.revision !== revision(item ?? occurrence)) return undefined;
          return { ...receipt, deliverable: deliverable.has(receipt.id) };
        })
        .filter((entry) => entry !== undefined),
    );
  }

  act(id: string, action: NotificationAction, apply: (itemId: string) => void) {
    const receipt = this.store.serviceState(`notification:${id}`, receiptSchema);
    if (!receipt) return; // An OS banner may outlive a reset of the local assistant store.
    const current = this.pending().find((entry) => entry.id === id);
    if (!current) return; // Stale OS action is a durable no-op, never resurrection.
    if (action === "submitted" || action === "inbox") {
      this.store.putServiceState(`notification:${id}`, { ...receipt, state: action });
    } else if (receipt.itemId) {
      apply(receipt.itemId);
    }
  }
}
