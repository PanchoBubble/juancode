import { createHash } from "node:crypto";
import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import type { AssistantStore } from "./assistant-store.ts";
import type { AssistantService } from "./assistant-service.ts";
import { inQuietHours } from "./assistant-scheduler.ts";
import { nudgeKeyboard, sendOwnerText } from "./telegram.ts";
import { ok, tool } from "./tool-result.ts";

const HOUR = 3_600_000;
export const NOTIFY_COOLDOWN_MS = 6 * HOUR;
const FLUSH_MS = 60_000;

const hhmm = z.string().regex(/^([01]\d|2[0-3]):[0-5]\d$/);
/** The one global quiet-hours setting (service state key `quietHours`). */
const quietSettingSchema = z.object({ start: hhmm, end: hhmm, timezone: z.string() }).strict();
const matterStateSchema = z.object({
  hash: z.string(),
  lastNudgeAt: z.number().nullable(),
  /** A nudge held back by quiet hours or a failed send; delivered by flush(). */
  pending: z.string().nullable(),
});
type MatterState = z.infer<typeof matterStateSchema>;
// shortcut: every matter lives in one service-state row and is never pruned; move to a table if it grows past a few thousand.
const MATTERS_KEY = "notifyMatters";
const mattersSchema = z.record(z.string(), matterStateSchema);

export interface NotifyInput {
  matterKey: string;
  title: string;
  body: string;
  urgency?: "low" | "normal" | "high";
  link?: string;
}

const digest = (text: string) => createHash("sha256").update(text).digest("hex");

/** One Today card and at most one ping per matter; quiet hours defer, urgency high bypasses. */
export class OwnerNotifier {
  constructor(
    private store: AssistantStore,
    private assistantId: string,
    private send: (text: string, itemId: string) => Promise<unknown> = (text, itemId) =>
      sendOwnerText(text, undefined, nudgeKeyboard(itemId)),
    private clock: () => number = Date.now,
    private cooldownMs = NOTIFY_COOLDOWN_MS,
  ) {}

  private quietNow(): boolean {
    const global = this.store.serviceState("quietHours", quietSettingSchema);
    if (global) return inQuietHours(global, global.timezone, this.clock());
    // Until a global setting exists, the brief schedule's quiet hours stand in for it.
    const schedule = this.store.schedules(this.assistantId).find((s) => s.quietHours);
    return !!schedule && inQuietHours(schedule.quietHours, schedule.timezone, this.clock());
  }

  private matters() {
    return this.store.serviceState(MATTERS_KEY, mattersSchema) ?? {};
  }
  private putMatter(itemId: string, state: MatterState) {
    this.store.putServiceState(MATTERS_KEY, { ...this.matters(), [itemId]: state });
  }

  async notify(input: NotifyInput): Promise<string> {
    const itemId = `matter:${digest(input.matterKey).slice(0, 32)}`;
    const text = [input.title, input.body, input.link].filter(Boolean).join("\n");
    const hash = digest(input.body);
    const old = this.store.getItem(itemId);
    const prev = this.matters()[itemId];
    const now = this.clock();
    const isNew = !prev || prev.hash !== hash;
    const nudge =
      !prev || (isNew && (prev.lastNudgeAt === null || now - prev.lastNudgeAt >= this.cooldownMs));
    this.store.putItem({
      version: 1,
      id: itemId,
      assistantId: this.assistantId,
      kind: "suggestion",
      // Materially new news reopens a closed card; a repeat leaves the owner's choice alone.
      state: old && !isNew ? old.state : "proposed",
      sourceRefs: [],
      whyNow: text,
      dueAt: null,
    });
    const state: MatterState = {
      hash,
      lastNudgeAt: prev?.lastNudgeAt ?? null,
      // A held-back nudge carries the newest text when it finally goes out.
      pending: nudge || prev?.pending ? text : null,
    };
    this.putMatter(itemId, state);
    if (!state.pending) return `Card ${itemId} updated silently`;
    if (input.urgency !== "high" && this.quietNow())
      return `Card ${itemId} saved; ping deferred until quiet hours end`;
    return (await this.deliver(itemId, state))
      ? `Card ${itemId} saved; owner pinged`
      : `Card ${itemId} saved; ping failed, will retry`;
  }

  private async deliver(itemId: string, state: MatterState): Promise<boolean> {
    try {
      await this.send(state.pending!, itemId);
    } catch (e) {
      console.error("notify_owner send failed:", e instanceof Error ? e.message : e);
      return false;
    }
    this.putMatter(itemId, { ...state, lastNudgeAt: this.clock(), pending: null });
    return true;
  }

  /** Delivers held-back nudges once quiet hours are over. */
  async flush(): Promise<void> {
    if (this.quietNow()) return;
    for (const [itemId, state] of Object.entries(this.matters()))
      if (state.pending) await this.deliver(itemId, state);
  }
}

const notifiers = new WeakMap<AssistantService, OwnerNotifier>();
/** One notifier and one flush timer per service, however many MCP servers register the tool. */
export function notifierFor(service: AssistantService): OwnerNotifier {
  let notifier = notifiers.get(service);
  if (!notifier) {
    const created = new OwnerNotifier(service.store, service.assistantId);
    notifier = created;
    notifiers.set(service, created);
    setInterval(() => void created.flush().catch(() => {}), FLUSH_MS).unref();
  }
  return notifier;
}

export function registerNotifyOwnerTool(server: McpServer, service: AssistantService): void {
  server.registerTool(
    "notify_owner",
    {
      title: "Notify the owner",
      description:
        "Tell the owner about something that needs their attention. Creates or updates ONE Today card per matterKey and pings them (Telegram) at most once per matter: repeats with the same body only update the card, a materially new body pings again after a 6h cooldown. Quiet hours defer the ping; urgency high bypasses them. Reuse a stable matterKey (e.g. 'pr:owner/repo#12', 'mail:thread-id').",
      inputSchema: {
        matterKey: z.string().min(1).max(256),
        title: z.string().min(1).max(200),
        body: z.string().min(1).max(4000),
        urgency: z.enum(["low", "normal", "high"]).optional(),
        link: z.string().max(2000).optional(),
      },
    },
    tool(async (input) => ok(await notifierFor(service).notify(input))),
  );
}
