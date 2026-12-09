import { createHash } from "node:crypto";
import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import { todayEvents } from "./assistant-gate.ts";
import type { AssistantStore } from "./assistant-store.ts";
import type { AssistantService } from "./assistant-service.ts";
import { MATTERS_KEY, mattersSchema, type MatterState } from "./assistant-notifications.ts";
import type { NotifyClass, NotifyItem, RouteOutcome } from "./notify-router.ts";
import { notifyRouter, nudgeKeyboard, sendOwnerText } from "./telegram.ts";
import { ok, tool } from "./tool-result.ts";

const HOUR = 3_600_000;
export const NOTIFY_COOLDOWN_MS = 6 * HOUR;
const FLUSH_MS = 60_000;
/** A closed card's matter is forgotten this long after its last nudge. */
const MATTER_TTL_MS = 30 * 24 * HOUR;
const CLOSED = new Set(["dismissed", "completed", "failed"]);

export interface NotifyInput {
  matterKey: string;
  title: string;
  body: string;
  urgency?: "low" | "normal" | "high";
  link?: string;
}

const digest = (text: string) => createHash("sha256").update(text).digest("hex");

const CLASS: Record<NonNullable<NotifyInput["urgency"]>, NotifyClass> = {
  high: "urgent",
  normal: "blocking",
  low: "info",
};

/** One Today card and at most one ping per matter. The router decides when the ping goes
 *  out: presence and quiet hours hold it, urgency high bypasses both. */
export class OwnerNotifier {
  constructor(
    private store: AssistantStore,
    private assistantId: string,
    private send: (text: string, itemId: string) => Promise<unknown> = (text, itemId) =>
      sendOwnerText(text, undefined, nudgeKeyboard(itemId)),
    private clock: () => number = Date.now,
    private cooldownMs = NOTIFY_COOLDOWN_MS,
    private route: (item: NotifyItem) => Promise<RouteOutcome> = (item) => notifyRouter.route(item),
  ) {}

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
      whyNow: input.title,
      title: input.title,
      body: input.body,
      link: input.link,
      dueAt: null,
    });
    todayEvents.emit("item", itemId);
    const state: MatterState = {
      hash,
      lastNudgeAt: prev?.lastNudgeAt ?? null,
      // A held-back nudge carries the newest text when it finally goes out.
      pending: nudge || prev?.pending ? text : null,
      banner: nudge
        ? { id: `${itemId}:${hash.slice(0, 12)}`, high: input.urgency === "high" }
        : (prev?.banner ?? null),
    };
    this.putMatter(itemId, state);
    if (!state.pending) return `Card ${itemId} updated silently`;
    const outcome = await this.deliver(itemId, state, input.urgency ?? "normal");
    return {
      sent: `Card ${itemId} saved; owner pinged`,
      held: `Card ${itemId} saved; ping held while the owner is at the Mac or in quiet hours, sent later if the card is still open`,
      dropped: `Card ${itemId} saved; no Telegram ping (owner at the Mac, or routing mode)`,
      failed: `Card ${itemId} saved; ping failed, will retry`,
    }[outcome];
  }

  /** Hands the ping to the router; the matter counts as nudged unless the send threw. */
  private async deliver(
    itemId: string,
    state: MatterState,
    urgency: NonNullable<NotifyInput["urgency"]>,
  ): Promise<RouteOutcome> {
    const text = state.pending!;
    const outcome = await this.route({
      key: `owner:${itemId}`,
      class: CLASS[urgency],
      send: () => this.send(text, itemId).then(() => {}),
      summary: { title: state.banner?.high ? "Urgent" : "Assistant", body: text },
      isResolved: () => this.store.getItem(itemId)?.state !== "proposed",
    });
    if (outcome !== "failed")
      this.putMatter(itemId, { ...state, lastNudgeAt: this.clock(), pending: null });
    return outcome;
  }

  /** Retries nudges whose send failed. */
  async flush(): Promise<void> {
    this.prune();
    for (const [itemId, state] of Object.entries(this.matters()))
      // shortcut: a retry knows only high vs not (banner.high), so low retries as normal.
      if (state.pending) await this.deliver(itemId, state, state.banner?.high ? "high" : "normal");
  }

  /** Forgets matters whose card is gone, or closed with no nudge for MATTER_TTL_MS. */
  prune(): void {
    const matters = this.matters();
    const now = this.clock();
    const kept = Object.entries(matters).filter(([itemId, m]) => {
      if (m.pending) return true;
      const item = this.store.getItem(itemId);
      return !!item && !(CLOSED.has(item.state) && now - (m.lastNudgeAt ?? 0) > MATTER_TTL_MS);
    });
    if (kept.length < Object.keys(matters).length)
      this.store.putServiceState(MATTERS_KEY, Object.fromEntries(kept));
  }
}

/** The router's onSent: every item sent to Telegram becomes one Today inbox card (proposed,
 *  untriaged), keyed by the item's key so a repeat updates it instead of adding a second.
 *  A notify_owner ping (owner:…) already has its card. */
export function todayCardWriter(store: AssistantStore, assistantId: string) {
  return (item: NotifyItem): void => {
    const n = item.notice ?? item.summary;
    if (!n || item.key.startsWith("owner:")) return;
    const id = `telegram:${digest(item.key).slice(0, 32)}`;
    const body = n.body || undefined;
    const old = store.getItem(id);
    // The same news again leaves the owner's Task / Ignore alone; new news reopens it.
    if (old && old.title === n.title && old.body === body) return;
    store.putItem({
      version: 1,
      id,
      assistantId,
      kind: "suggestion",
      state: "proposed",
      sourceRefs: [],
      whyNow: n.title,
      title: n.title,
      ...(body ? { body } : {}),
      dueAt: null,
    });
    todayEvents.emit("item", id);
  };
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
        "Tell the owner about something that needs their attention. Creates or updates ONE Today card per matterKey and pings them (Telegram and a Mac banner) at most once per matter: repeats with the same body only update the card, a materially new body pings again after a 6h cooldown. Quiet hours defer the ping; urgency high bypasses them. Reuse a stable matterKey (e.g. 'pr:owner/repo#12', 'mail:thread-id').",
      inputSchema: {
        matterKey: z.string().min(1).max(256),
        title: z
          .string()
          .min(1)
          .max(200)
          .describe("The action or fact in 8 words or fewer; the detail goes in body"),
        body: z.string().min(1).max(4000),
        urgency: z.enum(["low", "normal", "high"]).optional(),
        link: z.string().max(2000).optional(),
      },
    },
    tool(async (input) => ok(await notifierFor(service).notify(input))),
  );
}
