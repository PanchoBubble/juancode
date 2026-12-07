import { createHash } from "node:crypto";
import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import type { AssistantStore } from "./assistant-store.ts";
import type { AssistantService } from "./assistant-service.ts";
import {
  MATTERS_KEY,
  mattersSchema,
  ownerQuietNow,
  type MatterState,
} from "./assistant-notifications.ts";
import { nudgeKeyboard, sendOwnerText } from "./telegram.ts";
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
    return ownerQuietNow(this.store, this.assistantId, this.clock());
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
      whyNow: input.title,
      title: input.title,
      body: input.body,
      link: input.link,
      dueAt: null,
    });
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
    this.prune();
    if (this.quietNow()) return;
    for (const [itemId, state] of Object.entries(this.matters()))
      if (state.pending) await this.deliver(itemId, state);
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
